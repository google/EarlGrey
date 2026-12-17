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

#import "GREYTouchInjector.h"

#import <QuartzCore/QuartzCore.h>
#include <float.h>  // IWYU pragma: no_include "__float_float.h"
#include <mach/mach_time.h>
#include <objc/runtime.h>
#include <stddef.h>

#import "GREYIOHIDEventTypes.h"
#import "GREYRunLoopSpinner.h"
#import "GREYFatalAsserts.h"
#import "GREYThrowDefines.h"
#import "GREYTouchInfo.h"
#import "GREYConstants.h"
#import "GREYLogger.h"

/**
 * The time interval between frames, assuming a frame rate of 120 FPS.
 */
static const NSTimeInterval kTouchInjectFramerateInv = 1 / 120.0;

/**
 * The time interval after the last touch injection.
 */
static const NSTimeInterval kDelayAfterLastTouchEvent = kTouchInjectFramerateInv;

/**
 * Protocol for accessing _HitTestContext's private contextWithPoint:radius: method.
 * Required to access the UIResponder that should be used for touch injection for SwiftUI elements
 * in iOS 18+.
 */
@protocol _PrivateHitTestContext
+ (id)contextWithPoint:(struct CGPoint)arg1 radius:(double)arg2;
@end

/**
 * Protocol for accessing the UIResponder's private hitTest method.
 * Required to access the UIResponder that should be used for touch injection for SwiftUI elements
 * in iOS 18+.
 */
@protocol _PrivateUIResponder
- (id)_hitTestWithContext:(id)arg1;
@end

/**
 * The minimal delay between any two touch events.
 *
 * Depends on weather the `fast_tap_events` environment variable exists, it could be zero or
 * `kTouchInjectFramerateInv`.
 */
static NSTimeInterval MinimumDelayBetweenTouchEvents(void) {
  static NSTimeInterval minimumDelay;
  static dispatch_once_t dispatch_once_predicate;
  dispatch_once(&dispatch_once_predicate, ^(void) {
    NSDictionary<NSString *, NSString *> *env = NSProcessInfo.processInfo.environment;
    minimumDelay = env[kFastTapEnvironmentVariableName] ? 0.0 : kTouchInjectFramerateInv;
  });
  return minimumDelay;
}

/**
 * Returns the adjusted `touchInfo.deliveryTimeDeltaSinceLastTouch` so it's greater than or equal to
 * the minimum delay.
 *
 * @see MinimumDelayBetweenTouchEvents()
 */
static NSTimeInterval AdjustedDeliveryTimeDelta(GREYTouchInfo *touchInfo) {
  NSTimeInterval minimumDelay = MinimumDelayBetweenTouchEvents();
  NSTimeInterval originalDelta = touchInfo.deliveryTimeDeltaSinceLastTouch;
  return originalDelta >= minimumDelay ? originalDelta : minimumDelay;
}

@implementation GREYTouchInjector {
  // Window to which touches will be delivered.
  UIWindow *_window;
  // A dispatch queue to synchronize the adding of any touches.
  dispatch_queue_t _enqueuedTouchQueue;
  // Touch objects created to start the touch sequence for every
  // touch points. It stores one UITouch object for each finger
  // in a touch event.
  NSMutableArray<UITouch *> *_ongoingTouches;
  // List of objects that aid in creation of UITouches.
  // Note, access to this needs to be dispatched to @c _enqueuedTouchQueue.
  NSMutableArray<GREYTouchInfo *> *_enqueuedTouchInfoList;
#if defined(__IPHONE_18_0) && __IPHONE_OS_VERSION_MAX_ALLOWED >= __IPHONE_18_0
  // Tracks touches whose responder was assigned via the UIView-to-SwiftUI fallback on touch start.
  // Setting a non-UIView responder clears touch.view on iOS 18+, so follow-up phases skip setView:
  // to avoid overwriting the initial responder.
  NSHashTable<UITouch *> *_viewFallbackTouches;
#endif
}

- (instancetype)initWithWindow:(UIWindow *)window {
  GREYThrowOnNilParameter(window);

  self = [super init];
  if (self) {
    _window = window;
    _ongoingTouches = [[NSMutableArray alloc] init];
    _enqueuedTouchQueue =
        dispatch_queue_create("com.google.earlgrey.TouchQueue", DISPATCH_QUEUE_SERIAL);
    _enqueuedTouchInfoList = [[NSMutableArray alloc] init];
#if defined(__IPHONE_18_0) && __IPHONE_OS_VERSION_MAX_ALLOWED >= __IPHONE_18_0
    _viewFallbackTouches =
        [NSHashTable hashTableWithOptions:NSPointerFunctionsWeakMemory |
                                          NSPointerFunctionsObjectPointerPersonality];
#endif
  }
  return self;
}

