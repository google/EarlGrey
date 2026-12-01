//
// Copyright 2018 Google Inc.
//
// Licensed under the Apache License, Version 2.0 (the "License");
// you may not use this file except in compliance with the License.
// You may obtain a copy of the License at
//
//      http://www.apache.org/licenses/LICENSE-2.0
//
// Unless required by applicable law or agreed to in writing, software
// distributed under the License is distributed on an "AS IS" BASIS,
// WITHOUT WARRANTIES OR CONDITIONS OF ANY KIND, either express or implied.
// See the License for the specific language governing permissions and
// limitations under the License.
//
#import "GREYRunLoopSpinner.h"

#include <float.h>  // IWYU pragma: no_include "__float_float.h"
#include <limits.h>
#include <stdatomic.h>  // IWYU pragma: no_include "stdatomic.h"
#include <stddef.h>

#import "UIApplication+ActiveRunLoopMode.h"
#import "GREYFatalAsserts.h"

/**
 * The default minimum number of runloop drains. The default is 2 because, as per the CFRunLoop
 * implementation, some ports (specifically the dispatch port) will only be serviced every other
 * runloop drain.
 */
static const NSUInteger kDefaultMinRunLoopDrains = 2;

/**
 * Lifecycle state of a condition-checking drain phase. Transitions are one-way from
 * @c GREYConditionCheckStateRunning to either @c GREYConditionCheckStateMet (on the main thread)
 * or @c GREYConditionCheckStateTimedOut (on a background caller thread).
 */
typedef NS_ENUM(int, GREYConditionCheckState) {
  GREYConditionCheckStateRunning = 0,
  GREYConditionCheckStateMet = 1,
  GREYConditionCheckStateTimedOut = 2,
};

/**
 * No-op timer handler block.
 */
static void (^gNoopTimerHandler)(CFRunLoopTimerRef timer) = ^(CFRunLoopTimerRef timer) {
};

@implementation GREYRunLoopSpinner {
  BOOL _spinning;
}

- (instancetype)init {
  self = [super init];
  if (self) {
    _maxSleepInterval = 0;
    _minRunLoopDrains = kDefaultMinRunLoopDrains;
  }
  return self;
}

- (BOOL)spinWithStopConditionBlock:(BOOL (^)(void))stopConditionBlock {
  GREYFatalAssertWithMessage(!_spinning,
                             @"Should not spin the same runloop spinner instance concurrently.");

  _spinning = YES;
  CFTimeInterval timeoutTime = CACurrentMediaTime() + _timeout;
  BOOL stopConditionMet = NO;
  BOOL explicitDrainInMainRunLoop = (CFRunLoopGetCurrent() == CFRunLoopGetMain());

  if (_minRunLoopDrains > 0) {
    // Drain _minRunLoopDrains times.
    stopConditionMet = [self grey_drainRunLoopInActiveModeForDrains:_minRunLoopDrains
                                         explicitDrainInMainRunLoop:explicitDrainInMainRunLoop
                                                     checkCondition:stopConditionBlock];
  } else {
    // Drain once.
    stopConditionMet =
        [self grey_drainOnceInActiveModeWithExplicitDrainInMainRunLoop:explicitDrainInMainRunLoop
                                                        checkCondition:stopConditionBlock];
  }

  CFTimeInterval remainingTime = [self grey_secondsUntilTime:timeoutTime];
  // Drain for remaining time.
  while (!stopConditionMet && remainingTime > 0) {
    @autoreleasepool {
      stopConditionMet =
          [self grey_drainRunLoopInActiveModeAndCheckCondition:stopConditionBlock
                                    explicitDrainInMainRunLoop:explicitDrainInMainRunLoop
                                                       forTime:remainingTime];
      remainingTime = [self grey_secondsUntilTime:timeoutTime];
    }
  }

  _spinning = NO;
  return stopConditionMet;
}

#pragma mark - Private

