#if os(macOS)
import AppKit
import AVFoundation
import Compression
import CoreImage
import CryptoKit
import UniformTypeIdentifiers
import WebKit
import XCTest
@testable import ChatCore

/// Offline probes against the actual bundled publicLib. No account, live RPC, recipient or device.
@MainActor
final class MiniProgramIntegrationTests: XCTestCase {
    private static let config =
        #"{"appId":"wx_unit","SDKVersion":"3.17.5","isIsolateContext":true,"isLazyLoad":false,"platform":"ios","preload":false,"debug":false,"host":{"env":"WeChat","version":402670880},"accountInfo":{"appId":"wx_unit","nickname":"Unit"},"appLaunchInfo":{"path":"pages/index/index","query":{},"scene":1001},"env":{"USER_DATA_PATH":"wxfile://usr"},"expt":{},"workers":"workers","pages":["pages/index/index","pages/detail/index"],"page":{"pages/index/index.html":{},"pages/detail/index.html":{}},"global":{"window":{}}}"#

    private func makeSession(tabBar: MiniProgramTabBarConfig? = nil, transportFixture: Bool = false)
        -> MiniProgramSessionHandle
    {
        let launch = MiniProgramLaunchInfo(appId: "wx_unit", accountUsername: "offline_test_" + UUID().uuidString)
        var metadata = MiniProgramMetadata(appId: launch.appId, appVersion: 1)
        if transportFixture {
            metadata.tcpDomains = ["tcp://fixture.invalid:9010"]
            metadata.udpDomains = ["udp://fixture.invalid:9020"]
        }
        return .init(
            sessionId: "test", bootUrl: "wxapp://wx_unit/page-frame.html", launchInfo: launch,
            metadata: metadata,
            appConfig: .init(
                entryPagePath: "pages/index/index.html", pages: ["pages/index/index", "pages/detail/index"],
                tabBar: tabBar))
    }

    private nonisolated static func json(_ object: [String: Any]) -> String {
        String(decoding: (try? JSONSerialization.data(withJSONObject: object)) ?? Data("{}".utf8), as: UTF8.self)
    }

    private func runService(
        _ script: String, expected: [String: String], assets: [String: Data] = [:],
        config: String? = nil
    ) async throws {
        let session = makeSession()
        let root = MiniProgramKVStore.accountRootDirectory(accountUsername: session.launchInfo.accountUsername)
        let state = MiniProgramRuntimeState(launch: session.launchInfo)
        let host = MiniProgramDualRuntimeCoordinator(
            session: session, state: state, assetLoader: { _, _ in nil },
            bridgeHandler: { _, _, _ in .init(ok: false, resultJSON: "{}") }, onClose: {}, onApplyUpdate: {})
        let fs = MiniProgramFileSystem(rootDirectory: root.appendingPathComponent("files")) { assets[$0] }
        let service = MiniProgramServiceRuntime(
            onInvoke: { event, raw, _, reply in
                let object = (try? JSONSerialization.jsonObject(with: Data(raw.utf8))) as? [String: Any] ?? [:]
                if MiniProgramFileSystem.handles(event) {
                    if event.hasSuffix("Sync") { return Self.json(fs.perform(event, object)) }
                    fs.dispatch(event, json: raw, reply: reply)
                    return nil
                }
                if let result = host.handleSyncJSAPI(event: event, params: object) { return Self.json(result) }
                return #"{"errMsg":"\#(event):fail offline"}"#
            }, onPublishToView: { _, _, _ in },
            readPackageTextSync: { path in
                if path == "/app-service.js" || path == "app-service.js" {
                    return """
                        App({onLaunch:function(){
                            function put(k,v){wx.setStorageSync(k,String(v))}
                            try { \(script) } catch(e){put('caught',String(e.message||e))}
                        }});
                        """
                }
                return nil
            }, readLibTextSync: { _ in nil }, readPackageDataSync: { assets[$0] })
        defer {
            service.teardown()
            host.teardown()
            fs.closeHandles()
            try? FileManager.default.removeItem(at: root)
        }
        let ready = await service.boot(
            wxConfigJSON: config ?? Self.config,
            serviceLibJS: String(
                decoding: try MiniProgramRunnerCoreTests.libraryResource("WAServiceMainContext.js"), as: UTF8.self),
            subContextLibJS: String(
                decoding: try MiniProgramRunnerCoreTests.libraryResource("WASubContext.js"), as: UTF8.self))
        XCTAssertTrue(ready)
        service.subscribeHandler(
            event: "onSubPackageReady", paramsJSON: #"{"moduleName":"__APP__","separatedPlugins":[]}"#)
        let route =
            #"{"path":"pages/index/index.html","rawPath":"pages/index/index","query":{},"openType":"appLaunch","webviewId":1,"renderer":"webview","page":{}}"#
        service.subscribeHandler(event: "onAppRoute", paramsJSON: route, webviewId: 1)
        service.subscribeHandler(event: "onAppRouteDone", paramsJSON: route, webviewId: 1)
        func value(_ k: String) -> String? {
            host.handleSyncJSAPI(event: "getStorage", params: ["key": k])?["data"] as? String
        }
        for _ in 0..<120 {
            if value("caught") != nil || expected.keys.allSatisfy({ value($0) != nil }) { break }
            try await Task.sleep(for: .milliseconds(25))
        }
        XCTAssertNil(value("caught"))
        for (k, v) in expected { XCTAssertEqual(value(k), v, k) }
    }

    func testPublicLibFilesAndBatchContract() async throws {
        try await runService(
            """
            const f=wx.getFileSystemManager(), p=wx.env.USER_DATA_PATH+'/file';
            f.writeFileSync(p,'abcdef','utf8');
            put('content',f.readFileSync(p,'utf8'));
            put('segment',f.readFileSync(p,'utf8',2,3));
            put('eof',f.readFileSync(p,'utf8',6,1));
            put('stat',f.statSync(p).size);
            put('list',f.readdirSync(wx.env.USER_DATA_PATH).indexOf('file')>=0);
            try {f.readFileSync(p+'.absent');put('missing','no error')}catch(e){put('missing',e.errno)}
            f.copyFileSync(p,p+'.x');
            f.rename({oldPath:p+'.x',newPath:p+'.y',success:function(){put('renamed',f.readFileSync(p+'.y','utf8'))}});
            f.copyFile({srcPath:p,destPath:p+'.copy',success:function(r){put('copy',r.errMsg)}});
            f.appendFile({filePath:p,data:'X',success:function(r){put('appended',r.errMsg)}});
            f.copyFile({srcPath:p+'.absent',destPath:p+'.copy',fail:function(r){put('failed',/^copyFile:fail/.test(r.errMsg))}});
            wx.batchSetStorage({kvList:[{key:'pair',value:[1,2]},{key:'n',value:0}],success:function(){
                wx.batchGetStorage({keyList:['pair','noSuchKey','n'],success:function(r){put('listA',JSON.stringify(r.dataList))}})
            }});
            """,
            expected: [
                "content": "abcdef", "segment": "cde", "eof": "", "stat": "6", "list": "true", "missing": "1300002",
                "renamed": "abcdef", "copy": "copyFile:ok", "appended": "fs_appendFile:ok", "failed": "true",
                "listA": #"[[1,2],"",0]"#,
            ])
    }

    func testPublicLibDescriptorSlicesAndOriginalBuffer() async throws {
        try await runService(
            """
            const f=wx.getFileSystemManager(),p=wx.env.USER_DATA_PATH+'/f';
            const fd=f.openSync({filePath:p,flag:'w+'});
            put('write',f.writeSync({fd:fd,data:new Uint8Array([1,2,3,4,5]).buffer,offset:1,length:2}).bytesWritten);
            put('size',f.fstatSync({fd:fd}).size);
            const buf=new Uint8Array([9,9,9,9,9]);
            const r=f.readSync({fd:fd,arrayBuffer:buf.buffer,offset:1,length:2,position:0});
            put('sync',[r.bytesRead,r.arrayBuffer===buf.buffer,Array.from(buf)].join(','));
            f.read({fd:fd,arrayBuffer:buf.buffer,offset:3,length:2,position:0,success:function(r){
                put('async',[r.bytesRead,r.arrayBuffer===buf.buffer,Array.from(buf)].join(','));
                f.closeSync({fd:fd});
            }});
            """, expected: ["write": "2", "size": "2", "sync": "2,true,9,2,3,9,9", "async": "2,true,9,2,3,2,3"])
    }

    func testFileFlagsAndRanges() async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        let fs = MiniProgramFileSystem(rootDirectory: root)
        defer {
            fs.closeHandles()
            try? FileManager.default.removeItem(at: root)
        }
        let p = "wxfile://usr/f"
        _ = fs.writeFile(path: p, dataString: "abcdef", nativeBuffers: nil, encoding: "utf8")
        XCTAssertEqual(fs.readFile(path: p, encoding: "utf8", length: 2)["data"] as? String, "ab")
        XCTAssertNil(fs.readFile(path: p, encoding: "utf8", position: 9)["data"])
        XCTAssertNil(fs.openFd(path: p, flag: "wx")["fd"])
        let r = try XCTUnwrap(fs.openFd(path: p, flag: "r")["fd"] as? String)
        XCTAssertNil(
            fs.writeFd(fd: r, dataString: "C", nativeBuffers: nil, encoding: nil, position: nil)["bytesWritten"])
        XCTAssertNil(fs.readFd(fd: r, length: Int.max, position: nil)["bytesRead"])
        let a = try XCTUnwrap(fs.openFd(path: p, flag: "a")["fd"] as? String)
        _ = fs.writeFd(fd: a, dataString: "7", nativeBuffers: nil, encoding: nil, position: 0)
        XCTAssertEqual(fs.readFile(path: p, encoding: "utf8")["data"] as? String, "abcdef7")
        XCTAssertNil(fs.readFd(fd: a, length: 1, position: nil)["bytesRead"])
        let w = try XCTUnwrap(fs.openFd(path: p, flag: "w+")["fd"] as? String)
        XCTAssertEqual(fs.fstatFd(fd: w)["size"] as? Int, 0)
        XCTAssertTrue(fs.clearAll())
        XCTAssertNil(fs.fstatFd(fd: r)["size"])
    }

    func testPublicLibZIPReadAndAtomicExtraction() async throws {
        // Standard ZIP, one deflated text file and one stored binary file.
        let zip = try XCTUnwrap(
            Data(
                base64Encoded:
                    "UEsDBBQAAAAIAAAAIQDl55vKCAAAAAYAAAAJAAAAZGlyL2EudHh0c3RyrqisAgBQSwMEFAAAAAAAAAAhACQ4sj8EAAAABAAAAAUAAABiLmJpbgABAv9QSwECFAMUAAAACAAAACEA5eebyggAAAAGAAAACQAAAAAAAAAAAAAAgAEAAAAAZGlyL2EudHh0UEsBAhQDFAAAAAAAAAAhACQ4sj8EAAAABAAAAAUAAAAAAAAAAAAAAIABLwAAAGIuYmluUEsFBgAAAAACAAIAagAAAFYAAAAAAA=="
            ))
        try await runService(
            """
            const f=wx.getFileSystemManager(), file=wx.env.USER_DATA_PATH+'/x.zip', dst=wx.env.USER_DATA_PATH+'/out';
            f.writeFileSync(file,f.readFileSync('/fixture.zip'));
            f.readZipEntry({filePath:file,entries:'all',success:function(r){
                put('binary',Array.from(new Uint8Array(r.entries['b.bin'].data)).join(','))
            }, fail:function(e){put('binary',e.errMsg)}});
            f.readZipEntry({filePath:file,entries:[{path:'dir/a.txt',encoding:'utf8',position:1,length:2}],success:function(r){
                put('segment',r.entries['dir/a.txt'].data)
            },fail:function(e){put('segment',e.errMsg)}});
            f.unzip({zipFilePath:file,targetPath:dst,success:function(){
                put('unpacked',f.readFileSync(dst+'/dir/a.txt','utf8'))
            },fail:function(e){put('unpacked',e.errMsg)}});
            """, expected: ["binary": "0,1,2,255", "segment": "BC", "unpacked": "ABCxyz"], assets: ["/fixture.zip": zip]
        )
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: root) }
        let dest = root.appendingPathComponent("out")
        var damaged = zip
        damaged[41] ^= 1
        XCTAssertThrowsError(try MiniProgramArchive(damaged).extract(into: dest, stagingRoot: root))
        XCTAssertFalse(FileManager.default.fileExists(atPath: dest.path))
        let invalid = try XCTUnwrap(
            Data(
                base64Encoded:
                    "UEsDBBQAAAAIAAAAIQCAepn7CQAAAAcAAAAKAAAALi4vYmFkLnR4dMvMK0vMyUwBAFBLAQIUAxQAAAAIAAAAIQCAepn7CQAAAAcAAAAKAAAAAAAAAAAAAACAAQAAAAAuLi9iYWQudHh0UEsFBgAAAAABAAEAOAAAADEAAAAAAA=="
            ))
        XCTAssertThrowsError(try MiniProgramArchive(invalid))
        XCTAssertThrowsError(try MiniProgramArchive(Data(zip.dropLast())))
    }

    private typealias Host = MiniProgramDualRuntimeCoordinator

    private func withDual(
        app: String, view: String = "document.body.innerText='fixture';",
        detail: String = "document.body.innerText='detail';",
        config: [String: Any] = [:], files: [String: String] = [:], assets: [String: Data] = [:],
        network: String = "unknown", transportFixture: Bool = false,
        routePlan: String? = nil, phoneView: Bool = false,
        planRead: (@Sendable (String) throws -> Void)? = nil,
        documentRead: (@Sendable (String) async throws -> Void)? = nil,
        duringLaunch: (@MainActor (Host) async throws -> Void)? = nil,
        businessFixture: String? = nil, sharedFixture: UUID? = nil, explicitPage: String? = nil,
        onClose: @escaping () -> Void = {},
        cloudTransport: MiniProgramCloudHTTP? = nil,
        cloudLogin: Bool = false, cloudWrites: Bool = false, cloudWatch: Bool = false, cloudGateway: Bool = false,
        gameCloud: Bool = false, gamePublisher: Bool = false, wechatCloud: Bool = false,
        bridge: @escaping MiniProgramBridgeHandler = { _, event, _ in
            .init(ok: false, resultJSON: #"{"errMsg":"\#(event):fail offline fixture"}"#)
        }, run: @MainActor (Host) async throws -> Void
    ) async throws {
        var cfg = try XCTUnwrap(JSONSerialization.jsonObject(with: Data(Self.config.utf8)) as? [String: Any])
        cfg.merge(config) { _, new in new }
        let tab = try config["tabBar"].map {
            try JSONDecoder().decode(MiniProgramTabBarConfig.self, from: JSONSerialization.data(withJSONObject: $0))
        }
        var session = makeSession(tabBar: tab, transportFixture: transportFixture)
        if let businessFixture { session.metadata.bizDomains = [businessFixture] }
        if let sharedFixture {
            session.launchInfo.accountUsername = "offline_test_" + sharedFixture.uuidString
            session.launchInfo.pagePath = explicitPage
            session.sessionId = UUID().uuidString
        }
        if gamePublisher {
            session.launchInfo.appId = "wx0000000000000001"
            session.metadata = .init(
                appId: session.launchInfo.appId, username: "fixture@app", nickname: "Fixture", appVersion: 1)
            cfg["appId"] = session.launchInfo.appId
        }
        if cloudTransport != nil {
            session = MiniProgramCloudTests.session("cloud-offline-" + UUID().uuidString)
            cfg["appId"] = session.launchInfo.appId
            cfg["accountInfo"] = ["appId": session.launchInfo.appId, "nickname": "Offline"]
        }
        let cfgJSON = Self.json(cfg)
        let root = MiniProgramKVStore.accountRootDirectory(accountUsername: session.launchInfo.accountUsername)
        let state = MiniProgramRuntimeState(launch: session.launchInfo)
        state.session = session
        let loader: MiniProgramAssetLoader = { _, path in
            if path == "/first.js" || path == "/second.js" { try await documentRead?(path) }
            let text: String
            switch path {
            case "/__dual__/wx_config.json": text = cfgJSON
            case "/app-service.js", "app-service.js": text = app
            case "/first.js":
                // These fixtures use an offscreen NSWindow. Unlike the desktop SDK, the iOS
                // library waits for a display tick before publishing __DOMReady.
                text = phoneView ? """
                    window.requestAnimationFrame=f=>setTimeout(()=>f(performance.now()),16);
                    window.cancelAnimationFrame=id=>clearTimeout(id);
                    \(view)
                    """ : view
            case "/second.js": text = detail
            default:
                if path.hasPrefix("/__publiclib__/") {
                    let name = String(path.dropFirst("/__publiclib__/".count))
                    guard
                        [
                            "WAServiceMainContext.js", "WASubContext.js", "WAWebview.js", "WAPageFrame.html",
                            "WAWorker.js",
                            "WAWorkerSubContext.js",
                        ].contains(name)
                    else { return nil }
                    return .init(
                        mime: "application/javascript",
                        bodyBase64: try MiniProgramRunnerCoreTests.libraryResource(name).base64EncodedString())
                }
                if path.hasPrefix("/__dual__/page_scripts.json?") {
                    try planRead?(path)
                    text =
                        files[path] ?? routePlan
                        ?? (path.contains("detail") ? #"{"scripts":["/second.js"]}"# : #"{"scripts":["/first.js"]}"#)
                } else if let bytes = assets[path] {
                    return .init(mime: "application/octet-stream", bodyBase64: bytes.base64EncodedString())
                } else if let asset = files[path] {
                    if path.hasPrefix("/__plugins__/"), path.hasSuffix(".json") {
                        return .init(mime: "application/json", bodyBase64: Data(asset.utf8).base64EncodedString())
                    }
                    text = asset
                } else {
                    return nil
                }
            }
            return .init(mime: "application/javascript", bodyBase64: Data(text.utf8).base64EncodedString())
        }
        let host = Host(
            session: session, state: state, assetLoader: loader, bridgeHandler: bridge, onClose: onClose, onApplyUpdate: {})
        let win = NSWindow(
            contentRect: NSRect(x: -2000, y: -2000, width: 390, height: 844), styleMask: .borderless,
            backing: .buffered, defer: false)
        win.isReleasedWhenClosed = false
        defer {
            host.teardown()
            win.close()
            if sharedFixture == nil { try? FileManager.default.removeItem(at: root) }
        }
        host.usesPhoneViewForTesting = phoneView
        if let cloudTransport {
            let grant = try MiniProgramCloudTests.binding(
                session, login: cloudLogin, writes: cloudWrites, watch: cloudWatch, routes: cloudGateway,
                game: gameCloud)
            XCTAssertTrue(host.configureCloud(grant, transport: cloudTransport, owner: { true }))
        } else if wechatCloud {
            XCTAssertTrue(host.configureWeChatCloud())
        }
        host.updateNetwork(connected: network != "none", type: network, wifiAvailable: network == "wifi")
        if let duringLaunch {
            let opening = Task { @MainActor in await host.launch() }
            defer { opening.cancel() }
            try await duringLaunch(host)
            await opening.value
        } else {
            await host.launch()
        }
        if let view = host.currentPage?.webView { win.contentView?.addSubview(view) }
        try await run(host)
    }

    private func waitFor(_ predicate: @MainActor () -> Bool, file: StaticString = #filePath, line: UInt = #line)
        async throws
    {
        for _ in 0..<150 {
            if predicate() { return }
            try await Task.sleep(for: .milliseconds(25))
        }
        XCTFail("Timed out waiting for offline contract", file: file, line: line)
    }

    private func storage(_ host: Host, _ key: String) -> String? {
        host.handleSyncJSAPI(event: "getStorage", params: ["key": key])?["data"] as? String
    }

    func testClassicConversationLoadsBundledEmojiWithoutReplacingLocalThumbnail() async throws {
        let app = """
            App({});
            define("util/RongIMEmoji-2.2.6.js", function(require,module,exports){
              module.exports={init:function(){return 'emoji'}};
            });
            define("chat/pages/getThumbnail.js", function(require,module,exports){module.exports='local'});
            define("chat/pages/conversation/conversation.js", function(require,module,exports){
              var emoji=require("../RongIMEmoji-2.2.6.js"),thumbnail=require("../getThumbnail.js");
              wx.setStorageSync('conversationImports',emoji.init()+':'+thumbnail);
            });
            require("chat/pages/conversation/conversation.js");
            """
        try await withDual(app: app) { host in
            try await waitFor { self.storage(host,"conversationImports") != nil ||
                host.state.diagnosticLogs.contains { $0.contains("RongIMEmoji") } }
            XCTAssertEqual(self.storage(host,"conversationImports"), "emoji:local")
            XCTAssertFalse(host.state.diagnosticLogs.contains { $0.contains("is not defined") })
        }
    }

    func testClassicEmojiCompatibilityPreservesOtherModuleLayouts() {
        let page = #"""
            define("chat/pages/conversation/conversation.js",function(require){require("../RongIMEmoji-2.2.6.js")});
            require("chat/pages/conversation/conversation.js");
            """#
        let utility = #"define("util/RongIMEmoji-2.2.6.js",function(){});"#
        let local = #"define("chat/pages/RongIMEmoji-2.2.6.js",function(){});"#
        for unchanged in [page, utility + local + page, utility + page.replacingOccurrences(of:"chat/",with:"other/")] {
            XCTAssertEqual(MiniProgramServiceRuntime.classicConversationImports(unchanged), unchanged)
        }
    }

    func testCompanyImageDiagnosticRejectsPrivateURLDetails() {
        for endpoint in ["cdn.invalid:443", "cdn.invalid:8443", "[2001:db8::1]:443"] {
            let status = "domain " + endpoint
            XCTAssertEqual(MiniProgramPageViewInstance.companyImageDiagnostic(status), status)
        }
        for invalid in ["id@cdn.invalid:443", "cdn.invalid:443/private", "cdn.invalid:443?key=secret",
                        "cdn.invalid:443#fragment", "cdn.invalid:99999", "cdn.invalid:443\n"] {
            XCTAssertEqual(MiniProgramPageViewInstance.companyImageDiagnostic("domain " + invalid), "domain")
        }
    }

    func testLazyChunkCompanionRequiresExactExecutable() {
        let common = "/sub/chunk_1.common.js"
        let service = "/sub/chunk_1.appservice.js"
        let view = "/sub/chunk_1.webview.js"
        func resolve(_ paths: [String], _ sources: [String?], _ layer: MiniProgramScriptBatch.Layer = .service)
            -> [String]? {
            MiniProgramScriptBatch.resolve(paths, sources: sources, layer: layer)?.map { $0.0 }
        }
        XCTAssertEqual(resolve([common, service], [nil, "page()"]), [service])
        XCTAssertEqual(resolve([common, view], [nil, "render()"], .view), [view])
        XCTAssertEqual(resolve([common, service], ["setup()", "page()"]), [common, service])
        XCTAssertNil(resolve([common, service], [nil, nil]))
        XCTAssertNil(resolve([common, service], ["setup()", nil]))
        XCTAssertNil(resolve([common, service], [nil, "  "]))
        XCTAssertNil(resolve([common, service], ["", "page()"]))
        XCTAssertNil(resolve([common, view], [nil, "render()"]))
        XCTAssertNil(resolve([common, "/sub/chunk_2.appservice.js"], [nil, "page()"]))
        XCTAssertNil(resolve([common, "/other/chunk_1.appservice.js"], [nil, "page()"]))
        XCTAssertNil(resolve(["../chunk_1.common.js", "../chunk_1.appservice.js"], [nil, "page()"]))
        XCTAssertNil(resolve(["common.app.js", "appservice.app.js"], [nil, "app()"]))
        XCTAssertNil(resolve([common], [nil]))
    }

    func testVirtualCommonChunkRequiresBothEntriesInSamePackageAndLayer() {
        let paths = ["/sub/__COMMON__.common.js", "/sub/__COMMON__.appservice.js"]
        let entries: Set<String> = ["/sub/common.app.js", "/sub/appservice.app.js"]
        func resolve(_ files: [String?], loaded: Set<String> = [], names: [String]? = nil) -> [String]? {
            MiniProgramScriptBatch.resolve(names ?? paths, sources: files, layer: .service,
                                           loadedEntries: loaded)?.map { $0.0 }
        }
        XCTAssertEqual(resolve([nil, nil], loaded: entries), [])
        XCTAssertEqual(resolve(["shared()", "code()"], loaded: entries), paths)
        XCTAssertNil(resolve([nil, nil]))
        XCTAssertNil(resolve([nil, nil], loaded: ["/sub/common.app.js"]))
        XCTAssertNil(resolve([nil, nil], loaded: ["/common.app.js", "/appservice.app.js"]))
        XCTAssertNil(resolve([nil, nil], loaded: ["/sub/common.app.js", "/sub/webview.app.js"]))
        XCTAssertNil(resolve([nil, "code()"], loaded: entries))
        XCTAssertNil(resolve(["shared()", nil], loaded: entries))
        XCTAssertNil(resolve([nil, nil], loaded: entries, names: [paths[0], "/sub/__COMMON__.webview.js"]))
        XCTAssertNil(resolve([nil, nil], loaded: entries, names: paths.map { "/.." + $0 }))
        XCTAssertNil(resolve([nil, nil, nil, nil], loaded: entries,
                             names: paths + ["/sub/chunk_1.common.js", "/sub/chunk_1.appservice.js"]))
    }

    func testPerComponentLazyBatchAllowsMissingCommonCompanion() {
        func resolve(_ paths: [String], _ sources: [String?], _ layer: MiniProgramScriptBatch.Layer = .service)
            -> [String]? {
            MiniProgramScriptBatch.resolve(paths, sources: sources, layer: layer)?.map { $0.0 }
        }
        let mtSvc = ["index/pages/mt/mt.common.js", "index/pages/mt/mt.appservice.js"]
        XCTAssertEqual(resolve(mtSvc, [nil, "define()"], .service), [mtSvc[1]])
        let npmView = ["npm/@mtfe/yoda/index.common.js", "npm/@mtfe/yoda/index.webview.js"]
        XCTAssertEqual(resolve(npmView, [nil, "$gwx()"], .view), [npmView[1]])

        XCTAssertNil(resolve(["../bad/a.common.js", "../bad/a.appservice.js"], [nil, "code()"], .service))
        XCTAssertNil(resolve(["", "index/pages/mt/mt.appservice.js"], [nil, "code()"], .service))
        XCTAssertNil(resolve(mtSvc, [nil, "code()"], .view))
        XCTAssertNil(resolve(["index/pages/mt/mt.common.js", "other/page.appservice.js"], [nil, "code()"], .service))
        XCTAssertNil(resolve(mtSvc, [nil, "   "], .service))
    }

    func testComponentPairBatchToleratesMissingComponentAndLargeBatches() {
        let paths = [
            "pages/common/transfer-entrance/transfer-entrance.common.js",
            "pages/common/transfer-entrance/transfer-entrance.appservice.js",
            "pages/common/__plugin__/wxplug/comp$1.common.js",
            "pages/common/__plugin__/wxplug/comp$1.appservice.js",
            "pages/common/components/empty-common.common.js",
            "pages/common/components/empty-common.appservice.js",
        ]
        XCTAssertTrue(MiniProgramScriptBatch.isComponentPairBatch(paths, layer: .service))
        XCTAssertFalse(MiniProgramScriptBatch.isComponentPairBatch(["good.js", "missing.js"], layer: .service))

        let resolved = MiniProgramScriptBatch.resolveComponentPairs(
            paths,
            sources: [nil, "Page({})", nil, nil, "", "Component({})"],
            layer: .service
        )
        XCTAssertEqual(
            resolved.scripts.map { $0.0 },
            [
                "pages/common/transfer-entrance/transfer-entrance.appservice.js",
                "pages/common/components/empty-common.appservice.js",
            ]
        )
        XCTAssertEqual(resolved.missingPairs, ["pages/common/__plugin__/wxplug/comp$1.appservice.js"])
        XCTAssertTrue(MiniProgramScriptBatch.isExpectedMissingComponentPair("pages/common/__plugin__/wxplug/comp$1.appservice.js"))

        // Batches exceeding 256 files (>128 component pairs) must still validate and resolve.
        var bigPaths: [String] = []
        var bigSources: [String?] = []
        for idx in 0..<150 {
            bigPaths.append("pages/common/c\(idx).common.js")
            bigPaths.append("pages/common/c\(idx).appservice.js")
            bigSources.append(nil)
            bigSources.append("Component({})")
        }
        XCTAssertEqual(bigPaths.count, 300)
        XCTAssertTrue(MiniProgramScriptBatch.isComponentPairBatch(bigPaths, layer: .service))
        let bigResolved = MiniProgramScriptBatch.resolveComponentPairs(bigPaths, sources: bigSources, layer: .service)
        XCTAssertEqual(bigResolved.scripts.count, 150)
        XCTAssertTrue(bigResolved.missingPairs.isEmpty)
    }

    func testServiceRuntimeComponentBatchToleratesMissingAndBootstrapsSubPackage() async throws {
        let done = expectation(description: "component batch finished")
        var observed: [String: Any] = [:]
        let runtime = MiniProgramServiceRuntime(
            onInvoke: { event, paramsJSON, _, reply in
                if event == "report",
                   let data = paramsJSON.data(using: .utf8),
                   let obj = (try? JSONSerialization.jsonObject(with: data)) as? [String: Any] {
                    observed = obj
                    done.fulfill()
                }
                reply("{}")
                return nil
            },
            onPublishToView: { _, _, _ in },
            readPackageTextSync: { path in
                switch path {
                case "/pages/common/common.app.js":
                    return "globalThis.__subCommonLoaded = true;"
                case "/pages/common/appservice.app.js":
                    return "globalThis.__subAppLoaded = true;"
                case "pages/common/transfer-entrance/transfer-entrance.appservice.js",
                     "/pages/common/transfer-entrance/transfer-entrance.appservice.js":
                    return "globalThis.__pageLoaded = (globalThis.__subCommonLoaded === true && globalThis.__subAppLoaded === true);"
                default:
                    return nil
                }
            },
            readLibTextSync: { _ in nil }
        )
        defer { runtime.teardown() }

        let cfg = #"{"isLazyLoad":true,"subPackages":[{"root":"pages/common"}]}"#
        let ready = await runtime.boot(
            wxConfigJSON: cfg,
            serviceLibJS: "var WeixinJSBridge = {subscribeHandler:function(){},invokeCallbackHandler:function(){}};",
            subContextLibJS: ""
        )
        XCTAssertTrue(ready)

        runtime.evaluateOnMain("""
        var js = WeixinJSContext;
        var ret = js.loadJsFiles(1, JSON.stringify([
            'pages/common/transfer-entrance/transfer-entrance.common.js',
            'pages/common/transfer-entrance/transfer-entrance.appservice.js',
            'pages/common/__plugin__/wxplug/missing.common.js',
            'pages/common/__plugin__/wxplug/missing.appservice.js'
        ]), 0);
        WeixinJSCore.invokeHandler('report', JSON.stringify({
            ret: ret,
            subCommon: !!globalThis.__subCommonLoaded,
            subApp: !!globalThis.__subAppLoaded,
            pageLoaded: !!globalThis.__pageLoaded
        }), 0);
        """)
        await fulfillment(of: [done], timeout: 3)
        XCTAssertEqual(observed["ret"] as? Int, 1)
        XCTAssertEqual(observed["subCommon"] as? Bool, true)
        XCTAssertEqual(observed["subApp"] as? Bool, true)
        XCTAssertEqual(observed["pageLoaded"] as? Bool, true)
    }

    func testWeappGetPhoneNumberOpenBusinessViewFallsBackToNativePhone() {
        XCTAssertTrue(MiniProgramDualRuntimeCoordinator.shouldFallbackOpenBusinessViewToNativePhone("weappGetPhoneNumber"))
        XCTAssertFalse(MiniProgramDualRuntimeCoordinator.shouldFallbackOpenBusinessViewToNativePhone("wxpayCouponUse"))
        XCTAssertFalse(MiniProgramDualRuntimeCoordinator.shouldFallbackOpenBusinessViewToNativePhone(""))

        let data = Data(MiniProgramDualRuntimeCoordinator.openBusinessViewNativePhoneFallbackJSON.utf8)
        let obj = (try? JSONSerialization.jsonObject(with: data)) as? [String: Any]
        let errMsg = obj?["errMsg"] as? String ?? ""
        XCTAssertTrue(errMsg.hasPrefix("openBusinessView:fail"))
        // WAServiceMainContext treats "openBusinessView:fail cancel" as user denial
        // instead of falling back to WAWebview's native getPhoneNumber JSAPI.
        XCTAssertNotEqual(errMsg, "openBusinessView:fail cancel")
    }

    func testLazyCustomTabBarLoadsComponentBatch() async throws {
        // The custom tab is in the app entry, but its dependencies and the
        // selected page are all in separate chunks without common companions.
        let route = "pages/index/index"
        let tab = "custom-tab-bar/index"
        let chunks = [1, 7, 16, 24, 12, 27, 28, 5, 37]
        let config: [String: Any] = [
            "isLazyLoad": true, "entryPagePath": route + ".html",
            "tabBar": ["custom": true, "list": [
                ["pagePath": route + ".html", "text": "Home"],
                ["pagePath": "pages/detail/index.html", "text": "Detail"],
            ]],
        ]
        var mapping = [tab: "__COMMON__", route: "chunk_14"]
        var using = [String: String]()
        var common = "var __wxAppCode__ = __wxAppCode__ || {};"
        func registration(_ path: String, body: String, isPage: Bool = false) -> String {
            """
            __wxRoute="\(path)"; __wxRouteBegin=true; __wxAppCurrentFile__="\(path).js";
            define("\(path).js",function(require,module,exports){
                \(body)
            },{isPage:\(isPage),isComponent:true,currentFile:"\(path).js"});
            require("\(path).js");
            """
        }
        var files = [
            "/appservice.app.js": "App({});" + registration(tab, body: "Component({data:{}});"),
            "/chunk_14.appservice.js": registration(route, body: """
                Page({onLoad:function(){wx.setStorageSync("entryOK","yes")}});
                """, isPage: true),
        ]
        for id in chunks {
            let path = "components/common/tile-\(id)/index"
            mapping[path] = "chunk_\(id)"
            using["tile-\(id)"] = (id == 27 ? "/./" : "/") + path
            common += "__wxAppCode__['\(path).json']={component:true,usingComponents:{}};"
            files["/chunk_\(id).appservice.js"] = registration(path, body: """
                Component({data:{}});
                wx.setStorageSync("tile-\(id)","ok");
                """)
        }
        files["/common.app.js"] = common + """
            __wxAppCode__['\(route).json'] = {usingComponents:\(Self.json(using))};
            __wxAppCode__['\(tab).json'] = {component:true,usingComponents:\(Self.json(using))};
            var __LAZY_CODE_LOADING_CHUNK_MAP__ = \(Self.json(mapping));
            """
        files["/webview.app.js"] = "window.entryCount = (window.entryCount || 0) + 1;"
        files["chunk_7.webview.js"] = "window.componentLoaded = window.entryCount;"
        let plan = #"{"scripts":["/first.js","/common.app.js","/webview.app.js"]}"#
        try await withDual(app: "throw new Error('unexpected classic entry')", config: config,
                           files: files, routePlan: plan, phoneView: true) { host in
            try await waitFor { self.storage(host, "entryOK") == "yes" || host.state.diagnosticLogs.contains {
                $0.contains("Component is not found")
            } }
            XCTAssertEqual(self.storage(host, "entryOK"), "yes")
            XCTAssertEqual(chunks.filter { self.storage(host, "tile-\($0)") != "ok" }, [])
            let page = try XCTUnwrap(host.currentPage)
            let loaded = try await page.webView.callAsyncJavaScript("""
                return await new Promise(resolve => {
                  const timer = setTimeout(() => resolve(false), 1500);
                  wx.loadJsFileToWebview(["__COMMON__.common.js","__COMMON__.webview.js",
                                          "chunk_7.common.js","chunk_7.webview.js"], () => {
                    clearTimeout(timer);
                    resolve(window.componentLoaded === 1);
                  });
                });
                """, arguments: [:], in: nil, contentWorld: .page)
            XCTAssertEqual(loaded as? Bool, true)
            let missing = host.state.diagnosticLogs.filter { $0.contains("Component is not found") }
            XCTAssertTrue(missing.isEmpty, "\(missing.map { String($0.prefix(160)) })")
        }
    }

    func testLazyEntryWithoutSeparateCommonChunk() async throws {
        // A discovery launch has no explicit page. Its root Page lives in a
        // numbered chunk; common.app.js already provides the shared metadata.
        let route = "pages/homepage/homepage"
        let config: [String: Any] = [
            "isLazyLoad": true, "entryPagePath": route + ".html", "pages": [route],
            "page": [route + ".html": ["window": [String: String]()]],
            "appLaunchInfo": ["path": route, "query": [String: String](), "scene": 1089],
        ]
        let common = """
            var __wxAppCode__ = __wxAppCode__ || {};
            __wxAppCode__['\(route).json'] = {usingComponents:{}};
            var __LAZY_CODE_LOADING_CHUNK_MAP__ = {'\(route)':'chunk_1'};
            """
        let page = """
            __wxRoute="\(route)"; __wxRouteBegin=true;
            Page({data:{message:"Lazy page rendered"},onLoad:function(){wx.setStorageSync("lazyEntryLoaded","yes")}});
            """
        // Mixed packages ship the page's compiled template in app-wxss.js
        // and use loadJsFileToWebview for additional split view resources.
        let view = """
            \(common)
            window.__wxAppCode__["\(route).wxml"]=function(env){
              return {tag:"wx-page",attr:{},children:[{tag:"wx-view",attr:{},children:[String(env.message?.__value__??env.message)]}]}
            };
            window.__wxAppCode__["\(route).wxss"]=function(){};
            """
        try await withDual(
            app: "throw new Error('wrong entry')", view: view,
            config: config, files: [
                "/common.app.js": common, "/appservice.app.js": "App({});",
                "/chunk_1.appservice.js": page,
                "chunk_1.webview.js": "window.loadedViewChunk=true;",
            ], phoneView: true
        ) { host in
            try await waitFor { self.storage(host, "lazyEntryLoaded") == "yes" || host.state.errorMessage != nil }
            XCTAssertEqual(self.storage(host, "lazyEntryLoaded"), "yes", "\(host.state.diagnosticLogs)")
            XCTAssertEqual(host.currentPage?.route, route)
            XCTAssertFalse(host.state.diagnosticLogs.contains { $0.contains("wx://not-found") })
            let active = try XCTUnwrap(host.currentPage)
            try await waitFor { host.state.webContentReady }
            let text = try await active.webView.evaluateJavaScript("document.body.innerText.trim()") as? String
            XCTAssertEqual(text, "Lazy page rendered", "\(host.state.diagnosticLogs)")
            let loaded = try await active.webView.callAsyncJavaScript("""
                return await new Promise(resolve => {
                  const timer = setTimeout(() => resolve(false), 1500);
                  wx.loadJsFileToWebview(["chunk_1.common.js","chunk_1.webview.js"], () => {
                    clearTimeout(timer);
                    resolve(window.loadedViewChunk === true);
                  });
                });
                """, arguments: [:], in: nil, contentWorld: .page)
            XCTAssertEqual(loaded as? Bool, true)
        }
    }

    func testThrownServiceCannotPassDOMReadiness() async throws {
        try await withDual(app: "throw new Error('fixture entry error')") { host in
            try await waitFor { host.state.errorMessage != nil }
            XCTAssertFalse(host.state.webContentReady)
            XCTAssertNil(host.currentPage)
            XCTAssertTrue(host.state.errorMessage?.contains("服务入口") == true)
        }
    }

    func testSplitSubpackagePreparesRouteTemplateBeforeInlineHTML() async throws {
        let root = "pages/offers/"
        let route = root + "list"
        let config: [String: Any] = [
            "isLazyLoad": true, "subPackages": [["root": root, "pages": ["list", "missing", "foreign"]]],
            "pages": ["pages/index/index", route, root + "missing", root + "foreign"],
            "page": ["pages/index/index.html": ["window": [String: String]()],
                     route + ".html": ["window": ["navigationBarTitleText": "Offers"]]],
        ]
        var files = [
            "/common.app.js": """
                var __wxAppCode__ = __wxAppCode__ || {};
                __wxAppCode__['pages/index/index.json'] = {usingComponents:{}};
                var __LAZY_CODE_LOADING_CHUNK_MAP__ = {'pages/index/index':'chunk_1'};
                """,
            "/appservice.app.js": "App({});",
            "/chunk_1.appservice.js": "__wxRoute='pages/index/index'; __wxRouteBegin=true; Page({});",
            "/\(root)common.app.js": """
                var __wxAppCode__=__wxAppCode__||{};
                var __LAZY_CODE_LOADING_CHUNK_MAP__=__LAZY_CODE_LOADING_CHUNK_MAP__||{};
                __wxAppCode__['\(route).json']={usingComponents:{}};
                __LAZY_CODE_LOADING_CHUNK_MAP__['\(route)']='\(root)chunk_15';
                __LAZY_CODE_LOADING_CHUNK_MAP__['\(root)missing']='\(root)chunk_16';
                __LAZY_CODE_LOADING_CHUNK_MAP__['\(root)foreign']='pages/other/chunk_15';
                """,
            "/webview.app.js": """
                window.requestAnimationFrame=f=>setTimeout(()=>f(performance.now()),16);
                window.cancelAnimationFrame=id=>clearTimeout(id);
                window.__pageFrameEndTime__=Date.now();
                __mainPageFrameReady__();
                """,
            "/\(root)webview.app.js": """
                window.entryLoaded=true;
                window.readySignals=0;
                document.addEventListener("generateFuncReady",()=>window.readySignals++);
                window.__subPageFrameEndTime__=Date.now();
                __subPageFrameReady__('/\(root)');
                """,
            "/\(root)appservice.app.js": "void 0;",
            "/\(root)chunk_15.appservice.js": """
                __wxRoute='\(route)';__wxRouteBegin=true;
                Page({data:{message:''},onLoad:function(){wx.setStorageSync('subLoad','ok')},
                      onShow:function(){setTimeout(()=>this.setData({message:'Offers'}),100)}});
                """,
            "\(root)chunk_15.webview.js": """
                if (!window.entryLoaded) throw new Error('early chunk');
                window.loads=(window.loads||0)+1;
                window.$gwx16_XC_7=()=>env=>({tag:'wx-page',attr:{},children:(env.message?.__value__??env.message)?[
                  {tag:'wx-view',attr:{},children:[String(env.message?.__value__??env.message)]}]:[]});
                __wxAppCode__['\(route).wxml']=$gwx16_XC_7();
                __wxAppCode__['\(route).wxss']=()=>{ window.styled=true };
                """,
        ]
        for name in ["list", "missing", "foreign"] {
            let path = root + name
            let html = "/__dual__/html_script/\(path).html"
            files["/__dual__/page_scripts.json?path=" + path] = Self.json([
                "subpackageRoot": "/" + root, "scripts": ["/common.app.js", "/webview.app.js",
                    "/\(root)common.app.js", "/\(root)webview.app.js", html],
            ])
            files[html] = """
                var __setCssStartTime__=Date.now();if(typeof __insertRootCompCss__==='function')__insertRootCompCss__('\(path)');else __wxAppCode__['\(path).wxss']();;var __setCssEndTime__=Date.now();(function(){var gf=$gwx16_XC_7('./\(path).wxml');if(window.__wxAppCodeReadyCallback__)window.__wxAppCodeReadyCallback__(gf);else document.dispatchEvent(new CustomEvent('generateFuncReady',{detail:{generateFunc:gf}}));})();
                """
        }
        let launcher = try XCTUnwrap(files["/__dual__/html_script/\(route).html"])
        XCTAssertTrue(MiniProgramPageViewInstance.isCompiledPageBootstrap(launcher, route: route))
        XCTAssertFalse(MiniProgramPageViewInstance.isCompiledPageBootstrap(launcher + ";appInit()", route: route))
        XCTAssertFalse(MiniProgramPageViewInstance.isCompiledPageBootstrap(launcher, route: root + "other"))
        // A valid-looking chunk from another root must never satisfy the route.
        files["pages/other/chunk_15.webview.js"] = files["\(root)chunk_15.webview.js"]?
            .replacingOccurrences(of: route, with: root + "foreign")
        try await withDual(app: "throw new Error('wrong entry')", config: config, files: files,
                           phoneView: true, bridge: { _, event, _ in
            guard event == "loadSubPackage" else { return .init(ok: false, resultJSON: "{}") }
            return .init(ok: true, resultJSON: Self.json([
                "moduleName": "/" + root, "errMsg": "loadSubPackage:ok",
                "serviceScripts": ["./\(root)common.app.js", "./\(root)appservice.app.js"],
            ]))
        }) { host in
            try await waitFor { host.state.webContentReady }
            let original = try XCTUnwrap(host.currentPage)
            let opened = await host.navigateTo(url: "/" + route)
            guard opened else { return XCTFail("\(host.state.diagnosticLogs.suffix(3))") }
            let page = try XCTUnwrap(host.currentPage)
            XCTAssertEqual(page.route, route)
            let text = try await page.webView.evaluateJavaScript("document.body.innerText.trim()") as? String
            XCTAssertEqual(text, "Offers")
            XCTAssertEqual(self.storage(host, "subLoad"), "ok")
            let styled = try await page.webView.evaluateJavaScript("window.styled") as? Bool
            XCTAssertEqual(styled, true)
            let signals = try await page.webView.evaluateJavaScript("window.readySignals") as? Int
            XCTAssertEqual(signals, 1)
            let count = try await page.webView.callAsyncJavaScript("""
                return await new Promise(resolve=>{
                    const timer=setTimeout(()=>resolve(-1),1500);
                    wx.loadJsFileToWebview(['\(root)chunk_15.common.js','\(root)chunk_15.webview.js'],()=>{
                        clearTimeout(timer);
                        resolve(window.loads);
                    });
                });
                """, arguments: [:], in: nil, contentWorld: .page)
            XCTAssertEqual(count as? Int, 1)
            XCTAssertTrue(host.navigateBack())
            for name in ["missing", "foreign"] {
                let accepted = await host.navigateTo(url: "/" + root + name)
                XCTAssertFalse(accepted)
                XCTAssertTrue(host.currentPage === original)
            }
        }
    }

    func testSkylineLazySubpackageDefersGenerateFuncReadyAndSanitizesPageConfig() async throws {
        let root = "kangaroo-chat/"
        let route = root + "pages/chat/index"
        let html = "/__dual__/html_script/\(route).html"
        let config: [String: Any] = [
            "isLazyLoad": true,
            "subPackages": [["root": root, "pages": ["pages/chat/index"]]],
            "pages": ["pages/index/index", route],
            "page": ["pages/index/index.html": ["window": [String: String]()]],
        ]
        let files: [String: String] = [
            "/common.app.js": """
                var __wxAppCode__ = __wxAppCode__ || {};
                __wxAppCode__['pages/index/index.json'] = {usingComponents:{}};
                var __LAZY_CODE_LOADING_CHUNK_MAP__ = {'pages/index/index':'chunk_1'};
                """,
            "/appservice.app.js": "App({});",
            "/chunk_1.appservice.js": "__wxRoute='pages/index/index'; __wxRouteBegin=true; Page({});",
            "/\(root)common.app.js": """
                var __wxAppCode__=__wxAppCode__||{};
                var __LAZY_CODE_LOADING_CHUNK_MAP__=__LAZY_CODE_LOADING_CHUNK_MAP__||{};
                __wxAppCode__['\(route).json']={usingComponents:{}};
                __LAZY_CODE_LOADING_CHUNK_MAP__['\(route)']='\(root)chunk_15';
                """,
            "/webview.app.js": """
                window.requestAnimationFrame=f=>setTimeout(()=>f(performance.now()),16);
                window.cancelAnimationFrame=id=>clearTimeout(id);
                window.__pageFrameEndTime__=Date.now();
                __mainPageFrameReady__();
                """,
            "/\(root)webview.app.js": """
                window.readySignals=0;
                document.addEventListener("generateFuncReady",()=>window.readySignals++);
                window.__subPageFrameEndTime__=Date.now();
                __subPageFrameReady__('/\(root)');
                """,
            "/\(root)appservice.app.js": "void 0;",
            "/\(root)chunk_15.appservice.js": """
                __wxRoute='\(route)';__wxRouteBegin=true;
                Page({data:{message:''},onShow:function(){setTimeout(()=>this.setData({message:'KefuReady'}),100)}});
                """,
            "\(root)chunk_15.webview.js": """
                window.$gwx16_XC_7=()=>env=>({tag:'wx-page',attr:{},children:(env.message?.__value__??env.message)?[
                  {tag:'wx-view',attr:{},children:[String(env.message?.__value__??env.message)]}]:[]});
                __wxAppCode__['\(route).wxml']=$gwx16_XC_7();
                __wxAppCode__['\(route).wxss']=()=>{};
                """,
            "/__dual__/page_scripts.json?path=" + route: Self.json([
                "route": route,
                "requestedRenderer": "skyline",
                "subpackageRoot": "/" + root,
                "scripts": ["/common.app.js", "/webview.app.js", "/\(root)common.app.js", "/\(root)webview.app.js", html],
            ]),
            html: """
                var __setCssStartTime__=Date.now();if(typeof __insertRootCompCss__==='function')__insertRootCompCss__('\(route)');else __wxAppCode__['\(route).wxss']();;var __setCssEndTime__=Date.now();(function(){var gf=$gwx16_XC_7('./\(route).wxml');if(window.__wxAppCodeReadyCallback__)window.__wxAppCodeReadyCallback__(gf);else document.dispatchEvent(new CustomEvent('generateFuncReady',{detail:{generateFunc:gf}}));})();
                """,
        ]
        try await withDual(app: "throw new Error('wrong entry')", config: config, files: files,
                           phoneView: true, bridge: { _, event, _ in
            guard event == "loadSubPackage" else { return .init(ok: false, resultJSON: "{}") }
            return .init(ok: true, resultJSON: Self.json([
                "moduleName": "/" + root,
                "errMsg": "loadSubPackage:ok",
                "serviceScripts": ["./\(root)common.app.js", "./\(root)appservice.app.js"],
                "pageConfigs": [
                    route + ".html": [
                        "renderer": "skyline",
                        "window": ["renderer": "skyline", "navigationBarTitleText": "客服"],
                    ]
                ],
            ]))
        }) { host in
            try await waitFor { host.state.webContentReady }
            let opened = await host.navigateTo(url: "/" + route)
            guard opened else { return XCTFail("\(host.state.diagnosticLogs.suffix(5))") }
            let page = try XCTUnwrap(host.currentPage)
            XCTAssertEqual(page.route, route)
            let text = try await page.webView.evaluateJavaScript("document.body.innerText.trim()") as? String
            XCTAssertEqual(text, "KefuReady")
            let signals = try await page.webView.evaluateJavaScript("window.readySignals") as? Int
            XCTAssertEqual(signals, 1)
            let pageRenderer = try await page.webView.evaluateJavaScript(
                "(window.__wxConfig?._page ?? window.__wxConfig?.page)?.['\(route).html']?.renderer") as? String
            XCTAssertEqual(pageRenderer, "webview")
            let winRenderer = try await page.webView.evaluateJavaScript(
                "(window.__wxConfig?._page ?? window.__wxConfig?.page)?.['\(route).html']?.window?.renderer") as? String
            XCTAssertEqual(winRenderer, "webview")
            XCTAssertTrue(host.state.diagnosticLogs.contains { $0.contains("Skyline 页面使用 WebView 兼容渲染") })
            XCTAssertFalse(host.state.diagnosticLogs.contains { $0.contains("页面未能完成渲染") })
        }
    }

    func testPagePlanRetriesOnlyInterruptedReadsWithoutReplayingNavigation() async throws {
        let attempts = Count()
        let route = "pages/subMenu/productDetail/productDetail"
        let config: [String: Any] = ["pages": ["pages/index/index", route]]
        let path = "/__dual__/page_scripts.json?path=" + route
        try await withDual(
            app: "App({});", config: config, files: [path: Self.json(["scripts": ["/second.js"], "route": route])],
            planRead: { key in
                guard key == path else { return }
                attempts.increment()
                if attempts.value == 1 { throw MiniProgramAssetError.interrupted }
            }
        ) { host in
            try await waitFor { host.state.webContentReady }
            host.notifyAppBackground()
            host.notifyAppForeground()
            let opened = await host.navigateTo(url: "/" + route + "?source=fixture")
            XCTAssertTrue(opened, "\(host.state.diagnosticLogs)")
            XCTAssertEqual(attempts.value, 2)
            XCTAssertEqual(host.state.pageDepth, 2)
            XCTAssertEqual(host.currentPage?.route, route)
        }
    }

    func testPagePlanRejectsStaleRoutesAndEndsDetachedSession() async throws {
        let attempts = Count()
        let route = "pages/order/list/list"
        let path = "/__dual__/page_scripts.json?path=" + route
        try await withDual(
            app: "App({});", config: ["pages": ["pages/index/index", route]],
            files: [path: Self.json(["scripts": ["/second.js"], "route": "pages/other/list"])],
            planRead: { key in
                guard key == path else { return }
                attempts.increment()
                if attempts.value > 1 { throw MiniProgramAssetError.sessionEnded }
            }
        ) { host in
            try await waitFor { host.state.webContentReady }
            let original = try XCTUnwrap(host.currentPage)
            let mismatch = await host.navigateTo(url: "/" + route)
            XCTAssertFalse(mismatch)
            XCTAssertTrue(host.currentPage === original)
            XCTAssertTrue(host.state.diagnosticLogs.contains { $0.contains("与目标路径不符") })
            XCTAssertEqual(attempts.value, 1)
            let expired = await host.navigateTo(url: "/" + route)
            XCTAssertFalse(expired)
            XCTAssertEqual(host.state.errorMessage, MiniProgramAssetError.sessionEnded.localizedDescription)
            XCTAssertEqual(attempts.value, 2)
        }
    }

    func testEmptyLandingPageRedirectsOnLoadBeforeFirstPaint() async throws {
        let pages = ["pages/index/index", "pages/detail/index", "pages/selection/index"]
        try await withDual(
            app: """
                App({});
                __wxRoute='pages/index/index';__wxRouteBegin=true;
                Page({onPullDownRefresh:function(){
                    wx.navigateTo({url:'/pages/detail/index',
                        complete:function(r){wx.setStorageSync('pushResult',r.errMsg)}});
                }});
                __wxRoute='pages/detail/index';__wxRouteBegin=true;
                Page({onLoad:function(){
                    wx.redirectTo({url:'/pages/selection/index?source=home',
                        complete:function(r){wx.setStorageSync('redirectResult',r.errMsg)}});
                }});
                __wxRoute='pages/selection/index';__wxRouteBegin=true;
                Page({onLoad:function(q){wx.setStorageSync('selectionSource',q.source)}});
                """, detail: "void 0;",
            config: [
                "pages": pages, "global": ["window": ["enablePullDownRefresh": true]],
                "page": Dictionary(uniqueKeysWithValues: pages.map { ($0 + ".html", [String: String]()) }),
            ]
        ) { host in
            try await waitFor { host.state.webContentReady }
            let original = try XCTUnwrap(host.currentPage)
            host.triggerPullDownRefresh()
            try await waitFor { self.storage(host, "pushResult") != nil && self.storage(host, "redirectResult") != nil }
            XCTAssertEqual(self.storage(host, "pushResult"), "navigateTo:ok")
            XCTAssertEqual(self.storage(host, "redirectResult"), "redirectTo:ok")
            XCTAssertEqual(self.storage(host, "selectionSource"), "home")
            XCTAssertTrue(host.state.webContentReady)
            XCTAssertEqual(host.state.activeRoute, "pages/selection/index")
            XCTAssertEqual(host.state.pageDepth, 2)
            XCTAssertTrue(host.navigateBack())
            XCTAssertTrue(host.currentPage === original)
        }
    }

    func testBrokenLandingRedirectRestoresOriginalStack() async throws {
        let target = "pages/selection/index"
        try await withDual(
            app: """
                App({});
                __wxRoute='pages/index/index';__wxRouteBegin=true;Page({});
                __wxRoute='pages/detail/index';__wxRouteBegin=true;
                Page({onLoad:function(){
                    wx.redirectTo({url:'/\(target)',
                        complete:function(r){wx.setStorageSync('redirectResult',r.errMsg)}});
                }});
                """, detail: "void 0;",
            config: ["pages": ["pages/index/index", "pages/detail/index", target]],
            files: ["/__dual__/page_scripts.json?path=" + target: Self.json(["scripts": ["/second.js"], "route": "stale"])]
        ) { host in
            try await waitFor { host.state.webContentReady }
            let original = try XCTUnwrap(host.currentPage)
            let opened = await host.navigateTo(url: "/pages/detail/index")
            XCTAssertFalse(opened)
            try await waitFor { self.storage(host, "redirectResult") != nil }
            XCTAssertTrue(self.storage(host, "redirectResult")?.hasPrefix("redirectTo:fail") == true)
            XCTAssertTrue(host.state.diagnosticLogs.contains { $0.contains("与目标路径不符") })
            XCTAssertTrue(host.currentPage === original)
            XCTAssertTrue(host.state.webContentReady)
            XCTAssertEqual(host.state.activeRoute, "pages/index/index")
            XCTAssertEqual(host.state.pageDepth, 1)
        }
    }

    func testBlankRedirectRollsBackLivePageAndReturnsFailure() async throws {
        let home = "pages/index/index"
        let config: [String: Any] = ["tabBar": ["list": [
            ["pagePath": home + ".html", "text": "Home"],
            ["pagePath": "pages/orders/index.html", "text": "Orders"],
        ]]]
        try await withDual(app: "App({})", detail: "void 0;", config: config) { host in
            try await waitFor { host.state.webContentReady }
            let original = try XCTUnwrap(host.currentPage)
            let success = await host.redirectTo(url: "/pages/detail/index")
            XCTAssertFalse(success)
            XCTAssertTrue(host.currentPage === original)
            XCTAssertTrue(host.state.webContentReady)
            XCTAssertEqual(host.state.activeRoute, "pages/index/index")
            XCTAssertNil(host.state.errorMessage)
            XCTAssertEqual(host.state.pageDepth, 1)
            let rendered = await original.hasRenderedContent()
            XCTAssertTrue(rendered)
            let restored = await host.switchTab(url: "/" + home)
            XCTAssertTrue(restored)
            XCTAssertTrue(host.currentPage === original)
        }
    }

    func testEmbeddedFailureIsNotACompletedPage() async throws {
        try await withDual(app: "App({})", view: "void 0;") { host in
            let page = try XCTUnwrap(host.currentPage)
            host.state.embeddedWebView = .init(
                src: "https://fixture.invalid/web", route: page.route, htmlId: 3, hostWebviewId: page.webviewId)
            host.dispatchEmbeddedWebViewEvent(kind: "startLoad", detail: [:])
            host.state.embeddedWebView?.loading = false
            try await Task.sleep(for: .milliseconds(350))
            XCTAssertFalse(host.state.webContentReady)
            host.dispatchEmbeddedWebViewEvent(kind: "load", detail: ["httpCode": 404])
            try await waitFor { host.state.errorMessage != nil }
            XCTAssertFalse(host.state.webContentReady)
            XCTAssertTrue(host.state.errorMessage?.contains("404") == true)
        }
    }

    func testRedirectedTabRecreatesHomeWithLiveTemplate() async throws {
        let home = "pages/index/index", webRoute = "pages/detail/index", orders = "pages/orders/index"
        let config: [String: Any] = [
            "pages": [home, webRoute, orders],
            "tabBar": ["custom": true, "list": [home, orders].map { ["pagePath": $0 + ".html", "text": $0] }],
        ]
        try await withDual(
            app: """
                App({});
                let visits=0;
                __wxRoute='pages/index/index';__wxRouteBegin=true;
                Page({data:{title:''},onLoad:function(){
                    this.setData({title:'Home '+(++visits)});
                    wx.setStorageSync('loads',String(visits));
                },onUnload:function(){wx.setStorageSync('unloaded','yes')}});
                __wxRoute='pages/detail/index';__wxRouteBegin=true;Page({});
                __wxRoute='pages/orders/index';__wxRouteBegin=true;Page({});
                """,
            view: """
                window.__wxAppCode__['pages/index/index.wxml']=function(env){
                  return {tag:'wx-page',attr:{},children:[{tag:'wx-view',attr:{},
                    children:[String(env.title?.__value__??env.title??'')]}]};
                };
                window.__wxAppCode__['pages/index/index.wxss']=function(){};
                """,
            config: config,
            files: ["/__dual__/page_scripts.json?path=" + orders: Self.json(["scripts":["/second.js"]])],
            phoneView: true
        ) { host in
            try await waitFor { host.state.webContentReady }
            let original = try XCTUnwrap(host.currentPage)
            let first = try await original.webView.evaluateJavaScript("document.body.innerText.trim()")
            XCTAssertEqual(first as? String, "Home 1")
            let entered = await host.redirectTo(url: "/" + webRoute + "?from=tab")
            XCTAssertTrue(entered)
            let webPage = try XCTUnwrap(host.currentPage)
            let embed = MiniProgramRuntimeState.EmbeddedWebViewState(
                src: "https://fixture.invalid/tab", route: webRoute, loading: false, hostWebviewId: webPage.webviewId)
            host.state.embeddedWebView = embed
            let switched = await host.performEmbeddedNavigation("switchTab", params: ["url": "/" + home], source: embed)
            XCTAssertTrue(switched)
            let returned = try XCTUnwrap(host.currentPage)
            XCTAssertFalse(returned === original)
            XCTAssertEqual(self.storage(host, "unloaded"), "yes")
            try await waitFor { self.storage(host, "loads") == "2" }
            let title = try await returned.webView.evaluateJavaScript("document.body.innerText.trim()")
            XCTAssertEqual(title as? String, "Home 2")
            XCTAssertNil(host.state.embeddedWebView)
            XCTAssertEqual(host.state.pageDepth, 1)
            let away = await host.switchTab(url: "/" + orders)
            XCTAssertTrue(away)
            let back = await host.switchTab(url: "/" + home)
            XCTAssertTrue(back)
            XCTAssertTrue(host.currentPage === returned)
            XCTAssertEqual(self.storage(host, "loads"), "2")
        }
    }

    func testEmbeddedSDKCanSwitchFromWebPageToEveryCustomTab() async throws {
        let tabs = ["pages/index/index", "pages/orders/orders", "pages/mine/mine"]
        let webRoute = "pages/detail/index"
        let config: [String: Any] = [
            "pages": tabs + [webRoute],
            "tabBar": ["custom": true, "list": tabs.map { ["pagePath": $0 + ".html", "text": $0] }],
        ]
        try await withDual(app: "App({});", config: config) { host in
            try await waitFor { host.state.webContentReady }
            for tab in tabs {
                let entered = await host.redirectTo(url: "/" + webRoute + "?from=tab")
                XCTAssertTrue(entered)
                let page = try XCTUnwrap(host.currentPage)
                let src = "https://fixture.invalid/tab"
                host.state.embeddedWebView = .init(src: src, route: webRoute, loading: false,
                                                   hostWebviewId: page.webviewId)
                let bridge = MiniProgramEmbeddedWebViewHost.Coordinator(
                    state: host.state, parentWebView: nil, dualCoordinator: host)
                let cfg = WKWebViewConfiguration()
                cfg.websiteDataStore = .nonPersistent()
                bridge.installBridge(in: cfg.userContentController)
                let web = WKWebView(frame: NSRect(x: 0, y: 0, width: 390, height: 844), configuration: cfg)
                defer { bridge.teardown() }
                bridge.webView = web
                bridge.loadedSrc = src
                host.state.embeddedWebViewInstance = web
                // A page SDK replaces the injected wx object and waits for the native bridge.
                web.loadHTMLString("""
                    <script>
                    window.originalAPI = wx.miniProgram;
                    document.addEventListener('WeixinJSBridgeReady', () => window.readyCount = (window.readyCount || 0) + 1);
                    window.wx = {miniProgram:{switchTab:function(o){
                        WeixinJSBridge.invoke('invokeMiniProgramAPI',{name:'switchTab',arg:{url:o.url}},o.complete);
                    }}};
                    </script><body>offline</body>
                    """, baseURL: URL(string: src))
                try await waitFor { !web.isLoading }
                let available = try await web.evaluateJavaScript("typeof window.WeixinJSBridge?.invoke === 'function'")
                guard available as? Bool == true else { return XCTFail("Page SDK has no Mini Program bridge") }
                let readyCount = try await web.evaluateJavaScript("window.readyCount")
                XCTAssertEqual(readyCount as? Int, 1)
                if tab == tabs.first {
                    let invalid = try await web.callAsyncJavaScript("""
                        return await new Promise(resolve => originalAPI.switchTab({
                            url:'/pages/detail/index', success:()=>resolve('wrong'), fail:r=>resolve(r.errMsg)
                        }));
                        """, arguments: [:], in: nil, contentWorld: .page)
                    XCTAssertEqual(invalid as? String, "switchTab:fail")
                    let unsupported = try await web.callAsyncJavaScript("""
                        return await new Promise(resolve => WeixinJSBridge.invoke(
                            'invokeMiniProgramAPI',{name:'unsupported',arg:{}},r=>resolve(r.err_msg)));
                        """, arguments: [:], in: nil, contentWorld: .page)
                    XCTAssertEqual(unsupported as? String, "invokeMiniProgramAPI:fail")
                    XCTAssertTrue(host.currentPage === page)
                }
                let source = try XCTUnwrap(host.state.embeddedWebView)
                let reply = try await web.callAsyncJavaScript("""
                    return await new Promise(resolve => wx.miniProgram.switchTab({
                        url:path,complete:r=>resolve(r.err_msg)
                    }));
                    """, arguments: ["path": "/" + tab], in: nil, contentWorld: .page)
                XCTAssertEqual(reply as? String, "invokeMiniProgramAPI:ok")
                let stale = await host.performEmbeddedNavigation(
                    "navigateTo", params: ["url": "/" + webRoute], source: source)
                XCTAssertFalse(stale)
                XCTAssertEqual(host.state.activeRoute, tab)
                XCTAssertTrue(host.state.webContentReady)
                XCTAssertNil(host.state.embeddedWebView)
                XCTAssertEqual(host.state.pageDepth, 1)
            }
        }
    }

    func testNativeTabTapAndProgrammaticRefresh() async throws {
        let config: [String: Any] = [
            "tabBar": [
                "list": [
                    ["pagePath": "pages/index/index.html", "text": "one"],
                    ["pagePath": "pages/detail/index.html", "text": "two"],
                ]
            ], "global": ["window": ["enablePullDownRefresh": true]],
        ]
        try await withDual(
            app: """
                App({});
                __wxRoute="pages/index/index";__wxRouteBegin=true;
                Page({onLoad:function(){
                    wx.setTabBarBadge({index:9,text:'x',fail:function(){wx.setStorageSync('invalid','yes')}});
                    setTimeout(function(){wx.startPullDownRefresh({})},100)
                },onPullDownRefresh:function(){wx.setStorageSync('pulled','yes');wx.stopPullDownRefresh({})}});
                __wxRoute="pages/detail/index";__wxRouteBegin=true;
                Page({onTabItemTap:function(d){wx.setStorageSync('tap',d.text+String(Number(wx.getStorageSync('hits')||0)+1));
                  wx.setStorageSync('hits',String(Number(wx.getStorageSync('hits')||0)+1))}});
                """, config: config
        ) { host in
            try await waitFor { self.storage(host, "pulled") != nil && host.state.webContentReady }
            XCTAssertEqual(self.storage(host, "invalid"), "yes")
            XCTAssertTrue(host.state.tabBarBadges.isEmpty)
            for i in 1...2 {
                let tapped = await host.tapTab(at: 1)
                XCTAssertTrue(tapped)
                try await self.waitFor { self.storage(host, "tap") == "two\(i)" }
            }
            XCTAssertEqual(host.state.pageDepth, 1)
        }
    }

    func testWiFiPreloadDoesNotRunOnCellularAndResumesOnce() async throws {
        let config: [String: Any] = [
            "subPackages": [["root": "feed/", "name": "news", "pages": ["item"]]],
            "preloadRule": ["pages/index/index": ["network": "wifi", "packages": ["news"]]],
        ]
        let loads = expectation(description: "loads on connecting wifi")
        loads.assertForOverFulfill = true
        let counter = Count()
        try await withDual(
            app: "App({})", config: config, files: ["/feed/app-service.js": "void 0;"], network: "4g",
            bridge: { _, event, _ in
                if event == "loadSubPackage" {
                    counter.increment()
                    loads.fulfill()
                    return .init(
                        ok: true,
                        resultJSON: #"{"errMsg":"loadSubPackage:ok","moduleName":"/feed/","separatedPlugins":[]}"#)
                }
                return .init(ok: false, resultJSON: #"{"errMsg":"\#(event):fail offline"}"#)
            }
        ) { host in
            try await Task.sleep(for: .milliseconds(2200))
            XCTAssertEqual(counter.value, 0)
            host.updateNetwork(connected: true, type: "wifi", wifiAvailable: true)
            host.updateNetwork(connected: true, type: "wifi", wifiAvailable: true)
            await self.fulfillment(of: [loads], timeout: 3)
            XCTAssertEqual(counter.value, 1)
        }
    }

    private final class Count: @unchecked Sendable {
        private let lock = NSLock()
        private var number = 0
        var value: Int { lock.withLock { number } }
        func increment() { lock.withLock { number += 1 } }
    }

    func testPublicLibWasmAndBrotliFromPackage() async throws {
        // Fixture exports one integer function: answer() -> 42.
        let raw = try XCTUnwrap(Data(base64Encoded: "AGFzbQEAAAABBQFgAAF/AwIBAAcKAQZhbnN3ZXIAAAoGAQQAQSoL"))
        let br = try XCTUnwrap(Data(base64Encoded: "CxOAAGFzbQEAAAABBQFgAAF/AwIBAAcKAQZhbnN3ZXIAAAoGAQQAQSoLAw=="))
        try await runService(
            """
            function check(k,path){
              WXWebAssembly.instantiate(path,{}).then(function(r){
                put(k,r.instance.exports.answer())
              },function(e){put(k,'rejected')})
            }
            check('raw','/a.wasm');check('br','/a.wasm.br');check('missing','/missing.wasm');check('bad','/bad.wasm')
            """, expected: ["raw": "42", "br": "42", "missing": "rejected", "bad": "rejected"],
            assets: ["/a.wasm": raw, "/a.wasm.br": br, "/bad.wasm": Data("wrong".utf8)])
    }

    func testRealWorkerBundleRoundTripAndIsolatedTimers() async throws {
        let worker = """
            define("workers/calc.js",function(require,module,exports){
              worker.onMessage(function(msg){
                var suffix='';
                try{suffix=worker.getFileSystemManager().readFileSync('/marker.txt','utf8')}catch(e){suffix=String(e)}
                setTimeout(function(){worker.postMessage({answer:msg.n+1,suffix:suffix})},20)
              })
            });
            """
        try await withDual(
            app: """
                App({onLaunch:function(){
                  var wk=wx.createWorker("workers/calc.js");
                  var values=[];
                  wk.onMessage(function(r){
                    values.push(r.answer+':'+r.suffix);
                    if(values.length===2){wx.setStorageSync("worker",values.join(','));wk.terminate()}
                  });
                  wk.postMessage({n:41});wk.postMessage({n:43})
                }});
                """, files: ["/workers.js": worker, "/marker.txt": "ok"]
        ) { host in
            try await self.waitFor { self.storage(host, "worker") != nil }
            XCTAssertEqual(self.storage(host, "worker"), "42:ok,44:ok", host.state.diagnosticLogs.suffix(3).description)
        }
    }

    func testWorkerLimitDoesNotEvictActiveWorker() async throws {
        let old = expectation(description: "first is still alive")
        let stale = expectation(description: "no delayed reply after terminate")
        stale.isInverted = true
        let m = MiniProgramWorkerManager(
            readPackageTextSync: { _ in
                """
                globalThis.onmessage=function(e){
                  if(e.data===1)WeixinWorker.postMsgToAppService("alive");
                  if(e.data===2)setTimeout(function(){WeixinWorker.postMsgToAppService("late")},120);
                };
                """
            }, readLibTextSync: { _ in nil },
            onWorkerToService: { _, msg in
                if msg == "alive" { old.fulfill() } else if msg == "late" { stale.fulfill() }
            })
        let first = m.createWorker(scriptPath: "one.js", wxConfigJSON: "{}")
        let second = m.createWorker(scriptPath: "two.js", wxConfigJSON: "{}")
        XCTAssertGreaterThan(first, 0)
        XCTAssertGreaterThan(second, 0)
        XCTAssertLessThan(m.createWorker(scriptPath: "other.js", wxConfigJSON: "{}"), 0)
        m.postMessage(workerId: first, msgJSON: "1")
        await fulfillment(of: [old], timeout: 2)
        m.postMessage(workerId: second, msgJSON: "2")
        m.terminate(workerId: second)
        await fulfillment(of: [stale], timeout: 0.25)
        m.teardown()
        XCTAssertLessThan(m.createWorker(scriptPath: "one.js", wxConfigJSON: "{}"), 0)
    }

    func testPublicLibOffscreenCanvasPixelsGradientsAndExport() async throws {
        try await runService(
            """
            const c=wx.createOffscreenCanvas({type:'2d',width:8,height:8});
            const g=c.getContext('2d');
            g.fillStyle='#f00';g.fillRect(0,0,2,2);
            function pixels(x,y){return Array.from(g.getImageData(x,y,1,1).data).join(',')}
            put('fill',pixels(0,0));
            const px=g.createImageData(1,1);px.data.set([0,42,255,255]);g.putImageData(px,2,3);put('put',pixels(2,3));
            g.save();g.translate(3,2);g.fillStyle='rgba(255, 255, 0, 0.5)';g.fillRect(0,0,2,2);g.restore();
            put('alpha',pixels(3,2));
            g.beginPath();g.rect(5,5,3,3);g.fillStyle='blue';g.fill();put('path',pixels(6,6));
            const gradient=g.createLinearGradient(0,0,8,0);
            gradient.addColorStop(0,'red');gradient.addColorStop(1,'blue');g.fillStyle=gradient;g.fillRect(0,4,8,1);
            const color=g.getImageData(0,4,8,1).data;put('gradient',color[0]>color[2] && color[28]<color[30]);
            const url=c.toDataURL('image/png');
            put('png',/^data:image\\/png;base64,iVBOR/.test(url)&&url.length>100);
            put('jpg',c.toDataURL('image/jpeg',0.8).indexOf('data:image/jpeg;base64,/9j/')===0);
            const c2=wx.createOffscreenCanvas({type:'2d',width:8,height:8}), g2=c2.getContext('2d');
            g2.drawImage(c,0,0);put('copy',Array.from(g2.getImageData(0,0,1,1).data).join(','));
            c.width=4;put('resize',pixels(0,0));
            """,
            expected: [
                "fill": "255,0,0,255", "put": "0,42,255,255", "alpha": "255,255,0,128", "path": "0,0,255,255",
                "gradient": "true", "png": "true", "jpg": "true", "copy": "255,0,0,255", "resize": "0,0,0,0",
            ])
    }

    func testDualRuntimeDesktopCanvasNeverReturnsAnEmptyImage() async throws {
        try await withDual(
            app: """
                App({onLaunch:function(){
                  try{
                    const c=wx.createOffscreenCanvas({type:'2d',width:8,height:8}),g=c.getContext('2d');
                    g.fillStyle='#00ff00';g.fillRect(0,0,8,8);
                    wx.setStorageSync('image',String(c.toDataURL('image/png').length>100));
                  }catch(e){wx.setStorageSync('image',String(e))}
                }});
                """
        ) { host in
            try await self.waitFor { self.storage(host, "image") != nil }
            XCTAssertEqual(self.storage(host, "image"), "true")
        }
    }

    func testPickerFieldsBoundsLeapDayAndRegionCodes() async throws {
        typealias Picker = MiniProgramRuntimeState.PickerPromptState
        let month = try XCTUnwrap(
            Picker(
                event: "showDatePickerView", token: "1:2", page: 1,
                params: [
                    "mode": "date", "current": "2026-11-30", "fields": "month",
                    "range": ["start": "2025-05", "end": "2026-10"],
                ]))
        XCTAssertEqual(month.selection as? String, "2026-10")
        XCTAssertEqual(month.columns[1].last, "10")
        XCTAssertTrue(month.select(column: 0, index: 0))
        XCTAssertEqual(month.columns[1].first, "05")
        XCTAssertEqual(month.selection as? String, "2025-10")
        let date = try XCTUnwrap(
            Picker(
                event: "showDatePickerView", token: "1:2", page: 1,
                params: [
                    "mode": "date", "current": "2024-02-29", "range": ["start": "2024-01-01", "end": "2025-02-28"],
                ]))
        XCTAssertEqual(date.selection as? String, "2024-02-29")
        XCTAssertTrue(date.select(column: 0, index: 1))
        XCTAssertEqual(date.selection as? String, "2025-02-28")
        let time = try XCTUnwrap(
            Picker(
                event: "showDatePickerView", token: "1:2", page: 1,
                params: ["mode": "time", "current": "11:25", "range": ["start": "08:30", "end": "10:20"]]))
        XCTAssertEqual(time.selection as? String, "10:20")
        XCTAssertEqual(time.response(nil)["errMsg"] as? String, "showDatePickerView:fail cancel")
        XCTAssertNil(
            Picker(
                event: "showDatePickerView", token: "1:2", page: 1,
                params: ["mode": "time", "range": ["start": "09:30", "end": "07:20"]]))
        let loaded = await MiniProgramRegions.load()
        let regions = try XCTUnwrap(loaded)
        XCTAssertEqual(regions.children("0").count, 34)
        XCTAssertTrue(regions.legacyData.contains("110101 东城区 100010"))
        let picker = try XCTUnwrap(
            Picker(
                event: "showAddressPickerView", token: "1:2", page: 1,
                params: ["mode": "sub-district", "current": ["浙江省", "杭州市", "西湖区", "灵隐街道"]], regions: regions))
        let result = try XCTUnwrap(picker.selection as? [String: Any])
        XCTAssertEqual(result["value"] as? [String], ["浙江省", "杭州市", "西湖区", "灵隐街道"])
        XCTAssertEqual(result["code"] as? [String], ["330000", "330100", "330106", "330106003"])
        XCTAssertEqual(result["postcode"] as? String, "310012")
        XCTAssertTrue(picker.select(column: 0, index: 0))
        XCTAssertEqual(
            (picker.selection as? [String: Any])?["value"] as? [String],
            ["北京市", "北京市", "东城区", "东华门街道"])
    }

    func testWKPickerCallbacksAndDynamicColumns() async throws {
        try await withDual(app: "App({})") { host in
            try await self.waitFor { host.state.webContentReady }
            let page = try XCTUnwrap(host.currentPage)
            let view = page.webView
            @MainActor func invoke(_ event: String, _ arg: String) async throws
                -> MiniProgramRuntimeState.PickerPromptState
            {
                _ = try await view.evaluateJavaScript(
                    """
                    window.answer=null;window.count=0;
                    WeixinJSBridge.invoke('\(event)',\(arg),r=>{window.count++;window.answer=r});true
                    """)
                try await self.waitFor { host.state.pickerPrompt != nil }
                return try XCTUnwrap(host.state.pickerPrompt)
            }
            @MainActor func finish(_ picker: MiniProgramRuntimeState.PickerPromptState, cancel: Bool = false)
                async throws -> [String: Any]
            {
                host.resolvePicker(callbackId: picker.callbackId, value: cancel ? nil : picker.selection)
                host.resolvePicker(callbackId: picker.callbackId, value: nil)
                let response = try await view.evaluateJavaScript("window.answer")
                let count = try await view.evaluateJavaScript("window.count")
                XCTAssertEqual(count as? Int, 1)
                return try XCTUnwrap(response as? [String: Any])
            }
            let first = try await invoke("showPickerView", "{array:['A','B'],current:1}")
            let a = try await finish(first)
            XCTAssertEqual(a["index"] as? Int, 1)
            XCTAssertNil(a["value"])
            _ = try await view.evaluateJavaScript(
                """
                WeixinJSBridge.on("onMultiPickerViewChange", e=>{
                  window.columnEvent=e;WeixinJSBridge.invoke("updateMultiPickerView",{column:1,array:["new","next"],current:1},r=>{window.changed=r.errMsg})
                });true
                """)
            let multi = try await invoke("showMultiPickerView", "{array:[['A','B'],['old']],current:[0,0]}")
            host.selectPicker(id: multi.id, column: 0, index: 1)
            try await self.waitFor { multi.columns[1].count == 2 }
            let b = try await finish(multi)
            XCTAssertEqual(b["current"] as? [Int], [1, 1])
            XCTAssertEqual(b["errMsg"] as? String, "showMultiPickerView:ok")
            let region = try await invoke("showAddressPickerView", "{mode:'region',current:['北京市','北京市','东城区']}")
            let c = try await finish(region)
            XCTAssertEqual((c["value"] as? [String: Any])?["code"] as? [String], ["110000", "110100", "110101"])
            let date = try await invoke("showDatePickerView", "{mode:'date',fields:'year',current:'2025-12-25'}")
            let d = try await finish(date)
            XCTAssertEqual(d["value"] as? String, "2025")
            let cancel = try await invoke("showDatePickerView", "{mode:'time',current:'15:45'}")
            let e = try await finish(cancel, cancel: true)
            XCTAssertEqual(e["errMsg"] as? String, "showDatePickerView:fail cancel")
        }
    }

    func testBluetoothContractsDoNotOpenOrWriteWithoutApproval() async throws {
        typealias BLE = MiniProgramBluetooth
        let heartRate = "0000180D-0000-1000-8000-00805F9B34FB"
        XCTAssertEqual(BLE.normalizedUUID("180d"), heartRate)
        XCTAssertEqual(BLE.normalizedUUID("0000180D"), heartRate)
        XCTAssertEqual(BLE.serviceFilters([heartRate.lowercased()]), [heartRate])
        XCTAssertEqual(BLE.serviceFilters(nil), [])
        XCTAssertNil(BLE.serviceFilters(["180d", "not a UUID"]))
        XCTAssertNil(BLE.serviceFilters(Array(repeating: "180d", count: 65)))
        XCTAssertNil(BLE.normalizedUUID("aa/g"))
        let bytes = Data([0, 255, 128])
        XCTAssertEqual(BLE.writePayload(["value": bytes.base64EncodedString()]), bytes)
        XCTAssertEqual(BLE.writePayload(["__nativeBuffers__": [["key": "value", "base64": "AP+A"]]]), bytes)
        XCTAssertNil(BLE.writePayload(["value": "not-valid"]))
        XCTAssertNil(BLE.writePayload(["value": "AP+A", "writeType": "unknown"]))
        XCTAssertNil(BLE.writePayload(["value": Data(count: 513).base64EncodedString()]))
        let hardware = MiniProgramHardwareBridge { _, _ in XCTFail("unexpected discovery") }
        XCTAssertNil(hardware.bluetoothPowered)
        XCTAssertEqual(hardware.getBluetoothAdapterState()["errCode"] as? Int, 10000)
        for event in [
            "createBLEConnection", "getConnectedBluetoothDevices", "getBLEDeviceServices",
            "getBLEDeviceCharacteristics", "notifyBLECharacteristicValueChanged",
            "readBLECharacteristicValue", "writeBLECharacteristicValue", "getBLEDeviceRSSI",
        ] {
            XCTAssertEqual(MiniProgramDualRuntimeCoordinator.requiredScope(event, params: [:]), "scope.bluetooth")
            let result = await hardware.performBLE(event, params: ["deviceId": UUID().uuidString]) { _, _ in
                XCTFail("no confirmation before opening the adapter")
                return false
            }
            XCTAssertEqual(result["errCode"] as? Int, 10000)
            XCTAssertEqual(result["errMsg"] as? String, "\(event):fail not initialized")
        }
        XCTAssertNil(MiniProgramDualRuntimeCoordinator.requiredScope("closeBLEConnection", params: [:]))
        hardware.suspendDiscovery()
        hardware.teardown()
        let closed = await hardware.openBluetoothAdapter()
        XCTAssertEqual(closed["errCode"] as? Int, 10000)
    }

    func testOfficialAddressAndInvoiceOnlyExposeConfirmedFields() async throws {
        try await withDual(
            app: """
                App({});
                __wxRoute="pages/index/index"; __wxRouteBegin=true;
                Page({onLoad:function(){
                  wx.chooseAddress({complete:function(a) {
                    wx.setStorageSync("addr",[a.errMsg,a.userName,a.nationalCode,a.provinceName,a.cityName,a.countyName,a.streetName,
                                               a.detailInfo,a.detailInfoNew,a.postalCode].join("|"));
                    wx.chooseInvoiceTitle({complete:function(i){
                      wx.setStorageSync("invoice",[i.errMsg,i.type,i.title,i.taxNumber,i.bankAccount,i.invoiceTitleInfo].join("|"));
                      wx.chooseAddress({complete:function(r){wx.setStorageSync("cancel",r.errMsg)}});
                    }});
                  }});
                }});
                """
        ) { host in
            try await waitFor { host.state.addressPicker != nil || self.storage(host, "addr") != nil }
            let address = try XCTUnwrap(host.state.addressPicker, self.storage(host, "addr") ?? "-")
            XCTAssertEqual(address.event, "openAddress")
            let draft = [
                "provinceCode": "33", "cityCode": "3301", "nationalCode": "330106", "streetCode": "330106005",
                "userName": " 测试 ", "telNumber": "00000000000", "detailInfo": " 示例 ", "postalCode": "310012",
            ]
            host.resolveAddressPicker(callbackId: "stale", address: draft)
            XCTAssertEqual(host.state.addressPicker?.id, address.id)
            for (key, value) in [
                "provinceCode": "11", "cityCode": "3101", "nationalCode": "310115", "streetCode": "110101001",
                "postalCode": "notnum", "userName": "A\nB", "telNumber": "",
            ] {
                var bad = draft
                bad[key] = value
                XCTAssertNil(MiniProgramManualEntry.address(bad, regions: address.regions, event: address.event), key)
            }
            host.resolveAddressPicker(callbackId: address.callbackId, address: draft)
            try await waitFor { host.state.invoicePicker != nil || self.storage(host, "invoice") != nil }
            XCTAssertEqual(self.storage(host, "addr"), "chooseAddress:ok|测试|330106|浙江省|杭州市|西湖区|翠苑街道|翠苑街道示例|示例|310012")
            let invoice = try XCTUnwrap(host.state.invoicePicker)
            XCTAssertNil(MiniProgramManualEntry.invoice(["type": "0", "title": "Example"]))
            XCTAssertEqual(
                MiniProgramManualEntry.invoice(["type": "0", "title": "Example", "taxNumber": "demo"])?["taxNumber"],
                "demo")
            host.resolveInvoicePicker(
                callbackId: invoice.callbackId,
                invoice: ["type": "1", "title": " 个人 ", "taxNumber": "hidden", "bankAccount": "hidden"])
            try await waitFor { host.state.addressPicker != nil }
            XCTAssertEqual(self.storage(host, "invoice"), "chooseInvoiceTitle:ok|1|个人|||")
            let second = try XCTUnwrap(host.state.addressPicker)
            host.notifyAppBackground()
            XCTAssertNil(host.state.addressPicker)
            host.resolveAddressPicker(callbackId: second.callbackId, address: draft)
            try await waitFor { self.storage(host, "cancel") != nil }
            XCTAssertTrue(self.storage(host, "cancel")?.contains("cancel") == true)
        }
    }

    func testOfflineNetworkTaskNamesAndDenialCallbacks() async throws {
        try await withDual(
            app: """
                App({});
                __wxRoute="pages/index/index"; __wxRouteBegin=true;
                Page({onLoad:function(){
                    const url='https://not-registered.invalid/file';
                    wx.request({url,complete:r=>wx.setStorageSync('req',r.errMsg)});
                    wx.downloadFile({url,complete:r=>wx.setStorageSync('down',r.errMsg)});
                    wx.uploadFile({url,filePath:'wxfile://usr/fixture.txt',name:'file',complete:r=>wx.setStorageSync('up',r.errMsg)});
                }})
                """
        ) { host in
            try await waitFor {
                host.state.webContentReady && self.storage(host, "req") != nil && self.storage(host, "up") != nil
                    && self.storage(host, "down") != nil
            }
            for (key, name) in ["req": "request", "down": "downloadFile", "up": "uploadFile"] {
                let message = try XCTUnwrap(self.storage(host, key))
                XCTAssertTrue(message.hasPrefix(name + ":fail"), message)
            }
            let page = try XCTUnwrap(host.currentPage)
            for method in [
                "createRequestTaskAsync", "createDownloadTaskAsync", "createUploadTaskAsync", "createSocketTask",
            ] {
                _ = try await page.webView.evaluateJavaScript(
                    """
                    window.answer=null;window.count=0;
                    WeixinJSBridge.invoke('\(method)', {url:'https://not-registered.invalid/file',filePath:'wxfile://usr/test'},
                        r=>{window.count++;window.answer=r.errMsg});true
                    """)
                let result = try await page.webView.callAsyncJavaScript(
                    """
                    for(let i=0;i<100&&!window.answer;i++) await new Promise(f=>setTimeout(f,10));
                    return [window.count,window.answer];
                    """, arguments: [:], in: nil, contentWorld: .page)
                let values = try XCTUnwrap(result as? [Any])
                XCTAssertEqual(values.first as? Int, 1)
                let message = try XCTUnwrap(values.last as? String)
                XCTAssertEqual(message, method + ":fail url not in domain list")
            }
        }
    }

    func testAtomicDownloadPreservesDirectoriesAndRejectsDuplicateTaskIDs() async throws {
        let fm = FileManager.default
        let root = fm.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        let fs = MiniProgramFileSystem(rootDirectory: root)
        defer { try? fm.removeItem(at: root) }
        let source = root.appendingPathComponent("raw")
        try Data("partial".utf8).write(to: source)
        let path = "wxfile://usr/nested/file"
        let first = try fs.publishDownload(source, path: path, ext: "bin")
        XCTAssertEqual(first.size, 7)
        for invalid in [
            "wxfile://usr", "wxfile://usr/nested", "wxfile://usr/nested/", "wxfile://usr/../other", "/package",
        ] {
            XCTAssertThrowsError(try fs.publishDownload(source, path: invalid, ext: "bin"), invalid)
        }
        let url = try XCTUnwrap(fs.downloadDestination(path))
        XCTAssertEqual(try Data(contentsOf: url), Data("partial".utf8))
        try Data("updated".utf8).write(to: source)
        XCTAssertEqual(try fs.publishDownload(source, path: path, ext: "bin").path, path)
        XCTAssertEqual(try Data(contentsOf: url), Data("updated".utf8))
        let temp = try fs.publishDownload(source, path: nil, ext: "../bad")
        XCTAssertTrue(temp.path.hasPrefix("wxfile://tmp_"))
        XCTAssertTrue(temp.path.hasSuffix(".tmp"))

        var metadata = MiniProgramMetadata(appId: "wx_unit")
        metadata.requestDomains = ["fixture.invalid"]
        metadata.downloadDomains = metadata.requestDomains
        metadata.uploadDomains = metadata.requestDomains
        let net = MiniProgramNetworkManager(fileSystem: fs, appId: "wx_unit", appVersion: 1, metadata: metadata) {
            _, _ in
        }
        defer { net.cancelAll() }
        let params = ["url": "https://fixture.invalid/file", "requestTaskId": "3", "filePath": path]
        let one = net.createRequestTask(params: params, deferResume: true)
        XCTAssertEqual(one["requestTaskId"] as? String, "3")
        let another = net.createRequestTask(params: params, deferResume: true)
        XCTAssertNil(another["requestTaskId"])
        var auto = params
        auto["requestTaskId"] = nil
        XCTAssertNotEqual(net.createRequestTask(params: auto, deferResume: true)["requestTaskId"] as? String, "3")
        var bad = params
        bad["filePath"] = "wxfile://usr/nested"
        XCTAssertNil(net.createDownloadTask(params: bad, deferResume: true)["downloadTaskId"])
        var field = params
        field["name"] = "foo\r\nother"
        XCTAssertNil(net.createUploadTask(params: field, deferResume: true)["uploadTaskId"])
        net.cancelAll()
        XCTAssertNil(net.createRequestTask(params: params, deferResume: true)["requestTaskId"])
    }

    func testRealSensorAliasOrientationAndDebugSnapshot() async throws {
        for (label, time) in ["20": 0.02, "game": 0.02, "ui": 0.06, "60": 0.06, "200": 0.2, "0": 0.01, "normal": 0.2] {
            XCTAssertEqual(MiniProgramHardwareBridge.intervalSeconds(label), time, accuracy: 0.0001)
        }
        XCTAssertEqual(
            Host.requiredScope("enableDeviceMotionChangeListening", params: ["enable": true]), "scope.deviceMotion")
        XCTAssertNil(Host.requiredScope("enableDeviceMotionChangeListening", params: ["enable": false]))
        try await withDual(
            app: """
                App({});
                __wxRoute="pages/index/index";__wxRouteBegin=true;
                Page({onLoad:function(){
                  wx.onWindowResize(d=>wx.setStorageSync('orientation',d.deviceOrientation+"."+d.size.windowWidth));
                  wx.stopDeviceMotionListening({complete:r=>wx.setStorageSync('motion',r.errMsg)});
                  wx.setEnableDebug({enableDebug:true,complete:r=>wx.setStorageSync('debug',r.errMsg)});
                }, onResize:function(d){wx.setStorageSync('resized',String(d.size.windowWidth))}});
                """
        ) { host in
            try await waitFor {
                host.state.webContentReady && self.storage(host, "motion") != nil && self.storage(host, "debug") != nil
            }
            XCTAssertEqual(self.storage(host, "motion"), "stopDeviceMotionListening:ok")
            XCTAssertEqual(self.storage(host, "debug"), "setEnableDebug:ok")
            XCTAssertTrue(host.state.enableDebug)
            for method in ["getSystemInfo", "getAppBaseInfo"] {
                XCTAssertEqual(host.handleSyncJSAPI(event: method, params: [:])?["enableDebug"] as? Bool, true)
            }
            host.updateWindowSize(CGSize(width: 844, height: 390))
            try await waitFor {
                self.storage(host, "orientation") == "landscape.844" && self.storage(host, "resized") == "844"
            }
            host.updateWindowSize(CGSize(width: 390, height: 844))
            try await waitFor {
                self.storage(host, "orientation") == "portrait.390" && self.storage(host, "resized") == "390"
            }
        }
    }

    private final class Segments: NSObject, AVAssetWriterDelegate, @unchecked Sendable {
        private let lock = NSLock()
        private var output: [Data] = []
        func assetWriter(_ writer: AVAssetWriter, didOutputSegmentData data: Data, segmentType: AVAssetSegmentType) {
            lock.withLock { output.append(data) }
        }
        var all: [Data] { lock.withLock { output } }
    }

    private func silentVideo(segments: Segments? = nil) async throws -> Data {
        let file = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString + ".mp4")
        defer { try? FileManager.default.removeItem(at: file) }
        let writer: AVAssetWriter
        if let segments {
            writer = AVAssetWriter(contentType: .mpeg4Movie)
            writer.delegate = segments
            writer.outputFileTypeProfile = .mpeg4AppleHLS
            writer.preferredOutputSegmentInterval = CMTime(value: 1, timescale: 2)
            writer.initialSegmentStartTime = .zero
        } else {
            writer = try AVAssetWriter(outputURL: file, fileType: .mp4)
        }
        let input = AVAssetWriterInput(
            mediaType: .video,
            outputSettings: [
                AVVideoCodecKey: AVVideoCodecType.h264, AVVideoWidthKey: 160, AVVideoHeightKey: 96,
                AVVideoCompressionPropertiesKey: [
                    AVVideoMaxKeyFrameIntervalKey: 6, AVVideoAllowFrameReorderingKey: false,
                ],
            ])
        let adaptor = AVAssetWriterInputPixelBufferAdaptor(
            assetWriterInput: input,
            sourcePixelBufferAttributes: [
                kCVPixelBufferPixelFormatTypeKey as String: kCVPixelFormatType_32BGRA,
                kCVPixelBufferWidthKey as String: 160, kCVPixelBufferHeightKey as String: 96,
            ])
        writer.add(input)
        guard writer.startWriting() else { throw writer.error ?? CocoaError(.fileWriteUnknown) }
        writer.startSession(atSourceTime: .zero)
        let pool = try XCTUnwrap(adaptor.pixelBufferPool)
        for n in 0..<12 {
            for _ in 0..<100 where !input.isReadyForMoreMediaData { try await Task.sleep(for: .milliseconds(10)) }
            var pixel: CVPixelBuffer?
            XCTAssertEqual(CVPixelBufferPoolCreatePixelBuffer(nil, pool, &pixel), kCVReturnSuccess)
            let buffer = try XCTUnwrap(pixel)
            CVPixelBufferLockBaseAddress(buffer, [])
            if let base = CVPixelBufferGetBaseAddress(buffer) {
                memset(base, Int32(n * 4), CVPixelBufferGetBytesPerRow(buffer) * CVPixelBufferGetHeight(buffer))
            }
            CVPixelBufferUnlockBaseAddress(buffer, [])
            guard input.isReadyForMoreMediaData,
                adaptor.append(buffer, withPresentationTime: .init(value: Int64(n), timescale: 12))
            else {
                throw writer.error ?? CocoaError(.fileWriteUnknown)
            }
        }
        input.markAsFinished()
        await writer.finishWriting()
        guard writer.status == .completed else { throw writer.error ?? CocoaError(.fileWriteUnknown) }
        if let segments { return segments.all.reduce(into: Data()) { $0.append($1) } }
        return try Data(contentsOf: file)
    }

    func testPublicLibVideoInspectCompressAndReadBack() async throws {
        let video = try await silentVideo()
        XCTAssertNotNil(MiniProgramVideo.container(video))
        XCTAssertNil(MiniProgramVideo.container(Data("#EXTM3U\nstub".utf8)))
        for invalid in [["resolution": 0.0], ["fps": -1.0], ["bitrate": 0.0], ["resolution": 1.2]] {
            XCTAssertNil(MiniProgramVideo.Compression(invalid))
        }
        XCTAssertNil(MiniProgramVideo.Compression(["quality": "invalid"]))
        XCTAssertEqual(
            MiniProgramMediaRequest("chooseMultiMedia", ["mediaType": ["video"]])?.sources, [.album, .movie])
        try await withDual(
            app: """
                App({});
                __wxRoute="pages/index/index";__wxRouteBegin=true;
                Page({onLoad:function(){
                  const src='/silent.mp4',fail=r=>wx.setStorageSync('videoError',r.errMsg);
                  wx.getVideoInfo({src,fail,success:a=>{
                    wx.setStorageSync('original',[a.width,a.height,a.orientation,a.type,a.size].join('|'));
                    wx.compressVideo({src,quality:'low',fps:6,resolution:0.5,bitrate:128,fail,success:b=>{
                      wx.getVideoInfo({src:b.tempFilePath,fail,success:c=>{
                        wx.setStorageSync('compressed',[c.width,c.height,c.type,Math.round(c.fps),c.size>0&&c.size===b.size,c.duration>0].join('|'))
                      }})
                    }})
                  }});
                  wx.getVideoInfo({src:'/bad.mp4',complete:a=>wx.setStorageSync('badVideo',a.errMsg)});
                }})
                """, assets: ["/silent.mp4": video, "/bad.mp4": Data("invalid".utf8)]
        ) { host in
            try await waitFor { self.storage(host, "videoError") != nil || self.storage(host, "compressed") != nil }
            XCTAssertNil(self.storage(host, "videoError"))
            let original = try XCTUnwrap(self.storage(host, "original"))
            XCTAssertTrue(original.hasPrefix("160|96|up|mp4|"), original)
            XCTAssertEqual(Double(original.split(separator: "|").last ?? "0"), Double(video.count) / 1024)
            XCTAssertEqual(self.storage(host, "compressed"), "80|48|mp4|6|true|true")
            XCTAssertTrue(self.storage(host, "badVideo")?.hasPrefix("getVideoInfo:fail") == true)
        }
    }

    func testLocalFileSelectionRestrictsProviderScopeAndContactDisclosure() async throws {
        typealias Request = MiniProgramDocumentRequest
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        let files = MiniProgramFileSystem(rootDirectory: root.appendingPathComponent("actor"))
        defer { try? FileManager.default.removeItem(at: root) }
        let a = root.appendingPathComponent("A.txt")
        let b = root.appendingPathComponent("B.TXT")
        try Data("fixture".utf8).write(to: a)
        try Data("another".utf8).write(to: b)
        let alias = root.appendingPathComponent("link.txt")
        try FileManager.default.createSymbolicLink(at: alias, withDestinationURL: a)
        let request = try XCTUnwrap(Request(["type": "file", "count": 2, "extension": [".txt"]]))
        for input in [["count": 0], ["count": 101], ["type": "contacts"], ["extension": []], ["extension": ["../"]]]
            as [[String: Any]]
        {
            XCTAssertNil(Request(input))
        }
        for selection in [[a, b, a], [a, a], [alias], [root], [root.appendingPathComponent("bad.bin")]] {
            XCTAssertThrowsError(try request.read(selection))
        }
        let photo = try XCTUnwrap(Request(["type": "image", "count": 1]))
        XCTAssertThrowsError(try photo.read([a]))
        let selected = try request.read([b, a])
        let result = try request.publish(selected, to: files)
        XCTAssertEqual(result.count, 2)
        XCTAssertEqual(result.first?["name"] as? String, "B.TXT")
        for row in result {
            let path = try XCTUnwrap(row["path"] as? String)
            XCTAssertTrue(path.hasPrefix("wxfile://tmp_"))
            XCTAssertEqual(row["size"] as? Int, 7)
            XCTAssertFalse(String(describing: row).contains(root.path))
        }
        XCTAssertNil(MiniProgramContactSelection(name: "Example", number: ""))
        XCTAssertNil(MiniProgramContactSelection(name: "A\nB", number: "123"))
        let contact = try XCTUnwrap(MiniProgramContactSelection(name: "Test", number: "000 0000"))
        XCTAssertEqual(contact.values["phoneNumberList"] as? [String], ["000 0000"])
        XCTAssertEqual(contact.values.count, 3)
    }

    func testPublicLibDrawImageUsesDecodedSourceAndReportsBadBytes() async throws {
        try await runService(
            """
              const canvas=wx.createOffscreenCanvas({type:'2d',width:4,height:3});
              const g=canvas.getContext('2d');g.fillStyle='#22bb88';g.fillRect(0,0,4,3);
              const src=canvas.toDataURL('image/png');g.clearRect(0,0,4,3);
              const image=canvas.createImage();
              image.onload=function(){try{g.drawImage(image,0,0);
                put('pixel',[image.width,image.height,...g.getImageData(0,0,1,1).data].join(','))
              }catch(e){put('pixel',String(e))}};
              image.onerror=function(e){put('pixel','decode-error')};
              image.src=src;
              const bad=canvas.createImage();
              bad.onerror=function(){put('invalid','yes')};bad.onload=function(){put('invalid','no')};
              bad.src='data:image/png;base64,AA==';
            """, expected: ["pixel": "4,3,34,187,136,255", "invalid": "yes"])
    }

    func testDualImageResizeAndMixedPreviewContract() async throws {
        XCTAssertNil(MiniProgramImageCodec.Compression(["compressedWidth": -1]))
        XCTAssertNil(MiniProgramImageCodec.Compression(["quality": 130]))
        XCTAssertNil(MiniProgramImageCodec.mime(Data("bad".utf8)))
        try await withDual(
            app: """
                App({});
                __wxRoute="pages/index/index";__wxRouteBegin=true;
                Page({onLoad:function(){try{
                  const c=wx.createOffscreenCanvas({type:'2d',width:64,height:32}),g=c.getContext('2d');
                  g.fillStyle='#ff0033';g.fillRect(0,0,64,32);
                  const src=wx.env.USER_DATA_PATH+'/resize.png', fail=r=>wx.setStorageSync('imgFail',r.errMsg);
                  wx.getFileSystemManager().writeFileSync(src,c.toDataURL('image/png').split(',')[1],'base64');
                  wx.compressImage({src,quality:83,compressedWidth:40,fail,success:out=>{
                    wx.getImageInfo({src:out.tempFilePath,fail,success:r=>{
                      wx.setStorageSync('sized',[r.width,r.height,r.type].join('|'));
                      wx.previewMedia({sources:[{url:src,type:'image'},{url:'wxfile://usr/example.mp4',type:'video'}],current:1,
                        complete:m=>wx.setStorageSync('preview',m.errMsg)});
                    }})
                  }})
                }catch(e){wx.setStorageSync('imgFail',String(e))}}});
                """
        ) { host in
            try await self.waitFor { self.storage(host, "preview") != nil || self.storage(host, "imgFail") != nil }
            XCTAssertNil(self.storage(host, "imgFail"))
            XCTAssertEqual(self.storage(host, "sized"), "40|20|jpeg")
            XCTAssertEqual(self.storage(host, "preview"), "previewMedia:ok")
            let picker = try XCTUnwrap(host.state.imagePreview)
            XCTAssertEqual(picker.currentIndex, 1)
            XCTAssertEqual(picker.videoIndices, [1])
        }
    }

    func testLazyPreloadDoesNotRunUnrelatedOrderModulesInMixedPackage() async throws {
        let route = "pages/index/index"
        let config: [String: Any] = [
            "isLazyLoad": true, "entryPagePath": route + ".html",
            "subPackages": [["root": "shared/", "pages": ["item"]], ["root": "classic/", "pages": ["item"]]],
            "preloadRule": [route: ["network": "all", "packages": ["shared", "classic"]]],
        ]
        let files = [
            "/common.app.js": """
                var __wxAppCode__ = __wxAppCode__ || {};
                __wxAppCode__['\(route).json'] = {usingComponents:{}};
                var __LAZY_CODE_LOADING_CHUNK_MAP__ = {'\(route)':'chunk_1'};
                """,
            "/appservice.app.js": "App({});",
            "/chunk_1.appservice.js": "__wxRoute='\(route)'; __wxRouteBegin=true; Page({});",
            "/shared/common.app.js": "var sharedReady = true;",
            "/shared/appservice.app.js": "if(sharedReady) wx.setStorageSync('shared','lazy');",
            "/shared/app-service.js": "wx.setStorageSync('shared','eager'); require('pages/order/qrcode.js');",
            "/shared/chunk_62.appservice.js": "wx.setStorageSync('order','unexpected');",
            "/classic/common.app.js": "throw new Error('incomplete split entry');",
            "/classic/app-service.js": "wx.setStorageSync('classic','ready');",
        ]
        try await withDual(
            app: "throw new Error('wrong main entry')", config: config, files: files, network: "wifi",
            phoneView: true, bridge: { _, event, raw in
                guard event == "loadSubPackage",
                      let obj = try? JSONSerialization.jsonObject(with: Data(raw.utf8)) as? [String: Any],
                      let root = obj["moduleName"] as? String
                else { return .init(ok: false, resultJSON: "{}") }
                return .init(ok: true, resultJSON: Self.json([
                    "errMsg": "loadSubPackage:ok", "moduleName": root,
                    "serviceScripts": ["." + root + "app-service.js"],
                ]))
            }
        ) { host in
            try await waitFor { self.storage(host, "classic") == "ready" }
            XCTAssertEqual(self.storage(host, "shared"), "lazy")
            XCTAssertNil(self.storage(host, "order"))
            XCTAssertFalse(host.state.diagnosticLogs.contains { $0.contains("qrcode.js") })
        }
    }

    func testSubpackageNeedsAnExecutedEntryNotJustBridgeSuccess() async throws {
        let config: [String: Any] = [
            "subPackages": [
                ["root": "broken/", "pages": ["item"]],
                ["root": "missing/", "pages": ["item"]], ["root": "valid/", "pages": ["item"]],
            ]
        ]
        let counter = Count()
        try await withDual(
            app: "App({})", config: config,
            files: [
                "/broken/app-service.js": "throw new Error('fixture');",
                "/valid/app-service.js":
                    "wx.setStorageSync('registered',String(Number(wx.getStorageSync('registered')||0)+1));",
            ],
            bridge: { _, event, raw in
                guard event == "loadSubPackage",
                    let obj = try? JSONSerialization.jsonObject(with: Data(raw.utf8)) as? [String: Any],
                    let root = obj["moduleName"] as? String
                else { return .init(ok: false, resultJSON: "{}") }
                counter.increment()
                return .init(
                    ok: true,
                    resultJSON: Self.json([
                        "moduleName": root, "errMsg": "loadSubPackage:ok",
                        "serviceScripts": ["." + root + "app-service.js"],
                    ]))
            }
        ) { host in
            try await waitFor { host.state.webContentReady }
            let first = try XCTUnwrap(host.currentPage)
            for path in ["/broken/item", "/missing/item", "/broken/item"] {
                let result = await host.navigateTo(url: path)
                XCTAssertFalse(result, path)
                XCTAssertTrue(host.currentPage === first)
                XCTAssertTrue(host.state.webContentReady)
            }
            let valid = await host.navigateTo(url: "/valid/item")
            XCTAssertTrue(valid)
            XCTAssertEqual(self.storage(host, "registered"), "1")
            XCTAssertTrue(host.navigateBack())
            XCTAssertEqual(counter.value, 3)
            XCTAssertTrue(host.currentPage === first)
        }
    }

    func testMediaCallbackSpellingUsesWebviewReceivers() async throws {
        let view = WKWebView(frame: CGRect(x: 0, y: 0, width: 360, height: 220))
        view.loadHTMLString("<html><body></body></html>", baseURL: nil)
        for _ in 0..<100 where view.isLoading { try await Task.sleep(for: .milliseconds(20)) }
        _ = try await view.evaluateJavaScript(
            """
              window.events={};
              window.WeixinJSBridge={subscribeHandler:function(event,p,id){window.events[event]=p}};
              true
            """)
        let ordinary = await MiniProgramPageMedia.run(
            webView: view, pageId: 9, event: "insertVideoPlayer", params: ["videoPlayerId": 7], data: nil)
        let live = await MiniProgramPageMedia.run(
            webView: view, pageId: 9, event: "insertLivePlayer", params: ["livePlayerId": 8], data: nil)
        XCTAssertTrue(ordinary && live)
        let received = try await view.evaluateJavaScript(
            """
              const items=document.querySelectorAll('video');
              for(let e of ['seeked','ended','webkitbeginfullscreen'])items[0].dispatchEvent(new Event(e));
              for(let e of ['play','playing','pause'])items[1].dispatchEvent(new Event(e));
              [events.onVideoSeekCompelete.videoPlayerId,JSON.parse(events.onVideoEnded.data).viewId,
               events.onVideoFullScreenChange.fullScreen,events.onLivePlayerPlay.livePlayerId,
               events.onLivePlayerEvent.errCode,events.onLivePlayerPause.viewId].join(',')
            """)
        XCTAssertEqual(received as? String, "7,7,true,8,2004,8")
    }

    func testHLSRejectsForeignOrEncryptedChildReferences() async throws {
        var metadata = MiniProgramMetadata(appId: "wx_unit")
        metadata.downloadDomains = ["media.invalid", "other.invalid"]
        let policy = MiniProgramNetworkPolicy(metadata)
        let url = try XCTUnwrap(URL(string: "https://media.invalid/live/index.m3u8"))
        let prefix = "#EXTM3U\n#EXT-X-MAP:URI=\"init.mp4\"\n#EXTINF:4,\n"
        for invalid in [
            "https://other.invalid/video.m4s", "https://unregistered.invalid/a", "file:///tmp/x",
            "http://media.invalid/a", "//another.invalid/a", "#EXT-X-KEY:METHOD=AES-128\nchunk.m4s",
            "#EXT-X-BYTERANGE:1@2\nchunk.m4s", "#EXT-X-DISCONTINUITY\nchunk.m4s",
        ] {
            XCTAssertThrowsError(try MiniProgramHLS.parse(Data((prefix + invalid).utf8), url: url, policy: policy))
        }
        let plan = try MiniProgramHLS.parse(Data((prefix + "video.m4s").utf8), url: url, policy: policy)
        guard case .media(let media) = plan else { return XCTFail("missing media playlist") }
        XCTAssertFalse(media.ended)
        XCTAssertEqual(media.segments.first?.absoluteString, "https://media.invalid/live/video.m4s")
        do {
            _ = try await MiniProgramHLS.open(url, policy: policy) { _ in
                (Data((prefix + "video.m4s").utf8), URL(string: "https://other.invalid/redirect")!)
            }
            XCTFail("different origin after redirect")
        } catch MiniProgramHLS.Failure.origin {}
    }

    func testFragmentedHLSInitialAppendAndOrderedSegmentsOffline() async throws {
        let capture = Segments()
        _ = try await silentVideo(segments: capture)
        let chunks = capture.all
        guard chunks.count == 3 else { return XCTFail("expected one map and two real fragments, got \(chunks.count)") }
        var metadata = MiniProgramMetadata(appId: "wx_unit")
        metadata.downloadDomains = ["media.invalid"]
        let master = "#EXTM3U\n#EXT-X-STREAM-INF:BANDWIDTH=512000\nmedia.m3u8\n"
        let manifest =
            "#EXTM3U\n#EXT-X-MEDIA-SEQUENCE:5\n#EXT-X-MAP:URI=\"init.mp4\"\n#EXTINF:0.5,\na.m4s\n#EXTINF:0.5,\nb.m4s\n#EXT-X-ENDLIST\n"
        let contents = [
            "index.m3u8": Data(master.utf8), "media.m3u8": Data(manifest.utf8),
            "init.mp4": chunks[0], "a.m4s": chunks[1], "b.m4s": chunks[2],
        ]
        let url = try XCTUnwrap(URL(string: "https://media.invalid/index.m3u8"))
        let stream = try await MiniProgramHLS.open(url, policy: MiniProgramNetworkPolicy(metadata)) { url in
            guard let bytes = contents[url.lastPathComponent] else { throw MiniProgramHLS.Failure.invalid }
            return (bytes, url)
        }
        XCTAssertTrue(stream.mime.hasPrefix("video/mp4; codecs=\"avc1."))
        let initial = stream.takeInitial()
        XCTAssertEqual(initial, chunks[0] + chunks[1])
        try await withDual(app: "App({})") { host in
            try await waitFor { host.state.webContentReady }
            let page = try XCTUnwrap(host.currentPage)
            let view = page.webView
            page.mediaStreams["live:12"] = stream
            let installed = await MiniProgramPageMedia.run(
                webView: view, pageId: page.webviewId, event: "insertLivePlayer",
                params: ["livePlayerId": 12, "playUrl": url.absoluteString, "muteAudio": true], data: initial,
                stream: stream)
            guard installed else { return XCTFail("H.264 initial media fragment was not accepted by WKWebView") }
            let header = try await view.evaluateJavaScript(
                "!!document.querySelector('video')?.srcObject || !!document.querySelector('video')?.src.startsWith('blob:')"
            )
            XCTAssertEqual(header as? Bool, true)
            let started = await MiniProgramPageMedia.run(
                webView: view, pageId: page.webviewId, event: "operateLivePlayer",
                params: ["livePlayerId": 12, "type": "play"], data: nil)
            XCTAssertTrue(started, "muted local fixture should enter playback")
            try await waitFor { page.mediaStreams["live:12"] == nil }
            let final = try await view.evaluateJavaScript(
                "(()=>{const b=document.querySelector('video').buffered; return b.length ? b.end(b.length-1) : 0})()")
            XCTAssertGreaterThan(final as? Double ?? 0, 0.9)
            guard case .end = try await stream.next() else { return XCTFail("missing ENDLIST") }
            let removed = await MiniProgramPageMedia.run(
                webView: view, pageId: page.webviewId, event: "removeLivePlayer", params: ["livePlayerId": 12],
                data: nil)
            XCTAssertTrue(removed)
        }
    }

    func testOfficialAudioStateAliasesAndDeniedDeviceOperations() async throws {
        try await withDual(
            app: """
                App({});
                __wxRoute="pages/index/index";__wxRouteBegin=true;
                Page({onLoad:function(){
                  function mark(k){return r=>wx.setStorageSync(k,r.errMsg)}
                  wx.stopRecord({complete:mark('legacy')});
                  wx.startLocalServiceDiscovery({serviceType:'_demo._tcp.',complete:mark('local')});
                  wx.stopLocalServiceDiscovery({complete:mark('localStop')});
                  try {
                    const instance=wx.createInnerAudioContext();
                    instance.volume=0.25;instance.loop=true;
                    setTimeout(()=>{wx.setStorageSync('audio',[instance.volume,instance.loop,instance.paused].join('-'));instance.destroy()},200)
                  } catch(e){wx.setStorageSync('audio',String(e))}
                }})
                """
        ) { host in
            try await waitFor { self.storage(host, "audio") != nil && self.storage(host, "localStop") != nil }
            XCTAssertTrue(self.storage(host, "legacy")?.hasPrefix("stopRecord:fail") == true)
            XCTAssertTrue(self.storage(host, "local")?.hasPrefix("startLocalServiceDiscovery:fail") == true)
            XCTAssertEqual(self.storage(host, "localStop"), "stopLocalServiceDiscovery:ok")
            XCTAssertNil(host.state.hostConsent)
            XCTAssertEqual(self.storage(host, "audio"), "0.25-true-true")
        }
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        let files = MiniProgramFileSystem(rootDirectory: root)
        let manager = MiniProgramAudioManager(
            sessionId: "test", fileSystem: files, assetLoader: { _, _ in nil }, onServiceEvent: { _, _ in })
        defer {
            manager.teardown()
            try? FileManager.default.removeItem(at: root)
        }
        XCTAssertEqual(manager.getBackgroundAudioState()["downloadPercent"] as? Int, 0)
        for name in ["setTingAudioState", "setBackgroundAudioState"] {
            let result = await manager.background(name, params: ["src": "wxfile://usr/missing"])
            XCTAssertTrue((result["errMsg"] as? String)?.hasPrefix(name + ":fail") == true)
        }
        let invalid = manager.operateRecorder(params: ["operationType": "start", "audioSource": "unknown"])
        XCTAssertTrue((invalid["errMsg"] as? String)?.contains(":fail") == true)
        XCTAssertFalse(MiniProgramHardwareBridge.declaredService("_demo._tcp."))
    }

    func testPublicLibTransportConstructorsAndSingleCloseWithoutNetwork() async throws {
        try await withDual(
            app: """
                App({});
                __wxRoute="pages/index/index";__wxRouteBegin=true;
                Page({onLoad:function(){
                  function probe(protocolName){
                    try{
                      const socket=wx['create'+protocolName+'Socket']();
                      socket.onError(e=>wx.setStorageSync(protocolName+'err',String(e.errMsg)));
                      socket.onClose(()=>wx.setStorageSync(protocolName,String(1+Number(wx.getStorageSync(protocolName)||0))));
                      socket.close();
                    }catch(e){wx.setStorageSync(protocolName,String(e))}
                  }
                  probe("TCP");probe("UDP")
                }})
                """, transportFixture: true
        ) { host in
            try await waitFor { self.storage(host, "TCP") != nil && self.storage(host, "UDP") != nil }
            XCTAssertEqual(
                self.storage(host, "TCP"), "1",
                self.storage(host, "TCPerr") ?? host.state.diagnosticLogs.suffix(2).joined())
            XCTAssertEqual(self.storage(host, "UDP"), "1", self.storage(host, "UDPerr") ?? "-")
        }
    }

    func testLeaveConfirmationIsPageScopedAndCannotBeAcceptedByScript() async throws {
        try await withDual(
            app: """
                App({});
                __wxRoute="pages/index/index";__wxRouteBegin=true;
                Page({onLoad:function(){
                  wx.enableAlertBeforeUnload({message:'fixture unsaved',complete:r=>wx.setStorageSync("leave",r.errMsg)})
                }});
                """
        ) { host in
            try await waitFor { host.state.webContentReady && self.storage(host, "leave") != nil }
            XCTAssertEqual(self.storage(host, "leave"), "enableAlertBeforeUnload:ok")
            let first = try XCTUnwrap(host.currentPage)
            XCTAssertEqual(first.unloadConfirmation, "fixture unsaved")
            let denying = Task { await host.confirmHostLeave() }
            try await waitFor { host.state.hostConsent != nil }
            let prompt = try XCTUnwrap(host.state.hostConsent)
            XCTAssertTrue(prompt.message.contains("fixture unsaved"))
            host.permissions.resolve(id: prompt.id, allowed: false)
            let denied = await denying.value
            XCTAssertFalse(denied)
            XCTAssertTrue(host.currentPage === first)
            let pushed = await host.navigateTo(url: "/pages/detail/index")
            XCTAssertTrue(pushed)
            XCTAssertNil(host.currentPage?.unloadConfirmation)
            let free = await host.confirmHostLeave()
            XCTAssertTrue(free)
            XCTAssertTrue(host.navigateBack())
            let accepting = Task { await host.confirmHostLeave() }
            try await waitFor { host.state.hostConsent != nil }
            let second = try XCTUnwrap(host.state.hostConsent)
            host.permissions.resolve(id: prompt.id, allowed: true)
            XCTAssertEqual(host.state.hostConsent?.id, second.id)
            host.permissions.resolve(id: second.id, allowed: true)
            let accepted = await accepting.value
            XCTAssertTrue(accepted)
        }
    }

    func testPresentationOwnershipAndUpdatesSurviveRepeatedTitles() async throws {
        try await withDual(app: "App({})") { host in
            try await waitFor { host.state.webContentReady }
            let page = try XCTUnwrap(host.currentPage)
            let view = page.webView
            _ = try await view.evaluateJavaScript(
                """
                  window.results=[];
                  WeixinJSBridge.invoke('showModal',{id:21,title:'initial',editable:true,content:'original'},r=>results.push(r));
                  true
                """)
            try await waitFor { host.state.modalAlert != nil }
            let modal = try XCTUnwrap(host.state.modalAlert)
            host.state.modalInputText = "typed by user"
            _ = try await view.evaluateJavaScript(
                """
                  WeixinJSBridge.invoke('updateModal',{id:22,title:'wrong'},r=>results.push(r));
                  WeixinJSBridge.invoke('updateModal',{id:21,title:'updated'},r=>results.push(r));
                  true
                """)
            try await waitFor { host.state.modalAlert?.title == "updated" }
            XCTAssertEqual(host.state.modalInputText, "typed by user")
            let updates = try await view.callAsyncJavaScript(
                """
                for(let i=0;i<100&&results.length<2;i++) await new Promise(f=>setTimeout(f,10));
                return results.map(r=>r.errMsg).sort()
                """, arguments: [:], in: nil, contentWorld: .page)
            XCTAssertEqual(updates as? [String], ["updateModal:fail inactive modal", "updateModal:ok"])
            host.resolveModal(callbackId: modal.callbackId, confirm: false, content: host.state.modalInputText)
            host.resolveModal(callbackId: modal.callbackId, confirm: true, content: "stale")
            let replies = try await view.evaluateJavaScript("window.results")
            let rows = try XCTUnwrap(replies as? [[String: Any]])
            XCTAssertEqual(rows.count, 3)
            XCTAssertEqual(rows.last?["cancel"] as? Bool, true)
            XCTAssertNil(rows.last?["content"])
            XCTAssertTrue(host.state.modalInputText.isEmpty)
            _ = try await view.evaluateJavaScript(
                """
                    WeixinJSBridge.invoke('showActionSheet',{id:23,itemList:['a','b']},r=>results.push(r));
                    true
                """)
            try await waitFor { host.state.actionSheet != nil }
            let sheet = try XCTUnwrap(host.state.actionSheet)
            _ = try await view.evaluateJavaScript(
                """
                    WeixinJSBridge.invoke('updateActionSheet',{id:23,itemList:['c','d']},r=>results.push(r));
                    true
                """)
            try await waitFor { host.state.actionSheet?.items.first == "c" }
            let updated = try await view.callAsyncJavaScript(
                """
                for(let i=0;i<100&&results.length<4;i++) await new Promise(f=>setTimeout(f,10));
                return results[3]?.errMsg
                """, arguments: [:], in: nil, contentWorld: .page)
            XCTAssertEqual(updated as? String, "updateActionSheet:ok")
            host.resolveActionSheet(callbackId: sheet.callbackId, tapIndex: 42)
            let result = try await view.evaluateJavaScript("results[results.length-1].errMsg")
            XCTAssertEqual(result as? String, "showActionSheet:fail cancel")
            _ = try await view.evaluateJavaScript(
                """
                  WeixinJSBridge.invoke('showToast',{id:1,title:'same',duration:50},()=>{});
                  WeixinJSBridge.invoke('showToast',{id:2,title:'same',icon:'loading',duration:100000000,mask:true},()=>{});
                  true
                """)
            try await waitFor { host.state.toastMask }
            try await Task.sleep(for: .milliseconds(130))
            XCTAssertEqual(host.state.toastText, "same")
            _ = try await view.evaluateJavaScript(
                """
                  WeixinJSBridge.invoke('updateToast',{id:2,title:'new'},()=>{});
                  true
                """)
            try await waitFor { host.state.toastText == "new" }
            _ = try await view.evaluateJavaScript("WeixinJSBridge.invoke('hideToast',{},()=>{});true")
            try await waitFor { host.state.toastText == nil && !host.state.toastMask }
        }
    }

    func testProgressiveVideoLocalBlobLoadsMetadataAndResets() async throws {
        let bytes = try await silentVideo()
        try await withDual(app: "App({})") { host in
            try await waitFor { host.state.webContentReady }
            let page = try XCTUnwrap(host.currentPage)
            let view = page.webView
            let installed = await MiniProgramPageMedia.run(
                webView: view, pageId: page.webviewId, event: "insertVideoPlayer",
                params: ["videoPlayerId": 3, "filePath": "wxfile://usr/video.mp4", "muted": true], data: bytes)
            XCTAssertTrue(installed)
            let result = try await view.callAsyncJavaScript(
                """
                const v=document.querySelector('video');
                for(let n=0;n<150&&!v.videoWidth&&!v.error;n++) await new Promise(f=>setTimeout(f,20));
                return [v.videoWidth,v.videoHeight,v.error?.code||0]
                """, arguments: [:], in: nil, contentWorld: .page)
            XCTAssertEqual(result as? [Int], [160, 96, 0])
            let cleared = await MiniProgramPageMedia.run(
                webView: view, pageId: page.webviewId, event: "updateVideoPlayer",
                params: ["videoPlayerId": 3, "filePath": ""], data: nil)
            XCTAssertTrue(cleared)
            let noSrc = try await view.evaluateJavaScript(
                "!document.querySelector('video').srcObject && !document.querySelector('video').src")
            XCTAssertEqual(noSrc as? Bool, true)
        }
    }

    func testFailedWorkerBootReleasesCapacityAndConsoleErrorsAreNotFatal() async throws {
        let errors = expectation(description: "both unavailable entries reported once")
        errors.expectedFulfillmentCount = 2
        errors.assertForOverFulfill = true
        let working = expectation(description: "active worker still runs")
        let manager = MiniProgramWorkerManager(
            readPackageTextSync: { path in
                switch path {
                case "/broken.js": return "throw new Error('fixture');"
                case "/working.js": return "console.error('ordinary log');WeixinWorker.postMsgToAppService('alive');"
                default: return nil
                }
            }, readLibTextSync: { _ in nil },
            onWorkerToService: { _, message in
                if message.contains("workerUncaughtError") { errors.fulfill() }
                if message == "alive" { working.fulfill() }
            })
        defer { manager.teardown() }
        XCTAssertGreaterThan(manager.createWorker(scriptPath: "missing.js", wxConfigJSON: "{}"), 0)
        XCTAssertGreaterThan(manager.createWorker(scriptPath: "broken.js", wxConfigJSON: "{}"), 0)
        await fulfillment(of: [errors], timeout: 3)
        XCTAssertGreaterThan(manager.createWorker(scriptPath: "working.js", wxConfigJSON: "{}"), 0)
        await fulfillment(of: [working], timeout: 3)
    }

    func testServiceCanvasLinkedToWKComponentPublishesAndDisposesPixels() async throws {
        try await withDual(app: "App({})") { host in
            try await waitFor { host.state.webContentReady }
            let page = try XCTUnwrap(host.currentPage)
            @MainActor func invoke(_ name: String, transparent: Bool = true) async throws -> String {
                let response = try await page.webView.callAsyncJavaScript(
                    """
                    return await new Promise(resolve=>WeixinJSBridge.invoke(name,{
                      canvasId:407,position:{left:0,top:0,width:120,height:80},data:{canvasNumber:407},
                      transparentBackground:transparent,magicBrush:true
                    },result=>resolve(result.errMsg)))
                    """, arguments: ["name": name, "transparent": transparent], in: nil, contentWorld: .page)
                return try XCTUnwrap(response as? String)
            }
            let linkedGL = try await invoke("insertWebGLCanvas", transparent: false)
            XCTAssertEqual(linkedGL, "insertWebGLCanvas:ok")
            let glRuntime = try XCTUnwrap(page.canvasRuntime)
            glRuntime.evaluateOnMain(
                """
                (function(){
                  const c=NativeGlobal.findElementById(407);c.width=9;c.height=6;
                  const gl=c.getContext('webgl2',{alpha:false});
                  gl.clearColor(0,1,0,1);gl.clear(gl.COLOR_BUFFER_BIT)
                })()
                """)
            try await waitFor { page.canvasManager.snapshot("407")?.width == 9 }
            XCTAssertEqual(
                page.canvasManager.getImageData(id: "407", x: 4, y: 3, width: 1, height: 1), [0, 255, 0, 255])
            let removedGL = try await invoke("removeWebGLCanvas")
            XCTAssertEqual(removedGL, "removeWebGLCanvas:ok")
            let first = try await invoke("insertWebGLCanvas")
            XCTAssertEqual(first, "insertWebGLCanvas:ok")
            let token = try XCTUnwrap(page.canvasLinks["407"])
            let runtime = try XCTUnwrap(page.canvasRuntime)
            runtime.evaluateOnMain(
                """
                (function(){
                  const c=NativeGlobal.findElementById(407);c.width=4;c.height=3;
                  const g=c.getContext('2d');g.fillStyle='#224466';g.fillRect(0,0,2,1);
                  g.fillStyle='#ff0000';g.fillRect(1,2,1,1)
                })()
                """)
            try await waitFor { page.canvasManager.snapshot("407")?.width == 4 }
            XCTAssertEqual(
                page.canvasManager.getImageData(id: "407", x: 0, y: 0, width: 1, height: 1), [34, 68, 102, 255])
            XCTAssertEqual(
                page.canvasManager.getImageData(id: "407", x: 1, y: 2, width: 1, height: 1), [255, 0, 0, 255])
            let moved = try await invoke("updateWebGLCanvas")
            XCTAssertEqual(moved, "updateWebGLCanvas:ok")
            XCTAssertEqual(page.canvasManager.snapshot("407")?.width, 4)
            XCTAssertEqual(
                page.canvasManager.getImageData(id: "407", x: 1, y: 2, width: 1, height: 1), [255, 0, 0, 255])
            let oldFrame = try XCTUnwrap(page.canvasManager.snapshot("407"))
            let removed = try await invoke("removeWebGLCanvas")
            XCTAssertEqual(removed, "removeWebGLCanvas:ok")
            XCTAssertNil(page.canvasManager.instance("407"))
            let next = try await invoke("insertXWebWebGLCanvas")
            XCTAssertEqual(next, "insertXWebWebGLCanvas:ok")
            XCTAssertNotEqual(page.canvasLinks["407"], token)
            page.presentCanvas("407", token: token, image: oldFrame)
            XCTAssertEqual(page.canvasManager.snapshot("407")?.width, 120)
            let final = try await invoke("removeXWebWebGLCanvas")
            XCTAssertEqual(final, "removeXWebWebGLCanvas:ok")
            XCTAssertTrue(page.canvasLinks.isEmpty)
        }
    }

    func testPublicLibAdvancedCanvasPathsTextAndCompositing() async throws {
        try await runService(
            """
            const c=wx.createOffscreenCanvas({type:'2d',width:96,height:48}),g=c.getContext('2d');
            function pixel(x,y){return Array.from(g.getImageData(x,y,1,1).data).join(',')}
            const a=c.createPath2D(),b=c.createPath2D();
            a.ellipse(8,8,7,4,0,0,Math.PI*2);
            b.addPath(a,{e:16,f:0});
            g.fillStyle='#ff0000';g.fill(b);put('ellipse',pixel(24,8));put('empty',pixel(8,8));
            g.beginPath();g.save();g.translate(36,1);g.rect(0,0,10,10);g.restore();
            g.fillStyle='#00ffff';g.fill();put('matrix',pixel(38,5));
            g.save();g.globalCompositeOperation='destination-out';g.fillRect(38,4,5,5);g.restore();
            put('erased',pixel(38,5));put('kept',pixel(37,5));
            const mask=c.createPath2D();mask.rect(50,0,15,15);mask.rect(54,4,5,5);
            g.save();g.clip(mask,'evenodd');g.fillStyle='#22ab88';g.fillRect(45,0,30,20);g.restore();
            put('hole',pixel(55,6));put('ring',pixel(51,3));
            const grad=g.createLinearGradient(0,0,20,0);grad.addColorStop(0,'red');grad.addColorStop(1,'blue');
            g.lineWidth=2;g.strokeStyle=grad;g.beginPath();g.moveTo(0,17);g.arcTo(20,17,20,22,2);g.stroke();
            let d=g.getImageData(1,17,16,1).data;put('line',d[0]>d[2]&&d[62]>d[60]);
            const t=wx.createOffscreenCanvas({type:'2d',width:2,height:2}),p=t.getContext('2d');
            p.fillStyle='lime';p.fillRect(0,0,2,2);g.fillStyle=g.createPattern(t,'repeat-x');g.fillRect(70,0,24,5);
            put('pattern',pixel(74,1));put('limited',pixel(74,3));
            g.font='bold 18px sans-serif';g.strokeStyle='#ffffff';g.textAlign='center';g.textBaseline='middle';
            g.strokeText('Test',24,34,30);g.fillStyle=grad;g.fillText('2D',66,34);
            function ink(x){return g.getImageData(x,23,40,22).data.some((v,i)=>i%4===3&&v>0)}
            put('glyphs',ink(3)&&ink(46));
            """,
            expected: [
                "ellipse": "255,0,0,255", "empty": "0,0,0,0", "matrix": "0,255,255,255", "erased": "0,0,0,0",
                "kept": "0,255,255,255", "hole": "0,0,0,0", "ring": "34,171,136,255", "line": "true",
                "pattern": "0,255,0,255", "limited": "0,0,0,0", "glyphs": "true",
            ])
    }

    func testPublicLibLegacyCanvasActionsAndFailedBatchRollback() async throws {
        try await withDual(
            app: """
                App({});
                __wxRoute="pages/index/index";__wxRouteBegin=true;
                Page({onLoad:function(){try {
                  const g=wx.createCanvasContext("legacy");
                  g.setFillStyle('#224466');g.fillRect(0,0,4,3);
                  g.setStrokeStyle('#ff0000');g.setLineWidth(2);g.beginPath();g.moveTo(0,5);g.lineTo(9,5);g.stroke();
                  g.save();g.setGlobalAlpha(0.5);g.setFillStyle('#00ff00');g.fillRect(6,0,3,3);g.restore();
                  wx.setStorageSync('actions',JSON.stringify(g.getActions()));
                  const c=wx.createOffscreenCanvas({type:'2d',width:8,height:6});
                  const ctx=c.getContext('2d');ctx.fillStyle='#224466';ctx.fillRect(0,0,8,6);
                  const fail=e=>wx.setStorageSync('export',e.errMsg);
                  wx.canvasToTempFilePath({canvas:c,fileType:'png',destWidth:16,destHeight:12,fail,
                    success:r=>wx.getImageInfo({src:r.tempFilePath,fail,success:t=>wx.setStorageSync('export',[t.width,t.height].join('x'))})})
                }catch(e){wx.setStorageSync('error',String(e))}}});
                """
        ) { host in
            try await self.waitFor { self.storage(host, "export") != nil || self.storage(host, "error") != nil }
            XCTAssertNil(self.storage(host, "error"))
            let actions = try XCTUnwrap(self.storage(host, "actions"))
            XCTAssertEqual(self.storage(host, "export"), "16x12")
            let page = try XCTUnwrap(host.currentPage)
            @MainActor func send(_ event: String, _ commands: String = "[]") async throws -> String? {
                try await page.webView.callAsyncJavaScript(
                    """
                    return await new Promise(resolve=>WeixinJSBridge.invoke(event,
                      {canvasId:718,position:{width:10,height:8},actions:JSON.parse(commands)},
                      result=>resolve(result.errMsg)))
                    """, arguments: ["event": event, "commands": commands], in: nil, contentWorld: .page) as? String
            }
            let start = try await send("insertCanvas")
            XCTAssertEqual(start, "insertCanvas:ok")
            let drawn = try await send("drawCanvas", actions)
            XCTAssertEqual(drawn, "drawCanvas:ok", actions)
            let manager = page.canvasManager
            XCTAssertEqual(manager.getImageData(id: "718", x: 1, y: 1, width: 1, height: 1), [34, 68, 102, 255])
            XCTAssertEqual(manager.getImageData(id: "718", x: 2, y: 5, width: 1, height: 1), [255, 0, 0, 255])
            XCTAssertEqual(manager.getImageData(id: "718", x: 7, y: 1, width: 1, height: 1), [0, 255, 0, 127])
            let bad = try await send("drawCanvas", #"[{"method":"clearRect","data":[0,0,10,8]},{"method":"bogus"}]"#)
            XCTAssertEqual(bad?.hasPrefix("drawCanvas:fail"), true)
            XCTAssertEqual(manager.getImageData(id: "718", x: 1, y: 1, width: 1, height: 1), [34, 68, 102, 255])
            let end = try await send("removeCanvas")
            XCTAssertEqual(end, "removeCanvas:ok")
            let crop = try XCTUnwrap(
                MiniProgramCanvasManager.legacyCommands([
                    ["method": "drawImage", "data": ["tile", 1, 2, 3, 4, 5, 6, 7, 8]]
                ]))
            XCTAssertEqual(
                (crop[0]["data"] as? [Any])?.dropFirst().compactMap { $0 as? Int }, [5, 6, 7, 8, 1, 2, 3, 4])
            XCTAssertNil(
                MiniProgramCanvasManager.legacyCommands([["method": "fillPath", "data": [["method": "drawImage"]]]]))
        }
    }

    func testPublicLibiOSTextWidthsUseTheRenderedFont() async throws {
        try await runService(
            """
            const g=wx.createCanvasContext('measure');g.setFontSize(20);
            const c=wx.createOffscreenCanvas({type:'2d',width:3,height:2}),ctx=c.getContext('2d');
            ctx.font='20px sans-serif';
            const legacy=g.measureText('Wi微信').width,offscreen=ctx.measureText('Wi微信').width;
            put('legacy',legacy>0&&Math.abs(offscreen-legacy)<0.1);
            put('proportional',ctx.measureText('WWW').width>ctx.measureText('iii').width);
            """, expected: ["legacy": "true", "proportional": "true"])
    }

    func testPublicLibBufferURLsAreReadableReadOnlyAndRevocable() async throws {
        try await withDual(
            app: """
                App({onLaunch:function(){try {
                  const fs=wx.getFileSystemManager(),b=new Uint8Array([0,15,128,255]);
                  const url=wx.createBufferURL(b.buffer);
                  b[0]=14;
                  const result=[Array.from(new Uint8Array(fs.readFileSync(url))).join(',')];
                  try{fs.writeFileSync(url,'blocked');result.push('wrote')}catch(e){result.push('readonly')}
                  result.push(wx.revokeBufferURL(url));
                  try{fs.readFileSync(url);result.push('leak')}catch(e){result.push('revoked')}
                  wx.setStorageSync('result',result.join('|'));
                }catch(e){wx.setStorageSync('result',String(e))}}});
                """
        ) { host in
            try await self.waitFor { self.storage(host, "result") != nil }
            XCTAssertEqual(self.storage(host, "result"), "0,15,128,255|readonly|true|revoked")
        }
        try await runService(
            """
            const b=new Uint8Array([0,255,127]).buffer,key=wx.createBufferURL(b);
            put('cap',typeof key==='string'&&key.length>0&&wx.revokeBufferURL(key));
            """, expected: ["cap": "true"])
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        let fs = MiniProgramFileSystem(rootDirectory: root)
        let other = MiniProgramFileSystem(rootDirectory: root)
        defer {
            fs.closeHandles()
            other.closeHandles()
            try? FileManager.default.removeItem(at: root)
        }
        let text = "微信🙂"
        let data = fs.bufferOperation("encodeArrayBufferSync", ["data": text, "format": "utf-8"])
        let buffers = try XCTUnwrap(data["__nativeBuffers__"] as? [[String: String]])
        let encoded = try XCTUnwrap(buffers.first?["base64"])
        XCTAssertEqual(Data(base64Encoded: encoded), Data(text.utf8))
        let decoded = fs.bufferOperation(
            "decodeArrayBufferSync", ["__nativeBuffers__": [["key": "data", "base64": encoded]]])
        XCTAssertEqual(decoded["result"] as? String, text)
        let temp = fs.bufferOperation("createBufferURL", ["__nativeBuffers__": buffers])
        let key = try XCTUnwrap(temp["bufferURL"] as? String)
        XCTAssertNil(other.resolve(key))
        XCTAssertNil(fs.resolve(key + "/extra"))
        guard case .local(let url, false) = fs.resolve(key) else { return XCTFail("buffer was not read-only") }
        XCTAssertTrue(FileManager.default.fileExists(atPath: url.path))
        XCTAssertNil(fs.openFd(path: key, flag: "r+")["fd"])
        XCTAssertEqual(other.bufferOperation("revokeBufferURL", ["bufferId": key])["result"] as? Int, 1)
        XCTAssertEqual(fs.readFile(path: key, encoding: "utf8")["data"] as? String, text)
        fs.closeHandles()
        XCTAssertNil(fs.resolve(key))
        XCTAssertFalse(FileManager.default.fileExists(atPath: url.path))
    }

    func testOfficialLocationAliasesRespectForegroundAuthorizationAndStop() async throws {
        XCTAssertEqual(Host.requiredScope("enableLocationUpdate", params: ["enable": true]), "scope.userLocation")
        XCTAssertNil(Host.requiredScope("enableLocationUpdate", params: ["enable": false]))
        XCTAssertNil(Host.requiredScope("disableLocationUpdate", params: [:]))
        try await withDual(
            app: """
                App({});
                __wxRoute="pages/index/index";__wxRouteBegin=true;
                Page({onLoad:function(){
                  const mark=k=>r=>wx.setStorageSync(k,r.errMsg);
                  wx.stopLocationUpdate({complete:mark('stop')});
                  wx.startLocationUpdateBackground({complete:mark('background')});
                  wx.startLocationUpdate({type:'gcj02',complete:mark('foreground')})
                }})
                """
        ) { host in
            try await self.waitFor { host.state.hostConsent != nil || self.storage(host, "foreground") != nil }
            let prompt = try XCTUnwrap(host.state.hostConsent)
            host.permissions.resolve(id: prompt.id, allowed: false)
            try await self.waitFor { self.storage(host, "foreground") != nil && self.storage(host, "stop") != nil }
            XCTAssertEqual(self.storage(host, "stop"), "stopLocationUpdate:ok")
            XCTAssertTrue(
                self.storage(host, "background")?.hasPrefix("startLocationUpdateBackground:fail") == true,
                self.storage(host, "background") ?? "no callback")
            XCTAssertTrue(self.storage(host, "foreground")?.hasPrefix("startLocationUpdate:fail") == true)
            XCTAssertEqual(host.state.localScopeOverrides["scope.userLocation"], false)
            XCTAssertNil(host.state.hostConsent)
        }
    }

    func testCodeRecognitionIsLocalFilteredAndReturnsOnlyDecodedData() async throws {
        let message = "local-offline-scan-42"
        let generator = try XCTUnwrap(CIFilter(name: "CIQRCodeGenerator"))
        generator.setValue(Data(message.utf8), forKey: "inputMessage")
        let image = try XCTUnwrap(generator.outputImage).transformed(by: .init(scaleX: 9, y: 9))
        let pixels = try XCTUnwrap(CIContext().createCGImage(image, from: image.extent.insetBy(dx: -40, dy: -40)))
        let png = try XCTUnwrap(NSBitmapImageRep(cgImage: pixels).representation(using: .png, properties: [:]))
        let request = try XCTUnwrap(MiniProgramScanRequest(["scanType": ["qrCode"]]))
        XCTAssertFalse(request.cameraOnly)
        let decoded = try XCTUnwrap(request.decode(png)?.first)
        XCTAssertEqual(decoded.result, message)
        XCTAssertEqual(decoded.scanType, "QR_CODE")
        XCTAssertEqual(decoded.fields["rawData"], Data(message.utf8).base64EncodedString())
        XCTAssertNil(request.decode(Data("invalid".utf8)))
        let other = try XCTUnwrap(
            MiniProgramScanRequest(["onlyFromCamera": true, "scanType": ["barCode", "pdf417", "datamatrix"]]))
        XCTAssertTrue(other.cameraOnly)
        XCTAssertEqual(other.decode(png)?.count, 0)
        XCTAssertNil(MiniProgramScanRequest(["scanType": ["wxCode"]]))
        XCTAssertNil(MiniProgramScanRequest(["scanType": "qrCode"]))
        XCTAssertEqual(Host.requiredScope("scanCode", params: ["onlyFromCamera": true]), "scope.camera")
        XCTAssertNil(Host.requiredScope("scanCode", params: ["onlyFromCamera": false]))
        try await withDual(app: "App({})", assets: ["/qr.png": png]) { host in
            try await self.waitFor { host.state.webContentReady }
            let page = try XCTUnwrap(host.currentPage)
            let value = try await page.webView.callAsyncJavaScript(
                """
                const call=(name,p)=>new Promise(resolve=>WeixinJSBridge.invoke(name,p,resolve));
                const a=await call("detectImageCode",{imageUrl:"/qr.png",scanType:["qrCode"]});
                const b=await call("detectImageCode",{imageUrl:"https://fixture.invalid/qr.png"});
                const c=await call("scanCode",{onlyFromCamera:true,scanType:["wxCode"]});
                return [a.errMsg,a.results?.[0]?.result||"",Boolean(a.results?.[0]?.imageUrl),b.errMsg,c.errMsg].join('|')
                """, arguments: [:], in: nil, contentWorld: .page)
            XCTAssertEqual(
                value as? String,
                "detectImageCode:ok|\(message)|false|detectImageCode:fail invalid local image|scanCode:fail unsupported scan type or inactive page"
            )
            XCTAssertNil(host.state.scanCodeContext)
            XCTAssertNil(host.state.hostConsent)
        }
    }

    func testMissingRewardedVideoEngineDoesNotAbortPageStartup() async throws {
        // Some apps call the factory during startup without checking canIUse.
        try await withDual(app: """
            define("app.js",function(require,module,exports) {
            App({onLaunch: async function() {
              wx.setStorageSync('available',String(wx.canIUse('createRewardedVideoAd')));
              let errors=0, successes=0;
              try {
                const ad=wx.createRewardedVideoAd({adUnitId:'adunit-offline'});
                ad.onError(e=>{ if(e.errMsg.includes('unavailable')) errors++ });
                ad.onLoad(()=>successes++);
                ad.onClose(()=>successes++);
                for (const method of ['load','show']) {
                  await ad[method]().then(()=>successes++,e=>wx.setStorageSync(method,e.errMsg));
                }
                ad.offError();
                await ad.show().catch(()=>{});
                ad.destroy();
                wx.setStorageSync('adResult',errors+':'+successes);
              } catch(e) { wx.setStorageSync('adResult',String(e)); }
            }});
            },{currentFile:'app.js'});
            require("app.js");
            """, phoneView: true) { host in
            try await waitFor { self.storage(host, "adResult") != nil }
            XCTAssertEqual(self.storage(host, "available"), "false")
            XCTAssertEqual(self.storage(host, "adResult"), "2:0")
            for key in ["load", "show"] {
                XCTAssertTrue(self.storage(host, key)?.contains("unavailable") == true)
            }
            let faults = host.state.diagnosticLogs.filter {
                $0.contains("e.initSDK") || $0.contains("WAAppRccEngine.js") || $0.contains("t.onError")
            }
            XCTAssertTrue(faults.isEmpty, "\(faults.map { String($0.prefix(130)) })")
            try await waitFor { host.state.webContentReady }
        }
    }

    func testCanIUseNarrowsMissingServicesWithoutBreakingBaseLibraryLookups() async throws {
        var config = try XCTUnwrap(JSONSerialization.jsonObject(with: Data(Self.config.utf8)) as? [String: Any])
        config["customCanIUse"] = true
        try await runService(
            """
            put("platform",["scanCode.object.scanType.qrCode","scanCode.object.scanType.wxCode",
              "live-pusher","createOffscreenCanvas.object.type.2d","startLocationUpdate","startLocationUpdateBackground",
              "requestVirtualPayment","getStorageSync","unknownApi","canvas.type","createOffscreenCanvas.object.type.webgl"
              ].map(n=>wx.canIUse(n)?1:0).join(''))
            """, expected: ["platform": "10011001011"], config: Self.json(config))
        try await withDual(
            app: """
                App({onLaunch:function(){
                  const cases=["getStorageSync","showModal.object.title","canvas","scanCode.object.scanType.qrCode",
                    "live-pusher","startLocationUpdateBackground","startSoterAuthentication","canvas.type.webgl",
                    "scanCode.object.scanType.wxCode","requestVirtualPayment","createRewardedVideoAd","notARealApi"];
                  wx.setStorageSync("caps",cases.map(name=>wx.canIUse(name)?1:0).join(''))
                }})
                """
        ) { host in
            try await self.waitFor { self.storage(host, "caps") != nil }
            // The macOS publicLib platform mask does not advertise camera scan types.
            XCTAssertEqual(self.storage(host, "caps"), "111000010000")
            XCTAssertNil(host.handleSyncJSAPI(event: "platformCanIUse", params: ["schema": "unknown.value"])?["result"])
            XCTAssertEqual(
                host.handleSyncJSAPI(event: "platformCanIUse", params: ["schema": "wx.createLivePusherContext"])?[
                    "result"] as? Bool, false)
        }
    }

    func testLegacyAudioFailsClosedAndDoesNotReportPhantomPlayback() async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        let fs = MiniProgramFileSystem(rootDirectory: root)
        var events = [String]()
        let audio = MiniProgramAudioManager(
            sessionId: "unit", fileSystem: fs, assetLoader: { _, _ in nil },
            onServiceEvent: { event, _ in events.append(event) })
        defer {
            audio.teardown()
            try? FileManager.default.removeItem(at: root)
        }
        XCTAssertEqual(audio.legacyPlayerState()["status"] as? Int, 2)
        XCTAssertNil(audio.legacyPlayerState()["dataUrl"])
        for op in ["play", "pause", "stop", "seek"] {
            let result = await audio.background("operateMusicPlayer", params: ["operationType": op, "position": -1])
            XCTAssertTrue((result["errMsg"] as? String)?.hasPrefix("operateMusicPlayer:fail") == true)
        }
        let local = fs.makeTempPath(ext: "wav")
        try Data("not a recording".utf8).write(to: local.fileURL)
        var replies = [String]()
        for (event, src) in [
            ("playVoice", "https://fixture.invalid/no.mp3"), ("playVoice", local.wxPath), ("pauseVoice", ""),
            ("stopVoice", ""),
        ] {
            await audio.localVoice(event, params: ["filePath": src]) { replies.append($0) }
        }
        XCTAssertEqual(replies.count, 4)
        XCTAssertTrue(replies.allSatisfy { $0.contains(":fail") })
        XCTAssertTrue(events.isEmpty)
        XCTAssertEqual(audio.legacyPlayerState()["status"] as? Int, 2)
        try await withDual(
            app: """
                App({});
                __wxRoute="pages/index/index";__wxRouteBegin=true;
                Page({onLoad:function(){
                  const record=k=>r=>wx.setStorageSync(k,r.errMsg);
                  wx.playVoice({filePath:"wxfile://usr/missing.mp3",complete:record('playVoice')});
                  wx.pauseVoice({complete:record('pauseVoice')});wx.stopVoice({complete:record('stopVoice')});
                  wx.seekBackgroundAudio({position:3,complete:record('seekBackgroundAudio')});
                  wx.pauseBackgroundAudio({complete:record('pauseBackgroundAudio')})
                }})
                """
        ) { host in
            let keys = ["playVoice", "pauseVoice", "stopVoice", "seekBackgroundAudio", "pauseBackgroundAudio"]
            try await self.waitFor { keys.allSatisfy { self.storage(host, $0) != nil } }
            for key in keys {
                XCTAssertTrue(self.storage(host, key)?.hasPrefix(key + ":fail") == true, self.storage(host, key) ?? key)
            }
        }
    }

    func testPublicLibraryWebGL1And2CompileShadersDrawAndReadBack() async throws {
        try await runService(
            """
            function verify(type) {
              const c=wx.createOffscreenCanvas({type,width:8,height:8});
              const gl=c.getContext(type,{alpha:true,antialias:false});
              if(!gl)throw new Error("missing "+type);
              const modern=type==="webgl2";
              const vertex=modern?"#version 300 es\\nin vec2 pos;void main(){gl_Position=vec4(pos,0.,1.);}":
                  "attribute vec2 pos;void main(){gl_Position=vec4(pos,0.,1.);}";
              const fragment=modern?"#version 300 es\\nprecision mediump float;uniform vec4 fill;out vec4 px;void main(){px=fill;}":
                  "precision mediump float;uniform vec4 fill;void main(){gl_FragColor=fill;}";
              function shader(kind,src){
                const sh=gl.createShader(kind);gl.shaderSource(sh,src);gl.compileShader(sh);
                if(!gl.getShaderParameter(sh,gl.COMPILE_STATUS))throw new Error(gl.getShaderInfoLog(sh));
                return sh
              }
              const program=gl.createProgram();
              gl.attachShader(program,shader(gl.VERTEX_SHADER,vertex));gl.attachShader(program,shader(gl.FRAGMENT_SHADER,fragment));
              gl.linkProgram(program);if(!gl.getProgramParameter(program,gl.LINK_STATUS))throw new Error("failed link");
              gl.useProgram(program);
              const idx=gl.getAttribLocation(program,"pos"),buffer=gl.createBuffer();
              gl.bindBuffer(gl.ARRAY_BUFFER,buffer);
              const vertices=new Float32Array([8192,-1,-1,3,-1,-1,3,8192]);
              gl.bufferData(gl.ARRAY_BUFFER,vertices.subarray(1,7),gl.STATIC_DRAW);
              vertices.fill(7);
              gl.vertexAttribPointer(idx,2,gl.FLOAT,false,0,0);gl.enableVertexAttribArray(idx);
              gl.uniform4fv(gl.getUniformLocation(program,"fill"),new Float32Array([1,0,1,1]));
              gl.clearColor(0,0,0,1);gl.clear(gl.COLOR_BUFFER_BIT);gl.drawArrays(gl.TRIANGLES,0,3);
              const test=new Uint8Array([2,0,0,0,0,3]);
              gl.readPixels(2,2,1,1,gl.RGBA,gl.UNSIGNED_BYTE,test.subarray(1,5));put(type,Array.from(test).join(','));
              put(type+"id",gl.getParameter(gl.CURRENT_PROGRAM)===program&&gl.getParameter(gl.ARRAY_BUFFER_BINDING)===buffer);
              if(modern){
                const b=new Float32Array(6);gl.getBufferSubData(gl.ARRAY_BUFFER,0,b);
                put("sub",b.join(','))
              }
              put(type+"version",gl.getParameter(gl.VERSION).startsWith(modern?"WebGL 2":"WebGL 1"));
              put(type+"export",c.toDataURL('image/png').startsWith('data:image/png;base64,iVBOR'));
              gl.deleteBuffer(buffer);
              put(type+"error",gl.getError()+":"+gl.isBuffer(buffer));
              const bad=gl.createShader(gl.VERTEX_SHADER);gl.shaderSource(bad,"this is not glsl");gl.compileShader(bad);
              put(type+"invalid",!gl.getShaderParameter(bad,gl.COMPILE_STATUS)&&gl.getShaderInfoLog(bad).length>0)
            }
            verify("webgl");verify("webgl2")
            """,
            expected: [
                "webgl": "2,255,0,255,255,3", "webgl2": "2,255,0,255,255,3",
                "webglid": "true", "webgl2id": "true", "webglversion": "true", "webgl2version": "true",
                "webglexport": "true", "webgl2export": "true", "webglerror": "0:false", "webgl2error": "0:false",
                "webglinvalid": "true", "webgl2invalid": "true", "sub": "-1,-1,3,-1,-1,3",
            ])
    }

    func testPublicLibraryWebGLTexturesResizeAndContextIsolation() async throws {
        try await runService(
            """
            const tex=wx.createOffscreenCanvas({type:"2d",width:4,height:4}),ctx=tex.getContext('2d');
            ctx.fillStyle='#133557';ctx.fillRect(0,0,4,4);
            const c=wx.createOffscreenCanvas({type:"webgl2",width:4,height:4}),gl=c.getContext("webgl2");
            const t=gl.createTexture();gl.bindTexture(gl.TEXTURE_2D,t);
            gl.texImage2D(gl.TEXTURE_2D,0,gl.RGBA,gl.RGBA,gl.UNSIGNED_BYTE,tex);
            const frame=gl.createFramebuffer();gl.bindFramebuffer(gl.FRAMEBUFFER,frame);
            gl.framebufferTexture2D(gl.FRAMEBUFFER,gl.COLOR_ATTACHMENT0,gl.TEXTURE_2D,t,0);
            put('frame',gl.checkFramebufferStatus(gl.FRAMEBUFFER)===gl.FRAMEBUFFER_COMPLETE);
            const data=new Uint8Array(4);gl.readPixels(0,0,1,1,gl.RGBA,gl.UNSIGNED_BYTE,data);
            put('transferred',data.join(','));
            gl.bindFramebuffer(gl.FRAMEBUFFER,null);gl.clearColor(0,1,1,1);gl.clear(gl.COLOR_BUFFER_BIT);
            ctx.drawImage(c,0,0);put('back',Array.from(ctx.getImageData(1,1,1,1).data).join(','));
            c.width=7;c.height=8;
            put('resized',[gl.drawingBufferWidth,gl.drawingBufferHeight,c.getContext("webgl2")===gl,gl.getError()].join(','));
            const other=wx.createOffscreenCanvas({type:'webgl2',width:4,height:4}).getContext('webgl2');
            try {other.bindTexture(other.TEXTURE_2D,t);put('foreign','accepted')}catch(e){put('foreign','rejected')}
            put('extension',Array.isArray(gl.getSupportedExtensions())&&gl.getExtension('not-a-gl-extension')===null);
            const ext=gl.getExtension('EXT_color_buffer_float');
            put('cached',ext===gl.getExtension('EXT_color_buffer_float'))
            """,
            expected: [
                "frame": "true", "transferred": "19,53,87,255", "back": "0,255,255,255",
                "resized": "7,8,true,0", "foreign": "rejected", "extension": "true", "cached": "true",
            ])
        try await withDual(
            app: """
                App({onLaunch(){
                  try {
                    const c=wx.createOffscreenCanvas({type:"webgl",width:6,height:6}),gl=c.getContext('webgl');
                    gl.clearColor(0.2,0.4,0.6,1);gl.clear(gl.COLOR_BUFFER_BIT);
                    const px=new Uint8Array(4);gl.readPixels(0,0,1,1,gl.RGBA,gl.UNSIGNED_BYTE,px);
                    wx.setStorageSync('desktop',[px.join(','),c.toDataURL().startsWith("data:image/png;base64,iVBOR")].join("|"))
                  }catch(e){wx.setStorageSync('desktop',String(e))}
                }})
                """
        ) { host in
            try await self.waitFor { self.storage(host, "desktop") != nil }
            XCTAssertEqual(self.storage(host, "desktop"), "51,102,153,255|true")
        }
    }

    func testMutongIconRulesOnlyRecognizePinnedFaceAndStylesheet() throws {
        let declaration = #"@font-face{font-family:iconfont;src:url(\x22//at.alicdn.com/t/c/font_1629844_i7tvipn4lfq.woff2?t\x3d1732196845915\x22)}"#
        let styles = #""icon-address:before{content:\x22\\e609\x22}" "icon-ej:before{content:\x22\\e63d\x22}");"#
        let source = declaration + styles + "other-sheet"
        let rules = try XCTUnwrap(MiniProgramMutongAssets.iconRules(in: source))
        XCTAssertTrue(rules.contains("icon-address:before"))
        XCTAssertTrue(rules.contains("icon-ej:before"))
        XCTAssertFalse(rules.contains("other-sheet"))
        for change in [("at.alicdn.com","other.invalid"), ("i7tvipn4lfq","different"),
                       ("1732196845915","0"), ("woff2","ttf"), ("icon-ej","unrelated")] {
            XCTAssertNil(MiniProgramMutongAssets.iconRules(in:source.replacingOccurrences(of:change.0,with:change.1)))
        }
        let client = MiniProgramMutongAssets.anonymousClient()
        defer { client.invalidateAndCancel() }
        XCTAssertNil(client.configuration.httpCookieStorage)
        XCTAssertNil(client.configuration.urlCredentialStorage)
        XCTAssertNil(client.configuration.urlCache)
        XCTAssertFalse(client.configuration.httpShouldSetCookies)
    }

    func testCompanyLogoSourceIsDisplayOnlyForOfficialRelease() throws {
        var session = makeSession()
        XCTAssertFalse(MiniProgramMutongAssets.permitted(session))
        session.metadata.appId = "wxc3615ba7c5ae2ea2"
        XCTAssertFalse(MiniProgramMutongAssets.permitted(session))
        session.launchInfo.appId = session.metadata.appId
        XCTAssertTrue(MiniProgramMutongAssets.permitted(session))
        var other = session
        other.launchInfo.versionType = 1
        XCTAssertFalse(MiniProgramMutongAssets.permitted(other))
        other = session
        other.launchInfo.localWxapkgBase64 = "fixture"
        XCTAssertFalse(MiniProgramMutongAssets.permitted(other))
        other = session
        other.launchInfo.isBuiltInDemo = true
        XCTAssertFalse(MiniProgramMutongAssets.permitted(other))

        let request = try XCTUnwrap(MiniProgramCompanyLogo.request("/data/logo/example_1.jpg"))
        let url = try XCTUnwrap(request.url)
        XCTAssertEqual(url.absoluteString, "https://www.xumurc.com/data/logo/example_1.jpg")
        XCTAssertFalse(request.httpShouldHandleCookies)
        XCTAssertNil(request.value(forHTTPHeaderField:"Authorization"))
        let policy = MiniProgramNetworkPolicy(session.metadata)
        XCTAssertFalse(policy.allows(url, for:.download))
        XCTAssertFalse(policy.allows(url, for:.request))
        XCTAssertFalse(policy.pageContentPolicy.contains("xumurc.com"))
        for bad in ["https://www.xumurc.com/data/logo/a.jpg", "/data/logo/a.jpg?key=secret",
                    "/data/logo/a.jpg#frag", "/data/logo/../a.jpg", "/data/logo/a%2Fb.jpg",
                    "/data/logo/a.svg", "/data/logo/a.jpg\n", "/data/user/a.png"] {
            XCTAssertNil(MiniProgramCompanyLogo.request(bad))
        }
    }

    func testCompanyLogoBridgeStripsParametersAndCoalescesCards() async throws {
        try await withDual(app:"App({});") { host in
            try await waitFor { host.state.webContentReady }
            let web = try XCTUnwrap(host.currentPage?.webView)
            let calls = try await web.callAsyncJavaScript("""
                const paths=[];
                const window={webkit:{messageHandlers:{
                    companyImageStatus:{postMessage(){}},
                    publicCompanyLogo:{postMessage:p=>{paths.push(p);return Promise.resolve(null)}}
                }}};
                \(MiniProgramWebRenderer.companyImages)
                const root='https://www.xumurc.com/data/logo/';
                for (const src of [root+'a.png?private=value',root+'a.png#fragment',root+'bad.svg',
                         'https://www.xumurc.com:8443/data/logo/b.jpg','https://user@www.xumurc.com/data/logo/c.png',
                         'https://fake.xumurc.com/data/logo/d.png','https://www.xumurc.com/data/private/e.png']) {
                    const row=document.createElement('div');
                    row.className='index--company';
                    row.innerHTML='<div class="index--companylogo"><wx-l-avatar><wx-image mode="widthFix"></wx-image></wx-l-avatar></div>';
                    row.querySelector('wx-image').setAttribute('src',src);
                    document.body.appendChild(row);
                }
                await new Promise(r=>setTimeout(r,30));
                return paths;
                """, arguments:["origins":[], "publicImages":true], in:nil, contentWorld:.defaultClient)
            XCTAssertEqual(calls as? [String], ["/data/logo/a.png"])
        }
    }

    func testCompanyLogoRecoveryUsesOneScopedRetryAndRejectsStaleImages() async throws {
        try await withDual(app: "App({});") { host in
            try await waitFor { host.state.webContentReady }
            let view = try XCTUnwrap(host.currentPage?.webView)
            let results = try await view.callAsyncJavaScript("""
                const statuses=[], attempts=[];
                const window={webkit:{messageHandlers:{companyImageStatus:{postMessage:s=>statuses.push(s)}}}};
                function Image(){
                    const n=document.createElement('img');
                    Object.defineProperty(n,'src',{set(value){
                        attempts.push(value);
                        n.altURL=value;
                        const ok=value.startsWith('webphttps:') && !value.includes('/missing');
                        setTimeout(()=>ok?n.onload():n.onerror(),5);
                    }});
                    return n;
                }
                \(MiniProgramWebRenderer.companyImages)
                const tick=()=>new Promise(r=>setTimeout(r,75));
                const body=document.createElement('body');
                document.body.replaceWith(body);
                function card(parent,logo,src) {
                    const row=document.createElement('div');
                    row.className='index--'+parent;
                    row.innerHTML='<div class="index--'+logo+'"><wx-l-avatar><wx-image mode="widthFix"></wx-image></wx-l-avatar></div><div class="index--ctitle">示例企业</div>';
                    const image=row.querySelector('wx-image');
                    image.setAttribute('src',src);
                    body.appendChild(row);
                    return image;
                }
                const job=card('company','companylogo','http://cdn.invalid:80/logo.png');
                const company=card('cinfo','logo','https://other.invalid:8443/private?query=secret');
                card('cinfo','logo','https://other.invalid:8443/another?key=secret');
                card('cinfo','logo','https://name:secret@cdn.invalid/account');
                const personal=card('profile','avatar','https://cdn.invalid/user.png');
                await tick();
                const loaded=job.querySelector('img')?.altURL;
                const fallback=company.dataset.ltInitial;
                job.setAttribute('src','https://cdn.invalid/stale');
                await Promise.resolve();
                job.setAttribute('src','https://cdn.invalid/missing');
                await tick();
                return [loaded,fallback,String(personal.childElementCount),String(job.childElementCount),
                        job.dataset.ltInitial,attempts.join(','),statuses.sort().join(',')];
                """, arguments: ["origins": ["https://cdn.invalid"], "publicImages":false], in: nil, contentWorld: .defaultClient)
            XCTAssertEqual(results as? [String], [
                "webphttps://cdn.invalid/logo.png", "示", "0", "0", "示",
                "https://cdn.invalid/logo.png,webphttps://cdn.invalid/logo.png,https://cdn.invalid/stale,https://cdn.invalid/missing,webphttps://cdn.invalid/missing",
                "credentials,domain other.invalid:8443,download,recovered",
            ])
        }
    }

    func testCompiledViewExercisesRealTemplateDataAndUpdates() async throws {
        try await withDual(
            app: """
                App({});
                __wxRoute="pages/index/index";__wxRouteBegin=true;
                Page({data:{message:"First"},onLoad:function(){
                  wx.setStorageSync("loaded","yes");setTimeout(()=>this.setData({message:"Updated"}),175)
                }});
                """,
            view: """
                window.__wxAppCode__["pages/index/index.wxml"]=function(env){
                  return {tag:"wx-page",attr:{},children:[{tag:"wx-view",attr:{class:"main"},children:[String(env.message?.__value__??env.message)]}]}
                };
                window.__wxAppCode__["pages/index/index.wxss"]=function(){};
                """
        ) { host in
            let page = try XCTUnwrap(host.currentPage)
            try await self.waitFor { self.storage(host, "loaded") != nil }
            try await self.waitFor { host.state.webContentReady }
            var actual: String?
            for _ in 0..<50 {
                actual = try await page.webView.evaluateJavaScript("document.body.innerText.trim()") as? String
                if actual == "Updated" { break }
                try await Task.sleep(for: .milliseconds(35))
            }
            XCTAssertEqual(actual, "Updated")
            XCTAssertTrue(host.state.webContentReady)
        }
    }

    func testSkylineFallbackHandlesRawWXMLLoopsStylesAndLiveSetData() async throws {
        let wxml = """
            <view class="main" id="profile">
              <text>{{title}}</text>
              <block wx:for="{{rows}}" wx:for-item="entry"><view wx:if="{{entry.visible}}" class="row">{{index}}:{{entry.label}}</view></block>
              <button bindtap="change" id="action">Tap</button>
            </view>
            """
        XCTAssertNotNil(MiniProgramWebRenderer.parse(wxml))
        XCTAssertNil(MiniProgramWebRenderer.parse("<wxs module=\"test\">x</wxs>"))
        XCTAssertNil(MiniProgramWebRenderer.parse("<view>{{globalThis.read()}}</view>"))
        XCTAssertNil(MiniProgramWebRenderer.parse("<!DOCTYPE x><view>x</view>"))
        XCTAssertTrue(MiniProgramWebRenderer.safeStyle("@import 'x';").isEmpty)
        XCTAssertFalse(MiniProgramWebRenderer(route: "pages/../x", root: "", requested: "skyline", config: [:]).valid)
        let config: [String: Any] = [
            "rendererOptions": ["skyline": ["defaultDisplayBlock": true, "defaultContentBox": true]]
        ]
        try await withDual(
            app: """
                App({});
                __wxRoute="pages/index/index";__wxRouteBegin=true;
                Page({data:{title:"Initial",rows:[{visible:true,label:"Alpha"},{visible:false,label:"Hidden"}]},
                      onLoad(){setTimeout(()=>this.setData({title:"Rendered", "rows[0].label":"Omega"}),130)},
                      onReady(){wx.setStorageSync("readyCount",String(Number(wx.getStorageSync("readyCount")||0)+1))},
                      change(){this.setData({title:"Clicked"})}})
                """, config: config,
            files: [
                "/pages/index/index.wxml": wxml,
                "/pages/index/index.wxss": "view.row { color: #123456; padding-left: 15rpx; }",
            ],
            routePlan: #"{"requestedRenderer":"skyline","scripts":[]}"#
        ) { host in
            let page = try XCTUnwrap(host.currentPage, host.state.errorMessage ?? "no fallback")
            try await self.waitFor { host.state.webContentReady }
            var text = ""
            for _ in 0..<60 {
                text = try await page.webView.evaluateJavaScript("document.body.innerText") as? String ?? ""
                if text.contains("Omega") { break }
                try await Task.sleep(for: .milliseconds(35))
            }
            XCTAssertTrue(text.contains("Rendered") && text.contains("0:Omega") && !text.contains("Hidden"), text)
            let details = try await page.webView.evaluateJavaScript(
                """
                (()=>{let row=document.querySelector('.row');if(!row)return document.body.innerHTML.slice(0,160);
                 let cs=getComputedStyle(row);
                 return [cs.color,cs.display,cs.boxSizing,parseFloat(cs.paddingLeft)>0,
                   document.querySelectorAll('[data-lt-skyline]').length].join('|')})()
                """)
            XCTAssertEqual(details as? String, "rgb(18, 52, 86)|block|content-box|true|1")
            XCTAssertEqual(
                host.handleSyncJSAPI(event: "getSkylineInfo", params: [:])?["isSupportSkyline"] as? Bool, false)
            let click = try await page.webView.evaluateJavaScript(
                """
                (()=>{
                  const b=document.querySelector('#action');
                  if(!b)return 'no button';
                  if(!b.__wxElement?.triggerEvent)return 'no registered element';
                  b.__wxElement.triggerEvent('tap',{x:5,y:5},{bubbles:true,composed:true});
                  return b.outerHTML.slice(0,220)
                })()
                """)
            for _ in 0..<25 {
                text = try await page.webView.evaluateJavaScript("document.body.innerText") as? String ?? ""
                if text.contains("Clicked") { break }
                try await Task.sleep(for: .milliseconds(45))
            }
            XCTAssertTrue(text.contains("Clicked"), String(describing: click))
            XCTAssertEqual(self.storage(host, "readyCount"), "1")
        }
    }

    func testSkylineWithoutTemplateDoesNotSynthesizeAReadyPage() async throws {
        try await withDual(app: "App({})", routePlan: #"{"requestedRenderer":"skyline","scripts":[]}"#) { host in
            XCTAssertFalse(host.state.webContentReady)
            XCTAssertTrue(host.state.errorMessage?.contains("Skyline") == true)
            XCTAssertNil(host.currentPage)
        }
    }
    private func transportFixture(high: Bool = false) throws -> Data {
        // One second of generated solid-color video with silent AAC. The two
        // transport streams have different resolutions and a non-zero timebase.
        let sample =
            high
            ? "G4sJIMb///19+wzF9/6Iq0OIsEL7SNPIRkRW3v+9pVvnqTRbhnvfAszShBI8yRMoCgdE/yUYDqMaBoBBbdOzoSl4QlxKLAkxnKYHNUPwaQFaBxgx0G+zeqwqyUVHl1flF8rU7F50jjdXmJoYDscvIVT9aqBPOIlkxAzATC2lhPreI2rjPVN/JGW5R67OQfj1RZ0BkttGMEkC6AFobpa1hPLgBABS/ARAhYI1pSsFv7VIQBoy3lmFxM42Z9uiE/W9tSm/uz1IsxdSWiNrEJwEQMEtbn8sPU+vnz/LQwwPzxkN4P60EYx+STjVsPQd/KyF1nJuDE8etAbQGimX7WAjz75SOeml3zspJGY35Pp5uXkFuHl6eEHKg1NLvzc1/ZKBhXz0pDFEnmlgwnoNBcdwmpqfJDxXXfOa0QApr7c8827rcdoC6n1l5C+xivrCW5ilXXgRF+J7qPpa3VXnFQlnvMtxgwXN4slnkWOCvjC1ec3EJQ=="
            : "G4sJII7TJTQ3GT+L9vvNoqbvfURDFJMoron0BRIk1WyW8KqXQEFQf95e1+fzQZ0tw92zwIqjKMMU43BA9C7BcBjVqMspqG16Lq1PiIuKJSCG0/Sgegg+LUAbACMG+q1Xj1Uluejo4rLsXJmZXYvOydYC0xgD5RcQq3410CecJDLLDMC4kBLru/foje9U/Z6k5R65OgXpXTPPgZXrWjCJAegOqK+XtYRy7wgAUvwEQLmCdaULzVcZDpCGz1LW2x1Lye15p+r7AGW3NwdpdkIqQLIOfjEAukMahGsv54+tx/DwnNAAbs/Kx9M0oxqWvOAnLfQWxLTkQesTrZPyYHbW8uxr0nO/N1JITK/J9PNy8wpw8/TwgpQHp5Z+bqr7JQML+ehOY4g8k8CEtQ0Jx3Camp8kPFdV85rQAClvrDz1bqtxHM37zMh/xTrqM29Bmn7uRVyA77Xqc/lWHVfEnfIuxg0WFIsnn1mOCfbC0GY1E+cA"
        return try XCTUnwrap(MiniProgramFileSystem.decompressBrotli(try XCTUnwrap(Data(base64Encoded: sample))))
    }

    func testTransportStreamRemuxAndMalformedPackets() async throws {
        let input = try transportFixture()
        let initialization = try MiniProgramTransportStream.convert(input, duration: 1, sequence: 1, position: 0)
        XCTAssertTrue(try MiniProgramHLS.mime(for: initialization.header).contains("mp4a.40.2"))
        let second = try MiniProgramTransportStream.convert(input, duration: 1, sequence: 2, position: 1)
        XCTAssertEqual(second.header, initialization.header)
        let url = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString + ".mp4")
        defer { try? FileManager.default.removeItem(at: url) }
        try (initialization.header + initialization.body + second.body).write(to: url)
        let asset = MiniProgramVideo.asset(url)
        let video = try await asset.loadTracks(withMediaType: .video)
        let audio = try await asset.loadTracks(withMediaType: .audio)
        let duration = try await asset.load(.duration)
        let size = try await XCTUnwrap(video.first).load(.naturalSize)
        XCTAssertEqual(size, CGSize(width: 64, height: 48))
        XCTAssertEqual(audio.count, 1)
        XCTAssertEqual(duration.seconds, 2, accuracy: 0.07)
        for index in [0, 188, 376, 564, 752] {
            var corrupt = input
            corrupt[index] = 0
            XCTAssertThrowsError(try MiniProgramTransportStream.convert(corrupt, duration: 1, sequence: 1, position: 0))
        }
        var encrypted = input
        encrypted[188 + 3] |= 0x80
        XCTAssertThrowsError(try MiniProgramTransportStream.convert(encrypted, duration: 1, sequence: 1, position: 0))
        XCTAssertThrowsError(
            try MiniProgramTransportStream.convert(input.dropLast(), duration: 1, sequence: 1, position: 0))
        XCTAssertThrowsError(
            try MiniProgramTransportStream.convert(input, duration: .infinity, sequence: 1, position: 0))
    }

    func testHLSRangesAreExactAndOnlyReuseTheSameFile() async throws {
        var metadata = MiniProgramMetadata(appId: "wx_unit")
        metadata.downloadDomains = ["media.invalid"]
        let policy = MiniProgramNetworkPolicy(metadata)
        let root = try XCTUnwrap(URL(string: "https://media.invalid/asset.m3u8"))
        let transport = try transportFixture()
        let length = transport.count
        let manifest = """
            #EXTM3U
            #EXT-X-TARGETDURATION:1
            #EXTINF:1,
            #EXT-X-BYTERANGE:\(length)@0
            together.ts
            #EXT-X-DISCONTINUITY
            #EXTINF:1,
            #EXT-X-BYTERANGE:\(length)
            together.ts
            #EXT-X-ENDLIST
            """
        let parsed = try MiniProgramHLS.parse(Data(manifest.utf8), url: root, policy: policy)
        guard case .media(let plan) = parsed else { return XCTFail("missing list") }
        XCTAssertEqual(plan.parts.map { $0.segment.range }, [0..<length, length..<(length * 2)])
        XCTAssertTrue(plan.parts[1].reset)
        let ranges = Count()
        let stream = try await MiniProgramHLS.open(
            root, policy: policy,
            transport: { url, range in
                if url == root { return (Data(manifest.utf8), url) }
                guard let range, (0..<(length * 2)).contains(range.lowerBound), range.count == length else {
                    throw MiniProgramHLS.Failure.invalid
                }
                ranges.increment()
                return (transport, url)
            })
        guard case .segment(let next) = try await stream.next() else { return XCTFail("second segment") }
        XCTAssertTrue(stream.restart)
        XCTAssertEqual(next.dropFirst(4).prefix(4), Data("ftyp".utf8))
        XCTAssertEqual(ranges.value, 2)
        let foreign = manifest.replacingOccurrences(
            of: "together.ts\n#EXT-X-ENDLIST", with: "elsewhere.ts\n#EXT-X-ENDLIST")
        XCTAssertThrowsError(try MiniProgramHLS.parse(Data(foreign.utf8), url: root, policy: policy))
        for bad in ["-1@0", "999999999999@0", "400@\(Int.max)", "30@-1", "100"] {
            let input = manifest.replacingOccurrences(of: "\(length)@0", with: bad)
            XCTAssertThrowsError(try MiniProgramHLS.parse(Data(input.utf8), url: root, policy: policy))
        }
        XCTAssertTrue(
            MiniProgramNetworkManager.validateMediaRange(10..<20, status: 206, header: "bytes 10-19/100", bytes: 10))
        XCTAssertFalse(
            MiniProgramNetworkManager.validateMediaRange(10..<20, status: 206, header: "bytes 0-9/100", bytes: 10))
        XCTAssertFalse(
            MiniProgramNetworkManager.validateMediaRange(10..<20, status: 200, header: "bytes 10-19/100", bytes: 10))
        XCTAssertFalse(
            MiniProgramNetworkManager.validateMediaRange(10..<20, status: 206, header: "bytes 10-19/100", bytes: 11))
    }

    func testHLSQualitySwitchAndSnapshotViaXWebPlayer() async throws {
        var metadata = MiniProgramMetadata(appId: "wx_unit")
        metadata.downloadDomains = ["media.invalid"]
        let policy = MiniProgramNetworkPolicy(metadata)
        let root = try XCTUnwrap(URL(string: "https://media.invalid/master.m3u8"))
        let top = """
            #EXTM3U
            #EXT-X-STREAM-INF:CODECS="avc1.42c01e,mp4a.40.2",RESOLUTION=128x96,BANDWIDTH=900000
            hi.m3u8
            #EXT-X-STREAM-INF:BANDWIDTH=600000
            bad.m3u8
            #EXT-X-STREAM-INF:BANDWIDTH=250000,RESOLUTION=64x48
            lo.m3u8
            """
        let list = "#EXTM3U\n#EXTINF:1,\na.ts\n#EXTINF:1,\nb.ts\n#EXT-X-ENDLIST\n"
        let files = [
            "master.m3u8": Data(top.utf8), "lo.m3u8": Data(list.utf8),
            "hi.m3u8": Data(list.replacingOccurrences(of: "b.ts", with: "hi.ts").utf8),
            "bad.m3u8": Data("#EXTM3U\n#EXT-X-KEY:METHOD=AES-128\n#EXTINF:1,\na.ts".utf8),
            "a.ts": try transportFixture(), "b.ts": try transportFixture(), "hi.ts": try transportFixture(high: true),
        ]
        let stream = try await MiniProgramHLS.open(root, policy: policy) { url in
            guard let body = files[url.lastPathComponent] else { throw MiniProgramHLS.Failure.invalid }
            return (body, url)
        }
        XCTAssertEqual(stream.selected?.bandwidth, 250000)
        do {
            try await stream.select(bitrate: 600000)
            XCTFail("encrypted selection accepted")
        } catch {}
        XCTAssertEqual(stream.selected?.bandwidth, 250000)
        try await withDual(app: "App({})") { host in
            try await self.waitFor { host.state.webContentReady }
            let page = try XCTUnwrap(host.currentPage)
            page.mediaStreams["live:34"] = stream
            let view = page.webView
            let ready = await MiniProgramPageMedia.run(
                webView: view, pageId: page.webviewId, event: "insertXWebLivePlayer",
                params: ["viewId": 34, "playUrl": root.absoluteString, "muteAudio": true], data: stream.takeInitial(),
                stream: stream)
            guard ready else { return XCTFail("initial TS was not accepted") }
            @MainActor func control(_ name: String, _ extra: [String: Any] = [:]) async throws -> [String: Any] {
                let response = try await view.callAsyncJavaScript(
                    """
                    return await new Promise(resolve=>WeixinJSBridge.invoke("operateXWebLivePlayer",
                      Object.assign({viewId:34,type:op},p),resolve))
                    """, arguments: ["op": name, "p": extra], in: nil, contentWorld: .page)
                return try XCTUnwrap(response as? [String: Any])
            }
            let info = try await control("getAvailableQualities")
            XCTAssertEqual((info["qualities"] as? [[String: Any]])?.count, 3)
            let unknown = try await control("switchQuality", ["bitrate": 1])
            XCTAssertTrue((unknown["errMsg"] as? String)?.contains(":fail") == true)
            let choice = try await control("switchQuality", ["bitrate": 900000])
            XCTAssertEqual(choice["bitrate"] as? Int, 900000)
            let play = try await control("play")
            XCTAssertEqual(play["errMsg"] as? String, "operateXWebLivePlayer:ok")
            try await self.waitFor { page.mediaStreams["live:34"] == nil }
            let duration = try await view.evaluateJavaScript("document.querySelector('video').buffered.end(0)")
            XCTAssertGreaterThan(duration as? Double ?? 0, 1.9)
            var decoded = false
            for _ in 0..<60 {
                if try await view.evaluateJavaScript("document.querySelector('video').videoWidth") as? Int == 128 {
                    decoded = true
                    break
                }
                try await Task.sleep(for: .milliseconds(50))
            }
            XCTAssertTrue(decoded)
            let image = try await control("snapshot")
            XCTAssertTrue(
                (image["tempImagePath"] as? String)?.hasPrefix("wxfile://tmp_") == true,
                String(describing: image["errMsg"]))
            let ended = try await control("getAvailableQualities")
            XCTAssertEqual(ended["bitrate"] as? Int,900000)
            let rejected = try await control("switchQuality",["bitrate":600000])
            XCTAssertTrue((rejected["errMsg"] as? String)?.contains(":fail") == true)
            XCTAssertEqual(page.completedMedia["live:34"]?.selected?.bandwidth,900000)
            let downgrade = try await control("switchQuality",["bitrate":250000])
            XCTAssertEqual(downgrade["bitrate"] as? Int,250000)
            let removed = await MiniProgramPageMedia.run(
                webView: view, pageId: page.webviewId, event: "removeXWebLivePlayer", params: ["viewId": 34], data: nil)
            XCTAssertTrue(removed)
        }
    }

    func testRTMPSOriginHandshakePublishAndChunking() throws {
        typealias Wire = MiniProgramRTMP
        var m = MiniProgramMetadata()
        m.tcpDomains = ["tcp://fixture.invalid:443", "tcp://sub.fixture.invalid:9810"]
        m.uploadDomains = ["https://other.invalid"]
        let policy = MiniProgramNetworkPolicy(m)
        func target(_ value: String) -> MiniProgramPublishTarget? { .init(value, policy: policy) }
        for bad in [
            "rtmp://fixture.invalid/app/key", "rtmps://other.invalid/app/name", "rtmps://fixture.invalid:444/app/key",
            "rtmps://fixture.invalid/app", "rtmps://fixture.invalid/app/key#debug",
            "rtmps://sub.fixture.invalid/app/key",
            "rtmps://user@fixture.invalid/app/key", "rtmps://fixture.invalid:/app/key",
            "rtmps://fixture.invalid/../key",
            "rtmps://fixture.invalid/live//key", "rtmps://fixture.invalid/live/%2fkey",
            "rtmps://fixture.invalid/live/\nkey",
        ] { XCTAssertNil(target(bad), bad) }
        let destination = try XCTUnwrap(target("rtmps://sub.fixture.invalid:9810/live/one/key?token=placeholder"))
        XCTAssertEqual(destination.authority, "sub.fixture.invalid:9810")
        XCTAssertEqual(destination.tcURL, "rtmps://sub.fixture.invalid:9810/live/one")
        let client = Wire(destination)
        let hello = client.hello()
        XCTAssertEqual(hello.count, 1537)
        XCTAssertThrowsError(try client.media(video: true, ms: 0, body: Data([1])))
        var welcome = Data([3]) + Data(repeating: 7, count: 1536)
        welcome.append(hello.dropFirst())
        var output: [Data] = []
        for i in stride(from: 0, to: welcome.count, by: 37) {
            output += try client.receive(welcome.dropFirst(i).prefix(37))
        }
        XCTAssertEqual(output.count, 3)
        XCTAssertEqual(output[0].count, 1536)
        XCTAssertEqual(client.phase, .connect)
        XCTAssertNotNil(output[2].range(of: Data(destination.tcURL.utf8)))
        XCTAssertNil(output[2].range(of: Data(destination.stream.utf8)))
        let connect = Wire.command(
            "_result", 1,
            [
                .object(["version": .string(String(repeating: "x", count: 360))]),
                .object(["code": .string("NetConnection.Connect.Success")]),
            ], chunkSize: 128)
        var replies = [Data]()
        for byte in connect { replies += try client.receive(Data([byte])) }
        XCTAssertEqual(replies, [Wire.command("createStream", 2, [.null])])
        let status = Wire.command(
            "onStatus", 0, [.null, .object(["code": .string("NetStream.Publish.Start")])], id: 10)
        replies = try client.receive(Wire.command("_result", 2, [.null, .number(10)]))
        XCTAssertEqual(
            replies, [Wire.command("publish", 0, [.null, .string(destination.stream), .string("live")], id: 10)])
        XCTAssertEqual(client.phase, .publish)
        XCTAssertThrowsError(try client.media(video: true, ms: 0, body: Data([1])))
        _ = try client.receive(status)
        XCTAssertEqual(client.phase, .live)
        let video = try client.media(video: true, ms: 0x1234_abcd, body: Data(repeating: 5, count: 4123))
        XCTAssertEqual(Array(video.prefix(16)), [6, 255, 255, 255, 0, 16, 27, 9, 10, 0, 0, 0, 0x12, 0x34, 0xab, 0xcd])
        XCTAssertEqual(Array(video.dropFirst(4112).prefix(5)), [0xc6, 0x12, 0x34, 0xab, 0xcd])
        XCTAssertEqual(
            Array(try client.media(video: false, ms: 12, body: Data([0xaf, 1, 0]))),
            [4, 0, 0, 12, 0, 0, 3, 8, 10, 0, 0, 0, 0xaf, 1, 0])
        let ping = Wire.packet(4, body: Data([0, 6, 1, 2, 3, 4]))
        let pong = Wire.packet(4, body: Data([0, 7, 1, 2, 3, 4]))
        let repeatPing = Data([0xc2, 0, 6, 1, 2, 3, 4])
        XCTAssertEqual(try client.receive(ping + repeatPing), [pong, pong])
        XCTAssertThrowsError(
            try client.receive(
                Wire.command(
                    "onStatus", 0,
                    [
                        .null,
                        .object(["code": .string("NetStream.Unpublish.Success")]),
                    ], id: 10)))
    }

    func testRTMPSRejectsInvalidEchoCommandsAndServerLimits() throws {
        typealias Wire = MiniProgramRTMP
        var m = MiniProgramMetadata()
        m.tcpDomains = ["tcp://fixture.invalid:443"]
        let destination = try XCTUnwrap(MiniProgramPublishTarget("rtmps://fixture.invalid/live/key", policy: .init(m)))
        let rejected = Wire(destination)
        let greeting = rejected.hello()
        var invalid = greeting + greeting.dropFirst()
        invalid[invalid.count - 1] ^= 1
        XCTAssertThrowsError(try rejected.receive(invalid))
        for bad in [
            Wire.packet(1, body: Data(repeating: 0, count: 4)), Wire.packet(1, body: Data(repeating: 255, count: 4)),
            Wire.command("_error", 1, [.null, .null]),
            Wire.command("_result", 1, [.null, .object(["code": .string("denied")])]),
            Wire.command("onStatus", 0, [.null, .object(["code": .string("NetStream.Publish.Start")])], id: 1),
            Data([0xc6]), Data([3, 0, 0, 0, 9, 255, 255, 20, 0, 0, 0, 0]),
            Wire.packet(20, channel: 3, body: Data([2, 1, 0])),
        ] {
            let client = Wire(destination)
            let echo = client.hello()
            _ = try client.receive(echo + echo.dropFirst())
            XCTAssertThrowsError(try client.receive(bad))
            XCTAssertThrowsError(try client.media(video: true, ms: 0, body: Data([1])))
        }
    }

    func testLiveEncoderAVCSequenceAndSilentAudioPacketTimes() async throws {
        let encoder = try XCTUnwrap(MiniProgramLiveVideoEncoder(width: 160, height: 96, fps: 15, bitrate: 300_000))
        XCTAssertNil(MiniProgramLiveVideoEncoder(width: 8192, height: 96, fps: 15, bitrate: 300_000))
        var pixel: CVPixelBuffer?
        XCTAssertEqual(CVPixelBufferCreate(nil, 160, 96, kCVPixelFormatType_32BGRA, nil, &pixel), kCVReturnSuccess)
        let buffer = try XCTUnwrap(pixel)
        CVPixelBufferLockBaseAddress(buffer, [])
        if let base = CVPixelBufferGetBaseAddress(buffer) {
            memset(base, 85, CVPixelBufferGetBytesPerRow(buffer) * CVPixelBufferGetHeight(buffer))
        }
        CVPixelBufferUnlockBaseAddress(buffer, [])
        let encoded = expectation(description: "H.264 key frame")
        XCTAssertTrue(
            encoder.encode(buffer, at: 0) { frame in
                defer { encoded.fulfill() }
                guard let frame, let header = frame.header else {
                    XCTFail("missing AVC sequence")
                    return
                }
                XCTAssertTrue(header.starts(with: [0x17, 0, 0, 0, 0, 1]))
                XCTAssertTrue(frame.payload.starts(with: [0x17, 1, 0, 0, 0]))
                XCTAssertGreaterThan(frame.payload.count, 9)
            })
        await fulfillment(of: [encoded], timeout: 4)
        withExtendedLifetime(encoder) {}
        for rate in [44100, 48000] {
            let input = try XCTUnwrap(
                AVAudioFormat(
                    commonFormat: .pcmFormatInt16, sampleRate: Double(rate),
                    channels: 1, interleaved: true))
            let audio = try XCTUnwrap(MiniProgramLiveAudioEncoder(input: input, start: 42))
            XCTAssertEqual(audio.header, Data([0xaf, 0, rate == 44100 ? 0x12 : 0x11, rate == 44100 ? 8 : 0x88]))
            let pcm = try XCTUnwrap(AVAudioPCMBuffer(pcmFormat: input, frameCapacity: 512))
            pcm.frameLength = 512
            memset(try XCTUnwrap(pcm.int16ChannelData?[0]), 0, 1024)
            var frames = [(UInt32, Data)]()
            for _ in 0..<24 { frames += try audio.encode(pcm) }
            XCTAssertGreaterThan(frames.count, 5)
            for (n, frame) in frames.enumerated() {
                XCTAssertEqual(Int(frame.0), 42 + n * 1024 * 1000 / rate)
                XCTAssertTrue(frame.1.starts(with: [0xaf, 1]))
                XCTAssertGreaterThan(frame.1.count, 2)
            }
        }
    }

    func testLivePusherConsentBoundariesAndLifecycle() throws {
        typealias Options = MiniProgramLiveOptions
        let insert: [String: Any] = [
            "livePusherId": 42, "position": ["left": 12, "top": 61, "width": 320, "height": 150],
            "mode": 6, "fps": 15, "devicePosition": "front", "enableCamera": true, "autopush": true,
            "pushUrl": "rtmps://fixture.invalid/live/name", "enableMic": true,
        ]
        let initial = try XCTUnwrap(Options("insertLivePusher", insert))
        XCTAssertEqual(initial.identifier as? Int, 42)
        XCTAssertTrue(initial.microphone)
        XCTAssertEqual(initial.transition(from: nil, mode: .idle, operation: nil), .broadcasting)
        XCTAssertNil(Options("insertXWebLivePusher", insert))
        let xweb = try XCTUnwrap(
            Options("insertXWebLivePusher", ["viewId": 5, "position": ["width": 300, "height": 120]]))
        XCTAssertEqual(xweb.transition(from: nil, mode: .idle, operation: nil), .preview)
        XCTAssertEqual(xweb.key, "x:5")
        XCTAssertNil(Options("updateXWebLivePusher", ["viewId": 42], previous: initial))
        func update(_ params: [String: Any]) -> Options? {
            Options("updateLivePusher", params.merging(["livePusherId": 42]) { old, _ in old }, previous: initial)
        }
        let moved = try XCTUnwrap(update(["position": ["top": 80]]))
        XCTAssertEqual(moved.camera.frame, CGRect(x: 12, y: 80, width: 320, height: 150))
        XCTAssertTrue(moved.sameCapture(as: initial, mode: .broadcasting))
        for mode in [Options.Mode.paused, .idle, .broadcasting] {
            XCTAssertEqual(moved.transition(from: initial, mode: mode, operation: nil), mode)
        }
        let muted = try XCTUnwrap(update(["muted": true]))
        XCTAssertFalse(muted.microphone)
        XCTAssertFalse(muted.sameCapture(as: initial, mode: .broadcasting))
        let changed = try XCTUnwrap(update(["pushUrl": "rtmps://fixture.invalid/live/another"]))
        XCTAssertFalse(changed.sameCapture(as: initial, mode: .broadcasting))
        let disabled = try XCTUnwrap(update(["enableCamera": false]))
        XCTAssertNil(disabled.transition(from: initial, mode: .idle, operation: "start"))
        XCTAssertEqual(disabled.transition(from: initial, mode: .broadcasting, operation: nil), .idle)
        let hidden = try XCTUnwrap(update(["hide": true]))
        XCTAssertEqual(hidden.transition(from: initial, mode: .broadcasting, operation: nil), .idle)
        XCTAssertNil(hidden.transition(from: initial, mode: .paused, operation: "resume"))
        XCTAssertNil(initial.transition(from: initial, mode: .idle, operation: "resume"))
        XCTAssertNil(initial.transition(from: initial, mode: .broadcasting, operation: "start"))
        XCTAssertEqual(initial.transition(from: initial, mode: .broadcasting, operation: "pause"), .paused)
        XCTAssertEqual(initial.transition(from: initial, mode: .paused, operation: "resume"), .broadcasting)
        XCTAssertEqual(initial.transition(from: initial, mode: .paused, operation: "stop"), .idle)
        for bad: [String: Any] in [
            ["hide": 1], ["enableMic": "true"], ["livePusherId": 43], ["fps": true],
            ["fps": 100], ["pushUrl": NSNull()], ["position": ["width": -13]], ["position": ["top": Double.infinity]],
            ["isVoip": true], ["maxBitrate": Int.max], ["devicePosition": "side"],
        ] { XCTAssertNil(update(bad)) }
    }

    func testDocumentExportFreezesOnlyOwnedFilesAndRetainsExtension() async throws {
        let manager = FileManager.default
        let root = manager.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        let files = MiniProgramFileSystem(rootDirectory: root)
        defer { try? manager.removeItem(at: root) }
        let source = files.makeTempPath(ext: "txt")
        try Data("first".utf8).write(to: source.fileURL)
        let request = try XCTUnwrap(
            MiniProgramDocumentExport(["filePath": source.wxPath, "fileName": "示例.txt"], files: files))
        let staged = try request.snapshot()
        defer { try? manager.removeItem(at: staged.deletingLastPathComponent()) }
        try Data("second".utf8).write(to: source.fileURL)
        XCTAssertEqual(try Data(contentsOf: staged), Data("first".utf8))
        XCTAssertEqual(staged.lastPathComponent, "示例.txt")
        for name in [
            "", "../renamed.txt", "a/b.txt", "a\\b.txt", ".hidden.txt", "a\u{202e}.txt", "other.jpg", "other.txt ",
        ] {
            XCTAssertNil(MiniProgramDocumentExport(["filePath": source.wxPath, "fileName": name], files: files))
        }
        for path in [
            "file:///any.txt", "wxfile://sdk/foo.txt", "wxfile://usr/../foo.txt", "wxfile://buffer/key",
            "https://fixture.invalid/any.txt", "/package.txt", "wxfile://temp/",
        ] {
            XCTAssertNil(MiniProgramDocumentExport(["filePath": path], files: files))
        }
    }

    func testImageCropLibraryScaleAndOrientedLocalPixels() async throws {
        typealias Crop = MiniProgramImageCrop
        let context = try XCTUnwrap(
            CGContext(
                data: nil, width: 96, height: 64, bitsPerComponent: 8, bytesPerRow: 0,
                space: CGColorSpaceCreateDeviceRGB(), bitmapInfo: CGImageAlphaInfo.noneSkipLast.rawValue))
        context.setFillColor(red: 1, green: 0, blue: 0, alpha: 1)
        context.fill(CGRect(x: 0, y: 0, width: 48, height: 64))
        context.setFillColor(red: 0, green: 0, blue: 1, alpha: 1)
        context.fill(CGRect(x: 48, y: 0, width: 48, height: 64))
        let original = try XCTUnwrap(context.makeImage())
        let bytes = NSMutableData()
        let destination = try XCTUnwrap(
            CGImageDestinationCreateWithData(bytes, UTType.jpeg.identifier as CFString, 1, nil))
        CGImageDestinationAddImage(destination, original, [kCGImagePropertyOrientation: 6] as CFDictionary)
        XCTAssertTrue(CGImageDestinationFinalize(destination))
        let input = try XCTUnwrap(Crop.decode(bytes as Data))
        XCTAssertEqual(input.width, 64)
        XCTAssertEqual(input.height, 96)
        XCTAssertNil(Crop.decode(Data([0, 0, 0])))
        let crop = try XCTUnwrap(Crop(["src": "wxfile://usr/photo.jpg", "cropScale": "4:3", "width": 4, "height": 3]))
        let result = try XCTUnwrap(crop.render(input, visible: CGRect(x: 2, y: 13, width: 60, height: 45)))
        let output = try XCTUnwrap(Crop.decode(result))
        XCTAssertEqual(output.width, 60)
        XCTAssertEqual(output.height, 45)
        XCTAssertNil(crop.render(input, visible: CGRect(x: 111, y: 0, width: 35, height: 12)))
        for scale in ["16:9", "9:16", "1:1", "5:4", "4:5", "3:4"] {
            XCTAssertNotNil(Crop(["src": "/icon.jpg", "cropScale": scale]))
        }
        for bad in [
            ["src": "https://fixture.invalid/image.png"], ["src": "../not-local"],
            ["src": "a.png", "cropScale": "5:0"], ["src": "a.png", "width": 1, "height": true],
            ["src": "a.png", "width": 1, "height": 1, "cropScale": "3:4"],
        ] as [[String: Any]] { XCTAssertNil(Crop(bad)) }
    }

    func testHostPreflightAndPageAPIsUseTheActualOwner() async throws {
        var metadata = MiniProgramMetadata()
        metadata.requestDomains = ["https://fixture.invalid"]
        metadata.wsRequestDomains = ["wss://ws.fixture.invalid:9443"]
        let policy = MiniProgramNetworkPolicy(metadata)
        for (api, url, allow) in [
            ("websocket", "wss://ws.fixture.invalid:9443/ws", true),
            ("websocket", "wss://ws.fixture.invalid/ws", false),
            ("request", "https://fixture.invalid/path?q=1", true),
            ("uploadFile", "https://fixture.invalid/path", false),
            ("download", "https://fixture.invalid/foo", false), ("request", "http://localhost/", false),
        ] {
            let row = policy.check(["api": api, "url": url])
            XCTAssertEqual(row["isInDomainList"] as? Bool, allow)
            XCTAssertEqual(row["isInLAN"] as? Bool, false)
            XCTAssertEqual(row["isLocalHost"] as? Bool, url.contains("localhost"))
        }
        XCTAssertNil(policy.check(["api": "invalid", "url": "wss://ws.fixture.invalid:9443"])["isInDomainList"])
        try await withDual(app: "App({});") { host in
            let page = try XCTUnwrap(host.currentPage)
            let info = host.handleSyncJSAPI(event: "getSystemInfoAsync", params: [:])
            XCTAssertEqual(info?["errMsg"] as? String, "getSystemInfoAsync:ok")
            XCTAssertNotNil(info?["windowWidth"])
            let results = try await page.webView.callAsyncJavaScript(
                """
                const call=(name,options)=>new Promise(resolve=>WeixinJSBridge.invoke(name,options,resolve));
                const network=await call("checkNetworkAPIURL",{api:"websocket",url:"wss://fixture.invalid/endpoint"});
                const disabled=await call("disableScrollBounce",{disable:true});
                const style=document.documentElement.style.overscrollBehaviorY;
                const enabled=await call("disableScrollBounce",{disable:false});
                const bad=await call("disableScrollBounce",{disable:"false"});
                const rotation=await call("setPageOrientation",{orientation:"unknown"});
                const hidden=await call("openSystemSetting",{type:"other"});
                return [network.errMsg,network.isInDomainList,disabled.errMsg,style,enabled.errMsg,
                    document.documentElement.style.overscrollBehaviorY==="none",
                    bad.errMsg.includes(":fail"),rotation.errMsg.includes(":fail"),hidden.errMsg.includes(":fail")].join("|");
                """, arguments: [:], in: nil, contentWorld: .page)
            XCTAssertEqual(
                results as? String,
                "checkNetworkAPIURL:ok|false|disableScrollBounce:ok|none|disableScrollBounce:ok|false|true|true|true")
        }
    }

    func testSkylineConditionalBranchesCommentsAndNamespacedTap() async throws {
        let template = """
            <!-- ordinary package comment -->
            <view wx:if="{{first}}">First</view>
            <view wx:elif="{{next}}">Second</view>
            <view wx:else>Last</view>
            <block wx:for="{{pairs}}" wx:for-index="name" wx:for-item="entry">
               <text>{{name}}={{entry}}</text>
            </block>
            <button bind:tap="change" id="next">Next</button>
            """
        XCTAssertNotNil(MiniProgramWebRenderer.parse(template))
        for bad in [
            "<view wx:else>orphan</view>", "<view wx:if=\"{{condition}}\" wx:else/>",
            "<view bind:tap=\"x\" bindtap=\"y\"/>", "<view wx:for-item=\"__proto__\"/>",
            "<!-- unfinished", "<!-- a --><!DOCTYPE x><text>test</text>", "<view onclick=\"bad\"/>",
        ] {
            XCTAssertNil(MiniProgramWebRenderer.parse(bad))
        }
        try await withDual(
            app: """
                App({});
                __wxRoute="pages/index/index";__wxRouteBegin=true;
                Page({data:{first:false,next:true,pairs:{key:"Value"}},change(){this.setData({next:false})}})
                """, files: ["/pages/index/index.wxml": template],
            routePlan: #"{"requestedRenderer":"skyline","scripts":[]}"#
        ) { host in
            try await self.waitFor { host.state.webContentReady }
            let page = try XCTUnwrap(host.currentPage)
            let initial = try await page.webView.evaluateJavaScript("document.body.innerText") as? String ?? ""
            XCTAssertTrue(initial.contains("Second") && initial.contains("key=Value"), initial)
            XCTAssertFalse(initial.contains("First") || initial.contains("Last"), initial)
            _ = try await page.webView.evaluateJavaScript(
                """
                document.querySelector('#next').__wxElement.triggerEvent('tap',{x:10,y:5},{bubbles:true,composed:true});void 0
                """)
            var updated = ""
            for _ in 0..<20 {
                updated = try await page.webView.evaluateJavaScript("document.body.innerText") as? String ?? ""
                if updated.contains("Last") { break }
                try await Task.sleep(for: .milliseconds(45))
            }
            XCTAssertTrue(updated.contains("Last") && !updated.contains("Second"), updated)
        }
    }

    func testSelectorQueryReturnsBoundWebGLNodeOnRenderedPage() async throws {
        try await exerciseCanvasBinding(phoneView: false)
    }

    func testPhoneViewCanvasBinding() async throws {
        try await exerciseCanvasBinding(phoneView: true)
    }

    private func exerciseCanvasBinding(phoneView: Bool) async throws {
        try await withDual(
            app: """
                App({});
                __wxRoute="pages/index/index";__wxRouteBegin=true;
                Page({data:{show:true},drop(){this.setData({show:false})},onReady(){setTimeout(()=>{
                  const log=s=>wx.setStorageSync("selectorGL",String(s));
                  try{
                    wx.createSelectorQuery().select('#surface').fields({node:true,size:true}).exec(result=>{
                      try{
                        const c=result[0]?.node;
                        if(!c)return log('missing node');
                        c.width=18;c.height=12;
                        const gl=c.getContext('webgl');
                        if(!gl)return log('missing gl');
                        gl.clearColor(1,0,1,1);gl.clear(gl.COLOR_BUFFER_BIT);
                        const data=new Uint8Array(4);gl.readPixels(1,1,1,1,gl.RGBA,gl.UNSIGNED_BYTE,data);
                        log([c.width,c.height,...data].join(','));
                        wx.createSelectorQuery().select('#flat').fields({node:true}).exec(nodes=>{
                          const c2=nodes[0].node;c2.width=15;c2.height=9;
                          const g=c2.getContext('2d');g.fillStyle='#33aa44';g.fillRect(0,0,15,9)
                        })
                      }catch(e){log(e)}
                    })
                  }catch(e){log(e)}
                },190)}})
                """,
            view: "void 0;",
            files: [
                "/pages/index/index.wxml": """
                <button id="drop" bindtap="drop">Remove</button>
                <block wx:if="{{show}}">
                  <canvas id="surface" type="webgl" style="width:120px;height:80px;"/>
                  <canvas id="flat" type="2d" style="width:120px;height:80px;"/>
                </block>
                """
            ], routePlan: #"{"requestedRenderer":"skyline","scripts":["/first.js"]}"#, phoneView: phoneView
        ) { host in
            for _ in 0..<45 {
                if self.storage(host, "selectorGL") != nil { break }
                try await Task.sleep(for: .milliseconds(55))
            }
            let page = try XCTUnwrap(host.currentPage)
            XCTAssertEqual(self.storage(host, "selectorGL"), "18,12,255,0,255,255")
            var pixels = ""
            for _ in 0..<30 {
                if phoneView {
                    // iOS surfaces are painted through the canvas manager rather than DOM canvas tags.
                    pixels = page.canvasLinks.keys.compactMap { id -> String? in
                        guard let image = page.canvasManager.snapshot(id),
                            let pixel = page.canvasManager.getImageData(id: id, x: 1, y: 1, width: 1, height: 1)
                        else { return nil }
                        return "\(image.width),\(image.height)," + pixel.map(String.init).joined(separator: ",")
                    }.sorted(by: >).joined(separator: "|")
                } else {
                    pixels =
                        try await page.webView.evaluateJavaScript(
                            """
                            Array.from(document.querySelectorAll('wx-canvas canvas'), c=>{
                              const g=c.getContext('2d'),pixel=g?.getImageData(1,1,1,1).data||[];
                              return [c.width,c.height,...pixel].join(',')
                            }).join('|')
                            """) as? String ?? "-"
                }
                if pixels == "18,12,255,0,255,255|15,9,51,170,68,255" { break }
                try await Task.sleep(for: .milliseconds(45))
            }
            let ids = phoneView ? Array(page.canvasLinks.keys) : Array(page.domCanvases)
            XCTAssertEqual(ids.count, 2)
            XCTAssertEqual(
                pixels, "18,12,255,0,255,255|15,9,51,170,68,255",
                "canvas=\(ids), logs=\(host.state.diagnosticLogs.suffix(6))")
            _ = try await page.webView.evaluateJavaScript(
                """
                document.querySelector('#drop').__wxElement.triggerEvent('tap',{x:10,y:5},{bubbles:true,composed:true});void 0
                """)
            try await self.waitFor { page.domCanvases.isEmpty && page.canvasLinks.isEmpty }
            for id in ids {
                XCTAssertNil(page.canvasLinks[id])
                XCTAssertNil(page.canvasManager.instance(id))
            }
        }
    }

    func testRenderedLivePlayerContextPlaysAndSnapshotsLocalVideo() async throws {
        try await exerciseLivePlayer(phoneView: false)
    }

    func testPhoneViewLivePlayer() async throws {
        try await exerciseLivePlayer(phoneView: true)
    }

    private func exerciseLivePlayer(phoneView: Bool) async throws {
        let video = try await silentVideo()
        try await withDual(
            app: """
                App({});
                __wxRoute="pages/index/index";__wxRouteBegin=true;
                Page({data:{show:true},state(e){if(e.detail.code===2004) wx.setStorageSync("playing","yes")},
                  problem(e){wx.setStorageSync("lpWarn",JSON.stringify(e.detail))},
                  onReady(){setTimeout(()=>{
                    const store=v=>wx.setStorageSync('lpResult',String(v));
                    try {
                      const ctx=wx.createLivePlayerContext("live",this);
                      const fail=e=>store(e.errMsg);
                      ctx.play({fail,success:()=>ctx.snapshot({fail,success:r=>{
                        const p=r.tempImagePath||r.tempFilePath;
                        ctx.stop({fail,success:()=>{store(p);this.setData({show:false})}})
                      }})})
                    } catch(e){store(e)}
                  },240)}
                })
                """,
            view: "void 0;",
            files: [
                "/pages/index/index.wxml": """
                <view>Player</view>
                <live-player wx:if="{{show}}" id="live" src="/fixture.mp4" mode="live" muted="{{true}}"
                  bindstatechange="state" binderror="problem" style="width:160px;height:96px;"/>
                """
            ], assets: ["/fixture.mp4": video], routePlan: #"{"requestedRenderer":"skyline","scripts":["/first.js"]}"#, phoneView: phoneView
        ) { host in
            let page = try XCTUnwrap(host.currentPage)
            for _ in 0..<55 {
                if self.storage(host, "lpResult") != nil { break }
                try await Task.sleep(for: .milliseconds(65))
            }
            let result = self.storage(host, "lpResult") ?? ""
            let layout = try await page.webView.evaluateJavaScript("document.body.innerHTML.slice(0,670)") as? String
            XCTAssertTrue(
                result.hasPrefix("wxfile://"),
                "result=\(result),warning=\(self.storage(host,"lpWarn") ?? "-"), layout=\(layout ?? "-"),logs=\(host.state.diagnosticLogs.suffix(5))"
            )
            if result.hasPrefix("wxfile://") {
                try await self.waitFor { self.storage(host, "playing") == "yes" }
                let bytes = await host.loadMediaData(result)
                XCTAssertEqual(bytes.flatMap(MiniProgramImageCodec.mime), "image/png")
                var count = 1
                for _ in 0..<20 {
                    count = try await page.webView.evaluateJavaScript("window.__ltPageVideos?.size||0") as? Int ?? -1
                    if count == 0 { break }
                    try await Task.sleep(for: .milliseconds(40))
                }
                XCTAssertEqual(count, 0)
            }
        }
    }

    func testLocalHLSChecksFolderTrackAndSegmentBoundaries() async throws {
        let sample = try transportFixture()
        let pair = try MiniProgramTransportStream.convert(sample, duration: 1, sequence: 1, position: 0)
        XCTAssertNoThrow(try MiniProgramHLS.validateFragment(pair.body))
        XCTAssertThrowsError(try MiniProgramHLS.validateFragment(Data(pair.body.dropLast())))
        XCTAssertThrowsError(try MiniProgramHLS.validateFragment(Data("junkmoofxxxxmdat0000".utf8)))
        XCTAssertThrowsError(try MiniProgramHLS.mime(for: Data("junkftypmoovavc1avcC\u{1}1234".utf8)))
        var damaged = pair.header
        let avc = try XCTUnwrap(damaged.range(of: Data("avcC".utf8)))
        damaged.replaceSubrange(avc.lowerBound - 4..<avc.lowerBound, with: [255, 255, 255, 255])
        XCTAssertThrowsError(try MiniProgramHLS.mime(for: damaged))
        for base in ["/assets/", "wxfile://usr/streams/"] {
            let manifest = "#EXTM3U\n#EXTINF:1,\nchunk.ts\n#EXT-X-ENDLIST"
            let stream = try await MiniProgramHLS.openLocal(base + "index.m3u8") { path in
                if path == base + "index.m3u8" { return Data(manifest.utf8) }
                return path == base + "chunk.ts" ? sample : nil
            }
            XCTAssertEqual(stream.takeInitial(), pair.header + pair.body)
            guard case .end = try await stream.next() else { return XCTFail("missing end") }
            for leak in [
                "../private/raw.ts", "wxfile://sdk/private", "https://fixture.invalid/chunk.ts",
                "file:///wrong", "//other.invalid/out.ts", "%2e%2e/secret", "chunk.ts?token=key",
            ] {
                do {
                    _ = try await MiniProgramHLS.openLocal(base + "index.m3u8") { path in
                        if path != base + "index.m3u8" {
                            XCTFail("unexpected asset read")
                            return sample
                        }
                        return Data(manifest.replacingOccurrences(of: "chunk.ts", with: leak).utf8)
                    }
                    XCTFail("accepted \(leak)")
                } catch MiniProgramHLS.Failure.origin {}
            }
        }
    }

    func testRenderedLivePlayerReadsLocalTSPlaylistThroughThePageBridge() async throws {
        let sample = try transportFixture()
        let manifest = "#EXTM3U\n#EXT-X-TARGETDURATION:1\n#EXTINF:1,\na.ts\n#EXTINF:1,\nb.ts\n#EXT-X-ENDLIST"
        try await withDual(
            app: """
                App({});
                __wxRoute="pages/index/index";__wxRouteBegin=true;
                Page({state(e){if(e.detail.code===2004)wx.setStorageSync("tsPage","playing")},
                  onReady(){setTimeout(()=>{
                    wx.createLivePlayerContext('source',this).play({fail:e=>wx.setStorageSync("tsPage",e.errMsg)})
                  },260)}
                })
                """,
            files: [
                "/pages/index/index.wxml": """
                <view>Local HLS</view>
                <live-player id="source" src="/test/stream.m3u8" muted="{{true}}" mode="live"
                  bindstatechange="state" style="width:160px;height:96px;"/>
                """, "/test/stream.m3u8": manifest,
            ], assets: ["/test/a.ts": sample, "/test/b.ts": sample],
            routePlan: #"{"requestedRenderer":"skyline","scripts":[]}"#
        ) { host in
            let page = try XCTUnwrap(host.currentPage)
            var result = ""
            for _ in 0..<65 {
                result =
                    try await page.webView.evaluateJavaScript(
                        """
                        (()=>{const v=document.querySelector('video[data-lt-media]');
                          return v&&v.buffered.length?[v.videoWidth,v.videoHeight,v.buffered.end(0)>1.8].join(','):""})()
                        """) as? String ?? ""
                if result == "64,48,true", self.storage(host, "tsPage") == "playing" { break }
                try await Task.sleep(for: .milliseconds(70))
            }
            XCTAssertEqual(result, "64,48,true", String(describing: host.state.diagnosticLogs.suffix(5)))
            XCTAssertEqual(self.storage(host, "tsPage"), "playing")
        }
    }

    func testRenderedPusherForwardsTheNativeIdentifiersWithoutOpeningDevices() async throws {
        try await exercisePusherBinding(phoneView: false)
    }

    func testPhoneViewPusherBinding() async throws {
        try await exercisePusherBinding(phoneView: true)
    }

    private func exercisePusherBinding(phoneView: Bool) async throws {
        // Capture only the offline fixture's component request. No microphone,
        // camera or destination is configured, and macOS must reject capture.
        try await withDual(
            app: """
                App({});
                __wxRoute="pages/index/index";__wxRouteBegin=true;
                Page({failure(e){wx.setStorageSync("pusherError",String(e.detail.errMsg))}})
                """,
            view: """
                (()=>{
                  const bridge=window.WeixinJSBridge,invoke=bridge.invoke;
                  bridge.invoke=function(name,args,...rest){
                    if(/^insert(XWeb)?LivePusher$/.test(name)) {
                      const p=typeof args==="string"?JSON.parse(args):args;
                      window.__fixturePusher={event:name,body:JSON.parse(JSON.stringify(p))};
                    }
                    return invoke.call(this,name,args,...rest)
                  }
                })()
                """,
            files: [
                "/pages/index/index.wxml": """
                <view>Capture disabled</view>
                <live-pusher id="push" enable-camera="{{false}}" enable-mic="{{false}}"
                  autopush="{{false}}" binderror="failure" style="width:214px;height:136px;" />
                """
            ],
            routePlan: #"{"requestedRenderer":"skyline","scripts":["/first.js"]}"#, phoneView: phoneView
        ) { host in
            let page = try XCTUnwrap(host.currentPage)
            var captured: [String: Any]?
            for _ in 0..<38 {
                captured = try await page.webView.evaluateJavaScript("window.__fixturePusher||null") as? [String: Any]
                if captured != nil { break }
                try await Task.sleep(for: .milliseconds(55))
            }
            let event = try XCTUnwrap(captured?["event"] as? String)
            let body = try XCTUnwrap(captured?["body"] as? [String: Any])
            let options = try XCTUnwrap(MiniProgramLiveOptions(event, body), String(describing: body))
            XCTAssertFalse(options.microphone)
            XCTAssertFalse(options.mic)
            XCTAssertTrue(options.muted)
            XCTAssertFalse(options.enabled)
            XCTAssertEqual(options.transition(from: nil, mode: .idle, operation: nil), .idle)
            XCTAssertNotNil(options.identifier as? Int)
            XCTAssertTrue(options.url.isEmpty)
            XCTAssertNil(host.state.hostConsent)
            try await self.waitFor { self.storage(host, "pusherError")?.contains("unavailable") == true }
        }
    }

    func testReleaseImagePolicyIsLimitedToWebKitDisplay() async throws {
        var session = makeSession()
        session.metadata.downloadDomains = ["https://registered.invalid"]
        let policy = MiniProgramNetworkPolicy(displaying: session)
        XCTAssertTrue(policy.publicDisplayImages)
        let directives = policy.pageContentPolicy.components(separatedBy: "; ")
        XCTAssertTrue(directives.contains { $0.hasPrefix("img-src ") && $0.split(separator:" ").contains("https:") })
        XCTAssertFalse(directives.contains { !$0.hasPrefix("img-src ") && $0.split(separator:" ").contains("https:") })
        let other = try XCTUnwrap(URL(string: "https://other.invalid/logo.jpg"))
        for kind: MiniProgramNetworkPolicy.Kind in [.request,.upload,.download,.business] {
            XCTAssertFalse(policy.allows(other, for: kind))
        }
        XCTAssertFalse(policy.permitsRedirect(from: URL(string:"https://registered.invalid/a")!, to:other,kind:.download))
        let rules = try await MiniProgramPageViewInstance.compileImageRules()
        XCTAssertNotNil(rules)
        for i in 0..<5 {
            var restricted = session
            switch i {
            case 0: restricted.launchInfo.isBuiltInDemo = true
            case 1: restricted.launchInfo.localWxapkgBase64 = "fixture"
            case 2: restricted.launchInfo.versionType = 1
            case 3: restricted.metadata.appVersion = 0
            default: restricted.launchInfo.appId = "different"
            }
            let limited = MiniProgramNetworkPolicy(displaying: restricted)
            XCTAssertFalse(limited.publicDisplayImages)
            XCTAssertEqual(limited.pageContentPolicy, MiniProgramNetworkPolicy(session.metadata).pageContentPolicy)
        }
    }

    func testReleaseTemplateAcceptsExternalImagesButNotOtherMedia() async throws {
        let renderer = MiniProgramWebRenderer(route: "pages/start", root: "", requested: "skyline", config: [:],
                                             policy: .init(displaying: makeSession()))
        let template = """
            <image src="{{photo}}" /><cover-image src="//other.invalid/icon.png" />
            <image src="https://user@other.invalid/a.jpg" /><video src="{{photo}}" />
            <image src="file:///private/a" /><image src="http://other.invalid/b.jpg" />
            """
        let tree = try XCTUnwrap(MiniProgramWebRenderer.parse(template))
        let view = WKWebView(frame:.zero)
        _ = try await view.evaluateJavaScript("window.__wxAppCode__=Object.create(null);void 0")
        let active = try await renderer.activate(in:view,template:tree)
        XCTAssertTrue(active)
        let result = try await view.evaluateJavaScript("""
            window.__wxAppCode__['pages/start.wxml']({photo:'https://other.invalid/a.png'}).children.map(n=>n.attr.src||'-')
            """)
        XCTAssertEqual(result as? [String],["https://other.invalid/a.png","https://other.invalid/icon.png","-","-","-","https://other.invalid/b.jpg"])
    }

    func testRawTemplateOnlySuppliesTrustedMediaOriginsAndComponentKeys() async throws {
        var metadata = MiniProgramMetadata()
        metadata.downloadDomains = ["https://assets.invalid:9443", "*.invalid"]
        let policy = MiniProgramNetworkPolicy(metadata)
        XCTAssertEqual(policy.pageDownloadOrigins, ["https://assets.invalid:9443"])
        let renderer = MiniProgramWebRenderer(
            route: "pages/start", root: "", requested: "skyline", config: [:], policy: policy)
        let template = """
            <scroll-view scroll-y data-id="example" aria-label="Item">
              <image src="{{photo}}" />
              <canvas canvas-id="sample" />
            </scroll-view>
            """
        let tree = try XCTUnwrap(MiniProgramWebRenderer.parse(template))
        XCTAssertNil(MiniProgramWebRenderer.parse("<button open-type=\"share\"/>"))
        XCTAssertNil(MiniProgramWebRenderer.parse("<button openType=\"share\"/>"))
        XCTAssertNil(MiniProgramWebRenderer.parse("<view hover-class=\"one\" hoverClass=\"two\"/>"))
        let configuration = WKWebViewConfiguration()
        configuration.websiteDataStore = .nonPersistent()
        let view = WKWebView(frame: CGRect(x: 0, y: 0, width: 64, height: 64), configuration: configuration)
        defer { view.stopLoading() }
        _ = try await view.evaluateJavaScript("window.__wxAppCode__=Object.create(null);void 0")
        let activated = try await renderer.activate(in: view, template: tree)
        XCTAssertTrue(activated)
        // Evaluate only the virtual tree. No <image> or network request is created.
        let result = try await view.callAsyncJavaScript(
            """
            const virtual=photo=>window.__wxAppCode__["pages/start.wxml"]({photo}).children[0];
            const root=virtual("wxfile://usr/local.png");
            const paths=["https://assets.invalid:9443/a.png","https://assets.invalid/a.png",
              "https://other.invalid/a.png","https://user@assets.invalid:9443/a.png","//assets.invalid:9443/a",
              "file:///private/a","wxfile://usr/local.png","/assets/local.png"];
            return [root.attr.scrollY,root.attr["data-id"],root.attr["aria-label"],root.children[1].attr.canvasId,
              ...paths.map(p=>virtual(p).children[0].attr.src||"-")].join("|")
            """, arguments: [:], in: nil, contentWorld: .page)
        XCTAssertEqual(
            result as? String,
            "true|example|Item|sample|https://assets.invalid:9443/a.png|-|-|-|-|-|wxfile://usr/local.png|/assets/local.png"
        )
    }

    func testHLSRandomSeekRollbackAndEOFReplayKeepTheRightCursor() async throws {
        let sample = try transportFixture()
        let list =
            "#EXTM3U\n#EXT-X-TARGETDURATION:1\n" + (0..<65).map { "#EXTINF:1,\n\($0).ts\n" }.joined() + "#EXT-X-ENDLIST"
        let media = Dictionary(uniqueKeysWithValues: (0..<65).map { ("/media/\($0).ts", sample) })
        let bytes = Data(list.utf8)
        let original = try await MiniProgramHLS.openLocal("/media/a.m3u8") { path in
            path.hasSuffix("m3u8") ? bytes : media[path]
        }
        XCTAssertEqual(original.duration, 65)
        for invalid in [-1.0, 66.0, .infinity, .nan] {
            do { _ = try await original.positioned(at: invalid); XCTFail("invalid seek") } catch MiniProgramHLS.Failure
                .invalid
            {}
        }
        let candidate = try await original.positioned(at: 62.5)
        XCTAssertEqual(candidate.startOffset, 62)
        XCTAssertEqual(candidate.initialTime, 62.5)
        guard case .segment = try await original.next() else { return XCTFail("original cursor was moved") }
        let damaged = Data([0, 0, 0, 16]) + Data("ftypisom0000".utf8)
        try await withDual(
            app: "App({})", files: ["/media/a.m3u8": list],
            assets: media.merging(["/media/fail.mp4": damaged]) { _, x in x }
        ) { host in
            let page = try XCTUnwrap(host.currentPage)
            @MainActor func call(_ event: String, _ p: [String: Any]) async throws -> String {
                let value = try await page.webView.callAsyncJavaScript(
                    """
                    return await new Promise(resolve=>WeixinJSBridge.invoke(name,{...parameters,videoPlayerId:78},r=>resolve(r.errMsg)))
                    """, arguments: ["name": event, "parameters": p], in: nil, contentWorld: .page)
                return try XCTUnwrap(value as? String)
            }
            let first = try await call("insertVideoPlayer", ["src": "/media/a.m3u8", "muted": true])
            XCTAssertEqual(first, "insertVideoPlayer:ok")
            let old = try XCTUnwrap(page.mediaStreams["video:78"])
            _ = try await page.webView.evaluateJavaScript("window.oldVideo=document.querySelector('video');void 0")
            let failed = try await call("updateVideoPlayer", ["src": "/media/fail.mp4"])
            XCTAssertTrue(failed.contains(":fail"))
            let survived = try await page.webView.evaluateJavaScript(
                """
                document.querySelectorAll('video').length===1 && oldVideo===document.querySelector('video') &&
                    !!oldVideo.buffered.length && window.__ltPageStages.size===0
                """)
            XCTAssertTrue(survived as? Bool == true)
            XCTAssertTrue(page.mediaStreams["video:78"] === old)
            let buffered = try await call("operateVideoPlayer", ["type": "seek", "data": [0.25, "accurate"]])
            XCTAssertEqual(buffered, "operateVideoPlayer:ok")
            XCTAssertTrue(page.mediaStreams["video:78"] === old)
            let reset = try await call("operateVideoPlayer", ["type": "stop"])
            XCTAssertEqual(reset, "operateVideoPlayer:ok")
            XCTAssertTrue(page.mediaStreams["video:78"] === old)
            let sought = try await call("operateVideoPlayer", ["type": "seek", "data": [63.35, "accurate"]])
            XCTAssertEqual(sought, "operateVideoPlayer:ok")
            let current = try XCTUnwrap(page.mediaStreams["video:78"])
            XCTAssertNotEqual(current.token, old.token)
            let observed = try await page.webView.evaluateJavaScript(
                """
                (()=>{const v=document.querySelector('video');return [v.currentTime,v.buffered.start(0),v.buffered.end(0),v.duration]})()
                """)
            let timings = try XCTUnwrap(observed as? [Double])
            XCTAssertEqual(timings[0], 63.35, accuracy: 0.08)
            XCTAssertEqual(timings[1], 63, accuracy: 0.1)
            XCTAssertEqual(timings[3], 65, accuracy: 0.12)
            let played = try await call("operateVideoPlayer", ["type": "play"])
            XCTAssertEqual(played, "operateVideoPlayer:ok")
            try await self.waitFor { page.completedMedia["video:78"] != nil }
            let replay = try await call("operateVideoPlayer", ["type": "seek", "data": [2.25]])
            XCTAssertEqual(replay, "operateVideoPlayer:ok")
            XCTAssertEqual(page.mediaStreams["video:78"]?.initialTime, 2.25)
            let removed = try await call("removeVideoPlayer", [:])
            XCTAssertEqual(removed, "removeVideoPlayer:ok")
            XCTAssertTrue(page.mediaStreams.isEmpty && page.completedMedia.isEmpty)
        }
    }

    func testLiveRecoveryAndVideoPressureAreBoundedAndDoNotChangeGrants() throws {
        typealias Options = MiniProgramLiveOptions
        let original = try XCTUnwrap(
            Options(
                "insertLivePusher",
                [
                    "livePusherId": 20,
                    "pushUrl": "rtmps://fixture.invalid/live/first", "position": ["width": 200, "height": 100],
                    "minBitrate": 500, "maxBitrate": 1000, "enableMic": true, "autopush": true,
                ]))
        func update(_ input: [String: Any]) -> Options? {
            Options("updateLivePusher", input.merging(["livePusherId": 20]) { v, _ in v }, previous: original)
        }
        let move = try XCTUnwrap(update(["position": ["top": 51], "needAudioVolume": true, "beauty": 3]))
        XCTAssertTrue(move.preservesRequest(original))
        XCTAssertTrue(move.needsVolume)
        XCTAssertEqual(move.minimumBitrate, 500_000)
        XCTAssertFalse(try XCTUnwrap(update(["muted": true])).preservesRequest(original))
        XCTAssertFalse(try XCTUnwrap(update(["hide": true])).preservesRequest(original))
        XCTAssertFalse(try XCTUnwrap(update(["devicePosition": "back"])).preservesRequest(original))
        XCTAssertFalse(
            try XCTUnwrap(update(["pushUrl": "rtmps://fixture.invalid/live/new"])).preservesRequest(original))
        XCTAssertNil(update(["maxBitrate": 400]))
        XCTAssertNil(update(["beauty": 10]))
        XCTAssertNil(update(["whiteness": true]))
        XCTAssertNil(Options.microphoneLevel(true))
        XCTAssertNil(Options.microphoneLevel(Double.nan))
        XCTAssertNil(Options.microphoneLevel(1.01))
        XCTAssertEqual(Options.microphoneLevel(0.5), 0.5)
        var rates = MiniProgramLiveBitrate(move)
        rates.update(backlog: 120_000, dropped: false, apply: { _ in false })
        XCTAssertEqual(rates.current, 1_000_000)
        for _ in 0..<10 { rates.update(backlog: 120_000, dropped: false, apply: { _ in true }) }
        XCTAssertEqual(rates.current, 500_000)
        rates.update(backlog: 0, dropped: false, apply: { _ in true })
        XCTAssertEqual(rates.current, 500_000)
        for _ in 0..<20 { rates.update(backlog: 0, dropped: false, apply: { _ in true }) }
        XCTAssertEqual(rates.current, 1_000_000)
        var recovery = MiniProgramLiveRecovery()
        XCTAssertNil(recovery.nextDelay())
        recovery.published()
        XCTAssertEqual(recovery.nextDelay(), 1)
        recovery.published()
        XCTAssertEqual(recovery.nextDelay(), 3)
        recovery.published()
        XCTAssertNil(recovery.nextDelay())
    }

    func testLiveEffectsPreviewAndMicrophoneSilenceWithoutDevice() throws {
        let options = try XCTUnwrap(
            MiniProgramLiveOptions(
                "insertLivePusher",
                [
                    "livePusherId": 12, "position": ["width": 240, "height": 160],
                    "beauty": 3, "whiteness": 4, "localMirror": "disable",
                ]))
        XCTAssertFalse(options.mirroredPreview)
        let effects = MiniProgramLiveEffects()
        var input: CVPixelBuffer?
        XCTAssertEqual(CVPixelBufferCreate(nil, 160, 96, kCVPixelFormatType_32BGRA, nil, &input), kCVReturnSuccess)
        let pixel = try XCTUnwrap(input)
        CVPixelBufferLockBaseAddress(pixel, [])
        memset(CVPixelBufferGetBaseAddress(pixel), 128, CVPixelBufferGetBytesPerRow(pixel) * 96)
        CVPixelBufferUnlockBaseAddress(pixel, [])
        let filtered = try XCTUnwrap(effects.process(pixel, options: options))
        XCTAssertFalse(pixel === filtered)
        let frame = try XCTUnwrap(MiniProgramLiveEffects.displaySample(for: filtered, timestamp: .zero))
        XCTAssertTrue(CMSampleBufferDataIsReady(frame))
        XCTAssertEqual(CVPixelBufferGetWidth(try XCTUnwrap(CMSampleBufferGetImageBuffer(frame))), 160)
        let encoder = try XCTUnwrap(MiniProgramLiveVideoEncoder(width: 160, height: 96, fps: 15, bitrate: 300_000))
        XCTAssertTrue(encoder.setBitrate(240_000))
        XCTAssertFalse(encoder.setBitrate(0))
        for common: AVAudioCommonFormat in [.pcmFormatInt16, .pcmFormatFloat32, .pcmFormatInt32] {
            for interleaved in [true, false] {
                let format = try XCTUnwrap(
                    AVAudioFormat(commonFormat: common, sampleRate: 44_100, channels: 2, interleaved: interleaved))
                let buffer = try XCTUnwrap(AVAudioPCMBuffer(pcmFormat: format, frameCapacity: 20))
                buffer.frameLength = 20
                for channel in UnsafeMutableAudioBufferListPointer(buffer.mutableAudioBufferList) {
                    memset(channel.mData, 0, Int(channel.mDataByteSize))
                }
                XCTAssertEqual(MiniProgramLiveAudioEncoder.apply(gain: 0.5, to: buffer), 0)
                XCTAssertNil(MiniProgramLiveAudioEncoder.apply(gain: -1, to: buffer))
            }
        }
    }

    func testSkylinePackageLinksLocalImportsDataOnlyComponentsAndPureWXS() async throws {
        let source = """
            <wxs module="price" src="../../helpers/price.wxs"/>
            <wxs module="tag">module.exports.small=function(v){return v < 3 && v > 0 ? 'small' : 'big';};</wxs>
            <import src="../../shared/row.wxml" />
            <include src="./header.wxml" />
            <block wx:for="{{rows}}">
              <template is="cell" data="{{...item, n:index + 1, cost:price.double(item.qty)}}"/>
            </block>
            <tile-box main-text="{{rows[active].title + ':' + tag.small(rows[active].qty)}}">
              <text slot="badge">{{(active === 0 || active === 1) && ready ? 'ready' : 'wait'}}</text>
              <text>{{'slot-' + (active+1)}}</text>
            </tile-box>
            <text wx:if="{{active &lt; rows.length && !disabled}}">{{missing ?? 'none'}}</text>
            <button id="next" bind:tap="next">Next</button>
            """
        try await withDual(
            app: """
                  App({});
                  __wxRoute="pages/index/index";__wxRouteBegin=true;
                  Page({data:{active:0,ready:true,rows:[{title:"First",qty:2},{title:"Second",qty:5}]},
                    next(){this.setData({active:1,"rows[1].qty":6})}})
                """,
            files: [
                "/pages/index/index.wxml": source,
                "/pages/index/index.json": #"{"usingComponents":{"tile-box":"../../components/tile/index"}}"#,
                "/pages/index/header.wxml": "<text class=\"heading\">Total: {{rows.length}}</text>",
                "/helpers/price.wxs": "function twice(v){return 2*v;} module.exports={double:twice};",
                "/shared/row.wxml": #"<template name="cell"><view>{{n}}:{{title}}={{cost}}</view></template>"#,
                "/components/tile/index.wxml": #"<text class="tile">{{mainText}}</text><slot name="badge"/><slot/>"#,
                "/components/tile/index.wxss": ".tile { color:#765432; }",
                "/pages/index/index.wxss": "@import '../../shared/header.wxss';",
                "/shared/header.wxss": "text.heading { color:#123456; }",
            ], routePlan: #"{"requestedRenderer":"skyline","scripts":[]}"#
        ) { host in
            let page = try XCTUnwrap(host.currentPage, host.state.errorMessage ?? "missing page")
            try await self.waitFor { host.state.webContentReady }
            func contents(_ needle: String) async throws -> String {
                var value = ""
                for _ in 0..<32 {
                    value = try await page.webView.evaluateJavaScript("document.body.innerText") as? String ?? ""
                    if value.contains(needle) { break }
                    try await Task.sleep(for: .milliseconds(45))
                }
                return value
            }
            let first = try await contents("First:small")
            for label in ["Total: 2", "1:First=4", "2:Second=10", "First:small", "ready", "slot-1", "none"] {
                XCTAssertTrue(first.contains(label), first)
            }
            let colors =
                try await page.webView.evaluateJavaScript(
                    """
                      ['.heading','.tile'].map(s=>getComputedStyle(document.querySelector(s)).color).join('|')
                    """) as? String
            XCTAssertEqual(colors, "rgb(18, 52, 86)|rgb(118, 84, 50)")
            _ = try await page.webView.evaluateJavaScript(
                "document.getElementById('next').__wxElement.triggerEvent('tap',{x:7,y:8},{bubbles:true,composed:true});void 0"
            )
            let second = try await contents("Second:big")
            for label in ["Second:big", "slot-2", "2:Second=12"] { XCTAssertTrue(second.contains(label), second) }
        }
    }

    func testSkylineBindingAndPackageRejectionsAreBounded() async throws {
        for bad in [
            "window", "foo.constructor", "eval('x')", "data['__proto__']", "a=1", "missing.test(1)",
            "rows[0].prototype", "a ? b : ", String(repeating: "!", count: 100) + "x",
        ] {
            XCTAssertNil(MiniProgramWebRenderer.parse("<view>{{" + bad + "}}</view>"), bad)
        }
        for source in [
            "module.exports.x=function(v){return document.cookie}",
            "module.exports.f=function(v){while(true){}return v}",
            "var a = require('unknown'); module.exports={a:a};",
            "module.exports.f=function(v){return v.run()}",
        ] {
            XCTAssertThrowsError(try MiniProgramExpression.pureModule(source))
        }
        let config = ["subPackages": [["root": "isolated", "independent": true]]]
        let renderer = MiniProgramWebRenderer(
            route: "isolated/pages/demo", root: "isolated", requested: "skyline", config: config)
        for ref in [
            "../../secret", "/elsewhere/a", "/isolated/pages/demo", "https://unit.invalid/x", "//host/a", "%2e%2e/out",
            "./chain",
        ] {
            var requested = [String]()
            let package = MiniProgramTemplatePackage(renderer: renderer, config: config) { path in
                requested.append(path)
                return path.hasSuffix("chain.wxml") ? #"<include src="chain.wxml"/>"# : nil
            }
            do {
                _ = try await package.page("<include src=\"" + ref + "\"/>")
                XCTFail("unexpected template \(ref)")
            } catch {}
            XCTAssertTrue(
                requested.allSatisfy { $0.hasPrefix("/isolated/") && !$0.contains("..") && !$0.contains("%") })
        }
    }

    func testMapKeyframesFollowTheWholeRouteAndRejectMalformedTail() throws {
        var maps = [MiniProgramMapState]()
        func run(_ name: String, _ data: [String: Any]) -> [String: Any] {
            MiniProgramMapOperations.run(
                name, params: data.merging(["mapId": 4]) { old, _ in old }, page: 1, maps: &maps)
        }
        let point = ["latitude": 0.0, "longitude": 179.0]
        let end = ["latitude": 0.0, "longitude": -179.0]
        let marker: [String: Any] = [
            "latitude": 0, "longitude": 179, "id": 42, "joinCluster": true,
            "callout": ["content": "Here", "display": 1], "label": ["content": "Spot"],
        ]
        let second: [String: Any] = ["latitude": 0, "longitude": -179, "id": 43, "joinCluster": true]
        _ = run(
            "insertMap",
            [
                "centerLatitude": 0, "centerLongitude": 179, "scale": 14, "rotate": -10, "skew": 24,
                "enableRotate": true, "position": ["width": 300, "height": 200], "markers": [marker, second],
            ])
        XCTAssertEqual(run("getMapRotate", [:])["rotate"] as? Double, 350)
        XCTAssertEqual(run("getMapSkew", [:])["skew"] as? Double, 24)
        XCTAssertEqual(run("getMapMarker", ["markerId": 42])["pos"] as? [String: Double], point)
        _ = run("initMapMarkerCluster", ["gridSize": 48])
        let groups = MiniProgramMapCluster.groups(maps[0]) { _ in CGPoint(x: 32, y: 11) }
        XCTAssertEqual(groups.first?.ids, ["42", "43"])
        XCTAssertEqual(abs(try XCTUnwrap(groups.first?.center.longitude)), 180, accuracy: 0.001)
        let steps = [["rotate": 90, "duration": 500], ["latitude": 0, "longitude": -179, "duration": 1000]]
        let motion = try XCTUnwrap(
            MiniProgramMarkerMotion(
                event: "translateMapMarker",
                params: ["markerId": 42, "keyFrames": steps], map: maps[0]))
        XCTAssertEqual(motion.marker(at: 0.25).rotation, 45, accuracy: 0.01)
        XCTAssertEqual(motion.marker(at: 0.25).longitude, 179)
        XCTAssertEqual(abs(motion.marker(at: 1).longitude), 180, accuracy: 0.001)
        XCTAssertEqual(motion.marker(at: 1.5).longitude, -179)
        XCTAssertEqual(motion.marker(at: 1.5).label, "Spot")
        XCTAssertTrue(motion.marker(at: 1.5).alwaysShow)
        let before = maps
        _ = run("translateMapMarker", ["markerId": 42, "keyFrames": steps + [["latitude": 99, "longitude": 22]]])
        _ = run("moveMapMarkerAlong", ["markerId": 42, "path": [end], "duration": -1])
        _ = run("updateMap", ["rotate": true])
        _ = run("setMapCenterOffset", ["offset": [-1, 0.5]])
        _ = run("addMapMarkers", ["markers": [["id": 42, "latitude": false, "longitude": 11]]])
        XCTAssertEqual(maps, before)
        let path = try XCTUnwrap(
            MiniProgramMarkerMotion(
                event: "moveMapMarkerAlong",
                params: ["markerId": 42, "path": [point, end, ["latitude": 2, "longitude": -179]], "duration": 1000],
                map: maps[0]))
        XCTAssertEqual(path.marker(at: 0.25).rotation, 90, accuracy: 0.1)
        XCTAssertEqual(path.marker(at: 0.75).latitude, 1, accuracy: 0.01)
        XCTAssertEqual(path.marker(at: 0.75).rotation, 0, accuracy: 0.1)
        _ = run("addMapArc", ["id": 8, "start": point, "end": end])
        XCTAssertEqual(maps[0].arcs.first?.points.count, 49)
        _ = run("removeMapArc", ["id": 8])
        XCTAssertTrue(maps[0].arcs.isEmpty)
    }

    func testMapBridgeOverlayLoadsAndAnimationReplacementIsPageLocal() async throws {
        let source = CIImage(color: .blue).cropped(to: CGRect(x: 0, y: 0, width: 20, height: 12))
        let png = try XCTUnwrap(
            CIContext().pngRepresentation(of: source, format: .RGBA8, colorSpace: CGColorSpaceCreateDeviceRGB()))
        try await withDual(app: "App({})", assets: ["/pin.png": png]) { host in
            let page = try XCTUnwrap(host.currentPage)
            func call(_ name: String, _ input: [String: Any] = [:]) async throws -> String {
                let response = try await page.webView.callAsyncJavaScript(
                    """
                      return await new Promise(resolve=>WeixinJSBridge.invoke(name,{mapId:78,...p},r=>resolve(r.errMsg)))
                    """, arguments: ["name": name, "p": input], in: nil, contentWorld: .page)
                return response as? String ?? "no response"
            }
            let inserted = try await call(
                "insertMap",
                [
                    "position": ["width": 240, "height": 200],
                    "centerLatitude": 31, "centerLongitude": 121,
                    "markers": [["id": 1, "latitude": 31, "longitude": 121]],
                ])
            XCTAssertEqual(inserted, "insertMap:ok")
            let noProjection = try await call("toScreenLocation", ["latitude": 31, "longitude": 121])
            XCTAssertTrue(noProjection.hasPrefix("toScreenLocation:fail"))
            let bounds = [
                "southwest": ["latitude": 30, "longitude": 120], "northeast": ["latitude": 33, "longitude": 122],
            ]
            let added = try await call(
                "addMapGroundOverlay", ["id": 7, "src": "/pin.png", "bounds": bounds, "opacity": 0.7])
            XCTAssertEqual(added, "addMapGroundOverlay:ok")
            let broken = try await call("updateMapGroundOverlay", ["id": 7, "src": "/bad.png", "bounds": bounds])
            XCTAssertTrue(broken.hasPrefix("updateMapGroundOverlay:fail"))
            XCTAssertEqual(host.state.nativeMaps.first?.ground.first?.opacity, 0.7)
            let controls = try await call(
                "addMapControls",
                [
                    "controls": [
                        [
                            "id": 9, "clickable": true, "iconPath": "/pin.png",
                            "position": ["left": 1, "top": 2, "width": 24, "height": 24],
                        ]
                    ]
                ])
            XCTAssertEqual(controls, "addMapControls:ok")
            XCTAssertEqual(host.state.nativeMaps.first?.images["/pin.png"]?.cg.width, 20)
            _ = try await page.webView.evaluateJavaScript(
                """
                    WeixinJSBridge.invoke('moveMapMarkerAlong',{mapId:78,markerId:1,path:[{latitude:35,longitude:121}],
                        duration:1000},r=>window.__motion=r.errMsg);void 0
                """)
            try await self.waitFor { (host.state.nativeMaps.first?.markers.first?.latitude ?? 0) > 31.01 }
            let moved = try await call("updateMapMarkers", ["markers": [["id": 1, "latitude": 37, "longitude": 119]]])
            XCTAssertEqual(moved, "updateMapMarkers:ok")
            var old = ""
            for _ in 0..<20 {
                old = try await page.webView.evaluateJavaScript("window.__motion||''") as? String ?? ""
                if !old.isEmpty { break }
                try await Task.sleep(for: .milliseconds(35))
            }
            XCTAssertTrue(old.hasPrefix("moveMapMarkerAlong:fail"), old)
            XCTAssertEqual(host.state.nativeMaps.first?.markers.first?.latitude, 37)
            let translated = try await call(
                "translateMapMarker",
                [
                    "markerId": 1,
                    "keyFrames": [
                        ["rotate": 30, "duration": 50], ["latitude": 23, "longitude": 105, "duration": 90],
                    ],
                ])
            XCTAssertEqual(translated, "translateMapMarker:ok")
            XCTAssertEqual(host.state.nativeMaps.first?.markers.first?.latitude, 23)
            _ = try await call("removeMapGroundOverlay", ["id": 7])
            _ = try await call("addMapControls", ["controls": []])
            XCTAssertEqual(host.state.nativeMaps.first?.images.count, 0)
            _ = try await call("removeMap")
            XCTAssertTrue(host.state.nativeMaps.isEmpty)
        }
    }

    func testWebGLContextLossRestoresOnlyAfterTheEngineAndDropsOldHandles() async throws {
        try await runService(
            """
            const surface=wx.createOffscreenCanvas({type:'webgl',width:8,height:8});
            const gl=surface.getContext('webgl'),ext=gl.getExtension('WEBGL_lose_context');
            const stale=gl.createBuffer(),log=[];
            gl.canvas.addEventListener('webglcontextlost',e=>{
              e.preventDefault();log.push(e.type);
              put('lost',[gl.isContextLost(),gl.getError()===gl.CONTEXT_LOST_WEBGL,gl.getError()].join(','));
              ext.restoreContext()
            },{once:true});
            gl.canvas.addEventListener('webglcontextrestored',e=>{
              try{
                log.push(e.type);
                try{gl.bindBuffer(gl.ARRAY_BUFFER,stale);put('old','accepted')}catch(_){put('old','refused')}
                gl.clearColor(0,1,0,1);gl.clear(gl.COLOR_BUFFER_BIT);
                const p=new Uint8Array(4);gl.readPixels(0,0,1,1,gl.RGBA,gl.UNSIGNED_BYTE,p);
                put('recovered',[gl.isContextLost(),gl.getError(),p.join(','),log.join(';')].join('|'))
              }catch(e){put('recovered',String(e))}
            });
            ext.loseContext();
            """,
            expected: [
                "lost": "true,true,0", "old": "refused",
                "recovered": "false|0|0,255,0,255|webglcontextlost;webglcontextrestored",
            ])
    }

    func testTrustedFetchReceiptsAreScopedExpireAndCanBeConsumedOnce() async throws {
        try await withDual(
            app: """
                  App({onLaunch(){
                    wx.onBackgroundFetchData(r=>wx.setStorageSync("receipt",r.fetchType+"|"+r.fetchedData));
                    wx.setBackgroundFetchToken({token:"test-grant",success(){wx.setStorageSync("registered","yes")}})
                  }})
                """
        ) { host in
            try await self.waitFor { self.storage(host, "registered") == "yes" }
            let session = host.session
            let now = MiniProgramBackgroundFetch.now
            func delivery(
                _ token: String = "test-grant", _ time: Int64? = nil, owner: String? = nil, data: String = "content"
            ) -> MiniProgramBackgroundFetch {
                MiniProgramBackgroundFetch(
                    sessionId: session.sessionId, appId: session.metadata.appId,
                    account: owner ?? session.launchInfo.accountUsername ?? "", token: token, kind: .pre,
                    fetchedData: data,
                    timeStamp: time ?? now, path: "pages/index/index", scene: 1001)
            }
            XCTAssertFalse(host.receiveBackgroundFetch(delivery("bad")))
            XCTAssertFalse(host.receiveBackgroundFetch(delivery(owner: "foreign")))
            XCTAssertFalse(host.receiveBackgroundFetch(delivery("test-grant", now - 600_000)))
            XCTAssertFalse(host.receiveBackgroundFetch(delivery(data: String(repeating: "A", count: 262145))))
            host.notifyAppBackground()
            XCTAssertTrue(host.receiveBackgroundFetch(delivery()))
            XCTAssertNil(self.storage(host, "receipt"))
            host.notifyAppForeground()
            try await self.waitFor { self.storage(host, "receipt") != nil }
            XCTAssertEqual(self.storage(host, "receipt"), "pre|content")
            let page = try XCTUnwrap(host.currentPage)
            let reply = try await page.webView.callAsyncJavaScript(
                """
                    const get=cleanCache=>new Promise(resolve=>WeixinJSBridge.invoke('getBackgroundFetchData',
                      {fetchType:'pre',cleanCache},r=>resolve(r.fetchedData||r.errMsg)));
                    return [await get(false),await get(true),await get(false)].join('|')
                """, arguments: [:], in: nil, contentWorld: .page)
            XCTAssertEqual(reply as? String, "content|content|getBackgroundFetchData:fail data not found")
            XCTAssertFalse(host.receiveBackgroundFetch(delivery()))
            XCTAssertTrue(host.receiveBackgroundFetch(delivery("test-grant", now + 1)))
            _ = host.permissions.fetchRegistration("setBackgroundFetchToken", params: ["token": "rotated"])
            XCTAssertTrue(
                host.permissions.fetchRegistration("getBackgroundFetchData", params: ["fetchType": "pre"]).contains(
                    ":fail"))
            XCTAssertFalse(host.receiveBackgroundFetch(delivery("test-grant", now + 2)))
        }
    }

    func testOptionalResourceAdmissionAndBonjourServiceScope() throws {
        let sdk = MiniProgramAssetPayload(
            mime: "application/javascript; charset=utf-8", bodyBase64: Data("/* offline */".utf8).base64EncodedString())
        XCTAssertNotNil(MiniProgramPublicLibStore.optionalText(sdk, name: "WACloud.js"))
        let invalid = MiniProgramAssetPayload(mime: sdk.mime, bodyBase64: Data("function {".utf8).base64EncodedString())
        for name in MiniProgramPublicLibStore.optionalLibraries {
            XCTAssertNil(MiniProgramPublicLibStore.optionalText(invalid, name: name))
        }
        XCTAssertNil(MiniProgramPublicLibStore.optionalText(sdk,name:"WAUnknown.js"))
        for name in ["WAAppRccEngine.js", "WARccEngineBaseFrontend.js"] {
            XCTAssertNotNil(MiniProgramPublicLibStore.optionalText(sdk, name: name))
            XCTAssertNil(MiniProgramPublicLibStore.optionalText(sdk, name: "../" + name))
        }
        XCTAssertNil(MiniProgramPublicLibStore.optionalText(sdk, name: "../WACloud.js"))
        XCTAssertNil(
            MiniProgramPublicLibStore.optionalText(
                .init(mime: "text/html", bodyBase64: sdk.bodyBase64), name: "WAAppAd.js"))
        XCTAssertNil(
            MiniProgramPublicLibStore.optionalText(
                .init(mime: "application/javascript", bodyBase64: "AAAA"), name: "WACloud.js"))
        let scope = ["_ipp._tcp", "_ipps._tcp", "_other._tcp"]
        XCTAssertTrue(MiniProgramHardwareBridge.declaredService("_ipp._tcp.", services: scope))
        XCTAssertFalse(MiniProgramHardwareBridge.declaredService("_other._tcp", services: scope))
        XCTAssertFalse(MiniProgramHardwareBridge.declaredService("_ipps._tcp", services: []))
        XCTAssertFalse(MiniProgramHardwareBridge.declaredService("_ipp._tcp..", services: scope))
    }

    func testEditedImageAndSystemShareOnlyUseTheChosenInput() throws {
        let source = CIImage(color: .red).cropped(to: CGRect(x: 0, y: 0, width: 57, height: 32))
        let image = try XCTUnwrap(CIContext().createCGImage(source, from: source.extent))
        let turn = try XCTUnwrap(MiniProgramImageCrop.adjust(image, .turn))
        XCTAssertEqual(turn.width, 32)
        XCTAssertEqual(turn.height, 57)
        let mono = try XCTUnwrap(MiniProgramImageCrop.adjust(turn, .mono))
        let mirror = try XCTUnwrap(MiniProgramImageCrop.adjust(mono, .mirror))
        let crop = try XCTUnwrap(MiniProgramImageCrop(["src": "/asset.jpg"]))
        let free = try XCTUnwrap(crop.render(mirror, visible: CGRect(x: 2, y: 3, width: 19, height: 31), free: true))
        let pixels = try XCTUnwrap(MiniProgramImageCrop.decode(free))
        XCTAssertEqual(pixels.width, 19)
        XCTAssertEqual(pixels.height, 31)
        let temp = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        let files = MiniProgramFileSystem(rootDirectory: temp)
        defer { try? FileManager.default.removeItem(at: temp) }
        let input = files.makeTempPath(ext: "jpg")
        try free.write(to: input.fileURL)
        let selected = try XCTUnwrap(
            MiniProgramDocumentExport.share(
                "shareFileMessage",
                params: ["filePath": input.wxPath, "fileName": "选择的图片.jpg"], files: files))
        let frozen = try selected.snapshot()
        defer { try? FileManager.default.removeItem(at: frozen.deletingLastPathComponent()) }
        XCTAssertEqual(try Data(contentsOf: frozen), free)
        XCTAssertNil(
            MiniProgramDocumentExport.share("shareVideoMessage", params: ["videoPath": input.wxPath], files: files))
        XCTAssertNil(
            MiniProgramDocumentExport.share(
                "shareFileMessage",
                params: [
                    "filePath": input.wxPath,
                    "toUserName": "not-a-picker",
                ], files: files))
        XCTAssertNil(
            MiniProgramDocumentExport.share(
                "shareFileMessage", params: ["filePath": input.fileURL.absoluteString], files: files))
        XCTAssertNil(
            MiniProgramDocumentExport.share(
                "shareFileMessage", params: ["filePath": "https://fixture.invalid/file"], files: files))
    }

    func testBLEPeripheralRejectsReservedProfilesAndUndeclaredAdvertisingWithoutOpeningRadio() async throws {
        typealias Service = MiniProgramPeripheralService
        let serviceId = "FADFE9DA-DF97-43AF-90FB-7FE7AC870E91"
        let fieldId = "4BBE5B14-9978-4108-BC72-CD056F1568B9"
        let char: [String: Any] = [
            "uuid": fieldId, "properties": ["read": true, "notify": true, "write": true],
            "permission": [
                "readable": true, "writeable": true, "readEncryptionRequired": true, "writeEncryptionRequired": true,
            ],
            "value": "AAE=", "descriptors": [["uuid": "2901", "value": "VGVzdA=="]],
        ]
        func service(_ fields: [[String: Any]], _ id: String = serviceId) -> Service? {
            Service(["uuid": id, "characteristics": fields])
        }
        let item = try XCTUnwrap(service([char]))
        XCTAssertEqual(item.fields.first?.description, "Test")
        XCTAssertTrue(item.fields[0].permissions.contains(.readEncryptionRequired))
        XCTAssertTrue(item.fields[0].permissions.contains(.writeEncryptionRequired))
        let shared = try XCTUnwrap(item.fields.first?.initial)
        XCTAssertEqual(shared, Data([0, 1]))
        XCTAssertEqual(Service.readSlice(shared, offset: 1), Data([1]))
        XCTAssertEqual(Service.readSlice(shared, offset: 2), Data())
        XCTAssertNil(Service.readSlice(shared, offset: 3))
        XCTAssertNil(Service.readSlice(shared, offset: -1))
        XCTAssertNil(Service.readSlice(Data(repeating: 0, count: 513), offset: 0))
        for invalid in ["180D", "0000180D-0000-1000-8000-00805F9B34FB", "00000000-0000-0000-0000-000000000000", "../x"]
        {
            XCTAssertNil(service([char], invalid))
        }
        XCTAssertNil(service([char, char]))
        XCTAssertNil(service([char.merging(["permission": ["readable": false]]) { _, v in v }]))
        XCTAssertNil(
            service([char.merging(["value": Data(repeating: 1, count: 513).base64EncodedString()]) { _, v in v }]))
        XCTAssertNil(service([char.merging(["properties": ["read": 1]]) { _, v in v }]))
        let ad: [String: Any] = [
            "serviceUuids": [serviceId], "deviceName": "Unit", "connectable": true, "manufacturerData": [],
        ]
        XCTAssertEqual(Service.Ad(ad, available: [serviceId])?.services, [serviceId])
        XCTAssertNil(Service.Ad(ad, available: [fieldId]))
        for bad: [String: Any] in [
            ["deviceName": "Temp\nOther"], ["beacon": ["uuid": serviceId]],
            ["manufacturerData": ["AA=="]], ["connectable": false], ["serviceUuids": [serviceId, serviceId]],
        ] {
            XCTAssertNil(Service.Ad(ad.merging(bad) { _, v in v }, available: [serviceId]))
        }
        let server = MiniProgramBLEPeripheral(
            valid: { false }, emit: { _, _ in XCTFail("unexpected event") }, indicator: { _ in })
        let denied = await server.run("createBLEPeripheralServer", params: [:]) { _, _ in
            XCTFail("unexpected prompt"); return true
        }
        XCTAssertTrue((denied["errMsg"] as? String)?.contains(":fail") == true)
        XCTAssertFalse(server.open)
        XCTAssertEqual(Host.requiredScope("createBLEPeripheralServer", params: [:]), "scope.bluetooth")
        XCTAssertNil(Host.requiredScope("stopBLEPeripheralAdvertising", params: [:]))
    }

    func testDeviceInputsRequireExplicitModesAndPublicRecords() throws {
        typealias Device = MiniProgramDeviceAccess
        let launch = makeSession().launchInfo
        let config = ["requiredBackgroundModes": ["location"]]
        XCTAssertTrue(Device.backgroundAllowed(config, launch: launch, declared: true))
        XCTAssertFalse(Device.backgroundAllowed(config, launch: launch, declared: false))
        XCTAssertFalse(Device.backgroundAllowed(["requiredBackgroundModes": ["audio"]], launch: launch, declared: true))
        var local = launch
        local.localWxapkgBase64 = "AA=="
        XCTAssertFalse(Device.backgroundAllowed(config, launch: local, declared: true))
        let valid: [String: Any] = ["SSID": "设备测试", "password": "test-only", "maunal": false]
        XCTAssertEqual(Device.Join(valid)?.ssid, "设备测试")
        XCTAssertTrue(try XCTUnwrap(Device.Join(valid)).secured)
        XCTAssertFalse(try XCTUnwrap(Device.Join(["SSID": "local", "password": ""])).secured)
        for override: [String: Any] in [
            ["SSID": ""], ["SSID": "hidden\u{202e}name"], ["SSID": String(repeating: "x", count: 33)],
            ["password": "short"], ["BSSID": "fixed"], ["maunal": true], ["manual": "false"],
        ] {
            XCTAssertNil(Device.Join(valid.merging(override) { _, v in v }))
        }
        XCTAssertFalse(Device.supportedFilters(["NFC-A"]))
        XCTAssertTrue(Device.supportedFilters(["ISO-DEP", "NDEF"]))
        XCTAssertNil(Device.PublicRecord(tnf: 3, type: Data([0x54]), payload: Data([0, 0])))
        XCTAssertNil(Device.PublicRecord(tnf: 1, type: Data([0x54]), payload: Data([9, 0])))
        let item = try XCTUnwrap(Device.PublicRecord(tnf: 1, type: Data([0x54]), payload: Data([2, 101, 110, 65])))
        let payload = try XCTUnwrap(Device.discovered([item]))
        XCTAssertNil(payload["id"])
        XCTAssertEqual((payload["__nativeBuffers__"] as? [[String: String]])?.first?["base64"], "AmVuQQ==")
        XCTAssertNil(Device.discovered(Array(repeating: item, count: 17)))
        XCTAssertTrue(Host.unsupportedCapability("wx.connectWifi"))
        XCTAssertTrue(Host.unsupportedCapability("wx.startWifi"))
        XCTAssertTrue(Host.unsupportedCapability("wx.getConnectedWifi"))
        XCTAssertTrue(Host.unsupportedCapability("wx.getNFCAdapter"))
        XCTAssertEqual(Host.requiredScope("enableLocationUpdateBackground", params: [:]), "scope.userLocation")
        XCTAssertNil(Host.requiredScope("enableLocationUpdateBackground", params: ["enable": false]))
    }

    func testNDEFEventCrossesPublicLibraryAsBytesWithoutDeviceOrTagIdentity() async throws {
        let text = try XCTUnwrap(
            MiniProgramDeviceAccess.PublicRecord(tnf: 1, type: Data([0x54]), payload: Data([2, 101, 110, 65])))
        let payload = try XCTUnwrap(MiniProgramDeviceAccess.discovered([text]))
        try await withDual(
            app: """
                    App({onLaunch(){
                      try {
                        const adapter=wx.getNFCAdapter();
                        adapter.onDiscovered(e=>{
                          const record=e.messages[0].records[0];
                          wx.setStorageSync('ndef',[e.techs.join('+'),record.tnf,Array.from(new Uint8Array(record.type)).join(','),
                             Array.from(new Uint8Array(record.payload)).join(','),!!e.id].join('|'))
                        });
                        wx.setStorageSync('ndefReady','yes')
                      } catch(e) {wx.setStorageSync('ndefReady',String(e))}
                    }})
                """
        ) { host in
            try await self.waitFor { self.storage(host, "ndefReady") != nil }
            XCTAssertEqual(self.storage(host, "ndefReady"), "yes")
            host.notifyServiceEvent(event: "onNFCDiscovered", paramsJSON: Self.json(payload))
            try await self.waitFor { self.storage(host, "ndef") != nil }
            XCTAssertEqual(self.storage(host, "ndef"), "ISO-DEP+NDEF|1|84|2,101,110,65|false")
        }
    }

    func testMessageFileOnlyPublishesTheNativeSelectionWithNoConversationIdentifiers() async throws {
        let request = try XCTUnwrap(MiniProgramDocumentRequest(["count": 2, "extension": ["txt"]]))
        let item = MiniProgramPickedAttachment(id: UUID(), name: "test.txt", data: Data("chosen".utf8))
        XCTAssertThrowsError(try request.confirmed([item, item]))
        for name in ["../x.txt", "image.png", "file\u{202e}.txt", ".secret.txt", "a\\b.txt"] {
            XCTAssertThrowsError(try request.confirmed([.init(id: UUID(), name: name, data: Data([1]))]))
        }
        var local = makeSession()
        local.launchInfo.localWxapkgBase64 = "AA=="
        XCTAssertNil(MiniProgramAttachmentRequest(session: local, pageId: 1, filter: request))
        try await withDual(
            app: """
                App({});
                __wxRoute="pages/index/index";__wxRouteBegin=true;
                Page({pick(){
                  wx.chooseMessageFile({count:1,extension:['txt'],type:'file',success:r=>{
                    const f=r.tempFiles[0],b=wx.getFileSystemManager().readFileSync(f.path,'utf8');
                    wx.setStorageSync('filePicked',[f.name,f.type,b,f.path.startsWith("wxfile://"),
                      Object.keys(f).sort().join(',')].join('|'))
                  },fail:e=>wx.setStorageSync('filePicked',e.errMsg)})
                }});
                """,
            view: """
                 window.__wxAppCode__["pages/index/index.wxml"]=()=>({tag:"wx-page",attr:{},children:[
                  {tag:"wx-button",attr:{id:"pick",bindtap:"pick"},children:["Choose"]}]});
                """
        ) { host in
            host.canChooseAttachments = true
            try await self.waitFor { host.state.webContentReady }
            let page = try XCTUnwrap(host.currentPage)
            _ = try await page.webView.evaluateJavaScript(
                """
                  document.querySelector('#pick').__wxElement.triggerEvent('tap',{x:1,y:2},{bubbles:true,composed:true});void 0
                """)
            try await self.waitFor { host.state.attachmentRequest != nil || self.storage(host, "filePicked") != nil }
            let chooser = try XCTUnwrap(host.state.attachmentRequest, self.storage(host, "filePicked") ?? "")
            XCTAssertEqual(chooser.count, 1)
            XCTAssertEqual(chooser.account, host.session.launchInfo.accountUsername)
            XCTAssertFalse(chooser.accepts("other.jpg"))
            host.finishAttachmentChoice(id: UUID(), result: .cancelled)
            XCTAssertNotNil(host.state.attachmentRequest)
            host.finishAttachmentChoice(id: chooser.id, result: .selected([item]))
            host.finishAttachmentChoice(id: chooser.id, result: .cancelled)
            try await self.waitFor { self.storage(host, "filePicked") != nil }
            XCTAssertEqual(self.storage(host, "filePicked"), "test.txt|file|chosen|true|name,path,size,type")
            XCTAssertNil(host.state.attachmentRequest)
        }
    }

    func testFrameLeaseIsBoundedAndClearsTheExistingBufferOnStop() async throws {
        let dataEvent = expectation(description: "frame visible to owning context")
        let closed = expectation(description: "buffer erased and inaccessible")
        dataEvent.assertForOverFulfill = true
        let service = MiniProgramServiceRuntime(
            onInvoke: { name, json, _, _ in
                if name == "testFrames" {
                    let body = try? JSONSerialization.jsonObject(with: Data(json.utf8)) as? [String: Any]
                    if body?["closed"] as? Bool == true {
                        XCTAssertEqual(body?["same"] as? Bool, false)
                        XCTAssertEqual(body?["sum"] as? Int, 0)
                        closed.fulfill()
                    } else {
                        XCTAssertEqual(body?["same"] as? Bool, true)
                        XCTAssertEqual(body?["bytes"] as? Int, 240 * 320 * 4)
                        XCTAssertEqual(body?["pixel"] as? String, "255,0,0,255")
                        dataEvent.fulfill()
                    }
                }
                return "{}"
            }, onPublishToView: { _, _, _ in }, readPackageTextSync: { _ in nil }, readLibTextSync: { _ in nil })
        defer { service.teardown() }
        let ready = await service.boot(
            wxConfigJSON: "{}",
            serviceLibJS: """
                var WeixinJSBridge={subscribeHandler(name){if(name==="onCameraFrame")readFrame(false)},invokeCallbackHandler(){}};
                """, subContextLibJS: "")
        XCTAssertTrue(ready)
        let options = try XCTUnwrap(
            MiniProgramCameraOptions(["cameraId": 4, "position": ["width": 260, "height": 180], "size": "small"]))
        XCTAssertTrue(options.permits("listenFrameChange"))
        XCTAssertNil(MiniProgramCameraFrames.Size("huge"))
        let size = try XCTUnwrap(options.frameSize)
        let grant = MiniProgramCameraFrames(size: size, pageId: 1, runtime: service)
        let second = MiniProgramCameraFrames(size: size, pageId: 2, runtime: service)
        let firstOK = await service.registerFrames(grant)
        let blocked = await service.registerFrames(second)
        XCTAssertTrue(firstOK)
        XCTAssertFalse(blocked)
        service.evaluateOnMain(
            """
              var slot=WeixinArrayBuffer.get(\(grant.id)),bytes=new Uint8Array(slot);
              function readFrame(closed){
                WeixinJSCore.invokeHandler("testFrames",JSON.stringify({closed,
                   same:WeixinArrayBuffer.get(\(grant.id))===slot,bytes:bytes.length,
                   sum:bytes[0]+bytes[bytes.length-1],pixel:Array.from(bytes.slice(0,4)).join(',')}),0)
              }
            """)
        let solid = CIImage(color: .red).cropped(to: CGRect(x: 0, y: 0, width: 960, height: 720))
        let pixels = try XCTUnwrap(MiniProgramCameraFrames.rgba(solid, size: size, context: CIContext()))
        grant.offer(Data([1]))
        grant.offer(pixels)
        await fulfillment(of: [dataEvent], timeout: 3)
        grant.invalidate()
        grant.offer(pixels)
        service.evaluateOnMain("readFrame(true)")
        await fulfillment(of: [closed], timeout: 3)
        let next = await service.registerFrames(second)
        XCTAssertTrue(next)
        second.invalidate()
    }

    func testFaceGeometryIsLocalBoundedAndDoesNotInitializeFromPageData() async throws {
        let raw = Data(repeating: 0, count: 64 * 64 * 4)
        let frame: [String: Any] = [
            "width": 64, "height": 64,
            "__nativeBuffers__": [["key": "frameBuffer", "base64": raw.base64EncodedString()]],
        ]
        let input = try XCTUnwrap(MiniProgramFaceGeometry(frame))
        XCTAssertEqual(input.bytes, raw)
        for bad: [String: Any] in [
            ["width": -1], ["height": 65], ["width": true], ["enableMultiFace": 1],
            ["frameBuffer": raw.base64EncodedString()], ["width": Int.max],
        ] {
            XCTAssertNil(MiniProgramFaceGeometry(frame.merging(bad) { _, v in v }))
        }
        try await withDual(app: "App({})") { host in
            let page = try XCTUnwrap(host.currentPage)
            func call(_ event: String, _ params: [String: Any] = [:]) async throws -> Int {
                let result = try await page.webView.callAsyncJavaScript(
                    """
                      return await new Promise(resolve=>WeixinJSBridge.invoke(name,p,r=>resolve(r.errCode)))
                    """, arguments: ["name": event, "p": params], in: nil, contentWorld: .page)
                return result as? Int ?? -1
            }
            let rejected = try await call("faceDetect", frame)
            XCTAssertEqual(rejected, 1)
            let initializing = Task { @MainActor in try await call("faceProcessInit") }
            try await self.waitFor { host.state.hostConsent != nil }
            let decision = try XCTUnwrap(host.state.hostConsent)
            host.permissions.resolve(id: decision.id, allowed: true)
            let accepted = try await initializing.value
            XCTAssertEqual(accepted, 0)
            let duplicated = try await call("faceProcessInit")
            XCTAssertEqual(duplicated, 2)
            let blank = try await call("faceDetect", frame)
            XCTAssertEqual(blank, 5)
            let stopped = try await call("faceProcessStop")
            XCTAssertEqual(stopped, 0)
            XCTAssertFalse(page.faceAuthorized)
        }
    }

    func testRenderedCameraRequestsNativeFramesNotBrowserCapture() async throws {
        try await withDual(
            app: """
                  App({});
                  __wxRoute="pages/index/index";__wxRouteBegin=true;
                  Page({denied(e){wx.setStorageSync("cameraError",e.detail.errMsg||"denied")}})
                """,
            view: """
                    (()=>{
                      const bridge=window.webkit.messageHandlers.invokeHandler,post=bridge.postMessage;
                      Object.defineProperty(navigator,"getUserMedia",{configurable:true,value:(opts,ok,fail)=>{
                        window.__browserCapture=true;fail({name:'NotAllowedError'})
                      }});
                      bridge.postMessage=function(message){
                        if(/^insert(XWeb)?Camera$/.test(message.event)){
                          window.__cameraRequest=JSON.parse(message.paramsString)
                        }
                        return post.call(bridge,message)
                      }
                    })()
                """,
            files: [
                "/pages/index/index.wxml": """
                  <view>Camera fixture</view>
                  <camera id="cam" frame-size="small" device-position="back" flash="off" binderror="denied" style="width:214px;height:154px;" />
                """
            ], routePlan: #"{"requestedRenderer":"skyline","scripts":["/first.js"]}"#, phoneView: true
        ) { host in
            let page = try XCTUnwrap(host.currentPage)
            var values = [String: Any]()
            for _ in 0..<36 {
                values =
                    try await page.webView.evaluateJavaScript(
                        "window.__cameraRequest||{browser:!!window.__browserCapture}") as? [String: Any] ?? [:]
                if values["cameraId"] != nil || values["browser"] as? Bool == true { break }
                try await Task.sleep(for: .milliseconds(45))
            }
            XCTAssertFalse(values["browser"] as? Bool == true)
            let options = try XCTUnwrap(MiniProgramCameraOptions(values), String(describing: values))
            XCTAssertEqual(options.frameSize, MiniProgramCameraFrames.Size("small"))
            XCTAssertEqual(options.device, "back")
        }
    }

    func testPhoneViewDispatchesMapImageAndMediaThroughHost() async throws {
        let source = CIImage(color: .green).cropped(to: CGRect(x: 0, y: 0, width: 20, height: 12))
        let png = try XCTUnwrap(
            CIContext().pngRepresentation(of: source, format: .RGBA8, colorSpace: CGColorSpaceCreateDeviceRGB()))
        let video = try await silentVideo()
        try await withDual(
            app: """
                App({});
                __wxRoute="pages/index/index";__wxRouteBegin=true;
                Page({
                    loaded(e){wx.setStorageSync("imageSize",e.detail.width+"x"+e.detail.height)},
                    fail(e){wx.setStorageSync("renderError",JSON.stringify(e.detail))},
                    onReady(){wx.setStorageSync("stage","ready");
                        setTimeout(()=>wx.setStorageSync("stage","timer"),220)},
                    mapReady(){
                        if(this.ran)return;this.ran=true;
                        try{
                        const m=wx.createMapContext("fixture",this);
                        wx.setStorageSync("mLog",typeof m.getCenterLocation);
                        m.getScale({complete:r=>wx.setStorageSync("mLog",JSON.stringify(r))});
                        m.getCenterLocation({success:r=>wx.setStorageSync("mapCenter",Math.round(r.longitude)+","+Math.round(r.latitude)),
                        fail:e=>wx.setStorageSync("mapCenter",e.errMsg)});
                        }catch(e){wx.setStorageSync("mapCenter",String(e))}
                    }
                })
                """, view: "void 0;",
            files: [
                "/pages/index/index.wxml": """
                <view>Native</view>
                <image src="/pin.png" bindload="loaded" binderror="fail" style="width:20px;height:12px;"/>
                <map id="fixture" bindupdated="mapReady" latitude="{{31}}" longitude="{{121}}" scale="{{15}}" style="width:226px;height:172px;"/>
                <video id="v" src="/clip.mp4" muted="{{true}}" binderror="fail" style="width:120px;height:76px;" />
                """
            ], assets: ["/pin.png": png, "/clip.mp4": video],
            routePlan: #"{"requestedRenderer":"skyline","scripts":["/first.js"]}"#, phoneView: true
        ) { host in
            let page = try XCTUnwrap(host.currentPage)
            var videoReady = false
            for _ in 0..<50 {
                videoReady =
                    try await page.webView.evaluateJavaScript(
                        "Array.from(window.__ltPageVideos?.values()||[]).some(v=>v.readyState>0)") as? Bool == true
                if videoReady && self.storage(host, "mapCenter") != nil && self.storage(host, "imageSize") != nil {
                    break
                }
                try await Task.sleep(for: .milliseconds(54))
            }
            XCTAssertEqual(self.storage(host, "imageSize"), "20x12")
            XCTAssertEqual(self.storage(host, "mapCenter"), "121,31", self.storage(host, "mLog") ?? "no callback")
            try await Task.sleep(for: .milliseconds(320))
            XCTAssertEqual(self.storage(host, "stage"), "timer")
            XCTAssertEqual(host.state.nativeMaps.count, 1)
            XCTAssertTrue(videoReady)
            XCTAssertNil(self.storage(host, "renderError"))
        }
    }

    func testPhoneViewTextFormsHandleValueChangeAndBlur() async throws {
        try await withDual(
            app: """
                App({});
                __wxRoute="pages/index/index";__wxRouteBegin=true;
                Page({
                   data:{text:"first",editing:true},
                   onReady(){wx.setStorageSync('fieldStage','ready')},
                   edit(e){wx.setStorageSync('edited',e.detail.value)},
                   finish(e){wx.setStorageSync('finished',e.detail.value)}
                })
                """, view: "void 0;",
            files: [
                "/pages/index/index.wxml": """
                <view>Input</view>
                <input id="line" value="{{text}}" focus="{{editing}}" bindinput="edit" bindblur="finish" style="width:144px;height:36px;"/>
                <textarea id="lines" value="multi" maxlength="80" bindinput="edit" bindblur="finish" style="width:155px;height:120px;"/>
                """
            ], routePlan: #"{"requestedRenderer":"skyline","scripts":["/first.js"]}"#, phoneView: true
        ) { host in
            let page = try XCTUnwrap(host.currentPage)
            try await self.waitFor { self.storage(host, "fieldStage") == "ready" }
            var inputReady = false
            for _ in 0..<50 {
                inputReady =
                    try await page.webView.evaluateJavaScript(
                        """
                        document.querySelectorAll("[data-lt-editor]").length===2&&
                          document.activeElement===document.querySelector("input[data-lt-editor]")
                        """) as? Bool == true
                if inputReady { break }
                try await Task.sleep(for: .milliseconds(35))
            }
            XCTAssertTrue(inputReady)
            let value = try await page.webView.evaluateJavaScript(
                """
                (()=>{
                  const f=document.querySelector("input[data-lt-editor]");
                  if(!f)return "unavailable";
                  const start=f.value;
                  f.value="第二次";f.dispatchEvent(new Event("input",{bubbles:true}));
                  return start
                })()
                """)
            XCTAssertEqual(value as? String, "first")
            try await self.waitFor { self.storage(host, "edited") == "第二次" }
            let range = try await page.webView.callAsyncJavaScript(
                """
                document.activeElement.setSelectionRange(1,3);
                return await new Promise(resolve=>WeixinJSBridge.invoke('getSelectedTextRange',{},
                   r=>resolve([r.start,r.end].join(':'))))
                """, arguments: [:], in: nil, contentWorld: .page)
            XCTAssertEqual(range as? String, "1:3")
            _ = try await page.webView.evaluateJavaScript("document.activeElement.blur();void 0;")
            try await self.waitFor { self.storage(host, "finished") == "第二次" }
            let lines = try await page.webView.evaluateJavaScript(
                """
                (()=>{
                  const f=document.querySelector("textarea[data-lt-editor]");
                  if(!f)return "unavailable";
                  const start=f.value;f.focus();
                  f.value="line";f.dispatchEvent(new Event("input",{bubbles:true}));
                  return start
                })()
                """)
            XCTAssertEqual(lines as? String, "multi")
            try await self.waitFor { self.storage(host, "edited") == "line" }
            page.suspendMedia()
            try await self.waitFor { self.storage(host, "finished") == "line" }
            let after = try await page.webView.evaluateJavaScript("!!document.activeElement?.dataset?.ltEditor")
            XCTAssertFalse(after as? Bool == true)
        }
    }

    func testCloudWithoutResourcesDoesNotReportAServiceSuccess() async throws {
        try await withDual(
            app: """
                App({onLaunch(){
                    const put=(key,v)=>wx.setStorageSync(key,String(v));
                    try {
                        put("canCloud",wx.canIUse("cloud"));
                        const c=wx.cloud;
                        c.init({env:"env-unit"});
                        c.callFunction({name:"echo",data:{x:12},success:()=>put("unexpected","yes"),
                            fail:e=>put("function",e.errMsg),complete:()=>put("complete","once")});
                        c.database().collection("items").where({active:true}).get().then(
                            ()=>put("unexpected","yes"), e=>put("read",e.errMsg));
                    } catch(e) {put("caught",e.message||e)}
                }})
                """, phoneView: true
        ) { host in
            try await self.waitFor {
                self.storage(host, "caught") != nil
                    || self.storage(host, "read") != nil && self.storage(host, "complete") != nil
            }
            XCTAssertEqual(self.storage(host, "canCloud"), "false")
            XCTAssertNil(self.storage(host, "caught"), String(describing: host.state.diagnosticLogs.suffix(3)))
            XCTAssertNil(self.storage(host, "unexpected"))
            XCTAssertEqual(self.storage(host, "complete"), "once")
            XCTAssertEqual(self.storage(host, "read"), "cloud.database.get:fail WACloud SDK unavailable")
            XCTAssertEqual(self.storage(host, "function"), "cloud.callFunction:fail WACloud SDK unavailable")
        }
    }

    func testCloudPublicLibraryFromInitThroughGatewayToCallbacks() async throws {
        typealias Probe = MiniProgramCloudTests
        let recorder = Probe.Recorder()
        let transport = recorder.transport { request, _ in
            XCTAssertTrue(request.value(forHTTPHeaderField: "Authorization")?.hasPrefix("Bearer ") == true)
            let path = request.url?.path ?? ""
            if path.hasSuffix("/functions/echo") {
                let info = try JSONSerialization.jsonObject(with: XCTUnwrap(request.httpBody)) as? [String: String]
                XCTAssertEqual(info?["line"], "测试")
                return try Probe.body(["answer": "OK"])
            }
            if path.hasSuffix("/cloudrun/tasks/v1/file") { return try Probe.body(["total": 4]) }
            if path.hasSuffix("/items/documents") {
                let items =
                    URLComponents(url: try XCTUnwrap(request.url), resolvingAgainstBaseURL: false)?.queryItems ?? []
                let args = Dictionary(uniqueKeysWithValues: items.map { ($0.name, $0.value ?? "") })
                XCTAssertEqual(args["query"], #"{"units":{"$gte":1,"$lt":20}}"#)
                XCTAssertEqual(args["order"], #"[{"direction":"desc","field":"units"}]"#)
                XCTAssertEqual(args["limit"], "3")
                return try Probe.body([
                    "list": [["units": ["$numberInt": "7"], "created": ["$date": ["$numberLong": "1577836800000"]]]]
                ])
            }
            if path.hasSuffix("/get-objects-download-info") {
                return try Probe.body([
                    ["cloudObjectId": Probe.fileID, "downloadUrl": Probe.storage + "/folder/picture.png"]
                ])
            }
            XCTFail("Unexpected offline path \(path)")
            throw URLError(.unsupportedURL)
        }
        try await withDual(
            app: """
                App({onLaunch(){
                  const put=(k,v)=>wx.setStorageSync(k,String(v));
                  try {
                    const cloud=wx.cloud;
                    put("cloudflags",[wx.canIUse("cloud"),wx.canIUse("cloud.callFunction"),wx.canIUse("cloud.deleteFile")].join(","));
                    cloud.init({env:'unit-cloud-1'});
                    let callbacks=0;
                    cloud.callFunction({name:"echo",data:{line:"测试"},success:r=>put("result",r.result.answer+"|"+r.requestID),
                      fail:e=>put("result",e.errMsg),complete:r=>put("count",++callbacks)});
                    const db=cloud.database(),cmd=db.command;
                    const items=db.collection("items");
                    items.where({units:cmd.gte(1).and(cmd.lt(20))}).orderBy("units","desc").limit(3).get()
                      .then(r=>put("first",r.data[0].units+"|"+r.data[0].created.getUTCFullYear())).catch(e=>put("first",e.errMsg||e));
                    cloud.callContainer({path:"/v1/file",method:"GET",header:{"X-WX-SERVICE":"tasks"}})
                      .then(r=>put("container",r.statusCode+":"+r.data.total)).catch(e=>put("container",e.errMsg||e));
                    cloud.getTempFileURL({fileList:["\(Probe.fileID)"]}).then(
                      r=>put("temp",r.fileList[0].tempFileURL),e=>put("temp",e.errMsg));
                    cloud.callFunction({name:"echo",config:{env:"other"}}).then(()=>put("foreign","wrong"),e=>put("foreign",e.errMsg));
                  } catch(e) {put("err",e.message||e)}
                }})
                """, phoneView: true, cloudTransport: transport
        ) { host in
            try await self.waitFor {
                self.storage(host, "err") != nil
                    || ["first", "count", "container", "temp", "foreign"].allSatisfy { self.storage(host, $0) != nil }
            }
            XCTAssertNil(self.storage(host, "err"), String(describing: host.state.diagnosticLogs.suffix(3)))
            XCTAssertEqual(self.storage(host, "cloudflags"), "true,true,false")
            XCTAssertEqual(self.storage(host, "result"), "OK|request-id")
            XCTAssertEqual(self.storage(host, "count"), "1")
            XCTAssertEqual(self.storage(host, "first"), "7|2020")
            XCTAssertEqual(self.storage(host, "container"), "200:4")
            XCTAssertEqual(self.storage(host, "temp"), Probe.storage + "/folder/picture.png")
            XCTAssertTrue(self.storage(host, "foreign")?.contains("mismatch") == true)
            XCTAssertEqual(recorder.requests.count, 4)
            host.notifyAppBackground()
            XCTAssertNil(host.cloudEnvironment)
            XCTAssertEqual(
                host.handleSyncJSAPI(event: "platformCanIUse", params: ["schema": "cloud"])?["result"] as? Bool, false)
        }
    }

    func testCloudRuntimeRejectsInvalidScopesAndReportsGatewayErrorOnlyOnce() async throws {
        typealias Probe = MiniProgramCloudTests
        let log = Probe.Recorder()
        let transport = log.transport { request, _ in
            XCTAssertEqual(request.url?.path, "/v1/functions/echo")
            return try Probe.body(["message": "private transport details"], status: 403, id: "approved-id")
        }
        try await withDual(
            app: """
                App({onLaunch(){
                  const put=(k,v)=>wx.setStorageSync(k,String(v));
                  const cloud=wx.cloud;
                  (async()=>{
                    const negative=async(name,fn)=>{
                      try{await fn();put(name,"wrong")}catch(e){put(name,e.errMsg||e.message)}
                    };
                    await negative("no-init",()=>cloud.callFunction({name:"echo"}));
                    cloud.init({env:cloud.DYNAMIC_CURRENT_ENV});
                    await negative("other-app",()=>new cloud.Cloud({resourceAppid:"wxaaaaaaaaaaaaaaaa",resourceEnv:"unit-cloud-1"}).init());
                    await negative("unlisted",()=>cloud.callFunction({name:"not-listed"}));
                    await negative("header",()=>cloud.callContainer({path:"/",header:{"X-WX-SERVICE":"tasks",authorization:"other"}}));
                    await negative("identity",()=>cloud.callFunction({name:"echo",data:{x:new cloud.CloudID("test-only")}}));
                    const cycle={};cycle.x=cycle;
                    await negative("cycle",()=>cloud.callFunction({name:"echo",data:cycle}));
                    await negative("write",()=>cloud.database().collection("items").doc("one").remove());
                    let count=0;
                    cloud.callFunction({name:"echo",
                      success:()=>put("err","unexpected success"),
                      fail:r=>put("failed",[r.errMsg,r.statusCode,r.requestID].join("|")),
                      complete:r=>put("complete",++count)});
                  })().catch(e=>put("err",e.errMsg||e.message||e))
                }})
                """, phoneView: true, cloudTransport: transport
        ) { host in
            try await self.waitFor { self.storage(host, "err") != nil || self.storage(host, "complete") != nil }
            XCTAssertNil(self.storage(host, "err"))
            for key in ["no-init", "other-app", "unlisted", "header", "identity", "cycle", "write"] {
                XCTAssertTrue(
                    self.storage(host, key)?.contains(":fail") == true, "\(key) \(self.storage(host,key) ?? "missing")")
            }
            XCTAssertEqual(self.storage(host, "complete"), "1")
            XCTAssertEqual(
                self.storage(host, "failed"), "cloud.callFunction:fail cloud returned HTTP 403|403|approved-id")
            XCTAssertNil(host.state.hostConsent)
            XCTAssertEqual(log.requests.count, 1)
        }
    }

    func testCloudRuntimeExistingLoginAndTransactionApprovalThroughPublicLibrary() async throws {
        typealias Probe = MiniProgramCloudTests
        let recorder = Probe.Recorder()
        let transport = recorder.transport { request, _ in
            let path = try XCTUnwrap(request.url?.path)
            if path == "/auth/v1/provider/token" { return try Probe.body(["provider_token": "unit-proof"]) }
            if path == "/auth/v1/signin/with/provider" {
                return try Probe.body(["access_token": "unit-existing-user", "token_type": "bearer", "expires_in": 120])
            }
            XCTAssertEqual(request.value(forHTTPHeaderField: "Authorization"), "Bearer unit-existing-user")
            if path.hasSuffix("/transactions") { return try Probe.body(["transactionId": "remote-tx"], status: 201) }
            if path.hasSuffix("/transactions/remote-tx/commit") || path.hasSuffix("/transactions/remote-tx/rollback") {
                return .init(status: 204, bytes: Data())
            }
            XCTAssertTrue(path.hasSuffix("/collections/items/documents"))
            let body = try XCTUnwrap(JSONSerialization.jsonObject(with: XCTUnwrap(request.httpBody)) as? [String: Any])
            XCTAssertEqual(body["transactionId"] as? String, "remote-tx")
            let record = try XCTUnwrap((body["data"] as? [[String: Any]])?.first)
            let date = try XCTUnwrap(record["time"] as? [String: [String: Int]])
            XCTAssertEqual(date["$tcb_server_date"]?["offset"], 500)
            return try Probe.body(["insertedIds": ["created"]], status: 201)
        }
        try await withDual(
            app: """
                App({onLaunch(){
                  const put=(k,v)=>wx.setStorageSync(k,String(v));
                  (async()=>{
                    const c=new wx.cloud.Cloud({resourceAppid:"\(Probe.app)",resourceEnv:"\(Probe.env)"});
                    await c.init();
                    const db=c.database();
                    const id=await db.runTransaction(async tx=>{
                      const answer=await tx.collection("items").add({data:{title:"todo",time:db.serverDate({offset:500})}});
                      return answer._id;
                    });
                    put("created",id);
                    try {await db.runTransaction(async tx=>{throw new Error("rollback")})}
                    catch(e){put("rollback",e.message)}
                  })().catch(e=>put("err",e.errMsg||e.message||e))
                }})
                """, phoneView: true, cloudTransport: transport, cloudLogin: true, cloudWrites: true,
            bridge: { _, event, _ in
                if event == "login" {
                    return .init(ok: true, resultJSON: #"{"errMsg":"login:ok","code":"unit-login"}"#)
                }
                return .init(ok: false, resultJSON: "{}")
            }
        ) { host in
            try await self.waitFor { host.state.hostConsent != nil || self.storage(host, "err") != nil }
            let login = try XCTUnwrap(host.state.hostConsent, self.storage(host, "err") ?? "login")
            XCTAssertTrue(login.title.contains("登录"))
            XCTAssertTrue(recorder.requests.isEmpty)
            host.permissions.resolve(id: login.id, allowed: true)
            try await self.waitFor { host.state.hostConsent != nil || self.storage(host, "err") != nil }
            let write = try XCTUnwrap(host.state.hostConsent, self.storage(host, "err") ?? "write")
            XCTAssertTrue(write.message.contains("items"))
            XCTAssertEqual(recorder.requests.count, 3)
            host.permissions.resolve(id: write.id, allowed: true)
            try await self.waitFor { self.storage(host, "rollback") != nil || self.storage(host, "err") != nil }
            XCTAssertNil(self.storage(host, "err"))
            XCTAssertEqual(self.storage(host, "created"), "created")
            XCTAssertEqual(self.storage(host, "rollback"), "rollback")
            XCTAssertEqual(recorder.requests.count, 7)
            XCTAssertTrue(recorder.requests.dropFirst(4).first?.url?.path.hasSuffix("/commit") == true)
            XCTAssertTrue(recorder.requests.last?.url?.path.hasSuffix("/rollback") == true)
        }
    }

    func testCloudRuntimeRevocationCancelsOnlyItsPendingWrite() async throws {
        typealias Probe = MiniProgramCloudTests
        let recorder = Probe.Recorder()
        let transport = recorder.transport { _, _ in
            XCTFail("write must not be sent"); throw URLError(.cancelled)
        }
        try await withDual(
            app: """
                App({onLaunch(){
                  const c=wx.cloud;
                  c.init();
                  wx.onThemeChange(()=>{
                    wx.setStorageSync("ready",String(c.inited));
                    c.callFunction({name:"echo"}).catch(e=>wx.setStorageSync("revoked",e.errMsg));
                  });
                  c.deleteFile({fileList:["\(Probe.fileID)"]}).then(
                    ()=>wx.setStorageSync("status","wrong"), e=>wx.setStorageSync("status",e.errMsg));
                }})
                """, phoneView: true, cloudTransport: transport, cloudWrites: true
        ) { host in
            try await self.waitFor { host.state.hostConsent != nil || self.storage(host, "status") != nil }
            let prompt = try XCTUnwrap(host.state.hostConsent)
            XCTAssertTrue(prompt.message.contains(Probe.fileID))
            host.revokeCloud()
            XCTAssertNil(host.state.hostConsent)
            host.permissions.resolve(id: prompt.id, allowed: true)
            try await self.waitFor { self.storage(host, "status") != nil }
            XCTAssertTrue(self.storage(host, "status")?.contains(":fail") == true)
            host.notifyThemeChange("dark")
            try await self.waitFor { self.storage(host, "revoked") != nil }
            XCTAssertEqual(self.storage(host, "ready"), "false")
            XCTAssertEqual(self.storage(host, "revoked"), "cloud.callFunction:fail access revoked")
            XCTAssertTrue(recorder.requests.isEmpty)
            XCTAssertNil(host.cloudEnvironment)
        }
    }

    func testCloudTransferReturnsRealTaskEventsAndAbortCancelsPendingApproval() async throws {
        typealias Probe = MiniProgramCloudTests
        let transport = MiniProgramCloudHTTP(measured: { request, _, observe in
            let path = try XCTUnwrap(request.url?.path)
            if path.hasSuffix("/get-objects-download-info") {
                XCTAssertNil(observe)
                return try Probe.body([
                    ["cloudObjectId": Probe.fileID, "downloadUrl": Probe.storage + "/folder/picture.png"]
                ])
            }
            XCTAssertEqual(path, "/folder/picture.png")
            XCTAssertNil(request.value(forHTTPHeaderField: "Authorization"))
            let emit = try XCTUnwrap(observe)
            emit(.headers("image/png", 8))
            emit(.bytes(4, 8))
            try await Task.sleep(for: .milliseconds(40))
            return .init(status: 200, bytes: Data(repeating: 0x07, count: 8))
        })
        try await withDual(
            app: """
                App({onLaunch(){
                  const cloud=wx.cloud, save=(k,v)=>wx.setStorageSync(k,String(v));
                  try{
                    cloud.init();
                    const events=[];
                    const task=cloud.downloadFile({fileID:"\(Probe.fileID)",
                      success:r=>{
                        save("download",r.tempFilePath);
                        save("events",events.join(","));
                        const upload=cloud.uploadFile({cloudPath:"new.png",filePath:r.tempFilePath,
                          header:{"Content-Type":"image/png"},success:()=>save("err","unexpected upload"),
                          fail:e=>save("cancelled",e.errMsg),complete:()=>save("done","yes")});
                        wx.onThemeChange(()=>upload.abort());
                      },
                      fail:e=>save("err",e.errMsg)});
                    const removed=()=>save("err","listener not removed");
                    task.onProgressUpdate(removed);task.offProgressUpdate(removed);
                    task.onProgressUpdate(x=>events.push([x.progress,x.totalBytesWritten,x.totalBytesExpectedToWrite].join(":")));
                    task.onHeadersReceived(x=>save("type",x.header["content-type"]));
                  }catch(e){save("err",e.errMsg||e.message)}
                }})
                """, config: ["darkmode": true], phoneView: true, cloudTransport: transport, cloudWrites: true
        ) { host in
            try await self.waitFor { self.storage(host, "err") != nil || host.state.hostConsent != nil }
            XCTAssertNil(self.storage(host, "err"))
            XCTAssertTrue(self.storage(host, "download")?.hasPrefix("wxfile://tmp_") == true)
            XCTAssertEqual(self.storage(host, "events"), "50:4:8,100:8:8")
            XCTAssertEqual(self.storage(host, "type"), "image/png")
            let prompt = try XCTUnwrap(host.state.hostConsent)
            XCTAssertTrue(prompt.message.contains("new.png"))
            host.notifyThemeChange("dark")
            try await self.waitFor { self.storage(host, "done") != nil }
            XCTAssertEqual(self.storage(host, "cancelled"), "cloud.uploadFile:fail abort")
            XCTAssertNil(host.state.hostConsent)
        }
    }

    func testCloudRuntimeTypedQueryAndServiceAliasStayOnSelectedGateway() async throws {
        typealias Probe = MiniProgramCloudTests
        let log = Probe.Recorder()
        let transport = log.transport { request, _ in
            let url = try XCTUnwrap(request.url)
            XCTAssertEqual(url.host, URL(string: Probe.gateway)?.host)
            if url.path.hasSuffix("/cloudrun/tasks/echo") {
                XCTAssertEqual(request.httpMethod, "POST")
                XCTAssertEqual(request.timeoutInterval, 3)
                let body = try XCTUnwrap(
                    JSONSerialization.jsonObject(with: XCTUnwrap(request.httpBody)) as? [String: String])
                XCTAssertEqual(body, ["query": "value"])
                return .init(status: 200, bytes: Data("ok".utf8), requestID: "run-id", mime: "text/plain")
            }
            XCTAssertTrue(url.path.hasSuffix("/collections/items/documents"))
            let args = try XCTUnwrap(URLComponents(url: url, resolvingAgainstBaseURL: false)?.queryItems)
            let query = try XCTUnwrap(args.first { $0.name == "query" }?.value)
            let obj = try XCTUnwrap(JSONSerialization.jsonObject(with: Data(query.utf8)) as? [String: Any])
            XCTAssertEqual(
                (obj["name"] as? [String: [String: String]])?["$regularExpression"], ["pattern": "^wx", "options": "i"])
            XCTAssertEqual((obj["age"] as? [String: Int]), ["$gte": 18, "$lt": 40, "$ne": 25])
            return try Probe.body(["total": 1])
        }
        try await withDual(
            app: """
                App({onLaunch(){
                  const c=wx.cloud, put=(k,v)=>wx.setStorageSync(k,String(v));
                  (async()=>{
                    c.init({env:{functions:"\(Probe.env)",database:"\(Probe.env)"}});
                    const db=c.database(),cmd=db.command,items=db.collection("items");
                    const filter={age:cmd.gte(18).and(cmd.lt(40)).and(cmd.neq(25)),name:db.RegExp({regexp:"^wx",options:"i"})};
                    put("count",(await items.where(filter).count()).total);
                    items.watch({onError:e=>put("watch",e.errMsg)});
                    const val=await c.callContainer({service:"tasks",method:"POST",timeout:3000,dataType:"text",path:"/echo",data:{query:"value"}});
                    put("service",val.callID+"|"+val.data);
                    try{await c.callContainer({service:"tasks",path:"/",header:{"X-WX-SERVICE":"other"}})}
                    catch(e){put("ambiguous",e.errMsg)}
                  })().catch(e=>put("err",e.errMsg||e.message||e))
                }})
                """, phoneView: true, cloudTransport: transport
        ) { host in
            try await self.waitFor { self.storage(host, "err") != nil || self.storage(host, "ambiguous") != nil }
            XCTAssertNil(self.storage(host, "err"))
            XCTAssertEqual(self.storage(host, "count"), "1")
            XCTAssertEqual(self.storage(host, "service"), "run-id|ok")
            XCTAssertTrue(self.storage(host, "watch")?.contains(":fail") == true)
            XCTAssertTrue(self.storage(host, "ambiguous")?.contains(":fail") == true)
            XCTAssertEqual(log.requests.count, 2)
        }
    }

    // Synthetic host contracts only: no downloaded code, game assets, live RPC or actual login.
    private func gamePlan(_ entry: String, modules: [String: String] = [:]) -> [String: Any] {
        let items: [[String: Any]] = modules.keys.sorted().map { ["path": $0, "bytes": modules[$0]?.utf8.count ?? 0] }
        let plan: [String: Any] = [
            "entry": "/game.js", "orientation": "portrait", "bytes": entry.utf8.count, "modules": items,
        ]
        return [
            "__ltMiniGame": plan, "deviceOrientation": "portrait", "gamePlugins": [:],
            "appLaunchInfo": ["query": ["case": "fixture"], "scene": 1001, "path": "pages/index/index"]
                as [String: Any],
        ]
    }

    func testMiniGameCompiledEntryCreatesSurfaceWithoutPageOrServiceScripts() async throws {
        let entry = """
            define("lib/state.js",function(require,module,exports){
              GameGlobal.loaded=(GameGlobal.loaded||0)+1;
              module.exports={value:6};
            });
            define("lib/start.js",function(require,module,exports){
              const s=require("./state"),same=require("../lib/state.js");
              const first=wx.createCanvas(),second=wx.createCanvas();
              const ctx=first.getContext("2d");
              ctx.fillStyle="#167ba5";ctx.fillRect(0,0,3,3);
              wx.setStorageSync("proof",[GameGlobal.loaded,s===same,s.value,first===canvas,
                second.isConnected,wx.getLaunchOptionsSync().query.case,wx.env.USER_DATA_PATH,
                wx.getSystemInfoSync().windowWidth>0,wx.getMenuButtonBoundingClientRect().width>0].join("|"));
              wx.onShow(()=>wx.setStorageSync("shown","yes"));
              wx.onTouchStart(e=>wx.setStorageSync("touch",String(e.changedTouches[0].clientX)));
              wx.request({url:"https://not-allowed.invalid/test",success:()=>wx.setStorageSync("network","wrong"),
                fail:e=>wx.setStorageSync("network",e.errMsg)});
            });
            define("game.js",function(require,module,exports){
              GameGlobal.runs=(GameGlobal.runs||0)+1;
              require("./lib/start");
            });
            require("game.js");
            """
        try await withDual(
            app: "throw new Error('wrong runtime')", config: gamePlan(entry), files: ["/game.js": entry],
            phoneView: true,
            planRead: { _ in XCTFail("Mini Games do not have page scripts") }
        ) { host in
            XCTAssertTrue(host.isMiniGame)
            let page = try XCTUnwrap(host.currentPage, host.state.errorMessage ?? "game surface")
            try await self.waitFor {
                host.state.errorMessage != nil || (host.state.webContentReady && self.storage(host, "network") != nil)
            }
            XCTAssertNil(host.state.errorMessage)
            XCTAssertFalse(host.state.loading)
            XCTAssertTrue(host.state.navigationStyleCustom)
            XCTAssertEqual(page.route, "game.js")
            XCTAssertEqual(self.storage(host, "proof"), "1|true|6|true|false|fixture|wxfile://usr|true|true")
            XCTAssertEqual(self.storage(host, "shown"), "yes")
            XCTAssertTrue(self.storage(host, "network")?.contains("domain") == true)
            let state = try await page.webView.evaluateJavaScript(
                """
                (()=>{
                  const canvas=document.querySelector("canvas"),event=new Event("touchstart",{bubbles:true});
                  const point={identifier:7,clientX:23,clientY:15};
                  Object.defineProperties(event,{touches:{value:[point]},changedTouches:{value:[point]}});
                  canvas.dispatchEvent(event);
                  return [GameGlobal.runs,document.querySelectorAll("canvas").length,
                    ...canvas.getContext("2d").getImageData(0,0,1,1).data]
                })()
                """)
            XCTAssertEqual(state as? [Int], [1, 1, 22, 123, 165, 255])
            try await self.waitFor { self.storage(host, "touch") == "23" }
        }
    }

    func testMiniGameSeparateModulesLifecycleAndInactiveBridge() async throws {
        let body = """
            GameGlobal.activations=[];
            wx.onShow(()=>GameGlobal.activations.push("show"));
            wx.onHide(()=>GameGlobal.activations.push("hide"));
            const mod=require("./src/probe");
            const first=wx.createCanvas();
            first.getContext("2d").fillRect(0,0,2,2);
            wx.setStorageSync("ready",String(mod.number));
            """
        let modules = [
            "/src/probe.js": "exports.number=require('./value').n+1", "/src/value.js": "module.exports={n:4}",
        ]
        var files = modules
        files["/game.js"] = body
        try await withDual(app: "", config: gamePlan(body, modules: modules), files: files, phoneView: true) { host in
            let page = try XCTUnwrap(host.currentPage, host.state.errorMessage ?? "page")
            try await self.waitFor { self.storage(host, "ready") == "5" && host.state.webContentReady }
            host.notifyAppBackground()
            let inactive = try await page.webView.callAsyncJavaScript(
                """
                return await new Promise(resolve=>wx.setStorage({key:"late",data:"unexpected",complete:r=>resolve(r.errMsg)}))
                """, arguments: [:], in: nil, contentWorld: .page)
            XCTAssertTrue((inactive as? String)?.contains(":fail") == true)
            XCTAssertNil(self.storage(host, "late"))
            host.notifyAppForeground()
            let events = try await page.webView.evaluateJavaScript("GameGlobal.activations.join(',')")
            XCTAssertEqual(events as? String, "show,hide,show")
            XCTAssertFalse(MiniGameRuntime.allows("operateWXData"))
            XCTAssertFalse(MiniGameRuntime.allows("ltCloudOperation"))
            XCTAssertFalse(MiniGameRuntime.allows("requestPayment"))
            XCTAssertFalse(MiniGameRuntime.allows("closeSession"))
        }
    }

    func testMiniGameRejectsBrokenCodeAndPathsInsteadOfBlankSuccess() async throws {
        for (script, expected) in [
            ("require('../outside.js')", "本地模块"), ("require('missing')", "本地模块"),
            ("requirePlugin('unavailable')", "游戏插件"), ("function (", "语法"),
            ("throw new Error('private details')", "执行失败"),
        ] {
            try await withDual(app: "", config: gamePlan(script), files: ["/game.js": script], phoneView: true) {
                host in
                XCTAssertTrue(
                    host.state.errorMessage?.contains(expected) == true, host.state.errorMessage ?? "no error")
                XCTAssertFalse(host.state.errorMessage?.contains("private details") == true)
                XCTAssertFalse(host.state.webContentReady)
                XCTAssertFalse(host.state.loading)
            }
        }
        for path in ["/../a.js", "/x/../a.js", "//other.js", "/x%2Fa.js", "/__dual__/file.js", "/game.js"] {
            let config = gamePlan("test", modules: [path: "1"])
            XCTAssertThrowsError(try MiniGameRuntime(plan: config["__ltMiniGame"] as Any))
        }
    }

    func testMiniGameWebGLFirstFrameAndPackageTexture() async throws {
        let bitmap = try XCTUnwrap(
            NSBitmapImageRep(
                bitmapDataPlanes: nil, pixelsWide: 2, pixelsHigh: 2, bitsPerSample: 8,
                samplesPerPixel: 4, hasAlpha: true, isPlanar: false, colorSpaceName: .deviceRGB, bytesPerRow: 0,
                bitsPerPixel: 0))
        let pixels = try XCTUnwrap(bitmap.bitmapData)
        pixels.initialize(repeating: 255, count: bitmap.bytesPerRow * bitmap.pixelsHigh)
        let texture = try XCTUnwrap(bitmap.representation(using: .png, properties: [:]))
        let entry = """
            const screen=wx.createCanvas(),gl=screen.getContext("webgl",{preserveDrawingBuffer:true});
            if(!gl)throw new Error("WebGL");
            gl.clearColor(0,1,0,1);gl.clear(gl.COLOR_BUFFER_BIT);
            const p=new Uint8Array(4);gl.readPixels(0,0,1,1,gl.RGBA,gl.UNSIGNED_BYTE,p);
            wx.setStorageSync("pixel",p.join(","));
            const image=wx.createImage();
            image.onload=()=>{
              try{
                const id=gl.createTexture();
                gl.bindTexture(gl.TEXTURE_2D,id);
                gl.texImage2D(gl.TEXTURE_2D,0,gl.RGBA,gl.RGBA,gl.UNSIGNED_BYTE,image);
                wx.setStorageSync("texture",image.width+"x"+image.height+":"+gl.getError());
                gl.deleteTexture(id);
              }catch(e){wx.setStorageSync("texture",String(e.name))}
            };
            image.onerror=()=>wx.setStorageSync("texture","error");
            image.src="tex/pixel.png";
            """
        try await withDual(
            app: "", config: gamePlan(entry), files: ["/game.js": entry], assets: ["/tex/pixel.png": texture],
            phoneView: true
        ) { host in
            try await self.waitFor {
                host.state.errorMessage != nil || (host.state.webContentReady && self.storage(host, "texture") != nil)
            }
            XCTAssertNil(host.state.errorMessage)
            XCTAssertEqual(self.storage(host, "pixel"), "0,255,0,255")
            XCTAssertEqual(self.storage(host, "texture"), "2x2:0")
        }
    }

    func testMiniGameNoPaintIsNotReadyAndWrongLengthIsRejected() async throws {
        let entry = "wx.createCanvas().getContext('2d');wx.setStorageSync('entered','1');"
        try await withDual(app: "", config: gamePlan(entry), files: ["/game.js": entry], phoneView: true) { host in
            try await self.waitFor { self.storage(host, "entered") == "1" }
            XCTAssertTrue(host.state.loading)
            XCTAssertFalse(host.state.webContentReady)
            let surface = try XCTUnwrap(host.currentPage)
            _ = try await surface.webView.evaluateJavaScript("GameGlobal.canvas.getContext('2d').fillRect(0,0,1,1)")
            try await self.waitFor { host.state.webContentReady }
        }
        try await withDual(app: "", config: gamePlan(entry), files: ["/game.js": "void 0;"]) { host in
            XCTAssertFalse(host.state.webContentReady)
            XCTAssertTrue(host.state.errorMessage?.contains("game.js") == true)
        }
        try await withDual(app: "App({})", files: ["/game.js": entry], routePlan: #"{"scripts":[]}"#, phoneView: true) {
            host in
            XCTAssertFalse(host.isMiniGame)
            XCTAssertTrue(host.state.errorMessage?.contains("页面没有可用的视图脚本") == true)
            XCTAssertNil(self.storage(host, "entered"))
        }
    }

    func testMiniGameLoginDenialAndUpdateEvents() async throws {
        let entry = """
            wx.createCanvas().getContext("2d").fillRect(0,0,2,2);
            wx.login({success:()=>wx.setStorageSync("login","wrong"),fail:e=>wx.setStorageSync("login",e.errMsg)});
            const update=wx.getUpdateManager();
            update.onCheckForUpdate(x=>wx.setStorageSync("check",String(x.hasUpdate)));
            update.onUpdateReady(()=>wx.setStorageSync("update","ready"));
            wx.onNetworkStatusChange(x=>wx.setStorageSync("connectivity",x.networkType));
            """
        try await withDual(
            app: "", config: gamePlan(entry), files: ["/game.js": entry], phoneView: true,
            bridge: { _, method, _ in
                XCTAssertEqual(method, "checkUpdate")
                return .init(ok: true, resultJSON: #"{"hasUpdate":true,"version":5}"#)
            }
        ) { host in
            try await self.waitFor { host.state.hostConsent != nil || host.state.errorMessage != nil }
            let login = try XCTUnwrap(host.state.hostConsent)
            host.permissions.resolve(id: login.id, allowed: false)
            host.notifyServiceEvent(event: "onNetworkStatusChange", paramsJSON: #"{"networkType":"wifi"}"#)
            try await self.waitFor { self.storage(host, "update") != nil }
            XCTAssertEqual(self.storage(host, "login"), "login:fail cancel")
            XCTAssertEqual(self.storage(host, "check"), "true")
            XCTAssertEqual(self.storage(host, "update"), "ready")
            XCTAssertEqual(self.storage(host, "connectivity"), "wifi")
        }
    }

    func testMiniGameLargeFactoryTableAndAdapterScope() async throws {
        // Keep the size and module layout representative without using game code or assets.
        var entry = """
            define("support/adapter.js",function(require,module,exports){
              GameGlobal.window={canvas:wx.createCanvas(),requestAnimationFrame:requestAnimationFrame};
              GameGlobal.document={createElement:name=>name==="canvas"?wx.createCanvas():wx.createImage()};
              GameGlobal.adapterMarker="ok";
            });
            """
        for i in 0..<152 {
            let next = i == 0 ? "1" : "require('./m\(i-1)')+1"
            entry += "\ndefine('math/m\(i).js',function(require,module,exports){module.exports=\(next)});"
        }
        entry += "\n/*" + String(repeating: "x", count: 1_170_000) + "*/\n"
        entry += """
            define("game.js",function(require,module,exports){
              require("./support/adapter");
              const value=require("math/m151.js");
              const other=document.createElement("canvas");
              window.canvas.getContext("2d").fillRect(0,0,2,1);
              wx.setStorageSync("large",[adapterMarker,value,other.isConnected].join("|"));
              wx.getFileSystemManager().readFile({filePath:"/fixture.txt",encoding:"utf8",
                success:r=>wx.setStorageSync("read",r.data),fail:r=>wx.setStorageSync("read",r.errMsg)});
            });
            require("game.js");
            """
        XCTAssertGreaterThan(entry.utf8.count, 1_155_913)
        try await withDual(
            app: "", config: gamePlan(entry), files: ["/game.js": entry, "/fixture.txt": "fixture"], phoneView: true
        ) { host in
            try await self.waitFor {
                host.state.errorMessage != nil || (host.state.webContentReady && self.storage(host, "read") != nil)
            }
            XCTAssertNil(host.state.errorMessage)
            XCTAssertEqual(self.storage(host, "large"), "ok|152|false")
            XCTAssertEqual(self.storage(host, "read"), "fixture")
            let page = try XCTUnwrap(host.currentPage)
            _ = try await page.webView.evaluateJavaScript(
                """
                  window.webkit.messageHandlers.invokeHandler.postMessage({event:"setStorage",callbackId:500,
                    paramsString:JSON.stringify({key:"other",storageId:17,data:"not allowed"})});
                  wx.setStorageSync("barrier","yes")
                """)
            try await self.waitFor { self.storage(host, "barrier") == "yes" }
            XCTAssertNil(host.handleSyncJSAPI(event: "getStorage", params: ["key": "other", "storageId": 17])?["data"])
        }
    }

    // Synthetic plugin fixtures. Do not bundle a game, account, credential or platform service.
    private func miniGameHash(_ text: String) -> String {
        SHA256.hash(data: Data(text.utf8)).map { String(format: "%02x", $0) }.joined()
    }

    private func gameWithPlugins(_ entry: String, _ fixtures: [(String, String, [String: String])])
        -> (config: [String: Any], files: [String: String])
    {
        var config = gamePlan(entry)
        var plan = config["__ltMiniGame"] as! [String: Any]
        var files = ["/game.js": entry]
        var rows = [[String: Any]]()
        for (name, provider, scripts) in fixtures {
            let root = "/__plugins__/\(provider)/"
            var row: [String: Any] = [
                "alias": name, "provider": provider, "version": "latest", "context": "isolatedContext",
                "state": scripts.isEmpty ? "unresolved" : "available",
            ]
            if !scripts.isEmpty {
                row["root"] = root
                row["entry"] = "index.js"
                row["files"] = scripts.keys.sorted().map { path -> [String: Any] in
                    let value = scripts[path]!
                    files[root + path] = value
                    return ["path": path, "bytes": value.utf8.count, "sha256": miniGameHash(value)]
                }
            }
            rows.append(row)
        }
        plan["sha256"] = miniGameHash(entry)
        plan["dependencies"] = ["skipped": 0, "plugins": rows] as [String: Any]
        config["__ltMiniGame"] = plan
        return (config, files)
    }

    func testMiniGamePluginIsolatedClassAndFactoryInSeparateWorkers() async throws {
        let entry = """
            GameGlobal.privateMarker="page";
            const options={enableRequireHostModule:true,customEnv:{wx}};
            const api=requirePlugin("Panel",options);
            const panel=new api.default({label:"local"});
            panel.on("error",()=>wx.setStorageSync("transport","error"));
            panel.on("ready",value=>{
              wx.setStorageSync("panel",value);
              panel.show("opened").then(v=>wx.setStorageSync("result",v));
            });
            const factory=requirePlugin("Tools",options).default;
            const tools=factory();
            const manager=tools.getRankManager({type:"fixture"});
            manager.onChallengeStart(value=>wx.setStorageSync("listener",value));
            wx.setStorageSync("module",String(requirePlugin("Panel")===api)+"|"+api.tag);
            wx.createCanvas().getContext("2d").fillRect(0,0,2,2);
            """
        let panel = """
            const util=require("./lib/value");
            GameGlobal.workerMarker="panel";
            exports.tag="local";
            exports.default=class {
              constructor(opts){this.label=opts.label}
              on(name,fn){
                if(name==="ready")fn([this.label,util,typeof GameGlobal.privateMarker,
                  typeof document,typeof webkit,typeof fetch,typeof XMLHttpRequest,
                  typeof wx.login,typeof wx.getStorageSync,typeof wx.getAccountInfoSync,
                  wx.getWindowInfo().windowWidth>0,wx===customEnv.wx].join("|"))
              }
              show(value){return Promise.resolve(value+"-inside")}
            }
            """
        let factory = """
            definePlugin("plugin://wx2222222222222222",function(define,require,module,exports){
              define("lib/tools.js",function(require,module){
                module.exports=function(){
                  if(new.target)throw new Error("expected function");
                  return {getRankManager(opts){
                    return {onChallengeStart(fn){fn(opts.type+"|"+typeof GameGlobal.workerMarker)}}
                  }}
                }
              });
              exports.default=require("./lib/tools");
            })
            """
        let test = gameWithPlugins(
            entry,
            [
                ("Panel", "wx1111111111111111", ["index.js": panel, "lib/value.js": "module.exports=17"]),
                ("Tools", "wx2222222222222222", ["index.js": factory]),
            ])
        try await withDual(app: "", config: test.config, files: test.files, phoneView: true) { host in
            XCTAssertNil(host.state.errorMessage, host.state.diagnosticLogs.joined(separator: "\n"))
            guard host.state.errorMessage == nil else { return }
            try await self.waitFor {
                self.storage(host, "transport") != nil
                    || (host.state.webContentReady && self.storage(host, "result") != nil
                        && self.storage(host, "listener") != nil)
            }
            XCTAssertEqual(self.storage(host, "module"), "true|local")
            XCTAssertEqual(
                self.storage(host, "panel"),
                "local|17|undefined|undefined|undefined|undefined|undefined|undefined|undefined|undefined|true|true")
            XCTAssertEqual(self.storage(host, "listener"), "fixture|undefined")
            XCTAssertEqual(self.storage(host, "result"), "opened-inside")
            XCTAssertNil(self.storage(host, "transport"))
            XCTAssertTrue(host.state.webContentReady)
        }
    }

    func testMiniGamePluginMirrorsRealPixelsTouchAndLifecycleWithoutStealingSurface() async throws {
        let entry = """
            const layer=new (requirePlugin("Overlay").default)();
            const view=wx.createCanvas(),ctx=view.getContext("2d");
            let seen=0;
            layer.on("render",value=>{
              const {canvas,x,y,width,height}=layer.getCanvas();
              ctx.drawImage(canvas,x,y,width,height);
              const pixel=Array.from(ctx.getImageData(2,3,1,1).data);
              wx.setStorageSync("mirror",[
                value,canvas.isConnected,GameGlobal.canvas===view,++seen,...pixel
              ].join("|"));
              if(seen===1){
                const handler=layer.getTouchEventHandler();
                handler.touchStartHandler({changedTouches:[{clientX:7}]})
              }
            });
            layer.on("return",value=>wx.setStorageSync("return",value));
            layer.on("error",()=>wx.setStorageSync("workerFault","yes"));
            """
        let overlay = """
            exports.default=class {
              constructor(){
                this.canvas=wx.createOffscreenCanvas({width:4,height:4,type:"2d"});
                this.ctx=this.canvas.getContext("2d");
                this.ctx.fillStyle="#0000ff";this.ctx.fillRect(0,0,4,4);
                this.state=[];
                wx.onHide(()=>this.state.push("hidden"));
                wx.onShow(()=>{this.state.push("returned");this.notify(this.state.join("|"))})
              }
              on(key,fn){
                if(key==="render"){this.paint=fn;fn("first")}
                if(key==="return")this.notify=fn
              }
              getCanvas(){return {canvas:this.canvas,x:2,y:3,width:4,height:4}}
              getTouchEventHandler(){
                return {touchStartHandler:e=>{
                  this.ctx.fillStyle="#00ff00";this.ctx.fillRect(0,0,4,4);
                  this.paint(e.changedTouches[0].clientX)
                }}
              }
            }
            """
        let test = gameWithPlugins(entry, [("Overlay", "wx3333333333333333", ["index.js": overlay])])
        try await withDual(app: "", config: test.config, files: test.files, phoneView: true) { host in
            let page = try XCTUnwrap(host.currentPage, host.state.diagnosticLogs.joined(separator: "\n"))
            try await self.waitFor {
                host.state.errorMessage != nil || self.storage(host, "workerFault") != nil
                    || (host.state.webContentReady && self.storage(host, "mirror")?.hasPrefix("7|") == true)
            }
            XCTAssertEqual(self.storage(host, "mirror"), "7|false|true|2|0|255|0|255")
            XCTAssertNil(self.storage(host, "workerFault"))
            host.notifyAppBackground()
            host.notifyAppForeground()
            try await self.waitFor { self.storage(host, "return") != nil }
            XCTAssertEqual(self.storage(host, "return"), "hidden|returned")
            let closed = try await page.webView.evaluateJavaScript(
                """
                (()=>{__ltStopGame();__ltStopGame();
                  try{GameGlobal.requirePlugin("Overlay");return false}catch(_){return true}})()
                """)
            XCTAssertEqual(closed as? Bool, true)
        }
    }

    func testMiniGamePluginMissingAssignmentsRespectCaughtErrors() async throws {
        let entry = """
            let unavailable=0;
            for(const name of ["Overlay","Extras"]){
              try{requirePlugin(name,{enableRequireHostModule:true,customEnv:{wx}})}
              catch(_){unavailable++}
            }
            requirePlugin.async("Extras").catch(()=>wx.setStorageSync("optional",String(unavailable)));
            wx.createCanvas().getContext("2d").fillRect(0,0,1,1);
            """
        let test = gameWithPlugins(
            entry, [("Overlay", "wx3333333333333333", [:]), ("Extras", "wx4444444444444444", [:])])
        try await withDual(app: "", config: test.config, files: test.files, phoneView: true) { host in
            try await self.waitFor {
                host.state.errorMessage != nil || (host.state.webContentReady && self.storage(host, "optional") != nil)
            }
            XCTAssertNil(host.state.errorMessage)
            XCTAssertEqual(self.storage(host, "optional"), "2")
            let warnings = host.state.diagnosticLogs.filter { $0.contains("可核验的插件版本") }
            XCTAssertEqual(warnings.count, 2)
            XCTAssertTrue(warnings.contains { $0.contains("Overlay") })
            XCTAssertTrue(warnings.contains { $0.contains("Extras") })
            XCTAssertFalse(warnings.contains { $0.contains("wx3333333333333333") })
        }
    }

    func testMiniGamePluginBadEntryDigestAndSiblingIsolation() async throws {
        let entry = """
            const good=requirePlugin("Valid");
            let denied=0;
            for(const alias of ["BadPath","BadCode","Tampered","NoBody","wx1111111111111111","__proto__"]){
              try{requirePlugin(alias)}catch(_){denied++}
            }
            try{requirePlugin("Valid",{customEnv:{wx,extra:GameGlobal}})}catch(_){denied++}
            try{good.echo({__ltCallback:1})}catch(_){denied++}
            good.echo(denied).then(value=>wx.setStorageSync("count",String(value)));
            wx.createCanvas().getContext("2d").fillRect(0,0,1,1);
            """
        var test = gameWithPlugins(
            entry,
            [
                ("Valid", "wx1111111111111111", ["index.js": "exports.echo=n=>n"]),
                ("BadPath", "wx2222222222222222", ["index.js": "module.exports=require('../game.js')"]),
                ("BadCode", "wx3333333333333333", ["index.js": "throw Error('private test content')"]),
                ("Tampered", "wx4444444444444444", ["index.js": "exports.value=2"]),
                ("NoBody", "wx5555555555555555", ["index.js": "exports.value=3"]),
            ])
        test.files["/__plugins__/wx4444444444444444/index.js"] = "exports.value=9"
        test.files.removeValue(forKey: "/__plugins__/wx5555555555555555/index.js")
        try await withDual(app: "", config: test.config, files: test.files, phoneView: true) { host in
            try await self.waitFor {
                host.state.errorMessage != nil || (host.state.webContentReady && self.storage(host, "count") != nil)
            }
            let logs = host.state.diagnosticLogs.joined(separator: "\n")
            XCTAssertNil(host.state.errorMessage, logs)
            XCTAssertEqual(self.storage(host, "count"), "8", logs)
            for alias in ["BadPath", "BadCode", "Tampered", "NoBody"] { XCTAssertTrue(logs.contains(alias), logs) }
            XCTAssertFalse(logs.contains("private test content"))
        }
    }

    func testMiniGameAdapterReplacingCanvasPrototypePreservesWebGLSizeAndRealTouch() async throws {
        let entry = """
            const display=wx.createCanvas();
            // Canvas adapters replace the DOM prototype and supply a stand-in
            // rectangle. Neither must affect native WebGL or input coordinates.
            Object.setPrototypeOf(display,{isConnected:false,getBoundingClientRect:()=>({width:1,height:1})});
            display.width=128;display.height=96;
            const gl=display.getContext("webgl",{preserveDrawingBuffer:true});
            gl.clearColor(0,0,1,1);gl.clear(gl.COLOR_BUFFER_BIT);
            const aux=wx.createCanvas();
            Object.setPrototypeOf(aux,{});
            aux.width=6;aux.height=3;
            const icon=typeof aux.getContext==="function"?aux.getContext("2d"):null;
            if(icon)icon.fillRect(1,0,2,1);
            wx.setStorageSync("buffer",[gl.drawingBufferWidth,gl.drawingBufferHeight,
               typeof aux.getContext,typeof aux.toDataURL,!!icon,display.isConnected].join("|"));
            wx.onTouchStart(e=>wx.setStorageSync("point",
              e.changedTouches[0].clientX+","+e.changedTouches[0].clientY));
            """
        try await withDual(app: "", config: gamePlan(entry), files: ["/game.js": entry], phoneView: true) { host in
            let page = try XCTUnwrap(host.currentPage, host.state.errorMessage ?? "no surface")
            try await self.waitFor { self.storage(host, "buffer") != nil }
            let status = try await page.webView.evaluateJavaScript("__ltGameStatus()")
            XCTAssertEqual(status as? Int, 1)
            XCTAssertEqual(self.storage(host, "buffer"), "128|96|function|function|true|false")
            _ = try await page.webView.evaluateJavaScript(
                """
                (()=>{const target=GameGlobal.canvas;
                    const rect=Element.prototype.getBoundingClientRect.call(target),win=wx.getWindowInfo();
                    const p={identifier:1,clientX:rect.left+37*(rect.width||win.windowWidth)/win.windowWidth,
                      clientY:rect.top+42*(rect.height||win.windowHeight)/win.windowHeight};
                    const event=new Event("touchstart",{bubbles:true,cancelable:true});
                    Object.defineProperties(event,{touches:{value:[p]},changedTouches:{value:[p]}});
                    EventTarget.prototype.dispatchEvent.call(target,event)
                })()
                """)
            try await self.waitFor { self.storage(host, "point") != nil }
            XCTAssertEqual(self.storage(host, "point"), "37,42")
            if status as? Int == 1 { try await self.waitFor { host.state.webContentReady } }
        }
    }

    func testMiniGameDetachedOrOffscreenPaintCannotSpoofReadiness() async throws {
        let entry = """
            const surface=wx.createCanvas(),ctx=surface.getContext("2d");
            surface.remove();
            Object.defineProperty(surface,"isConnected",{value:true});
            ctx.fillRect(0,0,2,2);
            wx.createCanvas().getContext("2d").fillRect(0,0,2,2);
            wx.setStorageSync("detached","yes")
            """
        try await withDual(app: "", config: gamePlan(entry), files: ["/game.js": entry], phoneView: true) { host in
            let page = try XCTUnwrap(host.currentPage)
            try await self.waitFor { self.storage(host, "detached") != nil }
            let status = try await page.webView.evaluateJavaScript("__ltGameStatus()")
            XCTAssertEqual(status as? Int, 0)
            XCTAssertFalse(host.state.webContentReady)
            _ = try await page.webView.evaluateJavaScript(
                """
                document.body.appendChild(GameGlobal.canvas);
                GameGlobal.canvas.getContext('2d').fillRect(0,0,2,2)
                """)
            try await self.waitFor { host.state.webContentReady }
        }
    }

    func testMiniGameStartupFrameWakeupStopsInBackgroundAndCannotDoubleFire() async throws {
        let entry = "wx.createCanvas().getContext('2d')"
        try await withDual(app: "", config: gamePlan(entry), files: ["/game.js": entry], phoneView: true) { host in
            let page = try XCTUnwrap(host.currentPage)
            _ = try await page.webView.evaluateJavaScript(
                """
                window.testFrameQueue=[];
                window.requestAnimationFrame=f=>testFrameQueue.push(f);
                window.cancelAnimationFrame=()=>{};
                window.testTicks=0;
                const cancelled=GameGlobal.requestAnimationFrame(()=>{testTicks+=100});
                GameGlobal.cancelAnimationFrame(cancelled);
                GameGlobal.requestAnimationFrame(()=>{
                  testTicks++;
                  GameGlobal.canvas.getContext("2d").fillRect(0,0,1,1)
                });
                """)
            host.notifyAppBackground()
            try await Task.sleep(for: .milliseconds(230))
            let paused = try await page.webView.evaluateJavaScript("testTicks")
            XCTAssertEqual(paused as? Int, 0)
            XCTAssertFalse(host.state.webContentReady)
            host.notifyAppForeground()
            try await self.waitFor { host.state.errorMessage != nil || host.state.webContentReady }
            XCTAssertNil(host.state.errorMessage)
            let ticks = try await page.webView.evaluateJavaScript(
                """
                testFrameQueue.forEach(fn=>fn(performance.now()));testTicks
                """)
            XCTAssertEqual(ticks as? Int, 1)
            let metrics = try await page.webView.evaluateJavaScript("__ltGameProbe()") as? [String: Int]
            XCTAssertEqual(metrics?["ticks"], 1)
            XCTAssertEqual(metrics?["wakeups"], 1)
            XCTAssertTrue(host.state.diagnosticLogs.contains { $0.contains("已提交首帧") && $0.contains("定时唤醒 1") })
        }
    }

    func testMiniGameStartupDepthOnlyAndFramebufferDoNotSignalFirstFrame() async throws {
        let entry = """
            const screen=wx.createCanvas();
            const gl=screen.getContext("webgl");
            gl.clear(gl.DEPTH_BUFFER_BIT);
            const fb=gl.createFramebuffer();
            gl.bindFramebuffer(gl.FRAMEBUFFER,fb);
            const color=gl.createRenderbuffer();
            gl.bindRenderbuffer(gl.RENDERBUFFER,color);
            gl.renderbufferStorage(gl.RENDERBUFFER,gl.RGBA4,8,8);
            gl.framebufferRenderbuffer(gl.FRAMEBUFFER,gl.COLOR_ATTACHMENT0,gl.RENDERBUFFER,color);
            gl.clear(gl.COLOR_BUFFER_BIT);
            gl.bindFramebuffer(gl.FRAMEBUFFER,null);
            gl.deleteFramebuffer(fb);gl.deleteRenderbuffer(color);
            GameGlobal.commit=()=>gl.clear(gl.COLOR_BUFFER_BIT);
            """
        try await withDual(app: "", config: gamePlan(entry), files: ["/game.js": entry], phoneView: true) { host in
            let page = try XCTUnwrap(host.currentPage)
            try await self.waitFor { host.state.diagnosticLogs.contains { $0.contains("小游戏等待首帧") } }
            XCTAssertFalse(host.state.webContentReady)
            let pending = try await page.webView.evaluateJavaScript("__ltGameProbe()")
            let probe = try XCTUnwrap(MiniGameRuntime.FrameProbe(pending))
            XCTAssertEqual(probe.status, 0)
            XCTAssertTrue(probe.summary.contains("WebGL"))
            XCTAssertTrue(probe.summary.contains("绘制调用 2"))
            XCTAssertTrue(probe.timeout.contains("尚无有效"))
            _ = try await page.webView.evaluateJavaScript("GameGlobal.commit()")
            try await self.waitFor { host.state.webContentReady }
        }
    }

    func testMiniGameStartupPromiseDenialDoesNotAdvertiseUnavailableLiveAPI() async throws {
        let entry = """
            const live=typeof wx.getGameLiveState==="function" && wx.getGameLiveState().isLive;
            const seen=[live,wx.canIUse("getGameLiveState")];
            wx.authorize({scope:"scope.userInfo"}).then(()=>seen.push("wrong"))
              .catch(e=>seen.push(e.errMsg.startsWith("authorize:fail")))
              .then(()=>wx.getSetting()).then(r=>{
                seen.push(r.authSetting["scope.userInfo"]===false);
                wx.setStorageSync("promise",seen.join("|"));
                wx.createCanvas().getContext("2d").fillRect(0,0,2,2)
              });
            """
        try await withDual(
            app: "", config: gamePlan(entry), files: ["/game.js": entry], phoneView: true,
            bridge: { _, event, _ in
                if event == "getSetting" {
                    return .init(
                        ok: true, resultJSON: #"{"errMsg":"getSetting:ok","authSetting":{"scope.userInfo":false}}"#)
                }
                return .init(ok: false, resultJSON: #"{"errMsg":"authorize:fail auth deny"}"#)
            }
        ) { host in
            try await self.waitFor { host.state.errorMessage != nil || host.state.webContentReady }
            XCTAssertNil(host.state.errorMessage, host.state.diagnosticLogs.joined(separator: "\n"))
            XCTAssertEqual(self.storage(host, "promise"), "false|false|true|true")
        }
    }

    func testMiniGameCanvasTempPathUsesRealSessionFileAndBounds() async throws {
        let entry = """
            const display=wx.createCanvas();
            display.getContext("2d").fillRect(0,0,2,2);
            const aux=wx.createCanvas();
            Object.setPrototypeOf(aux,{});
            aux.width=20;aux.height=20;
            aux.getContext("2d").fillRect(0,0,10,10);
            aux.toTempFilePath({x:1,y:2,width:8,height:7,destWidth:4,destHeight:5,
              filePath:"wxfile://usr/not-allowed",
              success:async r=>{
                const fs=wx.getFileSystemManager();
                const file=await fs.readFile({filePath:r.tempFilePath});
                const view=new DataView(file.data);
                wx.setStorageSync("localImage",[
                  r.tempFilePath.startsWith("wxfile://tmp_"),view.getUint32(0).toString(16),
                  view.getUint32(16),view.getUint32(20)].join("|"))
              },
              fail:()=>wx.setStorageSync("localImage","rejected")});
            aux.toTempFilePath({width:8193,fail:()=>wx.setStorageSync("largeImage","rejected")})
            """
        try await withDual(app: "", config: gamePlan(entry), files: ["/game.js": entry], phoneView: true) { host in
            try await self.waitFor { host.state.errorMessage != nil || self.storage(host, "localImage") != nil }
            XCTAssertNil(host.state.errorMessage)
            XCTAssertEqual(self.storage(host, "localImage"), "true|89504e47|4|5")
            XCTAssertEqual(self.storage(host, "largeImage"), "rejected")
        }
    }

    func testMiniGamePluginRejectsAmbiguousScopesAndPathsBeforeLoading() async throws {
        let provider = "wx1111111111111111", root = "/__plugins__/wx1111111111111111/"
        let script: [String: Any] = ["path": "index.js", "bytes": 1, "sha256": miniGameHash("0")]
        let valid: [String: Any] = [
            "alias": "Sample", "provider": provider, "version": "1.2.3", "context": "isolatedContext",
            "state": "available", "root": root, "entry": "index.js", "files": [script],
        ]
        var groups = [[[String: Any]]]()
        for (key, value) in [
            ("root", "/__plugins__/wx2222222222222222/"), ("context", "mainContext"),
            ("mount", "__plugins__/wx2222222222222222"), ("mount", "addon/../data"),
            ("mount", "addon/wx2222222222222222"), ("mount", "addon//lib"),
            ("version", "invalid"), ("alias", "__proto__"), ("entry", "outside.js"), ("provider", "other"),
        ] {
            var row = valid
            row[key] = value
            groups.append([row])
        }
        for path in [
            "/index.js", "../index.js", "a/../b.js", "__dual__/a.js", "%2f.js", "a\\b.js",
            "http://unit.invalid/index.js",
        ] {
            var row = valid, file = script
            file["path"] = path
            row["entry"] = path
            row["files"] = [file]
            groups.append([row])
        }
        var duplicate = valid, duplicateFile = valid, missingDigest = valid
        duplicate["alias"] = "Another"
        duplicateFile["files"] = [script, script]
        missingDigest["files"] = [["path": "index.js", "bytes": 1] as [String: Any]]
        groups += [[valid, duplicate], [duplicateFile], [missingDigest], Array(repeating: valid, count: 9)]
        for entries in groups {
            let plugins = MiniGamePlugins(["plugins": entries])
            let loaded = try await plugins.load(sessionID: "session") { _, _ in
                XCTFail("invalid plugin must not reach asset loading"); return nil
            }
            XCTAssertTrue(loaded.packets.isEmpty)
            XCTAssertFalse(loaded.warnings.isEmpty)
        }
        let plugins = MiniGamePlugins(["plugins": [valid]])
        let wrongType = try await plugins.load(sessionID: "session") { id, path in
            XCTAssertEqual(id, "session")
            XCTAssertEqual(path, root + "index.js")
            return .init(mime: "text/html", bodyBase64: Data("0".utf8).base64EncodedString())
        }
        XCTAssertTrue(wrongType.packets.isEmpty)
        let good = try await plugins.load(sessionID: "session") { _, _ in
            .init(mime: "application/javascript; charset=utf-8", bodyBase64: Data("0".utf8).base64EncodedString())
        }
        XCTAssertEqual(good.packets.first?.sources, ["index.js": "0"])
        do {
            _ = try await plugins.load(sessionID: "session") { _, _ in throw CancellationError() }
            XCTFail("cancellation should propagate")
        } catch is CancellationError {}
    }

    func testMiniGamePluginTimeoutAllowsIndependentMainToRender() async throws {
        let entry = """
            try{requirePlugin("Slow")}catch(_){wx.setStorageSync("isolated","yes")}
            wx.createCanvas().getContext("2d").fillRect(0,0,1,1);
            """
        // Bounded even on a test runtime without a native termination hook.
        let slow = "const until=performance.now()+2600;while(performance.now()<until){};exports.value=1;"
        let test = gameWithPlugins(entry, [("Slow", "wx1111111111111111", ["index.js": slow])])
        try await withDual(app: "", config: test.config, files: test.files, phoneView: true) { host in
            try await self.waitFor { host.state.errorMessage != nil || host.state.webContentReady }
            XCTAssertNil(host.state.errorMessage)
            XCTAssertEqual(self.storage(host, "isolated"), "yes")
            XCTAssertTrue(host.state.diagnosticLogs.contains { $0.contains("Slow") && $0.contains("初始化超时") })
        }
    }

    func testMiniGamePluginPlanBindsMainAndAuxiliaryCodeByDigest() async throws {
        let source = "void 1"
        var test = gameWithPlugins(source, [])
        test.files["/game.js"] = "void 2"
        try await withDual(app: "", config: test.config, files: test.files, phoneView: true) { host in
            XCTAssertTrue(host.state.errorMessage?.contains("game.js") == true)
            XCTAssertFalse(host.state.webContentReady)
        }
        var plan = try XCTUnwrap(test.config["__ltMiniGame"] as? [String: Any])
        plan["modules"] = [["path": "/lib/one.js", "bytes": 6, "sha256": miniGameHash("void 1")] as [String: Any]]
        test.config["__ltMiniGame"] = plan
        try await withDual(
            app: "", config: test.config, files: ["/game.js": source, "/lib/one.js": "void 2"], phoneView: true
        ) { host in
            XCTAssertTrue(host.state.errorMessage?.contains("本地模块") == true)
            XCTAssertFalse(host.state.webContentReady)
        }
    }

    func testMiniGameKeyboardUsesRealEditorAndDeliversOneCompletion() async throws {
        let code = """
            wx.createCanvas().getContext("2d").fillRect(0,0,2,2);
            GameGlobal.keys=[];
            wx.onKeyboardInput(e=>keys.push("input:"+e.value));
            wx.onKeyboardConfirm(e=>keys.push("confirm:"+e.value));
            wx.onKeyboardComplete(e=>keys.push("done:"+e.value));
            wx.showKeyboard({defaultValue:"ab",maxLength:4,confirmType:"send",
              success:r=>wx.setStorageSync("keyboard",r.errMsg),
              fail:r=>wx.setStorageSync("keyboard",r.errMsg)})
            """
        try await withDual(app: "", config: gamePlan(code), files: ["/game.js": code], phoneView: true) { host in
            let page = try XCTUnwrap(host.currentPage, host.state.errorMessage ?? "page")
            try await self.waitFor { self.storage(host, "keyboard") != nil }
            XCTAssertEqual(self.storage(host, "keyboard"), "showKeyboard:ok")
            let typed = try await page.webView.callAsyncJavaScript(
                """
                const el=document.querySelector('[data-lt-editor]');
                if(!el)return "missing";
                await wx.updateKeyboard({value:"改"});
                el.value+="ABCDEF";
                el.dispatchEvent(new Event("input"));
                el.dispatchEvent(new KeyboardEvent("keydown",{key:"Enter",cancelable:true}));
                await wx.hideKeyboard();
                return GameGlobal.keys.join("|")
                """, arguments: [:], in: nil, contentWorld: .page)
            XCTAssertEqual(typed as? String, "input:改ABC|confirm:改ABC|done:改ABC")
            let second = try await page.webView.callAsyncJavaScript(
                """
                await wx.showKeyboard({multiple:true,defaultValue:"next",maxLength:10});
                return [wx.canIUse("showKeyboard"),!!document.querySelector('textarea[data-lt-editor]')].join("|")
                """, arguments: [:], in: nil, contentWorld: .page)
            XCTAssertEqual(second as? String, "true|true")
            host.notifyAppBackground()
            let detached = try await page.webView.evaluateJavaScript("!document.querySelector('[data-lt-editor]')")
            XCTAssertEqual(detached as? Bool, true)
        }
    }

    func testMiniGameMenuReviewUsesOnlyExplicitPublicFieldsAndNeverReplays() async throws {
        let code = """
            wx.createCanvas().getContext("2d").fillRect(0,0,1,1);
            const stale=()=>({title:"stale"});
            wx.onShareAppMessage(stale);wx.offShareAppMessage(stale);
            wx.onShareAppMessage(()=>({title:"Review",query:"id=8",imageUrl:"https://unit.invalid/private",
              success:()=>wx.setStorageSync("sent","bad"),fail:r=>wx.setStorageSync("cancel",r.errMsg)}));
            wx.showShareMenu({success:r=>wx.setStorageSync("menu",r.errMsg)});
            """
        try await withDual(
            app: "", config: gamePlan(code), files: ["/game.js": code], phoneView: true, gamePublisher: true
        ) { host in
            let page = try XCTUnwrap(host.currentPage)
            try await self.waitFor { self.storage(host, "menu") != nil }
            XCTAssertEqual(self.storage(host, "menu"), "showShareMenu:ok")
            host.triggerShareAppMessage()
            try await self.waitFor { host.state.shareRequest != nil }
            let review = try XCTUnwrap(host.state.shareRequest)
            XCTAssertEqual(review.title, "Review")
            XCTAssertEqual(review.path, "game.js?id=8")
            XCTAssertEqual(review.imageUrl, "")
            host.triggerShareAppMessage()
            XCTAssertEqual(host.state.shareRequest?.id, review.id)
            host.resolveShareRequest(id: review.id, outcome: .cancelled)
            host.resolveShareRequest(id: review.id, outcome: .accepted)
            try await self.waitFor { self.storage(host, "cancel") != nil }
            XCTAssertNil(self.storage(host, "sent"))
            let invalid = try await page.webView.callAsyncJavaScript(
                """
                try{await wx.shareAppMessage({query:"token=private"});return false}
                catch(e){return e.errMsg.includes(":fail")}
                """, arguments: [:], in: nil, contentWorld: .page)
            XCTAssertEqual(invalid as? Bool, true)
            XCTAssertNil(host.state.shareRequest)
        }
    }

    func testMiniGameGatedFeaturesAndDestinationRestrictions() async throws {
        let code = """
            wx.createCanvas().getContext("2d").fillRect(0,0,1,1);
            wx.setStorageSync("caps",["showKeyboard","onKeyboardComplete","shareAppMessage",
              "onShareAppMessage","navigateToMiniProgram","requestSubscribeMessage"].map(wx.canIUse).join("|"));
            """
        try await withDual(app: "", config: gamePlan(code), files: ["/game.js": code], phoneView: true) { host in
            try await self.waitFor { self.storage(host, "caps") != nil }
            XCTAssertEqual(self.storage(host, "caps"), "true|true|false|false|false|false")
            host.triggerShareAppMessage()
            XCTAssertNil(host.state.shareRequest)
        }
        var config = gamePlan(code)
        config["navigateToMiniProgramAppIdList"] = ["wx0000000000000002"]
        try await withDual(app: "", config: config, files: ["/game.js": code], phoneView: true, gamePublisher: true) {
            host in
            let page = try XCTUnwrap(host.currentPage)
            try await self.waitFor { self.storage(host, "caps") != nil }
            XCTAssertEqual(self.storage(host, "caps"), "true|true|true|true|true|true")
            let invalid = try await page.webView.callAsyncJavaScript(
                """
                return await Promise.all([wx.navigateToMiniProgram({appId:"wx0000000000000003"}),
                 wx.navigateToMiniProgram({appId:"wx0000000000000002",envVersion:"trial"}),
                 wx.requestSubscribeMessage({tmplIds:[]})].map(p=>p.then(()=>false,e=>e.errMsg.includes(":fail"))))
                """, arguments: [:], in: nil, contentWorld: .page)
            XCTAssertEqual(invalid as? [Bool], [true, true, true])
            XCTAssertNil(host.state.childLaunch)
        }
    }

    func testMiniGameFilesSyncBridgeIsRealScopedAndSuspended() async throws {
        let entry = """
            const c=wx.createCanvas(),fs=wx.getFileSystemManager();
            c.getContext("2d").fillRect(0,0,2,2);
            const d=wx.env.USER_DATA_PATH+"/unit",f=d+"/probe";
            fs.mkdirSync(d,true);
            fs.writeFileSync(f,"ab","utf8");fs.appendFileSync(f,"c","utf8");
            const a=fs.readFileSync(f,"utf8",1,2);
            const b=fs.statSync(f),names=fs.readdirSync(d);
            fs.renameSync(f,d+"/next");
            fs.copyFileSync(d+"/next",f);
            fs.unlinkSync(f);
            let denied=0;
            for(const p of [f,d+"/../escape","wxfile://usr/../a","/__dual__/wx_config.json","file:///etc/passwd"]){
              try{fs.readFileSync(p)}catch(_){denied++}
            }
            const t=c.toTempFilePathSync({width:2,height:2}),view=new DataView(fs.readFileSync(t));
            const sessionFile=fs.saveFileSync(t);
            wx.setStorageSync("localProof",[a,b.isFile(),b.size,names[0],denied,
              view.getUint32(0).toString(16),sessionFile.startsWith("wxfile://store_"),
              fs.readFileSync("sample.txt","utf8")].join("|"));
            """
        try await withDual(
            app: "", config: gamePlan(entry), files: ["/game.js": entry, "/sample.txt": "hello"], phoneView: true
        ) { host in
            let page = try XCTUnwrap(host.currentPage, host.state.diagnosticLogs.joined(separator: "\n"))
            try await self.waitFor { self.storage(host, "localProof") != nil }
            XCTAssertEqual(self.storage(host, "localProof"), "bc|true|3|probe|5|89504e47|true|hello")
            host.notifyAppBackground()
            let rejected = try await page.webView.evaluateJavaScript(
                """
                (()=>{try{wx.getFileSystemManager().unlinkSync("wxfile://usr/unit/next");return false}catch(_){return true}})()
                """)
            XCTAssertEqual(rejected as? Bool, true)
            host.notifyAppForeground()
            let applied = try await page.webView.evaluateJavaScript(
                """
                wx.getFileSystemManager().readFileSync("wxfile://usr/unit/next","utf8")
                """)
            XCTAssertEqual(applied as? String, "abc")
        }
    }

    func testMiniGameFilesNeverForwardPrivilegedCallsOrRootMutations() async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        let fs = MiniProgramFileSystem(rootDirectory: root)
        defer { fs.closeHandles(); try? FileManager.default.removeItem(at: root) }
        for (method, payload) in [
            ("login", [:]), ("requestPayment", [:]), ("ltCloudOperation", [:]),
            ("unlink", ["filePath": "wxfile://usr"]), ("rmdir", ["dirPath": "wxfile://usr/."]),
            ("readFile", ["filePath": "/__dual__/wx_config.json"]),
            ("readFile", ["filePath": "https://invalid.test/a"]),
            ("writeFile", ["filePath": "wxfile://usr/../other", "data": "bad"]),
            ("writeFile", ["filePath": "wxfile://usr/secret", "data": "x", "storageId": "4"]),
        ] {
            let value = await fs.gameFileReply(Self.json(["method": method, "params": payload]))
            XCTAssertNil(value)
        }
    }

    private func domain(
        _ role: String, _ name: String, _ root: String, _ files: [String: String],
        entry: String? = "game.js"
    ) -> [String: Any] {
        var row: [String: Any] = [
            "role": role, "name": name, "root": root, "state": files.isEmpty ? "missing" : "ready",
        ]
        row["files"] = files.keys.sorted().map { key -> [String: Any] in
            let script = files[key]!
            return ["path": key, "bytes": script.utf8.count, "sha256": miniGameHash(script)]
        }
        if let entry, !files.isEmpty { row["entry"] = entry }
        return row
    }
    private func gameDomains(_ code: String, _ domains: [[String: Any]]) -> [String: Any] {
        var config = gamePlan(code)
        var plan = config["__ltMiniGame"] as! [String: Any]
        plan["domains"] = domains
        plan["sha256"] = miniGameHash(code)
        config["__ltMiniGame"] = plan
        return config
    }

    func testMiniGameSubpackageExecutedOnceFromRootAndAliasWithActualProgress() async throws {
        let main = """
            wx.createCanvas().getContext("2d").fillRect(0,0,1,1);
            GameGlobal.loads=0;
            let blocked=false;
            try{require("extra/game")}catch(_){blocked=true}
            const order=[];
            function complete(){if(order.length>=3)wx.setStorageSync("order",[blocked,loads,...order].join("|"))}
            wx.loadSubpackage({name:"chunk",success(){order.push(require("extra/game").result);complete()},
              fail:r=>wx.setStorageSync("order",r.errMsg)}).onProgressUpdate(e=>order.push(e.progress));
            wx.loadSubpackage({name:"extra/",success(){order.push("second");complete()},
              fail:r=>wx.setStorageSync("order",r.errMsg)});
            wx.loadSubpackage({name:"../extra",fail:()=>wx.setStorageSync("outside","blocked")});
            """
        let files = [
            "game.js": "GameGlobal.loads++;exports.result=require('./lib/value').number",
            "lib/value.js": "exports.number=41",
        ]
        let config = gameDomains(main, [domain("package", "chunk", "extra/", files)])
        try await withDual(
            app: "", config: config,
            files: [
                "/game.js": main, "/extra/game.js": files["game.js"]!,
                "/extra/lib/value.js": files["lib/value.js"]!,
            ], phoneView: true
        ) { host in
            try await self.waitFor { host.state.errorMessage != nil || self.storage(host, "order") != nil }
            XCTAssertNil(host.state.errorMessage)
            XCTAssertEqual(self.storage(host, "order"), "true|1|100|41|second")
            XCTAssertEqual(self.storage(host, "outside"), "blocked")
        }
    }

    func testMiniGameSubpackageRequiresMatchingNativeAssignmentAndExecutedEntry() async throws {
        let main = """
            wx.createCanvas().getContext("2d").fillRect(0,0,1,1);
            GameGlobal.runs=0;
            wx.loadSubpackage({name:"late",success:()=>wx.setStorageSync("mounted","ok:"+runs),fail:()=>{
               wx.loadSubpackage({name:"late",fail:()=>wx.setStorageSync("mounted","fail:"+runs)})
            }})
            """
        let config = gameDomains(main, [domain("package", "late", "chunk/", [:])])
        for (source, echo, expected) in [
            ("define('game.js',function(){GameGlobal.runs++}); require('game.js');", "/chunk/", "ok:1"),
            ("GameGlobal.runs++;throw Error('test failure')", "/chunk/", "fail:1"),
            ("GameGlobal.runs++", "/wrong/", "fail:0"),
        ] {
            let fresh = domain("package", "late", "chunk/", ["game.js": source])
            let response = Self.json(["errMsg": "loadSubPackage:ok", "moduleName": echo, "gamePackage": fresh])
            try await withDual(
                app: "", config: config, files: ["/game.js": main, "/chunk/game.js": source],
                phoneView: true, gamePublisher: true,
                bridge: { _, event, args in
                    guard event == "loadSubPackage",
                        let row = try? JSONSerialization.jsonObject(with: Data(args.utf8)) as? [String: String],
                        row["moduleName"] == "/chunk/"
                    else { return .init(ok: false, resultJSON: "{}") }
                    return .init(ok: true, resultJSON: response)
                }
            ) { host in
                try await self.waitFor { host.state.errorMessage != nil || self.storage(host, "mounted") != nil }
                XCTAssertEqual(self.storage(host, "mounted"), expected)
            }
        }
    }

    func testMiniGameWorkerSupportsBinaryMessagesAndRejectsForeignPathsAndLateCallbacks() async throws {
        let main = """
            wx.createCanvas().getContext("2d").fillRect(0,0,1,1);
            let blocks=0;
            for(const path of ["workers/../game.js","../outside.js","workers/missing.js","https://unit.invalid/a.js"]){
              try{wx.createWorker(path)}catch(_){blocks++}
            }
            try{require("workers/job")}catch(_){blocks++}
            const worker=wx.createWorker("workers/job.js");
            try{wx.createWorker("workers/job.js")}catch(_){blocks++}
            worker.onError(()=>wx.setStorageSync("workerProof","fault"));
            worker.onMessage(e=>{
              worker.terminate();
              try{worker.postMessage({})}catch(_){blocks++}
              wx.setStorageSync("workerProof",[e.answer,e.copy[0],e.auth,e.bridge,e.transport,blocks].join("|"))
            });
            worker.postMessage({binary:new Uint8Array([8,3])})
            """
        let scripts = [
            "job.js": """
            const twice=require("./utils").twice;
            worker.onMessage(v=>{
              worker.postMessage({answer:twice(v.binary[1]),copy:v.binary,auth:typeof wx.login,
                 bridge:typeof webkit,transport:typeof fetch})
            })
            """, "utils.js": "exports.twice=v=>v*2",
        ]
        let config = gameDomains(main, [domain("worker", "workers", "workers/", scripts, entry: nil)])
        try await withDual(
            app: "", config: config,
            files: [
                "/game.js": main, "/workers/job.js": scripts["job.js"]!,
                "/workers/utils.js": scripts["utils.js"]!,
            ], phoneView: true
        ) { host in
            try await self.waitFor { host.state.errorMessage != nil || self.storage(host, "workerProof") != nil }
            XCTAssertNil(host.state.errorMessage)
            XCTAssertEqual(self.storage(host, "workerProof"), "6|8|undefined|undefined|undefined|7")
        }
    }

    func testMiniGameWorkerOpenDataContextRequiresRealSharedCanvasPaint() async throws {
        let main = """
            const data=wx.getOpenDataContext(),pic=wx.getSharedCanvas();
            pic.width=6;pic.height=6;
            if(data.canvas!==pic||pic.isConnected)throw new Error();
            data.postMessage({draw:true});
            const check=setInterval(()=>{
              const bytes=pic.getContext("2d").getImageData(0,0,1,1).data;
              if(bytes[1]===255){
                clearInterval(check);
                wx.setStorageSync("shared",Array.from(bytes).join("|"))
              }
            },30);
            GameGlobal.display=()=>wx.createCanvas().getContext("2d").drawImage(pic,0,0);
            """
        let script = """
            wx.onMessage(o=>{
              if(!o.draw||typeof wx.getFriendCloudStorage==="function")return;
              const c=wx.getSharedCanvas(),ctx=c.getContext("2d");
              ctx.fillStyle="#00ff00";ctx.fillRect(0,0,2,2)
            })
            """
        let config = gameDomains(
            main, [domain("shared", "openDataContext", "open/", ["index.js": script], entry: "index.js")])
        try await withDual(
            app: "", config: config, files: ["/game.js": main, "/open/index.js": script], phoneView: true
        ) { host in
            let page = try XCTUnwrap(host.currentPage, host.state.errorMessage ?? "no page")
            try await self.waitFor { self.storage(host, "shared") != nil }
            XCTAssertEqual(self.storage(host, "shared"), "0|255|0|255")
            XCTAssertFalse(host.state.webContentReady)
            _ = try await page.webView.evaluateJavaScript("GameGlobal.display();void 0;")
            try await self.waitFor { host.state.webContentReady }
        }
    }

    func testMiniGameWorkerMissingOrAmbiguousDomainsAreNotAdvertised() async throws {
        let main = """
            wx.createCanvas().getContext("2d").fillRect(0,0,2,2);
            wx.setStorageSync("safe",[wx.canIUse("createWorker"),wx.canIUse("getOpenDataContext"),
              wx.canIUse("loadSubpackage")].join("|"));
            """
        let options = [
            domain("worker", "workers", "code/", ["w.js": "void 0"], entry: nil),
            domain("package", "x", "code/part/", ["game.js": "void 0"]),
            domain("shared", "openDataContext", "open/", ["index.js": "void 0"], entry: "index.js"),
        ]
        let config = gameDomains(main, options)
        try await withDual(
            app: "", config: config, files: ["/game.js": main, "/open/index.js": "void 1"], phoneView: true
        ) { host in
            try await self.waitFor { self.storage(host, "safe") != nil }
            XCTAssertEqual(self.storage(host, "safe"), "false|false|false")
        }
    }

    func testMiniGamePluginExplicitPublicValuesAndJSONDoNotExposeHostPrivileges() async throws {
        let main = """
            wx.createCanvas().getContext("2d").fillRect(0,0,1,1);
            let blocked=0;
            try{requirePlugin("Palette",{customEnv:{flags:{red:1}}})}catch(_){blocked++}
            try{requirePlugin("Palette",{enableRequireHostModule:true,customEnv:{read:()=>true}})}catch(_){blocked++}
            const api=requirePlugin("Palette",{enableRequireHostModule:true,customEnv:{wx,flags:{red:3}}});
            requirePlugin("Palette",ready=>ready.inspect().then(v=>wx.setStorageSync("binding",[blocked,ready===api,v].join("|"))));
            requirePlugin("Missing",()=>wx.setStorageSync("bad","called"),e=>wx.setStorageSync("absent",e.errMsg));
            """
        let body = """
            const record=require("./palette");
            Object.defineProperty(exports,"inspect",{get:()=>function(){
              let protectedModule=false;
              try{requireHostModule("../main.js")}catch(_){protectedModule=true}
              return [record.red+requireHostModule("flags").red,typeof requireHostModule("wx").login,
                  typeof customEnv.wx.getStorageSync,protectedModule].join("|")
            }})
            """
        let test = gameWithPlugins(
            main, [("Palette", "wx4444444444444444", ["index.js": body, "palette.json": "{\"red\":2}"])])
        try await withDual(app: "", config: test.config, files: test.files, phoneView: true) { host in
            try await self.waitFor { host.state.errorMessage != nil || self.storage(host, "binding") != nil }
            XCTAssertEqual(self.storage(host, "binding"), "2|true|5|undefined|undefined|true")
            XCTAssertEqual(self.storage(host, "absent"), "requirePlugin:fail unavailable")
            XCTAssertNil(self.storage(host, "bad"))
        }
    }

    func testMiniGameProfileUsesVisibleControlsAndFiltersSecrets() async throws {
        let bounds = CGRect(x: 0, y: 0, width: 390, height: 800)
        var options: [String: Any] = [
            "style": ["left": 2.0, "top": 3.0, "width": 1.0, "height": 1.0], "type": "image", "lang": "zh_CN",
        ]
        let frame = try XCTUnwrap(MiniGameUserButton.Placement(options, bounds: bounds)?.frame)
        XCTAssertTrue(bounds.contains(frame))
        XCTAssertGreaterThanOrEqual(frame.width, 116)
        XCTAssertGreaterThanOrEqual(frame.height, 40)
        options["withCredentials"] = true
        XCTAssertNil(MiniGameUserButton.Placement(options, bounds: bounds))
        let body = MiniGameUserButton.result(
            #"{"errMsg":"getUserProfile:ok","userInfo":{"nickName":"demo","openid":"hidden","phoneNumber":"hidden"},"sessionKey":"hidden"}"#
        )
        XCTAssertEqual(body["userInfo"] as? [String: String], ["nickName": "demo"])
        XCTAssertFalse(Self.json(body).contains("hidden"))
        XCTAssertNil(
            MiniGameUserButton.result(#"{"errMsg":"getUserProfile:fail","userInfo":{"nickName":"ignored"}}"#)[
                "userInfo"])
        XCTAssertFalse(MiniGameRuntime.allows("getUserProfile"))
        XCTAssertFalse(MiniGameRuntime.allows("getUserInfo"))
        XCTAssertFalse(
            MiniGameInteractions(session: makeSession(), configuration: [:]).permits(
                "ltGameProfileButton", ["action": "tap"]))
    }

    func testSkylineScopedWXSImportsFormattersAndNpmSlots() async throws {
        let main = """
            <wxs module="m" src="../../helpers/format.wxs"/>
            <feature-box price-text="{{m.format(price)}}" mode="{{badge}}">
              <text slot="{{badge}}">{{m.tag(line)}}</text>
            </feature-box>
            <global-tile caption="{{m.format(0)}}"/>
            <optional-tag><text>explicit-placeholder</text></optional-tag>
            <text class="counter" wx:for-items="{{3}}">{{item}}:{{index}};</text>
            <text>{{object?.title ?? 'default'}}</text>
            """
        let config: [String: Any] = ["usingComponents": ["global-tile": "./components/global"]]
        try await withDual(
            app: """
                App({});__wxRoute="pages/index/index";__wxRouteBegin=true;
                Page({data:{price:2.25,badge:"highlight",line:"  wave:a:b  "}})
                """, config: config,
            files: [
                "/pages/index/index.wxml": main,
                "/pages/index/index.wxss": "@import url('../../helpers/extra.wxss');",
                "/helpers/extra.wxss": "@import url(./counter.wxss);",
                "/helpers/counter.wxss": ".counter{color:#123456;}",
                "/pages/index/index.json":
                    #"{"usingComponents":{"feature-box":"@unit/panel","optional-tag":"plugin://unknown/card"},"componentPlaceholder":{"optional-tag":"view"}}"#,
                "/helpers/format.wxs": """
                var maths=require('./math.wxs');
                const prefix='Cost:';
                function amount(n){var v=maths.twice(n);return v.toFixed(2);}
                exports.format=function(n){if(!n){return 'empty';}return prefix+amount(n);};
                module.exports.tag=function(s){const p=s.trim().split(':');return p.slice(0,2).join('-').toUpperCase();};
                """,
                "/helpers/math.wxs":
                    "var factor=2;function twice(n){return Math.round(n*100*factor)/100;}module.exports={twice:twice};",
                "/miniprogram_npm/@unit/panel/index.wxml": #"<text>{{priceText}}</text><slot name="{{mode}}"/>"#,
                "/components/global/index.wxml": "<text>{{caption}}</text>",
            ], routePlan: #"{"requestedRenderer":"skyline","scripts":[]}"#
        ) { host in
            let page = try XCTUnwrap(host.currentPage, host.state.errorMessage ?? "unmounted")
            try await self.waitFor { host.state.webContentReady || host.state.errorMessage != nil }
            var text = ""
            for _ in 0..<35 {
                text = try await page.webView.evaluateJavaScript("document.body.innerText") as? String ?? ""
                if text.contains("WAVE-A") { break }
                try await Task.sleep(for: .milliseconds(40))
            }
            let color =
                try await page.webView.evaluateJavaScript("getComputedStyle(document.querySelector('.counter')).color")
                as? String
            XCTAssertEqual(color, "rgb(18, 52, 86)")
            for token in ["Cost:4.50", "WAVE-A", "empty", "explicit-placeholder", "0:0;", "2:2;", "default"] {
                XCTAssertTrue(text.contains(token), text)
            }
        }
    }

    func testSkylineWXSRejectsSideEffectsPrototypeAccessAndImportCycles() async throws {
        for source in [
            "module.exports.a=function(s){return s.constructor()}",
            "function a(n){return a(n);}module.exports={a:a};",
            "exports.f=function(x){let y=x; y=other();return y;}",
            "exports.value=wx.getStorageSync('id');",
            "module.exports.a=function(n){if(n)return document.cookie;return 0;}",
            "exports.x=function(data){return data[\"__proto__\"]}",
            "exports.f=function(n){return Math.random()}",
            "var helper=require('./fn.wxs');module.exports.data=helper.file",
        ] { XCTAssertThrowsError(try MiniProgramExpression.pureModule(source), source) }
        let config: [String: Any] = ["subPackages": [["root": "part", "independent": true] as [String: Any]]]
        let renderer = MiniProgramWebRenderer(
            route: "part/pages/index", root: "part", requested: "skyline", config: config)
        for dependency in ["../../out.wxs", "https://invalid.test/a.wxs", "./util.wxs", "/other/s.wxs"] {
            var paths = [String]()
            let package = MiniProgramTemplatePackage(renderer: renderer, config: config) { path in
                paths.append(path)
                return path.hasSuffix("util.wxs") ? "var lib=require('\(dependency)');exports.val=lib.val;" : nil
            }
            do {
                _ = try await package.page(#"<wxs module="test" src="./util.wxs"/><text>{{test.val}}</text>"#)
                XCTFail("cross-package or cyclic WXS was accepted")
            } catch {}
            XCTAssertTrue(paths.allSatisfy { $0.hasPrefix("/part/") && !$0.contains("..") })
        }
    }

    func testCloudSnapshotWatchThroughPublicLibraryClosesAfterFirstRead() async throws {
        typealias Probe = MiniProgramCloudTests
        let log = Probe.Recorder()
        let transport = log.transport { request, _ in
            XCTAssertEqual(request.httpMethod, "GET")
            let url = try XCTUnwrap(request.url)
            XCTAssertTrue(url.path.hasSuffix("/collections/items/documents"))
            let items = try XCTUnwrap(URLComponents(url: url, resolvingAgainstBaseURL: false)?.queryItems)
            XCTAssertEqual(items.first { $0.name == "limit" }?.value, "1")
            XCTAssertEqual(items.first { $0.name == "query" }?.value, #"{"_id":"first"}"#)
            return try Probe.body(["list": [["_id": "first", "time": ["$date": ["$numberLong": "88"]]]]])
        }
        try await withDual(
            app: """
                App({onLaunch(){
                  const c=wx.cloud,put=(k,v)=>wx.setStorageSync(k,String(v));
                  c.init({env:"\(Probe.env)"});
                  const w=c.database().collection("items").doc("first").watch({
                    onChange(s){
                      const f=s.docChanges[0];
                      put("snap",[s.mode,s.type,f.queueType,f.docId,s.docs[0].time.getTime()].join(":"));
                      w.close().then(()=>w.close()).then(()=>put("closed",true),e=>put("err",e.errMsg))
                    },
                    onError:e=>put("err",e.errMsg)
                  });
                }})
                """, phoneView: true, cloudTransport: transport, cloudWatch: true
        ) { host in
            try await self.waitFor { self.storage(host, "closed") != nil || self.storage(host, "err") != nil }
            XCTAssertNil(self.storage(host, "err"))
            XCTAssertEqual(self.storage(host, "snap"), "snapshot:init:init:first:88")
            XCTAssertEqual(self.storage(host, "closed"), "true")
            XCTAssertEqual(log.requests.count, 1)
        }
    }

    func testCloudPublicGatewayOnlyCallsReviewedHostWithoutIdentity() async throws {
        typealias Probe = MiniProgramCloudTests
        let recorder = Probe.Recorder()
        let transport = recorder.transport { request, _ in
            XCTAssertEqual(request.url?.host, Probe.publicHost)
            XCTAssertEqual(request.url?.path, "/ping")
            XCTAssertNil(request.value(forHTTPHeaderField: "Authorization"))
            XCTAssertNil(request.value(forHTTPHeaderField: "Cookie"))
            XCTAssertFalse(request.httpShouldHandleCookies)
            return try Probe.body(["value": 7])
        }
        try await withDual(
            app: """
                App({onLaunch(){
                  const c=wx.cloud,put=(k,v)=>wx.setStorageSync(k,String(v));
                  (async()=>{
                    c.init({env:"\(Probe.env)"});
                    const route=c.services.Gateway({domain:"\(Probe.publicHost)"});
                    const first=await route.call({path:"/ping"});
                    const second=await route.request({url:"https://\(Probe.publicHost)/ping",method:"POST",data:{message:1}});
                    put("result",first.data.value+second.data.value);
                    let failed=0;
                    for(const fn of [
                      ()=>route.call({path:"https://other.app.tcloudbase.com/ping"}),
                      ()=>route.request({path:"/ping",header:{Authorization:"no"}}),
                      ()=>route.call({path:"/ping",config:{env:"foreign"}}),
                      ()=>c.services.Gateway({domain:"unbound.app.tcloudbase.com"}).call({path:"/ping"}),
                      ()=>c.database().createCollection("items")
                    ])try{await fn()}catch(e){if(e.errMsg.includes(":fail"))failed++}
                    put("reject",failed)
                  })().catch(e=>put("error",e.errMsg||e.message||e))
                }})
                """, phoneView: true, cloudTransport: transport, cloudGateway: true
        ) { host in
            try await self.waitFor { self.storage(host, "reject") != nil || self.storage(host, "error") != nil }
            XCTAssertNil(self.storage(host, "error"))
            XCTAssertEqual(self.storage(host, "result"), "14")
            XCTAssertEqual(self.storage(host, "reject"), "5")
            XCTAssertEqual(recorder.requests.count, 2)
        }
    }

    func testBLEUsesActualPerModeMaximumAndScannerKeepsRawBytes() {
        let withReply = MiniProgramBluetooth.writeLimit(nil) { $0 == .withResponse ? 145 : 80 }
        XCTAssertEqual(withReply["mtu"] as? Int, 145)
        let queued = MiniProgramBluetooth.writeLimit("writeNoResponse") { $0 == .withResponse ? 145 : 80 }
        XCTAssertEqual(queued["mtu"] as? Int, 80)
        XCTAssertNil(
            MiniProgramBluetooth.writeLimit("unrecognized") { _ in
                XCTFail(); return 200
            }["mtu"])
        XCTAssertNil(MiniProgramBluetooth.writeLimit("write") { _ in 0 }["mtu"])
        let result = MiniProgramScanResult(result: "é", scanType: "QR_CODE", payload: Data([0xe9]))
        XCTAssertEqual(result.fields["rawData"], "6Q==")
        XCTAssertEqual(result.fields["charSet"], "iso-8859-1")
        XCTAssertNil(MiniProgramScanRequest(["onlyFromCamera": 1]))
    }

    func testNDEFTypeFilterAndPublicTextRecordsWithoutTagSerial() throws {
        typealias D = MiniProgramDeviceAccess
        XCTAssertTrue(D.supportedFilters(["NFC-V", "NDEF"]))
        XCTAssertTrue(D.supportedFilters(["MIFARE Ultralight"]))
        XCTAssertFalse(D.supportedFilters(["NFC-V", "ISO-DEP"]))
        XCTAssertFalse(D.supportedFilters(["NDEF", "NDEF"]))
        XCTAssertFalse(D.PublicTag.vicinity.matches(["ISO-DEP"]))
        let text = try XCTUnwrap(D.PublicRecord(tnf: 2, type: Data("text/plain".utf8), payload: Data("你好".utf8)))
        let uri = try XCTUnwrap(
            D.PublicRecord(tnf: 1, type: Data([85]), payload: Data([4]) + Data("example.invalid".utf8)))
        let v = try XCTUnwrap(D.discovered([text, uri], tag: .vicinity))
        XCTAssertEqual(v["techs"] as? [String], ["NFC-V", "NDEF"])
        XCTAssertNil(v["id"])
        let rows = try XCTUnwrap((v["messages"] as? [[[String: Any]]])?.first)
        XCTAssertEqual(rows.first?["tnf"] as? Int, 2)
        XCTAssertEqual(rows.last?["tnf"] as? Int, 1)
        XCTAssertNil(D.PublicRecord(tnf: 2, type: Data("text/html".utf8), payload: Data("<b>".utf8)))
        XCTAssertNil(D.PublicRecord(tnf: 2, type: Data("text/plain".utf8), payload: Data([0xff])))
        XCTAssertNil(D.PublicRecord(tnf: 1, type: Data([85]), payload: Data([0]) + Data("file:///local".utf8)))
        XCTAssertNil(
            D.PublicRecord(tnf: 1, type: Data([85]), payload: Data([4]) + Data("name:password@example.invalid".utf8)))
    }

    func testLiveFilterUsesLocalPNGAndChecksDigestBeforeRendering() throws {
        typealias Filter = MiniProgramLiveFilter
        XCTAssertTrue(MiniProgramLiveOptions.supports("applyFilter"))
        XCTAssertTrue(MiniProgramLiveOptions.supports("clearFilters"))
        let options = try XCTUnwrap(
            MiniProgramLiveOptions(
                "insertLivePusher",
                ["livePusherId": 91, "position": ["width": 180, "height": 120]]))
        let fill = CIImage(color: .init(red: 1, green: 0, blue: 0, alpha: 1))
        let image = try XCTUnwrap(CIContext().createCGImage(fill, from: .init(x: 0, y: 0, width: 64, height: 64)))
        let png = try XCTUnwrap(NSBitmapImageRep(cgImage: image).representation(using: .png, properties: [:]))
        let digest = Insecure.MD5.hash(data: png).map { String(format: "%02x", $0) }.joined()
        let valid = try XCTUnwrap(Filter.Request(["path": "/colors.png", "alpha": 1, "md5": digest]))
        XCTAssertNil(Filter.Request(["path": "https://fixture.invalid/x.png", "alpha": 1]))
        XCTAssertNil(Filter.Request(["path": "file:///x.png", "alpha": 0]))
        XCTAssertNil(Filter.Request(["path": "/x.png", "alpha": true]))
        XCTAssertNil(Filter.Request(["path": "/x.png", "alpha": 1.01]))
        XCTAssertNil(Filter(Data([1, 2]), request: valid))
        let mismatch = try XCTUnwrap(
            Filter.Request(["path": "/colors.png", "alpha": 1, "md5": String(repeating: "0", count: 32)]))
        XCTAssertNil(Filter(png, request: mismatch))
        let filter = try XCTUnwrap(Filter(png, request: valid))
        XCTAssertEqual(filter.dimension, 16)
        XCTAssertEqual(filter.cube.count, 64 * 64 * 4 * 4)
        let effects = MiniProgramLiveEffects()
        var input: CVPixelBuffer?
        XCTAssertEqual(CVPixelBufferCreate(nil, 64, 64, kCVPixelFormatType_32BGRA, nil, &input), kCVReturnSuccess)
        let pixel = try XCTUnwrap(input)
        CVPixelBufferLockBaseAddress(pixel, [])
        memset(CVPixelBufferGetBaseAddress(pixel), 255, CVPixelBufferGetBytesPerRow(pixel) * 64)
        CVPixelBufferUnlockBaseAddress(pixel, [])
        effects.filter = filter
        let output = try XCTUnwrap(effects.process(pixel, options: options))
        CVPixelBufferLockBaseAddress(output, .readOnly)
        defer { CVPixelBufferUnlockBaseAddress(output, .readOnly) }
        let bytes = try XCTUnwrap(CVPixelBufferGetBaseAddress(output)).assumingMemoryBound(to: UInt8.self)
        XCTAssertGreaterThan(bytes[2], 231)
        XCTAssertLessThan(bytes[1], 25)
        XCTAssertLessThan(bytes[0], 25)
        effects.filter = nil
        XCTAssertTrue(effects.process(pixel, options: options) === pixel)
    }

    func testMiniGameScopedCloudReadsOnlyExplicitResourcesAndRevokesOnHide() async throws {
        typealias Probe = MiniProgramCloudTests
        let recorder = Probe.Recorder()
        let transport = recorder.transport { request, _ in
            XCTAssertEqual(request.url?.host, URL(string: Probe.gateway)?.host)
            XCTAssertEqual(request.httpMethod, "GET")
            XCTAssertTrue(request.url?.path.hasSuffix("/collections/items/documents") == true)
            return try Probe.body(["list": [["_id": "ok"]]])
        }
        let game = """
            const canvas=wx.createCanvas();
            canvas.getContext("2d").fillRect(0,0,2,2);
            (async()=>{
              const cloud=wx.cloud;
              cloud.init({env:"\(Probe.env)"});
              const db=cloud.database();
              let denied=0;
              for(const f of [()=>db.collection("other").get(),()=>db.collection("items").add({data:{v:1}}),
                               ()=>db.startTransaction(),()=>cloud.callFunction({name:"other"})])
                try{await f()}catch(e){if(e.errMsg.includes(":fail"))denied++}
              const data=await db.collection("items").get();
              GameGlobal.checked=[wx.canIUse("cloud"),wx.canIUse("cloud.uploadFile"),data.data[0]._id,denied].join("|");
            })().catch(e=>GameGlobal.checked=e.errMsg||e.message||String(e))
            """
        try await withDual(
            app: "", config: gamePlan(game), files: ["/game.js": game], phoneView: true, cloudTransport: transport,
            gameCloud: true
        ) { host in
            let page = try XCTUnwrap(host.currentPage, host.state.errorMessage ?? "game")
            var status = ""
            for _ in 0..<70 {
                status = try await page.webView.evaluateJavaScript("GameGlobal.checked||''") as? String ?? ""
                if !status.isEmpty { break }
                try await Task.sleep(for: .milliseconds(25))
            }
            XCTAssertEqual(status, "true|false|ok|4")
            XCTAssertEqual(recorder.requests.count, 1)
            XCTAssertEqual(host.cloudEnvironment, Probe.env)
            host.notifyAppBackground()
            XCTAssertNil(host.cloudEnvironment)
            host.notifyAppForeground()
            let closed = try await page.webView.evaluateJavaScript("wx.cloud.inited || wx.canIUse('cloud')")
            XCTAssertEqual(closed as? Bool, false)
        }
        let inactive = "const c=wx.createCanvas();c.getContext('2d').fillRect(0,0,2,2);"
        try await withDual(
            app: "", config: gamePlan(inactive), files: ["/game.js": inactive], phoneView: true,
            cloudTransport: transport
        ) { host in
            let page = try XCTUnwrap(host.currentPage)
            XCTAssertNil(host.cloudEnvironment, "a page grant must never flow into a game")
            let enabled = try await page.webView.evaluateJavaScript("!!wx.cloud||wx.canIUse('cloud')")
            XCTAssertEqual(enabled as? Bool, false)
            XCTAssertEqual(recorder.requests.count, 1)
        }
    }

    func testMiniGameMissingAdProviderDoesNotCrashOrGrantRewards() async throws {
        let source = """
            const ad=wx.createRewardedVideoAd({adUnitId:"fixture"});
            let errors=0,successes=0;
            ad.onError(()=>errors++);ad.onClose(()=>successes++);ad.onLoad(()=>successes++);
            (async()=>{
              for(const m of ["load","show"])await ad[m]().then(()=>successes++,()=>{});
              ad.destroy();
              const methods=["setUserCloudStorage","requestMidasPayment","startSoterAuthentication"];
              let denied=0;
              for(const m of methods)try{await wx[m]({})}catch(e){if(e.errMsg.includes(":fail"))denied++}
              const available=["createRewardedVideoAd",...methods].filter(m=>wx.canIUse(m)).length;
              wx.setStorageSync("gates",[available,errors,successes,denied].join(":"));
            })();
            const view=wx.createCanvas();view.getContext("2d").fillRect(0,0,4,4);
            """
        try await withDual(app: "", config: gamePlan(source), files: ["/game.js": source], phoneView: true) { host in
            try await self.waitFor { self.storage(host, "gates") != nil && host.state.webContentReady }
            XCTAssertEqual(self.storage(host, "gates"), "0:2:0:3")
            XCTAssertFalse(MiniGameRuntime.allows("requestVirtualPayment"))
            XCTAssertFalse(MiniGameRuntime.allows("setUserCloudStorage"))
        }
    }

    func testMiniGameSubpackageIgnoresResultsFromPriorForeground() async throws {
        let main = """
            GameGlobal.runs=0;GameGlobal.errors=0;
            wx.createCanvas().getContext("2d").fillRect(0,0,2,2);
            wx.loadSubpackage({name:"late",fail(){GameGlobal.errors++}});
            """
        let code = "GameGlobal.runs++"
        let config = gameDomains(main, [domain("package", "late", "chunk/", [:])])
        let fresh = domain("package", "late", "chunk/", ["game.js": code])
        let response = Self.json(["errMsg": "loadSubPackage:ok", "moduleName": "/chunk/", "gamePackage": fresh])
        let began = expectation(description: "offline load requested")
        try await withDual(
            app: "", config: config, files: ["/game.js": main, "/chunk/game.js": code], phoneView: true,
            gamePublisher: true,
            bridge: { _, event, _ in
                guard event == "loadSubPackage" else { return .init(ok: false, resultJSON: "{}") }
                began.fulfill()
                try? await Task.sleep(for: .milliseconds(480))
                return .init(ok: true, resultJSON: response)
            }
        ) { host in
            let page = try XCTUnwrap(host.currentPage)
            await self.fulfillment(of: [began], timeout: 2)
            host.notifyAppBackground()
            host.notifyAppForeground()
            try await Task.sleep(for: .milliseconds(600))
            let state = try await page.webView.evaluateJavaScript("[GameGlobal.runs,GameGlobal.errors].join()")
            XCTAssertEqual(state as? String, "0,1")
        }
    }

    func testMiniGameDescriptorsShareQueuesAndKeepOriginalReadBuffer() async throws {
        let body = """
            const fs=wx.getFileSystemManager(),p=wx.env.USER_DATA_PATH+"/fd-test";
            const c=wx.createCanvas();c.getContext("2d").fillRect(0,0,1,1);
            (async()=>{
              const fd=fs.openSync({filePath:p,flag:"w+"});
              const wrote=fs.writeSync({fd,data:new Uint8Array([1,2,3,4]).buffer,offset:1,length:3});
              const buf=new Uint8Array([9,9,9,9]),r=fs.readSync({fd,arrayBuffer:buf.buffer,offset:1,length:2,position:0});
              const s=fs.fstatSync({fd});
              fs.ftruncateSync({fd,length:2});fs.closeSync({fd});
              await fs.appendFile({filePath:p,data:new Uint8Array([8]).buffer});
              const h=await fs.open({filePath:p,flag:"r"});
              const asyncRead=await fs.read({fd:h.fd,arrayBuffer:buf.buffer,offset:0,length:3});
              const last=await fs.fstat({fd:h.fd});
              await fs.close({fd:h.fd});
              let blocked=0;
              for(const call of [
                ()=>fs.readSync({fd:h.fd,arrayBuffer:buf.buffer,length:1}),
                ()=>fs.readFile({filePath:"/__dual__/wx_config.json"}),
                ()=>fs.open({filePath:"wxfile://sdk/private",flag:"w"}),
                ()=>fs.readSync({fd,arrayBuffer:buf.buffer,offset:3,length:3}),
                ()=>fs.writeFile({filePath:"wxfile://usr",data:"bad"})])
                try{await call()}catch(_){blocked++}
              const local=await fs.readFile({filePath:"data/sample.txt",encoding:"utf8"});
              wx.setStorageSync("fdResult",[wrote.bytesWritten,r.bytesRead,r.arrayBuffer===buf.buffer,s.isFile(),
                 asyncRead.arrayBuffer===buf.buffer,Array.from(buf),last.stats.size,blocked,local.data].join("|"));
            })().catch(e=>wx.setStorageSync("fdResult",e.errMsg||e.message||String(e)));
            """
        try await withDual(
            app: "", config: gamePlan(body), files: ["/game.js": body, "/data/sample.txt": "safe"], phoneView: true
        ) { host in
            try await self.waitFor { self.storage(host, "fdResult") != nil || host.state.errorMessage != nil }
            XCTAssertNil(host.state.errorMessage)
            XCTAssertEqual(self.storage(host, "fdResult"), "3|2|true|true|true|2,3,8,9|3|5|safe")
        }
    }

    func testMiniProgramForegroundDefersOnShowAndKeepsPageStackAcrossTransportReturn() async throws {
        let route = "pages/detail/index"
        let attempts = Count()
        try await withDual(
            app: """
                let shows = 0, launches = 0;
                App({
                    onLaunch(){wx.setStorageSync('launches',String(++launches))},
                    onShow(){wx.setStorageSync('shows',String(++shows))},
                    onHide(){wx.setStorageSync('hidden','yes')}
                });
                """,
            planRead: { path in
                if path.hasSuffix(route) { attempts.increment() }
            }
        ) { host in
            try await waitFor { host.state.webContentReady && self.storage(host, "shows") == "1" }
            let first = try XCTUnwrap(host.currentPage)
            let opened = await host.navigateTo(url: "/" + route + "?from=fixture")
            XCTAssertTrue(opened, "\(host.state.diagnosticLogs)")
            let detail = try XCTUnwrap(host.currentPage)
            let reads = attempts.value
            host.notifyAppBackground()
            try await waitFor { self.storage(host, "hidden") == "yes" }
            host.notifyAppForeground(when: .waiting)
            host.notifyAppForeground(when: .retryable)
            host.notifyAppForeground(when: .waiting)
            XCTAssertFalse(host.permissions.foreground)
            XCTAssertNil(host.state.errorMessage)
            XCTAssertEqual(self.storage(host, "shows"), "1")
            host.notifyAppForeground(when: .ready)
            host.notifyAppForeground(when: .ready)
            try await waitFor { self.storage(host, "shows") == "2" }
            XCTAssertTrue(host.permissions.foreground)
            XCTAssertEqual(self.storage(host, "launches"), "1")
            XCTAssertEqual(attempts.value, reads)
            XCTAssertEqual(host.state.pageDepth, 2)
            XCTAssertTrue(host.currentPage === detail)
            XCTAssertTrue(host.navigateBack())
            XCTAssertTrue(host.currentPage === first)
            let reopened = await host.navigateTo(url: "/" + route)
            XCTAssertTrue(reopened, "\(host.state.diagnosticLogs)")
            XCTAssertEqual(attempts.value, reads + 1)
            XCTAssertNil(host.state.errorMessage)
            host.notifyAppBackground()
            host.notifyAppForeground(when: .ended)
            XCTAssertEqual(host.state.errorMessage, MiniProgramAssetError.sessionEnded.localizedDescription)
        }
    }

    func testMiniGamePluginGameCenterAndCommonUseOwnMountsWithNoHostPrivileges() async throws {
        let entry = """
            const options={enableRequireHostModule:true,customEnv:{wx}};
            const Center=requirePlugin("MiniGameCenter",options).default;
            const center=new Center();
            center.on("ready",v=>wx.setStorageSync("centerReady",v));
            const common=requirePlugin("MiniGameCommon",options).default();
            common.read(v=>wx.setStorageSync("commonReady",v));
            common.notOffered().then(()=>wx.setStorageSync("guard","bad"),()=>wx.setStorageSync("guard",
                [typeof common.notOffered,typeof common.constructor,typeof common.then].join("|")));
            wx.createCanvas().getContext("2d").fillRect(0,0,1,1)
            """
        let center = """
            definePlugin("__plugin__/wx1111111111111111/",function(define,require,module,exports){
              define("/__plugins__/wx1111111111111111/lib/entry.js", function(require,module){
                const value=require("./value.json");
                let blocked=0;
                for(const name of ["__plugin__/wx2222222222222222/lib/value.json",
                      "/__plugins__/wx1111111111111111/../lib/value.json","plugin://wx2222222222222222/value"]){
                  try{require(name)}catch(_){blocked++}
                }
                module.exports=class { on(event,cb){if(event==="ready")cb(value.tag+"|"+blocked)} };
              });
              exports.default=require("plugin-private://wx1111111111111111/lib/entry");
            })
            """
        let common = """
            const local=require("addon/lib/value.json");
            if(local!==require("__plugin__/wx2222222222222222/lib/value.json"))throw new Error();
            exports.default=()=>({read(cb){
              cb([local.tag,typeof wx.login,typeof wx.getStorageSync,typeof webkit].join("|"))
            }});
            """
        var test = gameWithPlugins(entry, [
            ("MiniGameCenter", "wx1111111111111111", ["index.js": center, "lib/value.json": #"{"tag":"alpha"}"#]),
            ("MiniGameCommon", "wx2222222222222222", ["index.js": common, "lib/value.json": #"{"tag":"beta"}"#])
        ])
        var plan = try XCTUnwrap(test.config["__ltMiniGame"] as? [String: Any])
        var deps = try XCTUnwrap(plan["dependencies"] as? [String: Any])
        var packages = try XCTUnwrap(deps["plugins"] as? [[String: Any]])
        packages[0]["delivery"] = "cache"
        packages[1]["delivery"] = "download"
        packages[1]["mount"] = "addon"
        deps["plugins"] = packages
        plan["dependencies"] = deps
        test.config["__ltMiniGame"] = plan
        try await withDual(app: "", config: test.config, files: test.files, phoneView: true) { host in
            try await self.waitFor {
                host.state.errorMessage != nil || (host.state.webContentReady && self.storage(host, "centerReady") != nil
                    && self.storage(host, "commonReady") != nil && self.storage(host, "guard") != nil)
            }
            XCTAssertNil(host.state.errorMessage, "\(host.state.diagnosticLogs)")
            XCTAssertEqual(self.storage(host, "centerReady"), "alpha|3")
            XCTAssertEqual(self.storage(host, "commonReady"), "beta|undefined|undefined|undefined")
            XCTAssertEqual(self.storage(host, "guard"), "undefined|undefined|undefined")
            let logs = host.state.diagnosticLogs.joined(separator: "\n")
            XCTAssertTrue(logs.contains("MiniGameCenter：缓存包校验通过，隔离入口已加载"))
            XCTAssertTrue(logs.contains("MiniGameCommon：下载包校验通过，隔离入口已加载"))
            XCTAssertFalse(logs.contains("wx1111111111111111"))
            XCTAssertFalse(logs.contains("wx2222222222222222"))
        }
    }

    func testMiniGamePluginDeliveryFailuresExposeOnlyFixedDiagnostics() async throws {
        let rows: [[String: Any]] = ["denied", "digestMismatch", "catalogTimeout", "https://private.invalid/key"].enumerated().map {
            number, status in
            ["alias": "Sample\(number)", "provider": "wx000000000000000\(number)", "version": "latest",
             "context": "isolatedContext", "state": status]
        }
        let result = try await MiniGamePlugins(["plugins": rows]).load(sessionID: "offline") { _, _ in
            XCTFail("Missing assignments must not read code")
            return nil
        }
        let messages = result.warnings.joined()
        XCTAssertEqual(result.warnings.count, 4)
        XCTAssertTrue(messages.contains("平台拒绝分配"))
        XCTAssertTrue(messages.contains("摘要校验失败"))
        XCTAssertTrue(messages.contains("刷新旧版插件清单超时"))
        XCTAssertFalse(messages.contains("private.invalid"))
        XCTAssertFalse(messages.contains("wx000"))
        XCTAssertTrue(result.packets.isEmpty)

        let kinds = ["deliveryIdentity", "deliveryVersion", "deliveryDigest", "deliveryEncoding", "deliveryIncomplete"]
        let issues: [[String: Any]] = kinds.enumerated().map { index, reason in
            ["alias":"Dependency\(index)", "provider":"wx000000000000000\(index)",
             "version":"latest", "context":"isolatedContext", "state":reason]
        }
        let rejected = try await MiniGamePlugins(["plugins":issues]).load(sessionID:"offline") { _, _ in
            XCTFail("A rejected delivery must not read any plugin files")
            return nil
        }
        XCTAssertTrue(rejected.packets.isEmpty)
        XCTAssertEqual(rejected.warnings.count, kinds.count)
        let report = rejected.warnings.joined()
        for expected in ["插件身份", "指定的插件版本", "指定的插件摘要", "差分包", "可核验的正式版"] {
            XCTAssertTrue(report.contains(expected))
        }
        XCTAssertFalse(report.contains("wx000"))
        XCTAssertFalse(report.contains("delivery"))
    }

    func testForegroundRestoresReclaimedRendererWithOriginalServiceAndPageData() async throws {
        let route = "pages/index/index"
        let common = """
            var __wxAppCode__=__wxAppCode__ || {};
            __wxAppCode__['\(route).json']={usingComponents:{}};
            var __LAZY_CODE_LOADING_CHUNK_MAP__={'\(route)':'chunk_1'};
            """
        let view = """
            \(common)
            window.__wxAppCode__['\(route).wxml']=function(env){
              const value=env.message?.__value__??env.message;
              return {tag:'wx-page',attr:{},children:[{tag:'wx-view',attr:{},children:[String(value)]}]}
            };
            window.__wxAppCode__['\(route).wxss']=function(){};
            """
        let app = """
            function bump(key){wx.setStorageSync(key,String(1+Number(wx.getStorageSync(key)||0)))}
            App({onLaunch(){bump('launches')},onShow(){bump('shows')},onHide(){bump('hides')}});
            """
        let service = """
            __wxRoute='\(route)'; __wxRouteBegin=true;
            Page({data:{message:'initial'},
              onLoad(q){wx.setStorageSync('loads',String(1+Number(wx.getStorageSync('loads')||0)));
                this.setData({message:'retained-'+q.id})},
              onShow(){wx.setStorageSync('pageShows',String(1+Number(wx.getStorageSync('pageShows')||0)))},
              onUnload(){wx.setStorageSync('unloaded','yes')}
            });
            """
        let config: [String: Any] = [
            "isLazyLoad": true, "page": [route + ".html": ["window": [String: String]()]],
            "appLaunchInfo": ["path": route, "query": ["id": "42"], "scene": 1089] as [String: Any],
        ]
        try await withDual(
            app: "", view: view, config: config,
            files: ["/common.app.js": common, "/appservice.app.js": app,
                    "/chunk_1.appservice.js": service, "chunk_1.webview.js": "void 0;"], phoneView: true
        ) { host in
            try await self.waitFor { host.state.webContentReady || host.state.errorMessage != nil }
            let before = try XCTUnwrap(host.currentPage, "\(host.state.diagnosticLogs)")
            let text = try await before.webView.evaluateJavaScript("document.body.innerText.trim()") as? String
            XCTAssertEqual(text, "retained-42")
            let session = host.session.sessionId
            host.notifyAppBackground()
            host.notifyAppBackground()
            try await self.waitFor { self.storage(host, "hides") == "1" }
            before.webViewWebContentProcessDidTerminate(before.webView)
            before.webViewWebContentProcessDidTerminate(before.webView)
            host.notifyAppForeground(when: .waiting)
            XCTAssertTrue(host.currentPage === before)
            XCTAssertFalse(host.permissions.foreground)
            XCTAssertNil(host.state.errorMessage)
            host.notifyAppForeground()
            host.notifyAppForeground()
            try await self.waitFor {
                host.state.viewRecoveryPendingRetry || host.state.errorMessage != nil
                    || (host.state.webContentReady && self.storage(host, "shows") == "2")
            }
            let after = try XCTUnwrap(host.currentPage, "\(host.state.diagnosticLogs)")
            XCTAssertFalse(after === before)
            XCTAssertEqual(after.webviewId, before.webviewId)
            XCTAssertEqual(after.rawPath, before.rawPath)
            XCTAssertEqual(host.session.sessionId, session)
            XCTAssertEqual(host.state.pageDepth, 1)
            let restored = try await after.webView.evaluateJavaScript("document.body.innerText.trim()") as? String
            XCTAssertEqual(restored, "retained-42", "\(host.state.diagnosticLogs)")
            XCTAssertEqual(self.storage(host, "loads"), "1")
            XCTAssertEqual(self.storage(host, "launches"), "1")
            XCTAssertEqual(self.storage(host, "pageShows"), "2")
            XCTAssertNil(self.storage(host, "unloaded"))
            before.webViewWebContentProcessDidTerminate(before.webView)
            XCTAssertTrue(host.currentPage === after)
            XCTAssertTrue(host.state.webContentReady)
        }
    }

    func testForegroundReclaimedParentAndHiddenTabRestoreOnlyOnSelection() async throws {
        let index = "pages/index/index", detail = "pages/detail/index", other = "pages/other/index"
        let count = Count()
        let config: [String: Any] = [
            "pages": [index, detail, other],
            "tabBar": ["list": [["pagePath": index + ".html", "text": "Home"], ["pagePath": other + ".html", "text": "Other"]]],
            "page": Dictionary(uniqueKeysWithValues: [index, detail, other].map { ($0 + ".html", [String: String]()) })
        ]
        try await withDual(
            app: """
                App({});
                __wxRoute="pages/index/index";__wxRouteBegin=true;
                Page({onLoad(){wx.setStorageSync("homeLoads",String(Number(wx.getStorageSync("homeLoads")||0)+1))}});
                __wxRoute="pages/detail/index";__wxRouteBegin=true;
                Page({onLoad(){wx.setStorageSync("detailLoads",String(Number(wx.getStorageSync("detailLoads")||0)+1))}});
                __wxRoute="pages/other/index";__wxRouteBegin=true;Page({});
                """,
            config: config, documentRead: { path in if path == "/first.js" { count.increment() } }
        ) { host in
            try await self.waitFor { host.state.webContentReady }
            let root = try XCTUnwrap(host.currentPage)
            let opened = await host.navigateTo(url: "/" + detail + "?id=7")
            XCTAssertTrue(opened)
            let child = try XCTUnwrap(host.currentPage)
            let reads = count.value
            host.notifyAppBackground()
            root.webViewWebContentProcessDidTerminate(root.webView)
            child.webViewWebContentProcessDidTerminate(child.webView)
            XCTAssertFalse(host.navigateBack())
            XCTAssertEqual(host.state.pageDepth, 2)
            XCTAssertTrue(host.currentPage === child)
            host.notifyAppForeground()
            try await self.waitFor { host.state.webContentReady || host.state.viewRecoveryPendingRetry }
            XCTAssertEqual(host.currentPage?.webviewId, child.webviewId)
            XCTAssertEqual(host.currentPage?.rawPath, child.rawPath)
            XCTAssertFalse(host.currentPage === child)
            XCTAssertEqual(host.state.pageDepth, 2)
            XCTAssertEqual(count.value, reads, "hidden parent must not reload just because its child became visible")
            let popped = await host.backWhenReady()
            XCTAssertTrue(popped)
            try await self.waitFor { host.state.webContentReady }
            let firstReturn = try XCTUnwrap(host.currentPage)
            XCTAssertFalse(firstReturn === root)
            XCTAssertEqual(firstReturn.webviewId, root.webviewId)
            XCTAssertEqual(count.value, reads + 1)
            let switched = await host.switchTab(url: "/" + other)
            XCTAssertTrue(switched, "\(host.state.diagnosticLogs)")
            firstReturn.webViewWebContentProcessDidTerminate(firstReturn.webView)
            XCTAssertEqual(host.currentPage?.route, other)
            let selected = await host.switchTab(url: "/" + index)
            XCTAssertTrue(selected)
            XCTAssertEqual(host.currentPage?.webviewId, root.webviewId)
            XCTAssertEqual(self.storage(host, "homeLoads"), "1")
            XCTAssertEqual(self.storage(host, "detailLoads"), "1")
            XCTAssertNil(host.state.errorMessage)
        }
    }

    func testForegroundViewRetryIsLocalBoundedAndKeepsServiceAfterReadFailure() async throws {
        let count = Count(), launches = Count()
        try await withDual(
            app: "App({onLaunch(){wx.setStorageSync('once',String(Number(wx.getStorageSync('once')||0)+1))}});",
            documentRead: { _ in
                count.increment()
                if count.value == 2 { throw MiniProgramAssetError.interrupted }
            },
            bridge: { _, method, _ in
                if ["login","requestPayment","updateUsageRecord","getPhoneNumberPrepare","closeSession"].contains(method) {
                    launches.increment()
                }
                return .init(ok: false, resultJSON: "{}")
            }
        ) { host in
            try await self.waitFor { host.state.webContentReady }
            let page = try XCTUnwrap(host.currentPage)
            host.notifyAppBackground()
            page.webViewWebContentProcessDidTerminate(page.webView)
            host.notifyAppForeground()
            try await self.waitFor { host.state.viewRecoveryPendingRetry }
            host.notifyAppForeground()
            XCTAssertNil(host.state.errorMessage)
            XCTAssertEqual(count.value, 2)
            host.retryVisiblePage()
            host.retryVisiblePage()
            try await self.waitFor { host.state.webContentReady }
            XCTAssertEqual(count.value, 3)
            XCTAssertEqual(self.storage(host, "once"), "1")
            XCTAssertEqual(launches.value, 0)
            let restored = try XCTUnwrap(host.currentPage)
            restored.webViewWebContentProcessDidTerminate(restored.webView)
            XCTAssertTrue(host.state.viewRecoveryPendingRetry, "never spin a renderer crash loop")
            XCTAssertEqual(count.value, 3)
            host.notifyAppForeground(when: .ended)
            XCTAssertEqual(host.state.errorMessage, MiniProgramAssetError.sessionEnded.localizedDescription)
        }
    }

    func testForegroundRapidReturnDropsSupersededViewAndEmitsOneShow() async throws {
        let count = Count()
        try await withDual(
            app: "App({onShow(){wx.setStorageSync('shows',String(Number(wx.getStorageSync('shows')||0)+1))}});",
            documentRead: { _ in
                count.increment()
                if count.value == 2 { try await Task.sleep(for: .milliseconds(230)) }
            }
        ) { host in
            try await self.waitFor { host.state.webContentReady && self.storage(host, "shows") == "1" }
            let original = try XCTUnwrap(host.currentPage)
            host.notifyAppBackground()
            original.webViewWebContentProcessDidTerminate(original.webView)
            host.notifyAppForeground()
            try await self.waitFor { count.value == 2 }
            host.notifyAppBackground()
            host.notifyAppForeground(when: .waiting)
            try await Task.sleep(for: .milliseconds(270))
            XCTAssertTrue(host.currentPage === original)
            XCTAssertEqual(self.storage(host, "shows"), "1")
            host.notifyAppForeground()
            try await self.waitFor { host.state.webContentReady || host.state.viewRecoveryPendingRetry }
            XCTAssertNil(host.state.errorMessage)
            XCTAssertTrue(host.state.webContentReady)
            XCTAssertEqual(host.currentPage?.webviewId, original.webviewId)
            XCTAssertEqual(self.storage(host, "shows"), "2")
            XCTAssertEqual(count.value, 3)
        }
    }

    func testForegroundServiceAndRealWorkerTimersResumeOnlyAfterMatchingShow() async throws {
        let worker = """
            define("workers/clock.js", function(require,module,exports) {
                let counter = 0;
                worker.onMessage(function(message) {
                    if (message.op === 'start') { worker.postMessage({state:'ready'}); return }
                    if (message.op === 'sleep') {
                        setTimeout(function(){ worker.postMessage({state:'tick',n:++counter}) }, 80)
                    }
                })
            })
            """
        try await withDual(
            app: """
                let shows=0, ticks=0, interval, timeout, running, worker;
                App({
                  onLaunch(){
                    worker=wx.createWorker("workers/clock.js");
                    worker.onMessage(r=>{
                      if(r.state==='ready')wx.setStorageSync('workerReady','yes');
                      else wx.setStorageSync('workerTick',r.n+'@'+shows)
                    });
                    worker.postMessage({op:'start'});
                  },
                  onShow(){
                    ++shows;
                    clearTimeout(timeout);
                    wx.setStorageSync('shows',String(shows));
                  },
                  onHide(){
                    worker.postMessage({op:'sleep'});
                    timeout=setTimeout(()=>wx.setStorageSync('cancelled','bad'),40);
                    setTimeout(()=>wx.setStorageSync('timeout',String(shows)),80);
                    running=0;
                    interval=setInterval(()=>{
                      wx.setStorageSync('repeat',String(++ticks)+'@'+shows);
                      if(++running===2)clearInterval(interval)
                    },40);
                    wx.setStorageSync('hidden',String(shows))
                  }
                });
                """, files: ["/workers.js": worker]
        ) { host in
            try await self.waitFor { host.state.webContentReady && self.storage(host, "workerReady") == "yes" }
            for n in 1...2 {
                host.notifyAppBackground()
                host.notifyAppBackground()
                try await self.waitFor { self.storage(host, "hidden") == String(n) }
                host.notifyAppForeground(when: .waiting)
                try await Task.sleep(for: .milliseconds(210))
                XCTAssertEqual(self.storage(host, "shows"), String(n))
                XCTAssertNil(self.storage(host, "cancelled"))
                XCTAssertEqual(self.storage(host, "workerTick"), n == 1 ? nil : "1@2")
                XCTAssertEqual(self.storage(host, "repeat"), n == 1 ? nil : "2@2")
                XCTAssertEqual(self.storage(host, "timeout"), n == 1 ? nil : "2")
                host.notifyAppForeground()
                host.notifyAppForeground()
                try await self.waitFor {
                    self.storage(host, "repeat") == "\(n * 2)@\(n + 1)"
                        && self.storage(host, "workerTick") == "\(n)@\(n + 1)"
                        && self.storage(host, "timeout") == String(n + 1)
                }
                XCTAssertNil(self.storage(host, "cancelled"))
                XCTAssertEqual(self.storage(host, "shows"), String(n + 1))
            }
        }
    }

    func testForegroundMemoryPressureCoalescesAndFlushesHideWritesWithoutDiscardingPage() async throws {
        try await withDual(app: """
            let warnings = 0, shows = 0;
            App({
              onLaunch() {
                wx.onMemoryWarning(e => wx.setStorageSync("pressure", (++warnings)+"@"+shows+":"+e.level));
              },
              onShow() { wx.setStorageSync("show", String(++shows)); },
              onHide() { wx.setStorageSync("saveOnHide", "retained"); }
            });
            """) { host in
            try await waitFor { host.state.webContentReady && self.storage(host, "show") == "1" }
            let original = try XCTUnwrap(host.currentPage)
            let session = try XCTUnwrap(host.state.session)
            let root = MiniProgramKVStore.defaultRootDirectory(
                accountUsername: session.launchInfo.storageAccount, appId: session.launchInfo.appId)
            host.handleMemoryWarning()
            try await waitFor { self.storage(host, "pressure") == "1@1:10" }
            host.notifyAppBackground()
            host.handleMemoryWarning()
            host.handleMemoryWarning()
            host.notifyAppForeground(when: .waiting)
            try await waitFor { MiniProgramKVStore(rootDirectory: root).get(key: "saveOnHide")?.data == "retained" }
            XCTAssertEqual(self.storage(host, "pressure"), "1@1:10")
            host.notifyAppForeground()
            host.notifyAppForeground()
            try await waitFor { self.storage(host, "pressure") == "2@2:10" }
            XCTAssertTrue(host.currentPage === original)
            XCTAssertTrue(original.isLoaded)
            XCTAssertNil(host.state.errorMessage)
        }
    }

    func testForegroundGameMemoryWarningWaitsForShowAndKeepsCanvas() async throws {
        let entry = """
            wx.createCanvas().getContext("2d").fillRect(0,0,1,1);
            let shows = 0;
            GameGlobal.warnings = [];
            wx.onShow(()=>++shows);
            wx.onMemoryWarning(e=>GameGlobal.warnings.push(shows+":"+e.level));
            """
        try await withDual(app: "", config: gamePlan(entry), files: ["/game.js": entry], phoneView: true) { host in
            try await waitFor { host.state.webContentReady }
            let original = try XCTUnwrap(host.currentPage)
            host.notifyAppBackground()
            host.handleMemoryWarning()
            host.handleMemoryWarning()
            host.notifyAppForeground(when: .retryable)
            let pending = try await original.webView.evaluateJavaScript("GameGlobal.warnings.length")
            XCTAssertEqual(pending as? Int, 0)
            host.notifyAppForeground()
            let received = try await original.webView.evaluateJavaScript("GameGlobal.warnings.join(',')")
            XCTAssertEqual(received as? String, "2:10")
            XCTAssertTrue(host.currentPage === original)
        }
    }

    func testForegroundInterruptingFirstDocumentWaitsForPackageWithoutColdRestart() async throws {
        let reads = Count(), plans = Count()
        try await withDual(
            app: """
                let launches=0, shows=0;
                App({
                  onLaunch(){wx.setStorageSync('launch',String(++launches))},
                  onShow(){wx.setStorageSync('shown',String(++shows))},
                  onHide(){wx.setStorageSync('unexpectedHide','yes')}
                });
                """,
            planRead: { _ in plans.increment() },
            documentRead: { path in
                guard path == "/first.js" else { return }
                reads.increment()
                if reads.value == 1 {
                    try await Task.sleep(for: .milliseconds(150))
                    throw CancellationError()
                }
            },
            duringLaunch: { host in
                try await self.waitFor { reads.value == 1 }
                host.notifySceneInactive()
                host.notifyAppBackground()
                host.notifyAppForeground(when: .waiting)
                try await Task.sleep(for: .milliseconds(250))
                host.notifyAppForeground(when: .retryable)
                XCTAssertNil(host.state.errorMessage, "\(host.state.diagnosticLogs)")
                XCTAssertFalse(host.state.webContentReady)
                XCTAssertEqual(reads.value, 1)
                XCTAssertNil(self.storage(host, "launch"))
                host.notifyAppForeground()
            }
        ) { host in
            try await waitFor { host.state.webContentReady && self.storage(host, "shown") == "1" }
            XCTAssertEqual(self.storage(host, "launch"), "1")
            XCTAssertNil(self.storage(host, "unexpectedHide"))
            XCTAssertEqual(plans.value, 1)
            XCTAssertEqual(reads.value, 2)
            XCTAssertNil(host.state.errorMessage)
        }
    }

    func testForegroundReclaimedUncommittedViewDiscardsLateReadBeforeLaunch() async throws {
        let reads = Count()
        try await withDual(
            app: "App({onLaunch(){wx.setStorageSync('launched','yes')}});",
            documentRead: { _ in
                reads.increment()
                if reads.value == 1 { try await Task.sleep(for: .milliseconds(160)) }
            },
            duringLaunch: { host in
                try await self.waitFor { reads.value == 1 }
                let page = try XCTUnwrap(host.currentPage)
                host.notifyAppBackground()
                page.webViewWebContentProcessDidTerminate(page.webView)
                try await Task.sleep(for: .milliseconds(190))
                XCTAssertNil(host.state.errorMessage)
                host.notifyAppForeground()
            }
        ) { host in
            try await waitFor { host.state.webContentReady && self.storage(host, "launched") == "yes" }
            XCTAssertEqual(host.currentPage?.webviewId, 1)
            XCTAssertEqual(host.state.pageDepth, 1)
            XCTAssertNil(host.state.errorMessage)
        }
    }

    func testForegroundAccountEndCancelsSuspendedBootstrapPermanently() async throws {
        let reads = Count()
        try await withDual(
            app: "App({onLaunch(){wx.setStorageSync('launched','yes')}});",
            documentRead: { _ in reads.increment() },
            duringLaunch: { host in
                host.notifySceneInactive()
                host.notifyAppBackground()
                try await Task.sleep(for: .milliseconds(75))
                host.notifyAppForeground(when: .waiting)
                XCTAssertNil(host.currentPage)
                host.notifyAppForeground(when: .ended)
                host.notifyAppForeground()
            }
        ) { host in
            XCTAssertNil(host.currentPage)
            XCTAssertEqual(host.state.errorMessage, MiniProgramAssetError.sessionEnded.localizedDescription)
            XCTAssertEqual(reads.value, 0)
            XCTAssertNil(self.storage(host, "launched"))
        }
    }

    func testForegroundTransientInactiveDoesNotEmitFalseHideOrShow() async throws {
        try await withDual(app: """
            let shows=0; App({
              onShow(){wx.setStorageSync("shown",String(++shows))},
              onHide(){wx.setStorageSync("hid","yes")}
            });
            """) { host in
            try await waitFor { host.state.webContentReady && self.storage(host,"shown") == "1" }
            let page = try XCTUnwrap(host.currentPage)
            host.notifySceneInactive()
            host.notifySceneInactive()
            let switched = await host.navigateTo(url: "/pages/detail/index")
            XCTAssertFalse(switched)
            host.notifyAppForeground()
            host.notifyAppForeground()
            try await Task.sleep(for: .milliseconds(120))
            XCTAssertTrue(host.currentPage === page)
            XCTAssertNil(self.storage(host,"hid"))
            XCTAssertEqual(self.storage(host,"shown"), "1")
            XCTAssertNil(host.state.errorMessage)
        }
    }

    func testForegroundViewLossAfterRouteCommitDoesNotPopBeforeFirstPaint() async throws {
        let reads = Count(), plans = Count()
        try await withDual(
            app: """
            let shows = 0, launches = 0; App({
              onLaunch(){wx.setStorageSync('launches',String(++launches))},
              onShow(){wx.setStorageSync('shows',String(++shows))}
            });
            """,
            detail: "setTimeout(()=>document.body.innerText='delayed first paint',350);",
            planRead: { path in if path.contains("detail") { plans.increment() } },
            documentRead: { path in if path == "/second.js" { reads.increment() } }
        ) { host in
            try await waitFor { host.state.webContentReady }
            let root = try XCTUnwrap(host.currentPage)
            let navigating = Task { await host.navigateTo(url: "/pages/detail/index?source=beforePaint") }
            try await waitFor { host.state.pageDepth == 2 && !host.state.webContentReady }
            let detail = try XCTUnwrap(host.currentPage)
            host.notifyAppBackground()
            detail.webViewWebContentProcessDidTerminate(detail.webView)
            host.notifyAppForeground(when: .waiting)
            try await Task.sleep(for: .milliseconds(280))
            XCTAssertTrue(host.currentPage === detail)
            XCTAssertEqual(reads.value, 1)
            XCTAssertNil(host.state.errorMessage)
            host.notifyAppForeground()
            let result = await navigating.value
            XCTAssertTrue(result, "\(host.state.diagnosticLogs)")
            try await waitFor { host.state.webContentReady && self.storage(host,"shows") == "2" }
            let shown = try XCTUnwrap(host.currentPage)
            XCTAssertFalse(shown === detail)
            XCTAssertEqual(shown.webviewId, detail.webviewId)
            XCTAssertEqual(shown.rawPath, detail.rawPath)
            XCTAssertEqual(reads.value, 2)
            XCTAssertEqual(plans.value, 1)
            XCTAssertEqual(self.storage(host,"launches"), "1")
            XCTAssertTrue(host.navigateBack())
            XCTAssertTrue(host.currentPage === root)
        }
    }

    func testForegroundDoesNotCommitStaleNavigationPreparedBeforeSuspension() async throws {
        let reads = Count()
        try await withDual(app: "App({})", documentRead: { path in
            if path == "/second.js" {
                reads.increment()
                if reads.value == 1 { try await Task.sleep(for: .milliseconds(240)) }
            }
        }) { host in
            try await waitFor { host.state.webContentReady }
            let root = try XCTUnwrap(host.currentPage)
            let first = Task { await host.navigateTo(url: "/pages/detail/index?source=obsolete") }
            try await waitFor { reads.value == 1 }
            host.notifyAppBackground()
            host.notifyAppForeground()
            let stale = await first.value
            XCTAssertFalse(stale)
            XCTAssertEqual(host.state.pageDepth, 1)
            XCTAssertTrue(host.currentPage === root)
            XCTAssertTrue(host.state.webContentReady)
            let next = await host.navigateTo(url: "/pages/detail/index?source=new")
            XCTAssertTrue(next, "\(host.state.diagnosticLogs)")
            XCTAssertEqual(reads.value, 2)
            XCTAssertEqual(host.currentPage?.rawPath, "pages/detail/index?source=new")
        }
    }

    func testForegroundSameChildReturnIsBoundToOnePresentationAndOneShow() async throws {
        try await withDual(app: """
            let shows=0; App({
              onShow(e){
                wx.setStorageSync('returned', ++shows+':'+e.scene+':'+(e.referrerInfo?.extraData?.value||'none'))
              }
            })
            """) { host in
            try await waitFor { host.state.webContentReady }
            let page = try XCTUnwrap(host.currentPage)
            @MainActor func open(_ event: String) async throws -> MiniProgramRuntimeState.ChildLaunchItem {
                _ = try await page.webView.evaluateJavaScript("""
                    WeixinJSBridge.invoke("\(event)",{appId:'wx0123456789abcdef'},()=>{});void 0;
                    """)
                try await self.waitFor { host.state.hostConsent != nil }
                let prompt = try XCTUnwrap(host.state.hostConsent)
                host.permissions.resolve(id: prompt.id, allowed: true)
                try await self.waitFor { host.state.childLaunch != nil || host.state.embeddedChildLaunch != nil }
                return try XCTUnwrap(host.state.childLaunch ?? host.state.embeddedChildLaunch)
            }
            let first = try await open("navigateToMiniProgram")
            host.notifyAppForeground()
            XCTAssertFalse(host.permissions.foreground)
            first.onReturnExtraData?(["value": "first"])
            first.onReturnExtraData?(["value": "duplicate"])
            host.state.childLaunch = nil
            host.notifyAppForeground()
            try await waitFor { self.storage(host, "returned") == "2:1038:first" }
            let second = try await open("openEmbeddedMiniProgram")
            first.onReturnExtraData?(["value": "stale"])
            second.onReturnExtraData?(["value": "second"])
            host.notifyAppBackground()
            host.state.embeddedChildLaunch = nil
            host.notifyAppForeground(when: .waiting)
            XCTAssertEqual(self.storage(host, "returned"), "2:1038:first")
            host.notifyAppForeground()
            host.notifyAppForeground()
            try await waitFor { self.storage(host, "returned") == "3:1038:second" }
            XCTAssertTrue(host.currentPage === page)
            XCTAssertNil(host.state.errorMessage)
        }
    }

    func testForegroundReclaimedBodyRestoresOnlyVerticalViewportAfterContent() async throws {
        let view = """
            document.documentElement.style.cssText="height:auto;overflow:auto";
            document.body.style.cssText="margin:0;height:4500px;overflow:visible";
            document.body.innerText="fixture with vertical content";
            """
        try await withDual(app: "App({});", view: view) { host in
            try await waitFor { host.state.webContentReady }
            let page = try XCTUnwrap(host.currentPage)
            let position = try await page.webView.evaluateJavaScript("window.scrollTo(0,520);window.scrollY")
            let before = try XCTUnwrap(position as? Double)
            XCTAssertGreaterThan(before, 0)
            host.notifyAppBackground()
            _ = try await page.webView.evaluateJavaScript("void 0")
            page.webViewWebContentProcessDidTerminate(page.webView)
            host.notifyAppForeground()
            try await waitFor { host.state.webContentReady }
            let recovered = try XCTUnwrap(host.currentPage)
            XCTAssertFalse(recovered === page)
            let after = try await recovered.webView.evaluateJavaScript("window.scrollY")
            XCTAssertEqual(try XCTUnwrap(after as? Double), before, accuracy: 1)
        }
    }

    func testForegroundRetainsLiveEmbeddedDocumentAndRequiresUserForTerminatedWebPage() async throws {
        final class OfflineWebView: WKWebView {
            var requests = [URLRequest]()
            override func load(_ request: URLRequest) -> WKNavigation? {
                requests.append(request)
                return super.loadHTMLString("<p>offline</p>", baseURL: nil)
            }
        }
        try await withDual(app: "App({});", businessFixture: "https://fixture.invalid") { host in
            try await waitFor { host.state.webContentReady }
            let page = try XCTUnwrap(host.currentPage)
            let src = "https://fixture.invalid/declared"
            let child = OfflineWebView()
            let bridge = MiniProgramEmbeddedWebViewHost.Coordinator(
                state: host.state, parentWebView: nil, dualCoordinator: host)
            defer { bridge.teardown() }
            bridge.webView = child
            bridge.loadedSrc = src
            host.state.embeddedWebView = .init(src: src, route: page.route, loading: false, progress: 1,
                                               canGoBack: true, htmlId: 7, hostWebviewId: page.webviewId)
            host.state.embeddedWebViewInstance = child
            host.dispatchEmbeddedWebViewEvent(kind: "load", detail: ["httpCode": 200, "src": src])
            host.notifyAppBackground()
            page.webViewWebContentProcessDidTerminate(page.webView)
            host.notifyAppForeground()
            try await waitFor { host.state.webContentReady && host.currentPage !== page }
            let restored = try XCTUnwrap(host.currentPage)
            _ = try await restored.webView.evaluateJavaScript("""
                WeixinJSBridge.invoke("insertHTMLWebView",{htmlId:9,src:"\(src)"},()=>{});void 0;
                """)
            try await waitFor { host.state.embeddedWebView?.htmlId == 9 }
            XCTAssertEqual(host.state.embeddedWebView?.finishedSuccessfully, true)
            XCTAssertEqual(host.state.embeddedWebView?.canGoBack, true)
            XCTAssertTrue(host.state.embeddedWebViewInstance === child)
            host.notifyAppBackground()
            bridge.webViewWebContentProcessDidTerminate(WKWebView())
            XCTAssertEqual(host.state.embeddedWebView?.processLost, false)
            bridge.webViewWebContentProcessDidTerminate(child)
            let lost = try XCTUnwrap(host.state.embeddedWebView)
            XCTAssertTrue(lost.processLost)
            XCTAssertFalse(host.retryEmbeddedPage(lost))
            host.notifyAppForeground()
            XCTAssertTrue(host.currentPage === restored)
            XCTAssertNil(host.state.errorMessage)
            XCTAssertFalse(child.isLoading)
            XCTAssertNil(child.url)
            host.state.embeddedWebView?.src = "https://undeclared.invalid/redirect"
            let blocked = try XCTUnwrap(host.state.embeddedWebView)
            XCTAssertFalse(host.retryEmbeddedPage(blocked), "An undeclared domain remains blocked on manual recovery")
            XCTAssertTrue(child.requests.isEmpty)
            host.state.embeddedWebView?.src = src
            XCTAssertTrue(host.retryEmbeddedPage(lost))
            XCTAssertFalse(host.retryEmbeddedPage(lost))
            XCTAssertEqual(child.requests.count, 1)
            XCTAssertEqual(child.requests.first?.url?.absoluteString, src)
            XCTAssertEqual(child.requests.first?.httpMethod, "GET")
            XCTAssertNil(child.requests.first?.httpBody)
        }
    }

    func testForegroundGameAndIsolatedWorkerPauseTimersAndRespectOnShowCancellation() async throws {
        let entry = """
            const c=wx.createCanvas().getContext("2d"); c.fillRect(0,0,3,3);
            const w=wx.createWorker("workers/job.js");
            w.onMessage(data=>wx.setStorageSync(data.kind,String(data.value)));
            w.postMessage({start:true});
            let cancel, shows=0;
            GameGlobal.assertions=[];
            wx.onHide(()=>{
              cancel=setTimeout(()=>GameGlobal.assertions.push("cancelled"),20);
              setTimeout((p)=>GameGlobal.assertions.push(p+"@"+shows),30,"once");
              const id=setInterval(()=>{GameGlobal.assertions.push("interval@"+shows);clearInterval(id)},80);
            });
            wx.onShow(()=>{++shows;clearTimeout(cancel);wx.setStorageSync("gameShows",String(shows))});
            """
        let worker = """
            let activated=0;
            worker.onMessage(()=>worker.postMessage({kind:"workerStarted",value:"ready"}));
            wx.onShow(()=>++activated);
            wx.onHide(()=>setTimeout(()=>worker.postMessage({kind:"workerReturned",value:activated}),40));
            """
        let config = gameDomains(entry, [domain("worker", "workers", "workers/", ["job.js":worker], entry: nil)])
        try await withDual(
            app: "", config: config, files: ["/game.js": entry, "/workers/job.js": worker], phoneView: true
        ) { host in
            try await waitFor { host.state.webContentReady && self.storage(host, "workerStarted") == "ready" }
            let page = try XCTUnwrap(host.currentPage)
            host.notifyAppBackground()
            host.notifyAppBackground()
            host.notifyAppForeground(when: .waiting)
            try await Task.sleep(for: .milliseconds(215))
            let during = try await page.webView.evaluateJavaScript("GameGlobal.assertions.length")
            XCTAssertEqual(during as? Int, 0)
            XCTAssertNil(self.storage(host, "workerReturned"))
            host.notifyAppForeground()
            host.notifyAppForeground()
            try await waitFor { self.storage(host,"workerReturned") == "1" }
            try await Task.sleep(for: .milliseconds(160))
            let actual = try await page.webView.evaluateJavaScript("GameGlobal.assertions.join(',')")
            XCTAssertEqual(actual as? String, "once@2,interval@2")
            XCTAssertEqual(self.storage(host, "gameShows"), "2")
            XCTAssertTrue(host.currentPage === page)
        }
    }

    func testForegroundSDKOptInExitStateIsOnlyConsumedByNextColdLaunch() async throws {
        let identity = UUID()
        let account = "offline_test_" + identity.uuidString
        let accountRoot = MiniProgramKVStore.accountRootDirectory(accountUsername: account)
        defer { try? FileManager.default.removeItem(at: accountRoot) }
        let root = MiniProgramKVStore.defaultRootDirectory(accountUsername: account, appId: "wx_unit")
        func saved() -> Bool {
            MiniProgramKVStore(rootDirectory: root, fileName: "global_storage.json")
                .get(key: "exitState:wx_unit::data") != nil
        }
        let home = "pages/index/index", detail = "pages/detail/index"
        let common = """
            var __wxAppCode__ = __wxAppCode__ || {};
            __wxAppCode__['\(home).json']={usingComponents:{}};
            __wxAppCode__['\(detail).json']={usingComponents:{}};
            var __LAZY_CODE_LOADING_CHUNK_MAP__={'\(home)':'chunk_1','\(detail)':'chunk_2'};
            """
        func template(_ route: String) -> String {
            """
            \(common)
            window.__wxAppCode__['\(route).wxml']=env=>({tag:'wx-page',attr:{},children:[
                {tag:'wx-view',attr:{},children:['fixture']}]});
            window.__wxAppCode__['\(route).wxss']=function(){};
            """
        }
        let counter = "function count(k){wx.setStorageSync(k,String(1+Number(wx.getStorageSync(k)||0)))}"
        let files = [
            "/common.app.js": common,
            "/appservice.app.js": counter + "; App({onLaunch(){count('starts')}});",
            "/chunk_1.appservice.js": """
                \(counter)
                __wxRoute='\(home)';__wxRouteBegin=true;
                Page({onLoad(){count('homes')}});
                """,
            "/chunk_2.appservice.js": """
                \(counter)
                __wxRoute='\(detail)';__wxRouteBegin=true;
                Page({
                  onLoad(q){wx.setStorageSync('recover',q.id+':'+(this.exitState?.draft||'none'));count('details')},
                  onSaveExitState(){count('saves');return {data:{draft:'sample'},expireTimeStamp:Date.now()+60000}}
                });
                """,
            "chunk_1.webview.js": "void 0;", "chunk_2.webview.js": "void 0;",
        ]
        let config: [String: Any] = ["isLazyLoad": true, "page": [
            home + ".html": ["window": [String: String]()],
            detail + ".html": ["window": ["restartStrategy":"homePageAndLatestPage"]],
        ]]
        @MainActor func start(_ run: @MainActor (Host) async throws -> Void) async throws {
            try await withDual(app: "", view: template(home), detail: template(detail), config: config, files: files,
                               phoneView: true, sharedFixture: identity, run: run)
        }
        try await start { host in
            try await waitFor { host.state.webContentReady || host.state.errorMessage != nil }
            _ = try XCTUnwrap(host.currentPage, "\(host.state.diagnosticLogs)")
            XCTAssertEqual(self.storage(host,"homes"), "1")
            let ok = await host.navigateTo(url: "/pages/detail/index?id=42")
            XCTAssertTrue(ok)
            try await waitFor { self.storage(host,"recover") == "42:none" }
            let original = host.currentPage
            host.notifyAppBackground()
            try await waitFor { self.storage(host,"saves") == "1" && saved() }
            host.notifyAppForeground()
            XCTAssertTrue(host.currentPage === original)
            XCTAssertEqual(self.storage(host,"starts"), "1")
            XCTAssertEqual(self.storage(host,"details"), "1")
            host.notifyAppBackground()
            try await waitFor { self.storage(host,"saves") == "2" }
            let raw = try XCTUnwrap(MiniProgramKVStore(rootDirectory: root, fileName: "global_storage.json")
                .get(key: "exitState:wx_unit::data")?.data)
            let record = try XCTUnwrap(JSONSerialization.jsonObject(with: Data(raw.utf8)) as? [String: Any])
            XCTAssertEqual(record["type"] as? String, "homePageAndLatestPage")
            XCTAssertEqual(record["extraData"] as? [String: String], ["draft":"sample"])
            XCTAssertEqual(record["path"] as? String, "/pages/detail/index?id=42")
        }
        try await start { host in
            try await waitFor { host.state.webContentReady && self.storage(host,"details") == "2" }
            XCTAssertEqual(self.storage(host,"recover"), "42:sample")
            XCTAssertEqual(self.storage(host,"starts"), "2")
            XCTAssertEqual(self.storage(host,"details"), "2")
            XCTAssertEqual(host.state.pageDepth, 2)
            XCTAssertEqual(host.currentPage?.route, "pages/detail/index")
        }
        XCTAssertFalse(saved())
        try await start { host in
            try await waitFor { host.state.webContentReady && self.storage(host,"starts") == "3" }
            XCTAssertEqual(host.state.pageDepth, 1)
            XCTAssertEqual(self.storage(host,"details"), "2")
        }
    }

    func testForegroundLatestPageHonorsExpiryCurrentPolicyAndExplicitLinks() async throws {
        let identity = UUID()
        let account = "offline_test_" + identity.uuidString
        let accountRoot = MiniProgramKVStore.accountRootDirectory(accountUsername: account)
        defer { try? FileManager.default.removeItem(at: accountRoot) }
        let root = MiniProgramKVStore.defaultRootDirectory(accountUsername: account, appId: "wx_unit")
        let home = "pages/index/index", detail = "pages/detail/index"
        let key = "exitState:wx_unit::data"
        func disk() -> MiniProgramKVStore { .init(rootDirectory: root, fileName: "global_storage.json") }
        for scenario in ["expired", "changed", "notDeclared", "link", "oldVersion", "valid"] {
            let timestamp = Date.now.timeIntervalSince1970
            let record: [String: Any] = [
                "type": "latestPage", "path": "/" + detail + "?id=7",
                "_ltAppVersion": scenario == "oldVersion" ? 2 : 1,
                "expireTimeStamp": (timestamp + (scenario == "expired" ? -60 : 60)) * 1000,
            ]
            let store = disk()
            XCTAssertTrue(store.set(key: "exitState:wx_unit:~",
                                    data: Self.json(["expireUnixTimestamp": Int(timestamp) + 600]), dataType: "String"))
            XCTAssertTrue(store.set(key: key, data: Self.json(record), dataType: "String"))
            store.flushSync()
            let strategy = scenario == "changed" ? "homePageAndLatestPage" : "latestPage"
            let window = scenario == "notDeclared" ? [:] : ["restartStrategy": strategy]
            let config: [String: Any] = ["global": ["window": window]]
            let reads = Count()
            try await withDual(
                app: "App({});", config: config,
                planRead: { if $0.contains("detail") { reads.increment() } },
                sharedFixture: identity, explicitPage: scenario == "link" ? home + "?explicit=yes" : nil
            ) { host in
                try await waitFor { host.state.webContentReady && disk().get(key: key) == nil }
                if scenario == "valid" {
                    try await waitFor { host.currentPage?.route == detail && host.state.webContentReady }
                    XCTAssertEqual(reads.value, 1)
                } else {
                    try await Task.sleep(for: .milliseconds(150))
                    XCTAssertEqual(host.currentPage?.route, home, scenario)
                    XCTAssertEqual(reads.value, 0, scenario)
                }
                XCTAssertEqual(host.state.pageDepth, 1)
                XCTAssertNil(host.state.errorMessage)
            }
        }
    }

    func testForegroundUnpaintedReplacementCanRetryWithoutStartingServiceAgain() async throws {
        let reads = Count()
        try await withDual(
            app: "App({onLaunch(){wx.setStorageSync('count',String(Number(wx.getStorageSync('count')||0)+1))}})",
            view: "void 0;",
            documentRead: { _ in reads.increment() }
        ) { host in
            let first = try XCTUnwrap(host.currentPage)
            _ = try await first.webView.evaluateJavaScript("document.body.innerText='first'")
            try await waitFor { host.state.webContentReady }
            host.notifyAppBackground()
            first.webViewWebContentProcessDidTerminate(first.webView)
            host.notifyAppForeground()
            for _ in 0..<175 {
                if host.state.viewRecoveryPendingRetry || host.state.errorMessage != nil { break }
                try await Task.sleep(for: .milliseconds(100))
            }
            XCTAssertTrue(host.state.viewRecoveryPendingRetry, "\(host.state.diagnosticLogs)")
            XCTAssertFalse(host.state.webContentReady)
            XCTAssertNil(host.state.errorMessage)
            XCTAssertEqual(reads.value, 2)
            host.retryVisiblePage()
            try await waitFor { host.currentPage?.isLoaded == true && reads.value == 3 }
            let retried = try XCTUnwrap(host.currentPage)
            _ = try await retried.webView.evaluateJavaScript("document.body.innerText='second'")
            try await waitFor { host.state.webContentReady }
            XCTAssertEqual(retried.webviewId, first.webviewId)
            XCTAssertEqual(self.storage(host,"count"), "1")
            XCTAssertNil(host.state.errorMessage)
        }
    }

    func testForegroundVerifiedSessionExpiryDuringViewRecoveryStopsLocalRetries() async throws {
        let reads = Count()
        try await withDual(app: "App({});", documentRead: { _ in
            reads.increment()
            if reads.value >= 2 { throw MiniProgramAssetError.sessionEnded }
        }) { host in
            try await waitFor { host.state.webContentReady }
            let first = try XCTUnwrap(host.currentPage)
            host.notifyAppBackground()
            first.webViewWebContentProcessDidTerminate(first.webView)
            host.notifyAppForeground()
            try await waitFor { host.state.errorMessage != nil }
            XCTAssertEqual(host.state.errorMessage, MiniProgramAssetError.sessionEnded.localizedDescription)
            XCTAssertFalse(host.state.viewRecoveryPendingRetry)
            host.notifyAppForeground()
            host.retryVisiblePage()
            XCTAssertNil(host.currentPage)
            XCTAssertEqual(reads.value, 2)
        }
    }

    func testForegroundLostGameContextRequiresExplicitRelaunch() async throws {
        let entry = "wx.createCanvas().getContext('2d').fillRect(0,0,2,2)"
        let calls = Count()
        try await withDual(
            app: "", config: gamePlan(entry), files: ["/game.js":entry], phoneView: true,
            bridge: { _, _, _ in calls.increment();return .init(ok:false,resultJSON:"{}") }
        ) { host in
            try await waitFor { host.state.webContentReady }
            let page = try XCTUnwrap(host.currentPage)
            host.notifyAppBackground()
            let before = calls.value
            page.webViewWebContentProcessDidTerminate(page.webView)
            XCTAssertNil(host.state.errorMessage)
            host.notifyAppForeground(when: .waiting)
            XCTAssertNil(host.state.errorMessage)
            host.notifyAppForeground()
            XCTAssertNil(host.state.errorMessage)
            XCTAssertNil(host.currentPage)
            let id = try XCTUnwrap(host.state.gameReentryID)
            XCTAssertNil(host.replacementGame(for: id, readiness: { _ in .waiting }))
            XCTAssertNil(host.replacementGame(for: id, readiness: { _ in .retryable }))
            XCTAssertNil(host.replacementGame(for: UUID(), readiness: { _ in .ready }))
            XCTAssertEqual(calls.value, before)
            host.notifyAppForeground(when: .ended)
            XCTAssertNil(host.state.gameReentryID)
            XCTAssertNil(host.replacementGame(for: id, readiness: { _ in .ready }))
            XCTAssertEqual(host.state.errorMessage, MiniProgramAssetError.sessionEnded.localizedDescription)
        }
    }

    func testForegroundCanCreateFreshWorkerInsideOnShowAfterReturn() async throws {
        let worker = """
        define("workers/show.js",function(require,module,exports){
          worker.onMessage(message=>worker.postMessage({value:message.value+1}))
        })
        """
        try await withDual(
            app: """
            let events=0;
            App({
              onShow(){
                if(++events!==2)return;
                const w=wx.createWorker("workers/show.js");
                w.onMessage(data=>{wx.setStorageSync('afterShow',String(data.value));w.terminate()});
                w.postMessage({value:41})
              },
              onHide(){wx.setStorageSync("onHideRan","yes")}
            })
            """, files: ["/workers.js": worker]
        ) { host in
            try await waitFor { host.state.webContentReady }
            host.notifyAppBackground()
            try await waitFor { self.storage(host, "onHideRan") == "yes" }
            host.notifyAppForeground(when: .waiting)
            XCTAssertNil(self.storage(host, "afterShow"))
            host.notifyAppForeground()
            try await waitFor { self.storage(host, "afterShow") == "42" }
        }
    }

    func testColdExitStateLegacyPageIsAvailableOnLoadAndIsNotReplayed() async throws {
        let id = UUID(), home = "pages/index/index", detail = "pages/detail/index"
        let account = "offline_test_" + id.uuidString
        let root = MiniProgramKVStore.accountRootDirectory(accountUsername: account)
        defer { try? FileManager.default.removeItem(at: root) }
        let data = MiniProgramKVStore.defaultRootDirectory(accountUsername: account, appId: "wx_unit")
        let config: [String: Any] = ["page": [detail+".html": ["window":["restartStrategy":"homePageAndLatestPage"]]]]
        let script = """
            function count(key){wx.setStorageSync(key,String(Number(wx.getStorageSync(key)||0)+1))}
            App({onLaunch(){count('launches')}});
            __wxRoute='pages/index/index';__wxRouteBegin=true;
            Page({onLoad(){count('homes')}});
            __wxRoute='pages/detail/index';__wxRouteBegin=true;
            Page({
              onLoad(q){
                const v=this.exitState;
                wx.setStorageSync('exitResult',[q.id,v?.text||'fresh',v?.list?.[1]??'-',this.route].join('|'));
                count('loads')
              },
              onSaveExitState(){return {data:{text:'本地草稿',list:[1,2]}, expireTimeStamp:Date.now()+60000}}
            });
            """
        @MainActor func start(_ body: @MainActor (Host) async throws -> Void) async throws {
            try await withDual(app:script,config:config,phoneView:true,sharedFixture:id,run:body)
        }
        try await start { host in
            try await waitFor { host.state.webContentReady }
            let navigated = await host.navigateTo(url: "/"+detail+"?id=42")
            XCTAssertTrue(navigated, "\(host.state.diagnosticLogs)")
            try await waitFor { self.storage(host,"loads") == "1" }
            XCTAssertEqual(self.storage(host,"exitResult"),"42|fresh|-|"+detail)
            let page = try XCTUnwrap(host.currentPage)
            host.notifyAppBackground()
            page.webViewWebContentProcessDidTerminate(page.webView)
            try await waitFor {
                MiniProgramKVStore(rootDirectory:data,fileName:"global_storage.json").get(key:"exitState:wx_unit::data") != nil
            }
            let snapshot = MiniProgramKVStore(rootDirectory:data,fileName:"global_storage.json")
            let value = try XCTUnwrap(snapshot.get(key:"exitState:wx_unit::data")?.data)
            let record = try XCTUnwrap(JSONSerialization.jsonObject(with:Data(value.utf8)) as? [String:Any])
            XCTAssertEqual(record["_ltAppVersion"] as? UInt32, host.session.metadata.appVersion)
            XCTAssertTrue(page.documentLost)
        }
        try await start { host in
            try await waitFor { host.state.webContentReady && self.storage(host,"loads") == "2" }
            XCTAssertEqual(host.state.pageDepth,2)
            XCTAssertEqual(self.storage(host,"exitResult"),"42|本地草稿|2|"+detail)
            XCTAssertEqual(self.storage(host,"launches"),"2")
            XCTAssertEqual(self.storage(host,"homes"),"2")
        }
        try await start { host in
            try await waitFor { host.state.webContentReady && self.storage(host,"homes") == "3" }
            XCTAssertEqual(host.currentPage?.route, home)
            XCTAssertEqual(self.storage(host,"loads"),"2")
        }
    }

    func testColdCheckpointRequiresCurrentPageAndDoesNotResurrectClearedStorage() throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: root) }
        let store = MiniProgramKVStore(rootDirectory: root)
        let key = "exitState:wx_unit::data"
        func ticket(_ strategy: String? = "latestPage") -> MiniProgramExitState.Checkpoint {
            .init(appId: "wx_unit", version: 1, page: 5, route: "p/detail", strategy: strategy, storage: store)
        }
        func payload(_ path:String, owner:String = "wx_unit", seconds:Double = 30) -> String {
            let state: [String:Any] = ["type":"latestPage","path":path,
                                       "expireTimeStamp":Date.now.addingTimeInterval(seconds).timeIntervalSince1970*1000,
                                       "extraData":["level":2]]
            let args: [String:Any] = ["appId":owner,"data":state]
            return Self.json(["data":["callbackId":9, "name":"saveExitState","args":args] as [String:Any]])
        }
        let event = "custom_event_invokeWebviewMethod", path = "/p/detail?id=42"
        let action = ticket()
        XCTAssertNil(action.capture(event:event,body:payload(path),targets:"[6]"))
        XCTAssertNil(action.capture(event:event,body:payload(path,owner:"foreign"),targets:"[5]"))
        _ = action.capture(event:event,body:payload("/p/else"),targets:"[5]")
        XCTAssertNil(store.get(key:key))
        XCTAssertNotNil(action.capture(event:event,body:payload(path),targets:"[5]"))
        let record = try XCTUnwrap(store.get(key:key)?.data)
        _ = action.capture(event:event,body:payload("/p/detail?id=55"),targets:"[5]")
        XCTAssertEqual(store.get(key:key)?.data,record)
        _ = ticket().capture(event:event,body:payload(path,seconds:-30),targets:"[5]")
        XCTAssertNil(store.get(key:key))
        let old = ticket()
        old.cancel()
        XCTAssertTrue(store.clearAll())
        _ = old.capture(event:event,body:payload(path),targets:"[5]")
        XCTAssertNil(store.get(key:key))
        _ = ticket().capture(event:event,body:payload(path),targets:"[5]")
        ticket(nil).discardObsoleteRecord()
        XCTAssertNil(store.get(key:key))
    }

    func testColdGameHideCommitsOnlyLocalWritesBeforeColdBoot() async throws {
        let identity = UUID()
        let account = "offline_test_" + identity.uuidString
        let root = MiniProgramKVStore.accountRootDirectory(accountUsername: account)
        defer { try? FileManager.default.removeItem(at:root) }
        let gameData = MiniProgramKVStore.defaultRootDirectory(accountUsername:account,appId:"wx_unit")
        let entry = """
            wx.createCanvas().getContext('2d').fillRect(0,0,1,1);
            GameGlobal.fresh=wx.getStorageSync("draft");
            const launches=Number(wx.getStorageSync("launches")||0)+1;
            wx.setStorageSync("launches",launches);
            wx.setStorageSync("temporary","unsaved");
            wx.onHide(()=>{
              wx.setStorageSync("draft",{score:launches+40,name:"local"});
              wx.removeStorageSync("temporary");
              wx.setStorage({key:"asyncSave",data:true});
              wx.setStorageSync("marker","done")
            });
            """
        @MainActor func boot(_ body:@MainActor (Host) async throws -> Void) async throws {
            try await withDual(app:"",config:gamePlan(entry),files:["/game.js":entry],phoneView:true,
                               sharedFixture:identity,run:body)
        }
        try await boot { host in
            try await waitFor { host.state.webContentReady || host.state.errorMessage != nil }
            let page = try XCTUnwrap(host.currentPage, "\(host.state.diagnosticLogs)")
            XCTAssertEqual(self.storage(host,"launches"),"1")
            host.notifyAppBackground()
            host.notifyAppBackground()
            try await waitFor { MiniProgramKVStore(rootDirectory: gameData).get(key: "marker")?.data == "done" }
            XCTAssertEqual(self.storage(host,"asyncSave"),"true")
            XCTAssertNil(self.storage(host,"temporary"))
            XCTAssertFalse(page.gameStorageReply?(#"[{"method":"clearStorage"}]"#) == true)
            page.webViewWebContentProcessDidTerminate(page.webView)
        }
        try await boot { host in
            try await waitFor { host.state.webContentReady || host.state.errorMessage != nil }
            let page = try XCTUnwrap(host.currentPage, "\(host.state.diagnosticLogs)")
            let value = try await page.webView.evaluateJavaScript("GameGlobal.fresh.score+':'+GameGlobal.fresh.name")
            XCTAssertEqual(value as? String, "41:local")
            XCTAssertEqual(self.storage(host,"launches"),"2")
        }
    }

    func testColdGameStorageBatchIsAtomicOrderedAndNeverCrossesBuckets() throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at:root) }
        let store = MiniProgramKVStore(rootDirectory:root)
        XCTAssertTrue(store.set(key:"previous",data:"keep",dataType:"String"))
        XCTAssertTrue(store.set(storageId:1,key:"other",data:"protected",dataType:"String"))
        func wire(_ rows: [[String:String]]) throws -> String {
            String(decoding: try JSONEncoder().encode(rows), as: UTF8.self)
        }
        let clear = ["method":"clearStorage"]
        let write = ["method":"setStorage","key":"k","dataType":"Number","data":"4"]
        let remove = ["method":"removeStorage","key":"k"]
        for bad in [
            ["method":"clearStorage","storageId":"1"], ["method":"login"],
            ["method":"setStorage","key":"k","dataType":"Object","data":"{"],
            ["method":"setStorage","key":"k","dataType":"Number","data":"NaN"]
        ] {
            XCTAssertFalse(MiniGameStorage.apply(try wire([clear,bad]),to:store,duringHide:true))
            XCTAssertEqual(store.get(key:"previous")?.data,"keep")
        }
        XCTAssertFalse(MiniGameStorage.apply(try wire([clear,write]),to:store,duringHide:false))
        XCTAssertFalse(MiniGameStorage.apply(try wire(Array(repeating:clear,count:257)),to:store,duringHide:true))
        XCTAssertTrue(MiniGameStorage.apply(try wire([write,remove,clear,write]),to:store,duringHide:true))
        XCTAssertEqual(store.get(key:"k")?.data,"4")
        XCTAssertNil(store.get(key:"previous"))
        XCTAssertEqual(store.get(storageId:1,key:"other")?.data,"protected")
    }

    func testColdGameManualReentryUsesOneVerifiedPackageAndNoStaleLaunchData() async throws {
        let entry = """
            const launch=wx.getLaunchOptionsSync();
            wx.setStorageSync("entries",Number(wx.getStorageSync("entries")||0)+1);
            GameGlobal.incoming=launch.query.case||"empty";
            GameGlobal.hasRef=!!launch.referrerInfo||!!launch.shareTicket;
            wx.createCanvas().getContext("2d").fillRect(0,0,2,2);
            wx.onHide(()=>wx.setStorageSync("result",{score:63}));
            """
        var config = gamePlan(entry)
        config["appLaunchInfo"] = ["query":["case":"original"],"shareTicket":"fixture",
                                   "referrerInfo":["extraData":["case":"once"]],"scene":1037] as [String:Any]
        let calls = Count()
        try await withDual(
            app:"",config:config,files:["/game.js":entry],phoneView:true,
            bridge:{ _,_,_ in calls.increment();return .init(ok:false,resultJSON:"{}") }
        ) { host in
            try await waitFor { host.state.webContentReady }
            let page = try XCTUnwrap(host.currentPage)
            let incoming = try await page.webView.evaluateJavaScript("GameGlobal.incoming")
            XCTAssertEqual(incoming as? String,"original")
            host.notifyAppBackground()
            try await waitFor { self.storage(host,"result") != nil }
            let before = calls.value
            page.webViewWebContentProcessDidTerminate(page.webView)
            let token = try XCTUnwrap(host.state.gameReentryID)
            host.notifyAppForeground()
            host.notifyAppForeground()
            XCTAssertEqual(self.storage(host,"entries"),"1")
            let replacement = try XCTUnwrap(host.replacementGame(for: token, readiness: { _ in .ready }))
            defer { replacement.teardown() }
            XCTAssertFalse(host.state === replacement.state)
            XCTAssertEqual(replacement.session.sessionId,host.session.sessionId)
            XCTAssertNil(host.replacementGame(for:token,readiness:{ _ in .ready }))
            await replacement.launch()
            try await waitFor { replacement.state.webContentReady || replacement.state.errorMessage != nil }
            let newPage = try XCTUnwrap(replacement.currentPage, "\(replacement.state.diagnosticLogs)")
            let proof = try await newPage.webView.evaluateJavaScript("""
                [GameGlobal.incoming,GameGlobal.hasRef,wx.getStorageSync('result').score,wx.getStorageSync('entries')].join('|')
                """)
            XCTAssertEqual(proof as? String,"empty|false|63|2")
            XCTAssertFalse(page === newPage)
            XCTAssertNil(page.gameStorageReply)
            page.webViewWebContentProcessDidTerminate(page.webView)
            XCTAssertTrue(replacement.currentPage === newPage)
            XCTAssertEqual(calls.value,before)
        }
    }

    func testColdGameReentryRejectsChangedPackageBeforeSecondEntryRuns() async throws {
        for sameSize in [false, true] {
            let entry = "wx.createCanvas().getContext('2d').fillRect(0,0,2,2)"
            let original = Self.json(gamePlan(entry))
            let changed = Self.json(gamePlan(entry+";wx.setStorageSync('unexpected',true)"))
            let calls = Count()
            let substitute = entry.replacingOccurrences(of: "2,2", with: "3,3")
            let secondManifest = sameSize ? original : changed
            let session = makeSession(), state = MiniProgramRuntimeState(launch: session.launchInfo)
            state.session = session
            let root = MiniProgramKVStore.accountRootDirectory(accountUsername:session.launchInfo.accountUsername)
            let host = Host(session:session,state:state,assetLoader:{ _,path in
                if path == "/__dual__/wx_config.json" {
                    calls.increment()
                    return .init(mime:"application/json",bodyBase64:Data((calls.value==1 ? original : secondManifest).utf8).base64EncodedString())
                }
                if path == "/game.js" {
                    let code = calls.value == 1 ? entry : substitute
                    return .init(mime:"application/javascript",bodyBase64:Data(code.utf8).base64EncodedString())
                }
                return nil
            },bridgeHandler:{ _,_,_ in .init(ok:false,resultJSON:"{}") },onClose:{},onApplyUpdate:{})
            defer { host.teardown();try? FileManager.default.removeItem(at:root) }
            await host.launch()
            try await waitFor { host.state.webContentReady }
            let page = try XCTUnwrap(host.currentPage)
            page.webViewWebContentProcessDidTerminate(page.webView)
            let token = try XCTUnwrap(host.state.gameReentryID)
            let next = try XCTUnwrap(host.replacementGame(for:token,readiness:{ _ in .ready }))
            defer { next.teardown() }
            await next.launch()
            XCTAssertTrue(next.state.errorMessage?.contains(sameSize ? "脚本已变化" : "版本已变化") == true)
            XCTAssertNil(next.currentPage)
            XCTAssertNil(self.storage(next,"unexpected"))
        }
    }

    func testColdGameWebGLRecoveryKeepsContextUntilNewScreenPaint() async throws {
        let entry = """
            const canvas=wx.createCanvas(), gl=canvas.getContext("webgl",{preserveDrawingBuffer:true});
            const ext=gl.getExtension("WEBGL_lose_context");
            GameGlobal.fixture=!!ext;
            GameGlobal.lose=()=>ext.loseContext();
            GameGlobal.restore=()=>ext.restoreContext();
            GameGlobal.marks=[];
            canvas.addEventListener("webglcontextlost",e=>{
              if(e.isTrusted)GameGlobal.marks.push(e.defaultPrevented?"lost":"unhandled")
            });
            canvas.addEventListener("webglcontextrestored",()=>{
              GameGlobal.marks.push("restored");
              gl.clear(gl.DEPTH_BUFFER_BIT);
              wx.createOffscreenCanvas().getContext("2d").fillRect(0,0,2,2)
            });
            let paints=0;
            GameGlobal.paint=()=>{
              gl.clearColor(0,1,0,1);gl.clear(gl.COLOR_BUFFER_BIT);
              const p=new Uint8Array(4);gl.readPixels(0,0,1,1,gl.RGBA,gl.UNSIGNED_BYTE,p);
              return (++paints)+"|"+p.join(",")+"|"+GameGlobal.marks.join(",")
            };
            GameGlobal.paint()
            """
        try await withDual(app:"",config:gamePlan(entry),files:["/game.js":entry],phoneView:true) { host in
            try await self.waitFor { host.state.webContentReady }
            let page = try XCTUnwrap(host.currentPage)
            let web = page.webView
            let fake = try await web.evaluateJavaScript("""
                GameGlobal.canvas.dispatchEvent(new Event("webglcontextlost",{cancelable:true}));
                webkit.messageHandlers.invokeHandler.postMessage({event:"ltGameSurfaceChanged",paramsString:"{}",callbackId:0});
                globalThis.__ltGameProbe().losses
                """)
            XCTAssertEqual(fake as? Int, 0)
            let supported = try await web.evaluateJavaScript("GameGlobal.fixture")
            guard supported as? Bool == true else { throw XCTSkip("WebKit lacks WEBGL_lose_context") }
            XCTAssertTrue(host.state.webContentReady)
            _ = try await web.evaluateJavaScript("GameGlobal.lose();void 0")
            try await self.waitFor { host.state.gameSurfacePaused }
            XCTAssertFalse(host.state.webContentReady)
            let lost = try await web.evaluateJavaScript("GameGlobal.marks.join(',')")
            XCTAssertEqual(lost as? String, "lost")
            _ = try await web.evaluateJavaScript("GameGlobal.restore();void 0")
            for _ in 0..<100 {
                let marks = try await web.evaluateJavaScript("GameGlobal.marks.join(',')")
                if marks as? String == "lost,restored" { break }
                try await Task.sleep(for: .milliseconds(25))
            }
            let pending = try await web.evaluateJavaScript("__ltGameProbe()")
            XCTAssertEqual((pending as? [String:Int])?["lost"], 0)
            XCTAssertTrue(try XCTUnwrap(MiniGameRuntime.FrameProbe(pending)).needsRedraw)
            XCTAssertTrue(host.state.gameSurfacePaused)
            let result = try await web.evaluateJavaScript("GameGlobal.paint()")
            XCTAssertEqual(result as? String, "2|0,255,0,255|lost,restored")
            try await self.waitFor { host.state.webContentReady }
            XCTAssertTrue(page === host.currentPage)
            XCTAssertNil(host.state.gameReentryID)
            XCTAssertFalse(host.state.gameSurfacePaused)
        }
    }

    /// Only an isolated macOS XCTest child writes these two private fixtures.
    /// End it after independent disk reads succeed, while both coordinators
    /// are still alive. No teardown, session close or test-side flush.
    func testColdProcessRelaunchUsesCommittedStateWithoutTeardown() async throws {
        let variable = "LITETALK_XCTEST_COLD_WRITER"
        let env = ProcessInfo.processInfo.environment
        let ids = env[variable]?.split(separator: ":").compactMap { UUID(uuidString: String($0)) }
        let writer = ids != nil
        let pageID = ids?.first ?? UUID(), gameID = ids?.last ?? UUID()
        let detail = "pages/detail/index"
        let config: [String: Any] = ["page": [detail + ".html": ["window": ["restartStrategy":"latestPage"]]]]
        let script = """
            App({});
            __wxRoute='pages/index/index';__wxRouteBegin=true;Page({});
            __wxRoute='pages/detail/index';__wxRouteBegin=true;
            Page({
              onLoad(q){wx.setStorageSync('draft',q.id+'|'+(this.exitState?.text||'empty'))},
              onSaveExitState(){return {data:{text:'survived'}}}
            });
            """
        let game = """
            GameGlobal.saved=wx.getStorageSync("score");
            wx.onHide(()=>wx.setStorageSync("score",71));
            wx.createCanvas().getContext("2d").fillRect(0,0,1,1)
            """
        @MainActor func pageBoot(_ run: @MainActor (Host) async throws -> Void) async throws {
            try await withDual(app: script, config: config, phoneView: true, sharedFixture: pageID, run: run)
        }
        @MainActor func gameBoot(_ run: @MainActor (Host) async throws -> Void) async throws {
            try await withDual(app: "", config: gamePlan(game), files: ["/game.js": game],
                               phoneView: true, sharedFixture: gameID, run: run)
        }
        if writer {
            guard ids?.count == 2, pageID != gameID, env[variable + "_OWNER"] == String(getppid())
            else { return XCTFail("Unbound fixture process") }
            try await pageBoot { page in
                try await waitFor { page.state.webContentReady }
                let opened = await page.navigateTo(url: "/" + detail + "?id=8")
                XCTAssertTrue(opened)
                try await waitFor { self.storage(page,"draft") == "8|empty" }
                try await gameBoot { gameHost in
                    try await waitFor { gameHost.state.webContentReady }
                    page.notifyAppBackground()
                    gameHost.notifyAppBackground()
                    try await Task.sleep(for: .seconds(25))
                    XCTFail("Parent never observed the checkpoint")
                }
            }
            return
        }
        let bundle = Bundle(for: Self.self).bundleURL
        let child = Process()
        child.executableURL = URL(fileURLWithPath: "/usr/bin/xcrun")
        child.arguments = ["xctest", "-XCTest",
            "ChatCoreTests.MiniProgramIntegrationTests/testColdProcessRelaunchUsesCommittedStateWithoutTeardown",
            bundle.path]
        var settings = env.filter { !$0.key.hasPrefix("XCTest") }
        settings[variable] = pageID.uuidString + ":" + gameID.uuidString
        settings[variable + "_OWNER"] = String(getpid())
        child.environment = settings
        child.standardOutput = FileHandle.nullDevice
        let pageAccount = "offline_test_" + pageID.uuidString, gameAccount = "offline_test_" + gameID.uuidString
        defer {
            if child.isRunning { child.terminate() }
            for account in [pageAccount, gameAccount] {
                try? FileManager.default.removeItem(at: MiniProgramKVStore.accountRootDirectory(accountUsername: account))
            }
        }
        try child.run()
        let pageStore = MiniProgramKVStore.defaultRootDirectory(accountUsername: pageAccount, appId: "wx_unit")
        let gameStore = MiniProgramKVStore.defaultRootDirectory(accountUsername: gameAccount, appId: "wx_unit")
        func committed() -> Bool {
            MiniProgramKVStore(rootDirectory: pageStore, fileName: "global_storage.json")
                .get(key:"exitState:wx_unit::data")?.data.contains("survived") == true &&
            MiniProgramKVStore(rootDirectory: gameStore).get(key: "score")?.data == "71"
        }
        for _ in 0..<300 {
            if !child.isRunning || committed() { break }
            try await Task.sleep(for: .milliseconds(50))
        }
        guard child.isRunning, committed() else { return XCTFail("Writer did not commit both fixtures") }
        child.terminate()
        try await waitFor { !child.isRunning }
        guard !child.isRunning, child.terminationReason == .uncaughtSignal else { return XCTFail("Writer still active") }
        try await pageBoot { fresh in
            try await waitFor { self.storage(fresh, "draft") == "8|survived" }
            XCTAssertEqual(fresh.currentPage?.route, detail)
            XCTAssertEqual(fresh.state.pageDepth, 1)
        }
        try await gameBoot { fresh in
            try await waitFor { fresh.state.webContentReady }
            let page = try XCTUnwrap(fresh.currentPage)
            let value = try await page.webView.evaluateJavaScript("GameGlobal.saved")
            XCTAssertEqual(value as? Int, 71)
        }
    }

    func testColdResumeHintRequiresPriorProcessAccountAndReleaseAndDoesNotReplayLinks() throws {
        var session = makeSession()
        let app = "wx00000000000000fa"
        let owner = try XCTUnwrap(session.launchInfo.accountUsername)
        let root = MiniProgramKVStore.accountRootDirectory(accountUsername: owner)
        defer { try? FileManager.default.removeItem(at: root) }
        session.sessionId = UUID().uuidString
        session.launchInfo.appId = app
        session.metadata.appId = app
        let now = Date(timeIntervalSince1970: 1_800_000_000)
        let item = MiniProgramUsageItem(username:"fixture@app", appId:app, updateTime:1, versionType:0,
                                        appVersion:session.metadata.appVersion, isStar:false)
        typealias Hint = MiniProgramResumeHint
        XCTAssertNotNil(Hint.remember(session, now: now))
        XCTAssertNil(Hint.pending(account: owner, now: now))
        let old = try XCTUnwrap(Hint.remember(session, now: now, processID: UUID()))
        let hint = try XCTUnwrap(Hint.pending(account: owner, now: now))
        XCTAssertTrue(hint.matches(item, account: owner))
        XCTAssertFalse(hint.matches(item, account: owner + "_other"))
        XCTAssertNil(Hint.pending(account: owner + "_other", now: now))
        var changed = item
        changed.appVersion += 1
        XCTAssertFalse(hint.matches(changed, account: owner))
        changed = item
        changed.versionType = 1
        XCTAssertFalse(hint.matches(changed, account: owner))
        let files = try FileManager.default.contentsOfDirectory(at: root, includingPropertiesForKeys: nil)
        XCTAssertEqual(files.count, 1)
        let stored = try String(contentsOf: XCTUnwrap(files.first), encoding:.utf8)
        for privateText in [owner, app, session.sessionId, session.bootUrl] {
            XCTAssertFalse(stored.contains(privateText))
        }
        for mutate: (inout MiniProgramLaunchInfo) -> Void in [
            { $0.pagePath = "pages/detail/index" }, { $0.query = ["order":"1"] },
            { $0.shareTicket = "share" }, { $0.chatPeerId = "contact" },
            { $0.scene = MiniProgramScene.qrScan.rawValue }, { $0.isBuiltInDemo = true },
            { $0.versionType = 2 }, { $0.localWxapkgBase64 = "fixture" }
        ] {
            var unsafe = session
            mutate(&unsafe.launchInfo)
            XCTAssertNil(Hint.remember(unsafe, now: now, processID: UUID()))
        }
        let fresh = try XCTUnwrap(Hint.remember(session, now: now, processID: UUID()))
        old.dismiss()
        XCTAssertEqual(Hint.pending(account: owner, now: now),fresh)
        XCTAssertNil(Hint.pending(account: owner, now: now.addingTimeInterval(86_400)))
        XCTAssertNil(Hint.pending(account: owner, now: now))
        let closed = try XCTUnwrap(Hint.remember(session, now: now, processID: UUID()))
        closed.dismiss()
        XCTAssertNil(Hint.pending(account: owner, now: now))
    }

    func testColdGameWorkerLossNotifiesOnceOnForegroundAndCanBeReplaced() async throws {
        let entry = """
            wx.createCanvas().getContext("2d").fillRect(0,0,1,1);
            GameGlobal.marks=[];
            const marks=GameGlobal.marks;
            const worker=wx.createWorker("workers/job.js");
            worker.onMessage(()=>wx.setStorageSync("first","ready"));
            worker.onError(()=>marks.push("error"));
            worker.onProcessKilled(()=>marks.push("stale"));
            worker.onProcessKilled(function(){
              marks.push("lost:"+arguments.length);
              try{worker.postMessage(0)}catch(_){marks.push("closed")}
              const next=wx.createWorker("workers/job.js");
              next.onProcessKilled(()=>marks.push("unexpected"));
              next.onMessage(()=>{
                next.terminate();
                wx.setStorageSync("replaced",marks.join("|"))
              });
              next.postMessage("hello")
            });
            worker.postMessage("hello")
            """
        let job = """
            worker.onMessage(()=>worker.postMessage({ready:true}));
            wx.onHide(()=>{throw new Error("fixture-worker-fault")})
            """
        let config = gameDomains(entry, [domain("worker","workers","workers/",["job.js":job],entry:nil)])
        try await withDual(app:"",config:config,files:["/game.js":entry,"/workers/job.js":job],phoneView:true) { host in
            try await waitFor { host.state.webContentReady && self.storage(host, "first") == "ready" }
            let page = try XCTUnwrap(host.currentPage)
            host.notifyAppBackground()
            host.notifyAppForeground(when:.waiting)
            try await Task.sleep(for:.milliseconds(300))
            let during = try await page.webView.evaluateJavaScript("GameGlobal.marks.length")
            XCTAssertEqual(during as? Int, 0)
            host.notifyAppForeground()
            host.notifyAppForeground()
            try await waitFor { self.storage(host,"replaced") != nil }
            XCTAssertEqual(self.storage(host,"replaced"), "error|lost:0|closed")
            let after = try await page.webView.evaluateJavaScript("GameGlobal.marks.length")
            XCTAssertEqual(after as? Int, 3)
            XCTAssertTrue(host.currentPage === page)
            XCTAssertNil(host.state.gameReentryID)
        }
    }

    func testColdGameInactiveSurfaceTimeoutKeepsLatePaintAndInvalidatesButton() async throws {
        let entry = """
            const gl=wx.createCanvas().getContext("webgl");
            const ext=gl.getExtension("WEBGL_lose_context");
            GameGlobal.supported=!!ext;
            GameGlobal.lose=()=>ext.loseContext();
            GameGlobal.restore=()=>ext.restoreContext();
            GameGlobal.paint=()=>gl.clear(gl.COLOR_BUFFER_BIT);
            GameGlobal.paint();
            """
        try await withDual(app:"",config:gamePlan(entry),files:["/game.js":entry],phoneView:true) { host in
            try await self.waitFor { host.state.webContentReady }
            let page = try XCTUnwrap(host.currentPage)
            let web = page.webView
            let supported = try await web.evaluateJavaScript("GameGlobal.supported")
            guard supported as? Bool == true else { throw XCTSkip("WebKit lacks WEBGL_lose_context") }
            host.notifySceneInactive()
            _ = try await web.evaluateJavaScript("GameGlobal.lose();void 0")
            for _ in 0..<100 {
                if try await web.evaluateJavaScript("__ltGameProbe().lost") as? Int == 1 { break }
                try await Task.sleep(for:.milliseconds(20))
            }
            XCTAssertFalse(host.state.gameSurfacePaused)
            host.notifyAppForeground()
            try await waitFor { host.state.gameSurfacePaused }
            for _ in 0..<155 {
                if host.state.gameReentryID != nil { break }
                try await Task.sleep(for:.milliseconds(100))
            }
            let ticket = try XCTUnwrap(host.state.gameReentryID)
            XCTAssertTrue(host.currentPage === page)
            XCTAssertNil(host.replacementGame(for:ticket,readiness:{ _ in .waiting }))
            _ = try await web.evaluateJavaScript("GameGlobal.restore();void 0")
            for _ in 0..<100 {
                if try await web.evaluateJavaScript("__ltGameProbe().lost") as? Int == 0 { break }
                try await Task.sleep(for:.milliseconds(25))
            }
            XCTAssertEqual(host.state.gameReentryID,ticket)
            _ = try await web.evaluateJavaScript("GameGlobal.paint();void 0")
            try await waitFor { host.state.webContentReady }
            XCTAssertNil(host.state.gameReentryID)
            XCTAssertNil(host.replacementGame(for:ticket,readiness:{ _ in .ready }))
            XCTAssertTrue(host.currentPage === page)
        }
    }

    func testColdGameClearDuringHideDoesNotRestoreWebKitMirrorOrPendingWrites() async throws {
        let entry = """
            wx.setStorageSync("existing","old");
            wx.createCanvas().getContext("2d").fillRect(0,0,1,1);
            wx.onHide(()=>wx.setStorageSync("late","too late"));
            let shows=0;
            wx.onShow(()=>{if(++shows>1)GameGlobal.keys=wx.getStorageInfoSync().keys.length})
            """
        try await withDual(app:"",config:gamePlan(entry),files:["/game.js":entry],phoneView:true) { host in
            try await waitFor { host.state.webContentReady }
            let page = try XCTUnwrap(host.currentPage)
            XCTAssertEqual(self.storage(host,"existing"),"old")
            host.notifyAppBackground()
            _ = host.clearAllCaches()
            host.notifyAppForeground()
            try await Task.sleep(for:.milliseconds(180))
            let keys = try await page.webView.evaluateJavaScript("GameGlobal.keys")
            XCTAssertEqual(keys as? Int,0)
            XCTAssertNil(self.storage(host,"existing"))
            XCTAssertNil(self.storage(host,"late"))
        }
    }

    func testColdExplicitCloseSavesLegacyPageEvenWithoutStartupHookExactlyOnce() async throws {
        let id = UUID(), account = "offline_test_" + id.uuidString
        let root = MiniProgramKVStore.accountRootDirectory(accountUsername: account)
        defer { try? FileManager.default.removeItem(at: root) }
        let folder = MiniProgramKVStore.defaultRootDirectory(accountUsername: account, appId: "wx_unit")
        let config: [String:Any] = ["global":["window":["restartStrategy":"latestPage"]]]
        let app = """
            App({onLaunch(){
              const check=setInterval(()=>{
                const page=getCurrentPages().slice(-1)[0];
                if(page?.route!=="pages/detail/index")return;
                clearInterval(check);
                wx.setStorageSync("seen",page.exitState?.draft||"fresh")
              },30)
            }});
            __wxRoute='pages/index/index';__wxRouteBegin=true;Page({});
            __wxRoute='pages/detail/index';__wxRouteBegin=true;
            Page({onSaveExitState(){
              const n=1+Number(wx.getStorageSync("hides")||0);
              wx.setStorageSync("hides",n);
              return {data:{draft:"manual-"+n}}
            }});
            """
        let closes = Count()
        try await withDual(app:app,config:config,phoneView:true,sharedFixture:id,onClose:{ closes.increment() }) { host in
            try await waitFor { host.state.webContentReady }
            let ok = await host.navigateTo(url:"/pages/detail/index")
            XCTAssertTrue(ok)
            try await waitFor { self.storage(host,"seen") == "fresh" }
            host.closeAfterSaving()
            host.closeAfterSaving()
            host.notifyAppForeground()
            try await waitFor { closes.value > 0 }
            XCTAssertEqual(closes.value, 1)
            XCTAssertEqual(MiniProgramKVStore(rootDirectory:folder).get(key:"hides")?.data,"1")
            let state = MiniProgramKVStore(rootDirectory:folder,fileName:"global_storage.json")
            XCTAssertTrue(state.get(key:"exitState:wx_unit::data")?.data.contains("manual-1") == true)
        }
        try await withDual(app:app,config:config,phoneView:true,sharedFixture:id) { host in
            try await waitFor { self.storage(host,"seen") == "manual-1" }
            XCTAssertEqual(host.currentPage?.route, "pages/detail/index")
        }
    }

    func testColdScriptedGameCloseWaitsForHideSaveAndDoesNotDuplicateClose() async throws {
        let calls = Count()
        let entry = """
            wx.createCanvas().getContext("2d").fillRect(0,0,1,1);
            GameGlobal.finished="no";
            wx.onHide(()=>{
              const n=Number(wx.getStorageSync("ends")||0)+1;
              wx.setStorage({key:"ends",data:n}).then(r=>GameGlobal.finished=r.errMsg)
            });
            GameGlobal.exit=()=>wx.exitMiniProgram({});
            """
        try await withDual(app:"",config:gamePlan(entry),files:["/game.js":entry],phoneView:true,
                           onClose:{calls.increment()}) { host in
            try await waitFor { host.state.webContentReady }
            let page = try XCTUnwrap(host.currentPage)
            _ = try await page.webView.evaluateJavaScript("GameGlobal.exit();void 0")
            try await waitFor { calls.value > 0 }
            host.closeAfterSaving()
            let account = host.session.launchInfo.accountUsername
            let folder = MiniProgramKVStore.defaultRootDirectory(accountUsername: account, appId:"wx_unit")
            XCTAssertEqual(MiniProgramKVStore(rootDirectory: folder).get(key:"ends")?.data,"1")
            let completed = try await page.webView.evaluateJavaScript("GameGlobal.finished")
            XCTAssertEqual(completed as? String,"setStorage:ok")
            XCTAssertEqual(calls.value,1)
        }
    }

    func testColdHideBatchCannotCommitAfterCancellationOrReportSuccessOnDiskError() throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: root) }
        let store = MiniProgramKVStore(rootDirectory:root)
        let wire = #"[{"method":"setStorage","key":"draft","dataType":"String","data":"new"}]"#
        let expired = MiniGameStorage.Hide(UUID())
        XCTAssertFalse(expired.finish())
        expired.commit(wire, to: store)
        XCTAssertNil(store.get(key:"draft"))
        let commit = MiniGameStorage.Hide(UUID())
        commit.commit(wire, to:store)
        XCTAssertTrue(commit.finish())
        XCTAssertEqual(MiniProgramKVStore(rootDirectory:root).get(key:"draft")?.data,"new")
        commit.commit(#"[{"method":"clearStorage"}]"#,to:store)
        XCTAssertEqual(store.get(key:"draft")?.data,"new")

        let bad = MiniProgramKVStore(rootDirectory:root,fileName:"blocked")
        try FileManager.default.createDirectory(at:root.appendingPathComponent("blocked"),withIntermediateDirectories:true)
        XCTAssertTrue(bad.set(key:"draft",data:"old",dataType:"String"))
        let refused = MiniGameStorage.Hide(UUID())
        refused.commit(wire, to:bad)
        XCTAssertFalse(refused.finish())
        XCTAssertEqual(bad.get(key:"draft")?.data,"old")
        XCTAssertTrue(bad.clearAll())
    }

    func testColdGameCanSaveToParkedPackageButNotRevokedBinding() async throws {
        let entry = """
            wx.createCanvas().getContext("2d").fillRect(0,0,1,1);
            wx.onHide(()=>wx.setStorageSync("paused","yes"))
            """
        for status: MiniProgramForegroundStatus in [.waiting, .ended] {
            try await withDual(app:"",config:gamePlan(entry),files:["/game.js":entry],phoneView:true) { host in
                try await waitFor { host.state.webContentReady }
                host.packageReadiness = { _ in status }
                host.notifyAppBackground()
                if status == .waiting {
                    try await waitFor { self.storage(host,"paused") == "yes" }
                    XCTAssertNil(host.state.errorMessage)
                    XCTAssertNotNil(host.currentPage)
                } else {
                    XCTAssertNil(host.currentPage)
                    XCTAssertNil(host.state.gameReentryID)
                    XCTAssertNil(self.storage(host,"paused"))
                    XCTAssertNotNil(host.state.errorMessage)
                }
            }
        }
    }

    func testColdGameStartupLossRearmsFrameProbeBeforeGameRestoreListener() async throws {
        let entry = """
            const canvas=wx.createCanvas(), gl=canvas.getContext("webgl");
            const ext=gl.getExtension("WEBGL_lose_context");
            GameGlobal.supported=!!ext;
            GameGlobal.recover=()=>ext.restoreContext();
            canvas.addEventListener("webglcontextrestored",()=>gl.clear(gl.COLOR_BUFFER_BIT));
            if(ext)ext.loseContext()
            """
        try await withDual(app:"",config:gamePlan(entry),files:["/game.js":entry],phoneView:true) { host in
            let page = try XCTUnwrap(host.currentPage)
            let supported = try await page.webView.evaluateJavaScript("GameGlobal.supported")
            guard supported as? Bool == true else { throw XCTSkip("WebKit lacks WEBGL_lose_context") }
            try await waitFor { host.state.gameSurfacePaused }
            XCTAssertFalse(host.state.webContentReady)
            _ = try await page.webView.evaluateJavaScript("GameGlobal.recover();void 0")
            try await waitFor { host.state.webContentReady }
            XCTAssertNil(host.state.errorMessage)
            XCTAssertNil(host.state.gameReentryID)
            XCTAssertTrue(host.currentPage === page)
        }
    }

    func testMiniGameLegacySystemDensityFeedsRealCanvasTexturesAndWorkers() async throws {
        let entry = """
            const system=wx.getSystemInfoSync(),screen=wx.createCanvas(),tile=wx.createCanvas();
            // This older adapter copies the legacy alias back onto the global
            // object before computing the backing dimensions of its textures.
            GameGlobal.devicePixelRatio=system.devicePixelRatio;
            const density=GameGlobal.devicePixelRatio, expected=wx.getWindowInfo().pixelRatio;
            system.devicePixelRatio=0;
            const intact=wx.getSystemInfoSync().devicePixelRatio===expected;
            const ctx=tile.getContext("2d");
            tile.width=12*density;tile.height=24*density;
            ctx.fillStyle="#00ff00";ctx.fillRect(0,0,tile.width,tile.height);
            const gl=screen.getContext("webgl",{preserveDrawingBuffer:true});
            gl.clear(gl.COLOR_BUFFER_BIT);
            const tex=gl.createTexture(),fb=gl.createFramebuffer();
            gl.bindTexture(gl.TEXTURE_2D,tex);
            gl.texParameteri(gl.TEXTURE_2D,gl.TEXTURE_MIN_FILTER,gl.LINEAR);
            gl.texImage2D(gl.TEXTURE_2D,0,gl.RGBA,gl.RGBA,gl.UNSIGNED_BYTE,tile);
            gl.bindFramebuffer(gl.FRAMEBUFFER,fb);
            gl.framebufferTexture2D(gl.FRAMEBUFFER,gl.COLOR_ATTACHMENT0,gl.TEXTURE_2D,tex,0);
            const pixel=new Uint8Array(4);
            gl.readPixels(tile.width>>1,tile.height>>1,1,1,gl.RGBA,gl.UNSIGNED_BYTE,pixel);
            gl.bindFramebuffer(gl.FRAMEBUFFER,null);
            wx.setStorageSync("textureProof",[density>0,density===expected,intact,tile.width>0&&tile.height>0,
              gl.getError(),pixel.join(",")].join("|"));
            wx.getSystemInfo({success:result=>{
              wx.setStorageSync("asyncDensity",result.devicePixelRatio===expected&&result.pixelRatio===expected)
            }});
            const worker=wx.createWorker("workers/probe.js");
            worker.onMessage(msg=>{wx.setStorageSync("isolated",msg.equal);worker.terminate()});
            worker.postMessage({})
            """
        let job = """
            worker.onMessage(()=>{
              const info=wx.getSystemInfoSync();
              worker.postMessage({equal:info.devicePixelRatio>0&&info.devicePixelRatio===info.pixelRatio&&
                info.devicePixelRatio===GameGlobal.devicePixelRatio&&wx.getWindowInfo().pixelRatio===info.pixelRatio})
            });
            """
        let plan = gameDomains(entry, [domain("worker","workers","workers/",["probe.js":job],entry:nil)])
        try await withDual(app:"",config:plan,files:["/game.js":entry,"/workers/probe.js":job],phoneView:true) { host in
            try await waitFor { host.state.errorMessage != nil || (host.state.webContentReady && self.storage(host,"isolated") != nil) }
            XCTAssertNil(host.state.errorMessage)
            XCTAssertEqual(self.storage(host,"textureProof"),"true|true|true|true|0|0,255,0,255")
            XCTAssertEqual(self.storage(host,"asyncDensity"),"true")
            XCTAssertEqual(self.storage(host,"isolated"),"true")
        }
    }

    func testMiniGameInitialImageOutcomesContinueAfterFirstPaintWithoutBlockingIt() async throws {
        let image = try XCTUnwrap(NSBitmapImageRep(bitmapDataPlanes:nil,pixelsWide:1,pixelsHigh:1,
            bitsPerSample:8,samplesPerPixel:4,hasAlpha:true,isPlanar:false,colorSpaceName:.deviceRGB,
            bytesPerRow:0,bitsPerPixel:0))
        image.setColor(.green, atX:0, y:0)
        let png = try XCTUnwrap(image.representation(using:.png, properties:[:]))
        let entry = """
            const ok=wx.createImage(),failed=wx.createImage(),unused=wx.createImage();
            wx.createCanvas().getContext("2d").fillRect(0,0,1,1);
            GameGlobal.load=()=>{
              ok.src="icons/good.png";failed.src="icons/corrupt.png";
              wx.createImage().src="icons/good.png"
            };
            """
        try await withDual(app:"",config:gamePlan(entry),files:["/game.js":entry],
                           assets:["/icons/good.png":png,"/icons/corrupt.png":Data([0,1,2])],phoneView:true) { host in
            try await waitFor { host.state.webContentReady }
            let page = try XCTUnwrap(host.currentPage)
            let first = try await page.webView.evaluateJavaScript("__ltGameProbe()")
            let probe = try XCTUnwrap(MiniGameRuntime.FrameProbe(first))
            XCTAssertTrue(probe.hasUnsettledImages)
            XCTAssertEqual(probe.imageSummary,"图片已创建 3、已加载 0、失败 0")
            _ = try await page.webView.evaluateJavaScript("GameGlobal.load();void 0")
            try await waitFor { host.state.diagnosticLogs.contains { $0.contains("首帧后：图片已创建 3、已加载 1、失败 1") } }
            XCTAssertTrue(host.state.webContentReady)
            XCTAssertNil(host.state.errorMessage)
        }
    }

    func testMiniGameCompiledPluginUsesRegisteredMainAndRejectsFakeOrCrossProviderExports() async throws {
        let entry = """
            const p=requirePlugin("Compiled");
            const blocked=["Comment","Foreign","Duplicate","WrongName","Bare","Redirect","Twice"].map(alias=>{
              try{requirePlugin(alias);return false}catch(_){return true}
            }).every(Boolean);
            wx.setStorageSync("result",[p.value,p.scope,blocked,p.container===undefined&&p.wrapper===true].join("|"));
            wx.createCanvas().getContext("2d").fillRect(0,0,2,2)
            """
        let bundled = """
            define("__plugin__/wx1111111111111111",function(require,module,exports){
              module.exports=require("wx1111111111111111/index.js");
              module.exports.wrapper=true
            });
            define("__plugin__/wx1111111111111111/lib/value.js",function(require,module){
              module.exports=42
            });
            define("__plugin__/wx1111111111111111/index.js",function(require,module,exports){
              if(GameGlobal.initialized)throw new Error();
              GameGlobal.initialized=true;
              exports.value=require("./lib/value");
              exports.scope=[typeof wx.login,typeof wx.getStorageSync,typeof webkit].join(":")
            });
            require("__plugin__/wx1111111111111111/index.js");
            exports.container=true
            """
        let duplicate = #"define("__plugin__/wx4444444444444444/index.js",function(require,module,exports){exports.bad=true});"#
        var test = gameWithPlugins(entry, [
            ("Compiled","wx1111111111111111",["plugin.js":bundled]),
            ("Comment","wx2222222222222222",["plugin.js":#"/* define("__plugin__/wx2222222222222222/index.js",function(){}) */ exports.bad=true"#]),
            ("Foreign","wx3333333333333333",["plugin.js":bundled]),
            ("Duplicate","wx4444444444444444",["plugin.js":duplicate+duplicate]),
            ("WrongName","wx5555555555555555",["plugin.js":#"define("__plugin__/wx5555555555555555/else.js",function(){});exports.bad=true"#]),
            ("Bare","wx6666666666666666",["plugin.js":#"define("index.js",function(require,module,exports){exports.bad=true});"#]),
            ("Redirect","wx7777777777777777",["plugin.js":"""
                define("__plugin__/wx7777777777777777",function(require,module){module.exports=require("other.js")});
                define("__plugin__/wx7777777777777777/index.js",function(require,module,exports){exports.bad=true});
                define("__plugin__/wx7777777777777777/other.js",function(require,module,exports){exports.bad=true});
                """]),
            ("Twice","wx8888888888888888",["plugin.js":"""
                define("__plugin__/wx8888888888888888",function(require,module){module.exports=require("index")});
                define("__plugins__/wx8888888888888888",function(require,module){module.exports=require("index")});
                define("__plugin__/wx8888888888888888/index.js",function(require,module,exports){exports.bad=true});
                """])
        ])
        var plan = try XCTUnwrap(test.config["__ltMiniGame"] as? [String:Any])
        var deps = try XCTUnwrap(plan["dependencies"] as? [String:Any])
        var rows = try XCTUnwrap(deps["plugins"] as? [[String:Any]])
        for index in rows.indices {
            rows[index]["entry"] = "plugin.js"
            rows[index]["moduleEntry"] = "index.js"
        }
        deps["plugins"] = rows
        plan["dependencies"] = deps
        test.config["__ltMiniGame"] = plan
        try await withDual(app:"",config:test.config,files:test.files,phoneView:true) { host in
            try await self.waitFor { host.state.errorMessage != nil || host.state.webContentReady }
            XCTAssertNil(host.state.errorMessage, "\(host.state.diagnosticLogs)")
            XCTAssertEqual(self.storage(host,"result"),"42|undefined:undefined:undefined|true|true")
            XCTAssertEqual(host.state.diagnosticLogs.filter { $0.contains("隔离入口已加载") }.count,1)
        }
        let first = rows[0]
        for bad: Any in ["../index.js","__plugin__/wx1111111111111111/index.js","x.js?key=1",
                         "/index.js","plugin.js",NSNull(),42] {
            var row = first
            row["moduleEntry"] = bad
            let result = try await MiniGamePlugins(["plugins":[row]]).load(sessionID:"offline") { _,_ in
                XCTFail("Invalid logical entry must be rejected before reading the bundle")
                return nil
            }
            XCTAssertTrue(result.packets.isEmpty)
            XCTAssertEqual(result.warnings.count,1)
        }
    }

    func testMiniGameCompiledPluginPublicEnvironmentFiltersLaunchAndNetworkFields() async throws {
        let app = """
            const kit=requirePlugin("Kit",{enableRequireHostModule:true,customEnv:{wx}});
            kit.describe().then(s=>wx.setStorageSync("public",s));
            GameGlobal.review=()=>kit.count().then(s=>wx.setStorageSync("changed",s));
            wx.createCanvas().getContext("2d").fillRect(0,0,1,1);
            """
        let bundle = """
            define("__plugin__/wx1111111111111111",function(require,module){
              module.exports=require("wx1111111111111111/index.js")
            });
            define("__plugin__/wx1111111111111111/index.js",function(require,module,exports){
              const api=pluginEnv.customEnv.wx;
              const launch=api.getLaunchOptionsSync(),acct=api.getAccountInfoSync();
              const seen=[];
              api.onNetworkStatusChange(e=>seen.push([e.networkType,e.isConnected,Object.keys(e).length].join(":")));
              const callback=new Promise(resolve=>api.getSystemInfo({success:r=>resolve(r.devicePixelRatio)}));
              exports.describe=async()=>{
                const net=await api.getNetworkType();
                return [acct.miniProgram.appId,acct.plugin.appId,Object.keys(acct).length,
                        Object.keys(acct.miniProgram).sort().join(","),Object.keys(launch.query).length,
                        !launch.referrerInfo&&!launch.shareTicket&&!launch.extraData,
                        launch.scene,net.networkType,(await callback)===wx.getWindowInfo().pixelRatio,
                        typeof api.getStorageSync,typeof api.login,typeof api.request,typeof api.getUserInfo,
                        typeof api.getFileSystemManager,typeof wx.getAccountInfoSync,typeof webkit,
                        typeof pluginEnv.NativeGlobal,typeof pluginEnv.__wxConfig].join("|")
              };
              exports.count=()=>seen.join(";")
            });
            """
        var test = gameWithPlugins(app,[("Kit","wx1111111111111111",["plugin.js":bundle])])
        var plan = try XCTUnwrap(test.config["__ltMiniGame"] as? [String:Any])
        var deps = try XCTUnwrap(plan["dependencies"] as? [String:Any])
        var rows = try XCTUnwrap(deps["plugins"] as? [[String:Any]])
        rows[0]["entry"]="plugin.js"
        rows[0]["moduleEntry"]="index.js"
        deps["plugins"]=rows
        plan["dependencies"]=deps
        test.config["__ltMiniGame"]=plan
        test.config["appLaunchInfo"]=["path":"game.js","scene":1001,"query":["s":"private"],
           "shareTicket":"private","extraData":["private":1],"referrerInfo":["extraData":["n":2]]] as [String:Any]
        try await withDual(app:"",config:test.config,files:test.files,network:"none",phoneView:true,
                           gamePublisher:true) { host in
            try await waitFor { self.storage(host,"public") != nil || host.state.errorMessage != nil }
            XCTAssertNil(host.state.errorMessage, "\(host.state.diagnosticLogs)")
            let expected = "wx0000000000000001|wx1111111111111111|2|appId,envVersion,version|0|true|1001|none|true"
                + String(repeating:"|undefined",count:9)
            XCTAssertEqual(self.storage(host,"public"),expected)
            let page = try XCTUnwrap(host.currentPage)
            let net = #"{"networkType":"wifi","isConnected":true,"private":"omit"}"#
            host.updateNetwork(connected:true,type:"wifi",wifiAvailable:true)
            host.notifyServiceEvent(event:"onNetworkStatusChange",paramsJSON:net)
            host.notifyServiceEvent(event:"onNetworkStatusChange",paramsJSON:net)
            _ = try await page.webView.evaluateJavaScript("GameGlobal.review();void 0")
            try await waitFor { self.storage(host,"changed") == "wifi:true:2" }
            host.notifyAppBackground()
            host.updateNetwork(connected:false,type:"none",wifiAvailable:false)
            host.notifyServiceEvent(event:"onNetworkStatusChange",paramsJSON:net)
            host.notifyAppForeground()
            try await Task.sleep(for:.milliseconds(130))
            _ = try await page.webView.evaluateJavaScript("GameGlobal.review();void 0")
            try await waitFor { self.storage(host,"changed") == "wifi:true:2;none:false:2" }
        }
    }

    func testMiniGameWXWebAssemblyAndUnityAPIs() async throws {
        let wasmBytes = Data([
            0x00, 0x61, 0x73, 0x6d, 0x01, 0x00, 0x00, 0x00,
            0x01, 0x07, 0x01, 0x60, 0x02, 0x7f, 0x7f, 0x01, 0x7f,
            0x03, 0x02, 0x01, 0x00,
            0x07, 0x07, 0x01, 0x03, 0x61, 0x64, 0x64, 0x00, 0x00,
            0x0a, 0x09, 0x01, 0x07, 0x00, 0x20, 0x00, 0x20, 0x01, 0x6a, 0x0b
        ])
        func encodeBrotli(_ input: Data) -> Data {
            var dst = Data(count: max(64, input.count * 2))
            let count = input.withUnsafeBytes { srcRaw in
                dst.withUnsafeMutableBytes { dstRaw in
                    compression_encode_buffer(
                        dstRaw.bindMemory(to: UInt8.self).baseAddress!, dstRaw.count,
                        srcRaw.bindMemory(to: UInt8.self).baseAddress!, srcRaw.count,
                        nil, COMPRESSION_BROTLI)
                }
            }
            dst.count = count
            return dst
        }
        let wasmBr = encodeBrotli(wasmBytes)
        let helloBr = encodeBrotli(Data("unity-ok".utf8))
        XCTAssertFalse(wasmBr.isEmpty)
        XCTAssertFalse(helloBr.isEmpty)

        let app = """
            (async () => {
              const sys = wx.getSystemInfoSync();
              const setting = wx.getSystemSetting();
              const bench = await wx.getDeviceBenchmarkInfo();
              const r1 = await WXWebAssembly.instantiate("mod.wasm", {});
              const r2 = await WXWebAssembly.instantiate("mod.wasm.br", {});
              const fs = wx.getFileSystemManager();
              const comp = await new Promise((resolve, reject) =>
                fs.readCompressedFile({ filePath: "hello.txt.br", compressionAlgorithm: "br", success: resolve, fail: reject })
              );
              const text = String.fromCharCode(...new Uint8Array(comp.data));
              wx.setStorageSync("wasm_result", [
                wx.canIUse("WXWebAssembly"),
                wx.canIUse("WXWebAssembly.instantiate"),
                sys.benchmarkLevel,
                sys.version,
                setting.errMsg,
                bench.benchmarkLevel,
                r1.instance.exports.add(20, 22),
                r2.instance.exports.add(10, 32),
                text
              ].join("|"));
              wx.createCanvas().getContext("2d").fillRect(0, 0, 1, 1);
            })().catch(e => wx.setStorageSync("wasm_error", String(e)));
            """
        let test = gameWithPlugins(app, [])
        let assets: [String: Data] = [
            "/mod.wasm": wasmBytes,
            "/mod.wasm.br": wasmBr,
            "/hello.txt.br": helloBr,
        ]
        try await withDual(app: "", config: test.config, files: test.files, assets: assets, network: "wifi",
                           phoneView: true, gamePublisher: true) { host in
            try await waitFor {
                self.storage(host, "wasm_result") != nil
                    || self.storage(host, "wasm_error") != nil
                    || host.state.errorMessage != nil
            }
            XCTAssertNil(self.storage(host, "wasm_error"))
            XCTAssertNil(host.state.errorMessage, "\(host.state.diagnosticLogs)")
            XCTAssertEqual(
                self.storage(host, "wasm_result"),
                "true|true|50|8.0.81|getSystemSetting:ok|50|42|42|unity-ok")
        }
    }

    func testWeChatCloudWorksInLazyLoadSubContext() async throws {
        let route = "pages/index/index"
        let config: [String: Any] = [
            "isLazyLoad": true,
            "entryPagePath": route + ".html",
            "pages": [route],
            "page": [route + ".html": ["window": [String: Any]()]],
        ]
        let common = """
            var __wxAppCode__ = __wxAppCode__ || {};
            __wxAppCode__['\(route).json'] = { usingComponents: {} };
            """
        let view = """
            \(common)
            window.__wxAppCode__["\(route).wxml"] = function() {
              return { tag: "wx-page", attr: {}, children: [{ tag: "wx-view", attr: {}, children: ["cloud"] }] };
            };
            window.__wxAppCode__["\(route).wxss"] = function() {};
            """
        let files: [String: String] = [
            "/common.app.js": common,
            "/appservice.app.js": """
                App({
                  onLaunch: function () {
                    wx.cloud.init({ env: "tcb-advanced-a656fc", traceUser: true });
                  }
                });
                """,
            "/pages/index/index.appservice.js": """
                __wxRoute="\(route)"; __wxRouteBegin=true; __wxAppCurrentFile__="\(route).js";
                define("\(route).js", function(require, module, exports) {
                  Page({
                    onLoad: function () {
                      Promise.all([
                        wx.cloud.callFunction({ name: "wxaqrcode", data: { type: "square", opt: undefined } }),
                        wx.cloud.database().collection("reserves").get()
                      ]).then(function(results) {
                        wx.setStorageSync("wc_lazy_ok", results[0].result.fileID + "|" + results[1].data[0].title);
                      }).catch(function(err) {
                        wx.setStorageSync("wc_lazy_err", err.errMsg || String(err));
                      });
                    }
                  });
                }, { isPage: true, currentFile: "\(route).js" });
                require("\(route).js");
                """,
        ]
        try await withDual(
            app: "",
            view: view,
            config: config,
            files: files,
            network: "wifi",
            phoneView: true,
            wechatCloud: true,
            bridge: { _, event, paramsJSON in
                guard event == "operateWXData",
                      let params = (try? JSONSerialization.jsonObject(with: Data(paramsJSON.utf8))) as? [String: Any],
                      let envelope = params["data"] as? [String: Any],
                      envelope["api_name"] as? String == "qbase_commapi",
                      let inner = envelope["data"] as? [String: Any],
                      let api = inner["qbase_api_name"] as? String
                else {
                    return .init(ok: false, resultJSON: #"{"errMsg":"\#(event):fail offline fixture"}"#)
                }
                let payload: [String: Any]
                switch api {
                case "tcbapi_init":
                    payload = ["baseresponse": ["errcode": 0, "errmsg": "ok"], "env": "tcb-advanced-a656fc"]
                case "tcbapi_slowcallfunction_v2":
                    payload = [
                        "baseresponse": ["errcode": 0],
                        "status": 1,
                        "func_request_id": "req-lazy-1",
                        "service_errcode": 0,
                        "data": #"{"fileID":"cloud://tcb-advanced-a656fc.bucket/qr.png"}"#,
                    ]
                case "tcbapi_db_querydocument":
                    payload = [
                        "baseresponse": ["errcode": 0],
                        "data_list": #"["{\"_id\":\"r1\",\"title\":\"ok-sub2\"}"]"#,
                        "total": 1,
                    ]
                default:
                    payload = ["baseresponse": ["errcode": -1, "errmsg": "unexpected"]]
                }
                let dataJSON = String(decoding: try! JSONSerialization.data(withJSONObject: payload), as: UTF8.self)
                let outerJSON = String(decoding: try! JSONSerialization.data(withJSONObject: ["data": dataJSON]), as: UTF8.self)
                return .init(ok: true, resultJSON: outerJSON)
            }
        ) { host in
            try await self.waitFor {
                self.storage(host, "wc_lazy_ok") != nil || self.storage(host, "wc_lazy_err") != nil
            }
            XCTAssertNil(self.storage(host, "wc_lazy_err"))
            XCTAssertEqual(
                self.storage(host, "wc_lazy_ok"),
                "cloud://tcb-advanced-a656fc.bucket/qr.png|ok-sub2")
        }
    }
}
#endif
