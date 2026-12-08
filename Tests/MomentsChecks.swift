import Foundation

@main
private enum MomentsChecks {
    static func check(_ value: Bool) { precondition(value) }
    static func fails(_ body: () throws -> Void) {
        do { try body(); preconditionFailure("Expected refusal") } catch {}
    }
    static func fixture() -> [String: Any] {
        ["id":"18446744073709551615", "publisher":"fixture_self", "nickname":"本人", "created_at":100,
         "content":"测试动态", "media_count":2, "media":[], "liked":false, "like_count":0, "comment_count":1,
         "likes":[], "comments":[["id":-7, "username":"fixture_self", "nickname":"本人", "content":"普通评论", "created_at":101]],
         "version":String(repeating:"a",count:64)]
    }
    static func decode(_ value: [String: Any]) throws -> MomentPost {
        try JSONDecoder().decode(MomentPost.self, from: JSONSerialization.data(withJSONObject:value))
    }
    static func main() throws {
        let post = try decode(fixture())
        precondition(post.valid && post.id == "18446744073709551615" && post.comments[0].id == -7)
        for (key,value) in [("id","018446744073709551615"),("id","0"),("id","18446744073709551616"),("version",String(repeating:"z",count:64))] {
            var object=fixture();object[key]=value
            check(try !decode(object).valid)
        }
        var object=fixture();object["id"]=18446744073709551615 as UInt64
        fails { _ = try decode(object) }
        object=fixture();object["comments"]=[["id":4294967297 as UInt64,"username":"fixture_self","nickname":"","content":"x","created_at":1]]
        fails { _ = try decode(object) }
        let snapshot=MomentsSnapshot(account:"fixture_self",posts:[post],canLoadMore:true,limited:false)
        precondition(snapshot.valid)
        precondition(!MomentsSnapshot(account:"fixture_self",posts:[post,post],canLoadMore:true,limited:false).valid)
        let error=try JSONDecoder().decode(MomentsReadFailure.self,from:Data(#"{"reason":"service_rejected","code":-9}"#.utf8))
        precondition(error.message.contains("-9"))
        let media=try JSONDecoder().decode(MomentMedia.self,from:Data(#"{"index":0,"media_type":2,"preview_available":false,"original_available":false,"source_hosts":["cdn.example.invalid"],"unavailable_reason":"host_or_address_rejected"}"#.utf8))
        precondition(media.valid && media.sourceIssue.contains("cdn.example.invalid"))
        let diagnostic=try JSONDecoder().decode(MomentMediaDiagnostic.self,from:Data(#"{"code":"media_http","stage":"http","host":"mmsns.qpic.cn","http_status":403}"#.utf8))
        precondition(diagnostic.label.contains("M-HTTP") && diagnostic.label.contains("403") && !diagnostic.label.contains("https://"))

        let cdnDiagnostic=try JSONDecoder().decode(MomentMediaDiagnostic.self,from:Data(#"{"code":"media_http","stage":"http","http_status":400,"cdn_errno":-106}"#.utf8))
        precondition(cdnDiagnostic.label.contains("CDN -106"))

        let archived = MomentArchiveRecord(account: "fixture_self", post: post, sealed: "opaque-sealed-data", schema: 1)
        check(post.deleteAccepted == nil && post.archiveVersion == post.version)
        var acknowledgedObject = fixture(); acknowledgedObject["delete_accepted"] = true
        let acknowledged = try decode(acknowledgedObject)
        check(acknowledged.valid && acknowledged.deleteAccepted == true && acknowledged.archiveVersion != post.archiveVersion)
        check(MomentsSnapshot(account: "fixture_self", posts: [acknowledged], canLoadMore: false, limited: false).valid)
        check(!MomentsSnapshot(account: "foreign_account", posts: [acknowledged], canLoadMore: false, limited: false).valid)
        let retained = MomentArchiveRecord(account: "fixture_self", post: acknowledged, sealed: "opaque-sealed-data", schema: 2)
        let retainedAgain = try JSONDecoder().decode(MomentArchiveRecord.self, from: JSONEncoder().encode(retained))
        check(retainedAgain.valid && retainedAgain.post?.deleteAccepted == true && retainedAgain.post?.content == post.content)
        check(!MomentArchiveRecord(account: "foreign_account", post: acknowledged, sealed: "opaque-sealed-data", schema: 2).valid)
        acknowledgedObject["delete_accepted"] = "true"
        fails { _ = try decode(acknowledgedObject) }
        var remoteDeletedObject = fixture(); remoteDeletedObject["remote_deleted"] = true
        let remoteDeleted = try decode(remoteDeletedObject)
        check(remoteDeleted.valid && remoteDeleted.remoteDeleted == true && remoteDeleted.archiveVersion != post.archiveVersion)
        let archiveBytes = try JSONEncoder().encode(archived)
        let restored = try JSONDecoder().decode(MomentArchiveRecord.self, from: archiveBytes)
        precondition(restored.valid && restored.post?.id == post.id && restored.post?.version == post.version)
        precondition(!String(decoding: archiveBytes, as: UTF8.self).contains("https://"))
        precondition(!MomentArchiveRecord(account: "fixture_self", post: post, sealed: "", schema: 1).valid)

        let publicCard = MomentShare(kind: "article", title: "合成文章", source: "合成公众号", publicURL: "https://mp.weixin.qq.com/s/fixture?sn=public")
        precondition(publicCard.valid && publicCard.destination != nil && publicCard.sourceLabel == "公众号 · 合成公众号")
        let channelCard = MomentShare(kind: "channels", title: "合成视频", source: "合成作者", publicURL: nil)
        precondition(channelCard.valid && channelCard.sourceLabel == "视频号 · 合成作者" && channelCard.destination == nil)
        let liveCard = MomentShare(kind: "channels_live", title: "合成直播", source: "合成主播", publicURL: nil)
        precondition(liveCard.valid && liveCard.sourceLabel == "视频号直播 · 合成主播")
        let musicCard = MomentShare(kind: "music", title: "合成歌曲", source: "合成歌手", publicURL: nil)
        precondition(musicCard.valid && musicCard.sourceLabel == "音乐 · 合成歌手")
        let miniCard = MomentShare(kind: "mini_program", title: "合成小程序", source: "合成商户", publicURL: nil)
        precondition(miniCard.valid && miniCard.sourceLabel == "小程序 · 合成商户")
        for uri in ["https://mp.weixin.qq.com.evil.invalid/s/x", "https://user@mp.weixin.qq.com/s/x", "https://mp.weixin.qq.com/s/x?pass_ticket=private", "https://mp.weixin.qq.com/s/x?%74oken=private", "file:///tmp/x"] {
            precondition(!MomentShare(kind: "article", title: "x", source: "", publicURL: uri).valid)
        }
        var withCard = fixture()
        withCard["share"] = ["kind":"article", "title":"合成文章", "source":"合成公众号", "public_url":"https://mp.weixin.qq.com/s/fixture"]
        withCard["media"] = [["index":0,"media_type":6,"width":1080,"height":1440,"preview_available":true,"original_available":true,"source_hosts":["szzjwxsns.video.qq.com"]]]
        let enriched = try decode(withCard)
        precondition(enriched.valid && enriched.share?.title == "合成文章" && enriched.media[0].width == 1080)
        for (width,height) in [(1080.0,1440.0),(1920.0,1080.0),(400.0,2000.0)] {
            for available in [180.0,300.0,430.0] {
                let size = MomentMediaLayout.singleSize(availableWidth: available, ratio: width/height)
                precondition(size.width <= available && size.width <= 300 && size.height <= 360.001)
                precondition(abs(size.width/size.height - width/height) < 0.00001)
            }
        }
        precondition(MomentMediaLayout.ratio(width: nil, height: nil, fallback: 1.5) == 1.5)
        precondition(MomentArchiveRecord(account: "fixture_self", post: enriched, sealed: "opaque", schema: 2).valid)
        precondition(!MomentArchiveRecord(account: "fixture_self", post: enriched, sealed: "opaque", schema: 3).valid)

        for status in ["accepted", "accepted_sync_pending", "needs_review", "not_submitted", "rejected"] {
            let outcome = MomentsOutcome(operation: "fixture", post: post.id, status: status, reason: "fixture")
            check(outcome.canFinishSubmission(kind: "delete_post", archivePersisted: false) == ["accepted", "not_submitted", "rejected"].contains(status))
            check(outcome.canFinishSubmission(kind: "delete_post", archivePersisted: true) == ["accepted", "not_submitted", "rejected"].contains(status))
            check(outcome.canFinishSubmission(kind: "comment", archivePersisted: false) == ["accepted", "not_submitted", "rejected"].contains(status))
        }

        for total in [0, 1, 8, 9, 10, 32, 128] {
            check(MomentDisplayPolicy.visibleCount(total: total, expanded: false) == min(total, 9))
            check(MomentDisplayPolicy.visibleCount(total: total, expanded: true) == total)
        }
        check(MomentDisplayPolicy.timestamp(1_700_000_001, timeZone: TimeZone(secondsFromGMT: 0)!) == "2023-11-14 22:13:21")
        let kinds: [MomentCompositionKind] = [.empty, .text, .images, .textImages, .videos, .textVideos, .imagesVideos, .all]
        for flags in 0..<8 {
            check(MomentCompositionKind.classify(text: flags & 1 == 0 ? " \n" : "正文", images: flags & 2, videos: flags & 4) == kinds[flags])
        }

        // Publish validation checks for the 5 confirmed shapes and explicit rejections.
        check(MomentPublishValidation.evaluate(text: "   ", images: 0, videos: 0, totalMediaBytes: 0) == .empty)
        check(MomentPublishValidation.evaluate(text: "hello", images: 0, videos: 0, totalMediaBytes: 0) == .ready(mediaKind: "none"))
        check(MomentPublishValidation.evaluate(text: "", images: 1, videos: 0, totalMediaBytes: 1024) == .ready(mediaKind: "images"))
        check(MomentPublishValidation.evaluate(text: "caption", images: 9, videos: 0, totalMediaBytes: 1024) == .ready(mediaKind: "images"))
        check(MomentPublishValidation.evaluate(text: "", images: 0, videos: 1, totalMediaBytes: 1024) == .ready(mediaKind: "video"))
        check(MomentPublishValidation.evaluate(text: "video text", images: 0, videos: 1, totalMediaBytes: 1024) == .ready(mediaKind: "video"))
        check(MomentPublishValidation.evaluate(text: "mixed", images: 1, videos: 1, totalMediaBytes: 1024) == .mixedMediaUnsupported)
        check(MomentPublishValidation.evaluate(text: "", images: 10, videos: 0, totalMediaBytes: 1024) == .tooManyImages)
        check(MomentPublishValidation.evaluate(text: "", images: 0, videos: 2, totalMediaBytes: 1024) == .tooManyVideos)
        check(MomentPublishValidation.evaluate(text: String(repeating: "a", count: 16385), images: 0, videos: 0, totalMediaBytes: 0) == .textTooLong)
        check(MomentPublishValidation.evaluate(text: "", images: 1, videos: 0, totalMediaBytes: 64 * 1024 * 1024 + 1) == .mediaTooLarge)
        let linkCard = MomentDraftShareCard.link(title: "合成链接", description: "", url: "https://example.com/a", thumbURL: "", sourceName: "示例")
        check(MomentPublishValidation.evaluate(text: "", images: 0, videos: 0, totalMediaBytes: 0, shareCard: linkCard) == .ready(mediaKind: "share_card"))
        check(MomentPublishValidation.evaluate(text: "", images: 1, videos: 0, totalMediaBytes: 1024, shareCard: linkCard) == .shareCardWithMediaUnsupported)
        let badLink = MomentDraftShareCard.link(title: "坏链接", description: "", url: "javascript:alert(1)", thumbURL: "", sourceName: "")
        check(badLink.validationError != nil)
        check(linkCard.wireDictionary["kind"] as? String == "link")

        for (status, expectedNoArchive, expectedArchived) in [
            ("not_submitted", true, true),
            ("rejected", true, true),
            ("accepted", true, true),
            ("accepted_sync_pending", false, false),
            ("needs_review", false, false),
        ] {
            let outcome = MomentsPublishOutcome(operation: "op", status: status, reason: "platform_report_unavailable", postId: nil, code: nil)
            check(outcome.canFinishSubmission(archivePersisted: false) == expectedNoArchive)
            check(outcome.canFinishSubmission(archivePersisted: true) == expectedArchived)
            check(!outcome.userMessage(archivePersisted: true).isEmpty)
        }

        let directory=FileManager.default.temporaryDirectory.appendingPathComponent("MomentsChecks-\(UUID())")
        defer { try? FileManager.default.removeItem(at:directory) }
        let url=directory.appendingPathComponent("pending.json")
        let ledger=MomentsSubmissionLedger(url:url)
        check(try ledger.read().isEmpty)
        let pending=MomentsPending(id:UUID(),account:"fixture_self",post:post.id,kind:"comment",createdAt:.now)
        try ledger.reserve(pending)
        check(try MomentsSubmissionLedger(url:url).read().first?.id == pending.id)
        fails { try ledger.reserve(pending) }
        fails { try ledger.reserve(.init(id:UUID(),account:"fixture_self",post:post.id,kind:"like",createdAt:.now)) }
        try ledger.finish(pending.id,account:"another_account")
        check(try ledger.read().count == 1)
        let other=MomentsPending(id:UUID(),account:"another_account",post:post.id,kind:"like",createdAt:.now)
        try ledger.reserve(other)
        fails { try ledger.reserve(.init(id:pending.id,account:"third_account",post:"1",kind:"like",createdAt:.now)) }
        try ledger.finish(pending.id,account:"fixture_self")
        check(try ledger.read().count == 1)
        let deleting = MomentsPending(id: UUID(), account: "fixture_self", post: post.id, kind: "delete_post", createdAt: .now)
        try ledger.reserve(deleting)
        check(try MomentsSubmissionLedger(url: url).read().contains { $0.id == deleting.id && $0.kind == "delete_post" })
        fails { try ledger.reserve(.init(id: UUID(), account: "fixture_self", post: post.id, kind: "comment", createdAt: .now)) }
        try ledger.finish(deleting.id, account: "fixture_self")
        let publishing = MomentsPending(
            id: UUID(),
            account: "fixture_self",
            post: "publish:0123456789abcdef0123456789abcdef",
            kind: "publish",
            createdAt: .now,
            contentDigest: MomentsPending.contentDigest(for: "测试动态"),
            mediaCount: 0,
            hasShareCard: false
        )
        try ledger.reserve(publishing)
        try ledger.updateExpectedPostId(publishing.id, account: "fixture_self", postId: "4242")
        check(try ledger.read().contains { $0.id == publishing.id && $0.kind == "publish" && $0.expectedPostId == "4242" })
        // Concurrent publish for same account must be rejected until resolved.
        fails { try ledger.reserve(.init(id: UUID(), account: "fixture_self", post: "publish:fedcba9876543210fedcba9876543210", kind: "publish", createdAt: .now)) }
        // Malformed publish post token must be rejected.
        fails { try ledger.reserve(.init(id: UUID(), account: "another_account", post: "publish:short", kind: "publish", createdAt: .now)) }
        try ledger.finish(publishing.id, account: "fixture_self")
        let persisted=String(decoding:try Data(contentsOf:url),as:UTF8.self)
        precondition(!persisted.contains("content") && !persisted.contains("测试动态") && !persisted.contains("普通评论"))
        // Verify publish matching & legacy JSON decoding without optional fields.
        let now = Date(timeIntervalSince1970: 1_700_000_000)
        let ownPublished = MomentPost(id: "5001", publisher: "fixture_self", nickname: "me", createdAt: 1_700_000_005, content: "测试动态", mediaCount: 0, media: [], mediaIssue: nil, share: nil, liked: false, likeCount: 0, commentCount: 0, likes: [], comments: [], version: String(repeating: "a", count: 64))
        let fingerprinted = MomentsPending(id: UUID(), account: "fixture_self", post: "publish:0123456789abcdef0123456789abcdef", kind: "publish", createdAt: now, contentDigest: MomentsPending.contentDigest(for: "测试动态"), mediaCount: 0, hasShareCard: false)
        check(fingerprinted.matchesPublishedPost(ownPublished, ownAccount: "fixture_self"))
        let wrongContent = MomentsPending(id: UUID(), account: "fixture_self", post: "publish:0123456789abcdef0123456789abcdef", kind: "publish", createdAt: now, contentDigest: MomentsPending.contentDigest(for: "另一条"), mediaCount: 0, hasShareCard: false)
        check(!wrongContent.matchesPublishedPost(ownPublished, ownAccount: "fixture_self"))
        let legacyJSON = #"[{"id":"00000000-0000-0000-0000-000000000001","account":"fixture_self","post":"publish:0123456789abcdef0123456789abcdef","kind":"publish","createdAt":721728000}]"#
        let decodedLegacy = try JSONDecoder().decode([MomentsPending].self, from: Data(legacyJSON.utf8))
        check(decodedLegacy.count == 1 && decodedLegacy[0].expectedPostId == nil)
        check(fingerprinted.pageCoversSubmissionWindow(posts: [], canLoadMore: true, now: now.addingTimeInterval(20)))
        check(!fingerprinted.pageCoversSubmissionWindow(posts: [], canLoadMore: true, now: now.addingTimeInterval(5)))
        for (post,kind) in [("01","like"),("0","like"),("1","reply")] {
            fails { try ledger.reserve(.init(id:UUID(),account:"fixture_self",post:post,kind:kind,createdAt:.now)) }
        }
        let before=try Data(contentsOf:url)
        try Data("corrupt".utf8).write(to:url)
        fails { _ = try ledger.read() }
        fails { try ledger.reserve(pending) }
        check(try Data(contentsOf:url) == Data("corrupt".utf8))
        try Data(repeating:0,count:128*1024+1).write(to:url)
        fails { _ = try ledger.read() }
        try before.write(to:url)
        let full=(1...128).map { MomentsPending(id:UUID(),account:"fixture_self",post:String($0),kind:"like",createdAt:.now) }
        try JSONEncoder().encode(full).write(to:url)
        fails { try ledger.reserve(.init(id:UUID(),account:"fixture_self",post:"129",kind:"like",createdAt:.now)) }
        check(try ledger.read().count == 128)
        print("Moments model and submission journal checks passed")
    }
}
