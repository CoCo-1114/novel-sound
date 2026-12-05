import Foundation
import WebKit
#if os(macOS)
import Cocoa
import FlutterMacOS
#else
import Flutter
import UIKit
#endif

final class SourceLoginBridge: NSObject, WKNavigationDelegate {
    private struct Flow {
        let profile: String
        let title: String
        let entry: URL
        let cookieURL: URL
        let hosts: [String]
        let cookieNames: [String]

        init?(_ args: [String: Any]) {
            guard let profile = Self.profile(args),
                  let title = args["title"] as? String, !title.isEmpty,
                  let start = args["entryUrl"] as? String, let entry = URL(string: start),
                  let scope = args["cookieUrl"] as? String, let cookieURL = URL(string: scope),
                  let hosts = args["navigationHosts"] as? [String], (1...16).contains(hosts.count),
                  let names = args["sessionCookies"] as? [String], (1...16).contains(names.count)
            else { return nil }
            self.profile = profile
            self.title = title
            self.entry = entry
            self.cookieURL = cookieURL
            self.hosts = hosts
            self.cookieNames = names
            guard allows(entry), allows(cookieURL) else { return nil }
        }

        static func profile(_ args: [String: Any]) -> String? {
            guard let name = args["profile"] as? String,
                  name.range(of: "^source_[a-f0-9]{48}$", options: .regularExpression) != nil
            else { return nil }
            return name
        }

        func allows(_ url: URL) -> Bool {
            guard url.scheme == "https", url.user == nil, url.password == nil,
                  url.port == nil || url.port == 443, let host = url.host?.lowercased()
            else { return false }
            return hosts.contains { $0 == host || ($0.hasPrefix("*.") && host.hasSuffix(String($0.dropFirst()))) }
        }

        func includes(_ cookie: HTTPCookie) -> Bool {
            guard let host = cookieURL.host?.lowercased() else { return false }
            let domain = cookie.domain.lowercased()
            let domainMatches = domain == host || (domain.hasPrefix(".")
                && (host == String(domain.dropFirst()) || host.hasSuffix(domain)))
            let path = cookieURL.path.isEmpty ? "/" : cookieURL.path
            let pathMatches = cookie.path == path || path.hasPrefix(cookie.path.hasSuffix("/") ? cookie.path : cookie.path + "/")
            return domainMatches && pathMatches && (cookie.expiresDate.map { $0 > Date() } ?? true)
        }
    }

    private static var active: SourceLoginBridge?
    private static var stores: [String: WKWebsiteDataStore] = [:]
    private let flow: Flow
    private let result: FlutterResult
    private let browser: WKWebView
    private var finished = false
    private var reading = false
    #if os(macOS)
    private var panel: NSWindow?
    #else
    private var navigation: UINavigationController?
    #endif

    private init(flow: Flow, result: @escaping FlutterResult) {
        self.flow = flow
        self.result = result
        let config = WKWebViewConfiguration()
        let store = Self.stores[flow.profile] ?? WKWebsiteDataStore.nonPersistent()
        Self.stores[flow.profile] = store
        config.websiteDataStore = store
        self.browser = WKWebView(frame: .zero, configuration: config)
        super.init()
        browser.navigationDelegate = self
    }

    static func register(messenger: FlutterBinaryMessenger) {
        let channel = FlutterMethodChannel(name: "fqapp/source_login", binaryMessenger: messenger)
        channel.setMethodCallHandler { call, result in
            DispatchQueue.main.async {
                let args = call.arguments as? [String: Any] ?? [:]
                switch call.method {
                case "cancelLogin":
                    if active?.flow.profile == Flow.profile(args) { active?.finish(nil) }
                    result(nil)
                case "clearSession":
                    guard let profile = Flow.profile(args) else {
                        result(FlutterError(code: "INVALID_LOGIN", message: "登录配置无效", details: nil))
                        return
                    }
                    guard active?.flow.profile != profile else {
                        result(FlutterError(code: "LOGIN_BUSY", message: "登录窗口正在处理", details: nil))
                        return
                    }
                    stores.removeValue(forKey: profile)
                    result(nil)
                case "login":
                    guard active == nil else {
                        result(FlutterError(code: "LOGIN_BUSY", message: "登录窗口正在处理", details: nil))
                        return
                    }
                    guard let flow = Flow(args) else {
                        result(FlutterError(code: "INVALID_LOGIN", message: "登录配置无效", details: nil))
                        return
                    }
                    let bridge = SourceLoginBridge(flow: flow, result: result)
                    active = bridge
                    guard bridge.present(dark: args["dark"] as? Bool == true) else {
                        active = nil
                        result(FlutterError(code: "NO_WINDOW", message: "窗口尚未就绪", details: nil))
                        return
                    }
                    bridge.browser.load(URLRequest(url: flow.entry))
                default:
                    result(FlutterMethodNotImplemented)
                }
            }
        }
    }

    @objc private func cancel() { finish(nil) }

    @objc private func accept() {
        guard !reading, let url = browser.url, flow.allows(url) else { return }
        reading = true
        browser.configuration.websiteDataStore.httpCookieStore.getAllCookies { [weak self] cookies in
            DispatchQueue.main.async {
                guard let self = self, !self.finished else { return }
                self.reading = false
                guard let url = self.browser.url, self.flow.allows(url) else { return }
                let scoped = cookies.filter(self.flow.includes)
                guard scoped.contains(where: { self.flow.cookieNames.contains($0.name) && !$0.value.isEmpty })
                else {
                    self.showError("请先在网页中完成登录。")
                    return
                }
                let header = scoped.map { "\($0.name)=\($0.value)" }.joined(separator: "; ")
                guard header.utf8.count <= 12 * 1024 else {
                    self.showError("读取到的登录会话过大。")
                    return
                }
                self.finish(header)
            }
        }
    }

