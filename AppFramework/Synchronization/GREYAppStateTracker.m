//
// Copyright 2017 Google Inc.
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

#import "GREYAppStateTracker.h"

#import <UIKit/UIKit.h>

#include <objc/runtime.h>
#include <pthread.h>

#import "NSObject+GREYApp.h"
#import "GREYAppStateTrackerObject.h"
#import "GREYObjectDeallocationTracker.h"
#import "GREYFatalAsserts.h"
#import "GREYAppState.h"
#import "GREYConfigKey.h"
#import "GREYConfiguration.h"
#import "GREYAppleInternals.h"
#import "GREYLogger.h"

/**
 * Enum to specify the type of operation that is being performed on an object.
 */
typedef NS_ENUM(NSUInteger, GREYStateOperation) {
  kGREYTrackState,
  kGREYUnTrackState,
  kGREYClearState
};

/**
 * Lock protecting object state map.
 */
static pthread_mutex_t gStateLock = PTHREAD_RECURSIVE_MUTEX_INITIALIZER;

/**
 * The number of app states that exist. Used as a hint in creating @c _stateDictionary.
 */
static const unsigned short kNumGREYAppStates = 13;

/**
 * Maximum number of synchronous layout invalidations permitted for a single view or layer
 * before the main dispatch queue drains once. Exceeding this count within a single runloop turn
 * indicates a synchronous layout feedback loop (such as UIObservationTracking [viewDidLayout]
 * invalidations inside CA::Layer::layout_if_needed).
 */
static const NSUInteger kGREYMaxSynchronousDrawLayoutPassesPerMainQueueDrain = 256;

@interface GREYAppStateTracker () <GREYObjectDeallocationTrackerDelegate>

- (void)grey_trackPendingActivationForScene:(UIScene *)scene API_AVAILABLE(ios(13.0), tvos(13.0));
- (void)grey_untrackPendingActivationForScene:(UIScene *)scene API_AVAILABLE(ios(13.0), tvos(13.0));
- (void)grey_untrackPendingActivationForSceneLocked:(UIScene *)scene
    API_AVAILABLE(ios(13.0), tvos(13.0));
- (GREYAppState)grey_effectiveStateReconcilingScenes:(BOOL)reconcile;

@end

/**
 * @return @c YES if @c object is an application @c UIWindowScene.
 */
API_AVAILABLE(ios(13.0), tvos(13.0))
static BOOL IsApplicationWindowScene(id object) {
  if (![object isKindOfClass:[UIWindowScene class]]) {
    return NO;
  }
  UIWindowScene *windowScene = (UIWindowScene *)object;
  return [windowScene.session.role isEqualToString:UIWindowSceneSessionRoleApplication];
}

/**
 * @return @c YES if any connected application @c UIWindowScene (excluding @c skippedScenes that
 *         were already verified non-active in the same poll) is currently foreground-active.
 */
API_AVAILABLE(ios(13.0), tvos(13.0))
static BOOL HasActiveApplicationWindowScene(NSArray<UIScene *> *skippedScenes) {
  for (UIScene *scene in UIApplication.sharedApplication.connectedScenes) {
    BOOL alreadyChecked = NO;
    for (UIScene *skipped in skippedScenes) {
      if (skipped == scene) {
        alreadyChecked = YES;
        break;
      }
    }
    if (!alreadyChecked && IsApplicationWindowScene(scene) &&
        scene.activationState == UISceneActivationStateForegroundActive) {
      return YES;
    }
  }
  return NO;
}

/**
 * @return @c YES if SpringBoard is currently presenting a system alert that keeps the app scene in
 *         @c UISceneActivationStateForegroundInactive until dismissed.
 *
 * @note On iOS 27 Simulator, @c -[UIApplication _isSpringBoardShowingAnAlert] stays @c NO even
 *       while a system permission dialog is visible, and UIKit provides no alternative in-process
 *       signal. Tests dismissing launch-time system alerts on iOS 27 Simulator should wrap
 *       @c grey_acceptSystemDialogWithError: in unsynchronized @c XCTAssert* calls (rather than
 *       @c GREYAssert*, which drains idle first) or ignore @c kGREYPendingSceneActivation via
 *       @c kGREYConfigKeyIgnoreAppStates.
 */
