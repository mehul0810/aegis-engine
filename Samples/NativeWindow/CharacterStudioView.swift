import AppKit

/// The two instruments scroll independently. The Metal image keeps the same
/// camera aspect and pixel budget across window and display size changes.
@MainActor
final class CharacterStudioView: NSView {
    let scene = NSScrollView()
    let creation = NSScrollView()
    let stage: NSView
    static let sidebar: CGFloat = 350
    static let editor = CharacterCreator.width + 18
    static let tools = sidebar + editor

    init(size: CGSize, scenePanel: CharacterLabInspector, editorPanel: CharacterCreator, viewport: NSView) {
        stage = viewport
        super.init(frame: NSRect(origin: .zero, size: size))
        wantsLayer = true
        layer?.backgroundColor = NSColor(white: 0.095, alpha: 1).cgColor
        addSubview(viewport)
        for (scroll, panel) in [(scene, scenePanel as NSView), (creation, editorPanel as NSView)] {
            scroll.hasVerticalScroller = true
            scroll.autohidesScrollers = true
            scroll.backgroundColor = .windowBackgroundColor
            scroll.documentView = panel
            addSubview(scroll)
        }
        layout()
        scenePanel.scroll(NSPoint(x: 0, y: max(0, scenePanel.frame.height-size.height)))
    }

    override func layout() {
        super.layout()
        scene.frame = NSRect(x: 0, y: 0, width: Self.sidebar, height: bounds.height)
        creation.frame = NSRect(x: bounds.width-Self.editor, y: 0, width: Self.editor, height: bounds.height)
        let h = max(1, min(bounds.height, (bounds.width-Self.tools)*1.4))
        let w = h / 1.4
        stage.frame = NSRect(x: Self.sidebar + (bounds.width-Self.tools-w)/2, y: (bounds.height-h)/2, width: w, height: h)
    }

    @available(*, unavailable) required init?(coder: NSCoder) { fatalError("No storyboard") }
}
