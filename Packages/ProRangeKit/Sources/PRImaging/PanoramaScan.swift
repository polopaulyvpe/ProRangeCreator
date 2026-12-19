import Foundation
import PRCore
import simd

// Scan de l'environnement : des photos prises sur place, dans toutes les directions, assemblées en panorama 2:1.
// Chaque photo connaît son orientation et sa position (suivi ARKit), sa focale et son exposition. Ici : les photos, les
// directions à viser et l'aperçu pendant le scan ; l'assemblage final est dans PanoramaAssembler.swift et ScanAnalysis.swift.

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
        func turn(_ v: Vec3) -> Vec3 { Self.recentre(v, onLongitude: longitude) }
        return ScanPose(right: turn(right), up: turn(up), back: turn(back))
    }

    /// Même rotation pour un point ou une direction.
    public static func recentre(_ v: Vec3, onLongitude longitude: Double) -> Vec3 {
        let c = cos(longitude), s = sin(longitude)
        return [v.x * c + v.z * s, v.y, v.z * c - v.x * s]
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
    /// Position de l'appareil, en mètres, dans le repère du panorama.
    public var position: Vec3
    /// Où se trouve chaque point de la photo, si on le sait.
    public var depth: ScanDepth?

    public init(image: ImportedImage, focal: SIMD2<Double>, center: SIMD2<Double>, pose: ScanPose, exposure: Double,
                position: Vec3 = .zero, depth: ScanDepth? = nil) {
        self.image = image
        self.focal = focal
        self.center = center
        self.pose = pose
        self.exposure = exposure
        self.position = position
        self.depth = depth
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

/// Aperçu en construction : sommes pondérées de radiances, sans recalage ni coupes.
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

    private static func normalize(_ pixels: inout [SIMD4<Float>]) {
        for i in pixels.indices {
            let p = pixels[i]
            pixels[i] = p.w > 0 ? SIMD4<Float>(p.x / p.w, p.y / p.w, p.z / p.w, 1) : .zero
        }
    }
}

/// Pointeur partagé entre bandes : chacune écrit ses propres lignes.
private struct UncheckedBuffer: @unchecked Sendable {
    let base: UnsafeMutablePointer<SIMD4<Float>>
}

/// Ce que le balayage a déjà vu : la sphère est semée de points, effacés quand une photo les voit nettement.
/// Ce que le balayage a vu. Un point s'efface quand le cercle du milieu de l'écran l'a survolé à la bonne vitesse
/// (`sweep`) et qu'une photo gardée le voit bien (`add`) : l'effacement suit le geste, et 100 % veut dire que
/// l'assemblage a de quoi remplir tout le tour.
public struct ScanCoverage: Sendable {
    /// Points répartis régulièrement (spirale de Fibonacci), environ 3,4° entre voisins.
    public static let points: [Vec3] = {
        let count = 3600
        let golden = Double.pi * (3 - 5.0.squareRoot())
        return (0..<count).map { i in
            let y = 1 - 2 * (Double(i) + 0.5) / Double(count)
            let r = (1 - y * y).squareRoot()
            let a = golden * Double(i)
            return Vec3(r * sin(a), y, -r * cos(a))
        }
    }()

    /// Rayon du cercle qui efface, au milieu de l'écran (radians).
    public static let brush = 17 * Double.pi / 180

    /// Vu par une photo gardée.
    public private(set) var seen = [Bool](repeating: false, count: ScanCoverage.points.count)
    /// Survolé par le cercle du milieu de l'écran, à la bonne vitesse.
    public private(set) var swept = [Bool](repeating: false, count: ScanCoverage.points.count)
    /// Points effacés : vus et survolés.
    public private(set) var count = 0

    public init() {}

    public var fraction: Double { Double(count) / Double(Self.points.count) }

    /// Ce point est effacé.
    public func isDone(_ i: Int) -> Bool { seen[i] && swept[i] }

    /// Décalage des directions vues par un iPad placé à `offset` du centre, devant des surfaces à `distance`.
    public static func shift(offset: Vec3, distance: Double) -> Vec3 {
        distance.isFinite && distance > 0.1 ? offset / distance : .zero
    }

    /// Direction, vue de l'iPad, du point `i` (posé sur les murs à `distance` du centre).
    @inline(__always)
    public static func direction(_ i: Int, shift: Vec3) -> Vec3 {
        simd_normalize(points[i] - shift)
    }

    /// Le milieu de l'écran (direction `forward`) passe à la bonne vitesse : les points sous le cercle sont survolés.
    public mutating func sweep(forward: Vec3, offset: Vec3 = .zero, distance: Double = .infinity) {
        let shift = Self.shift(offset: offset, distance: distance)
        let limit = cos(Self.brush)
        for i in Self.points.indices where !swept[i] && simd_dot(Self.direction(i, shift: shift), forward) > limit {
            swept[i] = true
            if seen[i] { count += 1 }
        }
    }

    /// `halfWidth` et `halfHeight` : tangentes des demi-angles de la photo. Le bord de la photo ne compte pas : l'assemblage a
    /// besoin que les photos se recouvrent.
    /// `offset` : place de l'iPad par rapport au centre du scan ; `distance` : distance typique de ce qu'il voit. Les points
    /// sont des directions vues du centre, comme dans le panorama : un iPad déplacé ne voit pas les mêmes points d'un mur proche.
    public mutating func add(_ pose: ScanPose, halfWidth: Double, halfHeight: Double, offset: Vec3 = .zero,
                             distance: Double = .infinity) {
        let shift = Self.shift(offset: offset, distance: distance)
        for (i, point) in Self.points.enumerated() where !seen[i] {
            let d = point - shift
            let depth = -simd_dot(d, pose.back)
            guard depth > 0.1, abs(simd_dot(d, pose.right)) < depth * halfWidth * 0.7,
                  abs(simd_dot(d, pose.up)) < depth * halfHeight * 0.7 else { continue }
            seen[i] = true
            if swept[i] { count += 1 }
        }
    }

    /// Point encore vide le plus proche de la direction visée.
    public func nearestGap(to forward: Vec3) -> Vec3? {
        var best: (dot: Double, point: Vec3)?
        for (i, d) in Self.points.enumerated() where !isDone(i) {
            let dot = simd_dot(d, forward)
            if dot > (best?.dot ?? -2) { best = (dot, d) }
        }
        return best?.point
    }
}

/// Directions régulières couvrant tout le tour : cinq couronnes et les deux pôles (essais de l'assemblage).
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
