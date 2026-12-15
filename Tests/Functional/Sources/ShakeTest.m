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

#import "EarlGrey.h"
#import "GREYHostApplicationDistantObject+AnimationsTest.h"
#import "BaseIntegrationTest.h"

@interface ShakeTest : BaseIntegrationTest

@end

@implementation ShakeTest

- (void)setUp {
  [super setUp];
  [self openTestViewNamed:@"Rotated Views"];
}

/**
 * Shake the device using EarlGrey API and verify that the device is shaked using standard motion
 * detection.
 */
- (void)testDeviceShake {
  // Test device shake.
  [EarlGrey shakeDeviceWithError:nil];
  [[EarlGrey selectElementWithMatcher:grey_accessibilityID(@"lastTapped")]
      assertWithMatcher:GREYText([NSString stringWithFormat:@"Device Was Shaken"])];
}

- (void)testDeviceShakeWithCompletionHandler {
  XCTestExpectation *expectation = [self expectationWithDescription:@"Device shaken"];
  [EarlGrey shakeDeviceWithCompletionHandler:^(NSError *error) {
    XCTAssertTrue([NSThread isMainThread]);
    XCTAssertNil(error);
    [expectation fulfill];
  }];
  NSTimeInterval timeout = GREY_CONFIG_DOUBLE(kGREYConfigKeyInteractionTimeoutDuration) + 5.0;
  [self waitForExpectationsWithTimeout:timeout handler:nil];

  [[EarlGrey selectElementWithMatcher:grey_accessibilityID(@"lastTapped")]
      assertWithMatcher:GREYText(@"Device Was Shaken")];
}

- (void)testDeviceShakeWithNilCompletionHandler {
  [EarlGrey shakeDeviceWithCompletionHandler:nil];
  [[EarlGrey selectElementWithMatcher:grey_accessibilityID(@"lastTapped")]
      assertWithMatcher:GREYText(@"Device Was Shaken")];
}

- (void)testDeviceShakeWithCompletionHandlerTimeout {
  UIWindow *mainWindow =
      [[[GREY_REMOTE_CLASS_IN_APP(UIApplication) sharedApplication] windows] firstObject];
  UIView *animatingView = [[GREYHostApplicationDistantObject sharedInstance]
      viewWithAnimatingSublayerAddedToView:mainWindow
                                forKeyPath:@"shakeDeviceTimeout"];
  GREYExecuteBlockWithConfigurationOverride(kGREYConfigKeyInteractionTimeoutDuration, @(0.1), ^{
    XCTestExpectation *expectation = [self expectationWithDescription:@"Device shake timed out"];
    [EarlGrey shakeDeviceWithCompletionHandler:^(NSError *error) {
      XCTAssertTrue([NSThread isMainThread]);
      XCTAssertNotNil(error);
      XCTAssertFalse([error isProxy]);
      XCTAssertTrue([error isKindOfClass:[GREYError class]]);
      XCTAssertEqualObjects(error.domain, kGREYUIThreadExecutorErrorDomain);
      XCTAssertEqual(error.code, kGREYUIThreadExecutorTimeoutErrorCode);
      [expectation fulfill];
    }];
    [self waitForExpectationsWithTimeout:10 handler:nil];
  });
  [animatingView removeFromSuperview];
}

@end
