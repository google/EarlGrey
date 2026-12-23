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

#if canImport(Testing) && compiler(>=6.1)
  import Testing
  import XCUIAutomation
  private enum AppLauncher {
    @MainActor static var didLaunch = false

    @MainActor
    static func launchIfNeeded() {
      guard !didLaunch else { return }
      EarlGrey.setHostApplicationCrashHandler {
        XCUIApplication().launch()
      }
      XCUIApplication().launch()
      didLaunch = true
    }
  }

  /// Launches the host application once before the first test case and resets EarlGrey
  /// configuration and the navigation stack after each test case (running before `.earlGrey` crash
  /// recovery).
  private struct AppLifecycleTrait: SuiteTrait, TestScoping {
    var isRecursive: Bool { true }

    func provideScope(
      for test: Test,
      testCase: Test.Case?,
      performing function: @Sendable () async throws -> Void
    ) async throws {
      await AppLauncher.launchIfNeeded()
      defer {
        GREYConfiguration.shared.reset()
        let host = unsafeBitCast(
          GREYHostApplicationDistantObject.sharedInstance,
          to: SwiftTestsHost.self)
        host.resetNavigationStack()
      }
      try await function()
    }
  }

  extension Trait where Self == AppLifecycleTrait {
    fileprivate static var appLifecycle: Self { Self() }
  }

  @Suite(.earlGrey, .appLifecycle)
  struct SwiftTestingTests {
    @Test
    func openingViewAndAsserting() async throws {
      try await EarlGrey.selectElement(with: grey_text("Basic Views"))
        .perform(grey_tap())
      try await EarlGrey.selectElement(with: grey_text("Tab 2"))
        .assert(grey_sufficientlyVisible())
    }

    @Test
    func typingTextAsync() async throws {
      try await EarlGrey.selectElement(with: grey_text("Basic Views"))
        .perform(grey_tap())
      try await EarlGrey.selectElement(with: grey_text("Tab 2"))
        .perform(grey_tap())
      try await EarlGrey.selectElement(with: grey_accessibilityID("foo"))
        .perform(grey_typeText("Swift Testing"))
        .assert(grey_text("Swift Testing"))
    }

    @Test
    func recordsSwiftTestingIssueOnFailure() async {
      await withKnownIssue("EarlGrey should record a Swift Testing Issue when GREYFail runs") {
        await MainActor.run {
          GREYFail("Simulated Swift Testing failure", "Simulated Swift Testing failure")
        }
      } matching: { issue in
        issue.error == nil
          && issue.comments.contains { $0.rawValue.contains("Simulated Swift Testing failure") }
      }
    }
  }
#endif
