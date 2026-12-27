import ChatCore
import Darwin
import Foundation
import SwiftUI
#if os(iOS)
import UIKit
#endif

struct MobileFeatureReply: Decodable, Sendable {
    let personalQrCode: PersonalQrCodePayload?
    let voiceTranscript: VoiceTranscriptPayload?
    let translatedText: TranslatedTextPayload?
    let locationSend: LocationSendPayload?
    let poiList: PoiListPayload?
    let trackRoomId: String?
    let trackRoomState: TrackRoomStatePayload?
    let trackRoomExited: Bool?
    let destroyed: Bool?
    let topId: UInt32?
    let pinned: Bool?
    let topMessages: [ChatRoomTopMsgItem]?
    let ok: Bool?
    let ownProfile: OwnProfilePayload?
    let bigHeadImgUrl: String?
    let smallHeadImgUrl: String?
    let onlineDevices: OnlineDevicesPayload?
    let extDeviceInfo: ExtDeviceInfoPayload?
    let bizProfile: BizProfilePayload?
    var bizFollow: BizFollowPayload? = nil
    let webSearch: WebSearchPayload?
    let textStatus: TextStatusPayload?
    let ting: TingPayload?
    let finder: FinderPayload?
    let werunRank: [WeRunRankItem]?
    let werunMeta: WeRunRankMetaPayload?
    let cardPack: [CardPackItem]?
    let migrationQr: MigrationQrSummaryPayload?
    let migrationConnectInfo: MigrationConnectInfoPayload?
    let migrationProgress: MigrationProgressPayload?
    let groupAaDetail: GroupAADetailPayload?
    var finderExt: FinderExtReplyPayload? = nil
    var textStatusSocial: TextStatusSocialReplyPayload? = nil
    var friendTextStatuses: [FriendTextStatusPayload]? = nil
    var emojiStore: EmojiStoreReplyPayload? = nil
    var tingAdvanced: TingAdvancedReplyPayload? = nil
    var ringBack: RingBackReplyPayload? = nil
    var chatRoomExtra: ChatRoomExtraReplyPayload? = nil
    var msgRemind: MsgRemindReplyPayload? = nil
    var contactDeepRemark: ContactDeepRemarkReplyPayload? = nil
    var snsExtra: SnsExtraReplyPayload? = nil
    var favStar: Bool? = nil
    var werunExt: WeRunExtReplyPayload? = nil
    var rcptInfo: RcptInfoReplyPayload? = nil
    var lightTool: LightToolReplyPayload? = nil
    var topStory: TopStoryReplyPayload? = nil
    var contactPrivacy: ContactPrivacyStatePayload? = nil
    var contactPrivacyBatch: ContactPrivacyBatchPayload? = nil
    var contactBlock: ContactBlockPayload? = nil
    var contactStar: ContactStarPayload? = nil
    var finderVideo: FinderPreparedVideoPayload? = nil
    var werunProfile: WeRunUserProfilePayload? = nil
    var preparedEmoji: EmojiPreparedStickerPayload? = nil
    var openimChatroom: OpenImChatRoomActionReplyPayload? = nil
    var extDeviceLoginConfirm: ExtDeviceLoginConfirmPayload? = nil
    var webTranslateH5: WebTranslateH5Payload? = nil
    var bizListenArticle: BizListenArticlePayload? = nil
    var massSend: MassSendReplyPayload? = nil
    var forcePush: ForcePushReplyPayload? = nil
    var facingChatroom: FacingChatRoomReplyPayload? = nil
    var radarSearch: RadarSearchReplyPayload? = nil
    var mobileContacts: MobileContactsReplyPayload? = nil
    var favSpace: FavSpaceInfoPayload? = nil
    var subscribeMsg: SubscribeMsgReplyPayload? = nil
    var invoiceTitle: InvoiceTitleReplyPayload? = nil
    var clawbotSync: ClawBotSyncPayload? = nil
    var clawbotContacts: [ClawBotContactPayload]? = nil
}

struct ClawBotSyncPayload: Decodable, Sendable {
    let positionBase64: String
    let hasMore: Bool
    let messages: [ChatMessage]
    var recalls: [MessageKey]? = nil
    var recallOffsets: [Int]? = nil
    var deferred: [DeferredCommand]? = nil
    var readCutoffs: [String: UInt32]? = nil
    var readControls: [RemoteReadControl]? = nil
    var securityChecks: [SecurityCheckNotice]? = nil
    var skippedCount: Int? = nil
}

struct ClawBotContactPayload: Decodable, Sendable {
    let username: String
    var nickname: String? = nil
    var remark: String? = nil
    var alias: String? = nil
    var avatarUrl: String? = nil
    var pinned: Bool? = nil
    var muted: Bool? = nil
}

struct OwnProfilePayload: Codable, Sendable {
    let username: String
    let alias: String
    let nickname: String
    let sex: Int32
    let country: String
    let province: String
    let city: String
    let signature: String
    let bindMobile: String
    let bigHeadImgUrl: String?
    let smallHeadImgUrl: String?
    let patSuffix: String
    let textStatusId: String?
    var bindUin: UInt64? = nil
    var status: UInt64? = nil
    var pluginFlag: UInt64? = nil
    var pluginSwitch: UInt64? = nil
    var extStatus: UInt64? = nil
    var extStatus2: UInt64? = nil
    var discoveryPageCtrlFlag: UInt64? = nil
    var textStatus: TextStatusSnapshotPayload? = nil
    var snsFlag: UInt32? = nil
    var snsBgimgId: String? = nil
    var snsBgobjectId: UInt64? = nil
    var snsFlagEx: UInt32? = nil
    var snsPrivacyRecent: UInt32? = nil
}

struct TextStatusSnapshotPayload: Codable, Sendable, Equatable {
    var statusId: String = ""
    var iconId: String = ""
    var topicTitle: String? = nil
    var description: String = ""
    var createTime: UInt32 = 0
    var expireTime: UInt32 = 0

    var isActive: Bool {
        expireTime == 0 || TimeInterval(expireTime) > Date().timeIntervalSince1970
    }
    var label: String {
        if let t = topicTitle, !t.isEmpty { return t }
        return description.isEmpty ? "状态" : description
    }
}

struct FriendTextStatusPayload: Codable, Sendable, Identifiable, Equatable {
    var id: String { "\(username):\(statusId)" }
    let username: String
    var statusId: String = ""
    var iconId: String = ""
    var topicTitle: String? = nil
    var description: String = ""
    var createTime: UInt32 = 0
    var expireTime: UInt32 = 0

    var isActive: Bool {
        expireTime == 0 || TimeInterval(expireTime) > Date().timeIntervalSince1970
    }
    var label: String {
        if let t = topicTitle, !t.isEmpty { return t }
        return description.isEmpty ? "状态" : description
    }
    var snapshot: TextStatusSnapshotPayload {
        TextStatusSnapshotPayload(statusId: statusId, iconId: iconId, topicTitle: topicTitle,
                                  description: description, createTime: createTime, expireTime: expireTime)
    }
}

struct ExtDeviceInfoPayload: Codable, Sendable {
    let extDeviceName: String
    let extDeviceType: String
    let extDeviceOnline: Bool
    let enableExtDeviceAutoLogin: Bool
    let extDeviceLastLoginTime: UInt64
    let extDeviceClientVersion: UInt32
    let supportExtDeviceAutoLogin: Bool
    let extDeviceUuid: String
    let wording: String
}

struct PersonalQrCodePayload: Codable, Sendable {
    let imageBase64: String
    let style: UInt32
    let footerWording: String?
    let qrcodeUrl: String?
}

struct VoiceTranscriptPayload: Codable, Sendable {
    let voiceId: String
    let text: String
    let completed: Bool
    let status: Int32
}

struct TranslatedTextPayload: Codable, Sendable {
    let clientMsgId: UInt32
    let translatedText: String
    let ret: Int32
    let brandWording: String?
    let targetLang: String
    var canReTrans: Bool? = nil
}

struct LocationSendPayload: Codable, Sendable {
    let accepted: Bool
    let serverId: String
    let xml: String
}

struct PoiItemPayload: Codable, Sendable, Identifiable, Equatable {
    var id: String { poiId ?? "\(name)-\(latitude)-\(longitude)" }
    let name: String
    let address: String
    let latitude: Double
    let longitude: Double
    let poiId: String?
}

struct PoiListPayload: Codable, Sendable {
    let items: [PoiItemPayload]
    let isEnd: Bool
}

struct TrackParticipantPayload: Codable, Sendable, Identifiable, Equatable {
    var id: String { username }
    let username: String
    let latitude: Double
    let longitude: Double
    let heading: Double
}

struct TrackRoomStatePayload: Codable, Sendable {
    let trackRoomId: String
    let onlineUserCount: UInt32
    let refreshIntervalSecs: UInt32
    let participants: [TrackParticipantPayload]
}

