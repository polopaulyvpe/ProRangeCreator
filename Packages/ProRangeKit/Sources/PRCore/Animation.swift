import Foundation
import simd

// MARK: - Timeline

/// Ligne de temps d'un projet : cadence, durée, plage de lecture. Image 0 = début.
public struct Timeline: Codable, Equatable, Sendable {
    public static let frameRates = [12, 24, 25, 30, 60]

    public var fps: Int
    public var frameCount: Int
    public var loop: Bool
    /// Plage lue et exportée (bornes comprises).
    public var rangeStart: Int
    public var rangeEnd: Int
    /// Exposition animée des vidéos (EV ajoutés à celle de l'export), absente des projets anciens.
    public var exposure: Track<Double>?
    /// Trajet de caméra de la vidéo plate (azimut, hauteur, champ), absent des projets anciens.
    public var camera: Track<CameraKey>?

    public init(fps: Int = 24, frameCount: Int = 48, loop: Bool = true) {
        self.fps = max(1, fps)
        self.frameCount = max(1, frameCount)
        self.loop = loop
        rangeStart = 0
        rangeEnd = max(0, frameCount - 1)
    }

    /// Plage valide (dans la durée, début ≤ fin).
    public var range: ClosedRange<Int> {
        let last = frameCount - 1
        let start = min(max(0, rangeStart), last)
        return start...min(max(start, rangeEnd), last)
    }

    /// Temps en secondes d'une image.
    public func seconds(_ frame: Int) -> Double { Double(frame) / Double(fps) }

    /// Image suivante dans la plage (bouclée ou arrêtée à la fin).
    public func next(after frame: Int) -> Int {
        let r = range
        if frame >= r.upperBound { return loop ? r.lowerBound : r.upperBound }
        return max(r.lowerBound, frame + 1)
    }

    /// Image à afficher après `elapsed` secondes de lecture commencée à `start` (images sautées si le rendu prend du retard).
    public func frame(startingAt start: Int, elapsed: Double) -> Int {
        let r = range
        let length = r.count
        let advanced = Int((elapsed * Double(fps)).rounded(.down))
        let offset = max(0, start - r.lowerBound) + advanced
        if loop { return r.lowerBound + offset % length }
        return min(r.upperBound, r.lowerBound + offset)
    }

    /// « 00:01:12 » (secondes:images) pour l'affichage.
    public func timecode(_ frame: Int) -> String {
        let seconds = frame / fps, rest = frame % fps
        return String(format: "%02d:%02d:%02d", seconds / 60, seconds % 60, rest)
    }
}

// MARK: - Interpolation

/// Courbe d'une clé vers la suivante.
public enum Easing: String, Codable, CaseIterable, Sendable {
    /// La valeur tient jusqu'à la clé suivante.
    case constant
    case linear
    /// Lent au départ et à l'arrivée (Bézier cubique symétrique, comme « ease in/out »).
    case easeInOut
    case easeIn
    case easeOut

    public var label: String {
        switch self {
        case .constant: tr("Constante")
        case .linear: tr("Linéaire")
        case .easeInOut: tr("Douce")
        case .easeIn: tr("Accélère")
        case .easeOut: tr("Ralentit")
        }
    }

    /// t ∈ [0, 1] → progression ∈ [0, 1], monotone, 0 → 0 et 1 → 1.
    public func apply(_ t: Double) -> Double {
        let t = min(1, max(0, t))
        switch self {
        case .constant: return 0
        case .linear: return t
        case .easeInOut: return t * t * (3 - 2 * t)
        case .easeIn: return t * t * t
        case .easeOut:
            let s = 1 - t
            return 1 - s * s * s
        }
    }
}

/// Valeur qu'une piste sait interpoler.
public protocol Interpolable: Codable, Equatable, Sendable {
    static func interpolate(_ a: Self, _ b: Self, _ t: Double) -> Self
}

extension Double: Interpolable {
    public static func interpolate(_ a: Double, _ b: Double, _ t: Double) -> Double { a + (b - a) * t }
}

extension Float: Interpolable {
    public static func interpolate(_ a: Float, _ b: Float, _ t: Double) -> Float { a + (b - a) * Float(t) }
}

