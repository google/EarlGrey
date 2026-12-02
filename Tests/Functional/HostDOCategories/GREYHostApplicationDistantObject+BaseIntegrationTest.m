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

#import "GREYHostApplicationDistantObject+BaseIntegrationTest.h"

#import "ExposedForTesting.h"

static UINavigationController *NavigationControllerFromWindow(UIWindow *window) {
  UIViewController *rootViewController = window.rootViewController;
  if ([rootViewController isKindOfClass:[UINavigationController class]]) {
    return (UINavigationController *)rootViewController;
  }
  return rootViewController.navigationController;
}

static UINavigationController *RootNavigationController(void) {
  UINavigationController *navController = NavigationControllerFromWindow(GREYUILibUtils.window);
  if (navController) {
    return navController;
  }
  for (UIWindow *window in GREYUILibUtilsGetAllWindowsFromConnectedScenes()) {
    navController = NavigationControllerFromWindow(window);
    if (navController) {
      return navController;
    }
  }
  return nil;
}

static void ResetRootTableView(UITableView *tableView) {
  NSIndexPath *selectedIndexPath = tableView.indexPathForSelectedRow;
  if (selectedIndexPath) {
    [tableView deselectRowAtIndexPath:selectedIndexPath animated:NO];
  }
  [tableView setContentOffset:CGPointMake(0, -tableView.adjustedContentInset.top) animated:NO];
}

@implementation GREYHostApplicationDistantObject (BaseIntegrationTest)

- (BOOL)hasOpenTestView {
  UINavigationController *navController = RootNavigationController();
  if (!navController) {
    return NO;
  }
  return navController.presentedViewController != nil || navController.viewControllers.count > 1;
}

- (BOOL)hasSettledOpenTestView {
  UINavigationController *navController = RootNavigationController();
  if (!navController) {
    return NO;
  }
  // Intentionally skip isBeingPresented / transitionCoordinator checks for presented controllers:
  // system/out-of-process sheets (e.g., Share Sheet) can stall on presentation transition
  // settlement.
  if (navController.presentedViewController != nil) {
    return YES;
  }
  if (navController.viewControllers.count <= 1) {
    return NO;
  }
  UIViewController *topViewController = navController.topViewController;
  return topViewController.viewIfLoaded.window != nil &&
         !topViewController.isMovingToParentViewController &&
         navController.transitionCoordinator == nil;
}

- (void)resetNavigationStack {
  UINavigationController *navController = RootNavigationController();
  if (navController.presentedViewController) {
    [navController dismissViewControllerAnimated:NO completion:nil];
  }
  [navController.view.layer removeAllAnimations];
  [navController popToRootViewControllerAnimated:NO];
  UIView *rootView = navController.topViewController.view;
  if ([rootView isKindOfClass:[UITableView class]]) {
    ResetRootTableView((UITableView *)rootView);
  } else {
    for (UIView *subview in rootView.subviews) {
      if ([subview isKindOfClass:[UITableView class]]) {
        ResetRootTableView((UITableView *)subview);
      }
    }
  }
}

@end
