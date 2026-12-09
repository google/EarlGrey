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

#import "XCTestCase+GREYSystemAlertHandler.h"

#import "GREYSystemAlertHandler.h"

@implementation XCTestCase (GREYSystemAlertHandler)

#if TARGET_OS_IOS
- (NSString *)grey_systemAlertTextWithError:(NSError **)error {
  return [[GREYSystemAlertHandler sharedHandler] systemAlertTextWithError:error];
}

- (GREYSystemAlertType)grey_systemAlertType {
  return [[GREYSystemAlertHandler sharedHandler] systemAlertType];
}

- (BOOL)grey_acceptSystemDialogWithError:(NSError **)error {
  return [[GREYSystemAlertHandler sharedHandler] acceptSystemDialogWithError:error];
}

- (BOOL)grey_denySystemDialogWithError:(NSError **)error {
  return [[GREYSystemAlertHandler sharedHandler] denySystemDialogWithError:error];
}

- (BOOL)grey_tapSystemDialogButtonWithText:(NSString *)text error:(NSError **)error {
  return [[GREYSystemAlertHandler sharedHandler] tapSystemDialogButtonWithText:text error:error];
}

- (BOOL)grey_typeSystemAlertText:(NSString *)textToType
              forPlaceholderText:(NSString *)placeholderText
                           error:(NSError **)error {
  return [[GREYSystemAlertHandler sharedHandler] typeSystemAlertText:textToType
                                                  forPlaceholderText:placeholderText
                                                               error:error];
}

- (BOOL)grey_waitForAlertVisibility:(BOOL)visible withTimeout:(CFTimeInterval)seconds {
  return [[GREYSystemAlertHandler sharedHandler] waitForAlertVisibility:visible
                                                            withTimeout:seconds];
}
#endif  // TARGET_OS_IOS

@end