static BOOL IsSpringBoardShowingSystemAlert(void) {
#if TARGET_OS_IOS
  UIApplication *application = UIApplication.sharedApplication;
  if (![application respondsToSelector:@selector(_isSpringBoardShowingAnAlert)]) {
    return NO;
  }
  return [application _isSpringBoardShowingAnAlert];
#else
  return NO;
#endif  // TARGET_OS_IOS
}

/**
 * Registers process-wide @c UIScene lifecycle observers before @c UIApplicationMain so cold-launch
 * and background-to-foreground scene activation transitions are tracked even before any test
 * interaction accesses @c GREYAppStateTracker.
 */
__attribute__((constructor)) static void RegisterSceneLifecycleHooks(void) {
  @autoreleasepool {
    if (@available(iOS 13.0, tvOS 13.0, *)) {
      NSNotificationCenter *defaultCenter = [NSNotificationCenter defaultCenter];
      [defaultCenter
          addObserverForName:UISceneWillEnterForegroundNotification
                      object:nil
                       queue:nil
                  usingBlock:^(NSNotification *note) {
                    if (!IsApplicationWindowScene(note.object)) {
                      return;
                    }
                    UIWindowScene *scene = (UIWindowScene *)note.object;
                    if (scene.activationState != UISceneActivationStateForegroundActive) {
                      [[GREYAppStateTracker sharedInstance]
                          grey_trackPendingActivationForScene:scene];
                    }
                  }];
      NSArray<NSNotificationName> *completionNotifications = @[
        UISceneDidActivateNotification,
        UISceneDidEnterBackgroundNotification,
        UISceneDidDisconnectNotification,
      ];
      for (NSNotificationName name in completionNotifications) {
        [defaultCenter addObserverForName:name
                                   object:nil
                                    queue:nil
                               usingBlock:^(NSNotification *note) {
                                 if (![note.object isKindOfClass:[UIScene class]]) {
                                   return;
                                 }
                                 [[GREYAppStateTracker sharedInstance]
                                     grey_untrackPendingActivationForScene:(UIScene *)note.object];
                               }];
      }
    }
  }
}

@implementation GREYAppStateTracker {
  /**
   * Stores the GREYAppStateTrackerObjects that are being used to track objects.
   */
  NSMutableSet<GREYAppStateTrackerObject *> *_externalTrackerObjects;
  /**
   * Weak pointer-identity table of scenes currently tracked for @c kGREYPendingSceneActivation.
   * Access should be guarded by @c gStateLock lock.
   */
  NSHashTable<id> *_pendingActivationScenes;
  /**
   * The current state of the app. Access should be guarded by @c gStateLock lock.
   */
  GREYAppState _currentState;
  /**
   * A dictionary that maps the state to the number of objects that are currently in that state.
   * Access should be guarded by @c gStateLock lock.
   */
  NSMutableDictionary<NSNumber *, NSNumber *> *_stateDictionary;
  /**
   * A BOOL denoting if the verbose logs for the app state tracker should be printed.
   */
  BOOL _printAppStateTrackerLogs;
}

+ (instancetype)sharedInstance {
  static GREYAppStateTracker *instance = nil;
  static dispatch_once_t token = 0;
  dispatch_once(&token, ^{
    instance = [[GREYAppStateTracker alloc] initOnce];
  });
  return instance;
}

/**
 * Initializes the state tracker. Not thread-safe. Must be invoked under a race-free synchronized
 * environment by the caller.
 *
 * @return The initialized instance.
 */
- (instancetype)initOnce {
  self = [super init];
  if (self) {
    _currentState = kGREYIdle;
    _externalTrackerObjects = [[NSMutableSet alloc] init];
    _pendingActivationScenes = [[NSHashTable alloc]
        initWithOptions:NSPointerFunctionsWeakMemory | NSPointerFunctionsObjectPointerPersonality
               capacity:2];
    _stateDictionary = [[NSMutableDictionary alloc] initWithCapacity:kNumGREYAppStates];
    if (GREYVerboseLoggingEnabledForLevel(kGREYVerboseLogTypeAppState)) {
      _printAppStateTrackerLogs = YES;
    }
  }
  return self;
}

- (GREYAppStateTrackerObject *)trackState:(GREYAppState)state forObject:(id)object {
  return [self changeState:state
                           usingOperation:kGREYTrackState
                                forObject:object
      orInternalObjectDeallocationTracker:nil
          orExternalAppStateTrackerObject:nil];
}

