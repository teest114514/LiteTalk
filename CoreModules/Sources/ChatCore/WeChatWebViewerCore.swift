import CryptoKit
import Foundation
#if canImport(SwiftUI) && canImport(WebKit)
import Observation
import SwiftUI
import WebKit
#endif

/// Where a page was opened from. The values are the scene numbers the WeChat client sends.
public enum WeChatWebScene: UInt32, Sendable, Equatable {
    case unknown = 0
    case directChat = 1
    case groupChat = 2
    case moments = 3
    case qrCode = 4
    case channels = 7
    case favorites = 14
}

public struct WeChatWebHeader: Codable, Equatable, Hashable, Sendable {
    public let name: String
    public let value: String

    public init(name: String, value: String) {
        self.name = name
        self.value = value
    }
}

/// WeChat's answer for one web address. It carries credential material: keep it in memory only.
public struct WeChatWebResolution: Codable, Equatable, Sendable {
    public let resolvedURL: String
    public let shareURL: String?
    public let title: String?
    public let content: String?
    public let username: String?
    public let a8key: String?
    public let actionCode: UInt32
    public let antispamTicket: String?
    public let httpHeaders: [WeChatWebHeader]
    public let cookieBase64: String?
    public let userAgent: String
    public let cgiName: String
    public let accountUsername: String?
    public let clientVersionHex: String?
    public let authenticated: Bool

    public var url: URL? { URL(string: resolvedURL) }

    public init(resolvedURL: String, shareURL: String? = nil, title: String? = nil, content: String? = nil,
                username: String? = nil, a8key: String? = nil, actionCode: UInt32 = 0,
                antispamTicket: String? = nil, httpHeaders: [WeChatWebHeader] = [], cookieBase64: String? = nil,
                userAgent: String, cgiName: String, accountUsername: String? = nil,
                clientVersionHex: String? = nil, authenticated: Bool) {
        self.resolvedURL = resolvedURL
        self.shareURL = shareURL
        self.title = title
        self.content = content
        self.username = username
        self.a8key = a8key
        self.actionCode = actionCode
        self.antispamTicket = antispamTicket
        self.httpHeaders = httpHeaders
        self.cookieBase64 = cookieBase64
        self.userAgent = userAgent
        self.cgiName = cgiName
        self.accountUsername = accountUsername
        self.clientVersionHex = clientVersionHex
        self.authenticated = authenticated
    }
}

public enum WeChatWebPolicy {
    private static let exactHosts: Set<String> = ["mp.weixin.qq.com", "open.weixin.qq.com", "mp.weixinbridge.com"]
    private static let suffixes = [".weixin.qq.com", ".qq.com", ".wechat.com"]

    /// WeChat-owned pages that do not yet carry an authorization ticket.
    public static func needsA8KeyUpgrade(url: URL) -> Bool {
        guard let scheme = url.scheme?.lowercased(), scheme == "http" || scheme == "https",
              let host = url.host?.lowercased(), !host.isEmpty else { return false }
        let owned = exactHosts.contains(host) || suffixes.contains { host.hasSuffix($0) }
        guard owned else { return false }
        let query = url.query ?? ""
        return !(query.contains("pass_ticket=") || query.contains("exportkey="))
    }

    /// Other schemes would launch another app without the person asking for it.
    public static func isAllowedNavigationScheme(_ scheme: String?) -> Bool {
        guard let scheme = scheme?.lowercased() else { return false }
        return ["http", "https", "about", "blob", "data"].contains(scheme)
    }

    /// One stable storage identity per WeChat account, so pages never share cookies across accounts.
    public static func accountDataStoreUUID(for account: String) -> UUID {
        let digest = SHA256.hash(data: Data(("xiaomei.webview.account:" + account).utf8))
        var bytes = Array(digest.prefix(16))
        bytes[6] = (bytes[6] & 0x0F) | 0x50
        bytes[8] = (bytes[8] & 0x3F) | 0x80
        return UUID(uuid: (bytes[0], bytes[1], bytes[2], bytes[3], bytes[4], bytes[5], bytes[6], bytes[7],
                           bytes[8], bytes[9], bytes[10], bytes[11], bytes[12], bytes[13], bytes[14], bytes[15]))
    }