extension SIMD3: Interpolable where Scalar == Double {
    public static func interpolate(_ a: SIMD3<Double>, _ b: SIMD3<Double>, _ t: Double) -> SIMD3<Double> { a + (b - a) * t }
}

/// Angle (radians) par le plus court chemin.
public func interpolateAngle(_ a: Double, _ b: Double, _ t: Double) -> Double {
    var delta = (b - a).truncatingRemainder(dividingBy: 2 * .pi)
    if delta > .pi { delta -= 2 * .pi }
    if delta < -.pi { delta += 2 * .pi }
    var value = a + delta * t
    value = (value + .pi).truncatingRemainder(dividingBy: 2 * .pi)
    if value < 0 { value += 2 * .pi }
    return value - .pi
}

extension LightSource: Interpolable {
    /// Champ par champ ; la sorte et les options (température, énergie constante, soleil du ciel) viennent de `a`
    /// jusqu'à la fin de l'intervalle. La longitude passe par le plus court chemin.
    public static func interpolate(_ a: LightSource, _ b: LightSource, _ t: Double) -> LightSource {
        guard t > 0 else { return a }
        guard t < 1 else { return b }
        var c = a
        func mix(_ x: Double, _ y: Double) -> Double { x + (y - x) * t }
        c.longitude = interpolateAngle(a.longitude, b.longitude, t)
        c.latitude = mix(a.latitude, b.latitude)
        c.size = mix(a.size, b.size)
        c.height = mix(a.height, b.height)
        c.rotation = mix(a.rotation, b.rotation)
        c.softness = mix(a.softness, b.softness)
        c.kelvin = mix(a.kelvin, b.kelvin)
        c.color = a.color + (b.color - a.color) * t
        c.ev = mix(a.ev, b.ev)
        c.turbidity = mix(a.turbidity, b.turbidity)
        c.groundAlbedo = mix(a.groundAlbedo, b.groundAlbedo)
        if let sa = a.sunEV, let sb = b.sunEV { c.sunEV = mix(sa, sb) }
        if let ia = a.innerRatio, let ib = b.innerRatio { c.innerRatio = mix(ia, ib) }
        if a.gradient != nil || b.gradient != nil { c.gradient = mix(a.gradient ?? 0, b.gradient ?? 0) }
        return c
    }
}

// MARK: - Pistes

public struct Keyframe<Value: Interpolable>: Codable, Equatable, Sendable {
    public var frame: Int
    public var value: Value
    /// Courbe vers la clé suivante.
    public var easing: Easing

    public init(frame: Int, value: Value, easing: Easing = .easeInOut) {
        self.frame = frame
        self.value = value
        self.easing = easing
    }
}

/// Clés triées par image. Sans clé, la piste n'anime rien (`value(at:)` rend nil).
public struct Track<Value: Interpolable>: Codable, Equatable, Sendable {
    public private(set) var keys: [Keyframe<Value>] = []

    public init(_ keys: [Keyframe<Value>] = []) {
        for key in keys { set(key) }
    }

    public var isEmpty: Bool { keys.isEmpty }

    /// Valeur à une image : la première clé avant le début, la dernière après la fin, interpolée entre deux.
    public func value(at frame: Double) -> Value? {
        guard let first = keys.first, let last = keys.last else { return nil }
        if frame <= Double(first.frame) { return first.value }
        if frame >= Double(last.frame) { return last.value }
        // Recherche dichotomique de l'intervalle [k, k+1].
        var low = 0, high = keys.count - 1
        while high - low > 1 {
            let mid = (low + high) / 2
            if Double(keys[mid].frame) <= frame { low = mid } else { high = mid }
        }
        let a = keys[low], b = keys[high]
        let t = (frame - Double(a.frame)) / Double(max(1, b.frame - a.frame))
        if a.easing == .constant { return a.value }
        return Value.interpolate(a.value, b.value, a.easing.apply(t))
    }

    public func value(at frame: Int) -> Value? { value(at: Double(frame)) }

    public func key(at frame: Int) -> Keyframe<Value>? { keys.first { $0.frame == frame } }

