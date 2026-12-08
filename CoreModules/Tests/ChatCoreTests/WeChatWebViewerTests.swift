import ChatCore
import Foundation
import XCTest

final class WeChatWebViewerTests: XCTestCase {
    func testA8KeyUpgradeOnlyForWeChatPagesWithoutTicket() {
        XCTAssertTrue(WeChatWebPolicy.needsA8KeyUpgrade(url: URL(string: "https://mp.weixin.qq.com/s/abc")!))
        XCTAssertTrue(WeChatWebPolicy.needsA8KeyUpgrade(url: URL(string: "https://news.qq.com/a")!))
        XCTAssertFalse(WeChatWebPolicy.needsA8KeyUpgrade(
            url: URL(string: "https://mp.weixin.qq.com/s/abc?pass_ticket=x")!))
        XCTAssertFalse(WeChatWebPolicy.needsA8KeyUpgrade(
            url: URL(string: "https://mp.weixin.qq.com/s?exportkey=y")!))
        XCTAssertFalse(WeChatWebPolicy.needsA8KeyUpgrade(url: URL(string: "https://example.com/")!))
        XCTAssertFalse(WeChatWebPolicy.needsA8KeyUpgrade(url: URL(string: "weixin://dl/scan")!))
    }

    func testNavigationSchemes() {
        for scheme in ["http", "https", "about", "blob", "data"] {
            XCTAssertTrue(WeChatWebPolicy.isAllowedNavigationScheme(scheme), scheme)
        }
        for scheme in ["weixin", "javascript", "file", "tel", "mailto", nil] {
            XCTAssertFalse(WeChatWebPolicy.isAllowedNavigationScheme(scheme), scheme ?? "nil")
        }
    }

    func testDataStoreIdentityIsPerAccount() {
        let a = WeChatWebPolicy.accountDataStoreUUID(for: "wxid_a")
        XCTAssertEqual(a, WeChatWebPolicy.accountDataStoreUUID(for: "wxid_a"))
        XCTAssertNotEqual(a, WeChatWebPolicy.accountDataStoreUUID(for: "wxid_b"))
    }

    func testBridgeScriptProvidesTheExpectedSurface() {
        let script = WeChatWebPolicy.bridgeUserScriptSource(accountUsername: "wxid_a", accountDisplayName: "小明\"x")
        for needle in ["WeixinJSBridge", "WeixinJSBridgeReady", "getNetworkType", "imagePreview", "wxid_a", "fail_nosupport", "小明\\\"x"] {
            XCTAssertTrue(script.contains(needle), needle)
        }
    }

    func testDefaultUserAgentIdentifiesTheWeChatClient() {
        let agent = WeChatWebPolicy.defaultUserAgent()
        XCTAssertTrue(agent.contains("MacWechat") && agent.contains("UnifiedPCMac"))
    }

    func testResolutionDecodesBridgeReply() throws {
        let json = #"""
        {"resolvedURL":"https://mp.weixin.qq.com/s/a?pass_ticket=1","actionCode":7,
         "httpHeaders":[{"name":"x-wechat-uin","value":"1"}],"userAgent":"UA","cgiName":"mp-geta8key",
         "authenticated":true}
        """#
        let value = try JSONDecoder().decode(WeChatWebResolution.self, from: Data(json.utf8))
        XCTAssertEqual(value.url?.host(), "mp.weixin.qq.com")
        XCTAssertEqual(value.httpHeaders.first?.name, "x-wechat-uin")
        XCTAssertTrue(value.authenticated)
    }
}