/**
 * Spins the runloop in the active mode for @c exitDrainCount drains and check the condition
 *
 *
 * @param drainCount                 The number of times to drain the active runloop.
 * @param explicitDrainInMainRunLoop Whether to drain the main runloop explicitly.
 * @param stopConditionBlock         The condition block that should be checked to determine if we
 *                                   should stop initiating drains in the active mode.
 *
 * @return @c YES if the condition block was evaluated to @c YES while draining or after the active
 *         runloop finished; @c NO otherwise.
 */
- (BOOL)grey_drainRunLoopInActiveModeForDrains:(NSUInteger)drainCount
                    explicitDrainInMainRunLoop:(BOOL)explicitDrainInMainRunLoop
                                checkCondition:(BOOL (^)(void))stopConditionBlock {
  GREYFatalAssertWithMessage(drainCount > 0, @"Requires at least one drain to execute the block");

  NSString *activeMode = [self grey_activeRunLoopMode];
  dispatch_semaphore_t stopCondition = dispatch_semaphore_create(0L);
  __block NSUInteger currentDrainCount = 0;
  __block BOOL conditionMet = NO;
  __block BOOL conditionChecked = NO;
  void (^drainCountingBlock)(void) = ^{
    if (conditionChecked) {
      return;
    }

    currentDrainCount++;

    if (currentDrainCount <= drainCount) {
      return;
    }

    // Mark the condition as checked before evaluating stopConditionBlock and invoking
    // conditionMetHandler so post-signal runloop passes do not re-enter this observer or keep
    // waking the main runloop while the caller tears down the observer.
    conditionChecked = YES;
    conditionMet = stopConditionBlock();
    if (conditionMet) {
      void (^conditionMetHandler)(void) = self.conditionMetHandler;
      if (conditionMetHandler) {
        conditionMetHandler();
      }
    }

    if (explicitDrainInMainRunLoop) {
      CFRunLoopStop(CFRunLoopGetMain());
    } else {
      dispatch_semaphore_signal(stopCondition);
    }
  };

  void (^wakeUpBlock)(void) = ^{
    // Never let the runloop sleep while we are draining it for the minimum drains. On the main
    // thread, also wake after conditionChecked so a queued block running a nested runloop that
    // drains CFRunLoopStop's wakeup cannot stall the outer DBL_MAX wait before it observes stop.
    if (!conditionChecked || explicitDrainInMainRunLoop) {
      CFRunLoopWakeUp(CFRunLoopGetMain());
    }
  };

  // Drain the currently active mode in a while loop so that we handle cases where the active mode
  // finishes or is stopped. In these cases, we want to keep draining the (possibly new) active mode
  // for the remaining drains.
  while (currentDrainCount <= drainCount) {
    @autoreleasepool {
      CFRunLoopObserverRef drainCountingObserver =
          [self grey_setupObserverInMode:activeMode
                  withBeforeSourcesBlock:drainCountingBlock
                      beforeWaitingBlock:wakeUpBlock
              explicitDrainInMainRunLoop:explicitDrainInMainRunLoop];
      if (explicitDrainInMainRunLoop) {
        CFRunLoopRunResult result = CFRunLoopRunInMode((CFStringRef)activeMode, DBL_MAX, NO);

        // In case that no sources are attached to the current runloop where the function returns
        // immedately and no observer will be called, we schedule an empty block to trigger the
        // observer, so the @c stopContion will be fired.
        if (result == kCFRunLoopRunFinished) {
          currentDrainCount++;
          // The trigger is only scheduled when it has one last time to drain so we don't
          // exhaust CPU
          if (currentDrainCount >= drainCount) {
            // Empty block to trigger the observer to occur.
            CFRunLoopPerformBlock(CFRunLoopGetMain(), (CFStringRef)activeMode,
                                  ^{
                                  });
          }
        }
      } else {
        // Wake up the main runloop in case it is already sleeping. Call CFRunLoopWakeUp directly
        // instead of wakeUpBlock() so conditionChecked is only accessed on the main thread.
        CFRunLoopWakeUp(CFRunLoopGetMain());
        dispatch_semaphore_wait(stopCondition, DISPATCH_TIME_FOREVER);
      }
      [self grey_teardownObserver:drainCountingObserver inMode:activeMode];
    }
  }

  return conditionMet;
}

