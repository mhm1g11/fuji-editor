import EditModel
import MetalKit
import RenderEngine
import SwiftUI

/// Where the photo lies in its view.
enum PhotoLayout {
    static func fit(aspect: CGFloat, in size: CGSize, inset: CGFloat) -> CGRect {
        let room = CGSize(width: max(1, size.width - 2 * inset), height: max(1, size.height - 2 * inset))
        let width = min(room.width, room.height * aspect)
        let fitted = CGSize(width: width, height: width / aspect)
        return CGRect(x: (size.width - fitted.width) / 2, y: (size.height - fitted.height) / 2,
                      width: fitted.width, height: fitted.height)
    }
    /// Room for the crop handles.
    static let cropInset: CGFloat = 20
}

/// Shows the edited photo, drawn by the same code as the export.
/// Two fingers zoom and move. One finger paints in the brush, and otherwise moves the zoomed photo.
/// Holding a finger on the photo shows it without the edit.
struct PhotoView: UIViewRepresentable {
    let model: EditorModel
    let renderer: Renderer
    let image: PreparedImage
    /// Read here, so that SwiftUI updates the view when they change.
    let settings: EditSettings
    let tool: Tool
    let isPainting: Bool
    let overlay: Int?

    func makeCoordinator() -> Coordinator { Coordinator(model, renderer) }

    func makeUIView(context: Context) -> Canvas {
        let view = Canvas(frame: .zero, device: renderer.device)
        view.delegate = context.coordinator
        view.coordinator = context.coordinator
        view.framebufferOnly = false
        view.colorPixelFormat = .bgra8Unorm
        view.isMultipleTouchEnabled = true
        (view.layer as? CAMetalLayer)?.colorspace = OutputSpace.displayP3.cgColorSpace
        // Draws only when something changed.
        view.isPaused = true
        view.enableSetNeedsDisplay = true
        context.coordinator.attach(to: view)
        return view
    }

    func updateUIView(_ view: Canvas, context: Context) {
        let c = context.coordinator
        if c.image?.texture !== image.texture {
            c.painter = nil
            c.resetZoom()
        }
        if (c.tool == .crop) != (tool == .crop) { c.resetZoom() }
        c.image = image
        c.settings = settings
        c.tool = tool
        c.paints = tool == .masks && isPainting
        c.overlay = overlay
        view.setNeedsDisplay()
    }

    final class Canvas: MTKView {
        weak var coordinator: Coordinator?

        override func layoutSubviews() {
            super.layoutSubviews()
            setNeedsDisplay()
        }
        override func touchesBegan(_ touches: Set<UITouch>, with event: UIEvent?) {
            if event?.allTouches?.count == 1, let touch = touches.first { coordinator?.began(touch, in: self) }
        }
        override func touchesMoved(_ touches: Set<UITouch>, with event: UIEvent?) {
            if let touch = touches.first { coordinator?.moved(event?.coalescedTouches(for: touch) ?? [touch], in: self) }
        }
        override func touchesEnded(_ touches: Set<UITouch>, with event: UIEvent?) { coordinator?.ended() }
        override func touchesCancelled(_ touches: Set<UITouch>, with event: UIEvent?) { coordinator?.cancelled() }
    }

    @MainActor
    final class Coordinator: NSObject, MTKViewDelegate, UIGestureRecognizerDelegate {
        let model: EditorModel
        let renderer: Renderer
        var image: PreparedImage?
        var settings = EditSettings()
        var tool = Tool.adjust
        var paints = false
        var overlay: Int?
        var painter: MaskPainter?

        private let scratch = RenderScratch()
        private var zoom: CGFloat = 1
        private var pan = CGPoint.zero
        private var pinchCentre = CGPoint.zero
        private var isStroking = false
        private var showsBefore = false

        init(_ model: EditorModel, _ renderer: Renderer) {
            self.model = model
            self.renderer = renderer
        }

        // MARK: Drawing

        /// A white square has no frame to drag, so the crop tool shows the finished picture.
        private var showsCropFrame: Bool { tool == .crop && settings.geometry.aspect != .whiteSquare }

        /// The crop frame lies over the whole photo. Otherwise only the cropped part shows.
        private var shownGeometry: Geometry {
            var geometry = settings.geometry
            if showsCropFrame { geometry.crop = CropRect() }
            return geometry
        }

        /// Where the picture lies, with its white bars.
        private func pictureRect(in size: CGSize) -> CGRect {
            guard let image else { return .zero }
            let shown = shownGeometry.pictureSize(width: Double(image.texture.width), height: Double(image.texture.height))
            let fitted = PhotoLayout.fit(aspect: shown.width / shown.height, in: size,
                                         inset: showsCropFrame ? PhotoLayout.cropInset : 0)
            let width = fitted.width * zoom, height = fitted.height * zoom
            return CGRect(x: size.width / 2 + pan.x - width / 2, y: size.height / 2 + pan.y - height / 2,
                          width: width, height: height)
        }

        /// Where the photo itself lies.
        private func photoRect(in size: CGSize) -> CGRect {
            let picture = pictureRect(in: size), source = model.imageSize
            let photo = shownGeometry.croppedSize(width: source.width, height: source.height)
            let whole = shownGeometry.pictureSize(width: source.width, height: source.height)
            let width = picture.width * photo.width / whole.width, height = picture.height * photo.height / whole.height
            return CGRect(x: picture.midX - width / 2, y: picture.midY - height / 2, width: width, height: height)
        }

        nonisolated func mtkView(_ view: MTKView, drawableSizeWillChange size: CGSize) {}

        nonisolated func draw(in view: MTKView) { MainActor.assumeIsolated { drawPhoto(in: view) } }

