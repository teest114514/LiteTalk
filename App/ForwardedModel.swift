import CryptoKit
import Foundation

struct ForwardedItem: Codable, Identifiable, Equatable, Sendable {
    var id: String { path }
    let path: String
    let depth: UInt8
    let dataType: UInt32
    var senderName: String?
    var senderID: String?
    var senderAvatarURL: String?
    var timestampText: String?
    var timestampEpoch: UInt64?
    var title: String?
    var desc: String?
    var fileExt: String?
    var fileSize: UInt64?
    var linkURL: String?
    var hasMedia: Bool
    var hasThumb: Bool
    var nestedItems: [ForwardedItem]?
}

struct ForwardedText: Codable, Equatable, Sendable {
    let transcript: String
    let truncated: Bool
    var items: [ForwardedItem]? = nil
    var hasMedia: Bool? = nil
    var shareRecord: String? = nil
    var expandedXml: Data? = nil

    var isValid: Bool { ForwardedRecord.safe(transcript, max: 64 * 1024) &&
        (shareRecord.map { !truncated && !$0.isEmpty && $0.utf8.count <= 256 * 1024 } ?? true) }
}

struct ForwardedRecord: Codable, Equatable, Sendable {
    static let packetLimit = 32 * 1024

    let title: String?
    let summary: String?
    var transcript: String?
    var items: [ForwardedItem]? = nil
    var truncated: Bool
    var needsExpansion: Bool? = nil
    var hasMedia: Bool? = nil
    var shareRecord: String? = nil
    var expandedXml: Data? = nil
    let locatorHash: String?
    var protectedPacket: Data?

    var text: ForwardedText? {
        transcript.map {
            .init(
                transcript: $0,
                truncated: truncated,
                items: items,
                hasMedia: hasMedia,
                shareRecord: shareRecord, expandedXml: expandedXml
            )
        }
    }

    var isValid: Bool {
        guard (title.map { Self.safe($0, max: 4096) } ?? true),
              (summary.map { Self.safe($0, max: 4096) } ?? true),
              (text?.isValid ?? true) else { return false }
        if shareRecord != nil && (transcript == nil || truncated || needsExpansion == true) { return false }
        if let locatorHash {
            guard locatorHash.utf8.count == 64, locatorHash.utf8.allSatisfy({
                (48...57).contains($0) || (97...102).contains($0)
            }) else { return false }
            if let packet = protectedPacket {
                let expansionOnly = needsExpansion ?? (transcript == nil)
                if expansionOnly {
                    return transcript == nil && !truncated && !packet.isEmpty &&
                        packet.count <= Self.packetLimit && Self.hash(packet) == locatorHash
                }
                return !packet.isEmpty && packet.count <= Self.packetLimit &&
                    Self.hash(packet) == locatorHash
            }
            return transcript != nil
        }
        return protectedPacket == nil
    }

    func replacingStub(with verified: ForwardedText) -> Self? {
        guard isValid, protectedPacket != nil, verified.isValid else { return nil }
        var result = self
        result.transcript = verified.transcript
        result.items = verified.items
        result.truncated = verified.truncated
        result.needsExpansion = false
        result.hasMedia = verified.hasMedia
        result.shareRecord = verified.shareRecord
        result.expandedXml = verified.expandedXml
        if verified.expandedXml != nil || verified.hasMedia != true {
            result.protectedPacket = nil
        }
        return result
    }

    func supersedes(_ stub: Self) -> Bool {
        protectedPacket == nil && text != nil &&
            locatorHash != nil && locatorHash == stub.locatorHash &&
            title == stub.title && summary == stub.summary &&
            stub.protectedPacket != nil && stub.isValid
    }

    func matches(_ query: String) -> Bool {
        [title, summary, transcript].compactMap { $0 }.contains { $0.localizedStandardContains(query) }
    }

    static func hash(_ packet: Data) -> String {
        SHA256.hash(data: packet).map { String(format: "%02x", $0) }.joined()
    }

    static func safe(_ value: String, max: Int) -> Bool {
        !value.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty &&
        value.utf8.count <= max && !value.unicodeScalars.contains { scalar in
            (scalar.properties.generalCategory == .control && scalar != "\t" && scalar != "\n") ||
                [0x061c, 0x200e, 0x200f].contains(scalar.value) ||
                (0x202a...0x202e).contains(scalar.value) || (0x2066...0x2069).contains(scalar.value)
        }
    }
}

enum ManualForwardMode: String, Codable { case separate, combine }

