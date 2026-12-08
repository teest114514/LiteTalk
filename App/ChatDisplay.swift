import Foundation

/// Visual approximation only. The protocol, search, copy and local storage
/// continue to use the unmodified source text.
struct WeChatEmojiDisplay {
    private let aliases: [String: String]
    private let tokens: NSRegularExpression?
    private let renderCache: NSCache<NSString, NSString> = {
        let cache = NSCache<NSString, NSString>()
        cache.countLimit = 2000
        return cache
    }()

    init(data: Data) {
        let decoded = data.count <= 64 * 1024 ? try? JSONDecoder().decode([String: String].self, from: data) : nil
        aliases = decoded ?? [:]
        let entries = aliases.keys.filter { !$0.isEmpty }.sorted {
            if $0.utf16.count != $1.utf16.count { return $0.utf16.count > $1.utf16.count }
            return $0 < $1
        }
        let escaped = entries.map { NSRegularExpression.escapedPattern(for: $0) }
        // Match URLs first so a bracket alias inside an address stays literal.
        let url = #"(?i:https?://|www\.)[^\s<>]+"#
        tokens = escaped.isEmpty ? nil : try? NSRegularExpression(pattern: ([url] + escaped).joined(separator: "|"))
    }

    func render(_ text: String) -> String {
        guard let tokens, !text.isEmpty else { return text }
        let key = text as NSString
        if let cached = renderCache.object(forKey: key) {
            return cached as String
        }
        let matches = tokens.matches(in: text, range: NSRange(text.startIndex..., in: text))
        let result: String
        if matches.isEmpty {
            result = text
        } else {
            let source = text as NSString
            let rendered = NSMutableString(string: text)
            for match in matches.reversed() {
                if let emoji = aliases[source.substring(with: match.range)] {
                    rendered.replaceCharacters(in: match.range, with: emoji)
                }
            }
            result = rendered as String
        }
        renderCache.setObject(result as NSString, forKey: key)
        return result
    }

    static let bundled: Self = {
        let data = Bundle.main.url(forResource: "emoji-aliases", withExtension: "json")
            .flatMap { try? Data(contentsOf: $0) } ?? Data()
        return Self(data: data)
    }()
}

enum SharedLocationAction: String, Identifiable {
    case search, pin
    var id: Self { self }

    enum Provider { case apple, google
        var label: String { self == .apple ? "Apple 地图" : "Google 地图" }
    }

    static func coordinates(_ card: StaticLocationCard) -> String? {
        guard card.isValid else { return nil }
        return "\(card.latitude), \(card.longitude)"
    }

    func value(_ card: StaticLocationCard) -> String? {
        guard let coordinates = Self.coordinates(card) else { return nil }
        if self == .pin { return coordinates }
        let parts = [card.name, card.address].compactMap { $0?.trimmingCharacters(in: .whitespacesAndNewlines) }
        let unique = parts.enumerated().compactMap { i, part in
            !part.isEmpty && !parts[..<i].contains(part) ? part : nil
        }
        let query = unique.joined(separator: ", ")
        return query.isEmpty ? nil : query
    }

    func url(_ card: StaticLocationCard, provider: Provider) -> URL? {
        guard let value = value(card) else { return nil }
        var target = URLComponents()
        target.scheme = "https"
        switch provider {
        case .apple:
            target.host = "maps.apple.com"
            target.path = self == .pin ? "/place" : "/search"
            if self == .pin {
                let coordinate = "\(card.latitude),\(card.longitude)"
                target.queryItems = [.init(name: "coordinate", value: coordinate)]
            } else {
                target.queryItems = [.init(name: "query", value: value)]
            }
        case .google:
            target.host = "www.google.com"
            target.path = "/maps/search/"
            target.queryItems = [.init(name: "api", value: "1"), .init(name: "query", value: value)]
            target.percentEncodedQuery = target.percentEncodedQuery?.replacingOccurrences(of: ",", with: "%2C")
        }
        // Form-style consumers treat an unescaped "+" as a space.
        target.percentEncodedQuery = target.percentEncodedQuery?.replacingOccurrences(of: "+", with: "%2B")
        guard let url = target.url, url.absoluteString.utf8.count <= 2_048 else { return nil }
        return url
    }
}

