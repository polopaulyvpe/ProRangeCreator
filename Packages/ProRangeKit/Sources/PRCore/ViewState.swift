import simd

/// Les trois vues de la toile (D5).
public enum ViewMode: String, CaseIterable, Sendable {
    /// Caméra au centre de la sphère, projection rectiligne.
    case sphere
    /// Panorama équirectangulaire à plat.
    case unfolded
    /// Vue rectiligne verrouillée face à une direction, pour peindre comme sur une image plate.
    case flat

    public var label: String {
        switch self {
        case .sphere: tr("Sphère")
        case .unfolded: tr("Dépliée")
        case .flat: tr("Fenêtre")
        }
    }
}

/// Les six faces proposées en raccourci pour la fenêtre plane.
public enum CubeFace: String, CaseIterable, Sendable {
    case front, right, back, left, up, down

    public var label: String {
        switch self {
        case .front: tr("Avant")
        case .right: tr("Droite")
        case .back: tr("Arrière")
        case .left: tr("Gauche")
        case .up: tr("Haut")
        case .down: tr("Bas")
        }
    }

    public var yaw: Double {
        switch self {
        case .front, .up, .down: 0
        case .right: .pi / 2
        case .back: .pi
        case .left: -.pi / 2
        }
    }

    public var pitch: Double {
        switch self {
        case .up: .pi / 2
        case .down: -.pi / 2
        default: 0
        }
    }

    /// Face opposée (demi-tour).
    public var opposite: CubeFace {
        switch self {
        case .front: .back
        case .back: .front
        case .left: .right
        case .right: .left
        case .up: .down
        case .down: .up
        }
    }
}

/// Courbe d'affichage des valeurs linéaires (D12 : écrêtage par défaut).
public enum ToneMapping: Int, CaseIterable, Sendable {
    case clip = 0
    case agx = 1
    case aces = 2
    case filmic = 3

    public var label: String {
        switch self {
        case .clip: tr("Écrêtage")
        case .agx: tr("AgX")
        case .aces: tr("ACES")
        case .filmic: tr("Filmique")
        }
    }
}

/// Paramètres de projection résolus pour un cadre : exactement ce que reçoit le shader, en double précision.
/// `direction(ndc:)` est l'implémentation de référence CPU du calcul fait par pixel sur le GPU.
public struct ProjectionParameters: Sendable, Equatable {
    /// Caméra → monde (colonnes : droite, haut, arrière ; la caméra regarde vers -Z).
    public var rotation: simd_double3x3
    public var tanHalfFov: Double
    /// Largeur / hauteur de l'écran.
    public var aspect: Double
    /// Décalage du point principal (fenêtre plane), en unités du plan image à distance 1.
    public var shift: SIMD2<Double>
    /// uv équirectangulaire au centre de l'écran en vue dépliée.
    public var unfoldedCenter: SIMD2<Double>
    /// Hauteur visible en vue dépliée, en unités de v (1 = toute la hauteur du panorama).
    public var unfoldedSpan: Double
    /// 0 = projection rectiligne, 1 = vue dépliée ; entre les deux, morphing.
    public var morph: Double

    /// Direction vue en un point de l'écran (NDC : x vers la droite, y vers le haut, dans [-1, 1]).
    /// `nil` hors du panorama en vue dépliée.
    public func direction(ndc p: SIMD2<Double>) -> Vec3? {
        let uv = unfoldedUV(ndc: p)
        if morph >= 0.999 {
            guard uv.y >= 0, uv.y <= 1 else { return nil }
            return Equirect.direction(u: uv.x, v: uv.y)
        }
        let rect = rectilinearDirection(ndc: p)
        if morph <= 0 { return rect }
        let flat = Equirect.direction(u: uv.x, v: min(1, max(0, uv.y)))
        return simd_normalize(rect * (1 - morph) + flat * morph)
    }

    public func rectilinearDirection(ndc p: SIMD2<Double>) -> Vec3 {
        let camera = simd_normalize(Vec3(p.x * aspect * tanHalfFov + shift.x, p.y * tanHalfFov + shift.y, -1))
        return simd_normalize(rotation * camera)
    }

    public func unfoldedUV(ndc p: SIMD2<Double>) -> SIMD2<Double> {
        // Le panorama est 2:1 : une unité de u couvre deux fois plus de pixels qu'une unité de v.
        [unfoldedCenter.x + p.x * aspect * unfoldedSpan / 4, unfoldedCenter.y - p.y * unfoldedSpan / 2]
    }

