import Foundation

@main
private enum PhoneWorkspaceEntryChecks {
    static func main() {
        // The branch is chosen by whether the app has an authorized
        // profile, never by transient session or storage availability.
        for connected in [true, false] {
            for inboxOpen in [true, false] {
                precondition(PhoneWorkspaceEntry(provisioned: false, connected: connected,
                                                 inboxOpen: inboxOpen) == .offlineDemo)
            }
        }
        let opened = PhoneWorkspaceEntry(provisioned: true, connected: true, inboxOpen: true)
        let unreadable = PhoneWorkspaceEntry(provisioned: true, connected: true, inboxOpen: false)
        let disconnected = PhoneWorkspaceEntry(provisioned: true, connected: false, inboxOpen: false)
        let staleStore = PhoneWorkspaceEntry(provisioned: true, connected: false, inboxOpen: true)
        precondition(opened == .liveInbox)
        precondition(unreadable == .inboxUnavailable)
        precondition(disconnected == .needsAuthorization && staleStore == disconnected)
        precondition(opened.canOpenAfterPairing)
        precondition(!unreadable.canOpenAfterPairing && !disconnected.canOpenAfterPairing && !staleStore.canOpenAfterPairing)
        precondition(!PhoneWorkspaceEntry.offlineDemo.canOpenAfterPairing)
        precondition(Set([opened.title, unreadable.title, disconnected.title]) == ["iPhone 直连"])
        print("Connection entry checks passed: offline, connected, unavailable, disconnected and stale store.")
    }
}
