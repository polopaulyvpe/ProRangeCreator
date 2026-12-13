import Foundation
import PRCore
import simd

// Scan de l'environnement : des photos prises sur place, dans toutes les directions, assemblées en panorama 2:1.
// La position de l'iPad est supposée fixe (seule sa rotation compte). Chaque photo connaît son orientation (suivi ARKit),
// sa focale et son exposition : la fusion se fait en radiances, les trous restent transparents.

/// Orientation d'une photo : axes de la caméra (droite de l'image, haut de l'image, arrière) dans le repère du panorama.
public struct ScanPose: Sendable, Equatable {
    public var right: Vec3
    public var up: Vec3
    /// Opposé de la direction visée.
    public var back: Vec3

    public init(right: Vec3, up: Vec3, back: Vec3) {
        self.right = right
        self.up = up
        self.back = back
    }

    /// Caméra qui vise `forward`, image droite (haut vers le zénith).
    public init(looking forward: Vec3) {
        let f = simd_normalize(forward)
        let reference: Vec3 = abs(f.y) > 0.999 ? [0, 0, f.y > 0 ? 1 : -1] : [0, 1, 0]
        let r = simd_normalize(simd_cross(f, reference))
        self.init(right: r, up: simd_cross(r, f), back: -f)
    }

    public var forward: Vec3 { -back }

    /// Tournée autour de la verticale : la longitude `longitude` devient 0 (centre du panorama).
    public func recentred(onLongitude longitude: Double) -> ScanPose {
        let c = cos(longitude), s = sin(longitude)
        func turn(_ v: Vec3) -> Vec3 { [v.x * c + v.z * s, v.y, v.z * c - v.x * s] }
        return ScanPose(right: turn(right), up: turn(up), back: turn(back))
    }

    /// Tournée du petit vecteur rotation `w` (axe × angle, radians).
    public func rotated(by w: Vec3) -> ScanPose {
        ScanPose(right: Self.rotate(right, w), up: Self.rotate(up, w), back: Self.rotate(back, w))
    }

    static func rotate(_ v: Vec3, _ w: Vec3) -> Vec3 {
        let angle = simd_length(w)
        guard angle > 1e-12 else { return v }
        let k = w / angle
        let c = cos(angle), s = sin(angle)
        let along: Vec3 = k * (simd_dot(k, v) * (1 - c))
        let across: Vec3 = simd_cross(k, v) * s
        return v * c + across + along
    }
}

/// Une photo du scan, pixels linéaires, avec sa focale (pixels) et son centre optique.
public struct ScanPhoto: Sendable {
    public var image: ImportedImage
    public var focal: SIMD2<Double>
    public var center: SIMD2<Double>
    public var pose: ScanPose
    /// Lumière reçue par le capteur (durée × sensibilité) : seuls les rapports entre photos comptent.
    public var exposure: Double

    public init(image: ImportedImage, focal: SIMD2<Double>, center: SIMD2<Double>, pose: ScanPose, exposure: Double) {
        self.image = image
        self.focal = focal
        self.center = center
        self.pose = pose
        self.exposure = exposure
    }

    /// Réduite d'un facteur entier, par moyenne de blocs.
    public func reduced(by factor: Int) -> ScanPhoto {
        guard factor > 1 else { return self }
        let w = image.width / factor, h = image.height / factor
        guard w > 0, h > 0 else { return self }
        let scale = 1 / Float(factor * factor)
        var pixels = [SIMD4<Float>](repeating: .zero, count: w * h)
        for y in 0..<h {
            for x in 0..<w {
                var sum = SIMD4<Float>.zero
                for j in 0..<factor {
                    let row = (y * factor + j) * image.width + x * factor
                    for i in 0..<factor { sum += image.pixels[row + i] }
                }
                pixels[y * w + x] = sum * scale
            }
        }
        var copy = self
        copy.image = ImportedImage(width: w, height: h, pixels: pixels)
        copy.focal = focal / Double(factor)
        copy.center = center / Double(factor)
        return copy
    }

