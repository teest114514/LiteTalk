import Foundation

@main
private enum AppSwitcherPrivacyChecks {
    static func main() {
        var first = AppSwitcherPrivacyState<Int>()
        var second = AppSwitcherPrivacyState<Int>()

        precondition(first.shouldCover(after: .didActivate, from: 1) == nil)
        precondition(first.attach(1, active: true) == false)
        precondition(second.attach(2, active: false) == true)
        precondition(first.shouldCover(after: .willDeactivate, from: 1) == true)
        precondition(first.shouldCover(after: .didEnterBackground, from: 1) == true)
        precondition(first.shouldCover(after: .didActivate, from: 2) == nil)
        precondition(second.shouldCover(after: .willDeactivate, from: 1) == nil)
        precondition(second.shouldCover(after: .didActivate, from: 2) == false)
        precondition(first.shouldCover(after: .didActivate, from: 1) == false)

        first.detach()
        precondition(first.shouldCover(after: .didEnterBackground, from: 1) == nil)
        precondition(first.attach(3, active: false) == true)
        precondition(first.shouldCover(after: .didActivate, from: 1) == nil)
        precondition(first.shouldCover(after: .didActivate, from: 3) == false)
        print("App switcher privacy checks passed: deactivation, background, activation, and stale and foreign scenes.")
    }
}
