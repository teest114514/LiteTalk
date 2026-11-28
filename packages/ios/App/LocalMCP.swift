import CoreFoundation
import Foundation
import ImageIO
import UniformTypeIdentifiers

/// A single-request HTTP/1.1 envelope. No pipelining, chunking, proxy headers,
/// redirects or keep-alive. Reject ambiguous headers instead of reconciling them.
enum LocalMCPHTTP {
    static let protocolVersion = "2025-06-18"
    static let headerCap = 8 * 1024
    static let bodyCap = 16 * 1024
    static let totalCap = headerCap + bodyCap + 4
    private static let separator = Data([13, 10, 13, 10])

    enum Parse {
        case more, reject(Int), request(Data)
    }

    static func read(_ bytes: Data, authority: String, token: String) -> Parse {
        guard bytes.count <= totalCap else { return .reject(413) }
        guard let boundary = bytes.range(of: separator) else { return bytes.count > headerCap ? .reject(413) : .more }
        let raw = bytes[..<boundary.lowerBound]
        guard raw.count <= headerCap, raw.allSatisfy({ $0 == 13 || $0 == 10 || $0 == 9 || (32...126).contains($0) }),
              let text = String(data: raw, encoding: .ascii) else { return .reject(400) }
        let lines = text.components(separatedBy: "\r\n")
        guard let first = lines.first, !first.isEmpty, lines.count <= 40 else { return .reject(400) }
        let request = first.split(separator: " ", omittingEmptySubsequences: false)
        guard request.count == 3, request[2] == "HTTP/1.1" else { return .reject(400) }
        guard request[1] == "/mcp" else { return .reject(404) }
        var headers: [String: String] = [:]
        for line in lines.dropFirst() {
            guard let colon = line.firstIndex(of: ":") else { return .reject(400) }
            let key = line[..<colon].lowercased()
            guard !key.isEmpty, key.utf8.allSatisfy({
                (97...122).contains($0) || (48...57).contains($0) || $0 == 45
            }), headers[key] == nil else { return .reject(400) }
            let value = line[line.index(after: colon)...].trimmingCharacters(in: .whitespaces)
            guard value.utf8.allSatisfy({ (32...126).contains($0) }) else { return .reject(400) }
            headers[key] = value
        }
        // No browser/CORS access. Reject every Origin, including opaque null.
        guard headers["origin"] == nil, headers["host"] == authority else { return .reject(403) }
        guard let authorization = headers["authorization"],
              authorization.hasPrefix("Bearer "), equal(String(authorization.dropFirst(7)), token)
        else { return .reject(401) }
        guard request[0] == "POST" else { return .reject(405) }
        guard headers["transfer-encoding"] == nil, headers["content-encoding"] == nil, headers["expect"] == nil,
              headers["mcp-protocol-version"].map({ $0 == protocolVersion }) ?? true,
              let length = headers["content-length"], !length.isEmpty,
              length.utf8.allSatisfy({ (48...57).contains($0) }), let size = Int(length), size > 0
        else { return .reject(400) }
        guard size <= bodyCap else { return .reject(413) }
        let contentType = headers["content-type"]?.split(separator: ";").first?.trimmingCharacters(in: .whitespaces)
        guard contentType?.lowercased() == "application/json" else { return .reject(415) }
        let body = bytes[boundary.upperBound...]
        guard body.count <= size else { return .reject(400) }
        return body.count == size ? .request(Data(body)) : .more
    }

    private static func equal(_ supplied: String, _ correct: String) -> Bool {
        let a = Array(supplied.utf8), b = Array(correct.utf8)
        guard a.count == 64, a.count == b.count else { return false }
        return zip(a, b).reduce(UInt8(0)) { $0 | ($1.0 ^ $1.1) } == 0
    }

    static func response(_ status: Int, body: Data = Data()) -> Data {
        let label = [200: "OK", 202: "Accepted", 400: "Bad Request", 401: "Unauthorized",
                     403: "Forbidden", 404: "Not Found", 405: "Method Not Allowed",
                     413: "Content Too Large", 415: "Unsupported Media Type", 429: "Too Many Requests"][status] ?? "Error"
        var headers = "HTTP/1.1 \(status) \(label)\r\nConnection: close\r\nCache-Control: no-store\r\n"
        if status == 401 { headers += "WWW-Authenticate: Bearer\r\n" }
        if status == 405 { headers += "Allow: POST\r\n" }
        if !body.isEmpty { headers += "Content-Type: application/json\r\n" }
        var output = Data((headers + "Content-Length: \(body.count)\r\n\r\n").utf8)
        output.append(body)
        return output
    }

    static func privateIPv4(_ address: String) -> Bool {
        let words = address.split(separator: ".", omittingEmptySubsequences: false)
        guard words.count == 4 else { return false }
        let values = words.compactMap { UInt8($0) }
        guard values.count == 4, values.map(String.init).joined(separator: ".") == address else { return false }
        return values[0] == 10 || (values[0] == 172 && (16...31).contains(values[1])) ||
            (values[0] == 192 && values[1] == 168)
    }
}

/// Exports existing verified cache entries only; it cannot acquire a copy.
struct LocalMCPMediaCopy {
    static let maximumBytes = 96 * 1024
    enum Kind { case image, audio, resource }
    enum Lookup { case missing, tooLarge, ready(LocalMCPMediaCopy) }
    let bytes: Data
    let mime: String
    let kind: Kind

    func block(messageId: String, variant: LocalMediaStatus.Variant) -> [String: Any] {
        let data = bytes.base64EncodedString()
        switch kind {
        case .image: return ["type": "image", "mimeType": mime, "data": data]
        case .audio: return ["type": "audio", "mimeType": mime, "data": data]
        case .resource:
            return ["type": "resource", "resource": ["uri": "xiaomei-cache:\(messageId)/\(variant.rawValue)",
                                                      "mimeType": mime, "blob": data]]
        }
    }

    static func read(_ copy: AutomaticMediaCopy) -> Lookup {
        guard copy.ready else { return .missing }
        func bounded(_ bytes: Data, mime: String, kind: Kind) -> Lookup {
            if bytes.isEmpty { return .missing }
            if bytes.count > maximumBytes { return .tooLarge }
            return .ready(.init(bytes: bytes, mime: mime, kind: kind))
        }
        func staged(_ file: AttachmentStaging, url: URL, bytes: UInt64, mime: String) -> Lookup {
            guard bytes <= maximumBytes else { return .tooLarge }
            guard let data = try? file.readBoundedCopy(at: url, confirmedBytes: bytes, maximum: maximumBytes)
            else { return .missing }
            return bounded(data, mime: mime, kind: .resource)
        }
        switch copy {
        case .file(let file):
            return staged(file, url: file.url, bytes: file.expectedBytes, mime: "application/octet-stream")
        case .original(let picture):
            let mime: String
            switch picture.format {
            case .jpg: mime = "image/jpeg"
            case .png: mime = "image/png"
            case .gif: mime = "image/gif"
            case .webp: mime = "image/webp"
            case .wxgf: mime = "application/octet-stream"
            }
            return staged(picture.staging, url: picture.url, bytes: picture.byteCount, mime: mime)
        case .movie(let movie):
            let mime = movie.url.pathExtension == "mov" ? "video/quicktime" : "video/mp4"
            return staged(movie.staging, url: movie.url, bytes: movie.staging.expectedBytes, mime: mime)
        case .preview(let presentation):
            guard let frame = presentation.images.first, max(frame.width, frame.height) <= 1_440 else { return .missing }
            for quality in [0.72, 0.48, 0.30] {
                let data = NSMutableData()
                guard let encoder = CGImageDestinationCreateWithData(data, UTType.jpeg.identifier as CFString, 1, nil)
                else { return .missing }
                CGImageDestinationAddImage(encoder, frame, [kCGImageDestinationLossyCompressionQuality: quality] as CFDictionary)
                guard CGImageDestinationFinalize(encoder) else { return .missing }
                if data.length <= maximumBytes { return bounded(data as Data, mime: "image/jpeg", kind: .image) }
            }
            return .tooLarge
        case .voice(let wave): return bounded(wave, mime: "audio/wav", kind: .audio)
        case .sticker(let data): return bounded(data, mime: "application/octet-stream", kind: .resource)
        }
    }
}

@MainActor
protocol LocalMCPResponder: AnyObject {
    var requests: LocalMCPRequests? { get }
    func respond(to body: Data) -> (status: Int, body: Data)
    func respondAsynchronously(to body: Data) async -> (status: Int, body: Data)
    func stop()
}

extension LocalMCPResponder {
    func respondAsynchronously(to body: Data) async -> (status: Int, body: Data) {
        guard !Task.isCancelled else { return (403, Data()) }
        return respond(to: body)
    }
}

@MainActor
final class LocalMCPService: LocalMCPResponder {
    private enum Issue: Error { case arguments, scope }
    private static let alias = "iphone"
    private let reader: LocalArchiveReader
    private let archive: LocalArchiveReader?
    private let store: DemoStore
    private let threads: Set<String>
    private let summaries: LocalScheduledSummary?
    private let includeGroupRosters: Bool
    private let includeFriendRequests: Bool
    private let includeContacts: Bool
    private let includeSyncEvents: Bool
    private let includeTasks: Bool
    private let allowQueuedCancellation: Bool
    private let downloadTasks: (() -> [LocalDownloadTask])?
    private enum TaskKey: Hashable {
        case send(MessageKey), download(LocalDownloadTask.Subject)

        var thread: String? {
            switch self {
            case .send(let key): key.threadID
            case .download(let subject): subject.key?.threadID
            }
        }
    }
    private var taskIDs: [TaskKey: UUID] = [:]
    private var taskKeys: [UUID: TaskKey] = [:]
    private var taskOrder: [TaskKey] = []
    private let includeReadUpdates: Bool
    private let includeThreadPreferences: Bool
    private let includeContactSettings: Bool
    private let includeGroupManagement: Bool
    private let includeGroupCreation: Bool
    private struct ReadOffer {
        let boundary: ConversationReadBoundary
        let token: String
    }
    private var readOffers: [String: ReadOffer] = [:]
    private struct IncomingOffer {
        let token: String
        let notice: ForegroundCallNotices.Notice
    }
    private var incomingOffers: [String: IncomingOffer] = [:]
    private let voiceState: ((String) -> LocalMCPVoiceState?)?
    private let savedStickers: LocalMCPSavedStickers?
    private let downloads: LocalMCPAttachmentDownloads?
    private let fileUploads: LocalMCPFileUploads?
    private let allowFileUploads: Bool
    private let allowImageUploads: Bool
    private let allowVideoUploads: Bool
    private let allowVoiceUploads: Bool
    private let stickerReceipt: ((String) throws -> StickerLibraryJournal.Reviewed?)?
    private let friendSendReceipt: ((String) throws -> FriendRequestJournal.Record?)?
    private let cachedMedia: ((ChatMessage, LocalMediaStatus.Variant) -> LocalMCPMediaCopy.Lookup)?
    private let cachedArchiveMedia: ((ChatMessage, LocalMediaStatus.Variant) -> LocalMCPMediaCopy.Lookup)?
    private let selectedDownloadsEnabled: Bool
    private let archiveDownloadsEnabled: Bool
    private var sharedMediaBytes = 0
    private static let mediaGrantLimit = 3 * 1024 * 1024
    let requests: LocalMCPRequests?
    private let permitted: () -> Bool

    init?(store: DemoStore, threads: Set<String>, summaries: LocalScheduledSummary?,
          requests: LocalMCPRequests? = nil, includeGroupRosters: Bool = false, includeFriendRequests: Bool = false,
          includeContacts: Bool = false, includeWebLinks: Bool = false, includeSyncEvents: Bool = false,
          includeTasks: Bool = false, downloadTasks: (() -> [LocalDownloadTask])? = nil,
          allowQueuedCancellation: Bool = false,
          includeReadUpdates: Bool = false, includeThreadPreferences: Bool = false, includeContactSettings: Bool = false,
          includeGroupManagement: Bool = false,
          includeGroupCreation: Bool = false,
          observeMedia: @escaping (ChatMessage) -> LocalMediaStatus.Observation = { _ in .init() },
          cachedMedia: ((ChatMessage, LocalMediaStatus.Variant) -> LocalMCPMediaCopy.Lookup)? = nil,
          friendSendReceipt: ((String) throws -> FriendRequestJournal.Record?)? = nil,
          voiceState: ((String) -> LocalMCPVoiceState?)? = nil,
          savedStickers: LocalMCPSavedStickers? = nil,
          stickerReceipt: ((String) throws -> StickerLibraryJournal.Reviewed?)? = nil,
          downloads: LocalMCPAttachmentDownloads? = nil,
          fileUploads: LocalMCPFileUploads? = nil,
          allowFileUploads: Bool = true, allowImageUploads: Bool = false, allowVideoUploads: Bool = false,
          allowVoiceUploads: Bool = false,
          selectedDownloadsEnabled: Bool = true, archiveDownloadsEnabled: Bool = false,
          archiveThreads: Set<String>? = nil, includeArchivedWebLinks: Bool = false,
          cachedArchiveMedia: ((ChatMessage, LocalMediaStatus.Variant) -> LocalMCPMediaCopy.Lookup)? = nil,
          permitted: @escaping () -> Bool) {
        guard store.hasOpenLiveInbox, threads.count <= 12, !threads.isEmpty || archiveThreads != nil,
              let reader = LocalArchiveReader(store: store, threads: threads,
                                                                             allowWebLinks: includeWebLinks,
                                                                             allowEmpty: archiveThreads != nil,
                                                                             observeMedia: observeMedia,
                                                                             permitsRead: permitted) else { return nil }
        self.reader = reader
        if let archiveThreads {
            guard let scoped = LocalArchiveReader(store: store, threads: archiveThreads,
                allowWebLinks: includeArchivedWebLinks, allowEmpty: true, observeMedia: observeMedia,
                permitsRead: permitted) else { return nil }
            archive = scoped
        } else { archive = nil }
        self.store = store
        self.threads = threads
        self.summaries = summaries
        self.requests = requests
        self.includeGroupRosters = includeGroupRosters
        self.includeFriendRequests = includeFriendRequests
        self.includeContacts = includeContacts
        self.includeSyncEvents = includeSyncEvents && !threads.isEmpty
        self.includeTasks = includeTasks && !threads.isEmpty
        self.allowQueuedCancellation = allowQueuedCancellation && self.includeTasks
        self.downloadTasks = downloadTasks
        self.includeReadUpdates = includeReadUpdates && !threads.isEmpty
        self.includeThreadPreferences = includeThreadPreferences && !threads.isEmpty
        self.includeContactSettings = includeContactSettings && includeContacts
        self.includeGroupManagement = includeGroupManagement && includeGroupRosters && !threads.isEmpty
        self.includeGroupCreation = includeGroupCreation && includeContacts
        self.cachedMedia = cachedMedia
        self.cachedArchiveMedia = cachedArchiveMedia
        self.selectedDownloadsEnabled = selectedDownloadsEnabled
        self.archiveDownloadsEnabled = archiveDownloadsEnabled
        self.friendSendReceipt = friendSendReceipt
        self.voiceState = voiceState
        self.savedStickers = savedStickers
        self.stickerReceipt = stickerReceipt
        self.downloads = downloads
        self.fileUploads = threads.isEmpty ? nil : fileUploads
        self.allowFileUploads = allowFileUploads
        self.allowImageUploads = allowImageUploads
        self.allowVideoUploads = allowVideoUploads
        self.allowVoiceUploads = allowVoiceUploads
        self.permitted = permitted
    }