/**
 * Makes the runloop wait in the active mode till one of three conditions are hit:
 *
 * 1. The stop condition has been met.
 * 2. We have timed out.
 * 3. The runloop finishes.
 * 4. The runloop is stopped by someone else.
 *
 * The stop condition is checked at least once per runloop drain.
 *
 * @param stopConditionBlock         The condition block that should be checked to determine if we
 *                                   should stop initiating drains in the active mode.
 * @param explicitDrainInMainRunLoop Whether to drain the main loop explicitly.
 * @param time                       The timeout time after which we should stop initiating drains.
 *
 * @return @c YES if the condition block was evaluated to @c YES while draining or after the active
 *         runloop finished; @c NO otherwise.
 * @note   We only explicitly drain the main runloop on the main thread.
 */
- (BOOL)grey_drainRunLoopInActiveModeAndCheckCondition:(BOOL (^)(void))stopConditionBlock
                            explicitDrainInMainRunLoop:(BOOL)explicitDrainInMainRunLoop
                                               forTime:(CFTimeInterval)time {
  NSString *activeMode = [self grey_activeRunLoopMode];
  CFRunLoopTimerRef wakeUpTimer = [self grey_setupWakeUpTimerInMode:activeMode
                                         explicitDrainInMainRunLoop:explicitDrainInMainRunLoop];
  __block atomic_int phaseState;
  atomic_init(&phaseState, GREYConditionCheckStateRunning);
  __weak __typeof__(self) weakSelf = self;

  // Semaphore to wait for stopConditionBlock to finish.
  dispatch_semaphore_t waitForCondition = dispatch_semaphore_create(0L);
  // Semaphore to wait for conditionMetHandler to finish.
  dispatch_semaphore_t waitForConditionMetHandler = dispatch_semaphore_create(0L);
  void (^conditionCheckBlock)(void) = ^{
    __typeof__(self) strongSelf = weakSelf;
    // It's possible that this block is still invoked while strongSelf is released if the observer
    // is registered and deregistered from a non-main thread. The main runloop may hold the observer
    // for one more drain to invoke.
    if (!strongSelf) {
      return;
    }

    if (atomic_load_explicit(&phaseState, memory_order_acquire) == GREYConditionCheckStateRunning &&
        stopConditionBlock()) {
      int expected = GREYConditionCheckStateRunning;
      if (atomic_compare_exchange_strong_explicit(&phaseState, &expected,
                                                  GREYConditionCheckStateMet, memory_order_acq_rel,
                                                  memory_order_acquire)) {
        // If the semaphore is used, signal that the condition is met.
        if (!explicitDrainInMainRunLoop) {
          dispatch_semaphore_signal(waitForCondition);
        }
        void (^conditionMetHandler)(void) = [strongSelf conditionMetHandler];
        if (conditionMetHandler) {
          conditionMetHandler();
        }
        if (explicitDrainInMainRunLoop) {
          CFRunLoopStop(CFRunLoopGetMain());
        } else {
          dispatch_semaphore_signal(waitForConditionMetHandler);
        }
      }
    }
  };

  BOOL preventRunLoopFromSleeping = self.maxSleepInterval == 0;
  void (^beforeWaitingConditionCheckBlock)(void) = ^{
    __typeof__(self) strongSelf = weakSelf;
    // Ditto.
    if (!strongSelf) {
      return;
    }

    // This observer callback is not guaranteed to be called, but we must also check if we should
    // stop the runloop here because we do not want the runloop to go to sleep if we should stop
    // the runloop. A source handled in the last drain may have satisfied the stop condition.
    //
    // Do not check stopConditionBlock() if the phase has already finished (either condition met or
    // timed out). For example, if conditionCheckBlock() already met the condition before sources,
    // we do not want to check the stop condition again.
    conditionCheckBlock();

    // Only keep waking the main runloop while still spinning with maxSleepInterval == 0, or on the
    // main thread after conditionMet so a nested runloop draining CFRunLoopStop's wakeup cannot
    // stall the outer CFRunLoopRunInMode wait.
    GREYConditionCheckState state =
        (GREYConditionCheckState)atomic_load_explicit(&phaseState, memory_order_acquire);
    if ((state == GREYConditionCheckStateRunning && preventRunLoopFromSleeping) ||
        (state == GREYConditionCheckStateMet && explicitDrainInMainRunLoop)) {
      CFRunLoopWakeUp(CFRunLoopGetMain());
    }
  };

  CFRunLoopObserverRef conditionCheckingObserver =
      [self grey_setupObserverInMode:activeMode
              withBeforeSourcesBlock:conditionCheckBlock
                  beforeWaitingBlock:beforeWaitingConditionCheckBlock
          explicitDrainInMainRunLoop:explicitDrainInMainRunLoop];
  if (explicitDrainInMainRunLoop) {
    // Only drains the main runloop.
    GREYFatalAssertMainThread();

    // In case of no sources or timers, we will drain the runloop one more time with a scheduled
    // empty block so it can trigger the observer and the @c stopCondition can be checked.
    for (int i = 0; i < 2; ++i) {
      CFRunLoopRunResult result = CFRunLoopRunInMode((CFStringRef)activeMode, time, NO);

      // Exit early if the runloop is handled or the observer is triggered at least once.
      if (result != kCFRunLoopRunFinished || i >= 1) {
        break;
      }

      GREYFatalAssertWithMessage(
          atomic_load_explicit(&phaseState, memory_order_acquire) != GREYConditionCheckStateMet,
          @"If the running the active mode returned finished, the condition "
          @"should not have been met.");
      // Empty block to trigger the observer to occur in case of no attached sources or timers.
      CFRunLoopPerformBlock(CFRunLoopGetMain(), (CFStringRef)activeMode,
                            ^{
                            });
    }
  } else {
    // Wake up the main runloop in the case it is already in the sleep state.
    CFRunLoopWakeUp(CFRunLoopGetMain());

    CFTimeInterval nanoTime = time * NSEC_PER_SEC;
    dispatch_time_t timeout = isinf(nanoTime) ? DISPATCH_TIME_FOREVER
                                              : dispatch_time(DISPATCH_TIME_NOW, (int64_t)nanoTime);
    BOOL waitSucceeded = dispatch_semaphore_wait(waitForCondition, timeout) == 0;
    BOOL shouldWaitForHandler = waitSucceeded;
    if (!waitSucceeded) {
      int expected = GREYConditionCheckStateRunning;
      if (!atomic_compare_exchange_strong_explicit(&phaseState, &expected,
                                                   GREYConditionCheckStateTimedOut,
                                                   memory_order_acq_rel, memory_order_acquire)) {
        // The main thread transitioned to GREYConditionCheckStateMet right as waitForCondition
        // timed out; wait for conditionMetHandler to finish before tearing down and returning YES.
        shouldWaitForHandler = (expected == GREYConditionCheckStateMet);
      }
    }
    if (shouldWaitForHandler) {
      // After condition was met, make sure to wait forever until the condition met handler is
      // finished. Otherwise, it could cause unexpected behavior as executor thread will move onto
      // the next interaction without fully waiting for the task to finish.
      dispatch_semaphore_wait(waitForConditionMetHandler, DISPATCH_TIME_FOREVER);
    }
  }
  [self grey_teardownObserver:conditionCheckingObserver inMode:activeMode];
  [self grey_teardownTimer:wakeUpTimer inMode:activeMode];

  return atomic_load_explicit(&phaseState, memory_order_acquire) == GREYConditionCheckStateMet;
}