    /// Pose (ou remplace) une clé.
    public mutating func set(_ key: Keyframe<Value>) {
        if let i = keys.firstIndex(where: { $0.frame == key.frame }) {
            keys[i] = key
        } else {
            let i = keys.firstIndex { $0.frame > key.frame } ?? keys.count
            keys.insert(key, at: i)
        }
    }

    public mutating func set(_ value: Value, at frame: Int, easing: Easing? = nil) {
        let previous = key(at: frame)?.easing ?? keys.last { $0.frame < frame }?.easing ?? .easeInOut
        set(Keyframe(frame: frame, value: value, easing: easing ?? previous))
    }

    public mutating func remove(at frame: Int) { keys.removeAll { $0.frame == frame } }

    public mutating func removeAll() { keys.removeAll() }

    /// Déplace une clé (remplace celle qui serait déjà à l'arrivée).
    public mutating func move(from frame: Int, to target: Int) {
        guard var key = key(at: frame), frame != target else { return }
        remove(at: frame)
        key.frame = target
        set(key)
    }

    /// Images des clés.
    public var frames: [Int] { keys.map(\.frame) }

    /// Boucle parfaite : une clé à `end` égale à la valeur de `start`, pour que la fin rejoigne le début.
    public mutating func closeLoop(start: Int, end: Int) {
        guard let value = value(at: start), end > start else { return }
        set(value, at: end)
    }
}

// MARK: - Effets procéduraux des lumières

/// Variation automatique de l'intensité d'une lumière dans le temps (s'ajoute à l'EV des clés).
public struct LightEffect: Codable, Equatable, Sendable {
    public enum Kind: String, Codable, CaseIterable, Sendable {
        case none
        /// Scintillement irrégulier (flamme, néon fatigué).
        case flicker
        /// Respiration sinusoïdale.
        case pulse
        /// Allumé / éteint.
        case blink

        public var label: String {
            switch self {
            case .none: tr("Aucun")
            case .flicker: tr("Scintillement")
            case .pulse: tr("Pulsation")
            case .blink: tr("Clignotement")
            }
        }
    }

    public var kind: Kind
    /// Amplitude en EV (clignotement : baisse quand éteint).
    public var amount: Double
    /// Fréquence en Hz.
    public var speed: Double
    public var seed: UInt64

    public init(kind: Kind = .none, amount: Double = 1, speed: Double = 2, seed: UInt64 = 1) {
        self.kind = kind
        self.amount = amount
        self.speed = speed
        self.seed = seed
    }

    /// Écart d'EV au temps `seconds` (déterministe : même résultat à l'export qu'à l'écran).
    public func evOffset(at seconds: Double) -> Double {
        let x = seconds * max(0.01, speed)
        switch kind {
        case .none:
            return 0
        case .pulse:
            return amount * 0.5 * (sin(2 * .pi * x) - 1)
        case .blink:
            return x - x.rounded(.down) < 0.5 ? 0 : -amount
        case .flicker:
            // Bruit de valeur 1D lissé (deux octaves), dans [-amount, 0].
            let n = 0.65 * Self.noise(x, seed) + 0.35 * Self.noise(x * 2.7 + 13.1, seed &+ 7)
            return -amount * n
        }
    }

    /// Bruit de valeur dans [0, 1], continu, déterministe.
    static func noise(_ x: Double, _ seed: UInt64) -> Double {
        let i = Int64(x.rounded(.down))
        let f = x - Double(i)
        let a = hash(i, seed), b = hash(i + 1, seed)
        let s = f * f * (3 - 2 * f)
        return a + (b - a) * s
    }

    static func hash(_ i: Int64, _ seed: UInt64) -> Double {
        var z = UInt64(bitPattern: i) &+ seed &* 0x9E37_79B9_7F4A_7C15
        z = (z ^ (z >> 30)) &* 0xBF58_476D_1CE4_E5B9
        z = (z ^ (z >> 27)) &* 0x94D0_49BB_1331_11EB
        z ^= z >> 31
        return Double(z >> 11) / Double(1 << 53)
    }
}

// MARK: - Position du soleil

