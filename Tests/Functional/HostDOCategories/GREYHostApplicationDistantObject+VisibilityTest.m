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

#import "GREYHostApplicationDistantObject+VisibilityTest.h"

#import <UIKit/UIKit.h>

#include <objc/runtime.h>
#include <pthread.h>

#import "ExposedForTesting.h"
#import "GREYFatalAsserts.h"
#import "GREYThrowDefines.h"
#import "GREYSwizzler.h"
#import "CGGeometry+GREYUI.h"
#import "GREYUILibUtils.h"
#import "GREYVisibilityChecker.h"

static pthread_mutex_t gSceneActivationSimulationLock = PTHREAD_MUTEX_INITIALIZER;
static __weak id gSimulatedInactiveScene = nil;
static uint64_t gSimulationGeneration = 0;
static BOOL gSimulationCompleted = NO;

API_AVAILABLE(ios(13.0), tvos(13.0))
@interface UIScene (GREYVisibilityTestSceneActivation)
- (UISceneActivationState)greyswizzled_visibilityTestActivationState;
@end

@implementation UIScene (GREYVisibilityTestSceneActivation)

- (UISceneActivationState)greyswizzled_visibilityTestActivationState {
  pthread_mutex_lock(&gSceneActivationSimulationLock);
  UIScene *simulatedScene = gSimulatedInactiveScene;
  pthread_mutex_unlock(&gSceneActivationSimulationLock);
  if (simulatedScene == self) {
    // Intentionally bypass INVOKE_ORIGINAL_IMP while the test simulates a scene that has not yet
    // reached UISceneActivationStateForegroundActive.
    return UISceneActivationStateForegroundInactive;
  }
  return INVOKE_ORIGINAL_IMP(UISceneActivationState,
                             @selector(greyswizzled_visibilityTestActivationState));
}

@end

API_AVAILABLE(ios(13.0), tvos(13.0))
static BOOL EnsureSceneActivationStateSwizzled(void) {
  static BOOL swizzled = NO;
  static dispatch_once_t onceToken;
  dispatch_once(&onceToken, ^{
    GREYSwizzler *swizzler = [[GREYSwizzler alloc] init];
    swizzled = [swizzler swizzleClass:[UIScene class]
                replaceInstanceMethod:@selector(activationState)
                           withMethod:@selector(greyswizzled_visibilityTestActivationState)];
  });
  return swizzled;
}

@implementation GREYHostApplicationDistantObject (VisibilityTest)

- (id<GREYAssertion>)coverContentOffsetChangedAssertion {
  BOOL (^assertionBlock)(id element, NSError *__strong *errorOrNil) =
      ^BOOL(id element, NSError *__strong *errorOrNil) {
        CGPoint offset = ((UIScrollView *)element).contentOffset;
        CGPoint expectedOffset = CGPointMake(100, 100);
        if (CGPointEqualToPoint(offset, expectedOffset)) {
          return YES;
        } else {
          NSError *error =
              [[NSError alloc] initWithDomain:kGREYInteractionErrorDomain
                                         code:kGREYInteractionAssertionFailedErrorCode
                                     userInfo:@{NSLocalizedDescriptionKey : @"Cover view moved."}];
          *errorOrNil = error;
          return NO;
        }
      };
  return [GREYAssertionBlock assertionWithName:@"coverContentOffsetUnchanged"
                       assertionBlockWithError:assertionBlock];
}

- (id<GREYAssertion>)translucentOverlappingViewVisibleAreaAssertion {
  return [GREYAssertionBlock
            assertionWithName:@"translucentOverlappingViewVisibleArea"
      assertionBlockWithError:^BOOL(id element, NSError *__strong *errorOrNil) {
        CGRect visibleRect = [GREYVisibilityChecker rectEnclosingVisibleAreaOfElement:element];
        CGRect expectedRect = CGRectMake(0, 0, 50, 50);
        GREYFatalAssertWithMessage(CGSizeEqualToSize(visibleRect.size, expectedRect.size),
                                   @"rects must be equal");
        return YES;
      }];
}

- (GREYAssertionBlock *)assertOnIDSet:(NSMutableSet<NSString *> *)idSet {
  GREYAssertionBlock *assertAxId = [GREYAssertionBlock
            assertionWithName:@"Check Accessibility Id"
      assertionBlockWithError:^BOOL(id element, NSError *__strong *errorOrNil) {
        GREYThrowOnNilParameter(element);

        GREYFatalAssert([[GREYMatchers matcherForSufficientlyVisible] matches:element]);
        UIView *view = element;
        [idSet addObject:view.accessibilityIdentifier];
        return YES;
      }];
  return assertAxId;
}

- (id<GREYAssertion>)visibleRectangleAssertion {
  return [GREYAssertionBlock
            assertionWithName:@"TestVisibleRectangle"
      assertionBlockWithError:^BOOL(id element, NSError *__strong *errorOrNil) {
        GREYThrowOnNilParameterWithMessage(element, @"element must not be nil");
        GREYFatalAssertWithMessage([element isKindOfClass:[UIView class]],
                                   @"element must be UIView");
        UIView *view = element;
        CGRect visibleRect = [GREYVisibilityChecker rectEnclosingVisibleAreaOfElement:view];
        GREYFatalAssertWithMessage(CGRectIsEmpty(visibleRect), @"rect must be CGRectIsZero");
        return YES;
      }];
}