- (GREYAppStateTrackerObject *)trackStateUntilNextMainQueueDrain:(GREYAppState)state
                                                       forObject:(id)object {
  if (!object || state == kGREYIdle) {
    return nil;
  }
  __block GREYAppState stateToUntrack = kGREYIdle;
  GREYAppStateTrackerObject *trackerObject = [self performBlockInCriticalSection:^id {
    GREYAppStateTrackerObject *externalObject = [self trackState:state forObject:object];
    if (externalObject) {
      stateToUntrack = state & ~externalObject.pendingMainQueueUntrackState;
      externalObject.pendingMainQueueUntrackState |= stateToUntrack;
    }
    return externalObject;
  }];
  if (stateToUntrack != kGREYIdle && trackerObject) {
    dispatch_async(dispatch_get_main_queue(), ^{
      [self performBlockInCriticalSection:^id {
        trackerObject.pendingMainQueueUntrackState &= ~stateToUntrack;
        if (stateToUntrack & kGREYPendingDrawLayoutPass) {
          trackerObject.pendingMainQueueDrawLayoutPassCount = 0;
        }
        [self untrackState:stateToUntrack forObject:trackerObject];
        return nil;
      }];
    });
  }
  return trackerObject;
}

- (BOOL)trackDrawLayoutPassUntilNextMainQueueDrainForObject:(id)object {
  if (!object) {
    return YES;
  }
  BOOL isMainThread = [NSThread isMainThread];
  __block GREYAppState stateToUntrack = kGREYIdle;
  __block BOOL shouldInvokeOriginal = YES;
  GREYAppStateTrackerObject *trackerObject = [self performBlockInCriticalSection:^id {
    GREYAppStateTrackerObject *externalObject = [self trackState:kGREYPendingDrawLayoutPass
                                                       forObject:object];
    if (externalObject) {
      stateToUntrack = kGREYPendingDrawLayoutPass & ~externalObject.pendingMainQueueUntrackState;
      externalObject.pendingMainQueueUntrackState |= stateToUntrack;
      if (isMainThread) {
        externalObject.pendingMainQueueDrawLayoutPassCount += 1;
        if (externalObject.pendingMainQueueDrawLayoutPassCount >
            kGREYMaxSynchronousDrawLayoutPassesPerMainQueueDrain) {
          shouldInvokeOriginal = NO;
        }
      }
    }
    return externalObject;
  }];
  if (stateToUntrack != kGREYIdle && trackerObject) {
    dispatch_async(dispatch_get_main_queue(), ^{
      [self performBlockInCriticalSection:^id {
        trackerObject.pendingMainQueueUntrackState &= ~stateToUntrack;
        trackerObject.pendingMainQueueDrawLayoutPassCount = 0;
        [self untrackState:stateToUntrack forObject:trackerObject];
        return nil;
      }];
    });
  }
  return shouldInvokeOriginal;
}

- (void)untrackState:(GREYAppState)state forObject:(GREYAppStateTrackerObject *)object {
  [self changeState:state
                           usingOperation:kGREYUnTrackState
                                forObject:nil
      orInternalObjectDeallocationTracker:nil
          orExternalAppStateTrackerObject:object];
}

- (GREYAppState)currentState {
  return [[self performBlockInCriticalSection:^id {
    return @(self->_currentState);
  }] unsignedIntegerValue];
}

/**
 * @return A string description of current pending UI event state.
 */
- (NSString *)description {
  GREYAppState effectiveState = [self grey_effectiveStateReconcilingScenes:NO];
  NSMutableString *description = [[NSMutableString alloc] init];

  [self performBlockInCriticalSection:^id {
    [description appendString:StringFromAppState(effectiveState)];
    [description appendString:@"\n"];
    if (effectiveState != kGREYIdle) {
      for (GREYAppStateTrackerObject *object in self->_externalTrackerObjects) {
        GREYAppState objectState = object.state & effectiveState;
        if (objectState == kGREYIdle) {
          continue;
        }
        if (GREYVerboseLoggingEnabled()) {
          [description
              appendFormat:@"\n<%@> => %@ Verbose Log: state assignment call stack\n%@: %@",
                           object.objectDescription, StringFromAppState(objectState),
                           object.timeOfStateAssignment, object.stateAssignmentCallStack];
        } else {
          [description appendFormat:@"\n<%@> => %@ For more information, turn on verbose logging "
                                    @"(search for `GREYLogVerbose` for info) and rerun tests.",
                                    object.objectDescription, StringFromAppState(objectState)];
        }
      }
    }
    return nil;
  }];
  return description;
}

