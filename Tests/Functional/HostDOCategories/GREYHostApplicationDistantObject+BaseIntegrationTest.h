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

#import "ExposedForTesting.h"

/** GREYHostApplicationDistantObject extension for the base test class. */
@interface GREYHostApplicationDistantObject (BaseIntegrationTest)

/**
 * Pops all view controllers in the current stack and returns to the root view controller.
 */
- (void)resetNavigationStack;

/**
 * @return @c YES if the root navigation controller currently presents a view controller or has
 *         pushed a test view controller above the root menu, @c NO otherwise.
 */
- (BOOL)hasOpenTestView;

/**
 * @return @c YES if the root navigation controller has a presented view controller (intentionally
 *         skipping presentation transition-settlement checks, which can stall system/out-of-process
 *         sheets such as Share Sheet) or has pushed a test view controller whose appearance
 *         transition has settled, @c NO otherwise.
 */
- (BOOL)hasSettledOpenTestView;

@end
