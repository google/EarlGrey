//
// Copyright 2026 Google Inc.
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

#import <CoreGraphics/CoreGraphics.h>
#import <Foundation/Foundation.h>
#import <UIKit/UIKit.h>

#import "GREYDefines.h"

NS_ASSUME_NONNULL_BEGIN

#if TARGET_OS_IOS

/** Cached compensated orientation pair applied to @c XCUIDevice. */
typedef struct {
  UIInterfaceOrientation interfaceOrientation;
  UIDeviceOrientation deviceOrientation;
} GREYOrientationCompensationCache;

/**
 * Computes the compensated @c UIDeviceOrientation needed to reach @c targetOrientation when
 * hardware @c deviceOrientation produced a rotated @c actualOrientation (e.g., on displays whose
 * native orientation is offset from @c XCUIDevice).
 *
 * @param targetOrientation The desired @c UIInterfaceOrientation.
 * @param deviceOrientation The @c UIDeviceOrientation applied to @c XCUIDevice.
 * @param actualOrientation The resulting @c UIInterfaceOrientation reported by the scene.
 *
 * @return The compensated @c UIDeviceOrientation, or @c UIDeviceOrientationUnknown if no
 *         compensation applies.
 */
GREY_EXTERN UIDeviceOrientation GREYCompensatedDeviceOrientationForTargetOrientation(
    UIInterfaceOrientation targetOrientation, UIDeviceOrientation deviceOrientation,
    UIInterfaceOrientation actualOrientation);

/**
 * Returns @c YES when a window scene with @c idiom and @c sceneSize does not fill its screen's
 * @c screenSize (such as iPad Split View, Slide Over, or a non-fullscreen Stage Manager window).
 */
GREY_EXTERN BOOL GREYIsSceneSizeInPadSplitView(UIUserInterfaceIdiom idiom, CGSize sceneSize,
                                               CGSize screenSize);

/**
 * Returns @c YES when @c error represents UIKit's @c UISceneErrorCodeGeometryRequestDenied.
 */
GREY_EXTERN BOOL GREYIsGeometryRequestDeniedError(NSError *_Nullable error)
    API_AVAILABLE(ios(16.0));

/**
 * Returns @c YES when scene rotation should fall back to compensated @c XCUIDevice orientation.
 */
GREY_EXTERN BOOL GREYShouldAttemptOrientationCompensation(
    UIInterfaceOrientation currentInterfaceOrientation,
    UIInterfaceOrientation targetInterfaceOrientation, NSError *_Nullable geometryError,
    BOOL appSupportsOrientation, BOOL isPadSplitView) API_AVAILABLE(ios(16.0));

/**
 * Returns @c YES when @c [XCUIDevice setOrientation:] should be called before rotating the scene,
 * skipping redundant rotation away from an active compensated orientation when the scene already
 * matches @c targetInterfaceOrientation.
 */
GREY_EXTERN BOOL GREYShouldSetXCUIDeviceOrientation(
    UIInterfaceOrientation targetInterfaceOrientation, UIDeviceOrientation targetDeviceOrientation,
    BOOL sceneAlreadyAtTargetOrientation, UIDeviceOrientation currentXCUIDeviceOrientation,
    GREYOrientationCompensationCache cache);

/**
 * Clears @c cache back to @c Unknown orientations.
 */
GREY_EXTERN void GREYResetOrientationCompensationCache(
    GREYOrientationCompensationCache *_Nullable cache);

/**
 * Updates @c cache after a scene rotation attempt completes.
 */
GREY_EXTERN void GREYUpdateOrientationCompensationCache(
    GREYOrientationCompensationCache *_Nullable cache, BOOL usedCompensation,
    UIInterfaceOrientation interfaceOrientation, UIDeviceOrientation currentXCUIDeviceOrientation,
    UIDeviceOrientation targetDeviceOrientation);

#endif  // TARGET_OS_IOS

NS_ASSUME_NONNULL_END