    func stop() {
        readOffers.removeAll()
        incomingOffers.removeAll()
        taskIDs.removeAll(); taskKeys.removeAll(); taskOrder.removeAll()
        reader.revoke(); archive?.revoke(); requests?.revoke(); savedStickers?.revoke(); downloads?.revoke(); fileUploads?.revoke()
    }

    private struct RPCRequest {
        let id: Any
        let method: String
        let parameters: [String: Any]
    }

    private enum ParsedRPC {
        case request(RPCRequest)
        case reply(Int, Data)
    }

    private var canRespond: Bool { permitted() && reader.isAuthorized && store.hasOpenLiveInbox }

    private func parseRPC(_ body: Data) -> ParsedRPC {
        guard canRespond else { return .reply(403, Data()) }
        guard let value = try? JSONSerialization.jsonObject(with: body), let request = value as? [String: Any],
              request["jsonrpc"] as? String == "2.0", let method = request["method"] as? String,
              Set(request.keys).isSubset(of: ["jsonrpc", "method", "params", "id"]),
              request["params"] == nil || request["params"] is [String: Any]
        else { return .reply(400, jsonError(id: NSNull(), code: -32600, message: "Invalid JSON-RPC request")) }
        guard let id = request["id"] else {
            return .reply(["notifications/initialized", "notifications/cancelled"].contains(method) ? 202 : 400, Data())
        }
        guard Self.validID(id) else { return .reply(400, jsonError(id: NSNull(), code: -32600, message: "Invalid request ID")) }
        return .request(.init(id: id, method: method, parameters: request["params"] as? [String: Any] ?? [:]))
    }

    func respond(to body: Data) -> (status: Int, body: Data) {
        switch parseRPC(body) {
        case .reply(let status, let data): return (status, data)
        case .request(let request): return respond(to: request)
        }
    }

    func respondAsynchronously(to body: Data) async -> (status: Int, body: Data) {
        guard !Task.isCancelled else { return (403, Data()) }
        switch parseRPC(body) {
        case .reply(let status, let data): return (status, data)
        case .request(let request):
            guard request.method == "tools/call", let name = request.parameters["name"] as? String,
                  let kind = MessageReadTool(name) else { return respond(to: request) }
            guard request.parameters["arguments"] == nil || request.parameters["arguments"] is [String: Any] else {
                return (200, jsonError(id: request.id, code: -32602, message: "Invalid tool arguments"))
            }
            let args = request.parameters["arguments"] as? [String: Any] ?? [:]
            let result: [String: Any]
            do {
                let target = try admittedReader(name, account: args["accountId"])
                let fields = try kind.arguments(ToolArguments(args))
                let page = try await target.readMessages(query: fields.query, threadId: fields.threadID,
                                                          limit: fields.limit, cursor: fields.cursor)
                guard !Task.isCancelled, canRespond, target.isAuthorized else { throw Issue.scope }
                result = try toolResult(name, object: encoded(page))
            } catch { result = Self.unavailableTool }
            return (200, json(["jsonrpc": "2.0", "id": request.id, "result": result]))
        }
    }

    private func respond(to request: RPCRequest) -> (status: Int, body: Data) {
        let id = request.id, param = request.parameters
        let result: [String: Any]
        switch request.method {
        case "initialize":
            guard let version = param["protocolVersion"] as? String, (1...64).contains(version.utf8.count) else {
                return (200, jsonError(id: id, code: -32602, message: "Missing protocol version"))
            }
            result = ["protocolVersion": LocalMCPHTTP.protocolVersion, "capabilities": ["tools": ["listChanged": false]],
                      "serverInfo": ["name": "xiaomei", "version": "1.0"]]
        case "ping": result = [:]
        case "tools/list":
            let allowsWrites = requests?.isAuthorized == true
            let allowsDiscovery = allowsWrites && friendSendReceipt != nil
            var tools = Self.tools
            let downloadAccess = allowsWrites && downloads?.isAuthorized == true
            tools.append(Self.mediaTool(canDownload: downloadAccess && selectedDownloadsEnabled))
            if !threads.isEmpty { tools.append(Self.mediaLookupTool()) }
            if archive?.isAuthorized == true {
                tools += Self.archiveTools
                tools.append(Self.mediaTool(archived: true, canDownload: downloadAccess && archiveDownloadsEnabled))
                tools.append(Self.mediaLookupTool(archived: true))
            }
            if includeGroupRosters { tools.append(Self.groupTool) }
            if includeSyncEvents { tools.append(Self.syncEventsTool) }
            if includeTasks { tools.append(Self.tasksTool) }
            if includeFriendRequests || allowsDiscovery {
                tools.append(Self.friendTool(canRead: includeFriendRequests, canAccept: includeFriendRequests && allowsWrites,
                                             canSend: allowsDiscovery))
            }
            if includeContacts || allowsDiscovery {
                tools.append(Self.contactsTool(canRead: includeContacts, canDiscover: allowsDiscovery,
                                               canRemove: includeContacts && allowsWrites))
            }
            if allowsWrites {
                tools += Self.requestTools
                if allowQueuedCancellation { tools.append(Self.cancelQueuedTextTool) }
                if includeReadUpdates { tools.append(Self.markReadTool) }
                if includeThreadPreferences { tools.append(Self.threadPreferencesTool) }
                if includeContactSettings { tools.append(Self.contactSettingsTool) }
                if includeGroupManagement { tools.append(Self.groupManagementTool(canAdd: includeContacts)) }
                if includeGroupCreation { tools.append(Self.groupCreationTool) }
                if fileUploads?.isAuthorized == true {
                    if allowFileUploads { tools.append(Self.uploadSendTool(.file)) }
                    if allowImageUploads { tools.append(Self.uploadSendTool(.image)) }
                    if allowVideoUploads { tools.append(Self.uploadSendTool(.video)) }
                    if allowVoiceUploads { tools.append(Self.uploadSendTool(.voice)) }
                }
                if voiceState != nil { tools.append(Self.voiceTool(canSelectMembers: includeGroupRosters)) }
            }
            if let shelf = savedStickers, shelf.isAuthorized {
                tools.append(Self.savedStickerTool(canEdit: allowsWrites && stickerReceipt != nil,
                                                   canShare: allowsWrites && shelf.allowBytes))
                if allowsWrites && !threads.isEmpty { tools.append(Self.savedStickerSendTool) }
            }
            result = ["tools": tools]
        case "tools/call":
            guard let name = param["name"] as? String,
                  param["arguments"] == nil || param["arguments"] is [String: Any] else {
                return (200, jsonError(id: id, code: -32602, message: "Invalid tool arguments"))
            }
            do {
                var attachments: [[String: Any]] = []
                let object = try call(name, args: param["arguments"] as? [String: Any] ?? [:], attachments: &attachments)
                guard permitted(), reader.isAuthorized else { throw Issue.scope }
                result = try toolResult(name, object: object, attachments: attachments)
            } catch {
                result = Self.unavailableTool
            }
        default:
            return (200, jsonError(id: id, code: -32601, message: "Method not available"))
        }
        return (200, json(["jsonrpc": "2.0", "id": id, "result": result]))
    }

    private static let unavailableTool: [String: Any] = ["isError": true,
        "content": [["type": "text", "text": "Tool unavailable or outside this grant."]]]

    private func toolResult(_ name: String, object input: [String: Any], attachments: [[String: Any]] = []) throws -> [String: Any] {
        var object = input
        if Self.archiveNames.contains(name) { object["scope"] = "account_archive" }
        let data = try JSONSerialization.data(withJSONObject: object)
        guard data.count <= 128 * 1024 else { throw Issue.arguments }
        return ["content": [["type": "text", "text": String(decoding: data, as: UTF8.self)]] + attachments]
    }

    private static func validID(_ value: Any) -> Bool {
        if let string = value as? String { return string.utf8.count <= 128 }
        if let number = value as? NSNumber, CFGetTypeID(number) != CFBooleanGetTypeID() {
            return number.doubleValue.isFinite && abs(number.doubleValue) <= 9_007_199_254_740_991 &&
                number.doubleValue.rounded(.towardZero) == number.doubleValue
        }
        return false
    }

    private static let tools: [[String: Any]] = {
        let string = ["type": "string"]
        let limit: [String: Any] = ["type": "integer", "minimum": 1, "maximum": 30]
        func tool(_ name: String, _ description: String, _ fields: [String: Any] = [:],
                  requires: [String] = ["accountId"]) -> [String: Any] {
            var properties = fields
            if requires.contains("accountId") { properties["accountId"] = string }
            return ["name": name, "description": description,
                    "annotations": ["readOnlyHint": true, "openWorldHint": false],
                    "inputSchema": ["type": "object", "properties": properties, "required": requires,
                                    "additionalProperties": false]]
        }
        return [
            tool("wechat_accounts", "Identify the single authorized local iPhone snapshot.", requires: []),
            tool("wechat_threads", "List authorized saved conversations.", ["search": string, "limit": limit, "cursor": string]),
            tool("wechat_messages", "List local previews in one granted thread. Use opaque IDs from wechat_threads.",
                 ["threadId": string, "limit": limit, "cursor": string], requires: ["accountId", "threadId"]),
            tool("wechat_history", "Read local history for the selected conversation using its threadId from wechat_threads.",
                 ["threadId": string, "limit": limit, "cursor": string], requires: ["accountId", "threadId"]),
            tool("wechat_search", "Find saved previews in one selected conversation using a threadId from wechat_threads.",
                 ["query": string, "threadId": string, "limit": limit, "cursor": string],
                 requires: ["accountId", "threadId", "query"]),
            tool("wechat_search_messages", "Search saved previews only within the grant.",
                 ["query": string, "threadId": string, "limit": limit, "cursor": string], requires: ["accountId", "query"]),
            tool("wechat_message", "Read an exact saved message and its quote state, using a messageId returned inside the grant. A separate iPhone permission also exposes web card details.",
                 ["messageId": string], requires: ["accountId", "messageId"]),
            tool("wechat_mentions", "Read verified group mention previews within the grant.",
                 ["query": string, "kind": ["type": "string", "enum": ["direct", "all"]], "limit": limit]),
            tool("wechat_keyword_push_status", "Read local delivery counts for authorized source conversations.", ["logLimit": limit]),
            tool("wechat_scheduled_summaries", "List local summary results generated entirely from granted conversations.", ["jobLimit": limit])
        ]
    }()

    private static let archiveNames: Set<String> = [
        "wechat_archive_threads", "wechat_archive_history", "wechat_archive_search",
        "wechat_archive_message", "wechat_archive_media", "wechat_archive_media_lookup"
    ]

    private static let syncEventsTool: [String: Any] = [
        "name": "wechat_events",
        "description": "Read retained sync events for selected conversations. Pass the last nextCursor to resume, or newest:true for a checkpoint without history. A saved cursor only works following a new grant for the same exact scope. Does not mark messages read.",
        "annotations": ["readOnlyHint": true, "openWorldHint": false],
        "inputSchema": ["type": "object", "properties": [
            "accountId": ["type": "string", "enum": ["iphone"]],
            "after": ["type": "string", "maxLength": LocalSyncReplayCursor.length],
            "newest": ["type": "boolean"],
            "limit": ["type": "integer", "minimum": 1, "maximum": 30]
        ] as [String: Any], "required": ["accountId"], "additionalProperties": false]
    ]

    private static let tasksTool: [String: Any] = [
        "name": "wechat_tasks",
        "description": "Inspect this iPhone's saved send receipts or current and recent download progress for one selected conversation. Read-only; never starts, cancels or retries a job.",
        "annotations": ["readOnlyHint": true, "openWorldHint": false],
        "inputSchema": ["type": "object", "properties": [
            "accountId": ["type": "string", "enum": ["iphone"]],
            "action": ["type": "string", "enum": ["list", "get"]],
            "threadId": ["type": "string", "maxLength": 36],
            "kind": ["type": "string", "enum": ["send", "download"]],
            "taskId": ["type": "string", "maxLength": 36],
            "limit": ["type": "integer", "minimum": 1, "maximum": 30]
        ] as [String: Any], "required": ["accountId", "action", "threadId"], "additionalProperties": false]
    ]

    private static let cancelQueuedTextTool: [String: Any] = [
        "name": "wechat_cancel_queued_text",
        "description": "Ask the iPhone owner to cancel one unsent local text task. Use a taskId from wechat_tasks in the same selected conversation and a stable idempotencyKey. Nothing is sent to WeChat.",
        "annotations": ["readOnlyHint": false, "destructiveHint": true, "idempotentHint": true, "openWorldHint": false],
        "inputSchema": ["type": "object", "properties": [
            "accountId": ["type": "string", "enum": ["iphone"]],
            "threadId": ["type": "string", "maxLength": 36],
            "taskId": ["type": "string", "maxLength": 36],
            "idempotencyKey": ["type": "string", "maxLength": 128]
        ] as [String: Any], "required": ["accountId", "threadId", "taskId", "idempotencyKey"], "additionalProperties": false]
    ]