- (void)enqueueTouchInfoForDelivery:(GREYTouchInfo *)touchInfo {
  dispatch_sync(_enqueuedTouchQueue, ^{
    [self->_enqueuedTouchInfoList addObject:touchInfo];
  });
}

- (void)waitUntilAllTouchesAreDeliveredWithTimeout:(NSTimeInterval)timeout {
  [self waitUntilAllTouchesAreDeliveredWithTimeout:timeout finalTouchHandler:nil];
}

- (NSException *)waitUntilAllTouchesAreDeliveredWithTimeout:(NSTimeInterval)timeout
                                          finalTouchHandler:(dispatch_block_t)finalTouchHandler {
  __block NSArray<GREYTouchInfo *> *enqueuedTouches = nil;
  dispatch_sync(_enqueuedTouchQueue, ^{
    enqueuedTouches = [self->_enqueuedTouchInfoList copy];
  });

  NSException *finalTouchHandlerException = [self grey_deliverTouches:enqueuedTouches
                                                              timeout:timeout
                                                    finalTouchHandler:finalTouchHandler];

  __block BOOL touchesAddedAfterInjectionStarted = NO;
  dispatch_sync(_enqueuedTouchQueue, ^{
    touchesAddedAfterInjectionStarted =
        ![self->_enqueuedTouchInfoList isEqualToArray:enqueuedTouches];
    [self->_enqueuedTouchInfoList removeAllObjects];
  });
  GREYThrowOnFailedConditionWithMessage(!touchesAddedAfterInjectionStarted,
                                        @"New touches were enqueued while injecting touches.");
  return finalTouchHandlerException;
}

/**
 * Delivers @c touchesList on the main thread, calling @c finalTouchHandler (if non-nil) immediately
 * before the last touch is injected.
 *
 * @return The exception raised by @c finalTouchHandler, if any.
 */
- (NSException *)grey_deliverTouches:(NSArray<GREYTouchInfo *> *)touchesList
                             timeout:(NSTimeInterval)timeout
                   finalTouchHandler:(dispatch_block_t)finalTouchHandler {
  if (touchesList.count == 0) {
    return nil;
  }
  GREYTouchInfo *finalTouchInfo = touchesList.lastObject;
  __block NSException *finalTouchHandlerException = nil;

  dispatch_semaphore_t waitTouches = dispatch_semaphore_create(0);
  dispatch_queue_t touchQueue = dispatch_get_main_queue();

  NSEnumerator<GREYTouchInfo *> *touchEnumerator = [touchesList objectEnumerator];
  __block GREYTouchInfo *touchInfo = touchEnumerator.nextObject;
  __weak __block void (^weakTouchProcessBlock)(void);
  void (^touchProcessBlock)(void) = ^{
    void (^strongTouchProcessBlock)(void) = weakTouchProcessBlock;
    // If the parent method times out and returns, it will effectively stop this block execution
    // by releasing the strong reference.
    if (!strongTouchProcessBlock) {
      return;
    }

    if (!touchInfo) {
      dispatch_semaphore_signal(waitTouches);
    } else {
      do {
        if (finalTouchHandler && touchInfo == finalTouchInfo) {
          @try {
            finalTouchHandler();
          } @catch (NSException *exception) {
            finalTouchHandlerException = exception;
          }
        }
        NSException *injectException;
        if (![self grey_injectTouches:touchInfo
                       ongoingTouches:self->_ongoingTouches
                            exception:&injectException]) {
          dispatch_semaphore_signal(waitTouches);
          [injectException raise];
        } else {
          touchInfo = touchEnumerator.nextObject;
        }
      } while (touchInfo && AdjustedDeliveryTimeDelta(touchInfo) <= 0.0);

      NSTimeInterval deliveryTimeDeltaSinceLastTouch =
          touchInfo ? AdjustedDeliveryTimeDelta(touchInfo) : kDelayAfterLastTouchEvent;
      dispatch_time_t nextDeliverTime = dispatch_time(
          DISPATCH_TIME_NOW, (int64_t)(deliveryTimeDeltaSinceLastTouch * NSEC_PER_SEC));
      dispatch_after(nextDeliverTime, touchQueue, strongTouchProcessBlock);
    }
  };
  // Move the receiveHandler block to the heap by explicitly copying before assigning it to the
  // weak pointer as in the latest clang compiler, it's possible the weak pointer can be invalid if
  // the block hasn't been moved to the heap in time.
  // https://reviews.llvm.org/D58514
  touchProcessBlock = [touchProcessBlock copy];
  weakTouchProcessBlock = touchProcessBlock;

  NSTimeInterval deliveryTimeDeltaBeforeFirstTouch = AdjustedDeliveryTimeDelta(touchInfo);
  dispatch_time_t firstDeliverTime =
      dispatch_time(DISPATCH_TIME_NOW, (int64_t)(deliveryTimeDeltaBeforeFirstTouch * NSEC_PER_SEC));
  dispatch_after(firstDeliverTime, touchQueue, touchProcessBlock);

  // Now wait for it to finish.
  if (![NSThread isMainThread]) {
    dispatch_time_t waitTimeout =
        dispatch_time(DISPATCH_TIME_NOW, (int64_t)(timeout * NSEC_PER_SEC));
    if (dispatch_semaphore_wait(waitTouches, waitTimeout) != 0) {
      GREYLog(@"Waiting on the touches to be delivered timed out.");
    }
  } else {
    // Spin the runloop if it waits on the main thread.
    // There can be cases where the injection happens on the main thread so the code can handle
    // synchronization or access the UI element in a more elegant and reliable way, i.e.
    // GREYSlideAction.
    GREYRunLoopSpinner *runLoopSpinner = [[GREYRunLoopSpinner alloc] init];
    runLoopSpinner.timeout = timeout;
    runLoopSpinner.minRunLoopDrains = 0;
    runLoopSpinner.maxSleepInterval = DBL_MAX;
    [runLoopSpinner spinWithStopConditionBlock:^BOOL {
      return dispatch_semaphore_wait(waitTouches, DISPATCH_TIME_NOW) == 0;
    }];
  }
  return finalTouchHandlerException;
}