    /// Direction visée par un point de l'image (coordonnées pixel continues).
    func direction(_ x: Double, _ y: Double) -> Vec3 {
        let a = (x - center.x) / focal.x
        let b = (center.y - y) / focal.y
        let side: Vec3 = pose.right * a + pose.up * b
        let v: Vec3 = side - pose.back
        return simd_normalize(v)
    }
}

/// Panorama en construction : sommes pondérées de radiances.
public final class PanoramaAccumulator {
    public let width: Int
    public let height: Int
    /// RVB × poids, et poids.
    private(set) var sums: [SIMD4<Float>]

    public init(width: Int) {
        self.width = width
        height = width / 2
        sums = [SIMD4<Float>](repeating: .zero, count: width * (width / 2))
    }

    /// Poids d'un pixel selon son exposition : une photo plus posée est moins bruitée ; un pixel brûlé ou bouché ne
    /// sert que si aucune autre photo ne le voit mieux.
    static func exposureWeight(_ c: SIMD4<Float>) -> Float {
        let w = HDRMerge.weight(c)
        if w > 0 { return w }
        let high = Swift.max(c.x, Swift.max(c.y, c.z))
        return high >= HDRMerge.saturation ? 1e-4 : 0.02
    }

    /// Ajoute une photo. `referenceExposure` : exposition qui vaut 1 dans le panorama ; `gain` : correction de luminosité.
    public func add(_ photo: ScanPhoto, referenceExposure: Double, gain: Double = 1) {
        let w = Double(photo.image.width), h = Double(photo.image.height)
        guard w >= 2, h >= 2, photo.exposure > 0 else { return }
        let forward = photo.pose.forward
        // Cercle qui contient la photo, pour ne visiter que les pixels utiles.
        let corners = [photo.direction(0, 0), photo.direction(w, 0), photo.direction(0, h), photo.direction(w, h)]
        let cosRadius = corners.map { simd_dot($0, forward) }.min() ?? 0
        let radius = acos(Swift.min(1, Swift.max(-1, cosRadius))) + 2 * .pi / Double(width)
        let cosLimit = cos(radius)
        let latitude = Equirect.latitude(of: forward), longitude = Equirect.longitude(of: forward)
        let relative = photo.exposure / referenceExposure
        let scale = Float(gain / relative)
        let exposureRatio = Float(relative)
        let width = self.width, height = self.height
        let first = Swift.max(0, Int((0.5 - (latitude + radius) / .pi) * Double(height)))
        let last = Swift.min(height - 1, Int((0.5 - (latitude - radius) / .pi) * Double(height)) + 1)
        guard first <= last else { return }
        let right = photo.pose.right, up = photo.pose.up, back = photo.pose.back
        let focal = photo.focal, center = photo.center, image = photo.image
        let sinLatitude = sin(latitude), cosLatitude = cos(latitude)
        let rowsPerBand = 16
        let bands = (last - first + rowsPerBand) / rowsPerBand

        sums.withUnsafeMutableBufferPointer { buffer in
            let out = UncheckedBuffer(base: buffer.baseAddress!)
            DispatchQueue.concurrentPerform(iterations: bands) { band in
                let start = first + band * rowsPerBand
                let end = Swift.min(last, start + rowsPerBand - 1)
                guard start <= end else { return }
                for y in start...end {
                    let phi = (0.5 - (Double(y) + 0.5) / Double(height)) * .pi
                    let cosPhi = cos(phi), sinPhi = sin(phi)
                    // Demi-largeur en longitude du cercle sur cette ligne.
                    var span = Double.pi
                    let product = cosPhi * cosLatitude
                    if product > 1e-9 {
                        let c = (cosLimit - sinPhi * sinLatitude) / product
                        if c >= 1 { continue }
                        if c > -1 { span = acos(c) }
                    }
                    let middle = (longitude / (2 * .pi) + 0.5) * Double(width)
                    let half = Swift.min(Double(width) / 2, span / (2 * .pi) * Double(width) + 1)
                    let x0 = Int(floor(middle - half))
                    let count = Swift.min(width, Int(ceil(2 * half)) + 1)
                    for k in 0..<count {
                        let x = ((x0 + k) % width + width) % width
                        let lambda = ((Double(x) + 0.5) / Double(width) - 0.5) * 2 * .pi
                        let d: Vec3 = [cosPhi * sin(lambda), sinPhi, -cosPhi * cos(lambda)]
                        let depth = -simd_dot(d, back)
                        guard depth > 0.05 else { continue }
                        let px = center.x + focal.x * simd_dot(d, right) / depth
                        let py = center.y - focal.y * simd_dot(d, up) / depth
                        guard px > 0.5, py > 0.5, px < w - 0.5, py < h - 0.5 else { continue }
                        // Le centre de la photo la plus proche l'emporte nettement : moins de doubles contours quand
                        // l'iPad s'est un peu déplacé entre deux photos.
                        let ex = 1 - abs(2 * px / w - 1), ey = 1 - abs(2 * py / h - 1)
                        let e = ex * ey
                        let feather = Swift.max(1e-6, Float(e * e * e * e))
                        let c = image.sample(px, py, wrap: false)
                        let weight = feather * Self.exposureWeight(c) * exposureRatio
                        out.base[y * width + x] += SIMD4<Float>(c.x * scale * weight, c.y * scale * weight,
                                                                 c.z * scale * weight, weight)
                    }
                }
            }
        }
    }