    private static let archiveTools: [[String: Any]] = {
        let string = ["type": "string"]
        let page: [String: Any] = ["limit": ["type": "integer", "minimum": 1, "maximum": 30], "cursor": string]
        func tool(_ name: String, _ description: String, _ fields: [String: Any], _ required: [String]) -> [String: Any] {
            var props = fields
            props["accountId"] = string
            return ["name": name, "description": description,
                    "annotations": ["readOnlyHint": true, "openWorldHint": false],
                    "inputSchema": ["type": "object", "properties": props, "required": ["accountId"] + required,
                                    "additionalProperties": false]]
        }
        return [
            tool("wechat_archive_threads", "List retained conversations in the optional iPhone archive grant.",
                 page.merging(["query": string]) { old, _ in old }, []),
            tool("wechat_archive_history", "Read one retained archive conversation using a threadId from wechat_archive_threads.",
                 page.merging(["threadId": string]) { old, _ in old }, ["threadId"]),
            tool("wechat_archive_search", "Search retained archive messages; threadId optionally confines the search to one archive conversation.",
                 page.merging(["threadId": string, "query": string]) { old, _ in old }, ["query"]),
            tool("wechat_archive_message", "Read one retained message by an archive messageId, never a selected-conversation ID.",
                 ["messageId": string], ["messageId"]),
        ]
    }()

    private static func mediaLookupTool(archived: Bool = false) -> [String: Any] {
        let ids: [String: Any] = ["type": "array", "minItems": 1, "maxItems": LocalArchiveReader.MediaLookup.limit,
                                 "uniqueItems": true, "items": ["type": "string", "format": "uuid"]]
        return ["name": archived ? "wechat_archive_media_lookup" : "wechat_media_lookup",
                "description": "Inspect attachment versions and current cache status for up to 40 messages in order. Use message IDs from this exact grant. Metadata only; never returns bytes or starts a download.",
                "annotations": ["readOnlyHint": true, "openWorldHint": false],
                "inputSchema": ["type": "object", "properties": ["accountId": ["type": "string"], "messageIds": ids],
                                "required": ["accountId", "messageIds"], "additionalProperties": false]]
    }

    private static func mediaTool(archived: Bool = false, canDownload: Bool) -> [String: Any] {
        let string = ["type": "string"]
        var properties: [String: Any] = ["accountId": string, "messageId": string, "variant": string,
                                         "includeBytes": ["type": "boolean"], "quote": ["type": "boolean"]]
        properties["quality"] = ["type": "string", "enum": LocalMediaStatus.Quality.allCases.map(\.rawValue)]
        if canDownload {
            properties["download"] = ["type": "boolean"]
            properties["idempotencyKey"] = string
            properties["transferId"] = string
            properties["offset"] = ["type": "integer", "minimum": 0, "maximum": LocalMCPDownloadAsset.maximumBytes]
        }
        let description = canDownload ?
            "Inspect media (quote=true looks up the quoted source), or request a variant or quality with download=true and an idempotencyKey. The iPhone must approve the resolved representation. Poll xiaomei_request_status for transferId; use it with the same messageId to retrieve verified chunks." :
            "Inspect attachment status (quote=true looks up the quoted source). Explicit includeBytes may share a small verified cached copy if separately allowed. Cannot download."
        return ["name": archived ? "wechat_archive_media" : "wechat_media",
                "description": (archived ? "Use IDs from the archive grant. " : "") + description,
                "annotations": ["readOnlyHint": !canDownload, "openWorldHint": canDownload],
                "inputSchema": ["type": "object", "properties": properties, "required": ["accountId", "messageId"],
                                "additionalProperties": false]]
    }

    private static let groupTool: [String: Any] = [
        "name": "wechat_group_info",
        "description": "Read the cached roster for one granted group. Use the opaque groupId from wechat_threads. No refresh; missing members are unconfirmed.",
        "annotations": ["readOnlyHint": true, "openWorldHint": false],
        "inputSchema": [
            "type": "object",
            "required": ["accountId", "groupId"],
            "additionalProperties": false,
            "properties": [
                "accountId": ["type": "string"],
                "groupId": ["type": "string", "maxLength": 36],
                "search": ["type": "string", "maxLength": 256],
                "cursor": ["type": "string", "maxLength": 36],
                "memberId": ["type": "string", "maxLength": 32],
                "limit": ["type": "integer", "minimum": 1, "maximum": 30]
            ] as [String: Any]
        ]
    ]

    private static func contactsTool(canRead: Bool, canDiscover: Bool, canRemove: Bool) -> [String: Any] {
        var actions = canRead ? ["list", "find", "get", "lookup"] : []
        if canDiscover { actions.append("search") }
        if canRemove { actions.append("remove") }
        if canDiscover || canRemove { actions.append("status") }
        return [
            "name": "wechat_contacts",
            "description": "List or find cached contacts, or get/lookup opaque ids from this grant. Search proposes a live exact WeChat ID lookup. Remove proposes a deletion of one opaque id with an idempotencyKey. Live actions need approval on the iPhone; poll status with the requestId, or the removal idempotencyKey.",
            "annotations": ["readOnlyHint": !canDiscover && !canRemove,
                            "destructiveHint": canRemove, "openWorldHint": canDiscover || canRemove],
            "inputSchema": [
                "type": "object", "required": ["accountId", "action"], "additionalProperties": false,
                "properties": [
                    "accountId": ["type": "string"],
                    "action": ["type": "string", "enum": actions],
                    "query": ["type": "string", "maxLength": 512],
                    "id": ["type": "string", "maxLength": 36],
                    "ids": ["type": "array", "items": ["type": "string", "maxLength": 36],
                            "minItems": 1, "maxItems": 2, "uniqueItems": true],
                    "cursor": ["type": "string", "maxLength": 36],
                    "limit": ["type": "integer", "minimum": 1, "maximum": 30],
                    "requestId": ["type": "string", "maxLength": 36],
                    "idempotencyKey": ["type": "string", "maxLength": 128]
                ] as [String: Any]
            ]
        ]
    }

    private static func voiceTool(canSelectMembers: Bool) -> [String: Any] {
        let actions = ["status", "dial", "answer", "decline", "conference_join", "hangup"] +
            (canSelectMembers ? ["conference_start", "invite"] : [])
        return [
            "name": "wechat_call",
            "description": "Check voice status for a granted thread, or request a call action for review on the iPhone. Answer and decline require the current incomingId from status for the same thread. Use memberIds from wechat_group_info for group start/invite and a stable idempotencyKey for every action except status. Phone approval is not evidence of connection.",
            "annotations": ["destructiveHint": true, "openWorldHint": true],
            "inputSchema": [
                "type": "object", "required": ["accountId", "action", "threadId"], "additionalProperties": false,
                "properties": [
                    "accountId": ["type": "string"],
                    "action": ["type": "string", "enum": actions],
                    "threadId": ["type": "string", "maxLength": 36],
                    "incomingId": ["type": "string", "maxLength": 36],
                    "memberIds": ["type": "array", "items": ["type": "string", "maxLength": 32],
                                  "minItems": 1, "maxItems": GroupVoiceSelection.limit, "uniqueItems": true],
                    "idempotencyKey": ["type": "string", "maxLength": 128]
                ] as [String: Any]
            ]
        ]
    }

    private static func savedStickerTool(canEdit: Bool, canShare: Bool) -> [String: Any] {
        var actions = ["list", "get"]
        if canEdit { actions += ["add", "move", "remove", "status"] }
        if canShare { actions += ["prepare", "preview", "download"] }
        return [
            "name": "wechat_stickers",
            "description": "Read the authorized Saved snapshot. Move/remove require stickerId and revision (afterId null moves to first). Add takes an exact granted messageId or preparationId. Prepare asks the owner to pick and edit media on the iPhone. Preview/download take one stickerId or preparationId; Saved originals need separate owner approval. Download returns bounded original-byte chunks, not a server path. Use a stable idempotencyKey for proposals.",
            "annotations": ["readOnlyHint": !canEdit && !canShare, "destructiveHint": canEdit, "openWorldHint": canEdit || canShare],
            "inputSchema": [
                "type": "object", "required": ["accountId", "action"], "additionalProperties": false,
                "properties": [
                    "accountId": ["type": "string"],
                    "action": ["type": "string", "enum": actions],
                    "stickerId": ["type": "string", "maxLength": 36],
                    "revision": ["type": "string", "maxLength": 36],
                    "afterId": ["type": ["string", "null"], "maxLength": 36],
                    "messageId": ["type": "string", "maxLength": 36],
                    "preparationId": ["type": "string", "maxLength": 36],
                    "offset": ["type": "integer", "minimum": 0, "maximum": StickerFrames.receiveLimit],
                    "limit": ["type": "integer", "minimum": 1, "maximum": 30],
                    "idempotencyKey": ["type": "string", "maxLength": 128]
                ] as [String: Any]
            ]
        ]
    }

    private static func friendTool(canRead: Bool, canAccept: Bool, canSend: Bool) -> [String: Any] {
        var actions = canRead ? ["list", "get"] : []
        if canAccept { actions += ["accept"] }
        if canSend { actions += ["send"] }
        if canAccept || canSend { actions += ["status"] }
        return [
            "name": "wechat_contact_request",
            "description": "Read local friend requests where permitted, or propose a friend change for approval on the iPhone.",
            "annotations": ["readOnlyHint": !canAccept && !canSend, "openWorldHint": canAccept || canSend],
            "inputSchema": [
                "type": "object", "required": ["accountId", "action"], "additionalProperties": false,
                "properties": [
                    "accountId": ["type": "string"],
                    "action": ["type": "string", "enum": actions],
                    "id": ["type": "string", "maxLength": 36],
                    "operationId": ["type": "string", "maxLength": 36],
                    "recipientRef": ["type": "string", "maxLength": 36],
                    "message": ["type": "string", "maxLength": 4096],
                    "idempotencyKey": ["type": "string", "maxLength": 128],
                    "direction": ["type": "string", "enum": ["all", "incoming", "outgoing"]],
                    "actionable": ["type": "boolean"],
                    "query": ["type": "string", "maxLength": 256],
                    "limit": ["type": "integer", "minimum": 1, "maximum": 30],
                    "cursor": ["type": "string", "maxLength": 36]
                ] as [String: Any]
            ]
        ]
    }

    private static let requestTools: [[String: Any]] = {
        func tool(_ name: String, _ description: String, fields: [String: String], required: [String],
                  options: [String: Any] = [:]) -> [String: Any] {
            var properties = fields.mapValues { ["type": $0] as Any }
            properties["accountId"] = ["type": "string"]
            for (field, schema) in options { properties[field] = schema }
            return ["name": name, "description": description,
                    "inputSchema": ["type": "object", "properties": properties, "required": ["accountId"] + required,
                                    "additionalProperties": false]]
        }
        return [
            tool("wechat_send_text", "Request an exact text send, optionally quoting a message in the same conversation. Group mentions require the group-roster grant; use member IDs from wechat_group_info or request mentionEveryone where permitted. Nothing is sent before iPhone approval.",
                 fields: ["threadId": "string", "text": "string", "idempotencyKey": "string"],
                 required: ["threadId", "text", "idempotencyKey"],
                 options: ["replyTo": ["type": "string", "maxLength": 36],
                           "mentionMemberIds": ["type": "array", "minItems": 1, "maxItems": 128, "uniqueItems": true,
                                                "items": ["type": "string", "maxLength": 32]],
                           "mentionEveryone": ["type": "boolean"]]),
            tool("wechat_send_share", "Request a link card in a granted conversation. iPhone approval is required; no page or thumbnail is opened for review.",
                 fields: ["threadId": "string", "title": "string", "url": "string", "description": "string",
                          "thumbnailUrl": "string", "idempotencyKey": "string"],
                 required: ["threadId", "title", "url", "idempotencyKey"]),
            tool("wechat_recall", "Request recall of one eligible own send. Supply either a scoped messageId or an accepted text/share requestId. Requires iPhone approval.",
                 fields: ["messageId": "string", "requestId": "string"], required: []),
            tool("wechat_scheduled_summary_run", "Request a summary preview. sendNow asks for a second approval after generation.",
                 fields: ["ruleId": "string", "sendNow": "boolean", "idempotencyKey": "string"], required: ["ruleId"]),
            tool("xiaomei_request_status", "Resolve the status of a request within this grant.",
                 fields: ["requestId": "string"], required: ["requestId"])
        ]
    }()

    private static let savedStickerSendTool: [String: Any] = [
        "name": "wechat_send_sticker",
        "description": "Request sending one saved GIF sticker to a selected conversation. The iPhone owner previews the exact original and approves. Use an opaque stickerId from wechat_stickers and a stable idempotencyKey. No sticker bytes are exposed.",
        "inputSchema": ["type": "object", "additionalProperties": false,
            "required": ["accountId", "threadId", "stickerId", "idempotencyKey"],
            "properties": [
                "accountId": ["type": "string", "enum": ["iphone"]],
                "threadId": ["type": "string", "maxLength": 36],
                "stickerId": ["type": "string", "maxLength": 36],
                "idempotencyKey": ["type": "string", "maxLength": 128]
            ] as [String: Any]]
    ]

    private static let markReadTool: [String: Any] = [
        "name": "wechat_mark_read",
        "description": "Request a read notification for one selected conversation through the exact boundary returned by status. Phone approval is required; a new message invalidates the boundary. Reading or replaying history does not mark it read.",
        "inputSchema": ["type": "object", "additionalProperties": false,
            "required": ["accountId", "threadId", "action"],
            "properties": [
                "accountId": ["type": "string", "enum": ["iphone"]],
                "action": ["type": "string", "enum": ["status", "request"]],
                "threadId": ["type": "string", "maxLength": 36],
                "boundaryId": ["type": "string", "maxLength": 36]
            ] as [String: Any]]
    ]

    private static let threadPreferencesTool: [String: Any] = [
        "name": "wechat_thread_preferences",
        "description": "Read cached pin and mute settings or propose a change for one selected conversation. The iPhone owner must first check the current WeChat settings and then approve the exact change.",
        "inputSchema": ["type": "object", "additionalProperties": false,
            "required": ["accountId", "threadId", "action"],
            "properties": [
                "accountId": ["type": "string", "enum": ["iphone"]],
                "action": ["type": "string", "enum": ["status", "request"]],
                "threadId": ["type": "string", "maxLength": 36],
                "kind": ["type": "string", "enum": ["pin", "mute"]],
                "value": ["type": "boolean"],
                "idempotencyKey": ["type": "string", "maxLength": 128]
            ] as [String: Any]]
    ]

    private static let contactSettingsTool: [String: Any] = [
        "name": "wechat_contact_settings",
        "description": "Propose a remark or a single privacy setting for one authorized ordinary contact. On iPhone, the owner first reads the current WeChat value and then confirms the change. Existing remarks and privacy values are not returned.",
        "inputSchema": ["type": "object", "additionalProperties": false,
            "required": ["accountId", "action", "contactId", "idempotencyKey"],
            "properties": [
                "accountId": ["type": "string", "enum": ["iphone"]],
                "action": ["type": "string", "enum": ["remark", "privacy"]],
                "contactId": ["type": "string", "maxLength": 36],
                "remark": ["type": "string", "maxLength": 256],
                "field": ["type": "string", "enum": ["chats_only", "hide_my_posts", "hide_their_posts"]],
                "value": ["type": "boolean"],
                "idempotencyKey": ["type": "string", "maxLength": 128]
            ] as [String: Any]]
    ]

