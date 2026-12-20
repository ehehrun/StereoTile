import AppKit
import SwiftUI

struct DepthPreviewInteraction: NSViewRepresentable {
    var onRotate: (CGFloat, CGFloat) -> Void
    var onZoom: (Double) -> Void

    func makeNSView(context: Context) -> PointerView {
        PointerView(onRotate: onRotate, onZoom: onZoom)
    }

    func updateNSView(_ view: PointerView, context: Context) {
        view.onRotate = onRotate
        view.onZoom = onZoom
    }

    final class PointerView: NSView {
        var onRotate: (CGFloat, CGFloat) -> Void
        var onZoom: (Double) -> Void
        private var dragLocation: NSPoint?

        init(onRotate: @escaping (CGFloat, CGFloat) -> Void, onZoom: @escaping (Double) -> Void) {
            self.onRotate = onRotate
            self.onZoom = onZoom
            super.init(frame: .zero)
        }

        @available(*, unavailable)
        required init?(coder: NSCoder) {
            fatalError("Depth preview interaction is created in code.")
        }

        override func resetCursorRects() {
            addCursorRect(bounds, cursor: .openHand)
        }

        override func mouseDown(with event: NSEvent) {
            dragLocation = event.locationInWindow
            NSCursor.closedHand.set()
        }

        override func mouseDragged(with event: NSEvent) {
            guard let dragLocation else { return }
            let location = event.locationInWindow
            self.dragLocation = location
            onRotate(location.x - dragLocation.x, dragLocation.y - location.y)
        }

        override func mouseUp(with event: NSEvent) {
            dragLocation = nil
            let location = convert(event.locationInWindow, from: nil)
            let cursor: NSCursor = bounds.contains(location) ? .openHand : .arrow
            cursor.set()
        }

        override func scrollWheel(with event: NSEvent) {
            guard event.momentumPhase.isEmpty, event.scrollingDeltaY != 0 else { return }
            let sensitivity = event.hasPreciseScrollingDeltas ? 0.0075 : 0.1
            onZoom(exp(Double(event.scrollingDeltaY) * sensitivity))
        }

        override func magnify(with event: NSEvent) {
            let factor = 1 + Double(event.magnification)
            guard factor > 0, factor != 1 else { return }
            onZoom(factor)
        }
    }
}
