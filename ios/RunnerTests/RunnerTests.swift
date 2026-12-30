import AVFoundation
import Flutter
import UIKit
import XCTest
#if LEGADO_WEBVIEW_INTEGRATION
import integration_test
#endif
@testable import Runner

class LegadoWebViewTests: XCTestCase {
  #if LEGADO_WEBVIEW_INTEGRATION
  // The integration test host launches the Dart suite once. Keep the native
  // tests off the same window until integration_test reports its results.
  override class func setUp() {
    super.setUp()
    let reported = XCTNSPredicateExpectation(
      predicate: NSPredicate { _, _ in IntegrationTestPlugin.instance().testResults != nil },
      object: nil
    )
    let status = XCTWaiter.wait(for: [reported], timeout: 150)
    XCTAssertEqual(status, .completed, "Timed out waiting for the Flutter WebView suite")
  }

  func testFlutterWebViewResults() throws {
    let results = try XCTUnwrap(IntegrationTestPlugin.instance().testResults)
    XCTAssertEqual(results.count, 7)
    for (name, result) in results.sorted(by: { $0.key < $1.key }) {
      XCTAssertEqual(result, "success", name)
      if result == "success" {
        print("LEGADO_FLUTTER_PASS \(name)")
      }
    }
  }
  #endif

  func testScriptResultsKeepNativeJSONTypesAndStrings() throws {
    XCTAssertNil(try LegadoWebViewTiming.scriptResult(nil))
    XCTAssertNil(try LegadoWebViewTiming.scriptResult(NSNull()))
    XCTAssertEqual(try LegadoWebViewTiming.scriptResult(""), "")
    XCTAssertEqual(try LegadoWebViewTiming.scriptResult("null"), "null")
    XCTAssertEqual(try LegadoWebViewTiming.scriptResult(false), "false")
    XCTAssertEqual(try LegadoWebViewTiming.scriptResult(0), "0")
    let object = try XCTUnwrap(LegadoWebViewTiming.scriptResult(["name": "章节"]))
    XCTAssertEqual(try JSONDecoder().decode([String: String].self, from: Data(object.utf8)), ["name": "章节"])
    let list = try XCTUnwrap(LegadoWebViewTiming.scriptResult(["/a", "/b"]))
    XCTAssertEqual(try JSONDecoder().decode([String].self, from: Data(list.utf8)), ["/a", "/b"])
  }

  func testBoundedPollingAndDeadline() {
    let timing = LegadoWebViewTiming(timeoutMs: 2000, started: 11)
    XCTAssertTrue(timing.isActive(at: 12.5))
    XCTAssertFalse(timing.isActive(at: 13))
    XCTAssertTrue(LegadoWebViewTiming(timeoutMs: nil, started: 11).isActive(at: 500))
    XCTAssertEqual(LegadoWebViewTiming.initialDelay(0, hasJs: false), 1)
    XCTAssertEqual(LegadoWebViewTiming.initialDelay(0, hasJs: true), 0.1)
    XCTAssertEqual((0...5).compactMap(LegadoWebViewTiming.retryDelay), [0.2, 0.4, 0.6, 0.8, 1, 1])
    XCTAssertEqual(LegadoWebViewTiming.retryDelay(30), 1)
    XCTAssertNil(LegadoWebViewTiming.retryDelay(31))
  }

  @MainActor
  private func fetch(
    _ options: [String: Any], on bridge: LegadoWebViewBridge? = nil
  ) throws -> [String: Any] {
    let bridge = bridge ?? LegadoWebViewBridge()
    let finished = expectation(description: "WKWebView completed the local document")
    var response: Any?
    var args: [String: Any] = [
      "url": "https://books.example.test/index",
      "html": "<!doctype html><title>本地书目</title><body>章节</body>",
      "timeoutMs": 8000
    ]
    args.merge(options) { _, new in new }
    let call = FlutterMethodCall(methodName: "fetch", arguments: args)
    bridge.startFetch(call: call) { value in
      response = value
      finished.fulfill()
    }
    withExtendedLifetime(bridge) { wait(for: [finished], timeout: 9) }
    return try XCTUnwrap(response as? [String: Any], String(describing: response))
  }

  @MainActor
  func testExistingModalRejectsInteractiveRequestWithoutReservingBridge() throws {
    let root = try XCTUnwrap(UIApplication.shared.connectedScenes
      .compactMap { $0 as? UIWindowScene }
      .flatMap { $0.windows }
      .first(where: { $0.isKeyWindow })?.rootViewController)
    let sheet = UIViewController()
    let presented = expectation(description: "Unrelated sheet is visible")
    root.present(sheet, animated: false) { presented.fulfill() }
    wait(for: [presented], timeout: 3)
    XCTAssertTrue(root.presentedViewController === sheet)
    let bridge = LegadoWebViewBridge()
    let call = FlutterMethodCall(methodName: "fetch", arguments: [
      "url": "https://books.example.test/index", "html": "<title>本地</title>", "interactive": true,
    ] as [String: Any])
    var failure: FlutterError?
    bridge.startFetch(call: call) { failure = $0 as? FlutterError }
    XCTAssertEqual(failure?.code, "BUSY")
    let dismissed = expectation(description: "UIKit finished dismissing the existing sheet")
    sheet.dismiss(animated: false) { dismissed.fulfill() }
    wait(for: [dismissed], timeout: 3)
    let payload = try fetch(["js": "document.title"], on: bridge)
    XCTAssertEqual(payload["jsResult"] as? String, "本地书目")
  }