#pragma mark - GREYIdlingResource

- (BOOL)isIdleNow {
  return [self grey_effectiveStateReconcilingScenes:YES] == kGREYIdle;
}

- (NSString *)idlingResourceName {
  return NSStringFromClass([self class]);
}

- (NSString *)idlingResourceDescription {
  return [self description];
}

#pragma mark - Private

/**
 * @return A concatenated string describing each state that @c state represents.
 */
// LINT.IfChange
static NSString *StringFromAppState(GREYAppState state) {
  if (state == kGREYIdle) {
    return @"Idle";
  }

  NSMutableArray<NSString *> *eventStateString = [[NSMutableArray alloc] init];
  if (state & kGREYPendingViewsToAppear) {
    [eventStateString addObject:@"Waiting for viewDidAppear: call on the view controller. Please "
                                @"ensure that this view controller and its subclasses call "
                                @"through to their super's implementation."];
  }
  if (state & kGREYPendingViewsToDisappear) {
    [eventStateString addObject:@"Waiting for viewDidDisappear: call on the view controller. "
                                @"Please ensure that this view controller and it's subclasses call "
                                @"through to their super's implementation."];
  }
  if (state & kGREYPendingCAAnimation) {
    [eventStateString
        addObject:@"Waiting for Continuous CAAnimations to finish. These may be hidden or "
                  @"infinitely running spinners. It's best if these are individually turned on. "
                  @"For hidden animations, you can use kGREYConfigKeyIgnoreHiddenAnimations and "
                  @"kGREYConfigKeyAutoUntrackMDCActivityIndicators for spinners. You can also "
                  @"debug this using verbose logging in GREYLogger.h."];
  }
  if (state & kGREYPendingNetworkRequest) {
    NSString *stateMsg =
        [NSString stringWithFormat:@"Waiting for network requests to finish. By default, EarlGrey "
                                   @"tracks all network requests. To change this behavior, refer "
                                   @"to GREYConfiguration."];
    [eventStateString addObject:stateMsg];
  }
  if (state & kGREYPendingRootViewControllerToAppear) {
    [eventStateString addObject:@"Waiting for window's rootViewController to appear. "
                                @"This should happen in the next runloop drain after a window's "
                                @"state is changed to visible."];
  }
  if (state & kGREYPendingGestureRecognition) {
    [eventStateString addObject:@"Waiting for gesture recognizer to detect or fail an ongoing "
                                @"gesture."];
  }
  if (state & kGREYPendingUIScrollViewScrolling) {
    [eventStateString addObject:@"Waiting for UIScrollView to finish scrolling and come to "
                                @"standstill."];
  }
  if (state & kGREYPendingUIAnimation) {
    [eventStateString addObject:@"Waiting for UIAnimation to complete. This internal animation was "
                                @"triggered by UIKit and completes when -[UIAnimation markStop] "
                                @"is invoked."];
  }
  if (state & kGREYIgnoringSystemWideUserInteraction) {
    NSString *stateMsg =
        [NSString stringWithFormat:@"System wide interaction events are being ignored via %@. "
                                   @"Call %@ to enable interactions again.",
                                   NSStringFromSelector(@selector(beginIgnoringInteractionEvents)),
                                   NSStringFromSelector(@selector(endIgnoringInteractionEvents))];

    [eventStateString addObject:stateMsg];
  }
  if (state & kGREYPendingKeyboardTransition) {
    [eventStateString addObject:@"Waiting for keyboard transition to finish."];
  }
  if (state & kGREYPendingDrawLayoutPass) {
    [eventStateString addObject:@"Waiting for UIView's draw/layout pass to complete. A "
                                @"draw/layout pass normally completes in the next runloop drain."];
  }
  if (state & kGREYPendingScreenRotation) {
    [eventStateString addObject:@"Waiting for screen rotation to complete."];
  }
  if (state & kGREYPendingSceneActivation) {
    [eventStateString addObject:@"Waiting for UIScene to become foreground active."];
  }
  GREYFatalAssertWithMessage([eventStateString count] > 0,
                             @"Did we forget to describe some states?");
  return [eventStateString componentsJoinedByString:@"\n"];
}
// LINT.ThenChange(//depot/google3/third_party/objective_c/EarlGreyV2/CommonLib/Config/GREYAppState.h)