    /// Panorama fini : radiances, opaque là où une photo l'a vu, transparent ailleurs.
    public func resolved() -> ImportedImage {
        var pixels = sums
        Self.normalize(&pixels)
        return ImportedImage(width: width, height: height, pixels: pixels)
    }

    /// Comme `resolved()`, sans copie (512 Mo en 8K) : l'accumulateur est vidé.
    public func finish() -> ImportedImage {
        var pixels: [SIMD4<Float>] = []
        swap(&pixels, &sums)
        Self.normalize(&pixels)
        let image = ImportedImage(width: width, height: height, pixels: pixels)
        return image
    }

    private static func normalize(_ pixels: inout [SIMD4<Float>]) {
        for i in pixels.indices {
            let p = pixels[i]
            pixels[i] = p.w > 0 ? SIMD4<Float>(p.x / p.w, p.y / p.w, p.z / p.w, 1) : .zero
        }
    }

    /// Luminance logarithmique (base 2) ; NaN là où rien n'a encore été vu.
    func logLuminance(floor: Float) -> [Float] {
        sums.map { p in
            guard p.w > 0 else { return .nan }
            return log2(Photometry.luminance(SIMD3<Float>(p.x, p.y, p.z)) / p.w + floor)
        }
    }
}

/// Pointeur partagé entre bandes : chacune écrit ses propres lignes.
private struct UncheckedBuffer: @unchecked Sendable {
    let base: UnsafeMutablePointer<SIMD4<Float>>
}

/// Recalage d'une photo sur ce qui est déjà assemblé : petite rotation et écart de luminosité (moindres carrés).
enum ScanAlignment {
    struct Result {
        /// Rotation à appliquer à la photo (axe × angle, radians).
        var rotation: Vec3
        /// Luminosité du panorama moins celle de la photo, en EV.
        var offsetEV: Double
        /// Écart absolu moyen restant (EV).
        var error: Double
        /// Part des points de la photo déjà couverts.
        var overlap: Double
    }

    private struct Sample {
        let direction: Vec3
        let value: Float
    }

    static let luminanceFloor: Float = 0.01

    /// Plus grande correction acceptée : le suivi d'ARKit se trompe rarement de plus.
    static let maxRotation = 2.5 * Double.pi / 180