enum ForwardCardKind: String, Codable { case location, web, contact, record, rich }

/// These are the public fields from the selected card, not this account's address-book entry.
struct ForwardContactInfo: Codable, Equatable {
    let messageType: UInt32
    let username: String
    var nickname: String?, alias: String?, avatarUrl: String?
    var certFlag: UInt32?, certInfo: String?, organization: String?, openImAppId: String?
    func matches(_ c: SharedContactCard) -> Bool {
        let suffix = "@kefu.openim"
        let simple = !username.contains("@") || (username.hasSuffix(suffix) && !username.dropLast(suffix.count).isEmpty && !username.dropLast(suffix.count).contains("@"))
        return [42,67].contains(messageType) && simple && c.username == username && c.nickname == nickname &&
            c.alias == alias && c.avatarUrl == avatarUrl && [certInfo,organization,openImAppId].compactMap { $0 }.allSatisfy { ForwardedRecord.safe($0, max: 4096) }
    }
    var summary: SharedContactCard {
        .init(username: username, nickname: nickname, alias: alias, avatarUrl: avatarUrl, canAddFriend: false, forwardInfo: self)
    }
    var wire: [String:Any] {
        var d: [String:Any] = ["messageType":messageType, "username":username]
        d["nickname"] = nickname; d["alias"] = alias; d["avatarUrl"] = avatarUrl
        d["certFlag"] = certFlag; d["certInfo"] = certInfo; d["organization"] = organization; d["openImAppId"] = openImAppId
        return d
    }
}

struct ForwardRecordInfo: Equatable {
    let title: String, summary: String?, xml: String, transcript: String
    var wire: [String:Any] {
        var d: [String:Any] = ["title":title, "xml":xml, "transcript":transcript]; d["summary"] = summary; return d
    }
    var receipt: ForwardedRecord { .init(title:title, summary:nil, truncated:false, locatorHash:nil) }
}