- (id)performBlockInCriticalSection:(id (^)(void))block {
  int lock = pthread_mutex_lock(&gStateLock);
  GREYFatalAssertWithMessage(lock == 0, @"Failed to lock.");
  id retVal = block();
  int unlock = pthread_mutex_unlock(&gStateLock);
  GREYFatalAssertWithMessage(unlock == 0, @"Failed to unlock.");

  return retVal;
}

- (GREYAppStateTrackerObject *)changeState:(GREYAppState)state
                            usingOperation:(GREYStateOperation)operation
                                 forObject:(id)object
       orInternalObjectDeallocationTracker:(GREYObjectDeallocationTracker *)internalObject
           orExternalAppStateTrackerObject:(GREYAppStateTrackerObject *)externalObject {
  // In some cases, the object, internalObject and externalObject are all nil. This happens when
  // we untrack objects which were never registered before. In that scenario, we simply return.
  // For example, setting a root view controller in the App Delegate calls the swizzled
  // implementation, which tries to untrack the existing root view controller that doesn't exist.
  if (!object && !externalObject && !internalObject) {
    return nil;
  }

  // Extract information to find out if it is a track call.
  BOOL track = (operation == kGREYTrackState);
  // When a untrack call is made then the @c object should be nil.
  GREYFatalAssertWithMessage(track || !object, @"Object is not nil when untracking");

  // When a clear state call is made then the @c state should be idle.
  GREYFatalAssertWithMessage(operation != kGREYClearState || state == kGREYIdle,
                             @"State is not idle when clearing state.");

  GREYFatalAssertWithMessage((object && !internalObject && !externalObject) ||
                                 (!object && internalObject && !externalObject) ||
                                 (!object && !internalObject && externalObject),
                             @"Provide either a valid object or a valid internalObject or "
                             @"a valid externalObject, not more than one.");
  return [self performBlockInCriticalSection:^id {
    // We return early when we try to track an object for state kGREYIdle.
    if (track && state == kGREYIdle) {
      return nil;
    }
    GREYAppStateTrackerObject *appStateTrackerObjectExternal = externalObject;

    // This autorelease pool makes sure we release any autoreleased objects added to the tracker
    // map. If we rely on external autorelease pools to be drained, we might delay removal of
    // released keys. In some cases, it could lead to a livelock (calling drainUntilIdle inside
    // drainUntilIdle where the first drainUntilIdle sets up an autorelease pool and the second
    // drainUntilIdle never returns because it is expecting the first drainUntilIdle's autorelease
    // pool to release the object so state tracker can return to idle state)
    @autoreleasepool {
      // Right now, the object ownership is as follows:
      // Object -> GREYObjectDeallocationTracker -> GREYAppStateTrackerObject
      // ('->' indicates strong ownership); and a weak reference from GREYAppStateTrackerObject to
      // GREYObjectDeallocationTracker.

      // GREYObjectDeallocationTracker's deallocDelegate is GREYAppStateTracker. We use
      // GREYObjectDeallocationTracker because it signals to the GREYAppStateTracker when
      // the object gets deallocated. The GREYObjectDeallocationTracker will deallocate because
      // only the object is holding onto it strongly.

      GREYObjectDeallocationTracker *appStateTrackerObjectInternal = internalObject;
      if (appStateTrackerObjectInternal) {
        appStateTrackerObjectExternal =
            objc_getAssociatedObject(appStateTrackerObjectInternal, @selector(currentState));
        // There is a possibility that the external object untracked itself and deallocated.
        if (!appStateTrackerObjectExternal) {
          return nil;
        }
      } else if (!appStateTrackerObjectExternal) {
        appStateTrackerObjectInternal =
            [GREYObjectDeallocationTracker deallocationTrackerRegisteredWithObject:object];
        if (appStateTrackerObjectInternal) {
          appStateTrackerObjectExternal =
              objc_getAssociatedObject(appStateTrackerObjectInternal, @selector(currentState));
        }
      }

      // There is a possibility that the GREYAppStateTrackerObject isn't part of the map,
      // and object doesn't exist. This is possible when object being removed has already been
      // untracked.
      BOOL externalObjectExistsAlready =
          [self->_externalTrackerObjects containsObject:appStateTrackerObjectExternal];
      if (!externalObjectExistsAlready && !object) {
        return nil;
      }

      // We haven't tracked the @c object before so we track it now.
      if (!appStateTrackerObjectExternal && !appStateTrackerObjectInternal) {
        // We set the deallocDelegate to self to inform the GREYAppStateTracker of internal object's
        // deallocation. The internal object can then find the external object using object
        // association and GREYAppStateTracker will then untrack the external object.
        appStateTrackerObjectInternal = [[GREYObjectDeallocationTracker alloc] initWithObject:object
                                                                                     delegate:self];
      }

      if (!appStateTrackerObjectExternal) {
        // Create a weak reference from external to internal object so that we can clear the
        // strong association from internal to external object when we are untracking the object.
        appStateTrackerObjectExternal = [[GREYAppStateTrackerObject alloc]
            initWithDeallocationTracker:appStateTrackerObjectInternal];
        appStateTrackerObjectExternal.objectDescription = [object grey_stateTrackerDescription];
      }

      // We need to update the state of the object being tracked or untracked.
      GREYAppState originalState = appStateTrackerObjectExternal.state;
      GREYAppState newState;
      if (operation == kGREYClearState) {
        newState = kGREYIdle;
        appStateTrackerObjectExternal.pendingMainQueueUntrackState = kGREYIdle;
        appStateTrackerObjectExternal.pendingMainQueueDrawLayoutPassCount = 0;
      } else {
        newState = track ? (originalState | state) : (originalState & ~state);
      }

      if (newState == originalState && externalObjectExistsAlready) {
        if (self->_printAppStateTrackerLogs) {
          GREYLogVerbose(@"Updating state-tracking for object: %@ to state: %@",
                         appStateTrackerObjectExternal.objectDescription,
                         GREYKeyForAppState(newState));
        }
        if (GREYVerboseLoggingEnabled()) {
          appStateTrackerObjectExternal.state = newState;
        }
        return appStateTrackerObjectExternal;
      }

      // We update the @c _currentState so that we can provide quick information if the app is idle
      // or not.
      if (self->_printAppStateTrackerLogs) {
        GREYLogVerbose(@"Updating state-tracking for object: %@ to state: %@",
                       appStateTrackerObjectExternal.objectDescription,
                       GREYKeyForAppState(newState));
      }
      [self objectChangingFromState:originalState toState:newState];
      appStateTrackerObjectExternal.state = newState;

      // This condition signifies that the object is going to be idle, hence, we should remove
      // the object from the map.
      if (newState == kGREYIdle) {
        appStateTrackerObjectExternal.pendingMainQueueUntrackState = kGREYIdle;
        appStateTrackerObjectExternal.pendingMainQueueDrawLayoutPassCount = 0;
        [self->_externalTrackerObjects removeObject:appStateTrackerObjectExternal];
        if (!appStateTrackerObjectInternal) {
          appStateTrackerObjectInternal = appStateTrackerObjectExternal.object;
        }
        if (appStateTrackerObjectInternal) {
          // Since object doesn't exist, we remove the strong reference from internal object
          // to external object. This will cause the external object to deallocate.
          objc_setAssociatedObject(appStateTrackerObjectInternal, @selector(currentState), nil,
                                   OBJC_ASSOCIATION_ASSIGN);
        }
      } else {
        [self->_externalTrackerObjects addObject:appStateTrackerObjectExternal];
        if (appStateTrackerObjectInternal) {
          objc_setAssociatedObject(appStateTrackerObjectInternal, @selector(currentState),
                                   appStateTrackerObjectExternal,
                                   OBJC_ASSOCIATION_RETAIN_NONATOMIC);
        }
      }
    }
    return appStateTrackerObjectExternal;
  }];
}