struct ChatRoomTopMsgItem: Codable, Sendable, Identifiable, Equatable {
    var id: String { "\(topId)-\(newMsgId)" }
    let topId: UInt32
    let newMsgId: UInt64
    let msgType: UInt32
    let summary: String
    let sender: String
    let createTime: UInt32
    var opUserName: String? = nil
    var clientBufBase64: String? = nil
}

struct OnlineDevicePayload: Codable, Sendable, Identifiable, Equatable {
    var id: String { "\(deviceType)-\(clientVersion)-\(uuid ?? deviceName)" }
    let deviceType: UInt32
    let onlineStatus: UInt32
    let clientVersion: UInt32
    let iconType: UInt32
    let deviceName: String
    let wording: String
    let uuid: String?
    var deviceHostName: String? = nil
    var deviceIdBase64: String? = nil
    var flag: UInt32? = nil
    var stype: UInt32? = nil
    var isLocked: Bool? = nil
    var showAutoLogin: Bool? = nil
    var autoLoginEnabled: Bool? = nil
    var bannerTitle: String? = nil
}

struct OnlineDevicesPayload: Codable, Sendable {
    let onlineCount: UInt32
    let devices: [OnlineDevicePayload]
    let summaryXml: String?
    var flag: UInt32? = nil
    var summaryText: String? = nil
}

struct BizFollowPayload: Codable, Sendable {
    let username: String
    let isSubscribed: Bool
}

struct BizMenuButtonPayload: Codable, Sendable, Identifiable, Equatable {
    let id: UInt32
    let buttonType: UInt32
    let name: String
    let key: String
    let value: String
    let actType: UInt32
    var showIconType: UInt32? = nil
    let nativeUrl: String?
    let subButtons: [BizMenuButtonPayload]
    var ecsMiniAppId: String? = nil
    var ecsMiniAppUsername: String? = nil
    var ecsMiniAppPath: String? = nil
    var ecsMiniAppScene: UInt32? = nil
    var ecsMiniAppVersionType: UInt32? = nil
    var ecsH5Url: String? = nil
    var ecsNativeUri: String? = nil

    /// Fallback http/https URL carried by `value`, `nativeUrl`, or `ecsH5Url`.
    var resolvedFallbackWebURL: URL? {
        for raw in [value, nativeUrl ?? "", ecsH5Url ?? ""] {
            let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
            if let url = URL(string: trimmed),
               let scheme = url.scheme?.lowercased(),
               scheme == "http" || scheme == "https" {
                return url
            }
        }
        return nil
    }

    /// Parse Mini Program launch parameters from ECS jump metadata (`tag 10`) or custom menu JSON/URI (`buttonType == 5`).
    func resolvedMiniProgramLaunch(
        bizUsername: String,
        accountUsername: String?,
        accountDisplayName: String?
    ) -> MiniProgramLaunchInfo? {
        if let ecsUser = ecsMiniAppUsername?.trimmingCharacters(in: .whitespacesAndNewlines),
           !ecsUser.isEmpty || !(ecsMiniAppId ?? "").trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
            return MiniProgramLaunchInfo(
                appId: (ecsMiniAppId ?? "").trimmingCharacters(in: .whitespacesAndNewlines),
                username: ecsUser.isEmpty ? nil : (ecsUser.hasPrefix("gh_") && !ecsUser.hasSuffix("@app") ? "\(ecsUser)@app" : ecsUser),
                pagePath: ecsMiniAppPath?.trimmingCharacters(in: .whitespacesAndNewlines),
                scene: ecsMiniAppScene ?? 1035,
                versionType: ecsMiniAppVersionType ?? 0,
                title: name,
                sourceDisplayName: name,
                webUrl: ecsH5Url ?? resolvedFallbackWebURL?.absoluteString,
                chatPeerId: bizUsername,
                accountUsername: accountUsername,
                accountDisplayName: accountDisplayName
            )
        }
        let candidates = [value, nativeUrl ?? "", key]
            .map { $0.trimmingCharacters(in: .whitespacesAndNewlines) }
            .filter { !$0.isEmpty }
        let looksLikeMiniProgram = buttonType == 5 || actType == 5 || candidates.contains { raw in
            let lower = raw.lowercased()
            return lower.contains("weapp://")
                || lower.contains("miniprogram")
                || lower.contains("appid")
                || lower.contains("pagepath")
                || (lower.contains("gh_") && lower.contains("@app"))
        }
        guard looksLikeMiniProgram else { return nil }

        var parsedAppId = ""
        var parsedUsername: String?
        var parsedPagePath: String?
        var parsedWebUrl: String?
        var parsedVersion: UInt32?

        func absorbStringMap(_ dict: [String: Any]) {
            for (k, v) in dict {
                let lk = k.lowercased()
                if parsedVersion == nil, lk == "version" {
                    if let num = v as? NSNumber {
                        let iv = num.intValue
                        if iv > 0 { parsedVersion = UInt32(iv) }
                    } else if let str = v as? String, let iv = UInt32(str.trimmingCharacters(in: .whitespacesAndNewlines)), iv > 0 {
                        parsedVersion = iv
                    }
                }
                let s = (v as? String)?.trimmingCharacters(in: .whitespacesAndNewlines)
                    ?? ((v as? NSNumber)?.stringValue)
                guard let s, !s.isEmpty else { continue }
                if parsedAppId.isEmpty, ["appid", "app_id", "weapp_appid"].contains(lk) {
                    parsedAppId = s
                } else if parsedUsername == nil, ["username", "user_name", "gh_id", "weapp_username"].contains(lk) {
                    parsedUsername = s
                } else if parsedPagePath == nil, ["pagepath", "page_path", "path"].contains(lk) {
                    parsedPagePath = s
                } else if ["url", "fallbackurl", "fallback_url"].contains(lk) {
                    let ls = s.lowercased()
                    if ls.hasPrefix("http://") || ls.hasPrefix("https://") {
                        if parsedWebUrl == nil { parsedWebUrl = s }
                    } else if parsedPagePath == nil {
                        parsedPagePath = s
                    }
                } else if let nested = v as? [String: Any] {
                    absorbStringMap(nested)
                }
            }
        }

        for raw in candidates {
            if let data = raw.data(using: .utf8),
               let obj = try? JSONSerialization.jsonObject(with: data) as? [String: Any] {
                absorbStringMap(obj)
            }
            if let comps = URLComponents(string: raw) {
                var qDict: [String: Any] = [:]
                for item in comps.queryItems ?? [] {
                    if let val = item.value, !val.isEmpty {
                        qDict[item.name] = val
                    }
                }
                absorbStringMap(qDict)
                if raw.lowercased().hasPrefix("weapp://") || raw.lowercased().hasPrefix("weixin://") {
                    if parsedUsername == nil, let host = comps.host, host.hasPrefix("gh_") {
                        parsedUsername = host.hasSuffix("@app") ? host : "\(host)@app"
                    } else if parsedAppId.isEmpty, let host = comps.host, host.hasPrefix("wx") {
                        parsedAppId = host
                    }
                    let path = comps.path.trimmingCharacters(in: CharacterSet(charactersIn: "/"))
                    if parsedPagePath == nil, !path.isEmpty {
                        parsedPagePath = path
                    }
                }
            }
            if parsedUsername == nil,
               let range = raw.range(of: #"gh_[A-Za-z0-9_]+@app"#, options: .regularExpression) {
                parsedUsername = String(raw[range])
            }
            if parsedAppId.isEmpty,
               let range = raw.range(of: #"\bwx[0-9a-fA-F]{16}\b"#, options: .regularExpression) {
                parsedAppId = String(raw[range])
            }
        }

        if let u = parsedUsername, !u.isEmpty, !u.hasSuffix("@app"), u.hasPrefix("gh_") {
            parsedUsername = "\(u)@app"
        }

        guard !parsedAppId.isEmpty || !(parsedUsername ?? "").isEmpty else {
            return nil
        }

        return MiniProgramLaunchInfo(
            appId: parsedAppId,
            username: parsedUsername,
            pagePath: parsedPagePath,
            scene: 1035,
            version: parsedVersion,
            title: name,
            sourceDisplayName: name,
            webUrl: parsedWebUrl ?? ecsH5Url,
            chatPeerId: bizUsername,
            accountUsername: accountUsername,
            accountDisplayName: accountDisplayName
        )
    }
}

struct BizArticlePayload: Codable, Sendable, Identifiable, Equatable {
    var id: String { "\(groupId ?? 0)-\(itemIndex ?? 0)-\(contentUrl)" }
    let title: String
    let digest: String
    let contentUrl: String
    let coverUrl: String?
    var coverUrlSquare: String? = nil
    let author: String?
    let createTime: UInt32
    var groupId: UInt64? = nil
    var itemIndex: UInt32? = nil
    var itemShowType: UInt32? = nil
    var readNum: UInt32? = nil
    var likeNum: UInt32? = nil
}