/// Position apparente du soleil (algorithme simplifié de la NOAA, précision ~0,1° entre 1901 et 2099).
public enum SolarPosition {
    public struct Result: Equatable, Sendable {
        /// Hauteur au-dessus de l'horizon (radians, négative la nuit).
        public var elevation: Double
        /// Azimut depuis le nord, vers l'est (radians, dans [0, 2π[).
        public var azimuth: Double
    }

    /// `latitude`, `longitude` en degrés (est positif) ; `date` en temps universel.
    public static func compute(latitude: Double, longitude: Double, date: Date) -> Result {
        let julianDay: Double = date.timeIntervalSince1970 / 86400 + 2440587.5
        let t: Double = (julianDay - 2451545) / 36525
        let rad = Double.pi / 180
        let meanLongitude: Double = (280.46646 + t * (36000.76983 + t * 0.0003032)).truncatingRemainder(dividingBy: 360)
        let meanAnomaly: Double = 357.52911 + t * (35999.05029 - 0.0001537 * t)
        let eccentricity: Double = 0.016708634 - t * (0.000042037 + 0.0000001267 * t)
        let m = meanAnomaly * rad
        let c1: Double = sin(m) * (1.914602 - t * (0.004817 + 0.000014 * t))
        let c2: Double = sin(2 * m) * (0.019993 - 0.000101 * t)
        let c3: Double = sin(3 * m) * 0.000289
        let center: Double = c1 + c2 + c3
        let trueLongitude = meanLongitude + center
        let omega = 125.04 - 1934.136 * t
        let apparentLongitude: Double = trueLongitude - 0.00569 - 0.00478 * sin(omega * rad)
        let seconds: Double = 21.448 - t * (46.815 + t * (0.00059 - t * 0.001813))
        let meanObliquity = 23 + (26 + seconds / 60) / 60
        let obliquity = meanObliquity + 0.00256 * cos(omega * rad)
        let declination = asin(sin(obliquity * rad) * sin(apparentLongitude * rad))
        let y = tan(obliquity * rad / 2) * tan(obliquity * rad / 2)
        let l0 = meanLongitude * rad
        let eot1: Double = y * sin(2 * l0) - 2 * eccentricity * sin(m)
        let eot2: Double = 4 * eccentricity * y * sin(m) * cos(2 * l0)
        let eot3: Double = 0.5 * y * y * sin(4 * l0) + 1.25 * eccentricity * eccentricity * sin(2 * m)
        let equationOfTime = 4 * (eot1 + eot2 - eot3) / rad // minutes
        let dayMinutes = (date.timeIntervalSince1970.truncatingRemainder(dividingBy: 86400) + 86400)
            .truncatingRemainder(dividingBy: 86400) / 60
        var trueSolarTime = (dayMinutes + equationOfTime + 4 * longitude).truncatingRemainder(dividingBy: 1440)
        if trueSolarTime < 0 { trueSolarTime += 1440 }
        var hourAngle = trueSolarTime / 4 - 180
        if hourAngle < -180 { hourAngle += 360 }
        let phi = latitude * rad
        let h = hourAngle * rad
        let cosZenith = min(1, max(-1, sin(phi) * sin(declination) + cos(phi) * cos(declination) * cos(h)))
        let zenith = acos(cosZenith)
        // Azimut depuis le nord, sens horaire.
        let azimuthY = -sin(h) * cos(declination)
        let azimuthX = cos(phi) * sin(declination) - sin(phi) * cos(declination) * cos(h)
        var azimuth = atan2(azimuthY, azimuthX)
        if azimuth < 0 { azimuth += 2 * .pi }
        return Result(elevation: .pi / 2 - zenith, azimuth: azimuth)
    }

    /// Direction de l'app : le nord est l'avant (longitude 0, −Z), l'est à droite (+X), `northOffset` tourne le tout.
    public static func lightAngles(_ r: Result, northOffset: Double = 0) -> (longitude: Double, latitude: Double) {
        var longitude = (r.azimuth + northOffset).truncatingRemainder(dividingBy: 2 * .pi)
        if longitude > .pi { longitude -= 2 * .pi }
        if longitude < -.pi { longitude += 2 * .pi }
        return (longitude, r.elevation)
    }
}