    private static func groupManagementTool(canAdd: Bool) -> [String: Any] {
        let actions = GroupChangeKind.allCases.filter { canAdd || $0 != .add }.map(\.rawValue)
        var properties: [String: Any] = [
            "accountId": ["type": "string", "enum": ["iphone"]],
            "action": ["type": "string", "enum": actions],
            "groupId": ["type": "string", "maxLength": 36],
            "name": ["type": "string", "maxLength": 512],
            "memberIds": ["type": "array", "minItems": 1, "maxItems": 40, "uniqueItems": true,
                          "items": ["type": "string", "maxLength": 32]],
            "idempotencyKey": ["type": "string", "maxLength": 128]
        ]
        if canAdd {
            properties["contactIds"] = ["type": "array", "minItems": 1, "maxItems": 40, "uniqueItems": true,
                                        "items": ["type": "string", "maxLength": 36]]
        }
        return [
            "name": "wechat_manage_group",
            "description": "Propose a change to a selected group. The iPhone owner reads the latest group information and separately approves the change. Use group and member IDs from wechat_group_info; adding members requires contact IDs from wechat_contacts.",
            "annotations": ["destructiveHint": true, "openWorldHint": true],
            "inputSchema": ["type": "object", "additionalProperties": false,
                "required": ["accountId", "action", "groupId", "idempotencyKey"], "properties": properties]
        ]
    }

    private static let groupCreationTool: [String: Any] = [
        "name": "wechat_create_group",
        "description": "Propose a new group with 2 to 40 contacts from wechat_contacts. The iPhone owner reviews the exact list and approves. The new group is not added to the grant, and the same idempotencyKey cannot create it again.",
        "annotations": ["destructiveHint": true, "openWorldHint": true, "idempotentHint": true],
        "inputSchema": ["type": "object", "additionalProperties": false,
            "required": ["accountId", "contactIds", "idempotencyKey"],
            "properties": [
                "accountId": ["type": "string", "enum": ["iphone"]],
                "contactIds": ["type": "array", "minItems": 2, "maxItems": 40, "uniqueItems": true,
                               "items": ["type": "string", "maxLength": 36]],
                "name": ["type": "string", "maxLength": 512],
                "idempotencyKey": ["type": "string", "maxLength": 128]
            ] as [String: Any]]
    ]

    private static func uploadSendTool(_ media: LocalMCPUploadMedia) -> [String: Any] {
        var fields: [String: Any] = [
            "accountId": ["type": "string", "enum": ["iphone"]],
            "action": ["type": "string", "enum": ["begin", "append", "status", "send", "discard"]],
            "threadId": ["type": "string", "maxLength": 36],
            "name": ["type": "string", "maxLength": 255],
            "byteCount": ["type": "integer", "minimum": 1, "maximum": MCPFileIdentity.maximumBytes],
            "sha256": ["type": "string", "pattern": "^[0-9a-f]{64}$"],
            "idempotencyKey": ["type": "string", "maxLength": 128],
            "uploadId": ["type": "string", "maxLength": 36],
            "offset": ["type": "integer", "minimum": 0, "maximum": MCPFileIdentity.maximumBytes],
            "data": ["type": "string", "maxLength": ((LocalMCPFileUploads.chunkBytes + 2) / 3) * 4]
        ]
        let description: String
        switch media {
        case .file:
            description = "Stage an original file for one selected conversation in bounded base64 chunks. Begin with name, byteCount, SHA-256 and a stable idempotencyKey; append at the nextOffset. The send action verifies the complete file and queues iPhone approval, not a network submission."
        case .image:
            fields["quality"] = ["type": "string", "enum": ["standard", "original"], "default": "standard"]
            description = "Stage an image for one selected conversation. Begin with name, byteCount, SHA-256, idempotencyKey and optional quality. Append base64 at nextOffset. Send queues on-iPhone preview and approval, not a network submission."
        case .video:
            fields["quality"] = ["type": "string", "enum": ["normal", "original"], "default": "normal"]
            description = "Stage a video for one selected conversation. Begin with name, byteCount, SHA-256, idempotencyKey and optional quality. Append base64 at nextOffset. Send queues on-iPhone playback and approval, not a network submission."
        case .voice:
            description = "Stage audio for native voice notes in one selected conversation. Upload verified chunks; then the iPhone owner previews the audio and approves all parts. Query the stable key for confirmedParts and totalParts without replay."
        }
        return [
            "name": media.toolName,
            "description": description,
            "inputSchema": ["type": "object", "additionalProperties": false,
                            "required": ["accountId", "action"], "properties": fields]
        ]
    }

    @MainActor
    private struct ToolArguments {
        let args: [String: Any]

        init(_ args: [String: Any]) { self.args = args }

        func fields(_ names: Set<String>) throws {
            guard Set(args.keys).isSubset(of: names.union(["accountId"])) else { throw Issue.arguments }
        }
        func string(_ key: String, limit: Int = 256) throws -> String? {
            guard let value = args[key] else { return nil }
            guard let text = value as? String, (1...limit).contains(text.utf8.count), !text.utf8.contains(0)
            else { throw Issue.arguments }
            return text
        }
        func count(_ key: String = "limit") throws -> Int {
            guard let value = args[key] else { return 20 }
            guard let number = value as? NSNumber, LocalMCPService.validID(number),
                  (1...30).contains(number.doubleValue) else { throw Issue.arguments }
            return number.intValue
        }
    }

    private enum MessageReadTool {
        case history
        case search(threadRequired: Bool)

        init?(_ name: String) {
            switch name {
            case "wechat_messages", "wechat_history", "wechat_archive_history": self = .history
            case "wechat_search_messages", "wechat_search", "wechat_archive_search": self = .search(threadRequired: name == "wechat_search")
            default: return nil
            }
        }

        @MainActor
        func arguments(_ input: ToolArguments) throws -> (query: String?, threadID: String?, limit: Int, cursor: String?) {
            let query: String?, thread: String?
            switch self {
            case .history:
                try input.fields(["threadId", "limit", "cursor"])
                guard let id = try input.string("threadId", limit: 36) else { throw Issue.arguments }
                query = nil
                thread = id
            case .search(let threadRequired):
                try input.fields(["query", "threadId", "limit", "cursor"])
                guard let term = try input.string("query") else { throw Issue.arguments }
                query = term
                thread = try input.string("threadId", limit: 36)
                guard !threadRequired || thread != nil else { throw Issue.arguments }
            }
            return try (query, thread, input.count(), input.string("cursor", limit: 36))
        }
    }

    private func admittedReader(_ name: String, account: Any?) throws -> LocalArchiveReader {
        guard account as? String == Self.alias,
              let target = Self.archiveNames.contains(name) ? archive : reader,
              target.isAuthorized, permitted() else { throw Issue.scope }
        return target
    }