struct BizProfilePayload: Codable, Sendable {
    let username: String
    var nickname: String? = nil
    var brandIconUrl: String? = nil
    var serviceType: UInt32? = nil
    let originalArticleCount: UInt32
    let friendSubscribeCount: UInt32
    var originalContentStr: String? = nil
    var friendSubscribeStr: String? = nil
    var signature: String? = nil
    var verifyInfo: String? = nil
    var isVerified: Bool? = nil
    var region: String? = nil
    let isSubscribed: Bool
    let articles: [BizArticlePayload]
    var menuButtons: [BizMenuButtonPayload]? = nil
    let nextOffsetBase64: String?
    let hasMore: Bool
}

struct GlobalSearchResultPayload: Codable, Sendable, Identifiable, Equatable {
    var id: String {
        "\(favoriteId.map(String.init) ?? "")-\(snsFeedId ?? "")-\(finderObjectId ?? "")-\(listenId ?? "")-\(weappAppId ?? "")-\(url)-\(bizUsername ?? "")-\(weappUsername ?? "")-\(title)"
    }
    let title: String
    let summary: String
    let url: String
    let source: String
    let category: String
    var bizUsername: String? = nil
    var iconUrl: String? = nil
    var itemType: String? = nil
    var weappUsername: String? = nil
    var weappPath: String? = nil
    var publishTime: String? = nil
    var weappAppId: String? = nil
    var finderObjectId: String? = nil
    var finderNonceId: String? = nil
    var finderUsername: String? = nil
    var finderDecodeKey: String? = nil
    var avatarUrl: String? = nil
    var durationSecs: UInt32? = nil
    var likeCount: UInt32? = nil
    var commentCount: UInt32? = nil
    var listenId: String? = nil
    var audioUrl: String? = nil
    var durationMs: UInt32? = nil
    var verifiedInfo: String? = nil
    var priceText: String? = nil
    var tagLabel: String? = nil
    var isServiceAccount: Bool? = nil
    var snsFeedId: String? = nil
    var snsPublisher: String? = nil
    var snsCreateTime: UInt32? = nil
    var indexValue: UInt64? = nil
    var indexDayRate: String? = nil
    var indexSeries: [UInt64]? = nil
    var indexTimestamps: [UInt64]? = nil
    var indexDateLabel: String? = nil
    var indexRateSign: Int? = nil
    var favoriteId: UInt32? = nil
}

struct WebSearchPayload: Codable, Sendable {
    let items: [GlobalSearchResultPayload]
    let suggestions: [String]
    var relatedQueries: [String]? = nil
    var nextOffset: UInt32? = nil
    var hasMore: Bool? = nil
    var sessionBufferBase64: String? = nil
}

struct TextStatusIconPayload: Codable, Sendable, Identifiable, Equatable {
    var id: String { iconId }
    let iconId: String
    let label: String
    let groupName: String
}

struct TextStatusRecordPayload: Codable, Sendable, Identifiable, Equatable {
    var id: String { statusId.isEmpty ? "\(createTime)-\(iconId)-\(description)" : statusId }
    let statusId: String
    let iconId: String
    var topicTitle: String? = nil
    let description: String
    let createTime: UInt32
    var likedCount: UInt32? = nil
}

struct TextStatusPayload: Codable, Sendable {
    let icons: [TextStatusIconPayload]
    let histories: [TextStatusRecordPayload]
    let publishedStatusId: String?
}

struct TingTrackPayload: Codable, Sendable, Identifiable, Equatable, Hashable {
    var id: String { listenId.isEmpty ? title : listenId }
    let listenId: String
    let title: String
    let author: String
    let coverUrl: String?
    let audioUrl: String?
    var webUrl: String? = nil
    let durationMs: UInt32
    let categoryId: String?
    var itemType: UInt32? = nil
    var isLiked: Bool? = nil
    var isPlayable: Bool? = nil
    var sourceDesc: String? = nil
    var friendNickname: String? = nil
    var friendAvatarUrl: String? = nil
    var friendUsername: String? = nil
    var friendIsLike: Bool? = nil
    var musicStoryAbstract: String? = nil
    var musicStoryUrl: String? = nil
    var friendComment: String? = nil
    var publicTimeWording: String? = nil
    var sectionName: String? = nil
    var recommendUsersCount: UInt32? = nil
}

struct TingCategoryPayload: Codable, Sendable, Identifiable, Equatable {
    var id: String { categoryId.isEmpty ? name : categoryId }
    let categoryId: String
    let name: String
    var subTitle: String? = nil
    var coverUrl: String? = nil
    let itemCount: UInt32
    var categoryType: UInt32? = nil
    var isLiked: Bool? = nil
    var recommendInfoBase64: String? = nil
    var topListenIds: [String]? = nil
    var listType: UInt32? = nil
    var recommendDesc: String? = nil
    var otherCovers: [String]? = nil
    var friendAvatars: [String]? = nil
    var jumpCategoryId: String? = nil
    var discoverLineId: String? = nil
    var discoverId: String? = nil
}

struct TingCardPayload: Codable, Sendable, Identifiable, Equatable, Hashable {
    var id: String { cardId }
    let cardId: String
    let categoryId: String?
    let listenId: String?
    let title: String
    let subTitle: String
    let coverUrl: String?
    let cardType: UInt32
    let itemCount: UInt32
    let isLiked: Bool
    let previewTracks: [TingTrackPayload]
    var recommendInfoBase64: String? = nil
    var topListenIds: [String]? = nil
    var listType: UInt32? = nil
    var recommendDesc: String? = nil
    var otherCovers: [String]? = nil
    var friendAvatars: [String]? = nil
    var jumpCategoryId: String? = nil
    var discoverLineId: String? = nil
    var discoverId: String? = nil
}

struct TingSectionPayload: Codable, Sendable, Identifiable, Equatable {
    var id: String { sectionId }
    let sectionId: String
    let title: String
    let subTitle: String
    let cards: [TingCardPayload]
    let tracks: [TingTrackPayload]
}

struct TingPlayInfoPayload: Codable, Sendable, Equatable {
    let listenId: String
    let playUrl: String?
    let expireTime: UInt32
    let isTry: Bool
    let isLimitFree: Bool
    let isNoCopyright: Bool
    let unplayableMsg: String?
    let tryWording: String?
    let durationMs: UInt32
    let ttsText: String?
}

struct TingUserConfigPayload: Codable, Sendable, Equatable {
    var isPersonalizedRecommend: Bool = true
    var isAutoPlayRelateVideo: Bool = true
    var isShowInDropdown: Bool = true
    var useSqUrlInMobileNetwork: Bool = false
    var isSharedListenRadioVisibleToFriend: Bool = true
}

struct TingSyncItemPayload: Codable, Sendable, Identifiable, Equatable {
    var id: String { syncId.isEmpty ? "\(title)-\(listenId ?? "")" : syncId }
    let syncId: String
    var itemType: UInt32 = 0
    let title: String
    var subTitle: String = ""
    var desc: String = ""
    var listenId: String? = nil
    var categoryId: String? = nil
}

struct TingPayload: Codable, Sendable {
    let tracks: [TingTrackPayload]
    let categories: [TingCategoryPayload]
    var sections: [TingSectionPayload]? = nil
    let lyric: String?
    let liked: Bool?
    var subscribed: Bool? = nil
    var addedToPlaylist: Bool? = nil
    var playInfo: TingPlayInfoPayload? = nil
    var hasMore: Bool? = nil
    var sessionBufferBase64: String? = nil
    var toastMessage: String? = nil
    var replaceRecommendInfoBase64: String? = nil
    var canonicalCategoryId: String? = nil
    var translateLyric: String? = nil
    var suggestions: [String]? = nil
    var likeCount: UInt32? = nil
    var friendLikeCount: UInt32? = nil
    var commentCount: UInt32? = nil
    var shareCount: UInt32? = nil
    var friendLikeAvatars: [String]? = nil
    var featuredComments: [String]? = nil
    var userConfig: TingUserConfigPayload? = nil
    var syncItems: [TingSyncItemPayload]? = nil
    var syncBufferBase64: String? = nil
}

struct TopStoryCommentPayload: Codable, Sendable, Identifiable, Equatable {
    var id: String { commentId.isEmpty ? "\(createTime)-\(nickname)-\(content)" : commentId }
    let commentId: String
    let nickname: String
    var avatarUrl: String? = nil
    let content: String
    var replyTo: String? = nil
    var likeCount: UInt32 = 0
    var isLiked: Bool = false
    var isMine: Bool = false
    var createTime: UInt32 = 0
}