// Read only canonical, already bounded record XML; show public values omitted
// from a transcript (e.g. the actual link, coordinates and source identity).
// Media object keys are transport data, never presented as shareable URLs.
private final class RecordReviewFields: NSObject, XMLParserDelegate {
    var lines: [String] = [], leaf = ""
    let labels = ["datatitle":"标题", "datadesc":"内容", "sourcename":"发送者", "displayname":"显示名",
                  "sourcetime":"时间", "fromusr":"发送者标识", "realchatname":"来源群", "fromnewmsgid":"消息编号",
                  "link":"链接", "clean_url":"链接地址", "pagetitle":"网页标题", "pagedesc":"网页说明",
                  "pagethumb_url":"网页缩略图", "lat":"纬度", "lng":"经度", "label":"地址", "poiname":"位置",
                  "content":"引用内容", "svrid":"引用编号", "title":"标题", "desc":"说明",
                  "appid":"应用 ID","username":"公开账号","pagepath":"页面","objectId":"作品 ID","feedId":"内容 ID","liveId":"直播 ID","nickname":"发布者",
                  "datafmt":"格式", "datasize":"字节数", "srcMsgCreateTime":"来源时间"]
    func parser(_ parser: XMLParser, didStartElement element: String, namespaceURI: String?, qualifiedName: String?,
                attributes: [String:String] = [:]) {
        leaf = ""
        if element == "dataitem" { lines.append("— " + (["1":"文本","2":"图片","4":"视频","5":"链接","6":"位置","7":"音乐",
            "8":"文件","17":"嵌套聊天记录","19":"小程序","21":"笔记","22":"视频号","23":"视频号直播","37":"表情"][attributes["datatype"] ?? ""] ?? "记录项")) }
    }
    func parser(_ parser: XMLParser, foundCharacters string: String) { leaf += string }
    func parser(_ parser: XMLParser, didEndElement element: String, namespaceURI: String?, qualifiedName: String?) {
        if let label = labels[element], !leaf.isEmpty { lines.append(label + "：" + leaf) }
        leaf = ""
    }
}
extension ForwardRecordInfo {
    var reviewedFields: String {
        let delegate = RecordReviewFields(), parser = XMLParser(data:Data(xml.utf8))
        parser.shouldResolveExternalEntities = false; parser.delegate = delegate
        return parser.parse() ? delegate.lines.joined(separator:"\n") : transcript
    }
}
/// Only bounded, typed share fields from the selected server message. No raw
/// packet, playback ticket, private path parameters or account credential.
struct ForwardRichInfo: Codable, Equatable {
    let kind: UInt32
    let fields: [String:String]
    let identity: [String:String]
    let separate: Bool
    var title: String { fields["title"] ?? fields["des"] ?? fields["textannouncement"] ?? identity["desc"] ?? label }
    static func publicFallback(_ k: UInt32) -> Bool { [50,53,68,82,92,93,101,105,111,130,132,135,139].contains(k) }
    var label: String { [1:"应用文本",3:"音乐分享",4:"视频链接",24:"笔记",33:"小程序",36:"小程序",51:"视频号",63:"视频号直播",87:"群公告"][kind] ?? "应用卡片" }
    var evidenceBytes: Int { [fields,identity].reduce(0) { total, map in total + map.reduce(0){ $0 + $1.key.utf8.count + $1.value.utf8.count } } }
    var receipt: String { label + " · " + String(title.prefix(120)) }
    var combined: Bool { kind != 87 || fields["url"] != nil || fields["title"] != nil || fields["des"] != nil }
    var valid: Bool { (Self.publicFallback(kind) ? (!separate && identity.isEmpty && !fields.isEmpty && fields.keys.allSatisfy { ["title","des","url"].contains($0) }) : [1,3,4,24,33,36,51,63,87].contains(kind)) && !(fields.isEmpty && identity.isEmpty) &&
        (kind != 24 || !separate) && evidenceBytes <= 128*1024 && fields.count <= 10 && identity.count <= 12 &&
        fields.keys.allSatisfy { ["title","des","url","sourcedisplayname","textannouncement","appid","sdkver","showtype","action"].contains($0) } &&
        identity.keys.allSatisfy { ["appid","username","pagepath","sourcedisplayname","nickname","bizNickname","desc","type","version","objectId","feedId","liveId"].contains($0) } &&
        (Array(fields.values)+Array(identity.values)).allSatisfy { !$0.isEmpty && $0.utf8.count <= 64*1024 && !$0.utf8.contains(0) && !$0.contains("XME1:") && !$0.lowercased().contains(".xmepriv") } }
    var detail: String {
        let labels = ["title":"标题","des":"说明","url":"链接","sourcedisplayname":"来源","textannouncement":"公告",
            "appid":"应用 ID","username":"公开账号","pagepath":"页面","desc":"内容","objectId":"作品 ID","feedId":"内容 ID",
            "liveId":"直播 ID","nickname":"发布者","bizNickname":"账号名","sdkver":"SDK 版本","version":"版本","type":"类型","showtype":"显示类型","action":"操作"]
        func lines(_ values:[String:String])->[String]{values.keys.sorted().map { (labels[$0] ?? $0)+"："+values[$0]! }}
        return ([label] + lines(fields) + lines(identity)).joined(separator:"\n")
    }
    var wire:[String:Any]{["kind":kind,"fields":fields,"identity":identity,"separate":separate]}
    func sameContent(_ other:Self)->Bool {kind==other.kind && fields==other.fields && identity==other.identity}
}
enum ReviewedForwardCard: Equatable {
    case location(StaticLocationCard), web(LinkCard), contact(ForwardContactInfo), record(ForwardRecordInfo), rich(ForwardRichInfo)

    var kind: ForwardCardKind { switch self { case .location: .location; case .web: .web; case .contact: .contact; case .record: .record; case .rich: .rich } }
    var body: String { switch self { case .location: "位置"; case .web: "链接卡片"; case .contact: "联系人名片"; case .record: "合并转发"; case .rich(let info): info.receipt } }
    var detail: String {
        switch self {
        case .rich(let info): return info.detail
        case .record(let r): return [r.title, r.summary, r.transcript].compactMap { $0 }.joined(separator: "\n")
        case .contact(let info):
            return [info.nickname, info.username, info.alias, info.organization, info.certInfo,
                    info.certFlag.map { "认证标记：\($0)" }, info.openImAppId, info.avatarUrl].compactMap { $0 }.joined(separator: "\n")
        case .location(let pin):
            return [pin.name, pin.address, "\(pin.latitude), \(pin.longitude)", pin.scale.map { "缩放：\($0)" },
                    pin.mapType, pin.poiId].compactMap { $0 }.joined(separator: "\n")
        case .web(let card):
            return [card.title, card.url, card.summary, card.thumbnailURL].compactMap { $0 }.joined(separator: "\n")
        }
    }
    var wire: [String: Any] {
        switch self {
        case .rich(let info): return ["rich":info.wire]
        case .record(let r): return ["record":r.wire]
        case .contact(let info): return ["contact":info.wire]
        case .location(let pin):
            var value: [String:Any] = ["lat":pin.latitude, "lng":pin.longitude]
            value["name"] = pin.name; value["address"] = pin.address; value["scale"] = pin.scale
            value["poi_id"] = pin.poiId; value["map_type"] = pin.mapType
            return ["location": value]
        case .web(let card):
            var value: [String:Any] = [:]
            value["title"] = card.title; value["url"] = card.url; value["summary"] = card.summary
            value["thumbnail_url"] = card.thumbnailURL
            return ["web": value]
        }
    }
    var rich: ForwardRichInfo? { if case .rich(let info) = self { return info }; return nil }
    var record: ForwardRecordInfo? { if case .record(let r) = self { return r }; return nil }
    var contactSummary: SharedContactCard? { if case .contact(let info) = self { return info.summary }; return nil }
    var location: StaticLocationCard? { if case .location(let pin) = self { return pin }; return nil }
    var web: LinkCard? { if case .web(let card) = self { return card }; return nil }
}