- (void)objectChangingFromState:(GREYAppState)originalState toState:(GREYAppState)newState {
  if (originalState != kGREYIdle) {
    [self adjustGlobalCountByOneForState:originalState increment:YES];
  }
  if (newState != kGREYIdle) {
    [self adjustGlobalCountByOneForState:newState increment:NO];
  }
}

- (void)adjustGlobalCountByOneForState:(GREYAppState)state increment:(BOOL)increment {
  // The @c state could be a combination of multiple states, hence, we need to check against
  // every state.
  if (state & kGREYPendingDrawLayoutPass) {
    [self updateGlobalCountByOneInDictionaryForState:kGREYPendingDrawLayoutPass
                                           increment:increment];
  }
  if (state & kGREYPendingViewsToAppear) {
    [self updateGlobalCountByOneInDictionaryForState:kGREYPendingViewsToAppear increment:increment];
  }
  if (state & kGREYPendingViewsToDisappear) {
    [self updateGlobalCountByOneInDictionaryForState:kGREYPendingViewsToDisappear
                                           increment:increment];
  }
  if (state & kGREYPendingKeyboardTransition) {
    [self updateGlobalCountByOneInDictionaryForState:kGREYPendingKeyboardTransition
                                           increment:increment];
  }
  if (state & kGREYPendingCAAnimation) {
    [self updateGlobalCountByOneInDictionaryForState:kGREYPendingCAAnimation increment:increment];
  }
  if (state & kGREYPendingUIAnimation) {
    [self updateGlobalCountByOneInDictionaryForState:kGREYPendingUIAnimation increment:increment];
  }
  if (state & kGREYPendingRootViewControllerToAppear) {
    [self updateGlobalCountByOneInDictionaryForState:kGREYPendingRootViewControllerToAppear
                                           increment:increment];
  }
  if (state & kGREYPendingNetworkRequest) {
    [self updateGlobalCountByOneInDictionaryForState:kGREYPendingNetworkRequest
                                           increment:increment];
  }
  if (state & kGREYPendingGestureRecognition) {
    [self updateGlobalCountByOneInDictionaryForState:kGREYPendingGestureRecognition
                                           increment:increment];
  }
  if (state & kGREYPendingUIScrollViewScrolling) {
    [self updateGlobalCountByOneInDictionaryForState:kGREYPendingUIScrollViewScrolling
                                           increment:increment];
  }
  if (state & kGREYIgnoringSystemWideUserInteraction) {
    [self updateGlobalCountByOneInDictionaryForState:kGREYIgnoringSystemWideUserInteraction
                                           increment:increment];
  }
  if (state & kGREYPendingSceneActivation) {
    [self updateGlobalCountByOneInDictionaryForState:kGREYPendingSceneActivation
                                           increment:increment];
  }
}