    fileprivate func finish(_ session: String?) {
        guard !finished else { return }
        finished = true
        browser.stopLoading()
        let complete = {
            if Self.active === self { Self.active = nil }
            self.result(session)
        }
        #if os(macOS)
        if let window = panel {
            window.delegate = nil
            if let parent = window.sheetParent { parent.endSheet(window) }
            window.close()
            panel = nil
        }
        complete()
        #else
        if let window = navigation, window.presentingViewController != nil {
            window.dismiss(animated: true, completion: complete)
        } else { complete() }
        #endif
    }

    func webView(_ webView: WKWebView, decidePolicyFor action: WKNavigationAction,
                 decisionHandler: @escaping (WKNavigationActionPolicy) -> Void) {
        guard action.targetFrame != nil, let url = action.request.url, flow.allows(url) else {
            decisionHandler(.cancel)
            return
        }
        decisionHandler(.allow)
    }

    private func present(dark: Bool) -> Bool {
        #if os(macOS)
        guard let host = NSApplication.shared.keyWindow ?? NSApplication.shared.mainWindow else { return false }
        let window = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 800, height: 640),
                              styleMask: [.titled, .closable, .resizable], backing: .buffered, defer: false)
        window.title = flow.title
        window.isReleasedWhenClosed = false
        if dark { window.appearance = NSAppearance(named: .darkAqua) }
        guard let container = window.contentView else { return false }
        let cancel = NSButton(title: "取消", target: self, action: #selector(cancel))
        let done = NSButton(title: "完成登录", target: self, action: #selector(accept))
        let toolbar = NSStackView(views: [cancel, done])
        toolbar.spacing = 12
        toolbar.translatesAutoresizingMaskIntoConstraints = false
        browser.translatesAutoresizingMaskIntoConstraints = false
        container.addSubview(toolbar)
        container.addSubview(browser)
        NSLayoutConstraint.activate([
            toolbar.topAnchor.constraint(equalTo: container.topAnchor, constant: 10),
            toolbar.trailingAnchor.constraint(equalTo: container.trailingAnchor, constant: -12),
            browser.topAnchor.constraint(equalTo: toolbar.bottomAnchor, constant: 10),
            browser.leadingAnchor.constraint(equalTo: container.leadingAnchor),
            browser.trailingAnchor.constraint(equalTo: container.trailingAnchor),
            browser.bottomAnchor.constraint(equalTo: container.bottomAnchor)
        ])
        panel = window
        window.delegate = self
        host.beginSheet(window, completionHandler: nil)
        #else
        guard let host = SourceLoginBridge.topViewController() else { return false }
        let controller = UIViewController()
        controller.title = flow.title
        controller.view.backgroundColor = .systemBackground
        controller.navigationItem.leftBarButtonItem = UIBarButtonItem(
            title: "取消", style: .plain, target: self, action: #selector(cancel))
        controller.navigationItem.rightBarButtonItem = UIBarButtonItem(
            title: "完成登录", style: .done, target: self, action: #selector(accept))
        if dark { controller.overrideUserInterfaceStyle = .dark }
        browser.translatesAutoresizingMaskIntoConstraints = false
        controller.view.addSubview(browser)
        NSLayoutConstraint.activate([
            browser.topAnchor.constraint(equalTo: controller.view.safeAreaLayoutGuide.topAnchor),
            browser.leadingAnchor.constraint(equalTo: controller.view.leadingAnchor),
            browser.trailingAnchor.constraint(equalTo: controller.view.trailingAnchor),
            browser.bottomAnchor.constraint(equalTo: controller.view.bottomAnchor)
        ])
        let sheet = UINavigationController(rootViewController: controller)
        navigation = sheet
        host.present(sheet, animated: true)
        sheet.presentationController?.delegate = self
        #endif
        return true
    }

    private func showError(_ message: String) {
        #if os(macOS)
        guard let window = panel else { return }
        let alert = NSAlert()
        alert.messageText = message
        alert.beginSheetModal(for: window, completionHandler: nil)
        #else
        let alert = UIAlertController(title: message, message: nil, preferredStyle: .alert)
        alert.addAction(UIAlertAction(title: "好", style: .default))
        navigation?.topViewController?.present(alert, animated: true)
        #endif
    }

    #if os(iOS)
    static func topViewController() -> UIViewController? {
        let scenes = UIApplication.shared.connectedScenes.compactMap { $0 as? UIWindowScene }
        let scene = scenes.first { $0.activationState == .foregroundActive } ?? scenes.first
        var top = scene?.windows.first(where: { $0.isKeyWindow })?.rootViewController
            ?? scene?.windows.first?.rootViewController
        while let presented = top?.presentedViewController { top = presented }
        return top
    }
    #endif
}

#if os(macOS)
extension SourceLoginBridge: NSWindowDelegate {
    func windowShouldClose(_ sender: NSWindow) -> Bool { finish(nil); return false }
}
#else
extension SourceLoginBridge: UIAdaptivePresentationControllerDelegate {
    func presentationControllerDidDismiss(_ presentationController: UIPresentationController) { finish(nil) }
}
#endif