#pragma mark - Private Injecting touches API's

#if defined(__IPHONE_18_0) && __IPHONE_OS_VERSION_MAX_ALLOWED >= __IPHONE_18_0
static NSString *const kSwiftUIAccessibilityNodeClassName = @"SwiftUI.AccessibilityNode";
#endif

/**
 * Returns the SwiftUI specific @c UIResponder for @c element.
 *
 * For iOS 18+ Swift UI, the responder needs to be set to the UITouch event that's not always
 * the view. Using private _hitTestWithContext: method to retrieve the responder.
 *
 * See b/347429266 for more details.
 * @param element The element to retrieve the responder for.
 * @param location The location of the tap.
 *
 * @return The @c UIResponder&GestureRecognizerContainer for a given @c element at @c location.
 */
+ (id)grey_gestureContainerWithElement:(id _Nullable)element atLocation:(CGPoint)location {
  id responder;
#if defined(__IPHONE_18_0) && __IPHONE_OS_VERSION_MAX_ALLOWED >= __IPHONE_18_0
  if (![element isKindOfClass:NSClassFromString(kSwiftUIAccessibilityNodeClassName)]) {
    return responder;
  }
  if (![element respondsToSelector:@selector(accessibilityContainer)]) {
    return responder;
  }
  id container = [element accessibilityContainer];

  // _UIHitTestContext is a private class for an object used in UIResponder's
  // method that can retrieve the UIResponder for a given point:
  // `_hitTestWithContext:` returning @c UIResponder&UIGestureRecognizerContainer.
  id context = [NSClassFromString(@"_UIHitTestContext") contextWithPoint:location radius:1.0];
  // We need to walk up the accessibility container chain until we find the one that
  // can retrieve the responder.
  while (!responder && container) {
    if (@available(iOS 27, *)) {
      // Stop before crossing UICollectionView/UITableView boundaries so default-styled List rows
      // rely on UIKit cell selection instead of picking up an outer SwiftUI gesture.
      if ([container isKindOfClass:[UICollectionView class]] ||
          [container isKindOfClass:[UITableView class]]) {
        break;
      }
    }
    if ([container respondsToSelector:NSSelectorFromString(@"_hitTestWithContext:")]) {
      responder = [container _hitTestWithContext:context];
    }
    if (@available(iOS 27, *)) {
      // Stop after querying UIHostingView so elements hosted directly inside it still resolve
      // their SwiftUI gesture responder without walking past into ancestor hosting views.
      if (!responder && [NSStringFromClass([container class]) containsString:@"UIHostingView"]) {
        break;
      }
    }
    container = [container accessibilityContainer];
  }
#endif
  return responder;
}