    public static func defaultUserAgent(language: String = "zh_CN") -> String {
        #if os(iOS)
        "Mozilla/5.0 (iPhone; CPU iPhone OS 18_0 like Mac OS X) AppleWebKit/605.1.15 (KHTML, like Gecko) Mobile/15E148 MicroMessenger/7.0.20.1781(0x6700143B) MacWechat/3.8.7(0x13080712) UnifiedPCMac NetType/WIFI Language/\(language)"
        #else
        "Mozilla/5.0 (Macintosh; Intel Mac OS X 10_15_7) AppleWebKit/605.1.15 (KHTML, like Gecko) MicroMessenger/7.0.20.1781(0x6700143B) MacWechat/3.8.7(0x13080712) UnifiedPCMac NetType/WIFI Language/\(language)"
        #endif
    }

    private static func jsonString(_ value: String?) -> String {
        guard let value, let data = try? JSONSerialization.data(withJSONObject: [value]),
              let text = String(data: data, encoding: .utf8) else { return "null" }
        return String(text.dropFirst().dropLast())
    }

    /// Script that gives WeChat article pages the browser bridge they expect.
    public static func bridgeUserScriptSource(accountUsername: String?, accountDisplayName: String?) -> String {
        """
        (function () {
          if (window.WeixinJSBridge) { return; }
          window.__wxjs_environment = "browser";
          window.__xiaomei_account = { username: \(jsonString(accountUsername)), name: \(jsonString(accountDisplayName)) };
          var post = function (message) {
            try { window.webkit.messageHandlers.wxBridge.postMessage(message); } catch (e) {}
          };
          var respond = function (cb, data) {
            if (typeof cb === "function") { try { cb(data); } catch (e) {} }
          };
          var listeners = {};
          var handle = function (name, params, cb) {
            params = params || {};
            switch (name) {
              case "getNetworkType":
                respond(cb, { err_msg: "network_type:wifi", networkType: "wifi" });
                break;
              case "getFontSizeCallback":
              case "menu:setfont":
                respond(cb, { fontSize: 2, err_msg: "ok" });
                break;
              case "imagePreview":
                post({ action: "imagePreview", current: params.current || "", urls: params.urls || [] });
                respond(cb, { err_msg: "imagePreview:ok" });
                break;
              case "closeWindow":
                post({ action: "closeWindow" });
                respond(cb, { err_msg: "closeWindow:ok" });
                break;
              case "checkJsApi":
                respond(cb, { checkResult: "{}", err_msg: "checkJsApi:ok" });
                break;
              case "preVerifyJSAPI":
              case "reportAction":
              case "kvReport":
              case "getInstallState":
                respond(cb, { err_msg: name + ":ok" });
                break;
              default:
                // Native-only features are not offered, so pages fall back to their web interface.
                respond(cb, { err_msg: name + ":fail_nosupport" });
            }
          };
          window.WeixinJSBridge = {
            invoke: function (name, params, cb) { handle(name, params, cb); },
            call: function (name, params, cb) { handle(name, params, cb); },
            on: function (name, cb) { (listeners[name] = listeners[name] || []).push(cb); },
            log: function () {},
            _handleMessageFromWeixin: function () {}
          };
          var ready = function () {
            try { document.dispatchEvent(new Event("WeixinJSBridgeReady")); } catch (e) {}
          };
          if (document.readyState === "loading") {
            document.addEventListener("DOMContentLoaded", ready);
          } else {
            ready();
          }
        })();
        """
    }
}

#if canImport(SwiftUI) && canImport(WebKit)

public typealias WeChatWebResolver = @MainActor (
    _ url: URL, _ reason: UInt32, _ referer: URL?, _ cookieBase64: String?
) async -> WeChatWebResolution?

@Observable
@MainActor
public final class WeChatWebController {
    public var currentURL: URL
    public var pageTitle = ""
    public var estimatedProgress = 0.0
    public var isLoading = false
    public var canGoBack = false
    public var canGoForward = false
    public var isAuthenticated = false
    public var authStatusText = ""
    public var authAccountLabel: String?
    public var lastCookieBase64: String?
    public var lastCgiName: String?
    public var errorMessage: String?
    public var previewImageURLs: [URL] = []
    public var previewInitialURL: URL?
    public var shouldDismiss = false