struct TopStoryItemPayload: Codable, Sendable, Identifiable, Equatable {
    var id: String { docId.isEmpty ? "\(url)-\(title)" : docId }
    let docId: String
    let title: String
    let summary: String
    let url: String
    let source: String
    var sourceAvatar: String? = nil
    var thumbUrls: [String]? = nil
    var publishTime: String? = nil
    var wowCount: UInt32 = 0
    var commentCount: UInt32 = 0
    var isWow: Bool = false
    var friendNames: [String]? = nil
    var friendAvatars: [String]? = nil
    var friendComment: String? = nil
    var tagLabel: String? = nil
    let itemType: String
    var objectBuffer: String? = nil
    var finderFeed: FinderFeedPayload? = nil
    var comments: [TopStoryCommentPayload]? = nil
}

struct TopStoryReplyPayload: Codable, Sendable {
    let items: [TopStoryItemPayload]
    var nextOffset: UInt32 = 0
    var lastBufferBase64: String? = nil
    var hasMore: Bool = false
    var message: String? = nil
    var comments: [TopStoryCommentPayload]? = nil
    var blockUsernames: [String]? = nil
    var blockVersion: UInt64? = nil
}

struct FinderFeedPayload: Codable, Sendable, Identifiable, Equatable {
    var id: String { objectId + nonceId }
    let objectId: String
    let nonceId: String
    let username: String
    let nickname: String
    let description: String
    let coverUrl: String?
    let mediaUrl: String?
    let likeCount: UInt32
    let commentCount: UInt32
    var decodeKey: String? = nil
    var durationSecs: UInt32? = nil
    var favCount: UInt32? = nil
    var favByMe: Bool? = nil
    var likedByMe: Bool? = nil
    var avatarUrl: String? = nil
}

struct FinderCreatorProfilePayload: Codable, Sendable, Equatable {
    let username: String
    let nickname: String
    let avatarUrl: String?
    let signature: String
    let followed: Bool
    let fansCount: UInt32
    let feedCount: UInt32
}

struct FinderPreparedVideoPayload: Codable, Sendable {
    var localPath: String? = nil
    var normalizedUrl: String? = nil
    var keystreamBase64: String? = nil
}

struct FinderCommentPayload: Codable, Sendable, Identifiable, Equatable {
    var id: String { commentId + content }
    let commentId: String
    let nickname: String
    let content: String
    let createTime: UInt32
    let likeCount: UInt32
}

struct FinderPayload: Codable, Sendable {
    let feeds: [FinderFeedPayload]
    let comments: [FinderCommentPayload]
    let favorited: Bool?
    var creator: FinderCreatorProfilePayload? = nil
    var hasMore: Bool? = nil
    var lastBufferBase64: String? = nil
    var offset: UInt32? = nil
}

struct WeRunRankItem: Codable, Sendable, Identifiable, Equatable {
    var id: String { username }
    let username: String
    let nickname: String
    let steps: UInt32
    let rank: UInt32
    var likeCount: UInt32
    var likedByMe: Bool? = nil
}

struct WeRunRankMetaPayload: Codable, Sendable {
    let rankId: String?
    let championCoverUrl: String?
    let championMotto: String?
    var donationUrl: String? = nil
    var myCoverUrl: String? = nil
}

struct WeRunActionButtonPayload: Codable, Sendable, Identifiable, Equatable {
    var id: String { title + "|" + url }
    let title: String
    let url: String
    let iconUrl: String?
}

struct WeRunStepDayPayload: Codable, Sendable, Identifiable, Equatable {
    var id: UInt32 { timestamp }
    let timestamp: UInt32
    let steps: UInt32
}

struct WeRunLikeUserPayload: Codable, Sendable, Identifiable, Equatable, Hashable {
    var id: String { "\(username)-\(timestamp)" }
    let username: String
    let timestamp: UInt32
}

struct WeRunUserProfilePayload: Codable, Sendable, Equatable {
    let username: String
    var coverUrl: String? = nil
    var motto: String? = nil
    var todaySteps: UInt32
    var rank: UInt32
    var likeCount: UInt32
    var isLiked: Bool
    var isLikedCover: Bool
    var isFollower: Bool
    var donationUrl: String? = nil
    var buttons: [WeRunActionButtonPayload]
    var follows: [String]
    var recentSteps: [WeRunStepDayPayload]
    var likeList: [WeRunLikeUserPayload]? = nil
}

struct CardPackItem: Codable, Sendable, Identifiable, Equatable {
    var id: String { cardId + title }
    let cardId: String
    let title: String
    let subtitle: String
    let brandName: String
    let cardType: String
}

struct MigrationQrSummaryPayload: Codable, Sendable {
    let rawUri: String
    let protocolKind: String
    let hostHint: String?
    let portHint: UInt16?
    let sessionId: String?
    let isValidMigrationQr: Bool
}

struct MigrationConnectInfoPayload: Codable, Sendable, Equatable {
    let ticketId: String
    let sessionId: String
    let sourceDeviceName: String
    let sourceAccount: String
    let ownAccount: String
    let accountMatches: Bool
    let wifiName: String
    let estimatedBytes: UInt64
    let endpoints: [String]
    let scene: UInt32
    let protocolKind: String
}

struct MigrationMediaImportPayload: Codable, Sendable {
    let threadId: String
    let serverOrLocalId: String
    let mediaType: UInt32
    let filePath: String
}

struct MigrationProgressPayload: Decodable, Sendable {
    let active: Bool
    let phase: String
    let phaseLabel: String
    let receivedBytes: UInt64
    let totalBytes: UInt64
    let totalSessions: UInt32
    let completedSessions: UInt32
    let currentSessionName: String
    let importedMessages: UInt64
    let importedMediaFiles: UInt64
    let speedBytesPerSec: UInt64
    let errorMessage: String?
    let finished: Bool
    let cancelled: Bool
    let messages: [ChatMessage]?
    let sessionTitles: [String: String]?
    let mediaImports: [MigrationMediaImportPayload]?
}

struct GroupAAPayerPayload: Codable, Sendable, Identifiable, Equatable {
    var id: String { payerUsername }
    let payerUsername: String
    let totalPayAmount: UInt64
    let refundAmount: UInt64
    let payState: UInt32
    let payReason: String
    let solitaireContent: String
}

struct GroupAADetailPayload: Codable, Sendable {
    let retcode: Int32
    let retmsg: String
    let billNo: String
    let title: String
    let aaType: UInt32
    let launcherUsername: String
    let launcherRealName: String
    let planAmount: UInt64
    let planNum: UInt32
    let paidAmount: UInt64
    let paidNum: UInt32
    let state: UInt32
    let overtimeDays: UInt32
    let isLauncher: UInt32
    let role: UInt32
    let roleState: UInt32
    let roleTotalAmount: UInt64
    let roleFinishAmount: UInt64
    let roleRefundAmount: UInt64
    let outTradeNo: String
    let payers: [GroupAAPayerPayload]
    let paymentKey: String
}

// MARK: - Category 1 Bridge Payloads

struct FinderExtFeedPayload: Codable, Sendable, Identifiable, Equatable, Hashable {
    var id: String { objectId + nonceId }
    let objectId: String
    let nonceId: String
    let username: String
    let nickname: String
    let description: String
    let coverUrl: String?
    let mediaUrl: String?
    var likeCount: UInt32
    var commentCount: UInt32
    var likedByMe: Bool
    var decodeKey: String? = nil
    var durationSecs: UInt32? = nil
    var favCount: UInt32? = nil
    var favByMe: Bool? = nil
    var forwardCount: UInt32? = nil
    var avatarUrl: String? = nil
}

struct FinderExtAuthorPayload: Codable, Sendable, Identifiable, Equatable, Hashable {
    var id: String { username.isEmpty ? nickname : username }
    let username: String
    let nickname: String
    let headUrl: String?
    let signature: String
    var followed: Bool
}

struct FinderExtReplyPayload: Codable, Sendable {
    let feeds: [FinderExtFeedPayload]
    let authors: [FinderExtAuthorPayload]
    let liked: Bool?
    let followed: Bool?
    let commentId: String?
    let hasMore: Bool
    let lastBufferBase64: String?
}

struct TextStatusLikedUserPayload: Codable, Sendable, Identifiable, Equatable {
    var id: String { hashUsername.isEmpty ? "\(createTime)-\(nickname)" : hashUsername }
    let nickname: String
    let headImgUrl: String?
    let hashUsername: String
    let createTime: UInt32
}

struct TextStatusSocialReplyPayload: Codable, Sendable {
    let likedCount: UInt32
    let liveMemberCount: UInt32
    let referencedCount: UInt32
    let likeds: [TextStatusLikedUserPayload]
    let liked: Bool?
}