    private func call(_ name: String, args: [String: Any], attachments: inout [[String: Any]]) throws -> [String: Any] {
        if name == "wechat_accounts" {
            guard reader.isAuthorized, permitted() else { throw Issue.scope }
            guard args.isEmpty else { throw Issue.arguments }
            return ["items": [["id": Self.alias, "status": "connected", "coverage": "local_only"]]]
        }
        let archived = Self.archiveNames.contains(name)
        let reader = try admittedReader(name, account: args["accountId"])
        let input = ToolArguments(args)
        if let kind = MessageReadTool(name) {
            let fields = try kind.arguments(input)
            switch kind {
            case .history:
                guard let thread = fields.threadID else { throw Issue.arguments }
                return try encoded(reader.history(threadId: thread, limit: fields.limit, cursor: fields.cursor))
            case .search:
                guard let query = fields.query else { throw Issue.arguments }
                return try encoded(reader.search(query, threadId: fields.threadID, limit: fields.limit, cursor: fields.cursor))
            }
        }
        func fields(_ names: Set<String>) throws { try input.fields(names) }
        func string(_ key: String, limit: Int = 256) throws -> String? { try input.string(key, limit: limit) }
        func count(_ key: String = "limit") throws -> Int { try input.count(key) }

        switch name {
        case "wechat_cancel_queued_text":
            try fields(["threadId", "taskId", "idempotencyKey"])
            guard allowQueuedCancellation, let requests, requests.isAuthorized,
                  let token = try string("threadId", limit: 36), let thread = reader.authorizedThreadID(for: token),
                  let raw = try string("taskId", limit: 36), let id = UUID(uuidString: raw),
                  case .send(let message)? = taskKeys[id], message.threadID == thread
            else { throw Issue.scope }
            guard let key = try string("idempotencyKey", limit: 128),
                  LocalMCPRequests.validKey(key) else { throw Issue.arguments }
            if let prior = requests.queuedCancellationStatus(key: key) {
                guard case .cancelQueuedText(let target) = prior.payload, target.key == message
                else { throw LocalMCPRequests.Issue.conflict }
                return requestResult(prior)
            }
            guard let target = store.queuedTextCancellation(message, in: thread) else { throw Issue.scope }
            return try requestResult(requests.stage(.cancelQueuedText(target), key: key))
        case "wechat_tasks":
            guard includeTasks, let token = try string("threadId", limit: 36),
                  let thread = reader.authorizedThreadID(for: token), let action = try string("action", limit: 4)
            else { throw Issue.scope }
            if action == "list" {
                try fields(["action", "threadId", "kind", "limit"])
                let limit = try count()
                let rows: [[String: Any]]
                switch try string("kind", limit: 8) {
                case "send":
                    rows = store.localSendTasks(in: thread).prefix(limit).map { sendTask($0, threadID: token) }
                case "download":
                    rows = try scopedDownloads(in: thread).prefix(limit).map { downloadTask($0, threadID: token) }
                default: throw Issue.arguments
                }
                return ["items": rows, "coverage": "local_only"]
            }
            guard action == "get" else { throw Issue.arguments }
            try fields(["action", "threadId", "taskId"])
            guard let raw = try string("taskId", limit: 36), let id = UUID(uuidString: raw),
                  let key = taskKeys[id], key.thread == thread else { throw Issue.scope }
            let item: [String: Any]
            switch key {
            case .send(let target):
                guard let row = store.localSendTasks(in: thread).first(where: { $0.key == target })
                else { throw Issue.scope }
                item = sendTask(row, threadID: token)
            case .download(let target):
                guard let row = try scopedDownloads(in: thread).first(where: { $0.id == target })
                else { throw Issue.scope }
                item = downloadTask(row, threadID: token)
            }
            return ["item": item, "coverage": "local_only"]
        case "wechat_send_file", "wechat_send_image", "wechat_send_video", "wechat_send_voice":
            let media: LocalMCPUploadMedia
            switch name {
            case "wechat_send_file": media = .file
            case "wechat_send_image": media = .image
            case "wechat_send_video": media = .video
            default: media = .voice
            }
            let enabled = switch media {
            case .file: allowFileUploads
            case .image: allowImageUploads
            case .video: allowVideoUploads
            case .voice: allowVoiceUploads
            }
            guard let requests, requests.isAuthorized, let fileUploads, fileUploads.isAuthorized,
                  enabled,
                  let action = try string("action", limit: 7) else { throw Issue.scope }
            requests.expire()
            fileUploads.releaseInactiveReview(requests.currentID)
            if action == "begin" {
                let beginFields: Set<String> = ["action", "threadId", "name", "byteCount", "sha256", "idempotencyKey"]
                try fields(media == .image || media == .video ? beginFields.union(["quality"]) : beginFields)
                guard let thread = try string("threadId", limit: 36), let recipient = reader.authorizedThreadID(for: thread),
                      ShortcutDraftInbox.validRecipient(recipient, account: store.snapshot.account),
                      let name = try string("name", limit: 255), let digest = try string("sha256", limit: 64),
                      let length = args["byteCount"] as? NSNumber, Self.validID(length),
                      length.doubleValue >= 1 && length.doubleValue <= Double(MCPFileIdentity.maximumBytes),
                      let identity = MCPFileIdentity(name: name, count: length.intValue, sha256: digest),
                      let key = try string("idempotencyKey", limit: 128), LocalMCPRequests.validKey(key)
                else { throw Issue.arguments }
                let operationKind: LocalMCPRequests.OperationKind = switch media {
                case .file: .sendFile
                case .image: .sendImage
                case .video: .sendVideo
                case .voice: .sendVoice
                }
                let operation = LocalMCPRequests.operation(account: store.snapshot.account, key: key, kind: operationKind)
                let kind: LocalMCPUploadKind
                let receipt: DemoStore.MCPMediaReceipt
                switch media {
                case .image:
                    guard let quality = MCPPictureQuality(rawValue: try string("quality", limit: 8) ?? "standard")
                    else { throw Issue.arguments }
                    kind = .image(quality)
                    receipt = store.mcpPictureReceipt(operation: operation, to: recipient, identity: identity, quality: quality)
                case .video:
                    guard let quality = VideoKind(mcpQuality: try string("quality", limit: 8) ?? "normal")
                    else { throw Issue.arguments }
                    kind = .video(quality)
                    receipt = store.mcpVideoReceipt(operation: operation, to: recipient, identity: identity, quality: quality)
                case .voice:
                    kind = .voice
                    switch store.mcpVoiceReceipt(operation: operation, to: recipient, identity: identity) {
                    case .conflict: throw Issue.arguments
                    case .recorded(let result):
                        let status = LocalMCPRequests.Phase.voiceBatch(result)
                        return ["action": "send_voice", "status": status.rawValue, "submitted": status == .accepted,
                                "existingReceipt": true, "retryable": false, "confirmedParts": result.confirmed, "totalParts": result.total]
                    case .absent: receipt = .absent
                    }
                case .file:
                    kind = .file
                    receipt = store.mcpFileReceipt(operation: operation, to: recipient, identity: identity)
                }
                switch receipt {
                case .conflict: throw Issue.arguments
                case .recorded(let phase):
                    return ["action": kind.sendAction, "status": LocalMCPRequests.Phase.delivery(phase).rawValue,
                            "submitted": phase == .accepted, "existingReceipt": true, "retryable": false]
                case .absent:
                    guard let selection = fileUploads.begin(recipient: recipient, identity: identity, operation: operation, kind: kind)
                    else { throw Issue.scope }
                    return uploadStatus(selection, in: fileUploads)
                }
            }
            guard let token = try string("uploadId", limit: 36), let id = UUID(uuidString: token),
                  let selection = fileUploads.selection, selection.uploadID == id,
                  selection.kind.media == media,
                  threads.contains(selection.recipient), store.canReadLocalThread(selection.recipient)
            else { throw Issue.scope }
            switch action {
            case "append":
                try fields(["action", "uploadId", "offset", "data"])
                guard let offset = args["offset"] as? NSNumber, Self.validID(offset),
                      offset.doubleValue >= 0 && offset.doubleValue <= Double(selection.identity.count),
                      let encoded = try string("data", limit: ((LocalMCPFileUploads.chunkBytes + 2) / 3) * 4),
                      let bytes = Data(base64Encoded: encoded),
                      fileUploads.append(bytes, at: offset.intValue, to: id) else { throw Issue.arguments }
                return uploadStatus(selection, in: fileUploads)
            case "status":
                try fields(["action", "uploadId"])
                return uploadStatus(selection, in: fileUploads)
            case "discard":
                try fields(["action", "uploadId"])
                guard fileUploads.discard(id) else { throw Issue.scope }
                return ["status": "discarded", "submitted": false]
            case "send":
                try fields(["action", "uploadId"])
                guard fileUploads.verify(selection) else { throw Issue.arguments }
                let pending = try requests.stage(.sendFile(selection), key: selection.operation)
                guard fileUploads.bind(pending.id, to: selection) else { throw Issue.scope }
                return requestResult(pending)
            default:
                throw Issue.arguments
            }
        case "wechat_create_group":
            try fields(["contactIds", "name", "idempotencyKey"])
            guard includeGroupCreation, let requests, requests.isAuthorized,
                  let ids = args["contactIds"] as? [String], (2...40).contains(ids.count),
                  ids.allSatisfy({ $0.utf8.count == 36 }),
                  let key = try string("idempotencyKey", limit: 128), LocalMCPRequests.validKey(key)
            else { throw Issue.scope }
            let name = args["name"] as? String == "" ? "" : try string("name", limit: 512) ?? ""
            guard name == name.trimmingCharacters(in: .whitespacesAndNewlines) else { throw Issue.arguments }
            let members = try ids.map(reader.authorizedContact)
            let draft = GroupCreationDraft(members: members, name: name)
            guard draft.isValid(own: store.snapshot.account) else { throw Issue.arguments }
            let operation = LocalMCPRequests.operation(account: store.snapshot.account, key: key, kind: .createGroup)
            switch store.mcpGroupCreationReceipt(operation: operation, draft: draft) {
            case .conflict: throw Issue.arguments
            case .recorded(let status):
                return ["action": "create_group", "status": LocalMCPRequests.Phase.groupCreation(status).rawValue,
                        "existingReceipt": true, "retryable": false, "submitted": status == .created]
            case .absent:
                guard members.allSatisfy(store.canMessageIdentity), !store.isGroupCreationHeld(draft) else { throw Issue.scope }
                return try requestResult(requests.stage(.createGroup(draft, operation: operation), key: key))
            }
        case "wechat_manage_group":
            guard includeGroupManagement, let requests, requests.isAuthorized,
                  let action = try string("action", limit: 24), let kind = GroupChangeKind(rawValue: action),
                  let token = try string("groupId", limit: 36), let room = reader.authorizedThreadID(for: token),
                  let key = try string("idempotencyKey", limit: 128), LocalMCPRequests.validKey(key),
                  store.knownGroupChat(room) != nil else { throw Issue.scope }
            let common: Set<String> = ["action", "groupId", "idempotencyKey"]
            let change: GroupChange
            switch kind {
            case .rename, .myName:
                try fields(common.union(["name"]))
                guard let name = args["name"] as? String, name.utf8.count <= 512,
                      name.trimmingCharacters(in: .whitespacesAndNewlines) == name, !name.utf8.contains(0)
                else { throw Issue.arguments }
                change = .init(kind, room: room, name: name)
            case .add:
                try fields(common.union(["contactIds"]))
                guard includeContacts, let ids = args["contactIds"] as? [String], (1...40).contains(ids.count),
                      ids.allSatisfy({ $0.utf8.count == 36 }) else { throw Issue.scope }
                change = try .init(kind, room: room, members: ids.map(reader.authorizedContact))
            case .remove:
                try fields(common.union(["memberIds"]))
                guard let ids = args["memberIds"] as? [String], (1...40).contains(ids.count) else { throw Issue.arguments }
                change = try .init(kind, room: room, members: reader.authorizedGroupMembers(ids, in: room))
            case .clearAnnouncement, .leave:
                try fields(common)
                change = .init(kind, room: room)
            }
            guard change.isValid(own: store.snapshot.account) else { throw Issue.arguments }
            return try requestResult(requests.stage(.groupEdit(change), key: key))
        case "wechat_contact_settings":
            guard includeContactSettings, let requests, requests.isAuthorized,
                  let action = try string("action", limit: 7), let token = try string("contactId", limit: 36),
                  let key = try string("idempotencyKey", limit: 128), LocalMCPRequests.validKey(key)
            else { throw Issue.scope }
            let peer = try reader.authorizedContact(token)
            guard ContactRemarkSnapshot.validPeer(peer), store.contactRemovalAttempt(for: peer) == nil else { throw Issue.scope }
            let change: LocalMCPContactSetting
            switch action {
            case "remark":
                try fields(["action", "contactId", "idempotencyKey", "remark"])
                guard let desired = args["remark"] as? String, ContactRemarkSnapshot.validRemark(desired) else {
                    throw Issue.arguments
                }
                change = .remark(desired)
            case "privacy":
                try fields(["action", "contactId", "idempotencyKey", "field", "value"])
                guard let raw = try string("field", limit: 16), let field = LocalMCPContactSetting.Field(rawValue: raw),
                      let flag = args["value"] as? NSNumber, CFGetTypeID(flag) == CFBooleanGetTypeID()
                else { throw Issue.arguments }
                change = .privacy(field, flag.boolValue)
            default:
                throw Issue.arguments
            }
            return try requestResult(requests.stage(.contactSetting(peer: peer, change: change), key: key))
        case "wechat_thread_preferences":
            guard includeThreadPreferences, let requests, requests.isAuthorized,
                  let action = try string("action", limit: 7), let token = try string("threadId", limit: 36),
                  let thread = reader.authorizedThreadID(for: token), ThreadPreferences.validThread(thread) else { throw Issue.scope }
            if action == "status" {
                try fields(["action", "threadId"])
                var result: [String: Any] = ["status": "not_cached",
                    "pendingReadback": store.pendingThreadPreference(thread) != nil, "coverage": "local_only"]
                if let cached = store.threadPreferences(for: thread) {
                    result["status"] = "cached"
                    result["pinned"] = cached.pinned
                    result["muted"] = cached.muted
                    result["groupFolded"] = cached.groupFolded
                    result["canPin"] = cached.canPin
                    result["canMute"] = cached.canMute
                }
                return result
            }
            guard action == "request" else { throw Issue.arguments }
            try fields(["action", "threadId", "kind", "value", "idempotencyKey"])
            guard let name = try string("kind", limit: 4), let kind = ThreadPreferenceKind(rawValue: name),
                  let flag = args["value"] as? NSNumber, CFGetTypeID(flag) == CFBooleanGetTypeID(),
                  let key = try string("idempotencyKey", limit: 128), LocalMCPRequests.validKey(key)
            else { throw Issue.arguments }
            return try requestResult(requests.stage(.threadPreference(thread: thread, kind: kind, value: flag.boolValue), key: key))
        case "wechat_mark_read":
            guard includeReadUpdates, let requests, requests.isAuthorized,
                  let action = try string("action", limit: 7), let token = try string("threadId", limit: 36),
                  let thread = reader.authorizedThreadID(for: token) else { throw Issue.scope }
            switch action {
            case "status":
                try fields(["action", "threadId"])
                guard let boundary = store.conversationReadBoundary(thread) else {
                    readOffers.removeValue(forKey: thread)
                    return ["status": "unavailable", "localUnread": store.unread(in: thread)]
                }
                let offer = readOffers[thread].flatMap { $0.boundary == boundary ? $0 : nil }
                    ?? ReadOffer(boundary: boundary, token: UUID().uuidString)
                readOffers[thread] = offer
                var reply: [String: Any] = ["status": "ready", "boundaryId": offer.token,
                    "throughTime": boundary.throughTime, "localUnread": store.unread(in: thread)]
                if let prior = store.lastConversationRead(thread) {
                    reply["lastStatus"] = LocalMCPRequests.Phase.conversationRead(prior.status).rawValue
                    reply["lastThroughTime"] = prior.boundary.throughTime
                }
                return reply
            case "request":
                try fields(["action", "threadId", "boundaryId"])
                guard let id = try string("boundaryId", limit: 36), let offer = readOffers[thread],
                      offer.token == id, store.conversationReadBoundary(thread) == offer.boundary else { throw Issue.scope }
                if let prior = store.lastConversationRead(thread), prior.status != .notSubmitted,
                   prior.boundary.throughTime >= offer.boundary.throughTime {
                    return ["action": "mark_read", "status": LocalMCPRequests.Phase.conversationRead(prior.status).rawValue,
                            "throughTime": prior.boundary.throughTime, "submitted": prior.status == .accepted,
                            "existingReceipt": true, "retryable": false]
                }
                return try requestResult(requests.stage(.conversationRead(offer.boundary), key: id))
            default:
                throw Issue.arguments
            }
        case "wechat_events":
            guard includeSyncEvents else { throw Issue.scope }
            try fields(["after", "newest", "limit"])
            var newest = false
            if let raw = args["newest"] {
                guard let flag = raw as? NSNumber, CFGetTypeID(flag) == CFBooleanGetTypeID()
                else { throw Issue.arguments }
                newest = flag.boolValue
            }
            return try encoded(reader.syncEvents(after: string("after", limit: LocalSyncReplayCursor.length),
                                                 newest: newest, limit: count()))
        case "wechat_threads":
            try fields(["search", "limit", "cursor"])
            return try encoded(reader.threads(query: string("search") ?? "", limit: count(), cursor: string("cursor", limit: 36)))
        case "wechat_archive_threads":
            try fields(["query", "limit", "cursor"])
            return try encoded(reader.threads(query: string("query") ?? "", limit: count(), cursor: string("cursor", limit: 36)))
        case "wechat_message", "wechat_archive_message":
            try fields(["messageId"])
            guard let id = try string("messageId", limit: 36) else { throw Issue.arguments }
            var message = try encoded(reader.message(id))
            message["media"] = try encoded(reader.media(id))
            return message
        case "wechat_media_lookup", "wechat_archive_media_lookup":
            try fields(["messageIds"])
            guard archived || !threads.isEmpty, let ids = args["messageIds"] as? [String] else { throw Issue.arguments }
            return ["coverage": "cache_only", "items": try reader.mediaBatch(ids).map { try encoded($0) }]
        case "wechat_media", "wechat_archive_media":
            guard let id = try string("messageId", limit: 36) else { throw Issue.arguments }
            let downloadEnabled = archived ? archiveDownloadsEnabled : selectedDownloadsEnabled
            let scope: LocalMCPAttachmentSelection.Scope = archived ? .archive : .selected
            var quoted = false
            if let input = args["quote"] {
                guard let flag = input as? NSNumber, CFGetTypeID(flag) == CFBooleanGetTypeID(), flag.boolValue
                else { throw Issue.arguments }
                quoted = true
            }
            var download = false
            if let raw = args["download"] {
                guard let flag = raw as? NSNumber, CFGetTypeID(flag) == CFBooleanGetTypeID() else { throw Issue.arguments }
                download = flag.boolValue
            }
            let quality: LocalMediaStatus.Quality?
            if let raw = try string("quality", limit: 16) {
                guard let value = LocalMediaStatus.Quality(rawValue: raw), args["variant"] == nil
                else { throw Issue.arguments }
                quality = value
            } else { quality = nil }
            if quoted && !download {
                try fields(["messageId", "quote", "download", "quality"])
                guard let quote = try reader.quote(id) else {
                    return ["state": "not_quote", "messageId": id, "coverage": "local_only"]
                }
                var result: [String: Any] = ["state": quote.state, "messageId": id,
                                             "quote": try encoded(quote), "coverage": "local_only"]
                if let original = quote.originalMessageId {
                    result["originalMedia"] = try encoded(reader.media(original))
                }
                if let quality {
                    result["requestedQuality"] = quality.rawValue
                    if let candidate = quality.candidates(in: quote.embeddedVariants ?? []).first {
                        result["requestedVariant"] = candidate.rawValue
                    } else if quote.state == "embedded" { result["delivery"] = "unsupported_variant" }
                }
                return result
            }
            if let raw = try string("transferId", limit: 36) {
                try fields(["messageId", "transferId", "offset"])
                guard downloadEnabled, let downloads, let transfer = UUID(uuidString: raw),
                      let item = downloads.item(transfer), item.selection.messageID == id,
                      item.selection.scope == scope else { throw Issue.scope }
                guard stillOffers(item.selection) else { downloads.remove(transfer); throw Issue.scope }
                let asset = item.asset
                var offset = 0
                if let input = args["offset"] {
                    guard let number = input as? NSNumber, Self.validID(number),
                          (0..<Double(asset.bytes.count)).contains(number.doubleValue) else { throw Issue.arguments }
                    offset = number.intValue
                }
                let end = min(asset.bytes.count, offset + LocalMCPDownloadAsset.chunkSize)
                guard downloads.admitBytes(end - offset) else { return ["state": "grant_limit"] }
                let data = asset.bytes.subdata(in: offset..<end)
                attachments.append(["type": "resource", "resource": [
                    "uri": "xiaomei-transfer:\(raw)/\(offset)", "mimeType": asset.mime, "blob": data.base64EncodedString()
                ]])
                var result: [String: Any] = ["state": "ready", "messageId": id, "transferId": transfer.uuidString,
                    "variant": item.selection.variant.rawValue, "suggestedName": asset.name, "mimeType": asset.mime,
                    "representation": item.selection.variant.representation, "byteCount": asset.bytes.count,
                    "sha256": asset.sha256, "offset": offset, "chunkBytes": end - offset]
                if end < asset.bytes.count { result["nextOffset"] = end }
                if item.selection.isQuoted { result["source"] = "embedded_quote" }
                return result
            }
            let variant: LocalMediaStatus.Variant?
            if let requested = try string("variant", limit: 32) {
                guard let exact = LocalMediaStatus.Variant(rawValue: requested) else { throw Issue.arguments }
                variant = exact
            } else { variant = nil }
            if download {
                try fields(["messageId", "variant", "quality", "download", "idempotencyKey", "quote"])
                guard downloadEnabled, let downloads, downloads.isAuthorized, let requests, requests.isAuthorized,
                      variant != nil || quality != nil,
                      let key = try string("idempotencyKey", limit: 128), LocalMCPRequests.validKey(key),
                      let (_, message) = reader.original(id), let row = store.localReadMessage(message, thread: message.threadID)
                else { throw Issue.scope }
                let copies = quoted ? [] : try reader.media(id).copies
                let available = quoted ? store.quotedMedia(for: message)?.mediaVariants ?? [] : copies.map(\.variant)
                let resolved: LocalMediaStatus.Variant?
                if let variant { resolved = available.contains(variant) ? variant : nil }
                else if let quality {
                    let choices = quality.candidates(in: available)
                    let ready = Set(copies.filter { $0.state == .ready }.map(\.variant))
                    resolved = (quality == .best ? choices.first(where: ready.contains) : nil) ?? choices.first
                } else { resolved = nil }
                if resolved == nil, let quality { return ["state": "unsupported_variant", "requestedQuality": quality.rawValue] }
                guard let resolved,
                      let selection = LocalMCPAttachmentSelection(messageID: id, row: row, variant: resolved,
                                                                originalAvailable: true, quoted: quoted, scope: scope)
                else { throw Issue.scope }
                if !downloads.hasCapacity {
                    if let prior = requests.attachmentStatus(key: key), prior.payload == .downloadAttachment(selection) {
                        return requestResult(prior)
                    }
                    return ["state": "grant_limit"]
                }
                return try requestResult(requests.stage(.downloadAttachment(selection), key: key))
            }
            try fields(["messageId", "variant", "quality", "includeBytes", "download"])
            var includeBytes = false
            if let input = args["includeBytes"] {
                guard let flag = input as? NSNumber, CFGetTypeID(flag) == CFBooleanGetTypeID() else { throw Issue.arguments }
                includeBytes = flag.boolValue
            }
            let status = try reader.media(id)
            var result = try encoded(status)
            result["coverage"] = "cache_only"
            if let variant { result["requestedVariant"] = variant.rawValue }
            let candidates = quality?.candidates(in: status.copies.map(\.variant))
            if let quality {
                result["requestedQuality"] = quality.rawValue
                if let candidate = candidates?.first, quality != .best {
                    result["requestedVariant"] = candidate.rawValue
                }
            }
            guard includeBytes else { return result }
            guard let cachedMedia = archived ? cachedArchiveMedia : cachedMedia else { throw Issue.scope }
            guard let (_, key) = reader.original(id), let row = store.localReadMessage(key, thread: key.threadID) else {
                result["delivery"] = status.state == .recalled ? "recalled" : "not_cached"
                return result
            }
            let order: [LocalMediaStatus.Variant] = [.standardImage, .thumbnail, .originalPreview, .originalImage,
                                                     .standardVideo, .originalVideo, .file, .voice, .sticker, .channels, .channelsCover]
            let ready = Set(status.copies.filter { $0.state == .ready }.map(\.variant))
            if candidates?.isEmpty == true { result["delivery"] = "unsupported_variant"; return result }
            var delivery = "not_cached"
            for candidate in (variant.map { [$0] } ?? candidates ?? order) where ready.contains(candidate) {
                guard permitted(), reader.isAuthorized else { throw Issue.scope }
                switch cachedMedia(row, candidate) {
                case .missing: continue
                case .tooLarge: delivery = "too_large"; continue
                case .ready(let copy):
                    guard permitted(), reader.original(id)?.1 == key,
                          store.localReadMessage(key, thread: key.threadID) == row else { throw Issue.scope }
                    guard (1...LocalMCPMediaCopy.maximumBytes).contains(copy.bytes.count) else {
                        delivery = "too_large"; continue
                    }
                    guard copy.bytes.count <= Self.mediaGrantLimit - sharedMediaBytes else {
                        delivery = "grant_limit"; continue
                    }
                    sharedMediaBytes += copy.bytes.count
                    attachments.append(copy.block(messageId: id, variant: candidate))
                    result["delivery"] = "cached"
                    result["variant"] = candidate.rawValue
                    result["byteCount"] = copy.bytes.count
                    return result
                }
            }
            result["delivery"] = delivery
            return result
        case "wechat_group_info":
            guard includeGroupRosters else { throw Issue.scope }
            try fields(["groupId", "search", "limit", "cursor", "memberId"])
            guard let room = try string("groupId", limit: 36) else { throw Issue.arguments }
            let member = try string("memberId", limit: 32)
            if member != nil, args["search"] != nil || args["limit"] != nil || args["cursor"] != nil { throw Issue.arguments }
            return try encoded(reader.cachedGroup(threadId: room, search: string("search") ?? "", limit: count(),
                                                  cursor: string("cursor", limit: 36), memberId: member))
        case "wechat_stickers":
            guard let shelf = savedStickers, shelf.isAuthorized,
                  let action = try string("action", limit: 8) else { throw Issue.scope }
            let snapshot = shelf.snapshot
            if action == "list" {
                try fields(["action", "revision", "offset", "limit"])
                let revision = try string("revision", limit: 36)
                guard let snapshot else {
                    guard args["offset"] == nil, revision == nil else { throw Issue.arguments }
                    return ["state": "not_loaded", "coverage": "local_only"]
                }
                var offset = 0
                if let raw = args["offset"] {
                    guard let number = raw as? NSNumber, Self.validID(number),
                          (0...Double(snapshot.order.count)).contains(number.doubleValue)
                    else { throw Issue.arguments }
                    offset = number.intValue
                }
                guard (offset == 0 && revision == nil) || revision == snapshot.revision else { throw Issue.arguments }
                let end = min(snapshot.order.count, offset + (try count()))
                var page: [String: Any] = ["state": "available", "revision": snapshot.revision,
                    "count": snapshot.order.count, "items": (offset..<end).map(snapshot.item), "coverage": "local_only"]
                if end < snapshot.order.count { page["nextOffset"] = end }
                return page
            }
            if action == "get" {
                try fields(["action", "stickerId"])
                guard let snapshot, let token = try string("stickerId", limit: 36),
                      let index = snapshot.tokens.firstIndex(of: token) else { throw Issue.scope }
                return ["item": snapshot.item(index), "revision": snapshot.revision, "coverage": "local_only"]
            }
            if action == "prepare" || action == "preview" || action == "download" {
                guard shelf.allowBytes, let requests, requests.isAuthorized else { throw Issue.scope }
                if action == "prepare" {
                    try fields(["action", "idempotencyKey"])
                    guard let key = try string("idempotencyKey", limit: 128), LocalMCPRequests.validKey(key)
                    else { throw Issue.arguments }
                    return try requestResult(requests.stage(.stickerMedia(.prepare), key: key))
                }
                try fields(action == "preview" ? ["action", "stickerId", "preparationId", "idempotencyKey"]
                    : ["action", "stickerId", "preparationId", "idempotencyKey", "offset"])
                let sticker = try string("stickerId", limit: 36)
                let prepared = try string("preparationId", limit: 36)
                guard (sticker == nil) != (prepared == nil) else { throw Issue.arguments }
                var offset = 0
                if let raw = args["offset"] {
                    guard let number = raw as? NSNumber, Self.validID(number),
                          (0...Double(StickerFrames.receiveLimit)).contains(number.doubleValue) else { throw Issue.arguments }
                    offset = number.intValue
                }
                let key = try string("idempotencyKey", limit: 128)
                guard key.map(LocalMCPRequests.validKey) ?? true else { throw Issue.arguments }
                if let prepared, let asset = shelf.asset(.prepared(prepared)) {
                    return try stickerMedia(asset, id: prepared, preview: action == "preview", offset: offset,
                                            attachments: &attachments)
                }
                guard let sticker, let digest = snapshot?.digest(sticker) else { throw Issue.scope }
                if let asset = shelf.asset(.saved(sticker)) {
                    return try stickerMedia(asset, id: sticker, preview: action == "preview", offset: offset,
                                            attachments: &attachments)
                }
                guard offset == 0, action == "preview" || key != nil else { throw Issue.arguments }
                return try requestResult(requests.stage(.stickerMedia(.saved(token: sticker, digest: digest)),
                                                        key: key ?? ("media/" + sticker)))
            }
            guard let requests, requests.isAuthorized, let stickerReceipt,
                  let key = try string("idempotencyKey", limit: 128), LocalMCPRequests.validKey(key)
            else { throw Issue.scope }
            let operation = LocalMCPRequests.operation(account: store.snapshot.account, key: key, kind: .sticker)
            if action == "status" {
                try fields(["action", "idempotencyKey"])
                guard let receipt = try stickerReceipt(operation) else { throw Issue.scope }
                return savedStickerReceipt(receipt)
            }
            let proposal: LocalMCPSavedEdit
            if action == "add" {
                try fields(["action", "messageId", "preparationId", "idempotencyKey"])
                let message = try string("messageId", limit: 36)
                let prepared = try string("preparationId", limit: 36)
                guard (message == nil) != (prepared == nil) else { throw Issue.arguments }
                if let prepared, let asset = shelf.asset(.prepared(prepared)) {
                    proposal = .init(edit: .save(asset.digest), operation: operation, preparation: prepared)
                } else {
                    guard let message, let key = reader.authorizedMessageKey(for: message),
                          let row = store.localReadMessage(key, thread: key.threadID), !row.outgoing,
                          let sticker = store.sticker(for: key), sticker.isValid, sticker.protectedPacket != nil,
                          let digest = sticker.digest else { throw Issue.scope }
                    proposal = .init(edit: .save(digest), operation: operation, original: key)
                }
            } else {
                guard action == "move" || action == "remove" else { throw Issue.arguments }
                try fields(action == "move" ? ["action", "stickerId", "afterId", "revision", "idempotencyKey"]
                    : ["action", "stickerId", "revision", "idempotencyKey"])
                guard let snapshot, try string("revision", limit: 36) == snapshot.revision,
                      let token = try string("stickerId", limit: 36), let digest = snapshot.digest(token)
                else { throw Issue.scope }
                var edit = StickerLibraryEdit.remove(digest)
                if action == "move" {
                    guard let value = args["afterId"] else { throw Issue.arguments }
                    var anchor: String?
                    if !(value is NSNull) {
                        guard let token = value as? String, let resolved = snapshot.digest(token), resolved != digest
                        else { throw Issue.scope }
                        anchor = resolved
                    }
                    edit = .move(digest, after: anchor)
                }
                proposal = .init(edit: edit, operation: operation, expected: snapshot.order)
            }
            if let prior = try stickerReceipt(operation) {
                guard prior.edit == proposal.edit else { throw Issue.arguments }
                return savedStickerReceipt(prior)
            }
            return try requestResult(requests.stage(.savedSticker(proposal), key: key))
        case "wechat_call":
            guard let requests, requests.isAuthorized, let voiceState,
                  let token = try string("threadId", limit: 36), let thread = reader.authorizedThreadID(for: token),
                  let chat = store.localCallChat(thread), let state = voiceState(thread),
                  let action = try string("action", limit: 16) else { throw Issue.scope }
            if action == "status" {
                try fields(["action", "threadId"])
                var result: [String: Any] = ["phase": state.phase?.rawValue ?? "no_active_call",
                    "invitationAvailable": state.invitation != nil, "canInvite": includeGroupRosters && state.canInvite,
                    "coverage": "local_only"]
                if !chat.group, state.call == nil, let notice = state.incoming, notice.caller == thread,
                   !notice.video, CallDeclineJournal.valid(notice.id), notice.deadline > .now, notice.canAnswer || notice.canDecline {
                    let offer = incomingOffers[thread].flatMap { $0.notice == notice ? $0 : nil }
                        ?? IncomingOffer(token: UUID().uuidString, notice: notice)
                    incomingOffers[thread] = offer
                    result["incoming"] = ["incomingId": offer.token, "canAnswer": notice.canAnswer, "canDecline": notice.canDecline]
                } else {
                    incomingOffers.removeValue(forKey: thread)
                }
                return result
            }
            let needsMembers = action == "conference_start" || action == "invite"
            let needsIncoming = action == "answer" || action == "decline"
            var callFields: Set<String> = ["action", "threadId", "idempotencyKey"]
            if needsMembers { callFields.insert("memberIds") }
            if needsIncoming { callFields.insert("incomingId") }
            try fields(callFields)
            guard let key = try string("idempotencyKey", limit: 128), LocalMCPRequests.validKey(key),
                  ["dial", "answer", "decline", "conference_start", "conference_join", "invite", "hangup"].contains(action),
                  !needsMembers || (includeGroupRosters && chat.group) else { throw Issue.arguments }
            let incoming: LocalMCPVoiceAction.Intent?
            if needsIncoming {
                guard !chat.group, state.call == nil, let incomingID = try string("incomingId", limit: 36),
                      let backed = incomingOffers[thread], backed.token == incomingID else { throw Issue.scope }
                let proposed: LocalMCPVoiceAction.Intent = action == "answer" ? .answer(backed.notice) : .decline(backed.notice)
                guard LocalMCPVoiceAction(thread: thread, intent: proposed).permitsIncoming(state.incoming) else { throw Issue.scope }
                incoming = proposed
            } else { incoming = nil }
            let operation = LocalMCPRequests.callOperation(account: store.snapshot.account, key: key)
            if store.hasReviewedCall(operation) {
                return ["status": "approval_consumed", "retryable": false, "submitted": false]
            }
            let intent: LocalMCPVoiceAction.Intent
            switch action {
            case "dial":
                guard !chat.group, state.call == nil else { throw Issue.scope }
                intent = .dial
            case "answer", "decline":
                guard let incoming else { throw Issue.scope }
                intent = incoming
            case "conference_start", "invite":
                guard let ids = args["memberIds"] as? [String] else { throw Issue.arguments }
                let members = try reader.authorizedVoiceMembers(ids, in: thread)
                if action == "invite" {
                    guard state.canInvite, let call = state.call else { throw Issue.scope }
                    intent = .invite(call: call, members: members)
                } else {
                    guard state.call == nil, state.invitation == nil else { throw Issue.scope }
                    intent = .start(members)
                }
            case "conference_join":
                guard chat.group, state.call == nil, let invitation = state.invitation else { throw Issue.scope }
                intent = .join(invitation: invitation)
            case "hangup":
                guard let call = state.call, state.phase?.terminal == false, state.phase != .ending else { throw Issue.scope }
                intent = .hangup(call: call)
            default: throw Issue.arguments
            }
            return try requestResult(requests.stage(.call(.init(thread: thread, intent: intent), operation: operation), key: key))
        case "wechat_contacts":
            switch try string("action", limit: 8) {
            case "list", "find":
                guard includeContacts else { throw Issue.scope }
                let finding = args["action"] as? String == "find"
                try fields(finding ? ["action", "query", "limit", "cursor"] : ["action", "limit", "cursor"])
                let query = try string("query") ?? ""
                guard !finding || !query.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else { throw Issue.arguments }
                return try encoded(reader.contacts(query: query, limit: count(), cursor: string("cursor", limit: 36)))
            case "get":
                try fields(["action", "id"])
                guard includeContacts, let id = try string("id", limit: 36) else { throw Issue.scope }
                return try encoded(reader.contact(id))
            case "lookup":
                try fields(["action", "ids"])
                guard includeContacts, let ids = args["ids"] as? [String], (1...2).contains(ids.count),
                      ids.allSatisfy({ $0.utf8.count == 36 }), Set(ids.compactMap(UUID.init(uuidString:))).count == ids.count
                else { throw Issue.scope }
                let items = try ids.map { try encoded(reader.contact($0)) }
                return ["items": items, "coverage": "local_only"]
            case "search":
                try fields(["action", "query", "idempotencyKey"])
                guard friendSendReceipt != nil, let requests, requests.isAuthorized,
                      let query = try string("query", limit: 512), FriendDiscovery.validQuery(query)
                else { throw Issue.arguments }
                let key = try string("idempotencyKey", limit: 128) ?? ForwardedRecord.hash(Data(query.utf8))
                return try requestResult(requests.stage(.discoverFriend(query: query), key: key))
            case "remove":
                try fields(["action", "id", "idempotencyKey"])
                guard includeContacts, let requests, requests.isAuthorized, let id = try string("id", limit: 36),
                      let key = try string("idempotencyKey", limit: 128), LocalMCPRequests.validKey(key)
                else { throw Issue.scope }
                let peer = try reader.authorizedContact(id)
                let operation = LocalMCPRequests.operation(account: store.snapshot.account, key: key, kind: .removeContact)
                if let receipt = store.reviewedContactRemoval(operation: operation) {
                    guard receipt.peer == peer else { throw Issue.arguments }
                    return removalReceipt(receipt)
                }
                guard store.contactRemovalAttempt(for: peer) == nil else { throw Issue.scope }
                return try requestResult(requests.stage(.removeContact(peer: peer, operation: operation), key: key))
            case "status":
                try fields(["action", "requestId", "idempotencyKey"])
                guard let requests, requests.isAuthorized else { throw Issue.scope }
                if let key = try string("idempotencyKey", limit: 128) {
                    guard includeContacts, args["requestId"] == nil, LocalMCPRequests.validKey(key),
                          let receipt = store.reviewedContactRemoval(operation: LocalMCPRequests.operation(
                            account: store.snapshot.account, key: key, kind: .removeContact))
                    else { throw Issue.scope }
                    return removalReceipt(receipt)
                }
                guard let raw = try string("requestId", limit: 36), let id = UUID(uuidString: raw),
                      let entry = requests.status(id) else { throw Issue.scope }
                switch entry.payload {
                case .discoverFriend where friendSendReceipt != nil: return requestResult(entry)
                case .removeContact where includeContacts: return requestResult(entry)
                default: throw Issue.scope
                }
            default: throw Issue.arguments
            }
        case "wechat_contact_request":
            switch try string("action", limit: 8) {
            case "list":
                guard includeFriendRequests else { throw Issue.scope }
                try fields(["action", "direction", "actionable", "query", "limit", "cursor"])
                let raw = try string("direction", limit: 8) ?? "all"
                guard let direction = FriendRequestDirection(rawValue: raw) else { throw Issue.arguments }
                var actionable = false
                if let input = args["actionable"] {
                    guard let flag = input as? NSNumber, CFGetTypeID(flag) == CFBooleanGetTypeID() else { throw Issue.arguments }
                    actionable = flag.boolValue
                }
                return try encoded(reader.friendRequests(direction: direction, actionableOnly: actionable,
                                                          search: string("query") ?? "", limit: count(),
                                                          cursor: string("cursor", limit: 36)))
            case "get":
                guard includeFriendRequests else { throw Issue.scope }
                try fields(["action", "id"])
                guard let id = try string("id", limit: 36) else { throw Issue.arguments }
                return try encoded(reader.friendRequest(id))
            case "accept":
                try fields(["action", "id"])
                guard includeFriendRequests, let requests, requests.isAuthorized,
                      let id = try string("id", limit: 36) else { throw Issue.scope }
                let event = try reader.authorizedFriendRequest(id)
                guard event.incoming else { throw Issue.arguments }
                if let recorded = store.friendAcceptance(for: event.peer), recorded.matches(event) {
                    return ["action": "accept_friend", "status": LocalMCPRequests.Phase.friend(recorded.outcome).rawValue,
                            "submitted": recorded.outcome == .accepted, "retryable": false, "existingReceipt": true]
                }
                let selection = FriendAcceptanceSelection(event)
                guard store.reviewedFriendRequest(selection) != nil else { throw Issue.scope }
                return try requestResult(requests.stage(.acceptFriend(selection), key: selection.admissionKey))
            case "send":
                try fields(["action", "recipientRef", "message", "idempotencyKey"])
                guard let friendSendReceipt, let requests, requests.isAuthorized,
                      let rawRef = try string("recipientRef", limit: 36), let ref = UUID(uuidString: rawRef),
                      let match = requests.friendMatch(ref), let key = try string("idempotencyKey", limit: 128),
                      LocalMCPRequests.validKey(key) else { throw Issue.scope }
                let greeting = args["message"] as? String == "" ? "" : try string("message", limit: 4096) ?? ""
                let operation = LocalMCPRequests.operation(account: store.snapshot.account, key: key, kind: .friend)
                guard let review = ReviewedFriendSend(operation: operation, peer: match.peer, greeting: greeting)
                else { throw Issue.arguments }
                if let receipt = try friendSendReceipt(operation) {
                    guard receipt.peer == match.peer, receipt.reviewFingerprint == review.fingerprint else { throw Issue.arguments }
                    return friendReceipt(receipt)
                }
                return try requestResult(requests.stage(.sendFriend(recipientRef: ref, peer: match.peer, greeting: greeting,
                                                                    receipt: review), key: key))
            case "status":
                try fields(["action", "operationId", "idempotencyKey"])
                guard let requests, requests.isAuthorized else { throw Issue.scope }
                if let key = try string("idempotencyKey", limit: 128) {
                    guard args["operationId"] == nil, LocalMCPRequests.validKey(key), let friendSendReceipt,
                          let receipt = try friendSendReceipt(LocalMCPRequests.operation(account: store.snapshot.account,
                                                                                         key: key, kind: .friend))
                    else { throw Issue.scope }
                    return friendReceipt(receipt)
                }
                guard let raw = try string("operationId", limit: 36), let id = UUID(uuidString: raw),
                      let entry = requests.status(id) else { throw Issue.scope }
                switch entry.payload {
                case .acceptFriend where includeFriendRequests: return requestResult(entry)
                case .sendFriend where friendSendReceipt != nil: return requestResult(entry)
                default: throw Issue.scope
                }
            default: throw Issue.arguments
            }
        case "wechat_mentions":
            try fields(["query", "kind", "limit"])
            let kind: LocalMentionKind?
            switch try string("kind") {
            case "direct": kind = .direct
            case "all": kind = .everyone
            case nil: kind = nil
            default: throw Issue.arguments
            }
            let page = store.localMentionHistory(query: try string("query") ?? "", kind: kind,
                                                 limit: try count(), scopedTo: threads)
            return ["items": page.items.map { row in
                ["title": store.currentTitle(row.chat), "kind": row.kind == .direct ? "direct" : "all",
                 "preview": row.preview, "createdAt": row.date.timeIntervalSince1970, "unread": row.unread] as [String: Any]
            }, "total": page.count, "coverage": "local_only"]
        case "wechat_keyword_push_status":
            try fields(["logLimit"])
            let limit = try count("logLimit")
            let rows = (store.snapshot.keywordWebhookReceipts ?? []).filter {
                threads.contains($0.source.threadID) && store.canReadLocalThread($0.source.threadID)
            }.prefix(limit)
            return ["webhookCounts": Dictionary(grouping: rows, by: { store.keywordWebhookStatus($0).rawValue }).mapValues(\.count),
                    "coverage": "local_only"]
        case "wechat_scheduled_summaries":
            try fields(["jobLimit"])
            let limit = try count("jobLimit")
            let visible = summaries.flatMap { $0.account == store.snapshot.account ? $0 : nil }
            let jobs = (visible?.jobs ?? []).filter { job in
                job.sources.isSubset(of: threads) && visible?.permits(job, store: store) == true
            }.prefix(limit)
            let rules = (visible?.rules ?? []).filter {
                $0.sources.isSubset(of: threads) && $0.sources.allSatisfy(store.canReadLocalThread)
            }.map { ["id": $0.id.uuidString, "title": $0.title] }
            return ["rules": rules, "items": jobs.map {
                var result: [String: Any] = ["title": $0.ruleTitle, "state": $0.phase.rawValue,
                                             "createdAt": $0.created.timeIntervalSince1970, "id": $0.id.uuidString]
                if let text = $0.text { result["summaryText"] = text }
                return result
            }, "coverage": "local_only"]
        case "wechat_send_text":
            try fields(["threadId", "text", "idempotencyKey", "replyTo", "mentionMemberIds", "mentionEveryone"])
            guard let requests, let token = try string("threadId", limit: 36),
                  let recipient = reader.authorizedThreadID(for: token),
                  ShortcutDraftInbox.validRecipient(recipient, account: store.snapshot.account),
                  let text = try string("text", limit: 4096), let body = ShortcutDraftInbox.normalizedText(text),
                  let key = try string("idempotencyKey", limit: 128), LocalMCPRequests.validKey(key)
            else { throw Issue.arguments }
            let operation = LocalMCPRequests.operation(account: store.snapshot.account, key: key)
            let quote: MessageKey?
            if let replyTo = try string("replyTo", limit: 36) {
                guard let key = reader.authorizedMessageKey(for: replyTo), key.threadID == recipient else { throw Issue.scope }
                quote = key
            } else { quote = nil }
            var everyone = false
            if let raw = args["mentionEveryone"] {
                guard let flag = raw as? NSNumber, CFGetTypeID(flag) == CFBooleanGetTypeID() else { throw Issue.arguments }
                everyone = flag.boolValue
            }
            var members: [String] = []
            if let raw = args["mentionMemberIds"] {
                guard !everyone, includeGroupRosters, let ids = raw as? [String] else { throw Issue.arguments }
                members = try reader.authorizedGroupMembers(ids, in: recipient)
            }
            if quote != nil || everyone || !members.isEmpty {
                guard !everyone || includeGroupRosters,
                      let context = store.mcpTextContext(to: recipient, quote: quote, memberIDs: members, everyone: everyone),
                      context.render(body).utf8.count <= 4096 else { throw Issue.scope }
                return try requestResult(requests.stage(.contextText(recipient: recipient, body: body,
                                                                    operation: operation, context: context), key: key))
            }
            return try requestResult(requests.stage(.text(recipient: recipient, body: body, operation: operation), key: key))
        case "wechat_send_sticker":
            try fields(["threadId", "stickerId", "idempotencyKey"])
            guard let requests, requests.isAuthorized, let savedStickers, savedStickers.isAuthorized,
                  let threadID = try string("threadId", limit: 36), let recipient = reader.authorizedThreadID(for: threadID),
                  ShortcutDraftInbox.validRecipient(recipient, account: store.snapshot.account),
                  let token = try string("stickerId", limit: 36), let digest = savedStickers.snapshot?.digest(token),
                  let key = try string("idempotencyKey", limit: 128), LocalMCPRequests.validKey(key)
            else { throw Issue.scope }
            let operation = LocalMCPRequests.operation(account: store.snapshot.account, key: key, kind: .sendSticker)
            let selection = LocalMCPStickerSend(recipient: recipient, token: token, digest: digest, operation: operation)
            guard savedStickers.permitsSend(selection) else { throw Issue.scope }
            switch store.mcpStickerSendReceipt(operation: operation, to: recipient, digest: digest) {
            case .absent:
                return try requestResult(requests.stage(.sendSticker(selection), key: key))
            case .conflict: throw Issue.arguments
            case .recorded(let phase):
                return ["action": "send_sticker", "status": LocalMCPRequests.Phase.delivery(phase).rawValue,
                        "submitted": phase == .accepted, "retryable": false, "existingReceipt": true]
            }
        case "wechat_send_share":
            try fields(["threadId", "title", "url", "description", "thumbnailUrl", "idempotencyKey"])
            guard let requests, requests.isAuthorized, let token = try string("threadId", limit: 36),
                  let recipient = reader.authorizedThreadID(for: token),
                  ShortcutDraftInbox.validRecipient(recipient, account: store.snapshot.account),
                  let title = try string("title", limit: 1024), let url = try string("url", limit: 8192),
                  let key = try string("idempotencyKey", limit: 128), LocalMCPRequests.validKey(key)
            else { throw Issue.arguments }
            let description = args["description"] as? String == "" ? "" : try string("description", limit: 4096) ?? ""
            let thumb = try string("thumbnailUrl", limit: 8192) ?? ""
            guard let card = LinkCard.draft(title: title, address: url, summary: description, thumb: thumb) else { throw Issue.arguments }
            let operation = LocalMCPRequests.operation(account: store.snapshot.account, key: key, kind: .share)
            switch store.mcpShareReceipt(operation: operation, to: recipient, card: card) {
            case .absent:
                return try requestResult(requests.stage(.share(recipient: recipient, card: card, operation: operation), key: key))
            case .conflict: throw Issue.arguments
            case .recorded(let phase):
                return ["status": LocalMCPRequests.Phase.delivery(phase).rawValue, "submitted": phase == .accepted,
                        "existingReceipt": true]
            }
        case "wechat_recall":
            try fields(["messageId", "requestId"])
            guard let requests, requests.isAuthorized else { throw Issue.scope }
            let messageId = try string("messageId", limit: 36)
            let sendId = try string("requestId", limit: 36)
            let key: MessageKey
            if let messageId, sendId == nil {
                guard let original = reader.authorizedMessageKey(for: messageId) else { throw Issue.scope }
                key = original
            } else if let sendId, messageId == nil,
                      let id = UUID(uuidString: sendId), let send = requests.status(id), send.phase == .accepted {
                switch send.payload {
                case .text(let thread, _, let operation), .contextText(let thread, _, let operation, _),
                     .share(let thread, _, let operation):
                    key = .init(threadID: thread, serverOrLocalID: "local-" + operation)
                case .sendSticker(let selection):
                    key = .init(threadID: selection.recipient, serverOrLocalID: "local-" + selection.operation)
                case .sendFile(let selection):
                    guard selection.kind != .voice else { throw Issue.arguments } // Recall individual voice messages by their scoped IDs.
                    key = .init(threadID: selection.recipient, serverOrLocalID: "local-" + selection.operation)
                default: throw Issue.arguments
                }
            } else { throw Issue.arguments }
            guard threads.contains(key.threadID) else { throw Issue.scope }
            switch store.mcpRecallAccess(key) {
            case .eligible(let receipt, let target):
                return try requestResult(requests.stage(.recall(receipt: receipt, target: target), key: target.source.operation))
            case .recorded(let outcome):
                return ["action": "recall", "status": outcome == .accepted ? "already_recalled"
                            : LocalMCPRequests.Phase.recall(outcome).rawValue,
                        "submitted": outcome == .accepted, "retryable": false, "existingReceipt": true]
            case .unavailable: throw Issue.scope
            }
        case "wechat_scheduled_summary_run":
            try fields(["ruleId", "sendNow", "idempotencyKey"])
            guard let requests, let board = summaries, board.account == store.snapshot.account,
                  let raw = try string("ruleId", limit: 36), let id = UUID(uuidString: raw),
                  let rule = board.rules.first(where: { $0.id == id }),
                  rule.sources.isSubset(of: threads), rule.sources.allSatisfy(store.canReadLocalThread)
            else { throw Issue.scope }
            var recipients: Set<String> = []
            if let send = args["sendNow"] {
                guard let number = send as? NSNumber, CFGetTypeID(number) == CFBooleanGetTypeID()
                else { throw Issue.arguments }
                if number.boolValue {
                    guard let configured = rule.autoRecipients else { throw Issue.scope }
                    recipients = Set(configured)
                    guard recipients.isSubset(of: threads), recipients.allSatisfy(store.canReadLocalThread)
                    else { throw Issue.scope }
                }
            }
            let key = try string("idempotencyKey", limit: 128) ?? "\(raw.lowercased())/\(recipients.isEmpty)"
            guard LocalMCPRequests.validKey(key) else { throw Issue.arguments }
            return try requestResult(requests.stage(.summary(ruleID: id, revision: rule.revision, recipients: recipients), key: key))
        case "xiaomei_request_status":
            try fields(["requestId"])
            guard let raw = try string("requestId", limit: 36), let id = UUID(uuidString: raw),
                  let entry = requests?.status(id) else { throw Issue.scope }
            if case .call(let action, _) = entry.payload {
                guard voiceState != nil, threads.contains(action.thread), store.localCallChat(action.thread) != nil
                else { throw Issue.scope }
            }
            if case .cancelQueuedText(let target) = entry.payload {
                guard allowQueuedCancellation, threads.contains(target.key.threadID),
                      store.canReadLocalThread(target.key.threadID) else { throw Issue.scope }
            }
            return requestResult(entry)
        default: throw Issue.arguments
        }
    }