/**
 * Checks the stop condition block in the active mode and invokes the condition met handler in the
 * active mode if it was evaluated to @c YES.
 *
 * If this is called from the main thread, it will drain the runloop so it can handle the block in
 * the active mode; if it is from a background thread, it will attempt to schedule the block, wake
 * up the main runloop to execute it and exit.
 *
 * @param explicitDrainInMainRunLoop Whether to drain the main loop explicitly.
 * @param stopConditionBlock         The condition that should be evaluated in the active mode.
 *
 * @return @c YES if the stop condition block evaluated to @YES; @c NO otherwise.
 */
- (BOOL)grey_drainOnceInActiveModeWithExplicitDrainInMainRunLoop:(BOOL)explicitDrainInMainRunLoop
                                                  checkCondition:
                                                      (BOOL (^)(void))stopConditionBlock {
  __block BOOL conditionMet = NO;
  __weak __typeof__(self) weakSelf = self;

  dispatch_semaphore_t stopCondition;
  if (!explicitDrainInMainRunLoop) {
    stopCondition = dispatch_semaphore_create(0L);
  }
  NSString *activeMode = [self grey_activeRunLoopMode];
  // A background caller also enqueues the block in the common modes, see
  // grey_setupObserverInMode:withBeforeSourcesBlock:beforeWaitingBlock:explicitDrainInMainRunLoop:.
  // The block runs once, in the first of these modes that the main runloop runs in.
  id modes = explicitDrainInMainRunLoop
                 ? activeMode
                 : @[ activeMode, (__bridge NSString *)kCFRunLoopCommonModes ];
  CFRunLoopPerformBlock(CFRunLoopGetMain(), (__bridge CFTypeRef)modes, ^{
    __typeof__(self) strongSelf = weakSelf;
    GREYFatalAssertWithMessage(strongSelf, @"The spinner should not have been deallocated.");

    if (stopConditionBlock()) {
      void (^conditionMetHandler)(void) = [strongSelf conditionMetHandler];
      if (conditionMetHandler) {
        conditionMetHandler();
      }
      conditionMet = YES;
    }
    if (!explicitDrainInMainRunLoop) {
      dispatch_semaphore_signal(stopCondition);
    }
  });

  if (explicitDrainInMainRunLoop) {
    // Handles at most one source in the active mode. All enqueued blocks are served before any
    // sources are served.
    CFRunLoopRunInMode((CFStringRef)activeMode, 0, true);
  } else {
    // Wake up the main runloop in the case of that it is already in the sleep state.
    CFRunLoopWakeUp(CFRunLoopGetMain());
    dispatch_semaphore_wait(stopCondition, DISPATCH_TIME_FOREVER);
  }

  return conditionMet;
}