// MARK: - Cycle jour / nuit

/// Génère les clés d'un ciel physique entre deux heures d'une journée (une clé toutes les `step` images).
public struct DayCycle: Codable, Equatable, Sendable {
    public var latitude: Double
    public var longitude: Double
    /// Jour (UTC) et heures de début et de fin en heures solaires locales approchées (longitude / 15).
    public var day: Date
    public var startHour: Double
    public var endHour: Double
    /// Rotation du nord par rapport à l'avant de l'app (radians).
    public var northOffset: Double
    /// Éclairement du soleil à midi (EV) ; il baisse près de l'horizon (masse d'air).
    public var noonSunEV: Double
    /// Luminance du zénith du ciel à midi (EV).
    public var noonSkyEV: Double

    public init(latitude: Double = 45, longitude: Double = 0, day: Date = Date(timeIntervalSince1970: 1_719_000_000),
                startHour: Double = 6, endHour: Double = 20, northOffset: Double = 0, noonSunEV: Double = 1.5,
                noonSkyEV: Double = -1.5) {
        self.latitude = latitude
        self.longitude = longitude
        self.day = day
        self.startHour = startHour
        self.endHour = endHour
        self.northOffset = northOffset
        self.noonSunEV = noonSunEV
        self.noonSkyEV = noonSkyEV
    }

    /// Instant (UTC) d'une heure solaire locale du jour choisi.
    public func date(hour: Double) -> Date {
        let midnight = (day.timeIntervalSince1970 / 86400).rounded(.down) * 86400
        return Date(timeIntervalSince1970: midnight + (hour - longitude / 15) * 3600)
    }

    /// Ciel à une heure : soleil placé, intensités réduites quand il est bas, recalé à un minimum la nuit.
    public func sky(base: LightSource, hour: Double) -> LightSource {
        let r = SolarPosition.compute(latitude: latitude, longitude: longitude, date: date(hour: hour))
        let angles = SolarPosition.lightAngles(r, northOffset: northOffset)
        var sky = base
        sky.longitude = angles.longitude
        // Le modèle de Preetham n'est valable que soleil levé : on le garde juste au-dessus de l'horizon.
        sky.latitude = max(0.01, angles.latitude)
        let elevationDegrees = r.elevation * 180 / .pi
        // Masse d'air (Kasten et Young) : le soleil s'affaiblit près de l'horizon.
        let zenithDegrees = 90 - max(-1, elevationDegrees)
        let zenithRadians: Double = zenithDegrees * Double.pi / 180
        let kasten: Double = 0.50572 * pow(Swift.max(0.01, 96.07995 - zenithDegrees), -1.6364)
        let airMass: Double = 1 / (cos(zenithRadians) + kasten)
        let transmitted: Double = pow(0.7, pow(Swift.max(1, airMass), 0.678)) / 0.7
        let sunAttenuation: Double = log2(Swift.max(0.02, transmitted))
        // Nuit : le ciel tombe d'environ 10 EV en dix degrés sous l'horizon.
        let night: Double = Swift.max(0, Swift.min(1, -elevationDegrees / 10))
        let lowSun: Double = elevationDegrees < 10 ? (10 - Swift.max(0, elevationDegrees)) * 0.25 : 0
        sky.ev = noonSkyEV - 10 * night - lowSun
        sky.sunEV = elevationDegrees > -0.5 ? noonSunEV + sunAttenuation : nil
        // Soleil bas : plus chaud.
        sky.kelvin = 2000 + 3500 * min(1, max(0, elevationDegrees / 30))
        sky.usesKelvin = true
        return sky
    }

    /// Clés d'un ciel sur `frames` (bornes comprises), une toutes les `step` images.
    public func keys(base: LightSource, frames: ClosedRange<Int>, step: Int = 4) -> [Keyframe<LightSource>] {
        let length = max(1, frames.count - 1)
        var result: [Keyframe<LightSource>] = []
        var frame = frames.lowerBound
        while true {
            let t = Double(frame - frames.lowerBound) / Double(length)
            let hour = startHour + (endHour - startHour) * t
            result.append(Keyframe(frame: frame, value: sky(base: base, hour: hour), easing: .linear))
            if frame == frames.upperBound { break }
            frame = min(frames.upperBound, frame + max(1, step))
        }
        return result
    }
}