    /// Taille angulaire approximative d'un pixel écran au centre, pour choisir le niveau de mipmap.
    public func pixelAngle(viewportHeight: Double) -> Double {
        let rect = 2 * tanHalfFov / viewportHeight
        let unfolded = unfoldedSpan * .pi / viewportHeight
        return rect * (1 - morph) + unfolded * morph
    }
}

/// État de navigation des trois vues. Les gestes modifient cet état ; `parameters(aspect:)` le résout pour le rendu.
public struct ViewState: Sendable, Equatable {
    public static let fovRange: ClosedRange<Double> = (20 * .pi / 180)...(150 * .pi / 180)
    public static let unfoldedSpanRange: ClosedRange<Double> = 0.05...1.25
    /// Zoom maximal : environ 12 pixels de la toile sur la hauteur de l'écran (chaque pixel bien visible).
    public static let closestPixels = 12.0
    private static let maxPitch = 89.9 * .pi / 180

    public var mode: ViewMode = .sphere

    // Sphère
    /// 0 = vers -Z ; positif vers +X.
    public var yaw = 0.0
    /// Positif vers le haut.
    public var pitch = 0.0
    /// Champ de vision vertical.
    public var fov = 90 * Double.pi / 180
    /// Roulis de la vue (sphère et fenêtre plane) : la toile tourne autour du centre de l'écran, comme dans Procreate.
    public var roll = 0.0
    /// Horizon verrouillé : le geste de rotation ne fait pas rouler la caméra (désactivé par défaut).
    public var horizonLocked = false

    // Fenêtre plane
    public var face: CubeFace = .front
    public var flatFov = 90 * Double.pi / 180
    public var flatShift: SIMD2<Double> = .zero

    // Dépliée
    public var unfoldedCenter: SIMD2<Double> = [0.5, 0.5]
    public var unfoldedSpan = 1.0

    /// Avancement du morphing sphère → plan (animé par l'app lors du dépliage).
    public var morph = 0.0

    /// Largeur de la toile en pixels (360°) : fixe le zoom maximal, jusqu'au pixel près.
    public var canvasWidth = 4096

    /// Champ de vision permis : du grand angle jusqu'à `closestPixels` pixels de la toile sur la hauteur de l'écran.
    public var fovLimits: ClosedRange<Double> {
        let closest = Self.closestPixels * 2 * .pi / Double(max(canvasWidth, 64))
        return min(closest, Self.fovRange.lowerBound)...Self.fovRange.upperBound
    }

    /// Étendue permise en vue dépliée (part de la hauteur de la toile sur la hauteur de l'écran).
    public var unfoldedSpanLimits: ClosedRange<Double> {
        let closest = 2 * Self.closestPixels / Double(max(canvasWidth, 64))
        return min(closest, Self.unfoldedSpanRange.lowerBound)...Self.unfoldedSpanRange.upperBound
    }

    public init() {}

    public static func rotation(yaw: Double, pitch: Double, roll: Double) -> simd_double3x3 {
        func ry(_ a: Double) -> simd_double3x3 {
            simd_double3x3(columns: ([cos(a), 0, -sin(a)], [0, 1, 0], [sin(a), 0, cos(a)]))
        }
        func rx(_ a: Double) -> simd_double3x3 {
            simd_double3x3(columns: ([1, 0, 0], [0, cos(a), sin(a)], [0, -sin(a), cos(a)]))
        }
        func rz(_ a: Double) -> simd_double3x3 {
            simd_double3x3(columns: ([cos(a), sin(a), 0], [-sin(a), cos(a), 0], [0, 0, 1]))
        }
        return ry(-yaw) * rx(pitch) * rz(roll)
    }

    public func parameters(aspect: Double) -> ProjectionParameters {
        let flat = mode == .flat
        return ProjectionParameters(
            rotation: flat ? Self.rotation(yaw: face.yaw, pitch: face.pitch, roll: roll) : Self.rotation(yaw: yaw, pitch: pitch, roll: roll),
            tanHalfFov: tan((flat ? flatFov : fov) / 2),
            aspect: aspect,
            shift: flat ? flatShift : .zero,
            unfoldedCenter: unfoldedCenter,
            unfoldedSpan: unfoldedSpan,
            morph: flat ? 0 : morph)
    }

    public func direction(atNDC p: SIMD2<Double>, aspect: Double) -> Vec3? {
        parameters(aspect: aspect).direction(ndc: p)
    }