  @MainActor
  func testCancelButtonImmediatelyReleasesWindow() throws {
    let root = try XCTUnwrap(UIApplication.shared.connectedScenes
      .compactMap { $0 as? UIWindowScene }
      .flatMap { $0.windows }
      .first(where: { $0.isKeyWindow })?.rootViewController)
    let bridge = LegadoWebViewBridge()
    let call = FlutterMethodCall(methodName: "fetch", arguments: [
      "url": "https://books.example.test/index", "html": "<title>本地</title>", "interactive": true,
    ] as [String: Any])
    var responses: [String] = []
    let existingChildren = root.children
    let host = try XCTUnwrap(root.view.window)
    bridge.startFetch(call: call) { responses.append(($0 as? FlutterError)?.code ?? "unexpected") }
    let browser = try XCTUnwrap(host.windowScene?.windows.first { $0.isKeyWindow })
    XCTAssertFalse(browser === host)
    let nav = try XCTUnwrap(browser.rootViewController as? UINavigationController)
    XCTAssertTrue(nav.view.window === browser)
    XCTAssertTrue(nav.view.accessibilityViewIsModal)
    let button = try XCTUnwrap(nav.topViewController?.navigationItem.leftBarButtonItem)
    let action = try XCTUnwrap(button.action)
    XCTAssertTrue(UIApplication.shared.sendAction(action, to: button.target, from: button, for: nil))
    XCTAssertEqual(responses, ["CANCELLED"])
    XCTAssertNil(root.presentedViewController)
    XCTAssertNil(nav.parent)
    XCTAssertNil(nav.view.superview)
    XCTAssertNil(nav.view.window)
    XCTAssertTrue(browser.isHidden)
    XCTAssertNil(browser.rootViewController)
    XCTAssertTrue(host.isKeyWindow)
    let payload = try fetch(["js": "document.title"], on: bridge)
    XCTAssertEqual(payload["jsResult"] as? String, "本地书目")
    XCTAssertEqual(responses, ["CANCELLED"])
    XCTAssertEqual(root.children, existingChildren)
    XCTAssertTrue(host.isKeyWindow)
  }

  @MainActor
  func testWebKitWaitsForJSAndReturnsAnArrayOfObjects() throws {
    let payload = try fetch([
      "js": """
        window.reads = (window.reads || 0) + 1;
        window.reads < 2 ? null : [{title: document.title}]
        """
    ])
    let result = try XCTUnwrap(payload["jsResult"] as? String)
    let decoded = try JSONDecoder().decode([[String: String]].self, from: Data(result.utf8))
    XCTAssertEqual(decoded, [["title": "本地书目"]])
  }

  @MainActor
  func testLateNavigationUsesOnlyOneTrigger() throws {
    let payload = try fetch([
      "matchNavigation": true,
      "sourceRegex": "https://books[.]example[.]test/ready/[0-9]+",
      "js": """
        window.triggers = (window.triggers || 0) + 1;
        setTimeout(() => { location.href = "https://books.example.test/ready/" + window.triggers }, 1400)
        """
    ])
    XCTAssertEqual(payload["overrideUrl"] as? String, "https://books.example.test/ready/1")
  }
}

class RunnerTests: XCTestCase {
  func testRoleResetRestoresEngineSelection() throws {
    let voices = AVSpeechSynthesisVoice.speechVoices()
    let defaultID = AVSpeechSynthesisVoice(language: "zh-CN")?.identifier
    guard let narrator = voices.first(where: { $0.identifier != defaultID }),
          let role = voices.first(where: { $0.identifier != narrator.identifier }) else {
      throw XCTSkip("Two installed voices required")
    }
    let bridge = SystemTtsBridge()
    func send(_ method: String, _ arguments: [String: String]) {
      bridge.handle(FlutterMethodCall(methodName: method, arguments: arguments)) { value in
        XCTAssertFalse(value is FlutterError)
      }
    }
    let data = try JSONSerialization.data(withJSONObject: [
      "name": narrator.name, "locale": narrator.language
    ])
    send("initialize", ["engine": String(decoding: data, as: UTF8.self)])
    XCTAssertEqual(bridge.voice?.identifier, narrator.identifier)
    send("setVoice", ["voice": role.identifier])
    XCTAssertEqual(bridge.voice?.identifier, role.identifier)
    send("setVoice", [:])
    XCTAssertEqual(bridge.voice?.identifier, narrator.identifier)
  }
}
