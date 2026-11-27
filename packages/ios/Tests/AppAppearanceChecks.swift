import Foundation

@main
private enum AppAppearanceChecks {
    static func main() {
        precondition(AppAppearance.allCases == [.system, .light, .dark])
        precondition(AppAppearance(saved: "corrupt-or-unknown") == .system)
        precondition(AppAppearance(saved: "") == .system)
        let suite = "xiaomei.appearance.fixture." + UUID().uuidString
        let defaults = UserDefaults(suiteName: suite)!
        defer { defaults.removePersistentDomain(forName: suite) }
        for mode in AppAppearance.allCases {
            defaults.set(mode.rawValue, forKey: AppAppearance.storageKey)
            let reopened = UserDefaults(suiteName: suite)!
            precondition(AppAppearance(saved: reopened.string(forKey: AppAppearance.storageKey) ?? "") == mode)
            precondition(!mode.title.isEmpty)
        }
        print("Appearance checks passed: three modes, independent persisted preference and safe default.")
    }
}