/**
 * Setup an observer in @c mode that will invoke the provided blocks when the on the appropriate
 * observer events if and only if the runloop is running in @c mode and the mode has not been
 * nested.
 *
 * @remark We consider a mode "nested" if a source handled while we are spinning the runloop
 *         starts spinning the runloop in the same mode.
 *
 * @param mode                       The mode that the observer should be added to.
 * @param beforeSourcesBlock         Block that will be invoked when the added observer receives
 *                                   before-sources callbacks and is not nested.
 * @param beforeWaitingBlock         Block that will be invoked when the added observer receives
 *                                   before-waiting callbacks and is not nested.
 * @param explicitDrainInMainRunLoop Whether the main runloop will be drained explicitly. If not,
 *                                   the observer is also added to the common modes.
 *
 * @return The registered observer.
 */
- (CFRunLoopObserverRef)grey_setupObserverInMode:(NSString *)mode
                          withBeforeSourcesBlock:(void (^)(void))beforeSourcesBlock
                              beforeWaitingBlock:(void (^)(void))beforeWaitingBlock
                      explicitDrainInMainRunLoop:(BOOL)explicitDrainInMainRunLoop {
  void (^observerBlock)(CFRunLoopObserverRef observer, CFRunLoopActivity activity);
  CFOptionFlags observerFlags = 0L;

  if (explicitDrainInMainRunLoop) {
    observerFlags = kCFRunLoopEntry | kCFRunLoopExit;
    __block int numNestedRunLoopModes = 0;
    observerBlock = ^(CFRunLoopObserverRef observer, CFRunLoopActivity activity) {
      if (activity & kCFRunLoopEntry) {
        // When entering a runloop in @c mode, increment the nesting count.
        numNestedRunLoopModes++;
      } else if (activity & kCFRunLoopExit) {
        // When exiting a runloop in @c mode, decrement the nesting count.
        numNestedRunLoopModes--;
      } else if (activity & kCFRunLoopBeforeSources) {
        // When this observer was created, the nesting count was 0. When we started running the
        // runloop in @c mode, the runloop entered @c mode and incremented the nesting count. So
        // now, the "unnested" nesting count is 1.
        if (numNestedRunLoopModes == 1) {
          beforeSourcesBlock();
        }
      } else if (activity & kCFRunLoopBeforeWaiting) {
        if (numNestedRunLoopModes == 1) {
          beforeWaitingBlock();
        }
      } else {
        GREYFatalAssertWithMessage(NO,
                                   @"Should not get here. Observer is not registered for any "
                                   @"other options.");
      }

      GREYFatalAssertWithMessage(numNestedRunLoopModes >= 0,
                                 @"The nesting count for |mode| should never be less than zero.");
    };
  } else {
    observerBlock = ^(CFRunLoopObserverRef observer, CFRunLoopActivity activity) {
      if (activity & kCFRunLoopBeforeSources) {
        beforeSourcesBlock();
      } else if (activity & kCFRunLoopBeforeWaiting) {
        beforeWaitingBlock();
      } else {
        GREYFatalAssertWithMessage(NO,
                                   @"Should not get here. Observer is not registered for any "
                                   @"other options.");
      }
    };
  }

  if (beforeSourcesBlock) {
    observerFlags = observerFlags | kCFRunLoopBeforeSources;
  }
  if (beforeWaitingBlock) {
    observerFlags = observerFlags | kCFRunLoopBeforeWaiting;
  }

  // Order = LONG_MAX so it is serviced last after all other higher priority observers.
  // Let the other observers do their job before querying for idleness.
  CFRunLoopObserverRef observer =
      CFRunLoopObserverCreateWithHandler(NULL, observerFlags, true, LONG_MAX, observerBlock);
  CFRunLoopAddObserver(CFRunLoopGetMain(), observer, (CFStringRef)mode);
  if (!explicitDrainInMainRunLoop) {
    // A background caller doesn't run the main runloop itself, and the main runloop can leave
    // @c mode right after it was read, e.g. when UIKit pops UITrackingRunLoopMode. An observer
    // only in @c mode then never fires and the caller waits forever. The common modes include
    // the default mode and UITrackingRunLoopMode, so also observe them. CoreFoundation adds an
    // observer to a mode at most once, so it doesn't fire twice if @c mode is a common mode.
    CFRunLoopAddObserver(CFRunLoopGetMain(), observer, kCFRunLoopCommonModes);
  }
  return observer;
}