// MARK: - Caméra de la vidéo plate

/// Cadrage d'une vidéo plate tirée du panorama : direction de visée et champ vertical (comme la vue de l'app), en degrés.
public struct CameraKey: Codable, Equatable, Sendable {
    public var yaw: Double
    public var pitch: Double
    public var fov: Double

    public init(yaw: Double = 0, pitch: Double = 0, fov: Double = 90) {
        self.yaw = yaw
        self.pitch = pitch
        self.fov = fov
    }

    /// Rotation caméra → monde (mêmes conventions que la vue de l'app).
    public var rotation: simd_double3x3 {
        ViewState.rotation(yaw: yaw * .pi / 180, pitch: pitch * .pi / 180, roll: 0)
    }
}

extension CameraKey: Interpolable {
    /// L'azimut passe par le plus court chemin.
    public static func interpolate(_ a: CameraKey, _ b: CameraKey, _ t: Double) -> CameraKey {
        let yaw = interpolateAngle(a.yaw * .pi / 180, b.yaw * .pi / 180, t) * 180 / .pi
        return CameraKey(yaw: yaw, pitch: a.pitch + (b.pitch - a.pitch) * t, fov: a.fov + (b.fov - a.fov) * t)
    }
}

extension Timeline {
    /// EV ajoutés à l'exposition des vidéos à l'image `frame` (0 sans clé).
    public func exposureOffset(at frame: Int) -> Double { exposure?.value(at: frame) ?? 0 }

    /// Cadrage de la vidéo plate à l'image `frame` (face avant, 90° sans clé).
    public func cameraKey(at frame: Int) -> CameraKey { camera?.value(at: frame) ?? CameraKey() }
}

/// Vue plate (perspective) tirée d'un panorama équirectangulaire : référence de l'export vidéo « trajet de caméra ».
public enum CameraProjection {
    /// Image `width` × `height` (RGBA, lignes de haut en bas) vue par `camera` dans le panorama `source`
    /// (`sourceWidth` × `sourceWidth / 2`), bilinéaire, couture comprise.
    public static func render(_ source: [SIMD4<Float>], sourceWidth: Int, camera: CameraKey,
                              width: Int, height: Int) -> [SIMD4<Float>] {
        let sourceHeight = sourceWidth / 2
        precondition(source.count == sourceWidth * sourceHeight)
        var out = [SIMD4<Float>](repeating: .zero, count: width * height)
        let rotation = camera.rotation
        let halfHeight: Double = tan(Swift.min(170, Swift.max(1, camera.fov)) * .pi / 360)
        let halfWidth: Double = halfHeight * Double(width) / Double(height)
        func texel(_ x: Int, _ y: Int) -> SIMD4<Float> {
            let xx = ((x % sourceWidth) + sourceWidth) % sourceWidth
            let yy = Swift.min(sourceHeight - 1, Swift.max(0, y))
            return source[yy * sourceWidth + xx]
        }
        for py in 0..<height {
            let ny: Double = 1 - 2 * (Double(py) + 0.5) / Double(height)
            for px in 0..<width {
                let nx: Double = 2 * (Double(px) + 0.5) / Double(width) - 1
                let local = Vec3(nx * halfWidth, ny * halfHeight, -1)
                let d = simd_normalize(rotation * local)
                let p = Equirect.pixel(from: d, width: sourceWidth, height: sourceHeight)
                let fx: Double = p.x - 0.5, fy: Double = p.y - 0.5
                let x0 = Int(Foundation.floor(fx)), y0 = Int(Foundation.floor(fy))
                let tx = Float(fx - Double(x0)), ty = Float(fy - Double(y0))
                let top = texel(x0, y0) * (1 - tx) + texel(x0 + 1, y0) * tx
                let bottom = texel(x0, y0 + 1) * (1 - tx) + texel(x0 + 1, y0 + 1) * tx
                out[py * width + px] = top * (1 - ty) + bottom * ty
            }
        }
        return out
    }
}