/**
 * Returns the SwiftUI gesture container @c UIResponder for @c view at @c location in window
 * coordinates.
 *
 * When a test targets a UIKit wrapper view (such as a @c UICollectionViewCell) embedding a SwiftUI
 * hosting view, @c touchInfo.element is a @c UIView rather than a @c SwiftUI.AccessibilityNode.
 * Walking up from the hit-tested @c touch.view locates the enclosing SwiftUI hosting view so its
 * private @c _hitTestWithContext: can supply the SwiftUI gesture responder without hijacking UIKit
 * controls, text views, list rows, or views with their own UIKit gesture recognizers.
 *
 * @param view     The hit-tested @c UIView for the touch.
 * @param location The touch location in window coordinates.
 *
 * @return The SwiftUI gesture container @c UIResponder if found, or @c nil otherwise.
 */
+ (id)grey_gestureContainerForView:(UIView *_Nullable)view atLocation:(CGPoint)location {
  id responder = nil;
#if defined(__IPHONE_18_0) && __IPHONE_OS_VERSION_MAX_ALLOWED >= __IPHONE_18_0
  if (!view) {
    return nil;
  }
  Class hitTestContextClass = NSClassFromString(@"_UIHitTestContext");
  SEL contextSelector = NSSelectorFromString(@"contextWithPoint:radius:");
  SEL hitTestSelector = NSSelectorFromString(@"_hitTestWithContext:");
  if (![hitTestContextClass respondsToSelector:contextSelector]) {
    return nil;
  }

  UIView *currentView = view;
  while (currentView) {
    NSString *className = NSStringFromClass([currentView class]);
    // Check SwiftUI hosting views before gestureRecognizers because hosting views carry their own
    // gesture recognizers on iOS 26+.
    if ([className containsString:@"_UIHostingView"] ||
        [className containsString:@"UIHostingContentView"]) {
      if ([currentView respondsToSelector:hitTestSelector]) {
        id context = [(id)hitTestContextClass contextWithPoint:location radius:1.0];
        if (context) {
          id candidate = [(id<_PrivateUIResponder>)currentView _hitTestWithContext:context];
          // Only override touch responder for non-UIView SwiftUI gesture containers; UIKit views
          // already handle responder routing natively via touch.view.
          if (candidate && ![candidate isKindOfClass:[UIView class]]) {
            responder = candidate;
          }
        }
      }
      break;
    }
    if ([currentView isKindOfClass:[UIControl class]] ||
        [currentView isKindOfClass:[UITextView class]] ||
        [currentView isKindOfClass:[UICollectionView class]] ||
        [currentView isKindOfClass:[UITableView class]] ||
        currentView.gestureRecognizers.count > 0) {
      break;
    }
    currentView = currentView.superview;
  }
#endif
  return responder;
}

/**
 * Takes a GREYTouchInfo object and converts it into a UITouch. Also adds the newly created
 * touch object and adds it to an array of ongoing touches.
 *
 * @param touchInfo The info that is used to create the UITouch.
 * @param event     The UIEvent for the touches injected.
 */