#if os(iOS)
import UIKit
import UniformTypeIdentifiers

@MainActor
enum ChatClipboard {
    static func copy(_ source: String) {
        UIPasteboard.general.setItems([[UTType.utf8PlainText.identifier: source]],
                                      options: [.localOnly: true,
                                                .expirationDate: Date().addingTimeInterval(120)])
    }
}
#endif


enum MessageInboxTitle {
    static func text(unread: Int, reconnecting: Bool) -> String {
        if reconnecting { return AppLanguage.text("正在重连") }
        guard unread > 0 else { return AppLanguage.text("消息") }
        return AppLanguage.text("messages.title.unread", defaultValue: "消息（\(unread)）")
    }
}

/// Use the device's time zone, but keep the same unambiguous 24-hour date
/// and second precision on every message and in the conversation list.
enum ConversationTimestamp {
    static func style(in timeZone: TimeZone) -> Date.VerbatimFormatStyle {
        .init(format: "\(year: .defaultDigits)-\(month: .twoDigits)-\(day: .twoDigits) \(hour: .twoDigits(clock: .twentyFourHour, hourCycle: .zeroBased)):\(minute: .twoDigits):\(second: .twoDigits)",
              locale: Locale(identifier: "en_US_POSIX"), timeZone: timeZone,
              calendar: Calendar(identifier: .gregorian))
    }

    @MainActor private static var timeFormatters: [String: DateFormatter] = [:]
    @MainActor private static var dayFormatters: [String: DateFormatter] = [:]
    @MainActor private static let timeCache: NSCache<NSString, NSString> = {
        let c = NSCache<NSString, NSString>()
        c.countLimit = 2048
        return c
    }()
    @MainActor private static let dayCache: NSCache<NSString, NSString> = {
        let c = NSCache<NSString, NSString>()
        c.countLimit = 512
        return c
    }()

    @MainActor
    static func format(_ date: Date, in timeZone: TimeZone) -> String {
        let sec = Int64(date.timeIntervalSince1970.rounded(.towardZero))
        let offset = timeZone.secondsFromGMT(for: date)
        let key = "\(offset):\(sec)" as NSString
        if let hit = timeCache.object(forKey: key) {
            return hit as String
        }
        let formatter: DateFormatter
        if let existing = timeFormatters[timeZone.identifier] {
            formatter = existing
        } else {
            let f = DateFormatter()
            f.locale = Locale(identifier: "en_US_POSIX")
            f.calendar = Calendar(identifier: .gregorian)
            f.timeZone = timeZone
            f.dateFormat = "yyyy-MM-dd HH:mm:ss"
            timeFormatters[timeZone.identifier] = f
            formatter = f
        }
        let formatted = formatter.string(from: date)
        timeCache.setObject(formatted as NSString, forKey: key)
        return formatted
    }

    @MainActor
    static func formatDayHeader(_ date: Date, in timeZone: TimeZone) -> String {
        let localeID = Locale.current.identifier
        let offset = timeZone.secondsFromGMT(for: date)
        let localDay = (Int64(date.timeIntervalSince1970.rounded(.towardZero)) + Int64(offset)) / 86_400
        let key = "\(localeID)|\(offset):\(localDay)" as NSString
        if let hit = dayCache.object(forKey: key) {
            return hit as String
        }
        let fmtKey = "\(localeID)|\(timeZone.identifier)"
        let formatter: DateFormatter
        if let existing = dayFormatters[fmtKey] {
            formatter = existing
        } else {
            let f = DateFormatter()
            f.locale = Locale.current
            f.timeZone = timeZone
            f.setLocalizedDateFormatFromTemplate("MMMdEEEE")
            dayFormatters[fmtKey] = f
            formatter = f
        }
        let formatted = formatter.string(from: date)
        dayCache.setObject(formatted as NSString, forKey: key)
        return formatted
    }
}