    @ObservationIgnored public var reauthenticateAction: (() -> Void)?
    @ObservationIgnored public weak var webView: WKWebView?

    public init(url: URL) { currentURL = url }

    public func goBack() { webView?.goBack() }
    public func goForward() { webView?.goForward() }
    public func reload() {
        errorMessage = nil
        if webView?.url == nil { reauthenticateAction?() } else { webView?.reload() }
    }
    public func stopLoading() { webView?.stopLoading() }
    public func reauthenticate() { reauthenticateAction?() }
}

private final class WeakScriptHandler: NSObject, WKScriptMessageHandler {
    weak var target: WKScriptMessageHandler?
    init(_ target: WKScriptMessageHandler) { self.target = target }

    func userContentController(_ userContentController: WKUserContentController, didReceive message: WKScriptMessage) {
        target?.userContentController(userContentController, didReceive: message)
    }
}

/// Owns one account-scoped web view and loads pages through WeChat's address authorization.
@MainActor
public final class WeChatWebHost: NSObject, WKNavigationDelegate, WKUIDelegate, WKScriptMessageHandler {
    public let webView: WKWebView
    private let controller: WeChatWebController
    private let resolver: WeChatWebResolver?
    private let accountDisplayName: String?
    private var observations: [NSKeyValueObservation] = []
    private var loadTask: Task<Void, Never>?
    private var started = false
    private let initialURL: URL
    private var activeAuthHost: String?
    private var activeAuthHeaders: [WeChatWebHeader] = []
    private var lastHeaderInjectedURL: String?

    public init(controller: WeChatWebController, initialURL: URL, accountID: String?,
                accountDisplayName: String?, resolver: WeChatWebResolver?) {
        self.controller = controller
        self.resolver = resolver
        self.initialURL = initialURL
        self.accountDisplayName = accountDisplayName
        let configuration = WKWebViewConfiguration()
        configuration.websiteDataStore = accountID.map {
            WKWebsiteDataStore(forIdentifier: WeChatWebPolicy.accountDataStoreUUID(for: $0))
        } ?? .nonPersistent()
        configuration.defaultWebpagePreferences.allowsContentJavaScript = true
        #if os(iOS)
        configuration.allowsInlineMediaPlayback = true
        configuration.mediaTypesRequiringUserActionForPlayback = []
        #endif
        let script = WKUserScript(
            source: WeChatWebPolicy.bridgeUserScriptSource(accountUsername: accountID, accountDisplayName: accountDisplayName),
            injectionTime: .atDocumentStart, forMainFrameOnly: true)
        configuration.userContentController.addUserScript(script)
        webView = WKWebView(frame: .zero, configuration: configuration)
        super.init()
        configuration.userContentController.add(WeakScriptHandler(self), name: "wxBridge")
        webView.navigationDelegate = self
        webView.uiDelegate = self
        webView.allowsBackForwardNavigationGestures = true
        webView.customUserAgent = WeChatWebPolicy.defaultUserAgent()
        controller.webView = webView
        controller.authAccountLabel = accountDisplayName
        controller.reauthenticateAction = { [weak self] in self?.reauthenticate() }
        observe()
    }

    private func observe() {
        let c = controller
        observations = [
            webView.observe(\.title, options: [.new]) { view, _ in
                let title = view.title ?? ""
                Task { @MainActor in if !title.isEmpty { c.pageTitle = title } }
            },
            webView.observe(\.url, options: [.new]) { view, _ in
                let url = view.url
                Task { @MainActor in if let url { c.currentURL = url } }
            },
            webView.observe(\.estimatedProgress, options: [.new]) { view, _ in
                let value = view.estimatedProgress
                Task { @MainActor in c.estimatedProgress = value }
            },
            webView.observe(\.isLoading, options: [.new]) { view, _ in
                let value = view.isLoading
                Task { @MainActor in c.isLoading = value }
            },
            webView.observe(\.canGoBack, options: [.new]) { view, _ in
                let value = view.canGoBack
                Task { @MainActor in c.canGoBack = value }
            },
            webView.observe(\.canGoForward, options: [.new]) { view, _ in
                let value = view.canGoForward
                Task { @MainActor in c.canGoForward = value }
            },
        ]
    }