struct EmojiStorePackPayload: Codable, Sendable, Identifiable, Equatable, Hashable {
    var id: String { productId }
    let productId: String
    let packName: String
    let packDesc: String
    let iconUrl: String?
    let coverUrl: String?
    let price: String
}

struct EmojiItemSummaryPayload: Codable, Sendable, Identifiable, Equatable, Hashable {
    var id: String { md5.isEmpty ? (url ?? encryptUrl ?? thumbUrl ?? externUrl ?? meaning) : md5 }
    let md5: String
    let url: String?
    let thumbUrl: String?
    var encryptUrl: String? = nil
    var aesKey: String? = nil
    var externUrl: String? = nil
    let productId: String?
    let meaning: String
}

struct EmojiPreparedStickerPayload: Codable, Sendable {
    let localPath: String
}

struct EmojiStoreReplyPayload: Codable, Sendable {
    let packs: [EmojiStorePackPayload]
    let items: [EmojiItemSummaryPayload]
    let detailPack: EmojiStorePackPayload?
    var hasMore: Bool? = nil
    var nextCursorBase64: String? = nil
    var sessionId: String? = nil
}

struct TingCommentEntryPayload: Codable, Sendable, Identifiable, Equatable {
    var id: String { commentId.isEmpty ? "\(createTime)-\(content)" : commentId }
    let commentId: String
    let nickname: String
    let headImg: String?
    let content: String
    var likeNum: UInt32
    let createTime: UInt32
    var isLiked: Bool? = nil
    var isMine: Bool? = nil
    var replyTo: String? = nil
    var username: String? = nil
}

struct TingAdvancedReplyPayload: Codable, Sendable {
    let categoryId: String?
    let starred: Bool?
    let comments: [TingCommentEntryPayload]
    let commentNum: UInt32
}

struct RingBackItemPayload: Codable, Sendable, Identifiable, Equatable, Hashable {
    var id: String { "\(ringType)-\(ringId)-\(friendUsername ?? "")-\(seq ?? 0)" }
    let ringId: String
    let ringType: UInt32
    let title: String
    let author: String
    let coverUrl: String?
    let audioUrl: String?
    let durationMs: UInt32
    let settingCount: UInt32
    let friendUsername: String?
    var finderNonceId: String? = nil
    var startTs: UInt32? = nil
    var endTs: UInt32? = nil
    var updateTime: UInt32? = nil
    var seq: UInt64? = nil
    var isInvalid: Bool? = nil
    var finderUsername: String? = nil
    var isExclusive: Bool? = nil
}

struct RingBackReplyPayload: Codable, Sendable {
    let items: [RingBackItemPayload]
    let setOk: Bool?
    var hasMore: Bool? = nil
    var nextOffset: UInt32? = nil
    var nextSeq: UInt64? = nil
    var decodeKey: String? = nil
}

struct ChatRoomExtraReplyPayload: Codable, Sendable {
    let announcement: String?
    let announcementEditor: String?
    let announcementPublishTime: UInt32
    let chatroomStatus: UInt32
    let ok: Bool
    var onlyAdminTopic: Bool? = nil
    var requireVerify: Bool? = nil
    var roomTools: [String]? = nil
    var topMsgCount: UInt32? = nil
}

struct MsgRemindItemPayload: Codable, Sendable, Identifiable, Equatable {
    var id: String { remindId.isEmpty ? "\(triggerTime)-\(title)" : remindId }
    let remindId: String
    let triggerTime: UInt32
    let title: String
    let desc: String
    let chatName: String
    let newMsgId: UInt64
}

struct MsgRemindReplyPayload: Codable, Sendable {
    let items: [MsgRemindItemPayload]
    let remindId: String?
    let revokedCount: UInt32
}

struct ContactDeepRemarkReplyPayload: Codable, Sendable {
    let cardImgUrl: String?
    let ok: Bool
}

struct SnsTagEntryPayload: Codable, Sendable, Identifiable, Equatable {
    var id: UInt64 { tagId }
    let tagId: UInt64
    let tagName: String
    let members: [String]
}

struct SnsWithTaItemPayload: Codable, Sendable, Identifiable, Equatable {
    var id: String { feedId.isEmpty ? "\(createTime)-\(contentDesc)" : feedId }
    let feedId: String
    let username: String
    let nickname: String
    let createTime: UInt32
    let contentDesc: String
    var thumbUrl: String? = nil
}

struct SnsBgmItemPayload: Codable, Sendable, Identifiable, Equatable {
    var id: String { musicId.isEmpty ? "\(songName)-\(singerName)" : musicId }
    let musicId: String
    let songName: String
    let singerName: String
    var musicUrl: String? = nil
    var beginTime: UInt32 = 0
    var lyrics: [String]? = nil
}

struct SnsExtraReplyPayload: Codable, Sendable {
    let tags: [SnsTagEntryPayload]
    let bgmTitles: [String]
    let withTaCount: UInt32
    let ok: Bool
    var coverUrl: String? = nil
    var coverObjectId: String? = nil
    var withTaItems: [SnsWithTaItemPayload]? = nil
    var withTaHasMore: Bool? = nil
    var withTaMinFeedId: String? = nil
    var bgmItems: [SnsBgmItemPayload]? = nil
}

struct WeRunHistoryDayPayload: Codable, Sendable, Identifiable, Equatable {
    var id: UInt32 { timestamp }
    let timestamp: UInt32
    let steps: UInt32
    let rankDesc: String
    var likeCount: UInt32
    let sportGoal: UInt32
    var isLike: Bool? = nil
    var likeList: [WeRunLikeUserPayload]? = nil
}

struct WeRunStepItemPayload: Codable, Sendable, Identifiable, Equatable {
    var id: UInt32 { timestamp }
    let timestamp: UInt32
    let step: UInt32
}

struct WeRunExtReplyPayload: Codable, Sendable {
    let history: [WeRunHistoryDayPayload]
    let followers: [String]
    let ok: Bool
    var stepItems: [WeRunStepItemPayload]? = nil
}

struct RcptAddressNodePayload: Codable, Sendable, Identifiable, Equatable, Hashable {
    var id: UInt32
    var name: String
    var phone: String
    var province: String
    var city: String
    var district: String
    var detail: String
    var zipcode: String
}

struct RcptInfoReplyPayload: Codable, Sendable {
    let addresses: [RcptAddressNodePayload]
    let parsed: RcptAddressNodePayload?
}

struct RedPacketCoverSummaryPayload: Codable, Sendable, Identifiable, Equatable {
    var id: String { coverId }
    let coverId: String
    let title: String
    let thumbUrl: String?
    var receiveUrl: String? = nil
    var remain: UInt32? = nil
    var packetId: String? = nil
    var buttonText: String? = nil
}

struct RedPacketStoryPayload: Codable, Sendable, Equatable {
    let title: String
    let logoUrl: String?
    let description: String
    let corpName: String
    let packetId: String
    let actionButtonText: String?
    let actionUrl: String?
    let sameReceiveLink: String?
    let mediaUrls: [String]
}

struct LightToolReplyPayload: Codable, Sendable {
    let detectedLang: String?
    let suggestions: [String]
    let covers: [RedPacketCoverSummaryPayload]
    var story: RedPacketStoryPayload? = nil
}

struct ContactPrivacyStatePayload: Codable, Sendable, Equatable {
    let username: String
    let chatsOnly: Bool
    let hideMyPosts: Bool
    let hideTheirPosts: Bool
    var blocked: Bool? = nil
    let bitVal: UInt64
    let bitMask: UInt64
}

struct ContactPrivacyBatchPayload: Codable, Sendable, Equatable {
    let contacts: [ContactPrivacyStatePayload]
    let snsOutsiderUsers: [String]
    let snsBlacklistUsers: [String]
}

struct ContactBlockPayload: Codable, Sendable, Equatable {
    let username: String
    let blocked: Bool
}

struct ContactStarPayload: Codable, Sendable, Equatable {
    let username: String
    let starred: Bool
}

struct OpenImChatRoomMemberPayload: Codable, Sendable, Identifiable, Equatable {
    var id: String { username }
    let username: String
    let nickname: String
    let displayName: String
    var bigHeadImgUrl: String? = nil
    var smallHeadImgUrl: String? = nil
    var memberFlag: UInt32 = 0
    var appId: String? = nil
    var descWordingId: String? = nil
    var inviterUsername: String? = nil
}

struct OpenImChatRoomActionReplyPayload: Codable, Sendable {
    let ok: Bool
    let room: String
    let op: String
    var topic: String? = nil
    var owner: String? = nil
    var announcement: String? = nil
    var announcementEditor: String? = nil
    var announcementPublishTime: UInt32? = nil
    var chatroomMaxCount: UInt32? = nil
    var extFlag: UInt64? = nil
    var appId: String? = nil
    var members: [OpenImChatRoomMemberPayload]? = nil
    var qrcodeBase64: String? = nil
    var footerWording: String? = nil
    var popupWording: String? = nil
    var upgradeTicket: String? = nil
}

