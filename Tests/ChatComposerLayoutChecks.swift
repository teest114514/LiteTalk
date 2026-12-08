import CoreGraphics
import Foundation

@main
private enum ChatComposerLayoutChecks {
    static func main() {
        let grouped = CGSize(width: 93, height: 44)
        let direct = CGSize(width: 44, height: 44)
        let action = CGSize(width: 44, height: 44)

        let regular = ChatComposerGeometry(proposedWidth: 358, accessories: grouped, action: action, prefersStacked: false)
        precondition(!regular.stacked && regular.editorWidth == 209)
        let inline = regular.frames(editorHeight: 75)
        precondition(inline.height == 75 && inline.accessories.maxY == inline.editor.maxY && inline.action.maxY == inline.editor.maxY)
        precondition(inline.editor.minX - inline.accessories.maxX == ChatComposerGeometry.gap)
        precondition(inline.action.minX - inline.editor.maxX == ChatComposerGeometry.gap)

        let narrow = ChatComposerGeometry(proposedWidth: 278, accessories: grouped, action: action, prefersStacked: false)
        let solo = ChatComposerGeometry(proposedWidth: 278, accessories: direct, action: action, prefersStacked: false)
        precondition(narrow.stacked && narrow.editorWidth == 278 && !solo.stacked)
        let large = ChatComposerGeometry(proposedWidth: 358, accessories: grouped, action: action, prefersStacked: true)
        precondition(large.stacked && large.editorWidth == 358)
        let stacked = large.frames(editorHeight: 85)
        precondition(stacked.accessories.minY == stacked.editor.maxY + ChatComposerGeometry.gap)
        precondition(stacked.accessories.size == grouped && stacked.action.size == action && stacked.action.maxX == large.width)
        precondition(!stacked.editor.intersects(stacked.accessories) && !stacked.editor.intersects(stacked.action))
        precondition(!stacked.action.intersects(stacked.accessories) && stacked.height == stacked.action.maxY)

        let intrinsic = ChatComposerGeometry(proposedWidth: .infinity, accessories: grouped, action: action, prefersStacked: false)
        precondition(!intrinsic.stacked && intrinsic.editorWidth == ChatComposerGeometry.minimumEditorWidth)
        let minimum = ChatComposerGeometry(proposedWidth: 0, accessories: grouped, action: action, prefersStacked: false)
        let minimumFrames = minimum.frames(editorHeight: 44)
        precondition(minimum.stacked && !minimumFrames.accessories.intersects(minimumFrames.action))
        print("Composer layout checks passed: compact group chat, Dynamic Type, inline spacing, full-width editor, and non-overlapping touch targets.")
    }
}