    /// Load the first page once.
    public func startIfNeeded() {
        guard !started else { return }
        started = true
        navigate(initialURL, reason: 0, referer: nil, force: true)
    }

    public func reauthenticate() {
        navigate(controller.currentURL, reason: 1, referer: nil, force: true)
    }

    public func teardown() {
        loadTask?.cancel()
        observations.removeAll()
        webView.configuration.userContentController.removeScriptMessageHandler(forName: "wxBridge")
        webView.configuration.userContentController.removeAllUserScripts()
        webView.navigationDelegate = nil
        webView.uiDelegate = nil
    }

    private func navigate(_ url: URL, reason: UInt32, referer: URL?, force: Bool) {
        loadTask?.cancel()
        controller.errorMessage = nil
        controller.isLoading = true
        let wantsResolution = force || WeChatWebPolicy.needsA8KeyUpgrade(url: url)
        loadTask = Task { @MainActor [weak self] in
            guard let self else { return }
            var request = URLRequest(url: url)
            if wantsResolution, let resolver,
               let resolution = await resolver(url, reason, referer, controller.lastCookieBase64) {
                guard !Task.isCancelled else { return }
                let target = resolution.url ?? url
                request = URLRequest(url: target)
                for header in resolution.httpHeaders {
                    request.setValue(header.value, forHTTPHeaderField: header.name)
                }
                activeAuthHost = target.host?.lowercased()
                activeAuthHeaders = resolution.httpHeaders
                lastHeaderInjectedURL = nil
                webView.customUserAgent = resolution.userAgent
                controller.lastCookieBase64 = resolution.cookieBase64 ?? controller.lastCookieBase64
                controller.lastCgiName = resolution.cgiName
                controller.isAuthenticated = resolution.authenticated
                controller.authStatusText = resolution.authenticated
                    ? "已使用当前微信身份" : "未获得微信身份（\(resolution.cgiName)）"
            } else {
                guard !Task.isCancelled else { return }
                webView.customUserAgent = WeChatWebPolicy.defaultUserAgent()
                activeAuthHost = nil
                activeAuthHeaders = []
                controller.isAuthenticated = false
                controller.authStatusText = resolver == nil ? "未连接微信" : "未获得微信身份"
            }
            webView.load(request)
        }
    }

    // MARK: WKNavigationDelegate

    public func webView(_ webView: WKWebView, decidePolicyFor navigationAction: WKNavigationAction,
                        decisionHandler: @escaping @MainActor (WKNavigationActionPolicy) -> Void) {
        guard let url = navigationAction.request.url else { decisionHandler(.cancel); return }
        guard WeChatWebPolicy.isAllowedNavigationScheme(url.scheme) else { decisionHandler(.cancel); return }
        if navigationAction.navigationType == .linkActivated,
           navigationAction.targetFrame?.isMainFrame == true,
           resolver != nil, WeChatWebPolicy.needsA8KeyUpgrade(url: url) {
            decisionHandler(.cancel)
            navigate(url, reason: 1, referer: webView.url, force: false)
            return
        }
        // A redirect on the authorized host drops custom headers; load it again with them.
        if navigationAction.targetFrame?.isMainFrame == true,
           navigationAction.navigationType != .backForward,
           let host = url.host?.lowercased(), host == activeAuthHost,
           let first = activeAuthHeaders.first,
           navigationAction.request.value(forHTTPHeaderField: first.name) == nil,
           lastHeaderInjectedURL != url.absoluteString {
            lastHeaderInjectedURL = url.absoluteString
            var request = navigationAction.request
            for header in activeAuthHeaders { request.setValue(header.value, forHTTPHeaderField: header.name) }
            decisionHandler(.cancel)
            webView.load(request)
            return
        }
        decisionHandler(.allow)
    }

    public func webView(_ webView: WKWebView, didFail navigation: WKNavigation!, withError error: Error) {
        report(error)
    }

    public func webView(_ webView: WKWebView, didFailProvisionalNavigation navigation: WKNavigation!,
                        withError error: Error) {
        report(error)
    }

    private func report(_ error: Error) {
        let ns = error as NSError
        guard !(ns.domain == NSURLErrorDomain && ns.code == NSURLErrorCancelled) else { return }
        controller.errorMessage = ns.localizedDescription
    }

