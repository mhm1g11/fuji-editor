import EditModel
import SwiftUI

struct CropPanel: View {
    @Bindable var model: EditorModel
    /// The crop before the straighten slider moved, so that it grows back on the way to 0.
    @State private var start: Geometry?

    var body: some View {
        VStack(spacing: 12) {
            ChipRow(choices: CropAspect.allCases, selection: Binding(
                get: { model.settings.geometry.aspect },
                set: { change(aspect: $0) })) { $0.title }
            ValueSlider(title: "Straighten", value: Binding(
                get: { model.settings.geometry.straighten }, set: { straighten($0) }),
                range: -45...45, format: "%+.1f°", onCommit: {
                    start = nil
                    model.commit()
                })
                .padding(.horizontal)
            HStack {
                action("Rotate", "rotate.right") { $0.turn() }
                action("Mirror", "arrow.left.and.right.righttriangle.left.righttriangle.right") { $0.mirror() }
                Button { change(aspect: model.settings.geometry.aspect, flips: true) } label: {
                    label(model.settings.geometry.isPortrait ? "Landscape" : "Portrait", "rectangle.portrait.rotate")
                }
                .disabled([.free, .whiteSquare, .square].contains(model.settings.geometry.aspect))
                action("Reset", "arrow.counterclockwise") { $0 = Geometry() }
                    .disabled(model.settings.geometry == Geometry())
            }
            .padding(.horizontal)
            Spacer(minLength: 0)
        }
    }

    private func label(_ title: String, _ symbol: String) -> some View {
        VStack(spacing: 4) {
            Image(systemName: symbol).font(.title3).frame(height: 26)
            Text(title).font(.caption)
        }
        .frame(maxWidth: .infinity, minHeight: 50)
        .contentShape(.rect)
    }

    private func action(_ title: String, _ symbol: String, _ change: @escaping (inout Geometry) -> Void) -> some View {
        Button {
            change(&model.settings.geometry)
            model.commit()
        } label: { label(title, symbol) }
    }

    private func change(aspect: CropAspect, flips: Bool = false) {
        let size = model.imageSize
        let portrait = flips ? !model.settings.geometry.isPortrait : nil
        model.settings.geometry.setAspect(aspect, portrait: portrait, width: size.width, height: size.height)
        model.commit()
    }

    private func straighten(_ angle: Double) {
        let base = start ?? model.settings.geometry
        start = base
        var geometry = base
        geometry.straighten = angle
        let size = model.imageSize
        // A photo that was not cropped yet should lose as little as possible in every direction.
        geometry.constrain(width: size.width, height: size.height)
        model.settings.geometry = geometry
    }
}

/// The crop frame with its handles, drawn over the whole photo.
struct CropOverlay: View {
    @Bindable var model: EditorModel
    @State private var drag: (start: CropRect, x: Int, y: Int)?

    var body: some View {
        GeometryReader { space in
            let size = model.imageSize
            let turned = model.settings.geometry.turnedSize(width: size.width, height: size.height)
            let photo = PhotoLayout.fit(aspect: turned.width / turned.height, in: space.size, inset: PhotoLayout.cropInset)
            let crop = model.settings.geometry.crop
            let frame = CGRect(x: photo.minX + crop.x * photo.width, y: photo.minY + crop.y * photo.height,
                               width: crop.width * photo.width, height: crop.height * photo.height)
            Canvas { context, size in draw(context, size, frame) }
                .contentShape(.rect)
                .gesture(DragGesture(minimumDistance: 1)
                    .onChanged { changed($0, frame, photo) }
                    .onEnded { _ in
                        drag = nil
                        model.commit()
                    })
        }
        .accessibilityLabel("Crop frame")
    }

    private func draw(_ context: GraphicsContext, _ size: CGSize, _ frame: CGRect) {
        var outside = Path(CGRect(origin: .zero, size: size))
        outside.addRect(frame)
        context.fill(outside, with: .color(.black.opacity(0.6)), style: FillStyle(eoFill: true))
        var grid = Path()
        for i in 1..<3 {
            let x = frame.minX + frame.width * CGFloat(i) / 3, y = frame.minY + frame.height * CGFloat(i) / 3
            grid.move(to: CGPoint(x: x, y: frame.minY))
            grid.addLine(to: CGPoint(x: x, y: frame.maxY))
            grid.move(to: CGPoint(x: frame.minX, y: y))
            grid.addLine(to: CGPoint(x: frame.maxX, y: y))
        }
        context.stroke(grid, with: .color(.white.opacity(0.4)), lineWidth: 0.5)
        context.stroke(Path(frame), with: .color(.white), lineWidth: 1)
        var corners = Path()
        let arm = min(20, frame.width / 3, frame.height / 3)
        for (x, dx) in [(frame.minX, arm), (frame.maxX, -arm)] {
            for (y, dy) in [(frame.minY, arm), (frame.maxY, -arm)] {
                corners.move(to: CGPoint(x: x + dx, y: y))
                corners.addLine(to: CGPoint(x: x, y: y))
                corners.addLine(to: CGPoint(x: x, y: y + dy))
            }
        }
        context.stroke(corners, with: .color(.white), lineWidth: 4)
    }

    private func changed(_ value: DragGesture.Value, _ frame: CGRect, _ photo: CGRect) {
        if drag == nil {
            /// -1 near the first edge, 1 near the last one, 0 between them.
            func side(_ p: CGFloat, _ low: CGFloat, _ high: CGFloat) -> Int {
                let reach = min(28, (high - low) / 3)
                return p < low + reach ? -1 : p > high - reach ? 1 : 0
            }
            drag = (model.settings.geometry.crop, side(value.startLocation.x, frame.minX, frame.maxX),
                    side(value.startLocation.y, frame.minY, frame.maxY))
        }
        guard let drag else { return }
        let size = model.imageSize
        var geometry = model.settings.geometry
        geometry.crop = drag.start
        let target = Self.target(drag.start, x: drag.x, y: drag.y, dx: value.translation.width / photo.width,
                                 dy: value.translation.height / photo.height,
                                 ratio: geometry.lockedRatio.map { $0 * photo.height / photo.width })
        geometry.approach(target, width: size.width, height: size.height)
        model.settings.geometry = geometry
    }

    /// `ratio` is width divided by height in the 0 to 1 units of the crop.
    private static func target(_ c: CropRect, x: Int, y: Int, dx: Double, dy: Double, ratio: Double?) -> CropRect {
        if x == 0 && y == 0 { return CropRect(x: c.x + dx, y: c.y + dy, width: c.width, height: c.height) }
        let smallest = 0.05
        var width = max(smallest, c.width + Double(x) * dx), height = max(smallest, c.height + Double(y) * dy)
        if let ratio {
            // Follow the finger on the axis that it moved most, and the other one follows the format.
            if x != 0 && (y == 0 || abs(dx) > abs(dy)) { height = width / ratio } else { width = height * ratio }
        }
        // The opposite side stays. An axis without a handle grows from its centre.
        func origin(_ side: Int, _ start: Double, _ old: Double, _ new: Double) -> Double {
            side < 0 ? start + old - new : side > 0 ? start : start + (old - new) / 2
        }
        return CropRect(x: origin(x, c.x, c.width, width), y: origin(y, c.y, c.height, height), width: width, height: height)
    }
}
