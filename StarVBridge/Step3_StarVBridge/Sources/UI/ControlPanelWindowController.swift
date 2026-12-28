import Cocoa
import SwiftUI

/// Translucent macOS 26 Liquid Glass Control Panel window hosting SwiftUI `ControlPanelView`.
final class ControlPanelWindowController: NSWindowController {
    init(state: StarVAppState, hostScreen: NSScreen) {
        let winW: CGFloat = 456
        let winH: CGFloat = 720
        let sf = hostScreen.visibleFrame
        let origin = NSPoint(x: sf.midX - winW * 0.5, y: sf.midY - winH * 0.5)

        let win = NSWindow(
            contentRect: NSRect(origin: origin, size: NSSize(width: winW, height: winH)),
            styleMask: [.titled, .closable, .miniaturizable, .fullSizeContentView],
            backing: .buffered,
            defer: false
        )
        win.title = "StarVBridge"
        win.titleVisibility = .hidden
        win.titlebarAppearsTransparent = true
        win.isMovableByWindowBackground = true
        win.isOpaque = false
        win.backgroundColor = .clear
        win.appearance = NSAppearance(named: .darkAqua)
        win.isReleasedWhenClosed = false

        super.init(window: win)

        let hosting = NSHostingController(rootView: ControlPanelView(state: state))
        hosting.view.translatesAutoresizingMaskIntoConstraints = false

        let container: NSView
        if #available(macOS 26.0, *) {
            let glassView = NSGlassEffectView(frame: NSRect(origin: .zero, size: NSSize(width: winW, height: winH)))
            glassView.cornerRadius = 20
            glassView.contentView = hosting.view
            container = glassView
        } else {
            let visual = NSVisualEffectView(frame: NSRect(origin: .zero, size: NSSize(width: winW, height: winH)))
            visual.material = .hudWindow
            visual.blendingMode = .behindWindow
            visual.state = .active
            visual.addSubview(hosting.view)
            NSLayoutConstraint.activate([
                hosting.view.leadingAnchor.constraint(equalTo: visual.leadingAnchor),
                hosting.view.trailingAnchor.constraint(equalTo: visual.trailingAnchor),
                hosting.view.topAnchor.constraint(equalTo: visual.topAnchor),
                hosting.view.bottomAnchor.constraint(equalTo: visual.bottomAnchor),
            ])
            container = visual
        }

        win.contentView = container
    }

    required init?(coder: NSCoder) { nil }
}