    // MARK: WKUIDelegate

    public func webView(_ webView: WKWebView, createWebViewWith configuration: WKWebViewConfiguration,
                        for navigationAction: WKNavigationAction, windowFeatures: WKWindowFeatures) -> WKWebView? {
        if let url = navigationAction.request.url, WeChatWebPolicy.isAllowedNavigationScheme(url.scheme) {
            navigate(url, reason: 1, referer: webView.url, force: false)
        }
        return nil
    }

    public func webView(_ webView: WKWebView, runJavaScriptAlertPanelWithMessage message: String,
                        initiatedByFrame frame: WKFrameInfo, completionHandler: @escaping @MainActor () -> Void) {
        completionHandler()
    }

    public func webView(_ webView: WKWebView, runJavaScriptConfirmPanelWithMessage message: String,
                        initiatedByFrame frame: WKFrameInfo, completionHandler: @escaping @MainActor (Bool) -> Void) {
        completionHandler(false)
    }

    public func webView(_ webView: WKWebView, runJavaScriptTextInputPanelWithPrompt prompt: String,
                        defaultText: String?, initiatedByFrame frame: WKFrameInfo,
                        completionHandler: @escaping @MainActor (String?) -> Void) {
        completionHandler(nil)
    }

    // MARK: WKScriptMessageHandler

    public func userContentController(_ userContentController: WKUserContentController,
                                      didReceive message: WKScriptMessage) {
        guard let body = message.body as? [String: Any], let action = body["action"] as? String else { return }
        switch action {
        case "imagePreview":
            let urls = (body["urls"] as? [String] ?? []).compactMap(URL.init(string:))
                .filter { ["http", "https"].contains($0.scheme?.lowercased() ?? "") }
            guard !urls.isEmpty else { return }
            let current = (body["current"] as? String).flatMap(URL.init(string:))
            controller.previewImageURLs = urls
            controller.previewInitialURL = current.flatMap { urls.contains($0) ? $0 : nil } ?? urls[0]
        case "closeWindow":
            controller.shouldDismiss = true
        default:
            break
        }
    }
}

#if os(iOS)
private struct WeChatPlatformWebView: UIViewRepresentable {
    let host: WeChatWebHost
    func makeUIView(context: Context) -> WKWebView { host.startIfNeeded(); return host.webView }
    func updateUIView(_ uiView: WKWebView, context: Context) {}
    static func dismantleUIView(_ uiView: WKWebView, coordinator: ()) {}
}
#elseif os(macOS)
private struct WeChatPlatformWebView: NSViewRepresentable {
    let host: WeChatWebHost
    func makeNSView(context: Context) -> WKWebView { host.startIfNeeded(); return host.webView }
    func updateNSView(_ nsView: WKWebView, context: Context) {}
}
#endif

private struct WeChatImagePreview: View {
    let urls: [URL]
    let initial: URL
    @Environment(\.dismiss) private var dismiss

    var body: some View {
        NavigationStack {
            ScrollViewReader { proxy in
                ScrollView(.horizontal) {
                    LazyHStack(spacing: 0) {
                        ForEach(urls, id: \.self) { url in
                            AsyncImage(url: url) { phase in
                                switch phase {
                                case .success(let image): image.resizable().scaledToFit()
                                case .failure: Image(systemName: "photo").font(.largeTitle).foregroundStyle(.secondary)
                                default: ProgressView()
                                }
                            }
                            .containerRelativeFrame(.horizontal)
                            .id(url)
                        }
                    }
                }
                .scrollTargetBehavior(.paging)
                .onAppear { proxy.scrollTo(initial) }
            }
            .toolbar { ToolbarItem(placement: .cancellationAction) { Button("关闭") { dismiss() } } }
        }
    }
}

/// An in-app browser that opens WeChat pages (official account articles, H5 pages) as the current account.
public struct WeChatWebViewer: View {
    @Environment(\.dismiss) private var dismiss
    @State private var controller: WeChatWebController
    @State private var host: WeChatWebHost
    private let initialTitle: String?

