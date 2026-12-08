import Foundation

@main
private enum CallPresentationChecks {
    static func main() {
        var presentation = VideoCallPresentation()
        precondition(presentation.layout(for: nil) == .docked)
        presentation.observe("one")
        presentation.select(.fullscreen, for: "one", currentID: "one")
        precondition(presentation.layout(for: "one") == .fullscreen)
        presentation.select(.floating, for: "one", currentID: "one")
        precondition(presentation.layout(for: "one") == .floating)
        let chosen = VideoCallPresentation.Anchor(side: .leading, vertical: 0.23)
        presentation.move(chosen, for: "one", currentID: "one")
        precondition(presentation.anchor(for: "one") == chosen)
        precondition(presentation.anchor(for: "two") == .initial)
        presentation.select(.docked, for: "one", currentID: "one")
        precondition(presentation.layout(for: "one") == .docked)
        presentation.move(.initial, for: "one", currentID: "one")
        presentation.select(.floating, for: "one", currentID: "one")
        precondition(presentation.anchor(for: "one") == chosen)

        presentation.select(.fullscreen, for: "one", currentID: "one")
        precondition(presentation.layout(for: nil) == .docked)
        precondition(presentation.layout(for: "two") == .docked)
        presentation.observe(nil)
        presentation.select(.floating, for: "one", currentID: nil)
        precondition(presentation.callID == nil && presentation.mode == .docked)
        presentation.observe("two")
        presentation.select(.fullscreen, for: "one", currentID: "two")
        precondition(presentation.callID == "two" && presentation.layout(for: "two") == .docked)
        presentation.select(.floating, for: "two", currentID: "two")
        presentation.observe("two")
        precondition(presentation.layout(for: "two") == .floating)
        presentation.move(chosen, for: "one", currentID: "two")
        precondition(presentation.anchor(for: "two") == .initial)
        checkFloatingLayout()
        print("Video presentation checks passed: exact call, remembered position, edge snapping, and constrained viewport.")
    }

    private static func checkFloatingLayout() {
        let portrait = FloatingCallLayout(viewport: .init(width: 393, height: 720))
        let constrained = FloatingCallLayout(viewport: .init(width: 393, height: 160))
        precondition(portrait.showsVideo && !constrained.showsVideo)
        let towardTopLeft = portrait.center(for: .initial, drag: .init(width: -10_000, height: -10_000))
        let corner = portrait.snapped(towardTopLeft, from: .initial)
        precondition(corner.side == .leading && corner.vertical == 0)
        let intermediate = VideoCallPresentation.Anchor(side: .leading, vertical: 0.42)
        let measured = portrait.snapped(portrait.center(for: intermediate), from: intermediate)
        precondition(measured.side == .leading && abs(measured.vertical - 0.42) < 0.0001)
        let invalidDrag = CGSize(width: CGFloat.nan, height: CGFloat.infinity)
        precondition(constrained.center(for: intermediate, drag: invalidDrag) == constrained.center(for: intermediate))
        for viewport in [CGSize(width: 393, height: 720), .init(width: 720, height: 320),
                         .init(width: 330, height: 162), .init(width: 100, height: 28), .zero] {
            let layout = FloatingCallLayout(viewport: viewport)
            for anchor in [VideoCallPresentation.Anchor.initial, corner, intermediate] {
                for delta in [CGSize.zero, .init(width: -6000, height: 8000), .init(width: 6100, height: -8000)] {
                    let center = layout.center(for: anchor, drag: delta)
                    let edge = layout.snapped(center, from: anchor)
                    let position = layout.center(for: edge)
                    precondition(position.x - layout.size.width / 2 >= layout.region.minX - 0.001)
                    precondition(position.x + layout.size.width / 2 <= layout.region.maxX + 0.001)
                    precondition(position.y - layout.size.height / 2 >= layout.region.minY - 0.001)
                    precondition(position.y + layout.size.height / 2 <= layout.region.maxY + 0.001)
                }
            }
        }
    }
}