    private func requestResult(_ entry: LocalMCPRequests.Entry) -> [String: Any] {
        var response: [String: Any] = ["requestId": entry.id.uuidString, "status": entry.phase.rawValue,
                                      "submitted": [.accepted, .recalled, .callDeclined, .preferenceConfirmed, .contactSettingConfirmed,
                                                    .contactSettingReadback, .contactSettingPartial, .contactSettingPartialPending,
                                                    .groupEditConfirmed, .groupCreated].contains(entry.phase)]
        if case .recall = entry.payload {
            response["action"] = "recall"
            response["retryable"] = false
        }
        if case .cancelQueuedText = entry.payload {
            response["action"] = "cancel_queued_text"
            response["retryable"] = false
        }
        if case .conversationRead(let boundary) = entry.payload {
            response["action"] = "mark_read"
            response["throughTime"] = boundary.throughTime
            response["retryable"] = false
        }
        if case .threadPreference(_, let kind, let value) = entry.payload {
            response["action"] = "thread_preference"
            response["kind"] = kind.rawValue
            response["value"] = value
            response["retryable"] = false
        }
        if case .contactSetting(_, let change) = entry.payload {
            response["action"] = change.action
            response["retryable"] = false
        }
        if case .groupEdit(let change) = entry.payload {
            response["action"] = change.kind.rawValue
            response["retryable"] = false
        }
        if case .createGroup = entry.payload {
            response["action"] = "create_group"
            response["retryable"] = false
        }
        if case .sendSticker = entry.payload {
            response["action"] = "send_sticker"
            response["retryable"] = false
        }
        if case .sendFile(let selection) = entry.payload {
            response["action"] = selection.kind.sendAction
            if case .image(let quality) = selection.kind { response["quality"] = quality.rawValue }
            if case .video(let quality) = selection.kind { response["quality"] = quality.mcpQuality }
            if selection.kind == .voice, threads.contains(selection.recipient),
               case .recorded(let result) = store.mcpVoiceReceipt(operation: selection.operation, to: selection.recipient, identity: selection.identity) {
                response["confirmedParts"] = result.confirmed
                response["totalParts"] = result.total
            }
            response["retryable"] = false
        }
        if case .acceptFriend = entry.payload {
            response["action"] = "accept_friend"
            response["retryable"] = false
        }
        if case .sendFriend = entry.payload {
            response["action"] = "send_friend"
            response["retryable"] = false
        }
        if case .removeContact(let peer, let operation) = entry.payload {
            if includeContacts, let receipt = store.reviewedContactRemoval(operation: operation), receipt.peer == peer {
                response = removalReceipt(receipt)
                response["requestId"] = entry.id.uuidString
            } else {
                response["action"] = "remove_contact"
                response["retryable"] = false
            }
        }
        if case .call(let action, _) = entry.payload {
            response["action"] = action.name
            response["retryable"] = false
        }
        if case .savedSticker(let proposal) = entry.payload {
            response["action"] = proposal.action
            response["retryable"] = false
            response["submitted"] = entry.phase == .stickerUpdated
            if savedStickers?.isAuthorized == true, let stickerReceipt,
               let receipt = try? stickerReceipt(proposal.operation), receipt.edit == proposal.edit {
                response = savedStickerReceipt(receipt)
                response["requestId"] = entry.id.uuidString
            }
        }
        if case .stickerMedia(let media) = entry.payload {
            response["retryable"] = false
            switch media {
            case .prepare:
                response["action"] = "prepare"
                if entry.phase == .stickerMediaReady, savedStickers?.asset(.prepared(entry.id.uuidString)) != nil {
                    response["preparationId"] = entry.id.uuidString
                }
            case .saved(let token, _):
                response["action"] = "share_saved"
                if entry.phase == .stickerMediaReady {
                    if savedStickers?.asset(.saved(token)) != nil { response["stickerId"] = token }
                    else { response["status"] = "sticker_reference_expired" }
                }
            }
        }
        if case .downloadAttachment(let selection) = entry.payload {
            response["action"] = "download_attachment"
            response["messageId"] = selection.messageID
            response["variant"] = selection.variant.rawValue
            if selection.scope == .archive { response["scope"] = "account_archive" }
            if selection.isQuoted { response["source"] = "embedded_quote" }
            response["retryable"] = false
            if entry.phase == .attachmentReady {
                if let downloads, downloads.item(entry.id) != nil, stillOffers(selection) {
                    response["transferId"] = entry.id.uuidString
                } else {
                    downloads?.remove(entry.id)
                    response["status"] = "attachment_source_unavailable"
                }
            }
        }
        if case .discoverFriend = entry.payload {
            response["action"] = "discover_friend"
            if entry.phase == .friendFound {
                if let result = requests?.discoveryResult(for: entry.id) {
                    response["peer"] = result.peer
                    response["canSend"] = result.ref != nil
                    response["recipientRef"] = result.ref?.uuidString
                } else { response["status"] = "match_expired" }
            }
        }
        if let job = entry.jobID { response["jobId"] = job.uuidString }
        return response
    }