    public init(initialURL: URL, initialTitle: String? = nil, accountID: String? = nil,
                accountDisplayName: String? = nil, resolver: WeChatWebResolver? = nil) {
        let controller = WeChatWebController(url: initialURL)
        _controller = State(initialValue: controller)
        _host = State(initialValue: WeChatWebHost(controller: controller, initialURL: initialURL,
                                                  accountID: accountID, accountDisplayName: accountDisplayName,
                                                  resolver: resolver))
        self.initialTitle = initialTitle
    }

    private var title: String {
        controller.pageTitle.isEmpty ? (initialTitle ?? controller.currentURL.host() ?? "网页") : controller.pageTitle
    }

    public var body: some View {
        NavigationStack {
            VStack(spacing: 0) {
                if controller.isLoading {
                    ProgressView(value: max(0.05, controller.estimatedProgress)).progressViewStyle(.linear)
                }
                ZStack {
                    WeChatPlatformWebView(host: host)
                    if let message = controller.errorMessage {
                        VStack(spacing: 12) {
                            Image(systemName: "exclamationmark.triangle").font(.largeTitle)
                            Text(message).font(.footnote).multilineTextAlignment(.center)
                            Button("重试") { controller.reauthenticate() }.buttonStyle(.borderedProminent)
                        }
                        .padding(24)
                        .background(.regularMaterial, in: RoundedRectangle(cornerRadius: 14))
                        .padding()
                    }
                }
                bottomBar
            }
            .navigationTitle(title)
            #if os(iOS)
            .navigationBarTitleDisplayMode(.inline)
            #endif
            .toolbar {
                ToolbarItem(placement: .cancellationAction) { Button("关闭") { dismiss() } }
                ToolbarItem(placement: .primaryAction) {
                    Menu {
                        Button { controller.reload() } label: { Label("刷新", systemImage: "arrow.clockwise") }
                        Button { controller.reauthenticate() } label: {
                            Label("重新获取微信身份", systemImage: "person.crop.circle.badge.checkmark")
                        }
                        Button { copyLink() } label: { Label("复制链接", systemImage: "link") }
                        if !controller.authStatusText.isEmpty {
                            Text(verbatim: controller.authStatusText)
                        }
                        ShareLink(item: controller.currentURL)
                    } label: { Image(systemName: "ellipsis.circle") }
                }
            }
        }
        .onChange(of: controller.shouldDismiss) { _, value in if value { dismiss() } }
        .onDisappear { host.teardown() }
        .sheet(isPresented: Binding(get: { controller.previewInitialURL != nil },
                                    set: { if !$0 { controller.previewInitialURL = nil } })) {
            if let initial = controller.previewInitialURL {
                WeChatImagePreview(urls: controller.previewImageURLs, initial: initial)
            }
        }
    }

    private var bottomBar: some View {
        HStack {
            Button { controller.goBack() } label: { Image(systemName: "chevron.backward") }
                .disabled(!controller.canGoBack)
            Button { controller.goForward() } label: { Image(systemName: "chevron.forward") }
                .disabled(!controller.canGoForward)
            Spacer()
            HStack(spacing: 4) {
                if controller.isAuthenticated {
                    Image(systemName: "person.crop.circle.badge.checkmark").foregroundStyle(.green)
                    Text(verbatim: controller.authAccountLabel ?? "微信身份")
                } else {
                    Image(systemName: "globe")
                    Text(verbatim: controller.currentURL.host() ?? "")
                }
            }
            .font(.footnote)
            .lineLimit(1)
            .padding(.horizontal, 10).padding(.vertical, 5)
            .background(.thinMaterial, in: Capsule())
            .onTapGesture { if !controller.isAuthenticated { controller.reauthenticate() } }
            Spacer()
            if controller.isLoading {
                Button { controller.stopLoading() } label: { Image(systemName: "xmark") }
            } else {
                Button { controller.reload() } label: { Image(systemName: "arrow.clockwise") }
            }
        }
        .padding(.horizontal)
        .frame(minHeight: 44)
        .background(.bar)
    }

    private func copyLink() {
        let text = controller.currentURL.absoluteString
        #if os(iOS)
        UIPasteboard.general.string = text
        #elseif os(macOS)
        NSPasteboard.general.clearContents()
        NSPasteboard.general.setString(text, forType: .string)
        #endif
    }
}
#endif
