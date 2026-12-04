import Foundation

private final class ForwardDisk: InboxPersistence {
    var bytes: Data?
    var readOnly = false
    func load() throws -> Data? { bytes }
    func save(_ data: Data) throws {
        if readOnly { throw CocoaError(.fileWriteNoPermission) }
        bytes = data
    }
}

@MainActor
@main
private enum ForwardedChecks {
    static func main() async throws {
        let disk = ForwardDisk()
        let store = DemoStore(liveAccount: "fixture_self", disk: disk)
        let packet = Data("synthetic retained payload".utf8)
        let stub = ForwardedRecord(title: "转发记录", summary: "待加载", transcript: nil, truncated: false,
                                  locatorHash: ForwardedRecord.hash(packet), protectedPacket: packet)
        let invalid = ForwardedRecord(title: "转发记录", summary: "待加载", transcript: nil, truncated: false,
                                     locatorHash: ForwardedRecord.hash(Data()), protectedPacket: packet)
        precondition(stub.isValid && !invalid.isValid)
        let inline = ForwardedRecord(title: "内嵌", summary: nil, transcript: "甲: 你好\n乙: [Photo]", truncated: true,
                                    locatorHash: nil, protectedPacket: nil)
        let remote = ChatMessage(id: "8", threadID: "one", body: "合并转发", outgoing: false, timestamp: 2, attachedForward: stub)
        let only = ChatMessage(id: "8", threadID: "two", body: "合并转发", outgoing: false, timestamp: 2, attachedForward: inline)
        await store.refreshLive(authorized: { true }) { _ in
            .init(cursor: [1], hasMore: false, messages: [remote, only], deferred: [])
        }
        precondition(store.forwarded(for: remote.key) == stub && store.forwarded(for: only.key) == inline)
        precondition(store.quoteOriginal(remote.key) == nil)
        let type = ForwardedText(transcript: "A: test\nB: [Sticker]", truncated: false)
        precondition(type.isValid)
        precondition(!ForwardedText(transcript: String(repeating: "x", count: 65_537), truncated: false).isValid)
        precondition(!store.retainForwarded(type, for: only.key, expected: stub))
        precondition(!store.retainForwarded(type, for: remote.key, expected: invalid))
        disk.readOnly = true
        precondition(!store.retainForwarded(type, for: remote.key, expected: stub) && store.forwarded(for: remote.key) == stub)
        disk.readOnly = false
        precondition(store.retainForwarded(type, for: remote.key, expected: stub))
        precondition(store.forwarded(for: remote.key)?.text == type)
        let reopened = DemoStore(liveAccount: "fixture_self", disk: disk)
        precondition(reopened.forwarded(for: remote.key)?.protectedPacket == nil)
        await reopened.refreshLive(authorized: { true }) { _ in
            .init(cursor: [2], hasMore: false, messages: [remote], deferred: [])
        }
        precondition(reopened.snapshot.cursor == [2] && reopened.forwarded(for: remote.key)?.text == type)
        await reopened.refreshLive(authorized: { true }) { _ in
            .init(cursor: [3], hasMore: false, messages: [], deferred: [], recalls: [remote.key])
        }
        precondition(reopened.forwarded(for: remote.key) == nil && reopened.forwarded(for: only.key) == inline)
        precondition(!reopened.retainForwarded(type, for: remote.key, expected: stub))
        // The iOS recall policy retains previously received content for read-only display.
        // It must never become a fresh expansion, forward or other write operation.
        precondition(reopened.retainedRecalledMessage(remote.key)?.attachedForward?.text == type)
        precondition(reopened.localReadMessage(remote.key, thread: remote.threadID) == nil)
        let text = ChatMessage(id: "110", threadID: "one", body: " first\nsecond ", outgoing: false, timestamp: 3)
        await reopened.refreshLive(authorized: { true }) { _ in
            .init(cursor: [4], hasMore: false, messages: [text], deferred: [])
        }
        func review(_ store: DemoStore, _ keys: [MessageKey], _ to: String = "two",
                    _ mode: ManualForwardMode = .separate, _ note: String = "") -> MessageForwardReview? {
            store.reviewMessageForward(keys: keys, to: to, mode: mode, title: "聊天记录", note: note)
        }
        precondition(review(reopened, [remote.key]) == nil && review(reopened, [only.key], "one") == nil)
        precondition(review(reopened, [text.key], "one") == nil && review(reopened, [text.key], "unknown") == nil)
        precondition(review(reopened, [text.key, text.key]) == nil)
        var secret = text
        secret.systemNoticeType = 10000
        precondition(reopened.forwardablePlainText(secret) == nil)
        let privateRecipient = PrivateThread(account: "fixture_self", peer: "two")
        let previousMode = privateRecipient.enabled
        privateRecipient.setEnabled(true)
        let privateReview = review(reopened, [text.key])
        privateRecipient.setEnabled(previousMode)
        precondition(privateReview == nil)
        let pairing = ChatMessage(id: "113", threadID: "one", body: "XME1:fixture", outgoing: false, timestamp: 3)
        precondition(reopened.forwardablePlainText(pairing) == nil)
        let another = ChatMessage(id: "111", threadID: "one", body: "next", outgoing: true, timestamp: 4)
        await reopened.refreshLive(authorized: { true }) { _ in
            .init(cursor: [5], hasMore: false, messages: [another], deferred: [])
        }
        let batch = review(reopened, [text.key, another.key], "two", .separate, "note")!
        precondition(batch.items.map(\.text) == [text.body, another.body] && batch.count == 3)
        var seen: [String] = []
        let driver: (TextSubmission, Bool) async -> TextSubmissionOutcome = { intent, combined in
            precondition(!combined && intent.confirmedRecipient == "two" && intent.mentions.isEmpty)
            precondition(reopened.ownsForwardHandoff(intent, review: batch))
            let onDisk = try! JSONDecoder().decode(InboxSnapshot.self, from: disk.bytes!)
            precondition(onDisk.messages.last?.delivery?.phase == .submitting)
            seen.append(intent.body)
            return seen.count == 1 ? .accepted("221") : .needsReview
        }
        let notAllowed = await reopened.submitMessageForward(batch, permitted: { false }, submit: driver)
        disk.readOnly = true
        let notDurable = await reopened.submitMessageForward(batch, permitted: { true }, submit: driver)
        disk.readOnly = false
        precondition(notAllowed == .init() && notDurable == .init() && seen.isEmpty)
        let partial = await reopened.submitMessageForward(batch, permitted: { true }, submit: driver)
        precondition(partial == .init(accepted: 1, outcome: .needsReview) && seen == [text.body,another.body])
        let restart = DemoStore(liveAccount: "fixture_self", disk: disk)
        let reordered = review(restart, [another.key,text.key])!
        let replay = await restart.submitMessageForward(reordered, permitted: { true }, submit: driver)
        precondition(replay.outcome == .needsReview && seen.count == 2)
        let uncertainItem = review(restart, [another.key])!
        let one = await restart.submitMessageForward(uncertainItem, permitted: { true }, submit: driver)
        precondition(one.outcome == .needsReview && seen.count == 2)
        let card = review(restart, [text.key, another.key], "two", .combine, "trailing")!
        precondition(card.items.map(\.sender) == ["one","fixture_self"] && card.count == 2)
        precondition(card.items.first?.wire["time_label"] as? String == "1970-01-01 00:00:03")
        var combinedHandoffs: [Bool] = []
        let accepted = await restart.submitMessageForward(card, permitted: { true }) { intent, combined in
            precondition(restart.ownsForwardHandoff(intent, review: card))
            combinedHandoffs.append(combined)
            return .accepted(combined ? "222" : "223")
        }
        precondition(accepted == .init(accepted: 2, outcome: .accepted) && combinedHandoffs == [true,false])
        let receipt = restart.snapshot.messages.first { $0.delivery?.serverID == "222" }!
        precondition(receipt.isLocalForwardPreview && receipt.delivery?.forwardBatch?.combinedCard == true)
        let repeated = await restart.submitMessageForward(card, permitted: { true }) { _,_ in preconditionFailure("duplicate send") }
        precondition(repeated.accepted == 0)
        await restart.refreshLive(authorized: { true }) { _ in
            .init(cursor: [6], hasMore: false, messages: [], deferred: [], recalls: [text.key])
        }
        precondition(!restart.permitsMessageForward(card) && review(restart,[text.key]) == nil)
        let pin = StaticLocationCard(latitude: 23.125, longitude: -50.5, name: "图书馆", address: "A & B",
                                     scale: 16, mapType: nil, poiId: "poi", coordinateSystem: "unknown")
        let web = LinkCard(kind: .link, title: "图书馆", summary: "开放时间", url: "https://example.com/library", source: nil, durationSeconds: nil)
        let pinRow = ChatMessage(id: "120", threadID: "one", body: "位置", outgoing: false, timestamp: 6, attachedLocation: pin)
        let webRow = ChatMessage(id: "121", threadID: "one", body: "链接卡片", outgoing: true, timestamp: 7, attachedLink: web, forwardAppType: 5)
        await restart.refreshLive(authorized: { true }) { _ in
            .init(cursor: [7], hasMore: false, messages: [pinRow,webRow], deferred: [])
        }
        let rich = review(restart, [pinRow.key,webRow.key])!
        precondition(rich.items.map(\.card) == [.location(pin),.web(web)])
        precondition(rich.items[0].wire["card"] != nil && rich.items[1].wire["card"] != nil)
        var sent: [ForwardCardKind] = []
        let done = await restart.submitMessageForward(rich, permitted: { true }) { intent, combined in
            precondition(!combined && restart.ownsForwardHandoff(intent, review: rich))
            let d = intent.delivery
            sent.append(d.forwardBatch!.card!)
            let saved = try! JSONDecoder().decode(InboxSnapshot.self, from: disk.bytes!)
            let row = saved.messages.last!
            precondition(row.delivery == d && (sent.count == 1 ? row.attachedLocation == pin : row.attachedLink == web))
            return .accepted(sent.count == 1 ? "230" : "231")
        }
        precondition(done.accepted == 2 && sent == [.location,.web])
        // A receipt owned by the earlier pin (or a non-message success) must not
        // authorize the next send. The ambiguous row must survive reopening.
        for unexpected: TextSubmissionOutcome in [.accepted("230"), .simulated, .completedFileUpload] {
            let copy = ForwardDisk(); copy.bytes = disk.bytes
            let first = DemoStore(liveAccount: "fixture_self", disk: copy)
            let request = review(first, [webRow.key, pinRow.key], "two", .separate, "stop here")!
            var calls = 0
            let stopped = await first.submitMessageForward(request, permitted: { true }) { _, _ in
                calls += 1; return unexpected
            }
            precondition(calls == 1 && stopped == .init(accepted: 0, outcome: .needsReview))
            let next = DemoStore(liveAccount: "fixture_self", disk: copy)
            let last = next.snapshot.messages.last!.delivery!
            precondition(last.phase == .needsReview && last.serverID == nil && last.completedUploadPending != true)
            let retry = review(next, [webRow.key])!
            let held = await next.submitMessageForward(retry, permitted: { true }) { _, _ in preconditionFailure("ambiguous receipt replay") }
            precondition(held == .init(accepted: 0, outcome: .needsReview))
        }
        let restored = DemoStore(liveAccount: "fixture_self", disk: disk)
        let mixed = review(restored, [pinRow.key,webRow.key,another.key], "two", .combine)!
        precondition(mixed.items.count == 3 && mixed.body(at: 0) == "合并转发")
        let pending = await restored.submitMessageForward(mixed, permitted: { true }) { intent, combined in
            precondition(combined && restored.ownsForwardHandoff(intent, review: mixed)); return .needsReview
        }
        precondition(pending.outcome == .needsReview)
        let envelope = ChatMessage(id: "124", threadID: "one", body: "文件", outgoing: false, timestamp: 8,
                                   attachedFile: .init(name: PrivateMessageCodec.filename(UUID()), byteCount: 8, protectedPacket: packet))
        precondition(restored.forwardCandidateLabel(envelope) == nil)
        // A synthetic AddMsg so Swift exercises the same offline Rust preflight as the UI.
        func addMsg(_ kind: Int, _ xml: String, id: Int, at: Int) -> Data {
            func n(_ value: Int) -> [UInt8] {
                var v = value, b: [UInt8] = []
                while v >= 128 { b.append(UInt8(v & 127) | 128); v >>= 7 }
                return b + [UInt8(v)]
            }
            func field(_ tag:Int,_ bytes:[UInt8]) -> [UInt8] { n(tag * 8 + 2) + n(bytes.count) + bytes }
            var b: [UInt8] = [8,1]
            b += field(2,field(1,Array("one".utf8))); b += field(3,field(1,Array("fixture_self".utf8)))
            b += [32] + n(kind); b += field(5,field(1,Array(xml.utf8))); b += [48,0,56,0]
            b += field(8,[8,0,18,0]); b += [72] + n(at) + [96] + n(id)
            return Data(b)
        }
        let aes = "000102030405060708090a0b0c0d0e0f", sum = "0123456789abcdef0123456789abcdef"
        let imagePacket = addMsg(3,"<msg><img cdnmidimgurl='standard' aeskey='\(aes)' length='32'/></msg>",id:125,at:8)
        let eligiblePhoto = ChatMessage(id: "125", threadID: "one", body: "图片", outgoing: false, timestamp: 8,
                                        attachedImage: .init(variants: [.standard], protectedPacket: imagePacket))
        let thumbnail = ChatMessage(id: "126", threadID: "one", body: "图片", outgoing: false, timestamp: 9,
                                    attachedImage: .init(variants: [.thumbnail], protectedPacket: packet))
        await restored.refreshLive(authorized: { true }) { _ in
            .init(cursor: [8], hasMore: false, messages: [eligiblePhoto,thumbnail], deferred: [])
        }
        precondition(review(restored,[eligiblePhoto.key]) != nil && review(restored,[thumbnail.key],"two",.combine) == nil)
        let media = review(restored,[eligiblePhoto.key,pinRow.key],"two",.combine)!
        precondition(media.items[0].media?.kind == .photo && media.items[0].wire["media"] != nil && restored.permitsMessageForward(media))
        await restored.refreshLive(authorized: { true }) { _ in
            .init(cursor: [9], hasMore: false, messages: [], deferred: [], recalls: [eligiblePhoto.key])
        }
        precondition(!restored.permitsMessageForward(media))
        let bytes = Data("fixture only".utf8)
        let file = try OutgoingFile(name: "notes.txt", bytes: bytes)
        let filePacket = addMsg(49,"<msg><appmsg><type>6</type><title>notes.txt</title><md5>\(sum)</md5><appattach><cdnattachurl>file</cdnattachurl><aeskey>\(aes)</aeskey><totallen>\(bytes.count)</totallen></appattach></appmsg></msg>",id:130,at:10)
        let fileRow = ChatMessage(id:"130", threadID:"one", body:"文件", outgoing:false, timestamp:10,
                                  attachedFile:.init(name:file.name, byteCount:UInt64(bytes.count), protectedPacket:filePacket))
        let sticker = try OutgoingSticker.builtin(0)
        let stickerPacket = addMsg(47,"<msg><emoji len='\(sticker.original.count)' md5='\(sticker.id)' cdnurl='https://wxapp.tc.qq.com/example'/></msg>",id:131,at:11)
        let stickerRow = ChatMessage(id:"131", threadID:"one", body:"表情", outgoing:false, timestamp:11,
                                    attachedSticker:.init(digest:sticker.id, protectedPacket:stickerPacket))
        await restored.refreshLive(authorized:{true}) { _ in .init(cursor:[10],hasMore:false,messages:[fileRow,stickerRow],deferred:[]) }
        let individual = review(restored,[fileRow.key,stickerRow.key],"two",.separate,"附言")!
        var positions:[Int] = []
        let unknown = await restored.submitMessageForward(individual, permitted:{true}, prepareAsset:{ item in
            item.key == fileRow.key ? .file(.ordinary(file)) : .sticker(sticker)
        }, submitAsset:{ asset,d in
            precondition(restored.ownsForwardAsset(asset,delivery:d,review:individual))
            let changed = try! OutgoingFile(name:file.name,bytes:Data("other bytes".utf8))
            precondition(!restored.ownsForwardAsset(.file(.ordinary(changed)),delivery:d,review:individual))
            positions.append(d.forwardBatch!.part)
            return d.forwardBatch!.part == 0 ? .accepted("260") : .needsReview
        }) { _,_ in preconditionFailure("must stop before note") }
        precondition(unknown.accepted == 1 && unknown.outcome == .needsReview && positions == [0,1])
        let restarted = DemoStore(liveAccount:"fixture_self",disk:disk)
        let again = review(restarted,[fileRow.key,stickerRow.key],"two",.separate,"附言")!
        let held = await restarted.submitMessageForward(again, permitted:{true}, prepareAsset:{ _ in preconditionFailure("must not read") },
            submitAsset:{ _,_ in preconditionFailure("must not replay") }) { _,_ in preconditionFailure("must not send") }
        precondition(held.outcome == .needsReview)
        // Prepare a real movie and JPEG through the normal iOS outgoing importers.
        let fixtureURL = URL(fileURLWithPath:#filePath).deletingLastPathComponent().deletingLastPathComponent()
            .deletingLastPathComponent().appendingPathComponent("native-client-rust/crates/wechat-simulator/fixtures/sample.mp4")
        let movie = try await PickedVideo.importMovie(fixtureURL, original:true).payload
        let tempPhoto = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString + ".jpg")
        defer { try? FileManager.default.removeItem(at: tempPhoto) }
        try movie.poster.write(to: tempPhoto)
        let photo = try PickedOriginalPhoto.importImage(tempPhoto).picture
        let movieSize = movie.original!.staging.expectedBytes
        let moviePacket = addMsg(43,"<msg><videomsg cdnvideourl='movie' aeskey='\(aes)' length='\(movieSize)' playlength='\(movie.seconds)'/></msg>",id:132,at:12)
        let movieRow = ChatMessage(id:"132",threadID:"one",body:"视频",outgoing:false,timestamp:12,
            attachedVideo:.init(seconds:movie.seconds,copies:[.init(kind:.standard,byteCount:movieSize)],protectedPacket:moviePacket))
        let photoPacket = addMsg(3,"<msg><img cdnmidimgurl='photo' aeskey='\(aes)' length='\(movie.poster.count)'/></msg>",id:133,at:13)
        let photoRow = ChatMessage(id:"133",threadID:"one",body:"图片",outgoing:false,timestamp:13,
            attachedImage:.init(variants:[.standard],protectedPacket:photoPacket))
        await restarted.refreshLive(authorized:{true}) { _ in .init(cursor:[11],hasMore:false,messages:[movieRow,photoRow],deferred:[]) }
        let pair = review(restarted,[movieRow.key,photoRow.key])!
        var permitted = true
        let cancelled = await restarted.submitMessageForward(pair,permitted:{permitted},prepareAsset:{ _ in
            permitted = false; return .video(movie)
        },submitAsset:{ _,_ in preconditionFailure("revoked during download") }) { _,_ in preconditionFailure("unexpected text") }
        precondition(cancelled.outcome == .notSubmitted && cancelled.accepted == 0)
        let movieThenPhoto = await restarted.submitMessageForward(pair,permitted:{true},prepareAsset:{ item in
            item.key == movieRow.key ? .video(movie) : .picture(photo)
        },submitAsset:{ asset,d in
            precondition(restarted.ownsForwardAsset(asset,delivery:d,review:pair))
            return .accepted(asset.kind == .video ? "262" : "263")
        }) { _,_ in preconditionFailure("media flattened") }
        precondition(movieThenPhoto.accepted == 2)
        func projected(_ kind: Int, _ xml: String, _ id: Int, _ at: Int) throws -> ChatMessage {
            try RustSync.reproject([.init(kind: 5, payload:Array(addMsg(kind,xml,id:id,at:at)))],account:"fixture_self").messages.first!
        }
        let contact = try projected(42,"<msg username='wxid_shared' nickname='F &amp; S' alias='public' antispamticket='test-only-ticket'/>",140,20)
        let replyXML = "<msg><appmsg><type>57</type><title>Reply</title><refermsg><type>1</type><svrid>111</svrid><fromusr>fixture_self</fromusr><displayname>A</displayname><content>next</content></refermsg></appmsg></msg>"
        let reply = try projected(49,replyXML,141,21)
        let blocked = try projected(49,replyXML.replacingOccurrences(of:"</title>",with:"</title><disableforward>1</disableforward>"),142,22)
        let disabledLink = try projected(49,"<msg><appmsg><type>5</type><title>D</title><url>https://example.com</url><weappinfo><disableforward>1</disableforward></weappinfo></appmsg></msg>",143,23)
        var legacyContact = contact
        legacyContact.attachedContact?.forwardInfo = nil
        await restarted.refreshLive(authorized:{true}) { _ in .init(cursor:[12],hasMore:false,messages:[legacyContact,reply,blocked,disabledLink],deferred:[]) }
        let single = review(restarted,[legacyContact.key,reply.key])!
        precondition(single.items[0].card?.contactSummary?.protectedPacket == nil && single.body(at:1) == "Reply")
        precondition(review(restarted,[legacyContact.key],"two",.combine) == nil && review(restarted,[blocked.key]) == nil && review(restarted,[disabledLink.key]) == nil)
        let combined = review(restarted,[reply.key],"two",.combine)!
        precondition(combined.items[0].quote?.content == "next" && combined.items[0].quote?.id == "111")
        var issued = 0
        let completed = await restarted.submitMessageForward(single,permitted:{true}) { intent,isCombined in
            precondition(!isCombined && restarted.ownsForwardHandoff(intent,review:single))
            if issued == 0 {
                let row = try! JSONDecoder().decode(InboxSnapshot.self,from:disk.bytes!).messages.last!
                precondition(row.attachedContact?.username == "wxid_shared" && row.attachedContact?.protectedPacket == nil && row.attachedContact?.hasTicket == nil && intent.delivery.forwardBatch?.card == .contact)
            } else {precondition(intent.body == "Reply" && intent.delivery.forwardBatch?.card == nil && intent.quote == nil)}
            issued += 1; return .accepted(String(270 + issued))
        }
        precondition(completed.accepted == 2)
        let sentContact = restarted.snapshot.messages.first { $0.delivery?.serverID == "271" }!
        func cardEcho(_ peer: String, _ outgoing: Bool, _ card: SharedContactCard?) -> ChatMessage {
            ChatMessage(id: "271", threadID: peer, body: "联系人名片", outgoing: outgoing, timestamp: 42, attachedContact: card)
        }
        let syncedCard = cardEcho("two", true, contact.attachedContact)
        let anotherContact = try projected(42, "<msg username='wxid_else' nickname='F &amp; S'/>", 145, 25)
        precondition(DemoStore.projectVisible([sentContact, syncedCard], recalled: []).map(\.key) == [syncedCard.key])
        for wrong in [cardEcho("one", true, contact.attachedContact), cardEcho("two", false, contact.attachedContact),
                      cardEcho("two", true, anotherContact.attachedContact), cardEcho("two", true, nil)] {
            precondition(DemoStore.projectVisible([sentContact, wrong], recalled: []).contains { $0.key == sentContact.key })
        }

        await restarted.refreshLive(authorized:{true}) { _ in .init(cursor:[13],hasMore:false,messages:[],deferred:[],recalls:[another.key]) }
        precondition(!restarted.permitsMessageForward(combined))
        let recordItem = "<recordinfo><title>Fixture</title><datalist count='1'><dataitem datatype='1' dataid='d1'><sourcename>A</sourcename><datadesc>T &amp; T</datadesc><fromnewmsgid>45</fromnewmsgid></dataitem></datalist></recordinfo>"
        let recordXML = "<msg><appmsg><type>19</type><title>Fixture</title><recorditem>\(recordItem)</recorditem><appattach><attachid>outer-private-field</attachid></appattach></appmsg></msg>"
        let originalHistory = try projected(49, recordXML, 150, 30)
        let restrictedHistory = try projected(49, recordXML.replacingOccurrences(of:"</title><recorditem>",with:"</title><disableforward>1</disableforward><recorditem>"),151,31)
        let unknownHistory = try projected(49, recordXML.replacingOccurrences(of:"</datadesc>",with:"</datadesc><tpauthkey>hidden</tpauthkey>"),152,32)
        await restarted.refreshLive(authorized:{true}) { _ in .init(cursor:[14],hasMore:false,messages:[originalHistory,restrictedHistory,unknownHistory],deferred:[]) }
        let historyStore = DemoStore(liveAccount:"fixture_self",disk:disk)
        let once = review(historyStore,[originalHistory.key])!, nested = review(historyStore,[originalHistory.key],"two",.combine)!
        let info = once.items[0].card!.record!
        precondition(info.transcript.contains("T & T") && info.reviewedFields.contains("消息编号：45") && !info.xml.contains("outer-private"))
        precondition(once.body(at:0) == "合并转发" && nested.items[0].card?.record == info)
        precondition(review(historyStore,[unknownHistory.key]) == nil && review(historyStore,[restrictedHistory.key]) == nil)
        let sentHistory = await historyStore.submitMessageForward(once,permitted:{true}) { intent,combined in
            precondition(!combined && historyStore.ownsForwardHandoff(intent,review:once))
            let row = try! JSONDecoder().decode(InboxSnapshot.self,from:disk.bytes!).messages.last!
            precondition(row.isLocalForwardPreview && row.attachedForward == info.receipt && row.attachedForward?.shareRecord == nil)
            return .accepted("291")
        }
        precondition(sentHistory.accepted == 1)
        await historyStore.refreshLive(authorized:{true}) { _ in .init(cursor:[15],hasMore:false,messages:[],deferred:[],recalls:[originalHistory.key]) }
        let refused = await historyStore.submitMessageForward(nested,permitted:{true}) { _,_ in preconditionFailure("recalled record sent") }
        precondition(refused.accepted == 0)
        let fullText = String(repeating:"界",count:21_845) + "a"
        precondition(fullText.utf8.count == 65_536)
        let long = ChatMessage(id:"160",threadID:"one",body:fullText,outgoing:false,timestamp:40)
        let overflow = ChatMessage(id:"161",threadID:"one",body:fullText+"b",outgoing:false,timestamp:41)
        await historyStore.refreshLive(authorized:{true}) { _ in .init(cursor:[16],hasMore:false,messages:[long,overflow],deferred:[]) }
        let title = String(repeating:"T",count:1024)
        let bundle = historyStore.reviewMessageForward(keys:[long.key],to:"two",mode:.combine,title:title,note:fullText)!
        precondition(bundle.validShape && bundle.items[0].text.utf8.elementsEqual(fullText.utf8))
        precondition(historyStore.reviewMessageForward(keys:[long.key],to:"two",mode:.combine,title:title+"T",note:"") == nil)
        precondition(review(historyStore,[overflow.key]) == nil && review(historyStore,[long.key],"two",.separate,fullText+"b") == nil)
        let textBatch=review(historyStore,[long.key],"two",.separate,fullText)!
        let delivered=await historyStore.submitMessageForward(textBatch,permitted:{true}) { intent,combined in
            precondition(!combined && historyStore.ownsForwardHandoff(intent,review:textBatch) && intent.body.utf8.elementsEqual(fullText.utf8))
            let row=try! JSONDecoder().decode(InboxSnapshot.self,from:disk.bytes!).messages.last!
            precondition(row.body.utf8.elementsEqual(fullText.utf8))
            var ordinary=intent.delivery;ordinary.forwardBatch=nil;ordinary.manualForwardFingerprint=nil
            precondition(!ordinary.validates(message:row,in:"fixture_self"))
            return .accepted(String(300+intent.delivery.forwardBatch!.part))
        }
        precondition(delivered.accepted==2)
        func shared(_ type:Int,_ content:String,_ id:Int)throws->ChatMessage{
            try projected(49,"<msg><appmsg><type>\(type)</type>\(content)</appmsg></msg>",id,50)
        }
        let music=try shared(3,"<title>Track</title><url>https://example.com/song</url>",170)
        let app=try shared(33,"<title>Menu</title><weappinfo><appid>wx1234567890abcdef</appid><username>gh_fixture@app</username><pagepath>pages/menu/home</pagepath></weappinfo>",171)
        let noteRow=try shared(24,"<title>Note</title><des>Excerpt</des><url>https://private.invalid/body</url>",172)
        let privateApp=try shared(33,"<title>Menu</title><weappinfo><appid>wx1234567890abcdef</appid><username>gh_fixture@app</username><pagepath>pages/menu?q=private</pagepath></weappinfo>",173)
        let bannedMusic=try shared(3,"<title>Track</title><url>https://example.com/song</url><disableforward>1</disableforward>",174)
        let restrictedMedia=try shared(4,"<title>Clip</title><url>https://example.com/view</url><dataurl>https://private.invalid/stream?token=x</dataurl>",175)
        await historyStore.refreshLive(authorized:{true}) { _ in .init(cursor:[17],hasMore:false,messages:[music,app,noteRow,privateApp,bannedMusic,restrictedMedia],deferred:[]) }
        let appStore=DemoStore(liveAccount:"fixture_self",disk:disk)
        let cards=review(appStore,[music.key,app.key])!, mixedApps=review(appStore,[app.key,noteRow.key,restrictedMedia.key],"two",.combine)!
        precondition(cards.items.map { $0.card?.rich?.kind } == [3,33])
        precondition(mixedApps.items.count==3 && !(mixedApps.items[1].card?.detail.contains("private") ?? true))
        precondition(review(appStore,[privateApp.key],"two",.combine)==nil && review(appStore,[bannedMusic.key])==nil)
        precondition(review(appStore,[restrictedMedia.key])==nil && review(appStore,[noteRow.key])==nil)
        let appDone=await appStore.submitMessageForward(cards,permitted:{true}){intent,combined in
            precondition(!combined && appStore.ownsForwardHandoff(intent,review:cards))
            let row=try! JSONDecoder().decode(InboxSnapshot.self,from:disk.bytes!).messages.last!
            precondition(row.validRichCard && row.forwardRich == cards.items[intent.delivery.forwardBatch!.part].card?.rich)
            return .accepted(String(310+intent.delivery.forwardBatch!.part))
        }
        precondition(appDone.accepted==2)
        let appAfter=DemoStore(liveAccount:"fixture_self",disk:disk)
        let local=appAfter.snapshot.messages.first{$0.delivery?.serverID=="311"}!
        var echo=ChatMessage(id:"311", threadID:"two", body:app.body, outgoing:true,timestamp:70,
            applicationMessage:app.applicationMessage,forwardAppType:33,forwardRich:app.forwardRich)
        precondition(DemoStore.projectVisible([local,echo],recalled:[]).map(\.key)==[echo.key])
        echo.forwardRich=music.forwardRich
        precondition(DemoStore.projectVisible([local,echo],recalled:[]).contains{$0.key==local.key})
        await appAfter.refreshLive(authorized:{true}) { _ in .init(cursor:[18],hasMore:false,messages:[],deferred:[],recalls:[app.key]) }
        precondition(!appAfter.permitsMessageForward(mixedApps))
        let fallback=try shared(53,"<title>Public</title><url>https://example.com/post?id=4</url>",180)
        let privateFallback=try shared(68,"<title>T</title><url>https://example.com/?ticket=private</url>",181)
        let revokedFallback=try shared(53,"<title>Public</title><disableforward>1</disableforward><url>https://example.com/post?id=4</url>",180)
        await appAfter.refreshLive(authorized:{true}) { _ in .init(cursor:[19],hasMore:false,messages:[fallback,privateFallback],deferred:[]) }
        let fallbackStore=DemoStore(liveAccount:"fixture_self",disk:disk)
        precondition(fallback.forwardRich?.separate==false && privateFallback.forwardRich==nil && privateFallback.isUnsupportedApplicationMessage)
        precondition(review(fallbackStore,[fallback.key]) == nil && review(fallbackStore,[privateFallback.key],"two",.combine)==nil)
        let publicRecord=review(fallbackStore,[fallback.key],"two",.combine)!
        precondition(publicRecord.items[0].card?.rich?.fields["url"]=="https://example.com/post?id=4")
        await fallbackStore.refreshLive(authorized:{true}) { _ in .init(cursor:[20],hasMore:false,messages:[revokedFallback],deferred:[]) }
        let checkedAgain=DemoStore(liveAccount:"fixture_self",disk:disk)
        precondition(checkedAgain.snapshot.cursor==[20] && !checkedAgain.permitsMessageForward(publicRecord))
        precondition(review(checkedAgain,[fallback.key],"two",.combine)==nil)
        print("Forwarded checks passed: scoped retrieval, checked text/cards/media, original-file staging, typed outbox, recall and no ambiguous replay.")
    }
}