- (id<GREYAssertion>)entireRectangleVisibleAssertion {
  return [GREYAssertionBlock
            assertionWithName:@"TestVisibleRectangle"
      assertionBlockWithError:^BOOL(id element, NSError *__strong *errorOrNil) {
        GREYThrowOnNilParameterWithMessage(element, @"element must not be nil");
        GREYFatalAssertWithMessage([element isKindOfClass:[UIView class]],
                                   @"element must be UIView");
        UIView *view = element;
        CGRect expectedRect = view.accessibilityFrame;
        // Visiblity checker should first convert to pixel, then get integral inside,
        // then back to points.
        expectedRect = CGRectPointToPixel(expectedRect);
        expectedRect = CGRectIntegralInside(expectedRect);
        expectedRect = CGRectPixelToPoint(expectedRect);
        CGRect actualRect = [GREYVisibilityChecker rectEnclosingVisibleAreaOfElement:view];
        GREYFatalAssertWithMessage(CGRectEqualToRect(actualRect, expectedRect),
                                   @"expected: %@, actual: %@", NSStringFromCGRect(expectedRect),
                                   NSStringFromCGRect(actualRect));
        return YES;
      }];
}

- (void)setupOuterView {
  UIWindow *currentWindow = GREYUILibUtils.window;
  UIView *_outerview = [[UIView alloc] initWithFrame:currentWindow.frame];
  _outerview.isAccessibilityElement = YES;
  _outerview.layer.shouldRasterize = YES;
  _outerview.layer.rasterizationScale = 0.001f;
  _outerview.accessibilityLabel = @"RasterizedLayer";
  _outerview.backgroundColor = [UIColor blueColor];
  [currentWindow.rootViewController.view addSubview:_outerview];
  objc_setAssociatedObject(self, @selector(coverContentOffsetChangedAssertion), _outerview,
                           OBJC_ASSOCIATION_RETAIN);
}

- (void)removeOuterView {
  UIView *outerview = objc_getAssociatedObject(self, @selector(coverContentOffsetChangedAssertion));
  [outerview removeFromSuperview];
}

- (id<GREYAssertion>)visibleRectangleSizeAssertion {
  return [GREYAssertionBlock
            assertionWithName:@"TestVisibleRectangle"
      assertionBlockWithError:^BOOL(id element, NSError *__strong *errorOrNil) {
        CGRect visibleRect = [GREYVisibilityChecker rectEnclosingVisibleAreaOfElement:element];
        GREYThrowOnNilParameterWithMessage(CGSizeEqualToSize(visibleRect.size, CGSizeMake(50, 50)),
                                           @"Visible rect must be 50X50. It is currently %@",
                                           NSStringFromCGSize(visibleRect.size));
        return YES;
      }];
}

- (BOOL)visibilityImagesArePresent {
  return GREYLastActualAfterImage() != nil && GREYLastActualBeforeImage() != nil &&
         GREYLastExpectedAfterImage() != nil;
}

- (BOOL)visibilityImagesAreAbsent {
  return GREYLastExpectedAfterImage() == nil && GREYLastActualBeforeImage() == nil &&
         GREYLastActualAfterImage() == nil;
}

- (BOOL)simulateDelayedSceneActivationWithDuration:(NSTimeInterval)duration {
  if (@available(iOS 13.0, tvOS 13.0, *)) {
    UIWindowScene *activeScene = [GREYUILibUtils activeWindowScene];
    if (!activeScene || activeScene.activationState != UISceneActivationStateForegroundActive ||
        !EnsureSceneActivationStateSwizzled()) {
      return NO;
    }

    uint64_t generation = 0;
    pthread_mutex_lock(&gSceneActivationSimulationLock);
    gSimulationGeneration += 1;
    generation = gSimulationGeneration;
    gSimulatedInactiveScene = activeScene;
    gSimulationCompleted = NO;
    pthread_mutex_unlock(&gSceneActivationSimulationLock);

    [[NSNotificationCenter defaultCenter]
        postNotificationName:UISceneWillEnterForegroundNotification
                      object:activeScene];

    // Schedule restoration on an untracked global queue so GREYDispatchQueueTracker does not mask
    // the scene-activation wait.
    dispatch_time_t delay = dispatch_time(DISPATCH_TIME_NOW, (int64_t)(duration * NSEC_PER_SEC));
    __weak UIWindowScene *weakScene = activeScene;
    dispatch_after(delay, dispatch_get_global_queue(QOS_CLASS_USER_INITIATED, 0), ^{
      dispatch_async(dispatch_get_main_queue(), ^{
        UIWindowScene *strongScene = weakScene;
        BOOL shouldNotify = NO;
        pthread_mutex_lock(&gSceneActivationSimulationLock);
        if (gSimulationGeneration == generation && gSimulatedInactiveScene == strongScene) {
          gSimulatedInactiveScene = nil;
          gSimulationCompleted = YES;
          shouldNotify = (strongScene != nil);
        }
        pthread_mutex_unlock(&gSceneActivationSimulationLock);
        if (shouldNotify) {
          [[NSNotificationCenter defaultCenter] postNotificationName:UISceneDidActivateNotification
                                                              object:strongScene];
        }
      });
    });
    return YES;
  }
  return NO;
}

- (BOOL)simulatedSceneActivationCompleted {
  pthread_mutex_lock(&gSceneActivationSimulationLock);
  BOOL completed = gSimulationCompleted;
  pthread_mutex_unlock(&gSceneActivationSimulationLock);
  return completed;
}

- (void)cancelSimulatedSceneActivation {
  if (@available(iOS 13.0, tvOS 13.0, *)) {
    UIScene *pendingScene = nil;
    pthread_mutex_lock(&gSceneActivationSimulationLock);
    gSimulationGeneration += 1;
    pendingScene = gSimulatedInactiveScene;
    gSimulatedInactiveScene = nil;
    pthread_mutex_unlock(&gSceneActivationSimulationLock);
    if (pendingScene) {
      [[NSNotificationCenter defaultCenter] postNotificationName:UISceneDidActivateNotification
                                                          object:pendingScene];
    }
  }
}

@end