/// Only operational identifiers, never source text or private contact metadata.
struct ForwardBatchStamp: Codable, Equatable {
    let digest: String
    let attempt: UUID
    let part: Int
    let count: Int
    let mode: ManualForwardMode
    var card: ForwardCardKind? = nil
    var media: ReviewedForwardMedia.Kind? = nil
    var assetHash: String? = nil
    var valid: Bool { (media == nil ? assetHash == nil : assetHash.map(AttachedFile.validDigest) == true) && (media == nil || (mode == .separate && card == nil)) && (card == nil || mode == .separate) && AttachedFile.validDigest(digest) && (1...101).contains(count) && (0..<count).contains(part) }
    var combinedCard: Bool { mode == .combine && part == 0 }
}

/// The packet is used only for the local bridge call, not as outgoing card content.
struct ReviewedForwardMedia: Equatable {
    enum Kind: String, Codable { case photo, video, file, sticker }
    let kind: Kind
    let packet: Data
    let label: String
    var name: String? = nil
    var digest: String? = nil
    var combineEligible = true
    var wire: [String:Any] {
        var value: [String:Any] = ["kind":kind.rawValue, "packet":packet.base64EncodedString()]
        value["name"] = name; value["digest"] = digest
        return value
    }
}

enum ForwardAsset {
    case picture(OutgoingPicture), video(OutgoingVideo), file(PickedOutgoingFile), sticker(OutgoingSticker)
    var kind: ReviewedForwardMedia.Kind {
        switch self { case .picture: .photo; case .video: .video; case .file: .file; case .sticker: .sticker }
    }
    var fingerprint: String? {
        switch self {
        case .file(let v): v.sha256
        case .picture(let v): v.retryFingerprint
        case .video(let v): v.retryFingerprint.map { MessageForwardReview.hash([$0, MCPFileIdentity.digest(v.movie), MCPFileIdentity.digest(v.poster), String(v.seconds)]) }
        case .sticker(let v): MCPFileIdentity.digest(v.original)
        }
    }
    var preview: SentMediaSource {
        switch self { case .picture(let v): .picture(v); case .video(let v): .video(v); case .file(let v): .file(v); case .sticker(let v): .sticker(v) }
    }
    func matches(_ media: ReviewedForwardMedia) -> Bool {
        guard kind == media.kind else { return false }
        switch self {
        case .file(let v): return v.ready && v.summary.name == media.name && PrivateMessageCodec.id(for: v.summary.name) == nil
        case .sticker(let v): return v.id == media.digest
        case .picture(let v): return v.original != nil && v.original?.staging.ready == true
        case .video(let v): return v.retryFingerprint != nil && v.summary.isValid && v.original?.staging.ready == true
        }
    }
}