    private func uploadStatus(_ selection: LocalMCPFileSend, in uploads: LocalMCPFileUploads) -> [String: Any] {
        var report: [String: Any] = ["uploadId": selection.uploadID.uuidString, "nextOffset": uploads.received,
            "byteCount": selection.identity.count, "maxChunkBytes": LocalMCPFileUploads.chunkBytes,
            "status": uploads.received == selection.identity.count ? "upload_complete" : "uploading", "submitted": false]
        if let request = uploads.request { report["requestId"] = request.uuidString }
        return report
    }

    private func taskID(_ key: TaskKey) -> String {
        if let id = taskIDs[key] { return id.uuidString }
        let id = UUID()
        taskIDs[key] = id
        taskKeys[id] = key
        taskOrder.append(key)
        if taskOrder.count > 256, let old = taskIDs.removeValue(forKey: taskOrder.removeFirst()) {
            taskKeys.removeValue(forKey: old)
        }
        return id.uuidString
    }

    private func sendTask(_ row: LocalSendTask, threadID: String) -> [String: Any] {
        let phase: String = switch row.phase {
        case .notSubmitted: "not_submitted"
        case .needsReview: "needs_review"
        default: row.phase.rawValue
        }
        let projection = row.recalled ? "recalled" : (row.syncedKey != nil ? "synced" : (row.awaitsSync ? "awaiting_sync" : "none"))
        var result: [String: Any] = ["taskId": taskID(.send(row.key)), "threadId": threadID, "kind": "send",
            "mediaKind": row.mediaKind, "phase": phase, "projection": projection,
            "needsAttention": row.needsAttention, "date": row.date.timeIntervalSince1970]
        if !row.recalled, let key = row.syncedKey, let message = reader.tokenForReadableMessage(key) { result["messageId"] = message }
        return result
    }

