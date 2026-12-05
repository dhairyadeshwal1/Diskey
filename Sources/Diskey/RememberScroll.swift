import AppKit
import SwiftUI

struct RememberScroll: NSViewRepresentable {
    @Binding var offset: CGFloat

    func makeNSView(context: Context) -> ScrollObserver {
        let view = ScrollObserver()
        view.savedOffset = offset
        view.save = { offset = $0 }
        return view
    }

    func updateNSView(_ view: ScrollObserver, context: Context) {
        view.save = { offset = $0 }
        view.attachWhenReady()
    }

    static func dismantleNSView(_ view: ScrollObserver, coordinator: ()) { view.detach() }

    final class ScrollObserver: NSView {
        var savedOffset: CGFloat = 0
        var save: (CGFloat) -> Void = { _ in }
        private weak var scroll: NSScrollView?
        private var observer: NSObjectProtocol?
        private var attempts = 0

        override func viewDidMoveToWindow() {
            super.viewDidMoveToWindow()
            attachWhenReady()
        }

        func attachWhenReady() {
            guard observer == nil, window != nil, attempts < 20 else { return }
            attempts += 1
            DispatchQueue.main.asyncAfter(deadline: .now() + 0.05) { [weak self] in
                guard let self, self.window != nil, self.observer == nil else { return }
                var ancestor = self.superview
                while let current = ancestor {
                    if let scroll = self.findScroll(current) {
                        self.scroll = scroll
                        let clip = scroll.contentView
                        let maximum = max(0, (scroll.documentView?.frame.height ?? 0) - clip.bounds.height)
                        if self.savedOffset > maximum, self.attempts < 5 { self.attachWhenReady(); return }
                        clip.scroll(to: NSPoint(x: clip.bounds.origin.x, y: min(self.savedOffset, maximum)))
                        scroll.reflectScrolledClipView(clip)
                        clip.postsBoundsChangedNotifications = true
                        self.observer = NotificationCenter.default.addObserver(forName: NSView.boundsDidChangeNotification, object: clip, queue: .main) { [weak self, weak clip] _ in
                            guard let self, self.window != nil, let clip else { return }
                            self.save(clip.bounds.origin.y)
                        }
                        return
                    }
                    ancestor = current.superview
                }
                self.attachWhenReady()
            }
        }

        private func findScroll(_ view: NSView) -> NSScrollView? {
            if let scroll = view as? NSScrollView {
                let ownFrame = convert(bounds, to: nil)
                let scrollFrame = scroll.convert(scroll.bounds, to: nil)
                if ownFrame.width > 0, ownFrame.height > 0,
                   scrollFrame.contains(NSPoint(x: ownFrame.midX, y: ownFrame.midY)) { return scroll }
            }
            for child in view.subviews {
                if let found = findScroll(child) { return found }
            }
            return nil
        }

        func detach() {
            if let observer { NotificationCenter.default.removeObserver(observer) }
            observer = nil
        }
        deinit { if let observer { NotificationCenter.default.removeObserver(observer) } }
    }
}