/**
 * Create and return a wake up timer in @c mode. Will not add a timer if @c maxSleepInterval
 * is 0. The wake up timer will fire every @c maxSleepInterval to keep the runloop from sleeping
 * more than @c maxSleepInterval while running in @c mode.
 *
 * @param mode                       The mode that the timer should be added to.
 * @param explicitDrainInMainRunLoop Whether the main runloop will be drained explicitly. If not,
 *                                   the timer is also added to the common modes.
 *
 * @return The registered timer or @c nil if no timer was added to @c mode.
 */
- (CFRunLoopTimerRef)grey_setupWakeUpTimerInMode:(NSString *)mode
                      explicitDrainInMainRunLoop:(BOOL)explicitDrainInMainRunLoop {
  if (_maxSleepInterval > 0) {
    CFRunLoopTimerRef timer = CFRunLoopTimerCreateWithHandler(
        kCFAllocatorDefault, CFAbsoluteTimeGetCurrent() + _maxSleepInterval, _maxSleepInterval, 0,
        0, gNoopTimerHandler);
    CFRunLoopAddTimer(CFRunLoopGetMain(), timer, (CFStringRef)mode);
    if (!explicitDrainInMainRunLoop) {
      // See grey_setupObserverInMode:withBeforeSourcesBlock:beforeWaitingBlock:
      // explicitDrainInMainRunLoop:.
      CFRunLoopAddTimer(CFRunLoopGetMain(), timer, kCFRunLoopCommonModes);
    }
    return timer;
  } else {
    return NULL;
  }
}