struct ForwardQuoteOrigin: Codable, Equatable {
    let id: String, type: Int, name: String
    func using(_ excerpt: EmbeddedQuoteExcerpt?) -> ForwardQuoteInfo? {
        guard let excerpt, excerpt.isValid else { return nil }
        let content = type == 1 ? excerpt.label : "[" + excerpt.kind.title + "]" + (excerpt.text == nil ? "" : " " + excerpt.label)
        let info = ForwardQuoteInfo(id:id,type:type,name:name,content:content)
        return info.valid ? info : nil
    }
}
struct ForwardQuoteInfo: Equatable {
    let id: String, type: Int, name: String, content: String
    var valid: Bool { TextDelivery.validServerID(id) && [1,3,42,47,48,49,66,67].contains(type) &&
        (name.isEmpty || ForwardedRecord.safe(name,max:256)) && ForwardedRecord.safe(content,max:4096) &&
        !content.contains("XME1:") && !content.contains(".xmepriv") }
    var wire: [String:Any] { ["id":id,"type":type,"name":name,"content":content] }
}
struct ReviewedForwardItem: Equatable {
    let key: MessageKey
    let time: UInt32
    let sender: String
    let name: String
    let text: String
    var card: ReviewedForwardCard? = nil
    var media: ReviewedForwardMedia? = nil
    var quoteID: String? = nil
    var quote: ForwardQuoteInfo? = nil
    var allowsCombine: Bool { card?.rich?.combined != false && card?.kind != .contact && (quoteID == nil || (quote?.id == quoteID && quote?.valid == true)) }
    func mediaAvailable(account: String, mode: ManualForwardMode) -> Bool {
        guard let media else { return true }
        let lookup: [String:Any] = ["source":key.threadID, "account":account, "id":key.serverOrLocalID,
            "time":time, "sender":sender, "media":media.wire, "combined":mode == .combine]
        guard let json = try? JSONSerialization.data(withJSONObject: lookup) else { return false }
        return json.withUnsafeBytes { xm_forward_source_eligible($0.bindMemory(to: UInt8.self).baseAddress, $0.count) != 0 }
    }
    var wire: [String: Any] {
        let format = Date.VerbatimFormatStyle(format: "\(year: .defaultDigits)-\(month: .twoDigits)-\(day: .twoDigits) \(hour: .twoDigits(clock: .twentyFourHour, hourCycle: .zeroBased)):\(minute: .twoDigits):\(second: .twoDigits)",
            locale: Locale(identifier: "en_US_POSIX"), timeZone: TimeZone(secondsFromGMT: 0)!, calendar: Calendar(identifier: .gregorian))
        var result: [String:Any] = ["id":key.serverOrLocalID, "sender":sender, "name":name, "text":text, "time":time,
                "time_label":Date(timeIntervalSince1970: Double(time)).formatted(format)]
        result["card"] = card?.wire
        result["media"] = media?.wire
        result["quote"] = quote?.wire
        return result
    }
}

struct MessageForwardReview: Identifiable {
    static let textLimit = 64 * 1024
    static func validTitle(_ title: String) -> Bool {
        ForwardedRecord.safe(title, max:1024) && !title.unicodeScalars.contains { $0.properties.generalCategory == .control }
    }
    let id = UUID()
    let account: String
    let source: String
    let recipient: String
    let recipientTitle: String
    let mode: ManualForwardMode
    let items: [ReviewedForwardItem]
    let title: String
    let note: String
    let deadline = ContinuousClock.now + .seconds(120)
    var count: Int { (mode == .combine ? 1 : items.count) + (note.isEmpty ? 0 : 1) }
    var validShape: Bool {
        (1...100).contains(items.count) && source != recipient && source != account && recipient != account &&
            Set(items.map(\.key)).count == items.count && items.allSatisfy { $0.key.threadID == source && (mode != .separate || $0.card?.rich?.separate != false) } &&
            items.allSatisfy { $0.media == nil || ($0.card == nil && (mode == .separate || $0.media?.combineEligible == true)) } &&
            (mode != .combine || (Self.validTitle(title) && items.allSatisfy { $0.allowsCombine })) &&
            (note.isEmpty || (!note.utf8.contains(0) && !note.trimmingCharacters(in:.whitespacesAndNewlines).hasPrefix("XME1:") && note.utf8.count <= Self.textLimit &&
                !note.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty))
    }
    func body(at part: Int) -> String? {
        guard (0..<count).contains(part) else { return nil }
        if !note.isEmpty, part == count - 1 { return note }
        return mode == .combine ? "合并转发" : items[part].card?.body ?? items[part].text
    }
    var digest: String {
        // A different order must not replay a partially submitted selection.
        let fields = ["forward-v1", account, source, recipient, mode.rawValue] + items.map(\.key.serverOrLocalID).sorted()
        return Self.hash(fields)
    }
    static func hash(_ fields: [String]) -> String {
        let framed = fields.map { "\($0.utf8.count):\($0)" }.joined()
        return SHA256.hash(data: Data(framed.utf8)).map { String(format: "%02x", $0) }.joined()
    }
}

struct ForwardProgress: Equatable {
    var accepted = 0
    var outcome: DeliveryPhase?
}
