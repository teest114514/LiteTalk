import ChatCore
import SwiftUI
import UIKit
import PhotosUI
import AVKit
import AVFoundation
import ImageIO
import QuickLook
import UniformTypeIdentifiers
import UserNotifications

struct MessageNotificationAccess {
    let authorization: UNAuthorizationStatus
    let banner: Bool
    let notificationCenter: Bool
    let lockScreen: Bool
    let sound: Bool
    let badge: Bool

    static let options: UNAuthorizationOptions = [.alert, .sound, .badge]
    static let testID = "dev.agentwechat.xiaomei.notification-test"

    init(_ settings: UNNotificationSettings) {
        self.init(authorization: settings.authorizationStatus,
                  banner: settings.alertSetting == .enabled && settings.alertStyle != .none,
                  notificationCenter: settings.notificationCenterSetting == .enabled,
                  lockScreen: settings.lockScreenSetting == .enabled,
                  sound: settings.soundSetting == .enabled, badge: settings.badgeSetting == .enabled)
    }

    init(authorization: UNAuthorizationStatus, banner: Bool, notificationCenter: Bool,
         lockScreen: Bool, sound: Bool, badge: Bool) {
        self.authorization = authorization
        self.banner = banner
        self.notificationCenter = notificationCenter
        self.lockScreen = lockScreen
        self.sound = sound
        self.badge = badge
    }

    var canRequest: Bool { authorization == .notDetermined || authorization == .provisional }
    var canTest: Bool {
        switch authorization {
        case .authorized, .provisional, .ephemeral: return banner || notificationCenter || lockScreen || sound
        default: return false
        }
    }

    func foregroundOptions(isTest: Bool, requestedSound: Bool) -> UNNotificationPresentationOptions {
        guard isTest, canTest else { return [] }
        var options: UNNotificationPresentationOptions = []
        if banner { options.insert(.banner) }
        if notificationCenter { options.insert(.list) }
        if sound && requestedSound { options.insert(.sound) }
        return options
    }

    static func read(requestIfEligible: Bool = false,
                     center: UNUserNotificationCenter = .current()) async throws -> Self {
        let current = Self(await center.notificationSettings())
        guard requestIfEligible, current.canRequest, !Task.isCancelled else { return current }
        _ = try await center.requestAuthorization(options: options)
        return Self(await center.notificationSettings())
    }

    func makeTestRequest() -> UNNotificationRequest {
        let content = UNMutableNotificationContent()
        content.title = AppLanguage.text("小而美 · 测试通知")
        content.body = AppLanguage.text("这是一条本机测试通知，不会发送微信消息或改变未读角标。")
        if sound { content.sound = .default }
        return UNNotificationRequest(identifier: Self.testID, content: content,
                                     trigger: UNTimeIntervalNotificationTrigger(timeInterval: 3, repeats: false))
    }
}

final class MessageNotificationDelegate: NSObject, UIApplicationDelegate, UNUserNotificationCenterDelegate {
    func application(_ application: UIApplication,
                     didFinishLaunchingWithOptions launchOptions: [UIApplication.LaunchOptionsKey: Any]? = nil) -> Bool {
        UNUserNotificationCenter.current().delegate = self
        return true
    }

    nonisolated func userNotificationCenter(_ center: UNUserNotificationCenter,
                                            willPresent notification: UNNotification) async -> UNNotificationPresentationOptions {
        // Real chats keep their existing in-app foreground banner. Do not present a duplicate.
        let request = notification.request
        let isTest = request.identifier == MessageNotificationAccess.testID
        let isMoments = request.identifier.hasPrefix("xiaomei.moments.")
        guard isTest || isMoments else { return [] }
        let access = MessageNotificationAccess(await center.notificationSettings())
        return access.foregroundOptions(isTest: isTest, requestedSound: request.content.sound != nil)
    }
}

@MainActor
struct MessageNotificationSettingsPanel: View {
    @Environment(\.scenePhase) private var scenePhase
    @Environment(\.openURL) private var openURL
    @State private var access: MessageNotificationAccess?
    @State private var working = false
    @State private var feedback: String?

    var body: some View {
        List {
            Section("系统通知权限") {
                if let access {
                    permission("横幅", enabled: access.banner)
                    permission("声音", enabled: access.sound)
                    permission("通知中心", enabled: access.notificationCenter)
                    permission("锁定屏幕", enabled: access.lockScreen)
                    permission("主屏幕角标", enabled: access.badge)
                    if access.canRequest {
                        Button("申请通知权限", systemImage: "bell.badge") { perform(test: false) }
                            .disabled(working)
                    }
                } else {
                    ProgressView("正在读取通知权限…")
                }
                Button("打开系统通知设置", systemImage: "gearshape") {
                    if let url = URL(string: UIApplication.openNotificationSettingsURLString) { openURL(url) }
                }
            }
            Section {
                DisclosureGroup("高级通知测试") {
                    Button("发送测试通知", systemImage: "bell") { perform(test: true) }
                        .disabled(access == nil || working)
                }
                if let feedback { Text(feedback).font(.footnote).foregroundStyle(.secondary) }
            } footer: {
                Text("约 3 秒后由 iOS 发出，可留在此页测试横幅和声音，也可返回主屏幕测试通知中心。静音、专注模式和定时摘要可能影响显示或声音。")
            }
        }
        .navigationTitle("系统通知与测试")
        .task(id: scenePhase) {
            guard scenePhase == .active, !working else { return }
            let updated = try? await MessageNotificationAccess.read()
            if !Task.isCancelled, !working { access = updated }
        }
    }

    private func permission(_ title: LocalizedStringKey, enabled: Bool) -> some View {
        LabeledContent(title) { Text(enabled ? "已开启" : "未开启") }
    }

    private func perform(test: Bool) {
        guard scenePhase == .active, !working else { return }
        working = true
        feedback = nil
        Task {
            defer { working = false }
            do {
                let center = UNUserNotificationCenter.current()
                let updated = try await MessageNotificationAccess.read(requestIfEligible: true, center: center)
                access = updated
                let settingsHint = AppLanguage.text("请在系统通知设置中为小而美开启横幅和声音。")
                if test {
                    guard updated.canTest else { feedback = settingsHint; return }
                    center.removeDeliveredNotifications(withIdentifiers: [MessageNotificationAccess.testID])
                    try await center.add(updated.makeTestRequest())
                    feedback = AppLanguage.text("已安排测试通知，约 3 秒后送达。")
                } else if !updated.banner || !updated.sound {
                    feedback = settingsHint
                }
            } catch {
                access = try? await MessageNotificationAccess.read()
                feedback = AppLanguage.text("未能完成通知操作，请稍后重试。")
            }
        }
    }
}