- (void)grey_updateUITouchObjectsFromTouchInfo:(GREYTouchInfo *)touchInfo
                                ongoingTouches:(NSMutableArray<UITouch *> *)ongoingTouches
                                     withEvent:(UIEvent *)event {
  GREYFatalAssertMainThread();
  BOOL shouldCreateTouchObjects = (ongoingTouches.count == 0);

  for (NSUInteger i = 0; i < [touchInfo.points count]; i++) {
    CGPoint touchPoint = [[touchInfo.points objectAtIndex:i] CGPointValue];

    UITouch *touch;
    if (shouldCreateTouchObjects) {
      // These values are obtained by running an app on the simulator, manually touching the screen
      // and inspecting the values of the touch object that's created.
      touch = [[UITouch alloc] init];
      [touch setWindow:_window];
      if (@available(iOS 14.0, *)) {
#if defined(__IPHONE_14_0) && __IPHONE_OS_VERSION_MAX_ALLOWED >= __IPHONE_14_0
        [touch _setIsTapToClick:YES];
#endif
      } else {
        [touch setIsTap:YES];
      }
      [touch setTapCount:touchInfo.tapCount];
      [touch setIsDelayed:NO];
      [touch _setPathIndex:1];
      [touch _setPathIdentity:2];
      if ([touch respondsToSelector:@selector(_setSenderID:)]) {
        [touch _setSenderID:0x0acefade00000002 /* value sourced from trial run on simulator */];
      }
      UIView *touchView = [_window hitTest:touchPoint withEvent:event];
      [touch setView:touchView];
      SetTouchFlagPropertyInUITouch(touch);
      [ongoingTouches addObject:touch];
    } else {
      touch = ongoingTouches[i];
      BOOL hasViewFallbackResponder = NO;
#if defined(__IPHONE_18_0) && __IPHONE_OS_VERSION_MAX_ALLOWED >= __IPHONE_18_0
      hasViewFallbackResponder = [_viewFallbackTouches containsObject:touch];
#endif
      if (!touch.view && !hasViewFallbackResponder) {
        [touch setView:[_window hitTest:touchPoint withEvent:event]];
      }
    }

#if defined(__IPHONE_18_0) && __IPHONE_OS_VERSION_MAX_ALLOWED >= __IPHONE_18_0
    if (touchInfo.element) {
      id responder = [[self class] grey_gestureContainerWithElement:touchInfo.element
                                                         atLocation:touchPoint];
      if (!responder && shouldCreateTouchObjects && touch.view &&
          ![touchInfo.element
              isKindOfClass:NSClassFromString(kSwiftUIAccessibilityNodeClassName)]) {
        responder = [[self class] grey_gestureContainerForView:touch.view atLocation:touchPoint];
        if (responder) {
          [_viewFallbackTouches addObject:touch];
        }
      }
      if (responder) {
        [touch _setResponder:responder];
      }
    }
#endif

    // Set phase appropriate values.
    [touch setPhase:touchInfo.phase];
    [touch _setLocationInWindow:touchPoint resetPrevious:(touchInfo.phase == UITouchPhaseBegan)];
  }
}

/**
 * Inject touches to the application.
 *
 * @param touchInfo      The info that is used to create the UITouch.
 * @param ongoingTouches The array of UITouches that are being injected.
 * @param exception      The exception if it fails to inject.
 *
 * @return @c YES if injection succeeds, @c NO otherwise.
 */
- (BOOL)grey_injectTouches:(GREYTouchInfo *)touchInfo
            ongoingTouches:(NSMutableArray<UITouch *> *)ongoingTouches
                 exception:(NSException **)exception {
  GREYFatalAssertMainThread();
  id injectionException;
  UITouchesEvent *event = [UIApplication.sharedApplication _touchesEvent];
  [self grey_updateUITouchObjectsFromTouchInfo:touchInfo
                                ongoingTouches:ongoingTouches
                                     withEvent:event];

  [event _clearTouches];

  CFTimeInterval touchDeliveryTime = CACurrentMediaTime();
  uint64_t deliveryTime = GetMachOTimeFromSeconds(touchDeliveryTime);

  IOHIDDigitizerEventMask fingerEventMask = FingerDigitizerEventMaskFromPhase(touchInfo.phase);
  // touch is 1 if finger is touching the screen.
  boolean_t isTouch =
      (touchInfo.phase != UITouchPhaseEnded) && (touchInfo.phase != UITouchPhaseCancelled) ? 1 : 0;

  IOHIDEventRef hidEvent = IOHIDEventCreateDigitizerEvent(
      kCFAllocatorDefault, deliveryTime, kIOHIDDigitizerTransducerTypeHand, 1, 2, fingerEventMask,
      0, 0, 0, 0, 0, 0, isTouch, isTouch, kIOHIDEventOptionNone);

#if TARGET_IPHONE_SIMULATOR
  IOHIDEventSetIntegerValue(hidEvent, kIOHIDEventFieldDigitizerIsDisplayIntegrated, 1);
#else
  IOHIDEventSetIntegerValue(hidEvent, kIOHIDEventFieldDigitizerIsDisplayIntegrated, 0);
#endif

  for (NSUInteger i = 0; i < touchInfo.points.count; i++) {
    CGPoint touchPoint = [[touchInfo.points objectAtIndex:i] CGPointValue];
    IOHIDEventRef fingerEvent = IOHIDEventCreateDigitizerFingerEvent(
        kCFAllocatorDefault, deliveryTime, 1, 2, fingerEventMask, touchPoint.x, touchPoint.y, 0, 0,
        0, isTouch, isTouch, kIOHIDEventOptionNone);

#if TARGET_IPHONE_SIMULATOR
    IOHIDEventSetIntegerValue(fingerEvent, kIOHIDEventFieldDigitizerIsDisplayIntegrated, 1);
#else
    IOHIDEventSetIntegerValue(fingerEvent, kIOHIDEventFieldDigitizerIsDisplayIntegrated, 0);
#endif
    IOHIDEventAppendEvent(hidEvent, fingerEvent, 0);
    CFRelease(fingerEvent);

    UITouch *currentTouch = ongoingTouches[i];
    [currentTouch setTimestamp:touchDeliveryTime];
    if ([currentTouch respondsToSelector:@selector(_setHidEvent:)]) {
      [currentTouch _setHidEvent:fingerEvent];
    }
    [event _addTouch:currentTouch forDelayedDelivery:NO];
  }
  [event _setHIDEvent:hidEvent];
  CFRelease(hidEvent);

  @try {
    // Adds an autorelease pool just like the system does around event interacton.
    @autoreleasepool {
      [UIApplication.sharedApplication sendEvent:event];
    }
  } @catch (id exception) {
    injectionException = exception;
  } @finally {
    [event _setHIDEvent:NULL];
  }
  return !injectionException;
}