    static func align(_ photo: ScanPhoto, to map: [Float], width: Int, referenceExposure: Double,
                      from start: Vec3 = .zero) -> Result? {
        let samples = makeSamples(photo, referenceExposure: referenceExposure)
        guard samples.count >= 60 else { return nil }
        let height = width / 2
        guard var best = measure(samples, map, width, height, start), best.overlap > 0.1 else { return nil }
        let step = 2 * Double.pi / Double(width)
        var rotation = start
        var offset = best.offsetEV
        for _ in 0..<12 {
            var normal = simd_double4x4(diagonal: .zero)
            var rhs = SIMD4<Double>.zero
            var used = 0
            for s in samples {
                let d = ScanPose.rotate(s.direction, rotation)
                let value = lookup(map, width, height, d)
                guard !value.isNaN else { continue }
                var gradient = SIMD3<Double>.zero
                var valid = true
                for axis in 0..<3 {
                    var w = Vec3.zero
                    w[axis] = step
                    let plus = lookup(map, width, height, ScanPose.rotate(d, w))
                    let minus = lookup(map, width, height, ScanPose.rotate(d, -w))
                    if plus.isNaN || minus.isNaN { valid = false; break }
                    gradient[axis] = Double(plus - minus) / (2 * step)
                }
                guard valid else { continue }
                let residual = Double(value - s.value) - offset
                let weight = Swift.min(1, 0.25 / Swift.max(1e-6, abs(residual)))
                let row = SIMD4<Double>(gradient.x, gradient.y, gradient.z, -1)
                let weighted = row * weight
                normal += simd_double4x4(columns: (weighted * row.x, weighted * row.y, weighted * row.z, weighted * row.w))
                rhs -= weighted * residual
                used += 1
            }
            guard used >= 60 else { break }
            for i in 0..<4 { normal[i][i] = normal[i][i] * 1.001 + 1e-9 }
            let delta = normal.inverse * rhs
            guard delta.x.isFinite, delta.y.isFinite, delta.z.isFinite, delta.w.isFinite else { break }
            let turn = Vec3(delta.x, delta.y, delta.z)
            rotation += turn
            offset += delta.w
            guard simd_length(rotation) < maxRotation else { break }
            if let now = measure(samples, map, width, height, rotation), now.overlap > 0.1, now.error < best.error { best = now }
            if simd_length(turn) < step * 0.01 { break }
        }
        return best
    }

    private static func makeSamples(_ photo: ScanPhoto, referenceExposure: Double) -> [Sample] {
        let image = photo.image
        let stride = Swift.max(1, Int((Double(image.width * image.height) / 5000).squareRoot()))
        let scale = Float(referenceExposure / photo.exposure)
        var result: [Sample] = []
        var y = stride / 2
        while y < image.height {
            var x = stride / 2
            while x < image.width {
                let c = image.pixels[y * image.width + x]
                // Ni brûlé ni bouché : sa luminance ne dirait rien de la scène.
                if HDRMerge.weight(c) > 0 {
                    let l = Photometry.luminance(SIMD3<Float>(c.x, c.y, c.z)) * scale
                    result.append(Sample(direction: photo.direction(Double(x) + 0.5, Double(y) + 0.5),
                                         value: log2(l + luminanceFloor)))
                }
                x += stride
            }
            y += stride
        }
        return result
    }

    /// Luminosité relative (médiane) et écart restant pour une rotation donnée.
    private static func measure(_ samples: [Sample], _ map: [Float], _ width: Int, _ height: Int, _ rotation: Vec3) -> Result? {
        var differences: [Float] = []
        differences.reserveCapacity(samples.count)
        for s in samples {
            let value = lookup(map, width, height, ScanPose.rotate(s.direction, rotation))
            if !value.isNaN { differences.append(value - s.value) }
        }
        guard differences.count >= 60 else { return nil }
        differences.sort()
        let median = differences[differences.count / 2]
        var sum: Float = 0
        for d in differences { sum += Swift.min(1, abs(d - median)) }
        return Result(rotation: rotation, offsetEV: Double(median), error: Double(sum / Float(differences.count)),
                      overlap: Double(differences.count) / Double(samples.count))
    }

    /// Bilinéaire ; NaN si l'un des quatre voisins n'a pas encore été vu.
    private static func lookup(_ map: [Float], _ width: Int, _ height: Int, _ d: Vec3) -> Float {
        let uv = Equirect.uv(from: d)
        let x = uv.x * Double(width) - 0.5
        let y = Swift.min(Double(height - 1), Swift.max(0, uv.y * Double(height) - 0.5))
        let fx0 = floor(x)
        let x0 = ((Int(fx0) % width) + width) % width
        let x1 = (x0 + 1) % width
        let y0 = Int(y)
        let y1 = Swift.min(height - 1, y0 + 1)
        let fx = Float(x - fx0), fy = Float(y - Double(y0))
        let top = map[y0 * width + x0] * (1 - fx) + map[y0 * width + x1] * fx
        let bottom = map[y1 * width + x0] * (1 - fx) + map[y1 * width + x1] * fx
        return top * (1 - fy) + bottom * fy
    }
}