- (void)updateGlobalCountByOneInDictionaryForState:(GREYAppState)state increment:(BOOL)increment {
  NSNumber *numElements = [_stateDictionary objectForKey:@(state)];
  NSUInteger count = 1;
  if (numElements) {
    count = [numElements unsignedIntegerValue];
  }
  if (increment) {
    count -= 1;
    [_stateDictionary setObject:[NSNumber numberWithUnsignedInteger:count] forKey:@(state)];
    if (count == 0) {
      _currentState = _currentState & ~state;
    }
  } else {
    if (!numElements) {
      count = 0;
    }
    count += 1;
    [_stateDictionary setObject:[NSNumber numberWithUnsignedInteger:count] forKey:@(state)];
    if ((count == 1) && (_currentState & state) == 0) {
      _currentState = _currentState | state;
    }
  }
}

#pragma mark - Methods Only For Testing

- (GREYAppState)lastKnownStateForObject:(id)object {
  return [[self performBlockInCriticalSection:^id {
    GREYObjectDeallocationTracker *internal =
        [GREYObjectDeallocationTracker deallocationTrackerRegisteredWithObject:object];
    GREYAppStateTrackerObject *external =
        objc_getAssociatedObject(internal, @selector(currentState));
    return external ? @(external.state) : kGREYIdle;
  }] unsignedIntegerValue];
}

#pragma mark - Package Internal

- (void)clearState {
  [self performBlockInCriticalSection:^id {
    self->_currentState = kGREYIdle;
    [self->_stateDictionary removeAllObjects];
    // We get rid of the strong reference from internal to external object so that the external
    // object can get deallocated.
    for (GREYAppStateTrackerObject *externalObject in self->_externalTrackerObjects) {
      externalObject.pendingMainQueueUntrackState = kGREYIdle;
      externalObject.pendingMainQueueDrawLayoutPassCount = 0;
      GREYObjectDeallocationTracker *internalObject = externalObject.object;
      objc_setAssociatedObject(internalObject, @selector(currentState), nil,
                               OBJC_ASSOCIATION_ASSIGN);
    }
    [self->_externalTrackerObjects removeAllObjects];
    [self->_pendingActivationScenes removeAllObjects];
    return nil;
  }];
}

#pragma mark - Scene Activation Tracking

- (void)grey_trackPendingActivationForScene:(UIScene *)scene API_AVAILABLE(ios(13.0), tvos(13.0)) {
  if (!scene) {
    return;
  }
  [self performBlockInCriticalSection:^id {
    if ([self->_pendingActivationScenes containsObject:scene]) {
      return nil;
    }
    GREYAppStateTrackerObject *trackerObject = [self trackState:kGREYPendingSceneActivation
                                                      forObject:scene];
    if (trackerObject) {
      [self->_pendingActivationScenes addObject:scene];
    }
    return nil;
  }];
}