/**
 * Remove @c observer from @c mode and the common modes, and then release it.
 *
 * @param observer The observer to be removed and released.
 * @param mode     The mode from which the observer should be removed.
 */
- (void)grey_teardownObserver:(CFRunLoopObserverRef)observer inMode:(NSString *)mode {
  if (observer) {
    CFRunLoopRemoveObserver(CFRunLoopGetMain(), observer, (CFStringRef)mode);
    // A no-op if the observer was only added to @c mode.
    CFRunLoopRemoveObserver(CFRunLoopGetMain(), observer, kCFRunLoopCommonModes);
    CFRelease(observer);
  }
}

/**
 * Remove @c timer from @c mode and the common modes, and then release it.
 *
 * @param timer The time to be removed and released.
 * @param mode  The mode from which the timer should be removed.
 */
- (void)grey_teardownTimer:(CFRunLoopTimerRef)timer inMode:(NSString *)mode {
  if (timer) {
    CFRunLoopRemoveTimer(CFRunLoopGetMain(), timer, (CFStringRef)mode);
    // A no-op if the timer was only added to @c mode.
    CFRunLoopRemoveTimer(CFRunLoopGetMain(), timer, kCFRunLoopCommonModes);
    CFRelease(timer);
  }
}

/**
 * @param time The point in time to measure against.
 *
 * @return The time in seconds from now until @c time.
 */
- (CFTimeInterval)grey_secondsUntilTime:(CFTimeInterval)time {
  return time - CACurrentMediaTime();
}

/**
 * @return The active mode for the main runloop.
 */
- (NSString *)grey_activeRunLoopMode {
  NSString *activeRunLoopMode = [UIApplication.sharedApplication grey_activeRunLoopMode];
  if (!activeRunLoopMode) {
    // If UIKit does not have any modes on its runloop stack, then consider the default
    // runloop mode as the active mode. We do not use the current runloop mode because if this
    // spinner is nested within another spinner, we could get stuck spinning the runloop in a
    // mode that was active but shouldn't be anymore.
    // TODO: Do better than just always using the default runloop mode.
    activeRunLoopMode = NSDefaultRunLoopMode;
  }
  return activeRunLoopMode;
}

#pragma mark - Getters and Setters

- (void)setMaxSleepInterval:(CFTimeInterval)maxSleepInterval {
  GREYFatalAssertWithMessage(maxSleepInterval >= 0,
                             @"Maximum sleep interval must be non-negative.");
  _maxSleepInterval = maxSleepInterval;
}

- (void)setTimeout:(CFTimeInterval)timeout {
  GREYFatalAssertWithMessage(timeout >= 0, @"Timeout must be non-negative.");
  _timeout = timeout;
}

@end
