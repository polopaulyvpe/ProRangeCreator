import Foundation
import PRCore
import simd

/// Fusion HDR de photos d'une même vue prises à plusieurs expositions (bracketing, sur pied) : chaque pixel prend la
/// moyenne pondérée des radiances que donnent les photos où il est bien exposé (ni bouché, ni brûlé).
/// Les écarts d'exposition sont mesurés sur les images elles-mêmes (pas besoin des données EXIF).
public enum HDRMerge {
    public enum Failure: Error, Equatable {
        case notEnoughImages
        case sizeMismatch
    }

    /// Résultat : image de radiances (exposition de la photo du milieu = 1) et expositions relatives trouvées.
    public struct Result: Sendable {
        public var image: ImportedImage
        /// Exposition relative de chaque photo, dans l'ordre reçu (photo du milieu = 1).
        public var exposures: [Double]
        /// Écart total entre la photo la plus sombre et la plus claire (EV).
        public var spanEV: Double
    }

    /// Valeur (linéaire) au-delà de laquelle un canal est tenu pour brûlé.
    static let saturation: Float = 0.92
    /// Valeur en deçà de laquelle un pixel est tenu pour bouché (bruit).
    static let blackLevel: Float = 0.004

    public static func merge(_ images: [ImportedImage]) throws -> Result {
        guard images.count >= 2 else { throw Failure.notEnoughImages }
        let width = images[0].width, height = images[0].height
        guard images.allSatisfy({ $0.width == width && $0.height == height }) else { throw Failure.sizeMismatch }

        // 1. Ordre par luminosité moyenne, puis exposition de chaque photo relativement à la précédente.
        let means = images.map(meanLuminance)
        let order = images.indices.sorted { means[$0] < means[$1] }
        var relative = [Double](repeating: 1, count: images.count)
        for k in 1..<order.count {
            let darker = images[order[k - 1]], brighter = images[order[k]]
            relative[order[k]] = relative[order[k - 1]] * ratio(darker, brighter)
        }
        let middle = relative[order[order.count / 2]]
        let exposures = relative.map { $0 / middle }

        // 2. Fusion pixel par pixel, par bandes de lignes en parallèle.
        var pixels = [SIMD4<Float>](repeating: .zero, count: width * height)
        let darkest = order.first!, brightest = order.last!
        let inverse = exposures.map { Float(1 / $0) }
        let rowsPerBand = 32
        let bands = (height + rowsPerBand - 1) / rowsPerBand
        pixels.withUnsafeMutableBufferPointer { out in
            DispatchQueue.concurrentPerform(iterations: bands) { band in
                let start = band * rowsPerBand
                let end = Swift.min(height, start + rowsPerBand)
                for i in (start * width)..<(end * width) {
                    var sum = SIMD3<Float>.zero
                    var total: Float = 0
                    for (n, image) in images.enumerated() {
                        let c = image.pixels[i]
                        let w = weight(c)
                        guard w > 0 else { continue }
                        sum += SIMD3<Float>(c.x, c.y, c.z) * (w * inverse[n])
                        total += w
                    }
                    let value: SIMD3<Float>
                    if total > 0 {
                        value = sum / total
                    } else {
                        // Brûlé partout : la photo la plus sombre ; bouché partout : la plus claire.
                        let dark = images[darkest].pixels[i]
                        let pick = Swift.max(dark.x, Swift.max(dark.y, dark.z)) >= saturation ? darkest : brightest
                        let c = images[pick].pixels[i]
                        value = SIMD3<Float>(c.x, c.y, c.z) * inverse[pick]
                    }
                    out[i] = SIMD4<Float>(value.x, value.y, value.z, 1)
                }
            }
        }
        let low = exposures.min() ?? 1, high = exposures.max() ?? 1
        return Result(image: ImportedImage(width: width, height: height, pixels: pixels), exposures: exposures,
                      spanEV: log2(high / Swift.max(1e-12, low)))
    }

    /// Poids d'un pixel : nul s'il est brûlé (un canal saturé) ou bouché, maximal en milieu de plage.
    static func weight(_ c: SIMD4<Float>) -> Float {
        let high = Swift.max(c.x, Swift.max(c.y, c.z))
        guard high < saturation, high > blackLevel else { return 0 }
        // Chapeau sur l'échelle logarithmique (de 0,004 à 0,92), plat au milieu.
        let t = (log2(high) - log2(blackLevel)) / (log2(saturation) - log2(blackLevel))
        return Swift.max(0.02, Swift.min(1, 4 * t * (1 - t)))
    }

    static func meanLuminance(_ image: ImportedImage) -> Double {
        let step = Swift.max(1, image.pixels.count / 200_000)
        var sum = 0.0
        var count = 0
        var i = 0
        while i < image.pixels.count {
            let c = image.pixels[i]
            sum += Double(Photometry.luminance(SIMD3<Float>(c.x, c.y, c.z)))
            count += 1
            i += step
        }
        return count > 0 ? sum / Double(count) : 0
    }

    /// Rapport d'exposition entre deux photos (claire / sombre) : médiane des rapports sur les pixels bien exposés
    /// dans les deux. 2 par défaut (1 EV) s'il n'y a pas assez de pixels communs.
    static func ratio(_ darker: ImportedImage, _ brighter: ImportedImage) -> Double {
        let step = Swift.max(1, darker.pixels.count / 300_000)
        var ratios: [Float] = []
        ratios.reserveCapacity(darker.pixels.count / step + 1)
        var i = 0
        while i < darker.pixels.count {
            let a = darker.pixels[i], b = brighter.pixels[i]
            let la = Photometry.luminance(SIMD3<Float>(a.x, a.y, a.z))
            let lb = Photometry.luminance(SIMD3<Float>(b.x, b.y, b.z))
            let maxA = Swift.max(a.x, Swift.max(a.y, a.z)), maxB = Swift.max(b.x, Swift.max(b.y, b.z))
            if la > 0.01, maxB < saturation, maxA < saturation, lb > 0.01 { ratios.append(lb / la) }
            i += step
        }
        guard ratios.count >= 16 else { return 2 }
        ratios.sort()
        return Double(Swift.max(1, ratios[ratios.count / 2]))
    }
}