- (void)grey_untrackPendingActivationForScene:(UIScene *)scene
    API_AVAILABLE(ios(13.0), tvos(13.0)) {
  if (!scene) {
    return;
  }
  [self performBlockInCriticalSection:^id {
    [self grey_untrackPendingActivationForSceneLocked:scene];
    return nil;
  }];
}

- (void)grey_untrackPendingActivationForSceneLocked:(UIScene *)scene
    API_AVAILABLE(ios(13.0), tvos(13.0)) {
  if (![self->_pendingActivationScenes containsObject:scene]) {
    return;
  }
  [self->_pendingActivationScenes removeObject:scene];
  GREYObjectDeallocationTracker *internal =
      [GREYObjectDeallocationTracker deallocationTrackerRegisteredWithObject:scene];
  GREYAppStateTrackerObject *trackerObject =
      internal ? objc_getAssociatedObject(internal, @selector(currentState)) : nil;
  if (trackerObject) {
    [self untrackState:kGREYPendingSceneActivation forObject:trackerObject];
  }
}

- (GREYAppState)grey_effectiveStateReconcilingScenes:(BOOL)reconcile {
  GREYAppState ignoredStates = GREY_CONFIG_UINTEGER(kGREYConfigKeyIgnoreAppStates);
  __block GREYAppState state = kGREYIdle;
  __block BOOL hasPendingTrackedScenes = NO;
  __block NSArray<id> *trackedScenes = nil;
  BOOL isMainThread = [NSThread isMainThread];

  [self performBlockInCriticalSection:^id {
    state = self->_currentState & (~ignoredStates);
    if ((state & kGREYPendingSceneActivation) && isMainThread) {
      if (reconcile) {
        trackedScenes = self->_pendingActivationScenes.allObjects;
        hasPendingTrackedScenes = (trackedScenes.count > 0);
      } else {
        hasPendingTrackedScenes = (self->_pendingActivationScenes.anyObject != nil);
      }
    }
    return nil;
  }];

  // Only apply scene-hook reconciliation and yield heuristics when at least one hook-tracked
  // UIScene is pending, so direct trackState:kGREYPendingSceneActivation callers (such as tests)
  // are not bypassed when no hook-tracked scene is pending. Note that yielding clears the shared
  // kGREYPendingSceneActivation bit if a hook-tracked scene and a direct caller overlap.
  if (!(state & kGREYPendingSceneActivation) || !isMainThread || !hasPendingTrackedScenes) {
    return state;
  }

  if (@available(iOS 13.0, tvOS 13.0, *)) {
    NSMutableArray<UIScene *> *activatedScenes = nil;
    if (reconcile) {
      for (UIScene *scene in trackedScenes) {
        if (scene.activationState == UISceneActivationStateForegroundActive) {
          if (!activatedScenes) {
            activatedScenes = [[NSMutableArray alloc] init];
          }
          [activatedScenes addObject:scene];
        }
      }
      if (activatedScenes.count > 0) {
        [self performBlockInCriticalSection:^id {
          for (UIScene *scene in activatedScenes) {
            [self grey_untrackPendingActivationForSceneLocked:scene];
          }
          state = self->_currentState & (~ignoredStates);
          hasPendingTrackedScenes = (self->_pendingActivationScenes.anyObject != nil);
          return nil;
        }];
      }
    }

    if ((state & kGREYPendingSceneActivation) && hasPendingTrackedScenes) {
      NSArray<UIScene *> *checkedInactiveScenes =
          (reconcile && activatedScenes.count == 0) ? (NSArray<UIScene *> *)trackedScenes : nil;
      if (IsSpringBoardShowingSystemAlert() ||
          HasActiveApplicationWindowScene(checkedInactiveScenes)) {
        state &= ~kGREYPendingSceneActivation;
      }
    }
  }
  return state;
}

#pragma mark - GREYAppStateTrackerObjectDelegate

- (void)objectTrackerDidDeallocate:(GREYObjectDeallocationTracker *)objectDeallocationTracker {
  [self changeState:kGREYIdle
                           usingOperation:kGREYClearState
                                forObject:nil
      orInternalObjectDeallocationTracker:objectDeallocationTracker
          orExternalAppStateTrackerObject:nil];
}

@end