/**
 * @return event mask for the provided touch phase.
 */
static inline IOHIDDigitizerEventMask FingerDigitizerEventMaskFromPhase(UITouchPhase phase) {
  IOHIDDigitizerEventMask eventMask = 0;
  if (phase != UITouchPhaseCancelled && phase != UITouchPhaseBegan && phase != UITouchPhaseEnded &&
      phase != UITouchPhaseStationary) {
    eventMask |= kIOHIDDigitizerEventPosition;
  }
  if (phase == UITouchPhaseBegan || phase == UITouchPhaseEnded || phase == UITouchPhaseCancelled) {
    eventMask |= (kIOHIDDigitizerEventTouch | kIOHIDDigitizerEventRange);
  }
  if (phase == UITouchPhaseCancelled) {
    eventMask |= kIOHIDDigitizerEventCancel;
  }
  return eventMask;
}

/**
 * @return Converts @c seconds to mach-o time type.
 */
static inline uint64_t GetMachOTimeFromSeconds(CFTimeInterval seconds) {
  mach_timebase_info_data_t info;
  kern_return_t retVal = mach_timebase_info(&info);
  if (retVal != KERN_SUCCESS) {
    NSCAssert(NO, @"mach_timebase_info failed with kern return val: %d", retVal);
  }
  uint64_t nanosecs = (uint64_t)(seconds * NSEC_PER_SEC);
  uint64_t time = (nanosecs / info.numer) * info.denom;
  return time;
}

/**
 * For iOS 14+, sets on the first _firstTouchForView property on the touchFlags struct of a UITouch.
 *
 * @note We are trying to modify a value in the UITouchFlags struct over here. If we try to obtain
 *       the entire struct and get / set it, then we run the chance of setting over the size of the
 *       struct, leading to corruption in the memory beyond the after the struct's memory. If this
 *       happens, then we get a crash on dealloc when the memory is deallocated with the
 *       objc.cxx_descruct call. Hence, only the minimum amount required, a 1 byte char is set in
 *       the UITouchFlags struct denoting the _firstTouchForView property which we need.
 *
 * @param touch The UITouch being updated.
 */
static inline void SetTouchFlagPropertyInUITouch(UITouch *touch) {
  typedef UITouchFlags (*UITouchFlagsGetVariableFunction)(id object, Ivar ivar);
  typedef void (*UITouchSetVariableFunction)(id object, Ivar ivar, UITouchFlags flags);
#pragma clang diagnostic push
#pragma clang diagnostic ignored "-Wcast-function-type-mismatch"
  UITouchFlagsGetVariableFunction getTouchFlagsFunction =
      (UITouchFlagsGetVariableFunction)object_getIvar;
  UITouchSetVariableFunction setTouchFlagsFunction =
      (UITouchSetVariableFunction)(void *)object_setIvar;
#pragma clang diagnostic pop
  Ivar touchflags = class_getInstanceVariable([UITouch class], "_touchFlags");

  UITouchFlags flags = getTouchFlagsFunction(touch, touchflags);
  flags._firstTouchForView = 1;

  setTouchFlagsFunction(touch, touchflags, flags);
}

@end
