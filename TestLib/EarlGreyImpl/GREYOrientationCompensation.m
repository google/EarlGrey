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

#import "GREYOrientationCompensation.h"

#import "GREYConstants.h"

#if TARGET_OS_IOS

UIDeviceOrientation GREYCompensatedDeviceOrientationForTargetOrientation(
    UIInterfaceOrientation targetOrientation, UIDeviceOrientation deviceOrientation,
    UIInterfaceOrientation actualOrientation) {
  static const UIInterfaceOrientation kClockwiseInterfaceOrientations[] = {
      UIInterfaceOrientationPortrait,
      UIInterfaceOrientationLandscapeRight,
      UIInterfaceOrientationPortraitUpsideDown,
      UIInterfaceOrientationLandscapeLeft,
  };
  // UIDeviceOrientation is inverted relative to UIInterfaceOrientation for landscape (e.g.,
  // UIInterfaceOrientationLandscapeRight corresponds to UIDeviceOrientationLandscapeLeft).
  static const UIDeviceOrientation kClockwiseDeviceOrientations[] = {
      UIDeviceOrientationPortrait,
      UIDeviceOrientationLandscapeLeft,
      UIDeviceOrientationPortraitUpsideDown,
      UIDeviceOrientationLandscapeRight,
  };
  UIInterfaceOrientation expectedOrientation =
      [GREYConstants interfaceOrientationForDeviceOrientation:deviceOrientation];
  NSInteger targetIndex = NSNotFound;
  NSInteger expectedIndex = NSNotFound;
  NSInteger actualIndex = NSNotFound;
  for (NSInteger i = 0; i < 4; i++) {
    if (kClockwiseInterfaceOrientations[i] == targetOrientation) {
      targetIndex = i;
    }
    if (kClockwiseInterfaceOrientations[i] == expectedOrientation) {
      expectedIndex = i;
    }
    if (kClockwiseInterfaceOrientations[i] == actualOrientation) {
      actualIndex = i;
    }
  }
  if (targetIndex == NSNotFound || expectedIndex == NSNotFound || actualIndex == NSNotFound ||
      actualIndex == expectedIndex) {
    return UIDeviceOrientationUnknown;
  }
  NSInteger offsetSteps = (actualIndex - expectedIndex + 4) % 4;
  NSInteger compensatedIndex = (targetIndex - offsetSteps + 4) % 4;
  return kClockwiseDeviceOrientations[compensatedIndex];
}

BOOL GREYIsSceneSizeInPadSplitView(UIUserInterfaceIdiom idiom, CGSize sceneSize,
                                   CGSize screenSize) {
  if (idiom != UIUserInterfaceIdiomPad) {
    return NO;
  }
  if (sceneSize.width <= 0 || sceneSize.height <= 0 || screenSize.width <= 0 ||
      screenSize.height <= 0) {
    return NO;
  }
  CGFloat sceneMin = MIN(sceneSize.width, sceneSize.height);
  CGFloat sceneMax = MAX(sceneSize.width, sceneSize.height);
  CGFloat screenMin = MIN(screenSize.width, screenSize.height);
  CGFloat screenMax = MAX(screenSize.width, screenSize.height);
  return sceneMin < screenMin - 1.0 || sceneMax < screenMax - 1.0;
}

BOOL GREYIsGeometryRequestDeniedError(NSError *_Nullable error) {
  return error != nil && [error.domain isEqualToString:UISceneErrorDomain] &&
         error.code == UISceneErrorCodeGeometryRequestDenied;
}

BOOL GREYShouldAttemptOrientationCompensation(UIInterfaceOrientation currentInterfaceOrientation,
                                              UIInterfaceOrientation targetInterfaceOrientation,
                                              NSError *_Nullable geometryError,
                                              BOOL appSupportsOrientation, BOOL isPadSplitView) {
  return currentInterfaceOrientation != targetInterfaceOrientation &&
         GREYIsGeometryRequestDeniedError(geometryError) && appSupportsOrientation &&
         !isPadSplitView;
}

BOOL GREYShouldSetXCUIDeviceOrientation(UIInterfaceOrientation targetInterfaceOrientation,
                                        UIDeviceOrientation targetDeviceOrientation,
                                        BOOL sceneAlreadyAtTargetOrientation,
                                        UIDeviceOrientation currentXCUIDeviceOrientation,
                                        GREYOrientationCompensationCache cache) {
  if (!sceneAlreadyAtTargetOrientation) {
    return YES;
  }
  BOOL alreadyAtCompensatedDeviceOrientation =
      targetInterfaceOrientation == cache.interfaceOrientation &&
      currentXCUIDeviceOrientation == cache.deviceOrientation;
  return !alreadyAtCompensatedDeviceOrientation &&
         currentXCUIDeviceOrientation != targetDeviceOrientation;
}

void GREYResetOrientationCompensationCache(GREYOrientationCompensationCache *_Nullable cache) {
  if (!cache) {
    return;
  }
  cache->interfaceOrientation = UIInterfaceOrientationUnknown;
  cache->deviceOrientation = UIDeviceOrientationUnknown;
}

void GREYUpdateOrientationCompensationCache(GREYOrientationCompensationCache *_Nullable cache,
                                            BOOL usedCompensation,
                                            UIInterfaceOrientation interfaceOrientation,
                                            UIDeviceOrientation currentXCUIDeviceOrientation,
                                            UIDeviceOrientation targetDeviceOrientation) {
  if (!cache) {
    return;
  }
  if (usedCompensation) {
    cache->interfaceOrientation = interfaceOrientation;
    cache->deviceOrientation = currentXCUIDeviceOrientation;
  } else if (currentXCUIDeviceOrientation == targetDeviceOrientation) {
    GREYResetOrientationCompensationCache(cache);
  }
}

#endif  // TARGET_OS_IOS