    private func scopedDownloads(in thread: String) throws -> [LocalDownloadTask] {
        guard let downloadTasks else { throw Issue.scope }
        var seen = Set<LocalDownloadTask.Subject>()
        return downloadTasks().filter { row in
            guard let key = row.id.key, key.threadID == thread, let variant = row.id.mcpVariant,
                  store.localReadMessage(key, thread: thread) != nil else { return false }
            if row.id.quoted, store.quotedMedia(for: key)?.mediaVariants.contains(variant) != true { return false }
            return seen.insert(row.id).inserted
        }
    }

    private func downloadTask(_ row: LocalDownloadTask, threadID: String) -> [String: Any] {
        var result: [String: Any] = ["taskId": taskID(.download(row.id)), "threadId": threadID, "kind": "download",
                                     "phase": row.phase.mcpStatus]
        if let variant = row.id.mcpVariant { result["variant"] = variant.rawValue }
        if row.id.quoted { result["quote"] = true }
        if let date = row.date?.timeIntervalSince1970, date.isFinite { result["date"] = date }
        if let key = row.id.key, let message = reader.tokenForReadableMessage(key) { result["messageId"] = message }
        if case .receiving(let count, let total) = row.phase, count <= total, total > 0 {
            result["receivedBytes"] = count; result["totalBytes"] = total
        }
        return result
    }

    private func stillOffers(_ selection: LocalMCPAttachmentSelection) -> Bool {
        guard let scoped = selection.scope == .archive ? archive : reader,
              let (_, key) = scoped.original(selection.messageID), key == selection.key,
              let row = store.localReadMessage(key, thread: key.threadID) else { return false }
        return selection.isCurrent(row, in: store)
    }

    private func friendReceipt(_ record: FriendRequestJournal.Record) -> [String: Any] {
        ["action": "send_friend", "status": LocalMCPRequests.Phase.friend(record.outcome).rawValue,
         "submitted": record.outcome == .accepted, "existingReceipt": true, "retryable": false]
    }

    private func removalReceipt(_ record: ReviewedContactRemovalReceipt) -> [String: Any] {
        ["action": "remove_contact", "status": LocalMCPRequests.Phase.removal(record.status).rawValue,
         "submitted": record.status == .confirmed || record.status == .awaitingReadback,
         "existingReceipt": true, "retryable": false]
    }

    private func savedStickerReceipt(_ record: StickerLibraryJournal.Reviewed) -> [String: Any] {
        ["status": LocalMCPRequests.Phase.sticker(record.outcome).rawValue,
         "submitted": record.outcome == .accepted, "existingReceipt": true, "retryable": false]
    }

    private func stickerMedia(_ asset: LocalMCPStickerAsset, id: String, preview: Bool, offset: Int,
                              attachments: inout [[String: Any]]) throws -> [String: Any] {
        var result: [String: Any] = ["state": "available", "mimeType": asset.mime, "extension": asset.fileExtension,
                                     "byteCount": asset.original.count, "sha256": asset.sha256]
        let media: Data
        if preview {
            media = asset.preview
        } else {
            guard (0..<asset.original.count).contains(offset) else { throw Issue.arguments }
            let end = min(offset + LocalMCPMediaCopy.maximumBytes, asset.original.count)
            media = asset.original.subdata(in: offset..<end)
            result["offset"] = offset
            result["chunkBytes"] = media.count
            if end < asset.original.count { result["nextOffset"] = end }
        }
        guard media.count <= Self.mediaGrantLimit - sharedMediaBytes else { return ["state": "grant_limit"] }
        sharedMediaBytes += media.count
        if preview {
            result["source"] = asset.frameCount > 1 ? "sampled_frames" : "representative_still"
            attachments.append(["type": "image", "mimeType": "image/png", "data": media.base64EncodedString()])
        } else {
            attachments.append(["type": "resource", "resource": [
                "uri": "xiaomei-sticker:\(id)/\(offset)", "mimeType": asset.mime, "blob": media.base64EncodedString()
            ]])
        }
        return result
    }

    private func encoded<T: Encodable>(_ object: T) throws -> [String: Any] {
        let encoder = JSONEncoder()
        encoder.dateEncodingStrategy = .secondsSince1970
        guard let data = try JSONSerialization.jsonObject(with: encoder.encode(object)) as? [String: Any]
        else { throw Issue.arguments }
        return data
    }

    private func jsonError(id: Any, code: Int, message: String) -> Data {
        json(["jsonrpc": "2.0", "id": id, "error": ["code": code, "message": message]])
    }

    private func json(_ value: [String: Any]) -> Data {
        (try? JSONSerialization.data(withJSONObject: value, options: [.withoutEscapingSlashes])) ?? Data()
    }
}