    // MARK: - Gestes

    /// Glisser à deux doigts : le contenu suit les doigts. `delta` en NDC.
    public mutating func pan(byNDC delta: SIMD2<Double>, aspect: Double) {
        switch mode {
        case .sphere:
            // Glissé dans le plan image, ramené dans le repère sans roulis : le contenu suit les doigts même vue tournée.
            let t = tan(fov / 2)
            let u = SIMD2<Double>(delta.x * aspect * t, delta.y * t)
            let c = cos(roll), s = sin(roll)
            yaw -= atan(u.x * c - u.y * s)
            pitch = min(Self.maxPitch, max(-Self.maxPitch, pitch - atan(u.x * s + u.y * c)))
        case .unfolded:
            unfoldedCenter.x -= delta.x * aspect * unfoldedSpan / 4
            unfoldedCenter.x -= floor(unfoldedCenter.x)
            unfoldedCenter.y = min(1, max(0, unfoldedCenter.y + delta.y * unfoldedSpan / 2))
        case .flat:
            let t = tan(flatFov / 2)
            flatShift -= [delta.x * aspect * t, delta.y * t]
        }
    }

    /// Pincer : `scale` > 1 rapproche.
    public mutating func zoom(by scale: Double) {
        guard scale > 0 else { return }
        switch mode {
        case .sphere: fov = Self.clamp(fov / scale, fovLimits)
        case .unfolded: unfoldedSpan = Self.clamp(unfoldedSpan / scale, unfoldedSpanLimits)
        case .flat: flatFov = Self.clamp(flatFov / scale, fovLimits)
        }
    }

    /// Tourner à deux doigts : roulis en vue sphère et en fenêtre plane, sauf si l'horizon est verrouillé.
    public mutating func rotate(by angle: Double) {
        guard mode != .unfolded, !horizonLocked else { return }
        roll += angle
    }

    /// Angle droit le plus proche (0°, 90°, 180°, 270°) si le roulis en est à moins de `tolerance` : l'aimant au relâcher.
    /// Le résultat reste du même tour que `roll`, pour que l'animation prenne le chemin le plus court.
    public static func snappedRoll(_ roll: Double, tolerance: Double = 7 * .pi / 180) -> Double? {
        let quarter = Double.pi / 2
        let target = (roll / quarter).rounded() * quarter
        return abs(roll - target) <= tolerance ? target : nil
    }

    /// Prépare le dépliage : la vue à plat est centrée sur la direction regardée.
    public mutating func prepareUnfold() {
        roll = 0
        unfoldedCenter = [yaw / (2 * .pi) + 0.5 - floor(yaw / (2 * .pi) + 0.5), 0.5 - pitch / .pi]
        unfoldedSpan = 1
    }

    /// Prépare le repliage : la caméra regarde le centre de la vue à plat.
    public mutating func prepareFold() {
        yaw = (unfoldedCenter.x - 0.5) * 2 * .pi
        pitch = min(Self.maxPitch, max(-Self.maxPitch, (0.5 - unfoldedCenter.y) * .pi))
        roll = 0
    }

    public mutating func showFace(_ face: CubeFace) {
        mode = .flat
        self.face = face
        flatShift = .zero
        roll = 0
    }

    // MARK: - Regards

    /// Regard de la vue sphère.
    public var sphereLook: ViewLook {
        get { ViewLook(yaw: yaw, pitch: pitch, roll: roll, fov: fov) }
        set {
            yaw = newValue.yaw
            pitch = newValue.pitch
            roll = newValue.roll
            fov = newValue.fov
        }
    }

    /// Regard équivalent à ce que montre la vue courante, quel que soit son mode.
    public var capturedLook: ViewLook {
        switch mode {
        case .sphere:
            return sphereLook
        case .unfolded:
            let centerPitch = min(Self.maxPitch, max(-Self.maxPitch, (0.5 - unfoldedCenter.y) * .pi))
            return ViewLook(yaw: (unfoldedCenter.x - 0.5) * 2 * .pi, pitch: centerPitch, roll: 0, fov: fov)
        case .flat:
            return ViewLook(yaw: face.yaw, pitch: min(Self.maxPitch, max(-Self.maxPitch, face.pitch)), roll: roll, fov: flatFov)
        }
    }

    private static func clamp(_ v: Double, _ range: ClosedRange<Double>) -> Double {
        min(range.upperBound, max(range.lowerBound, v))
    }
}
