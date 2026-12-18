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

#import "GREYFailureHandler.h"

@class GREYFrameworkException;

NS_ASSUME_NONNULL_BEGIN

/**
 * Failure handler that prints formatted exceptions and stack traces on failure,
 * including paths to the application's screenshots and saving them. It also prints
 * the UI hierarchy at the point of failure.
 */
@interface GREYDefaultFailureHandler : NSObject <GREYFailureHandler>

/**
 * Saves failure screenshots for @c exception and returns a formatted log containing @c details,
 * screenshot paths, and the application UI hierarchy.
 *
 * @param exception The exception causing the failure.
 * @param details   The detail string passed into the failure handler.
 *
 * @return The formatted failure log string.
 */
- (NSString *)formattedLogForException:(GREYFrameworkException *)exception
                               details:(nullable NSString *)details;

@end

NS_ASSUME_NONNULL_END
