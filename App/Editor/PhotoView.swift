import EditModel
import MetalKit
import RenderEngine
import SwiftUI

/// Shows the edited preview, drawn by the same code as the export.
struct PhotoView: UIViewRepresentable {
    let renderer: Renderer
    let source: MTLTexture
    let settings: EditSettings

    func makeCoordinator() -> Coordinator { Coordinator(renderer) }

    func makeUIView(context: Context) -> MTKView {
        let view = MTKView(frame: .zero, device: renderer.device)
        view.delegate = context.coordinator
        view.framebufferOnly = false
        view.colorPixelFormat = .bgra8Unorm
        (view.layer as? CAMetalLayer)?.colorspace = OutputSpace.displayP3.cgColorSpace
        // Draws only when something changed.
        view.isPaused = true
        view.enableSetNeedsDisplay = true
        return view
    }

    func updateUIView(_ view: MTKView, context: Context) {
        context.coordinator.source = source
        context.coordinator.settings = settings
        view.setNeedsDisplay()
    }

    final class Coordinator: NSObject, MTKViewDelegate {
        let renderer: Renderer
        var source: MTLTexture?
        var settings = EditSettings()

        init(_ renderer: Renderer) { self.renderer = renderer }

        func mtkView(_ view: MTKView, drawableSizeWillChange size: CGSize) { view.setNeedsDisplay() }

        func draw(in view: MTKView) {
            guard let source, let drawable = view.currentDrawable, let buffer = renderer.makeCommandBuffer() else { return }
            let scale = SIMD2(Float(source.width) / Float(drawable.texture.width),
                              Float(source.height) / Float(drawable.texture.height))
            renderer.encode(source, to: drawable.texture, settings: settings, space: .displayP3, scale: scale, in: buffer)
            buffer.present(drawable)
            buffer.commit()
        }
    }
}