struct ExtDeviceLoginConfirmPayload: Codable, Sendable {
    let op: String
    let ok: Bool
    let deviceName: String
    let title: String
    let content: String
    let warning: String
    let buttonOk: String
    let buttonCancel: String
    let autoLoginTip: String
    let needShowSyncMsgButton: Bool
    let loginClientVersion: UInt32
    let iconType: UInt32
    let expired: Bool
    var errorMessage: String? = nil
    var spamVerifyUrl: String? = nil
}

struct WebTranslateH5Payload: Codable, Sendable {
    let targets: [String]
    let status: Int32
    var brandWording: String? = nil
    var toLang: String? = nil
}

struct BizListenArticlePayload: Codable, Sendable {
    let ok: Bool
    let fallbackTts: Bool
    var listenId: String? = nil
    var audioUrl: String? = nil
    var title: String? = nil
    var summary: String? = nil
}

struct MassSendReplyPayload: Codable, Sendable {
    let ok: Bool
    var newMsgId: String? = nil
    let sentCount: Int
    var detail: String? = nil
}

struct ForcePushItemPayload: Codable, Sendable, Identifiable, Equatable {
    var id: String { forcePushId.isEmpty ? username : forcePushId }
    let forcePushId: String
    let createTime: UInt32
    let expiredTime: UInt32
    let desc: String
    let userIcon: String
    let username: String
    let extinfo: String
}

struct ForcePushReplyPayload: Codable, Sendable {
    let ok: Bool
    let items: [ForcePushItemPayload]
    var detail: String? = nil
}

struct FacingMemberPayload: Codable, Sendable, Identifiable, Equatable {
    var id: String { username.isEmpty ? nickname : username }
    let username: String
    let nickname: String
    let smallImgUrl: String
}

struct FacingChatRoomReplyPayload: Codable, Sendable {
    let ok: Bool
    var ticket: String? = nil
    var chatroomName: String? = nil
    let members: [FacingMemberPayload]
    var detail: String? = nil
}

struct RadarMemberPayload: Codable, Sendable, Identifiable, Equatable {
    var id: String { username.isEmpty ? encodeUsername : username }
    let username: String
    let distance: UInt32
    let nickname: String
    let smallImgUrl: String
    let encodeUsername: String
    let antispamTicket: String
}

struct RadarSearchReplyPayload: Codable, Sendable {
    let ok: Bool
    var ticket: String? = nil
    let opCode: UInt32
    let members: [RadarMemberPayload]
    var detail: String? = nil
}

struct MobileFriendPayload: Codable, Sendable, Identifiable, Equatable {
    var id: String { username }
    let username: String
    let nickname: String
    let mobileMd5: String
    let alias: String
    let signature: String
    let bigHeadImgUrl: String
    let smallHeadImgUrl: String
    let antispamTicket: String
}

struct MobileContactsReplyPayload: Codable, Sendable {
    let ok: Bool
    var md5: String? = nil
    let friends: [MobileFriendPayload]
    var detail: String? = nil
}

struct FavSpaceInfoPayload: Codable, Sendable {
    let ok: Bool
    let usedSize: UInt64
    let totalSize: UInt64
    let maxFileSize: UInt32
    let maxAutoUploadSize: UInt32
    let maxAutoDownloadSize: UInt32
}

struct SubscribeMsgItemPayload: Codable, Sendable, Identifiable, Equatable {
    var id: String { templateId.isEmpty ? title : templateId }
    let templateId: String
    let title: String
    let settingStatus: UInt32
    let isOpen: Bool
    let isBan: Bool
}

struct SubscribeMsgReplyPayload: Codable, Sendable {
    let ok: Bool
    let isOpen: Bool
    let notifySwitchStatus: UInt32
    let items: [SubscribeMsgItemPayload]
    var detail: String? = nil
}

struct InvoiceTitleItemPayload: Codable, Sendable, Identifiable, Equatable {
    var id: UInt32
    var titleType: String
    var title: String
    var taxNumber: String
    var companyAddress: String
    var telephone: String
    var bankName: String
    var bankAccount: String
    var email: String
}

struct InvoiceTitleReplyPayload: Codable, Sendable {
    let ok: Bool
    let items: [InvoiceTitleItemPayload]
    var rawJson: String? = nil
    var detail: String? = nil
}

struct MobileFeatureError: LocalizedError {
    let message: String
    var errorDescription: String? { message }

    /// Map raw protocol/transport codes to readable Chinese text.
    static func friendly(_ raw: String?) -> String? {
        guard let raw, !raw.isEmpty else { return nil }
        if raw == "invalid_page" { return AppLanguage.text("功能暂不可用，请更新后重试") }
        if raw == "approval_required" || raw == "session_rejected" {
            return AppLanguage.text("登录状态已失效，请重新连接微信账号")
        }
        if raw.contains("Native envelope returned -2") || raw.contains("(ret=-2)") {
            return AppLanguage.text("提交的数据格式被微信拒绝，请检查填写内容后重试")
        }
        if raw.contains("(ret="), !raw.hasPrefix("微信服务") {
            return AppLanguage.text("微信服务拒绝了该请求：\(raw)")
        }
        return raw
    }
}

extension NativeWorkspace {
    func callMobileFeature(_ feature: String, params: [String: Any] = [:]) async -> Result<MobileFeatureReply, MobileFeatureError> {
        guard phase == .connected, let owner = link else {
            return .failure(.init(message: AppLanguage.text("当前未连接微信账号")))
        }
        let request = lease
        let generation = receptionGeneration
        guard generation != 0 else {
            return .failure(.init(message: AppLanguage.text("会话未就绪")))
        }
        do {
            let reply = try await owner.call([
                "action": "mobile_feature",
                "generation": generation,
                "feature": feature,
                "params": params,
            ])
            guard acceptsRead(reply, owner: owner, request: request),
                  reply.kind == "mobileFeature",
                  let payload = reply.mobileFeature else {
                return .failure(.init(message: MobileFeatureError.friendly(reply.error) ?? AppLanguage.text("请求失败，请稍后重试")))
            }
            return .success(payload)
        } catch {
            return .failure(.init(message: error.localizedDescription))
        }
    }

    func inspectMigrationQRCode(_ rawURI: String) async -> Result<MigrationQrSummaryPayload, MobileFeatureError> {
        guard let owner = link else {
            let trimmed = rawURI.trimmingCharacters(in: .whitespacesAndNewlines)
            let isValid = trimmed.hasPrefix("weixin://dl/chatmigrate") || trimmed.hasPrefix("wxchatmigrate://")
            return .success(MigrationQrSummaryPayload(
                rawUri: trimmed,
                protocolKind: isValid ? "WeChat LAN Migration" : "Unknown",
                hostHint: nil,
                portHint: nil,
                sessionId: nil,
                isValidMigrationQr: isValid
            ))
        }
        do {
            let reply = try await owner.call([
                "action": "mobile_feature",
                "generation": max(receptionGeneration, 1),
                "feature": "migration_inspect_qr",
                "params": ["raw_uri": rawURI],
            ])
            if let summary = reply.mobileFeature?.migrationQr {
                return .success(summary)
            }
            return .failure(.init(message: reply.error ?? AppLanguage.text("无法解析迁移二维码")))
        } catch {
            return .failure(.init(message: error.localizedDescription))
        }
    }

    func resolveMigrationQR(_ rawURI: String) async -> Result<MigrationConnectInfoPayload, MobileFeatureError> {
        guard phase == .connected, let owner = link else {
            return .failure(.init(message: AppLanguage.text("当前未连接微信账号")))
        }
        let request = lease
        let generation = receptionGeneration
        guard generation != 0 else {
            return .failure(.init(message: AppLanguage.text("会话未就绪")))
        }
        do {
            let reply = try await owner.call([
                "action": "mobile_feature",
                "generation": generation,
                "feature": "migration_resolve_qr",
                "params": ["raw_uri": rawURI],
            ])
            guard acceptsRead(reply, owner: owner, request: request),
                  reply.kind == "mobileFeature",
                  let info = reply.mobileFeature?.migrationConnectInfo else {
                return .failure(.init(message: reply.error ?? AppLanguage.text("解析迁移连接信息失败")))
            }
            return .success(info)
        } catch {
            return .failure(.init(message: error.localizedDescription))
        }
    }

