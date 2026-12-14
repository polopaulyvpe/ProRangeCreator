import PRCore
import PRStorage
import simd
import SwiftUI

// Pipette au doigt : appui long, puis le doigt se promène. Une loupe ronde montre la toile agrandie sous le doigt et la couleur
// visée ; la couleur du pinceau ne change qu'au lâcher.

/// Ce que montre la loupe.
struct EyedropperLoupe {
    /// Doigt, en points de la toile.
    var point: CGPoint
    /// Couleur visée, sRGB encodé (comme `CanvasSession.color`) ; nil hors du panorama.
    var color: SIMD3<Double>?
    var image: CGImage?
}

/// Tuiles déjà composées pendant une pipette : la toile ne change pas, chacune n'est calculée qu'une fois.
@MainActor
final class EyedropperTiles {
    private var tiles: [TileCoord: [SIMD4<Float>]] = [:]
    private var allowance = 0

    func reset() { tiles = [:] }

    /// Nombre de tuiles qu'on accepte de composer pour la prochaine image de la loupe (près des pôles, elle en couvre beaucoup).
    func allow(_ count: Int) { allowance = count }

    func tile(_ coord: TileCoord, compose: () -> [SIMD4<Float>]) -> [SIMD4<Float>]? {
        if let known = tiles[coord] { return known }
        guard allowance > 0 else { return nil }
        allowance -= 1
        if tiles.count > 64 { tiles = [:] }
        let made = compose()
        tiles[coord] = made
        return made
    }
}

extension CanvasSession {
    func eyedropperBegan(at point: CGPoint, in size: CGSize) {
        eyedropperTiles.reset()
        eyedropper = EyedropperLoupe(point: point)
        UIImpactFeedbackGenerator(style: .light).impactOccurred()
        eyedropperMoved(to: point, in: size)
    }

    func eyedropperMoved(to point: CGPoint, in size: CGSize) {
        guard eyedropper != nil, size.width > 1, size.height > 1 else { return }
        let parameters = view.parameters(aspect: Double(size.width / size.height))
        eyedropperTiles.allow(6)
        let center = canvasColor(at: point, in: size, parameters: parameters)
        // Image de la loupe : petits carrés, pour viser un point précis.
        let side = EyedropperOverlay.samples
        let span = EyedropperOverlay.span
        let step = span / CGFloat(side)
        var bytes = [UInt8](repeating: 0, count: side * side * 4)
        for j in 0..<side {
            for i in 0..<side {
                let sample = CGPoint(x: point.x + (CGFloat(i) + 0.5) * step - span / 2,
                                     y: point.y + (CGFloat(j) + 0.5) * step - span / 2)
                guard let c = canvasColor(at: sample, in: size, parameters: parameters) else { continue }
                let k = (j * side + i) * 4
                bytes[k] = ColorTransfer.encode8(c.x)
                bytes[k + 1] = ColorTransfer.encode8(c.y)
                bytes[k + 2] = ColorTransfer.encode8(c.z)
                bytes[k + 3] = 255
            }
        }
        eyedropper = EyedropperLoupe(point: point, color: center.map { Self.encoded($0) }, image: Self.loupeImage(bytes, side: side))
    }

    func eyedropperEnded() {
        if let picked = eyedropper?.color { pickColor(picked) }
        eyedropper = nil
        eyedropperTiles.reset()
    }

    /// Couleur linéaire de la toile en un point de l'écran (toute la pile composée sur le papier).
    private func canvasColor(at point: CGPoint, in size: CGSize, parameters: ProjectionParameters) -> SIMD3<Float>? {
        let ndc = SIMD2<Double>(Double(point.x / size.width) * 2 - 1, 1 - Double(point.y / size.height) * 2)
        guard let d = parameters.direction(ndc: ndc) else { return nil }
        let p = Equirect.pixel(from: d, width: stack.width, height: stack.height)
        let x = min(stack.width - 1, max(0, Int(p.x)))
        let y = min(stack.height - 1, max(0, Int(p.y)))
        let coord = TileCoord.containing(x: x, y: y)
        let tile = eyedropperTiles.tile(coord) {
            LayerCompositor.compositeTile(coord, stack: stack, paper: stack.background, space: blendSpace)
        }
        guard let tile else { return nil }
        let pixel = tile[(y % TileSize.side) * TileSize.side + x % TileSize.side]
        return SIMD3<Float>(pixel.x, pixel.y, pixel.z)
    }

