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

#import "BaseIntegrationTest.h"

#import "EarlGrey.h"
#import "GREYHostApplicationDistantObject+BaseIntegrationTest.h"

static const CFTimeInterval kOpenTestViewTimeout = 5.0;
static const CFTimeInterval kOpenTestViewPollInterval = 0.02;

@implementation BaseIntegrationTest {
  /** The original failure handler. */
  id<GREYFailureHandler> _originalFailureHandler;
}

- (void)setUp {
  [super setUp];
  _originalFailureHandler = [NSThread mainThread].threadDictionary[GREYFailureHandlerKey];
  self.application = [[XCUIApplication alloc] init];

  static dispatch_once_t onceToken;
  dispatch_once(&onceToken, ^{
    [EarlGrey setHostApplicationCrashHandler:[self defaultCrashHandler]];
    // EarlGrey functional test blocks creation of remote object belonging to testing process. The
    // only exception is NSArray - there is one test case verifying the eDO utility for NSArray.
    [NSObject edo_disallowRemoteInvocationWithExclusion:@[ [NSArray class], [NSEnumerator class] ]];
    [self.application launch];
  });
  GREYHostApplicationDistantObject *hostApplication =
      [GREYHostApplicationDistantObject sharedInstance];
  if ([hostApplication hasOpenTestView]) {
    NSLog(@"Detected leaked open test view in setUp; resetting navigation stack.");
    [hostApplication resetNavigationStack];
  }
  [EarlGrey rotateDeviceToOrientation:UIDeviceOrientationPortrait error:nil];
}

- (void)openTestViewNamed:(NSString *)name {
  // Attempt to open the named view, the views are listed as a rows of a UITableView and tapping
  // it opens the view.
  NSError *error;
  id<GREYMatcher> cellMatcher = GREYAccessibilityLabel(name);
  [[EarlGrey selectElementWithMatcher:cellMatcher] performAction:GREYTap() error:&error];
  if (error) {
    // The view is probably not visible, scroll to top of the table view and go searching for it.
    [[EarlGrey selectElementWithMatcher:GREYKindOfClass([UITableView class])]
        performAction:GREYScrollToContentEdgeWithStartPoint(kGREYContentEdgeTop, 0.5, 0.5)];
    // Scroll to the cell we need and tap it.
    [[[EarlGrey selectElementWithMatcher:grey_allOf(cellMatcher, GREYInteractable(), nil)]
           usingSearchAction:GREYScrollInDirection(kGREYDirectionDown, 240)
        onElementWithMatcher:GREYKindOfClass([UITableView class])] performAction:GREYTap()];
  }
  NSString *conditionName = [NSString stringWithFormat:@"Wait for test view '%@' to open", name];
  GREYCondition *openCondition = [GREYCondition
      conditionWithName:conditionName
                  block:^BOOL {
                    return
                        [[GREYHostApplicationDistantObject sharedInstance] hasSettledOpenTestView];
                  }];
  BOOL opened = [openCondition waitWithTimeout:kOpenTestViewTimeout
                                  pollInterval:kOpenTestViewPollInterval];
  XCTAssertTrue(opened, @"Timed out after %.1fs waiting for test view '%@' to open.",
                kOpenTestViewTimeout, name);
}

- (void)tapBackButton {
  [[EarlGrey selectElementWithMatcher:GREYAllOfMatchers(@[
               GREYAccessibilityID(@"BackButton"),
               GREYKindOfClass([UIControl class]),
               GREYNot(GREYAccessibilityTrait(UIAccessibilityTraitNotEnabled)),
             ])] performAction:GREYTap()];
}

- (void)tapTabNamed:(NSString *)tabName {
  [[EarlGrey selectElementWithMatcher:[self matcherForTabNamed:tabName]] performAction:GREYTap()];
}

- (id<GREYMatcher>)matcherForTabNamed:(NSString *)tabName {
  return grey_allOf(GREYAccessibilityLabel(tabName),
                    GREYAccessibilityTrait(UIAccessibilityTraitButton), nil);
}

- (void)tearDown {
  [NSThread mainThread].threadDictionary[GREYFailureHandlerKey] = _originalFailureHandler;
  [[GREYHostApplicationDistantObject sharedInstance] resetNavigationStack];
  [[GREYConfiguration sharedConfiguration] reset];

  [super tearDown];
}

- (GREYHostApplicationCrashHandler)defaultCrashHandler {
  static GREYHostApplicationCrashHandler defaultCrashHandler;
  static dispatch_once_t once_token;
  dispatch_once(&once_token, ^{
    defaultCrashHandler = ^{
      NSLog(@"Test triggers app crash handler! App-under-test will be relaunched.");
      XCUIApplication *application = [[XCUIApplication alloc] init];
      [application launch];
    };
  });
  return defaultCrashHandler;
}

@end
