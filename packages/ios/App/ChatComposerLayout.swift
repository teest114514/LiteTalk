import CoreGraphics
import Foundation

/// A single layout for both arrangements keeps the editor and its focus
/// alive when the viewport or Dynamic Type size changes.
struct ChatComposerGeometry {
    struct Frames {
        let accessories: CGRect
        let editor: CGRect
        let action: CGRect
        let height: CGFloat
    }

    static let gap: CGFloat = 6
    static let minimumEditorWidth: CGFloat = 152

    let width: CGFloat
    let editorWidth: CGFloat
    let stacked: Bool
    let accessories: CGSize
    let action: CGSize

    init(proposedWidth: CGFloat?, accessories: CGSize, action: CGSize, prefersStacked: Bool) {
        let controls = accessories.width + action.width
        let ideal = controls + Self.gap * 2 + Self.minimumEditorWidth
        let proposed = proposedWidth.flatMap { $0.isFinite ? $0 : nil } ?? ideal
        width = max(controls + Self.gap, proposed)
        stacked = prefersStacked || width < ideal
        editorWidth = stacked ? width : width - controls - Self.gap * 2
        self.accessories = accessories
        self.action = action
    }

    func frames(editorHeight: CGFloat) -> Frames {
        let actionX = width - action.width
        if stacked {
            let rowHeight = max(accessories.height, action.height)
            let rowY = editorHeight + Self.gap
            let accessoryY = rowY + (rowHeight - accessories.height) / 2
            let actionY = rowY + (rowHeight - action.height) / 2
            let accessoryFrame = CGRect(origin: CGPoint(x: 0, y: accessoryY), size: accessories)
            let editorFrame = CGRect(x: 0, y: 0, width: editorWidth, height: editorHeight)
            let actionFrame = CGRect(origin: CGPoint(x: actionX, y: actionY), size: action)
            return Frames(accessories: accessoryFrame, editor: editorFrame, action: actionFrame, height: rowY + rowHeight)
        }
        let height = max(accessories.height, editorHeight, action.height)
        let accessoryFrame = CGRect(origin: CGPoint(x: 0, y: height - accessories.height), size: accessories)
        let editorFrame = CGRect(x: accessories.width + Self.gap, y: height - editorHeight,
                                 width: editorWidth, height: editorHeight)
        let actionFrame = CGRect(origin: CGPoint(x: actionX, y: height - action.height), size: action)
        return Frames(accessories: accessoryFrame, editor: editorFrame, action: actionFrame, height: height)
    }
}

#if os(iOS)
import SwiftUI

struct MessageComposerLayout: Layout {
    var prefersStacked: Bool

    func sizeThatFits(proposal: ProposedViewSize, subviews: Subviews, cache: inout ()) -> CGSize {
        guard let (geometry, frames) = measure(width: proposal.width, subviews: subviews) else { return .zero }
        return .init(width: geometry.width, height: frames.height)
    }

    func placeSubviews(in bounds: CGRect, proposal: ProposedViewSize, subviews: Subviews, cache: inout ()) {
        guard let (_, frames) = measure(width: bounds.width, subviews: subviews) else { return }
        for (index, frame) in [frames.accessories, frames.editor, frames.action].enumerated() {
            subviews[index].place(at: .init(x: bounds.minX + frame.minX, y: bounds.minY + frame.minY),
                                  anchor: .topLeading, proposal: .init(frame.size))
        }
    }

    private func measure(width: CGFloat?, subviews: Subviews) -> (ChatComposerGeometry, ChatComposerGeometry.Frames)? {
        guard subviews.count == 3 else { return nil }
        let geometry = ChatComposerGeometry(proposedWidth: width,
            accessories: subviews[0].sizeThatFits(.unspecified),
            action: subviews[2].sizeThatFits(.unspecified), prefersStacked: prefersStacked)
        let editor = subviews[1].sizeThatFits(.init(width: geometry.editorWidth, height: nil))
        return (geometry, geometry.frames(editorHeight: editor.height))
    }
}
#endif