    private static func encoded(_ c: SIMD3<Float>) -> SIMD3<Double> {
        let e = ColorTransfer.toEncoded(c)
        return [Double(min(1, max(0, e.x))), Double(min(1, max(0, e.y))), Double(min(1, max(0, e.z)))]
    }

    private static func loupeImage(_ bytes: [UInt8], side: Int) -> CGImage? {
        guard let provider = CGDataProvider(data: Data(bytes) as CFData),
              let space = CGColorSpace(name: CGColorSpace.sRGB) else { return nil }
        return CGImage(width: side, height: side, bitsPerComponent: 8, bitsPerPixel: 32, bytesPerRow: side * 4, space: space,
                       bitmapInfo: CGBitmapInfo(rawValue: CGImageAlphaInfo.premultipliedLast.rawValue),
                       provider: provider, decode: nil, shouldInterpolate: false, intent: .defaultIntent)
    }
}

/// Loupe ronde au-dessus du doigt : la toile agrandie, entourée de la couleur visée (en haut) et de la couleur actuelle (en bas).
struct EyedropperOverlay: View {
    let session: CanvasSession

    /// Côté de la zone agrandie, en points, et nombre de carrés dans chaque sens.
    static let span: CGFloat = 33
    static let samples = 33
    private static let diameter: CGFloat = 132
    private static let ring: CGFloat = 16

    var body: some View {
        GeometryReader { geo in
            if let loupe = session.eyedropper {
                lens(loupe)
                    .position(place(loupe.point, in: geo.size))
            }
        }
    }

    private func lens(_ loupe: EyedropperLoupe) -> some View {
        let current = Self.color(session.color)
        let aimed = loupe.color.map { Self.color($0) } ?? current
        let outer = Self.diameter + 2 * Self.ring
        return ZStack {
            Circle().fill(Color(white: 0.5))
            if let image = loupe.image {
                Image(decorative: image, scale: 1)
                    .resizable()
                    .interpolation(.none)
            }
        }
        .frame(width: Self.diameter, height: Self.diameter)
        .clipShape(Circle())
        .overlay {
            // Point visé.
            RoundedRectangle(cornerRadius: 3)
                .strokeBorder(Color.white, lineWidth: 2)
                .frame(width: 14, height: 14)
                .shadow(color: .black.opacity(0.8), radius: 1)
        }
        .background {
            ZStack {
                Circle().fill(current)
                Circle().fill(aimed)
                    .mask(alignment: .top) { Rectangle().frame(height: outer / 2) }
            }
            .frame(width: outer, height: outer)
        }
        .overlay { Circle().strokeBorder(Color.white, lineWidth: 2).frame(width: outer + 2, height: outer + 2) }
        .shadow(color: .black.opacity(0.35), radius: 8)
    }

    /// Au-dessus du doigt, en dessous s'il est trop haut, toujours entière à l'écran.
    private func place(_ point: CGPoint, in size: CGSize) -> CGPoint {
        let radius = Self.diameter / 2 + Self.ring + 6
        let gap = radius + 44
        let y = point.y - gap > radius ? point.y - gap : point.y + gap
        let x = min(max(radius, point.x), max(radius, size.width - radius))
        return CGPoint(x: x, y: y)
    }

    private static func color(_ c: SIMD3<Double>) -> Color { Color(.sRGB, red: c.x, green: c.y, blue: c.z) }
}