    func startPhoneMigration(ticketId: String, stagingDir: String) async -> Result<Void, MobileFeatureError> {
        guard phase == .connected, let owner = link else {
            return .failure(.init(message: AppLanguage.text("当前未连接微信账号")))
        }
        do {
            let reply = try await owner.call([
                "action": "mobile_feature",
                "generation": max(receptionGeneration, 1),
                "feature": "migration_start",
                "params": ["ticket_id": ticketId, "staging_dir": stagingDir],
            ])
            if reply.kind == "mobileFeature", reply.mobileFeature?.ok == true {
                return .success(())
            }
            return .failure(.init(message: reply.error ?? AppLanguage.text("无法启动局域网迁移")))
        } catch {
            return .failure(.init(message: error.localizedDescription))
        }
    }

    func pollPhoneMigration() async -> Result<MigrationProgressPayload, MobileFeatureError> {
        guard let owner = link else {
            return .failure(.init(message: AppLanguage.text("会话已断开")))
        }
        do {
            let reply = try await owner.call([
                "action": "mobile_feature",
                "generation": max(receptionGeneration, 1),
                "feature": "migration_poll",
                "params": [:],
            ])
            if reply.kind == "mobileFeature", let progress = reply.mobileFeature?.migrationProgress {
                return .success(progress)
            }
            return .failure(.init(message: reply.error ?? AppLanguage.text("读取迁移进度失败")))
        } catch {
            return .failure(.init(message: error.localizedDescription))
        }
    }

    func cancelPhoneMigration() async {
        guard let owner = link else { return }
        _ = try? await owner.call([
            "action": "mobile_feature",
            "generation": max(receptionGeneration, 1),
            "feature": "migration_cancel",
            "params": [:],
        ])
    }

    func acceptMobileMigration(
        event: IncomingMobileMigrationEvent,
        stagingDir: String
    ) async -> Result<MigrationConnectInfoPayload, MobileFeatureError> {
        guard phase == .connected, let owner = link else {
            return .failure(.init(message: AppLanguage.text("当前未连接微信账号")))
        }
        #if os(iOS)
        let pcName = UIDevice.current.name
        #else
        let pcName = "LiteTalk"
        #endif
        let localIPs = localWiFiIPv4Addresses(preferringPeerIP: event.phoneIp)
        do {
            let reply = try await owner.call([
                "action": "mobile_feature",
                "generation": max(receptionGeneration, 1),
                "feature": "migration_accept_mobile",
                "params": [
                    "phone_ip": event.phoneIp ?? "",
                    "contact_name": event.contactName ?? "",
                    "scene": Int(event.scene ?? 0),
                    "pc_name": pcName,
                    "wifi_name": "",
                    "local_ips": localIPs,
                    "staging_dir": stagingDir,
                ],
            ])
            if reply.kind == "mobileFeature", let info = reply.mobileFeature?.migrationConnectInfo {
                return .success(info)
            }
            return .failure(.init(message: reply.error ?? AppLanguage.text("无法建立移动端聊天记录接收服务")))
        } catch {
            return .failure(.init(message: error.localizedDescription))
        }
    }

    func notifyMobileMigrationStop(code: UInt64 = 19, serverId: String? = nil) async {
        guard let owner = link else { return }
        _ = try? await owner.call([
            "action": "mobile_feature",
            "generation": max(receptionGeneration, 1),
            "feature": "migration_notify_stop",
            "params": [
                "code": Int(code),
                "server_id": serverId ?? "",
            ],
        ])
    }

    func cacheMigratedMedia(_ imports: [MigrationMediaImportPayload], messages: [ChatMessage], store: DemoStore? = nil) async -> Int {
        guard !imports.isEmpty, !account.isEmpty else { return 0 }
        let byKey = Dictionary(messages.map { ($0.key, $0) }, uniquingKeysWith: { first, _ in first })
        var bestImageBytesByKey: [MessageKey: Int] = [:]
        var cachedCount = 0
        for item in imports {
            defer { try? FileManager.default.removeItem(atPath: item.filePath) }
            let key = MessageKey(threadID: item.threadId, serverOrLocalID: item.serverOrLocalId)
            guard let row = byKey[key] ?? store?.localReadMessage(key, thread: item.threadId),
                  let bytes = try? Data(contentsOf: URL(fileURLWithPath: item.filePath)),
                  !bytes.isEmpty else { continue }
            if let picture = row.attachedImage, let packet = picture.protectedPacket,
               UIImage(data: bytes) != nil,
               bytes.count > (bestImageBytesByKey[key] ?? 0),
               let encoded = try? PropertyListEncoder().encode(PicturePreviewPayload.still(bytes, limited: false)) {
                let variant = (picture.variants.contains(.standard) || picture.variants.isEmpty)
                    ? "picture-preview-standard-v2"
                    : "picture-preview-thumbnail"
                let slot = AccountMediaCache.Slot(account: account, key: key, variant: variant, packet: packet)
                await AccountMediaCache.shared.save(slot, data: encoded, format: "preview", contentDigest: picture.contentDigest)
                bestImageBytesByKey[key] = bytes.count
                cachedCount += 1
            } else if let voice = row.attachedVoice, let packet = voice.protectedPacket {
                if VoiceWave.accepts(bytes) {
                    let slot = AccountMediaCache.Slot(account: account, key: key, variant: "voice-wave", packet: packet)
                    await AccountMediaCache.shared.save(slot, data: bytes, format: "voice")
                    cachedCount += 1
                } else if VoiceWave.acceptsEncoded(bytes) {
                    let slot = AccountMediaCache.Slot(account: account, key: key, variant: "voice-silk", packet: packet)
                    await AccountMediaCache.shared.save(slot, data: bytes, format: "voice")
                    cachedCount += 1
                }
            } else if let video = row.attachedVideo, let packet = video.protectedPacket {
                if UIImage(data: bytes) != nil,
                   let encoded = try? PropertyListEncoder().encode(PicturePreviewPayload.still(bytes, limited: false)) {
                    let slot = AccountMediaCache.Slot(account: account, key: key, variant: "video-poster", packet: packet)
                    await AccountMediaCache.shared.save(slot, data: encoded, format: "preview", contentDigest: video.posterDigest)
                    cachedCount += 1
                } else if bytes.count >= 12, bytes.count <= 32 * 1024 * 1024,
                          bytes.dropFirst(4).prefix(4).elementsEqual("ftyp".utf8) {
                    let copy = video.copies.first(where: { $0.byteCount == UInt64(bytes.count) })
                        ?? video.copies.first(where: { $0.kind == .standard })
                        ?? video.copies.first
                    if let copy {
                        let slot = AccountMediaCache.Slot(account: account, key: key, variant: "video-" + copy.kind.rawValue, packet: packet)
                        await AccountMediaCache.shared.save(
                            slot,
                            data: bytes,
                            format: "mp4",
                            contentDigest: copy.kind == .original ? video.contentDigest : nil
                        )
                        cachedCount += 1
                    }
                }
            } else if let file = row.attachedFile, let packet = file.protectedPacket,
                      (1...32 * 1024 * 1024).contains(bytes.count) {
                let slot = AccountMediaCache.Slot(account: account, key: key, variant: "file", packet: packet)
                await AccountMediaCache.shared.save(slot, data: bytes, format: "file", contentDigest: file.contentDigest)
                cachedCount += 1
            } else if let sticker = row.attachedSticker {
                if let digest = sticker.digest,
                   bytes.count <= StickerFrames.receiveLimit,
                   AttachedSticker.identity(bytes) == digest,
                   let cache = try? VerifiedStickerCache.appCache(account: account),
                   (try? cache.save(bytes, key: key, digest: digest, length: UInt64(bytes.count))) != nil {
                    cachedCount += 1
                } else if let packet = sticker.thumbnailPacket,
                          UIImage(data: bytes) != nil,
                          let encoded = try? PropertyListEncoder().encode(PicturePreviewPayload.still(bytes, limited: false)) {
                    let slot = AccountMediaCache.Slot(account: account, key: key, variant: "sticker-thumbnail", packet: packet)
                    await AccountMediaCache.shared.save(slot, data: encoded, format: "preview")
                    cachedCount += 1
                }
            }
        }
        return cachedCount
    }

    func syncMarkUnread(peer: String) async {
        let clientMsgID = "markunread-\(Int(Date().timeIntervalSince1970 * 1000))"
        _ = await callMobileFeature(
            "mark_conversation_unread",
            params: ["peer": peer, "client_msg_id": clientMsgID]
        )
    }

    func fetchGroupAADetail(peer: String, messageID: String, packet: Data) async -> Result<GroupAADetailPayload, MobileFeatureError> {
        switch await callMobileFeature(
            "group_aa_detail",
            params: [
                "peer": peer,
                "msg_id": messageID,
                "packet_base64": packet.base64EncodedString(),
            ]
        ) {
        case .success(let reply):
            if let detail = reply.groupAaDetail {
                return .success(detail)
            }
            return .failure(.init(message: AppLanguage.text("未返回群收款详情")))
        case .failure(let err):
            return .failure(err)
        }
    }