/// Assemble les photos l'une après l'autre : recalage sur deux petites versions du panorama, puis dépôt en pleine taille.
public final class PanoramaStitcher {
    private let full: PanoramaAccumulator
    private let coarse: PanoramaAccumulator
    private let fine: PanoramaAccumulator
    private let referenceExposure: Double
    private var lastRotation = Vec3.zero
    private var lastGain = 1.0
    private var isEmpty = true

    /// - Parameter referenceExposure: exposition qui rend le panorama tel qu'on l'a vu à l'écran (médiane des photos).
    public init(width: Int, referenceExposure: Double, alignmentWidth: Int = 2048) {
        full = PanoramaAccumulator(width: width)
        coarse = PanoramaAccumulator(width: alignmentWidth / 4)
        fine = PanoramaAccumulator(width: alignmentWidth)
        self.referenceExposure = referenceExposure
    }

    /// - Parameter sameAim: photo prise juste après la précédente, au même endroit (exposition courte pour les lumières) :
    ///   elle garde son recalage, ses pixels utiles sont trop peu nombreux pour en trouver un.
    public func add(_ source: ScanPhoto, sameAim: Bool = false) {
        var photo = source
        let small = reduced(source, for: fine)
        let tiny = reduced(source, for: coarse)
        if !sameAim {
            lastRotation = .zero
            lastGain = 1
            if !isEmpty { align(small: small, tiny: tiny) }
        }
        isEmpty = false
        photo.pose = source.pose.rotated(by: lastRotation)
        for (accumulator, version) in [(coarse, tiny), (fine, small)] {
            var moved = version
            moved.pose = photo.pose
            accumulator.add(moved, referenceExposure: referenceExposure, gain: lastGain)
        }
        full.add(reduced(photo, for: full), referenceExposure: referenceExposure, gain: lastGain)
    }

    public func finish() -> ImportedImage { full.finish() }

    private func align(small: ScanPhoto, tiny: ScanPhoto) {
        let floor = ScanAlignment.luminanceFloor
        var start = Vec3.zero
        if let rough = ScanAlignment.align(tiny, to: coarse.logLuminance(floor: floor), width: coarse.width,
                                           referenceExposure: referenceExposure) {
            start = rough.rotation
            lastGain = exp2(Swift.min(1, Swift.max(-1, rough.offsetEV)))
            lastRotation = start
        }
        if let exact = ScanAlignment.align(small, to: fine.logLuminance(floor: floor), width: fine.width,
                                           referenceExposure: referenceExposure, from: start) {
            lastRotation = exact.rotation
            lastGain = exp2(Swift.min(1, Swift.max(-1, exact.offsetEV)))
        }
    }

    /// Photo ramenée à peu près à la finesse du panorama, pour ne pas sauter de pixels (crénelage).
    private func reduced(_ photo: ScanPhoto, for target: PanoramaAccumulator) -> ScanPhoto {
        let perRadian = Double(target.width) / (2 * .pi)
        return photo.reduced(by: Swift.max(1, Int(photo.focal.x / perRadian)))
    }
}

/// Directions à viser pour couvrir tout le tour : cinq couronnes et les deux pôles.
public enum ScanTargets {
    public static let all: [Vec3] = {
        let rings: [(latitude: Double, count: Int)] = [(0, 10), (35, 9), (-35, 9), (65, 5), (-65, 5)]
        var result: [Vec3] = []
        for ring in rings {
            for i in 0..<ring.count {
                // Une couronne sur deux est décalée d'un demi-pas : les bords ne tombent pas les uns sur les autres.
                let shift = ring.latitude == 0 || abs(ring.latitude) == 65 ? 0 : 0.5
                let longitude = (Double(i) + shift) / Double(ring.count) * 2 * .pi
                result.append(Equirect.direction(latitude: ring.latitude * .pi / 180, longitude: longitude))
            }
        }
        result.append([0, 1, 0])
        result.append([0, -1, 0])
        return result
    }()
}