        private func drawPhoto(in view: MTKView) {
            guard let image, view.bounds.width > 0, let drawable = view.currentDrawable else { return }
            var shown = showsBefore ? settings.before : settings
            shown.geometry = shownGeometry
            if !shown.masks.isEmpty {
                if painter == nil {
                    painter = try? MaskPainter(renderer, width: image.texture.width, height: image.texture.height)
                }
                painter?.update(shown.masks)
            }
            guard let buffer = renderer.makeCommandBuffer() else { return }
            let pixels = Float(drawable.texture.width) / Float(view.bounds.width)
            let rect = photoRect(in: view.bounds.size)
            do {
                try renderer.encode(image, to: drawable.texture, settings: shown, space: .displayP3,
                                    frame: SIMD2(Float(rect.width), Float(rect.height)) * pixels,
                                    offset: SIMD2(Float(-rect.minX), Float(-rect.minY)) * pixels,
                                    masks: shown.masks.isEmpty ? nil : painter?.texture,
                                    overlay: showsBefore ? nil : overlay, scratch: scratch,
                                    onRefined: { [weak view] in DispatchQueue.main.async { view?.setNeedsDisplay() } }, in: buffer)
            } catch {
                return
            }
            buffer.present(drawable)
            buffer.commit()
        }

        // MARK: Zoom

        func attach(to view: UIView) {
            let pinch = UIPinchGestureRecognizer(target: self, action: #selector(pinched))
            let drag = UIPanGestureRecognizer(target: self, action: #selector(dragged))
            let hold = UILongPressGestureRecognizer(target: self, action: #selector(held))
            hold.minimumPressDuration = 0.25
            drag.maximumNumberOfTouches = 1
            let tap = UITapGestureRecognizer(target: self, action: #selector(tapped))
            tap.numberOfTapsRequired = 2
            for recognizer in [pinch, drag, hold, tap] {
                recognizer.delegate = self
                view.addGestureRecognizer(recognizer)
            }
        }

        func resetZoom() {
            zoom = 1
            pan = .zero
        }

        private func setZoom(_ new: CGFloat, around point: CGPoint, in view: UIView) {
            let limited = min(max(new, 1), 8), ratio = limited / zoom
            let centre = CGPoint(x: view.bounds.midX, y: view.bounds.midY)
            pan.x = (point.x - centre.x) * (1 - ratio) + pan.x * ratio
            pan.y = (point.y - centre.y) * (1 - ratio) + pan.y * ratio
            zoom = limited
            limitPan(in: view)
        }

        private func limitPan(in view: UIView) {
            let rect = pictureRect(in: view.bounds.size)
            let x = max(0, (rect.width - view.bounds.width) / 2), y = max(0, (rect.height - view.bounds.height) / 2)
            pan = CGPoint(x: min(max(pan.x, -x), x), y: min(max(pan.y, -y), y))
            view.setNeedsDisplay()
        }

        @objc private func pinched(_ g: UIPinchGestureRecognizer) {
            guard let view = g.view, tool != .crop else { return }
            let location = g.location(in: view)
            // The middle jumps when a finger lifts.
            if g.state == .changed, g.numberOfTouches == 2 {
                pan.x += location.x - pinchCentre.x
                pan.y += location.y - pinchCentre.y
                setZoom(zoom * g.scale, around: location, in: view)
            }
            pinchCentre = location
            g.scale = 1
        }

        @objc private func dragged(_ g: UIPanGestureRecognizer) {
            guard let view = g.view, tool != .crop else { return }
            let move = g.translation(in: view)
            pan.x += move.x
            pan.y += move.y
            g.setTranslation(.zero, in: view)
            limitPan(in: view)
        }

        @objc private func held(_ g: UILongPressGestureRecognizer) {
            showsBefore = g.state == .began || g.state == .changed
            g.view?.setNeedsDisplay()
        }

        @objc private func tapped(_ g: UITapGestureRecognizer) {
            guard let view = g.view else { return }
            setZoom(zoom > 1.01 ? 1 : 3, around: g.location(in: view), in: view)
        }

        func gestureRecognizerShouldBegin(_ g: UIGestureRecognizer) -> Bool {
            if tool == .crop { return false }
            if g is UIPinchGestureRecognizer { return true }
            return !paints
        }

        func gestureRecognizer(_ g: UIGestureRecognizer,
                               shouldRecognizeSimultaneouslyWith other: UIGestureRecognizer) -> Bool {
            !(g is UILongPressGestureRecognizer) && !(other is UILongPressGestureRecognizer)
        }

        // MARK: Brush

        private func photoPoint(_ location: CGPoint, in view: UIView) -> Point {
            let rect = photoRect(in: view.bounds.size)
            let point = Point((location.x - rect.minX) / rect.width, (location.y - rect.minY) / rect.height)
            return settings.geometry.sourcePoint(point, width: model.imageSize.width, height: model.imageSize.height)
        }

        func began(_ touch: UITouch, in view: UIView) {
            guard paints, image != nil else { return }
            let size = model.imageSize
            let cropped = settings.geometry.croppedSize(width: size.width, height: size.height)
            let sourcePixelsPerPoint = cropped.width / photoRect(in: view.bounds.size).width
            isStroking = true
            model.beginStroke(at: photoPoint(touch.location(in: view), in: view),
                              radius: model.brush.size * sourcePixelsPerPoint / max(size.width, size.height))
        }

        func moved(_ touches: [UITouch], in view: UIView) {
            guard isStroking else { return }
            model.extendStroke(to: touches.map { photoPoint($0.location(in: view), in: view) })
        }

        func ended() {
            guard isStroking else { return }
            isStroking = false
            model.commit()
        }

        /// A second finger started to zoom, so the first one did not mean to paint.
        func cancelled() {
            guard isStroking else { return }
            isStroking = false
            model.cancelStroke()
        }
    }
}