    func sendMassMessage(toUsernames: [String], text: String, imageData: Data? = nil) async -> Result<MassSendReplyPayload, MobileFeatureError> {
        var params: [String: Any] = ["to_usernames": toUsernames, "text": text]
        if let imageData, !imageData.isEmpty {
            params["image_base64"] = imageData.base64EncodedString()
        }
        switch await callMobileFeature("mass_send", params: params) {
        case .success(let reply):
            if let res = reply.massSend { return .success(res) }
            return .failure(.init(message: AppLanguage.text("群发返回为空")))
        case .failure(let err):
            return .failure(err)
        }
    }

    func callForcePushAction(_ action: String, username: String? = nil, forcePushId: String? = nil, durationSecs: Int? = nil, desc: String? = nil) async -> Result<ForcePushReplyPayload, MobileFeatureError> {
        var params: [String: Any] = ["action": action]
        if let username { params["username"] = username }
        if let forcePushId { params["force_push_id"] = forcePushId }
        if let durationSecs { params["duration_secs"] = durationSecs }
        if let desc { params["desc"] = desc }
        switch await callMobileFeature("force_push_action", params: params) {
        case .success(let reply):
            if let res = reply.forcePush { return .success(res) }
            return .failure(.init(message: AppLanguage.text("强提醒请求失败")))
        case .failure(let err):
            return .failure(err)
        }
    }

    func callFacingChatroom(opCode: UInt32, password: String, longitude: Float, latitude: Float, precision: Int = 50, ticket: String? = nil) async -> Result<FacingChatRoomReplyPayload, MobileFeatureError> {
        var params: [String: Any] = [
            "op_code": Int(opCode),
            "password": password,
            "longitude": Double(longitude),
            "latitude": Double(latitude),
            "precision": precision,
        ]
        if let ticket { params["ticket"] = ticket }
        switch await callMobileFeature("facing_chatroom_action", params: params) {
        case .success(let reply):
            if let res = reply.facingChatroom { return .success(res) }
            return .failure(.init(message: AppLanguage.text("面对面建群失败")))
        case .failure(let err):
            return .failure(err)
        }
    }

    func callRadarSearch(opCode: UInt32, longitude: Float, latitude: Float, precision: Int = 50) async -> Result<RadarSearchReplyPayload, MobileFeatureError> {
        let params: [String: Any] = [
            "op_code": Int(opCode),
            "longitude": Double(longitude),
            "latitude": Double(latitude),
            "precision": precision,
        ]
        switch await callMobileFeature("radar_search_action", params: params) {
        case .success(let reply):
            if let res = reply.radarSearch { return .success(res) }
            return .failure(.init(message: AppLanguage.text("雷达搜人失败")))
        case .failure(let err):
            return .failure(err)
        }
    }

    func callMobileContacts(action: String, mobiles: [String], md5: String? = nil) async -> Result<MobileContactsReplyPayload, MobileFeatureError> {
        var params: [String: Any] = ["action": action, "mobiles": mobiles]
        if let md5 { params["md5"] = md5 }
        switch await callMobileFeature("mobile_contacts_action", params: params) {
        case .success(let reply):
            if let res = reply.mobileContacts { return .success(res) }
            return .failure(.init(message: AppLanguage.text("通讯录匹配失败")))
        case .failure(let err):
            return .failure(err)
        }
    }

    func fetchFavSpaceInfo() async -> Result<FavSpaceInfoPayload, MobileFeatureError> {
        switch await callMobileFeature("fav_space_info", params: [:]) {
        case .success(let reply):
            if let res = reply.favSpace { return .success(res) }
            return .failure(.init(message: AppLanguage.text("获取收藏空间失败")))
        case .failure(let err):
            return .failure(err)
        }
    }

    func callSubscribeMsg(action: String, bizUsername: String, isOpen: Bool? = nil) async -> Result<SubscribeMsgReplyPayload, MobileFeatureError> {
        var params: [String: Any] = ["action": action, "biz_username": bizUsername]
        if let isOpen { params["is_open"] = isOpen }
        switch await callMobileFeature("subscribe_msg_action", params: params) {
        case .success(let reply):
            if let res = reply.subscribeMsg { return .success(res) }
            return .failure(.init(message: AppLanguage.text("订阅通知设置失败")))
        case .failure(let err):
            return .failure(err)
        }
    }

    func callInvoiceTitle(action: String, item: InvoiceTitleItemPayload? = nil, groupId: UInt32? = nil) async -> Result<InvoiceTitleReplyPayload, MobileFeatureError> {
        var params: [String: Any] = ["action": action]
        if let groupId { params["group_id"] = Int(groupId) }
        if let item {
            params["item"] = [
                "id": Int(item.id),
                "titleType": item.titleType,
                "title": item.title,
                "taxNumber": item.taxNumber,
                "companyAddress": item.companyAddress,
                "telephone": item.telephone,
                "bankName": item.bankName,
                "bankAccount": item.bankAccount,
                "email": item.email,
            ]
        }
        switch await callMobileFeature("invoice_title_action", params: params) {
        case .success(let reply):
            if let res = reply.invoiceTitle { return .success(res) }
            return .failure(.init(message: AppLanguage.text("发票抬头操作失败")))
        case .failure(let err):
            return .failure(err)
        }
    }

    func sendMomentsEmojiComment(objectId: UInt64, publisher: String, ownDisplayName: String, content: String, emojiMd5: String, emojiDesc: String) async -> Result<Void, MobileFeatureError> {
        let params: [String: Any] = [
            "object_id": objectId,
            "publisher": publisher,
            "own_display_name": ownDisplayName,
            "content": content,
            "emoji_md5": emojiMd5,
            "emoji_desc": emojiDesc,
        ]
        switch await callMobileFeature("moments_comment_emoji", params: params) {
        case .success:
            return .success(())
        case .failure(let err):
            return .failure(err)
        }
    }
}

/// Enumerates active LAN IPv4 addresses on this device (preferring same /24 subnet as peer, then en0).
private func localWiFiIPv4Addresses(preferringPeerIP: String?) -> [String] {
    var ifaddr: UnsafeMutablePointer<ifaddrs>?
    guard getifaddrs(&ifaddr) == 0, let firstAddr = ifaddr else { return [] }
    defer { freeifaddrs(ifaddr) }

    let peerPrefix: String? = {
        guard let trimmed = preferringPeerIP?.trimmingCharacters(in: .whitespacesAndNewlines),
              !trimmed.isEmpty else { return nil }
        let parts = trimmed.split(separator: ".")
        guard parts.count == 4 else { return nil }
        return "\(parts[0]).\(parts[1]).\(parts[2])."
    }()

    var candidates: [(iface: String, ip: String, priority: Int)] = []
    var ptr: UnsafeMutablePointer<ifaddrs>? = firstAddr
    while let current = ptr {
        defer { ptr = current.pointee.ifa_next }
        let flags = Int32(current.pointee.ifa_flags)
        let isUp = (flags & IFF_UP) != 0
        let isLoopback = (flags & IFF_LOOPBACK) != 0
        guard isUp, !isLoopback, let addr = current.pointee.ifa_addr,
              addr.pointee.sa_family == UInt8(AF_INET) else {
            continue
        }
        let iface = String(cString: current.pointee.ifa_name)
        if iface.hasPrefix("lo") || iface.hasPrefix("utun") || iface.hasPrefix("pdp_ip") ||
            iface.hasPrefix("awdl") || iface.hasPrefix("llw") || iface.hasPrefix("ipsec") {
            continue
        }
        var hostname = [CChar](repeating: 0, count: Int(INET_ADDRSTRLEN))
        var sinAddr = addr.withMemoryRebound(to: sockaddr_in.self, capacity: 1) { $0.pointee.sin_addr }
        guard inet_ntop(AF_INET, &sinAddr, &hostname, socklen_t(INET_ADDRSTRLEN)) != nil else {
            continue
        }
        let ip = String(cString: hostname)
        if ip.hasPrefix("127.") || ip.hasPrefix("169.254.") || ip.hasPrefix("0.") {
            continue
        }
        let priority: Int
        if let peerPrefix, ip.hasPrefix(peerPrefix) {
            priority = 0
        } else if iface == "en0" {
            priority = 1
        } else if iface.hasPrefix("en") {
            priority = 2
        } else {
            priority = 3
        }
        candidates.append((iface: iface, ip: ip, priority: priority))
    }

    candidates.sort { lhs, rhs in
        if lhs.priority != rhs.priority { return lhs.priority < rhs.priority }
        return lhs.iface < rhs.iface
    }

    var unique: [String] = []
    for item in candidates where !unique.contains(item.ip) {
        unique.append(item.ip)
    }
    return unique
}
