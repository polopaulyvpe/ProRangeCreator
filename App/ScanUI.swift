import ARKit
import AVFoundation
import CoreImage
import CoreMedia
import ImageIO
import PRCore
import PRImaging
import PRStorage
import simd
import SwiftUI

// Scan de l'environnement : on balaye la pièce avec la caméra, comme pour la filmer ; le suivi 3D d'ARKit dit où elle regarde et
// où elle se trouve, une image est gardée tous les 15° environ, puis toutes sont assemblées en panorama
// (`PanoramaAssembler`) et posées sur un calque, prêt à être peint. Pas de LiDAR : la profondeur de chaque photo est estimée
// (`DepthEstimator`), puis mise à l'échelle par les points qu'ARKit suit dans la pièce.

// MARK: - Photos gardées

/// Photo telle qu'elle sort de la caméra. Le tampon n'est lu que par `ScanStore`, une fois.
struct ScanCapture: @unchecked Sendable {
    let buffer: CVPixelBuffer
    let focal: SIMD2<Double>
    let center: SIMD2<Double>
    let pose: ScanPose
    let exposure: Double
    /// Position de l'iPad par rapport au départ, en mètres.
    let position: Vec3
    /// Prise juste après la précédente, avec une autre exposition.
    let sameAim: Bool
    /// Points suivis par ARKit et visibles sur la photo : place (0…1) et inverse de la profondeur (1/m).
    let points: [SIMD3<Double>]
}

/// Aperçu du panorama en cours.
struct ScanPreviewImage: @unchecked Sendable {
    let image: CGImage
}

/// Photos du scan, compressées en mémoire (environ 1 Mo chacune), hors du fil principal.
actor ScanStore {
    private struct Shot {
        let data: Data
        let capture: ScanInfo
        var depth: ScanDepth?
    }

    private struct ScanInfo {
        let focal: SIMD2<Double>
        let center: SIMD2<Double>
        let width: Double
        let pose: ScanPose
        let exposure: Double
        let position: Vec3
        let sameAim: Bool
    }

    private let context = CIContext()
    private var shots: [Shot] = []
    private lazy var estimator = DepthEstimator()
    private let preview = PanoramaAccumulator(width: 512)

    /// Garde la photo et rend l'aperçu à jour ; nil si la photo n'a pas pu être lue.
    func add(_ capture: ScanCapture) -> ScanPreviewImage? {
        let source = CIImage(cvPixelBuffer: capture.buffer)
        guard let space = CGColorSpace(name: CGColorSpace.sRGB),
              let data = context.jpegRepresentation(of: source, colorSpace: space,
                                                    options: [kCGImageDestinationLossyCompressionQuality as CIImageRepresentationOption: 0.95])
        else { return nil }
        let info = ScanInfo(focal: capture.focal, center: capture.center, width: Double(CVPixelBufferGetWidth(capture.buffer)), pose: capture.pose,
                            exposure: capture.exposure, position: capture.position, sameAim: capture.sameAim)
        var shot = Shot(data: data, capture: info)
        // L'aperçu ne montre que les photos principales.
        if capture.sameAim, !shots.isEmpty {
            shots.append(shot)
            return nil
        }
        guard let photo = Self.decodeSmall(shot) else { return nil }
        if let guess = estimator?.estimate(photo) {
            shot.depth = ScanDepth(relative: guess.values, width: guess.width, height: guess.height, points: capture.points)
        }
        shots.append(shot)
        // L'aperçu se règle sur la première photo.
        let reference = shots[0].capture.exposure
        preview.add(photo.reduced(by: Swift.max(1, Int(photo.focal.x / 82))), referenceExposure: reference)
        return Self.previewImage(preview.resolved()).map { ScanPreviewImage(image: $0) }
    }

    /// Panorama final ; nil si on a quitté entre-temps ou si rien n'a été pris.
    func stitch(width: Int, progress: @escaping @Sendable (Double) -> Void) -> ImportedImage? {
        // Un groupe par repère : la photo principale, puis les autres expositions.
        var groups: [[Shot]] = []
        for shot in shots {
            if shot.capture.sameAim, !groups.isEmpty { groups[groups.count - 1].append(shot) } else { groups.append([shot]) }
        }
        let exposures = groups.map { $0[0].capture.exposure }.sorted()
        guard !exposures.isEmpty else { return nil }
        let all = groups
        return PanoramaAssembler.assemble(count: all.count, width: width, referenceExposure: exposures[exposures.count / 2],
                                          load: { i in
            guard let main = Self.decode(all[i][0]) else { return nil }
            return main.merged(with: all[i].dropFirst().compactMap { Self.decode($0) })
        }, loadSmall: { i in
            guard let main = Self.decodeSmall(all[i][0]) else { return nil }
            return main.merged(with: all[i].dropFirst().compactMap { Self.decodeSmall($0) })
        }, progress: { value in
            progress(value)
            return !Task.isCancelled
        })
    }

    private static func decode(_ shot: Shot) -> ScanPhoto? {
        guard let image = try? ImageDecoder.decode(data: shot.data) else { return nil }
        let info = shot.capture
        return ScanPhoto(image: image, focal: info.focal, center: info.center, pose: info.pose, exposure: info.exposure,
                         position: info.position, depth: shot.depth)
    }

    /// La photo en petit (640 points de large) : lue bien plus vite, assez fine pour l'analyse et l'aperçu.
    private static func decodeSmall(_ shot: Shot) -> ScanPhoto? {
        let options: [CFString: Any] = [kCGImageSourceCreateThumbnailFromImageAlways: true, kCGImageSourceThumbnailMaxPixelSize: 640]
        guard let source = CGImageSourceCreateWithData(shot.data as CFData, nil),
              let thumbnail = CGImageSourceCreateThumbnailAtIndex(source, 0, options as CFDictionary),
              let image = try? ImageDecoder.decode(thumbnail) else { return nil }
        let info = shot.capture
        let scale = Double(image.width) / info.width
        return ScanPhoto(image: image, focal: info.focal * scale, center: info.center * scale, pose: info.pose,
                         exposure: info.exposure, position: info.position, depth: shot.depth)
    }

    private static func previewImage(_ panorama: ImportedImage) -> CGImage? {
        var bytes = [UInt8](repeating: 0, count: panorama.pixels.count * 4)
        for (i, p) in panorama.pixels.enumerated() where p.w > 0 {
            bytes[i * 4] = ColorTransfer.encode8(p.x)
            bytes[i * 4 + 1] = ColorTransfer.encode8(p.y)
            bytes[i * 4 + 2] = ColorTransfer.encode8(p.z)
            bytes[i * 4 + 3] = 255
        }
        guard let provider = CGDataProvider(data: Data(bytes) as CFData), let space = CGColorSpace(name: CGColorSpace.sRGB) else { return nil }
        return CGImage(width: panorama.width, height: panorama.height, bitsPerComponent: 8, bitsPerPixel: 32,
                       bytesPerRow: panorama.width * 4, space: space,
                       bitmapInfo: CGBitmapInfo(rawValue: CGImageAlphaInfo.premultipliedLast.rawValue),
                       provider: provider, decode: nil, shouldInterpolate: true, intent: .defaultIntent)
    }
}

// MARK: - Déroulement

/// Suit la caméra, garde une image dès qu'elle montre du nouveau et tient à jour les points qui restent à balayer.
@MainActor
@Observable
final class ScanController {
    enum Stage { case asking, denied, unsupported, ready, scanning, stitching, failed }

    private(set) var stage: Stage = .asking
    /// Points de la pièce pas encore balayés, à l'écran : le cercle du milieu les efface.
    private(set) var dots: [CGPoint] = []
    /// Points balayés qu'aucune photo ne voit encore assez bien : ils s'effacent dès qu'elle est prise.
    private(set) var waiting: [CGPoint] = []
    /// Cercle qui efface, à l'écran.
    private(set) var brush: CGRect = .zero
    /// Flou montré quand le geste va trop vite pour une photo nette (0…1).
    private(set) var motionBlur = 0.0
    /// Angle (radians, 0 à droite, sens horaire) vers l'endroit vide le plus proche quand tout est vu à l'écran.
    private(set) var arrow: Double?
    private(set) var hint = ""
    private(set) var isWarning = false
    private(set) var photoCount = 0
    /// Part de la pièce déjà vue (0…1).
    private(set) var covered = 0.0
    private(set) var preview: CGImage?
    private(set) var progress = 0.0

    @ObservationIgnored private(set) lazy var view: ARSCNView = {
        let view = ARSCNView(frame: .zero)
        view.automaticallyUpdatesLighting = false
        view.rendersCameraGrain = false
        return view
    }()
    @ObservationIgnored private lazy var store = ScanStore()
    @ObservationIgnored private var coverage = ScanCoverage()
    /// Direction de chaque photo gardée.
    @ObservationIgnored private var aims: [Vec3] = []
    /// Photos confiées à `store` et pas encore rangées : la caméra n'a que quelques tampons.
    @ObservationIgnored private var pending = 0
    @ObservationIgnored private var loop: Task<Void, Never>?
    @ObservationIgnored private var stitching: Task<Void, Never>?
    /// Cap et place de départ : le premier regard devient le centre du panorama.
    @ObservationIgnored private var origin: (longitude: Double, position: Vec3)?
    @ObservationIgnored private var lastForward: Vec3?
    @ObservationIgnored private var lastTime: TimeInterval = 0
    @ObservationIgnored private var speed = 0.0
    /// Rotation en cours (axe × vitesse, rad/s) dans le repère du panorama : sert à prévoir où l'iPad regardera.
    @ObservationIgnored private var spin = Vec3.zero
    /// Exposition (durée × sensibilité) choisie en ce moment : elle suit la lumière (`meter`), et chaque photo garde la
    /// sienne pour l'assemblage.
    @ObservationIgnored private var chosen: Double?
    @ObservationIgnored private var meter = ScanMeter()
    @ObservationIgnored private var lastMeter: TimeInterval = 0
    /// Distance typique des murs (mètres), lissée : les points sont posés à cette distance du centre du scan.
    @ObservationIgnored private var distance = 2.0
    @ObservationIgnored private var ticks = 0
    @ObservationIgnored private var blurLevel = 0.0
    /// Points de la pièce déjà repérés par ARKit, dans son repère.
    @ObservationIgnored private var landmarks: [UInt64: SIMD3<Float>] = [:]
    /// Expositions encore à prendre pour la dernière photo.
    @ObservationIgnored private var brackets: [Bracket] = []

    private struct Bracket {
        /// Direction de la photo à compléter.
        let aim: Vec3
        /// Part de l'exposition gardée.
        let factor: Double
        /// Moment de la demande, et exposition que la caméra a acceptée.
        var requested: (time: TimeInterval, exposure: Double)?
    }

    /// Écart entre deux photos gardées : chacune ne sert alors que sur une bande étroite autour de son milieu.
    private static let step = 15 * Double.pi / 180
    /// Au-delà, plus rien n'est gardé : la mémoire de l'iPad n'y suffirait pas.
    private static let maxPhotos = 260
    /// Flou de bougé permis pendant la pose (radians). Jusqu'à 4 fois plus quand le geste va quitter un endroit vide :
    /// une photo un peu floue vaut mieux qu'un trou.
    private static let maxBlur = 0.15 * Double.pi / 180
    private static let hurriedBlur = 4 * maxBlur
    /// Avance de la prévision du geste (secondes).
    private static let lookahead = 0.2
    /// Vitesse sous laquelle une photo plus posée reste nette.
    private static let slowSpeed = 4 * Double.pi / 180
    /// 4 EV de moins : une fenêtre ou une lampe n'est plus brûlée. 2 EV de plus : un coin sombre n'est plus bouché.
    private static let darkFactor = 1.0 / 16
    private static let brightFactor = 4.0
    /// 8 EV de moins quand une grande zone est brûlée : une ampoule nue garde sa forme et sa force.
    private static let darkestFactor = 1.0 / 256
    /// Écart à la place de départ (mètres). En penchant l'iPad vers le sol ou le plafond, le bras le déplace de 30 à 60 cm :
    /// c'est prévu (la profondeur de chaque photo corrige le décalage). Seul un vrai déplacement dans la pièce est signalé.
    private static let driftWarning = 1.2
    private static let driftLimit = 2.0

    // MARK: Démarrage

    func prepare() async {
        guard stage == .asking else { return }
        guard ARWorldTrackingConfiguration.isSupported else {
            stage = .unsupported
            return
        }
        guard await AVCaptureDevice.requestAccess(for: .video) else {
            stage = .denied
            return
        }
        let configuration = ARWorldTrackingConfiguration()
        configuration.worldAlignment = .gravity
        configuration.planeDetection = []
        configuration.environmentTexturing = .none
        // La mise au point change légèrement le cadrage : elle reste fixe.
        configuration.isAutoFocusEnabled = false
        view.session.run(configuration)
        stage = .ready
        UIApplication.shared.isIdleTimerDisabled = true
        loop = Task { [weak self] in
            while !Task.isCancelled {
                self?.tick()
                try? await Task.sleep(for: .milliseconds(33))
            }
        }
    }

    func begin() {
        guard stage == .ready else { return }
        origin = nil
        coverage = ScanCoverage()
        aims = []
        landmarks = [:]
        meter = ScanMeter()
        distance = 2
        lockCamera()
        stage = .scanning
    }

    /// À appeler en quittant l'écran, quelle qu'en soit la raison.
    func stop() {
        loop?.cancel()
        stitching?.cancel()
        releaseCamera()
        view.session.pause()
        UIApplication.shared.isIdleTimerDisabled = false
    }

    func finish(width: Int, then deliver: @escaping @MainActor (ImportedImage) -> Void) {
        guard stage == .scanning, photoCount > 0 else { return }
        loop?.cancel()
        releaseCamera()
        view.session.pause()
        dots = []
        waiting = []
        motionBlur = 0
        arrow = nil
        progress = 0
        stage = .stitching
        let store = self.store
        stitching = Task { [weak self] in
            let image = await store.stitch(width: width) { [weak self] value in
                Task { @MainActor [weak self] in self?.progress = value }
            }
            guard !Task.isCancelled, let self else { return }
            if let image { deliver(image) } else { self.stage = .failed }
        }
    }

    // MARK: À chaque image

    private func tick() {
        guard stage == .scanning, let frame = view.session.currentFrame else { return }
        let camera = frame.camera
        guard case .normal = camera.trackingState else {
            say(Self.message(camera.trackingState), warning: true)
            if case .limited(.excessiveMotion) = camera.trackingState { showBlur(1) }
            dots = []
            waiting = []
            arrow = nil
            return
        }
        remember(frame)
        let pose = Self.pose(camera.transform)
        let place = camera.transform.columns.3
        let position = Vec3(Double(place.x), Double(place.y), Double(place.z))
        if origin == nil { origin = (Equirect.longitude(of: pose.forward), position) }
        guard let origin else { return }

        let turned = pose.recentred(onLongitude: origin.longitude)
        // Rotation en cours, mesurée entre deux images de la caméra.
        if let last = lastForward, frame.timestamp > lastTime {
            let dt = frame.timestamp - lastTime
            let angle = Sphere.angle(last, turned.forward)
            let axis = simd_cross(last, turned.forward)
            let now: Vec3 = simd_length(axis) > 1e-9 ? simd_normalize(axis) * (angle / dt) : .zero
            spin = spin * 0.6 + now * 0.4
            speed = simd_length(spin)
        }
        if frame.timestamp > lastTime {
            lastForward = turned.forward
            lastTime = frame.timestamp
        }

        let place3 = ScanPose.recentre(position - origin.position, onLongitude: origin.longitude)
        ticks += 1
        if ticks % 10 == 1 { distance = exp(0.7 * log(distance) + 0.3 * log(typicalDistance(frame))) }
        let drift = simd_distance(position, origin.position)
        // Flou de cette image : vitesse × durée de pose. Au-delà de ce qu'une photo nette permet, l'écran se brouille.
        let blur = speed * camera.exposureDuration
        showBlur(Swift.min(1, Swift.max(0, (blur / Self.maxBlur - 1) / 3)))
        // À la bonne vitesse, le cercle du milieu de l'écran efface les points qu'il survole.
        if blur <= Self.maxBlur, drift < Self.driftWarning {
            coverage.sweep(forward: turned.forward, offset: place3, distance: distance)
            covered = coverage.fraction
        }
        updateGuides(frame: frame, pose: turned, origin: origin, offset: place3)
        let reading = brackets.isEmpty ? Self.read(frame.capturedImage) : nil
        if let reading { adjustExposure(frame, reading) } else { advanceBrackets(frame: frame, pose: turned, position: place3) }

        guard drift < Self.driftLimit else {
            say(returnHint(frame, to: origin.position), warning: true)
            return
        }
        if blur > 2 * Self.hurriedBlur {
            say(tr("Plus doucement"), warning: true)
            return
        }
        if motionBlur > 0.25 {
            say(tr("Plus doucement"), warning: true)
        } else if drift > Self.driftWarning {
            say(returnHint(frame, to: origin.position), warning: false)
        } else if covered > 0.985 {
            say(tr("Tout est pris : touche Terminer"), warning: false)
        } else {
            say(arrow == nil ? tr("Passe le cercle sur les points, sans te presser") : tr("Suis la flèche"), warning: false)
        }
        guard brackets.isEmpty, pending < 5, aims.count < Self.maxPhotos, isNew(turned.forward) else { return }
        // Le geste est prévu : tant qu'il reste du vide devant, on attend une image nette (le geste ralentit en changeant
        // de sens) ; s'il va repartir vers ce qui est déjà pris, on garde celle-ci.
        if blur > Self.maxBlur {
            guard blur <= Self.hurriedBlur, !isNew(predicted(turned.forward)) else { return }
        }
        // L'exposition gardée doit être revenue après une photo plus sombre.
        guard chosen.map({ matches(frame, $0) }) ?? true else { return }
        take(frame: frame, pose: turned, position: place3, reading: reading)
    }

    /// Lissé dans le temps ; l'écran n'est redessiné que pour un vrai changement.
    private func showBlur(_ value: Double) {
        blurLevel = blurLevel * 0.5 + value * 0.5
        if blurLevel < 0.02 { blurLevel = 0 }
        if abs(blurLevel - motionBlur) > 0.04 || (blurLevel == 0 && motionBlur != 0) { motionBlur = blurLevel }
    }

    /// Exposition automatique : suit la lumière de ce que filme l'iPad, une fois l'exposition précédente reçue par la caméra.
    private func adjustExposure(_ frame: ARFrame, _ reading: ScanMeter.Reading) {
        guard let current = chosen, frame.timestamp - lastMeter > 0.15, matches(frame, current) else { return }
        guard let wanted = meter.next(exposure: Self.exposure(of: frame), reading: reading) else { return }
        lastMeter = frame.timestamp
        if let accepted = setExposure(wanted) { chosen = accepted }
    }

    private func say(_ text: String, warning: Bool) {
        if hint != text { hint = text }
        if isWarning != warning { isWarning = warning }
    }

    /// Direction où l'iPad regardera dans `lookahead` secondes si le geste continue (rotation de Rodrigues).
    private func predicted(_ forward: Vec3) -> Vec3 {
        guard speed > 1e-6 else { return forward }
        let axis = spin / speed, angle = speed * Self.lookahead
        let turned: Vec3 = forward * cos(angle) + simd_cross(axis, forward) * sin(angle) + axis * (simd_dot(axis, forward) * (1 - cos(angle)))
        return simd_normalize(turned)
    }

    /// Cette direction est assez loin de toutes les photos déjà gardées.
    private func isNew(_ forward: Vec3) -> Bool {
        let limit = cos(Self.step)
        return !aims.contains { simd_dot($0, forward) > limit }
    }

    // MARK: Photos

    private func take(frame: ARFrame, pose: ScanPose, position: Vec3, reading: ScanMeter.Reading?) {
        keep(frame, pose: pose, position: position, sameAim: false)
        aims.append(pose.forward)
        photoCount = aims.count
        let k = frame.camera.intrinsics
        let size = frame.camera.imageResolution
        coverage.add(pose, halfWidth: Double(size.width) / 2 / Double(k.columns.0.x), halfHeight: Double(size.height) / 2 / Double(k.columns.1.y),
                     offset: position, distance: typicalDistance(frame))
        covered = coverage.fraction
        guard chosen != nil, let reading else { return }
        // D'autres expositions seulement là où la photo en a besoin.
        if reading.burnt > 0.002 { brackets.append(Bracket(aim: pose.forward, factor: Self.darkFactor)) }
        if reading.burnt > 0.01 { brackets.append(Bracket(aim: pose.forward, factor: Self.darkestFactor)) }
        if reading.blocked > 0.08, speed < Self.slowSpeed { brackets.append(Bracket(aim: pose.forward, factor: Self.brightFactor)) }
    }

    /// Demande l'exposition suivante, puis attend la première image qui l'a vraiment reçue.
    private func advanceBrackets(frame: ARFrame, pose: ScanPose, position: Vec3) {
        guard let chosen, let current = brackets.first else { return }
        guard let requested = current.requested else {
            let accepted = setExposure(chosen * current.factor) ?? chosen
            // La caméra ne peut pas aller plus loin que l'exposition gardée : photo inutile.
            if abs(log2(accepted / chosen)) < 0.7 { dropBracket() } else { brackets[0].requested = (frame.timestamp, accepted) }
            return
        }
        let elapsed = frame.timestamp - requested.time
        let arrived = elapsed > 0.1 && matches(frame, requested.exposure)
        guard arrived || elapsed > 0.6 else { return }
        // Le balayage continue pendant ce temps : la photo est projetée d'après sa propre orientation.
        if arrived, pending < 5, Sphere.angle(pose.forward, current.aim) < 1.3 * Self.step {
            keep(frame, pose: pose, position: position, sameAim: true)
        }
        dropBracket()
    }

    private func dropBracket() {
        brackets.removeFirst()
        if brackets.isEmpty, let chosen { setExposure(chosen) }
    }

    /// Lumière de l'image : plan de luminance, un point sur 16 dans chaque sens.
    private static func read(_ buffer: CVPixelBuffer) -> ScanMeter.Reading {
        CVPixelBufferLockBaseAddress(buffer, .readOnly)
        defer { CVPixelBufferUnlockBaseAddress(buffer, .readOnly) }
        guard let base = CVPixelBufferGetBaseAddressOfPlane(buffer, 0) else { return ScanMeter.read([UInt8]()) }
        let width = CVPixelBufferGetWidthOfPlane(buffer, 0), height = CVPixelBufferGetHeightOfPlane(buffer, 0)
        let rowBytes = CVPixelBufferGetBytesPerRowOfPlane(buffer, 0)
        let bytes = base.assumingMemoryBound(to: UInt8.self)
        var samples: [UInt8] = []
        samples.reserveCapacity((width / 16 + 1) * (height / 16 + 1))
        for y in stride(from: 8, to: height, by: 16) {
            for x in stride(from: 8, to: width, by: 16) { samples.append(bytes[y * rowBytes + x]) }
        }
        return ScanMeter.read(samples)
    }

    private func keep(_ frame: ARFrame, pose: ScanPose, position: Vec3, sameAim: Bool) {
        let k = frame.camera.intrinsics
        let capture = ScanCapture(buffer: frame.capturedImage,
                                  focal: [Double(k.columns.0.x), Double(k.columns.1.y)],
                                  center: [Double(k.columns.2.x), Double(k.columns.2.y)],
                                  pose: pose, exposure: Swift.max(1e-7, Self.exposure(of: frame)), position: position, sameAim: sameAim,
                                  points: sameAim ? [] : visibleLandmarks(frame))
        let store = self.store
        pending += 1
        Task { [weak self] in
            let made = await store.add(capture)
            guard let self else { return }
            self.pending -= 1
            if let made { self.preview = made.image }
        }
    }

    // MARK: Points de la pièce

    /// Distance typique de ce que voit la photo (médiane des points suivis par ARKit), bornée ; 2 m sans points.
    private func typicalDistance(_ frame: ARFrame) -> Double {
        let distances = visibleLandmarks(frame).map { 1 / $0.z }.sorted()
        guard distances.count >= 8 else { return 2 }
        return Swift.min(6, Swift.max(0.6, distances[distances.count / 2]))
    }

    private static let maxLandmarks = 40_000

    private func remember(_ frame: ARFrame) {
        guard let cloud = frame.rawFeaturePoints, landmarks.count < Self.maxLandmarks else { return }
        for (id, point) in zip(cloud.identifiers, cloud.points) { landmarks[id] = point }
    }

    /// Points visibles sur l'image : d'abord ceux qu'ARKit y suit en ce moment, complétés par ceux déjà repérés. Un point caché
    /// par un objet se trahit par sa profondeur : le calage l'ignore.
    private func visibleLandmarks(_ frame: ARFrame) -> [SIMD3<Double>] {
        let toCamera = frame.camera.transform.inverse
        let k = frame.camera.intrinsics, size = frame.camera.imageResolution
        func place(_ p: SIMD3<Float>) -> SIMD3<Double>? {
            let c = toCamera * SIMD4<Float>(p.x, p.y, p.z, 1)
            let depth = -c.z
            guard depth > 0.12, depth < 30 else { return nil }
            let u = Double(k.columns.0.x * c.x / depth + k.columns.2.x) / Double(size.width)
            let v = Double(k.columns.2.y - k.columns.1.y * c.y / depth) / Double(size.height)
            guard u > 0.01, u < 0.99, v > 0.01, v < 0.99 else { return nil }
            return [u, v, 1 / Double(depth)]
        }
        var result = (frame.rawFeaturePoints?.points ?? []).compactMap(place)
        let wanted = 300
        if result.count < wanted { result += landmarks.values.lazy.compactMap(place).prefix(wanted - result.count) }
        return result
    }

    // MARK: Caméra

    /// Durée × sensibilité : celle de l'image elle-même quand elle est connue, sinon celle de la caméra à cet instant.
    private static func exposure(of frame: ARFrame) -> Double {
        let recorded = (frame.exifData[kCGImagePropertyExifISOSpeedRatings as String] as? [NSNumber])?.first?.doubleValue
        return frame.camera.exposureDuration * (recorded ?? Double(device?.iso ?? 100))
    }

    private func matches(_ frame: ARFrame, _ expected: Double) -> Bool {
        abs(log2(Swift.max(1e-9, Self.exposure(of: frame)) / Swift.max(1e-9, expected))) < 0.4
    }

    /// Couleurs et courbe de contraste sont figées sur le premier regard ; l'exposition part de celle de la caméra, puis
    /// suit la lumière (`adjustExposure`).
    private func lockCamera() {
        guard let device = Self.device, (try? device.lockForConfiguration()) != nil else { return }
        // Sans cela, iPadOS éclaircit ou assombrit chaque zone de l'image à sa façon.
        if device.activeFormat.isGlobalToneMappingSupported { device.isGlobalToneMappingEnabled = true }
        if device.isWhiteBalanceModeSupported(.locked) { device.whiteBalanceMode = .locked }
        device.unlockForConfiguration()
        guard device.isExposureModeSupported(.custom) else { return }
        chosen = setExposure(device.exposureDuration.seconds * Double(device.iso))
    }

    /// Répartit l'exposition entre durée et sensibilité : pose très courte (1/250 s) si la lumière le permet, puis 1/120 s
    /// tant que le grain reste discret, contre le flou d'un geste rapide.
    /// Rend l'exposition vraiment demandée, bornée par la caméra.
    @discardableResult
    private func setExposure(_ value: Double) -> Double? {
        guard let device = Self.device, value > 0, (try? device.lockForConfiguration()) != nil else { return nil }
        let format = device.activeFormat
        let lowISO = Double(format.minISO), highISO = Double(format.maxISO)
        let discreet = Swift.min(highISO, 900)
        var duration = Swift.min(1.0 / 250, value / lowISO)
        if value / duration > Swift.min(discreet, 500) { duration = Swift.min(1.0 / 120, value / Swift.min(discreet, 500)) }
        if value / duration > discreet { duration = Swift.min(1.0 / 60, value / discreet) }
        if value / duration > highISO { duration = Swift.min(1.0 / 30, value / highISO) }
        let iso = value / duration
        // Hors des bornes de la caméra, l'app planterait.
        var time = CMTime(seconds: duration, preferredTimescale: 1_000_000_000)
        time = CMTimeMaximum(CMTimeMinimum(time, format.maxExposureDuration), format.minExposureDuration)
        let sensitivity = Swift.min(format.maxISO, Swift.max(format.minISO, Float(iso)))
        device.setExposureModeCustom(duration: time, iso: sensitivity, completionHandler: nil)
        device.unlockForConfiguration()
        return time.seconds * Double(sensitivity)
    }

    private func releaseCamera() {
        brackets = []
        guard chosen != nil else { return }
        chosen = nil
        guard let device = Self.device, (try? device.lockForConfiguration()) != nil else { return }
        if device.isExposureModeSupported(.continuousAutoExposure) { device.exposureMode = .continuousAutoExposure }
        if device.isWhiteBalanceModeSupported(.continuousAutoWhiteBalance) { device.whiteBalanceMode = .continuousAutoWhiteBalance }
        device.unlockForConfiguration()
    }

    /// Dans quel sens ramener l'iPad vers sa place de départ, vu de l'écran.
    private func returnHint(_ frame: ARFrame, to start: Vec3) -> String {
        let point = SIMD4<Float>(Float(start.x), Float(start.y), Float(start.z), 1)
        let seen = frame.camera.viewMatrix(for: orientation) * point
        let x = abs(seen.x), y = abs(seen.y), z = abs(seen.z)
        if x >= y, x >= z { return seen.x > 0 ? tr("Décale l'iPad vers la droite") : tr("Décale l'iPad vers la gauche") }
        if y >= z { return seen.y > 0 ? tr("Monte un peu l'iPad") : tr("Descends un peu l'iPad") }
        return seen.z < 0 ? tr("Avance un peu l'iPad") : tr("Recule un peu l'iPad")
    }

    private var orientation: UIInterfaceOrientation { view.window?.windowScene?.interfaceOrientation ?? .landscapeRight }

    private static var device: AVCaptureDevice? { ARWorldTrackingConfiguration.configurableCaptureDeviceForPrimaryCamera }

    // MARK: Guides

    /// `offset` : place de l'iPad par rapport au départ, dans le repère du panorama.
    private func updateGuides(frame: ARFrame, pose: ScanPose, origin: (longitude: Double, position: Vec3), offset: Vec3) {
        let size = view.bounds.size
        guard size.width > 1, size.height > 1 else { return }
        let orientation = self.orientation
        let camera = frame.camera
        let place = camera.transform.columns.3
        let eye = SIMD3<Float>(place.x, place.y, place.z)
        let start = SIMD3<Float>(Float(origin.position.x), Float(origin.position.y), Float(origin.position.z))
        let c = cos(origin.longitude), s = sin(origin.longitude)
        // Du repère du panorama à celui d'ARKit.
        func world(_ d: Vec3) -> SIMD3<Float> { SIMD3<Float>(Float(d.x * c - d.z * s), Float(d.y), Float(d.z * c + d.x * s)) }
        func ahead(_ d: Vec3) -> CGPoint { camera.projectPoint(eye + world(d) * 3, orientation: orientation, viewportSize: size) }
        // Les points sont posés sur les murs, autour du centre du scan : ils restent en place quand l'iPad se déplace,
        // comme ce qu'ils représentent dans le panorama.
        let reach = Float(distance)
        let shift = ScanCoverage.shift(offset: offset, distance: distance)
        let frameRect = CGRect(origin: .zero, size: size)
        var open: [CGPoint] = [], passed: [CGPoint] = []
        for i in ScanCoverage.points.indices where !coverage.isDone(i) {
            guard simd_dot(ScanCoverage.direction(i, shift: shift), pose.forward) > 0.6 else { continue }
            let point = camera.projectPoint(start + world(ScanCoverage.points[i]) * reach, orientation: orientation, viewportSize: size)
            guard frameRect.contains(point) else { continue }
            if coverage.swept[i] { passed.append(point) } else { open.append(point) }
        }
        dots = open
        waiting = passed
        // Le cercle qui efface : ce que l'écran montre à `brush` de son milieu.
        let middle = ahead(pose.forward)
        let rim = ahead(pose.forward * cos(ScanCoverage.brush) + pose.up * sin(ScanCoverage.brush))
        let dx: CGFloat = rim.x - middle.x
        let dy: CGFloat = rim.y - middle.y
        let radius: CGFloat = (dx * dx + dy * dy).squareRoot()
        let circle = CGRect(x: middle.x - radius, y: middle.y - radius, width: 2 * radius, height: 2 * radius)
        let moved: CGFloat = abs(circle.minX - brush.minX) + abs(circle.minY - brush.minY)
        let grown: CGFloat = abs(circle.width - brush.width)
        if moved + grown > 3 { brush = circle }
        guard open.isEmpty, passed.isEmpty, let gap = coverage.nearestGap(to: pose.forward) else {
            arrow = nil
            return
        }
        // Tout est vu à l'écran : un petit pas vers l'endroit vide donne l'angle de la flèche.
        let aside: Vec3 = gap - pose.forward * simd_dot(gap, pose.forward)
        guard simd_length(aside) > 1e-6 else { return }
        let hinted = ahead(simd_normalize(pose.forward + simd_normalize(aside) * 0.1))
        arrow = atan2(Double(hinted.y - middle.y), Double(hinted.x - middle.x))
    }

    private static func pose(_ m: simd_float4x4) -> ScanPose {
        func axis(_ v: SIMD4<Float>) -> Vec3 { Vec3(Double(v.x), Double(v.y), Double(v.z)) }
        return ScanPose(right: axis(m.columns.0), up: axis(m.columns.1), back: axis(m.columns.2))
    }

    private static func message(_ state: ARCamera.TrackingState) -> String {
        switch state {
        case .limited(.excessiveMotion): tr("Plus doucement")
        case .limited(.insufficientFeatures): tr("Trop sombre ou trop uni : vise un endroit avec plus de détails")
        case .limited(.relocalizing): tr("Reviens là où tu étais")
        default: tr("Bouge un peu l'iPad pour qu'il se repère…")
        }
    }
}

// MARK: - Écran

/// Vue de la caméra.
private struct ScanCameraView: UIViewRepresentable {
    let view: ARSCNView

    func makeUIView(context: Context) -> ARSCNView { view }
    func updateUIView(_ uiView: ARSCNView, context: Context) {}
}

struct ScanScreen: View {
    @Bindable var session: CanvasSession
    @State private var scan = ScanController()
    @State private var confirmQuit = false
    @Environment(\.openURL) private var openURL

    var body: some View {
        ZStack {
            Color.black.ignoresSafeArea()
            switch scan.stage {
            case .asking:
                ProgressView()
            case .denied:
                notice("L'app n'a pas le droit d'utiliser la caméra. Autorise-la dans Réglages, puis recommence.", symbol: "camera") {
                    if let url = URL(string: UIApplication.openSettingsURLString) { openURL(url) }
                }
            case .unsupported:
                notice("Cet iPad ne sait pas suivre sa position dans la pièce : le scan n'y est pas possible.", symbol: "xmark.circle")
            case .failed:
                notice("Le panorama n'a pas pu être assemblé. Recommence le scan.", symbol: "exclamationmark.triangle")
            case .ready, .scanning:
                ScanCameraView(view: scan.view).ignoresSafeArea()
                if scan.stage == .scanning {
                    // Trop vite : l'image se brouille, comme la photo le serait.
                    Rectangle().fill(.ultraThinMaterial)
                        .opacity(scan.motionBlur)
                        .animation(.linear(duration: 0.12), value: scan.motionBlur)
                        .ignoresSafeArea()
                        .allowsHitTesting(false)
                    guides.ignoresSafeArea().allowsHitTesting(false)
                    status
                } else {
                    introduction
                }
            case .stitching:
                stitching
            }
            if scan.stage != .stitching { quitButton }
        }
        .foregroundStyle(.white)
        .environment(\.colorScheme, .dark)
        .statusBarHidden()
        .persistentSystemOverlays(.hidden)
        .task { await scan.prepare() }
        .onDisappear { scan.stop() }
        .confirmationDialog("Quitter le scan ? Les photos prises seront perdues.", isPresented: $confirmQuit, titleVisibility: .visible) {
            Button("Quitter", role: .destructive) { session.showScan = false }
        }
    }

    private var quitButton: some View {
        Button {
            if scan.photoCount > 0 { confirmQuit = true } else { session.showScan = false }
        } label: {
            Label("Annuler", systemImage: "xmark")
                .font(.system(size: 15, weight: .medium))
                .padding(.horizontal, 14)
                .frame(height: 44)
                .background(RoundedRectangle(cornerRadius: 14).fill(DockStyle.background))
        }
        .buttonStyle(.plain)
        .padding(18)
        .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)
    }

    private var introduction: some View {
        VStack(alignment: .leading, spacing: 16) {
            Text("Scanner autour de soi").font(.system(size: 22, weight: .semibold))
            Text("Balaye lentement toute la pièce avec la caméra, comme pour la filmer : tout autour, puis vers le haut, puis vers le bas. Les points blancs s'effacent quand le cercle du milieu de l'écran passe dessus à la bonne vitesse ; trop vite, l'image devient floue et rien ne s'efface.")
                .fixedSize(horizontal: false, vertical: true)
            Text("Filme naturellement en restant à ta place : penche l'iPad vers le sol et le plafond sans t'occuper de sa hauteur, l'app suit ton geste. L'exposition s'adapte toute seule, des coins sombres aux fenêtres. Commence par ce que tu veux au centre. Les personnes présentes ne doivent pas bouger.")
                .fixedSize(horizontal: false, vertical: true)
            Text("Tu peux t'arrêter quand tu veux : ce qui n'est pas scanné reste vide, à toi de le peindre.")
                .foregroundStyle(.white.opacity(0.75))
                .fixedSize(horizontal: false, vertical: true)
            Button { scan.begin() } label: {
                Text("Commencer")
                    .font(.system(size: 17, weight: .semibold))
                    .foregroundStyle(DockStyle.background)
                    .frame(maxWidth: .infinity)
                    .frame(height: 50)
                    .background(RoundedRectangle(cornerRadius: 14).fill(Color.white))
                    .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
        }
        .font(.system(size: 16))
        .padding(24)
        .frame(width: 440)
        .background(RoundedRectangle(cornerRadius: 22).fill(DockStyle.background))
    }

    /// Cercle qui efface, points qui restent à balayer, flèche vers l'endroit vide le plus proche.
    private var guides: some View {
        GeometryReader { geo in
            let middle = CGPoint(x: geo.size.width / 2, y: geo.size.height / 2)
            ZStack {
                Canvas { context, _ in
                    if scan.brush.width > 1 {
                        let ring = Path(ellipseIn: scan.brush)
                        context.stroke(ring, with: .color(.black.opacity(0.25)), lineWidth: 4)
                        context.stroke(ring, with: .color(.white.opacity(0.55)), lineWidth: 2)
                    }
                    for point in scan.waiting {
                        context.fill(Path(ellipseIn: CGRect(x: point.x - 2.5, y: point.y - 2.5, width: 5, height: 5)),
                                     with: .color(.white.opacity(0.45)))
                    }
                    for point in scan.dots {
                        let dot = Path(ellipseIn: CGRect(x: point.x - 4.5, y: point.y - 4.5, width: 9, height: 9))
                        context.fill(dot, with: .color(.white.opacity(0.9)))
                        context.stroke(dot, with: .color(.black.opacity(0.35)), lineWidth: 1.2)
                    }
                }
                if let arrow = scan.arrow {
                    Image(systemName: "arrow.right")
                        .font(.system(size: 34, weight: .bold))
                        .shadow(color: .black.opacity(0.7), radius: 4)
                        .rotationEffect(.radians(arrow))
                        .position(x: middle.x + 60 * cos(arrow), y: middle.y + 60 * sin(arrow))
                }
            }
        }
    }

    private var status: some View {
        VStack(spacing: 0) {
            Text(scan.hint)
                .font(.system(size: 17, weight: .semibold))
                .padding(.horizontal, 18)
                .frame(minHeight: 44)
                .foregroundStyle(scan.isWarning ? Color.black : Color.white)
                .background(RoundedRectangle(cornerRadius: 14).fill(scan.isWarning ? Color.yellow : DockStyle.background))
                .opacity(scan.hint.isEmpty ? 0 : 1)
                .padding(.top, 18)
                .padding(.horizontal, 150)
            Spacer()
            HStack(spacing: 16) {
                ZStack {
                    Color.black
                    if let preview = scan.preview { Image(decorative: preview, scale: 1).resizable() }
                }
                .frame(width: 200, height: 100)
                .clipShape(RoundedRectangle(cornerRadius: 12))
                Text(scan.covered, format: .percent.precision(.fractionLength(0))).font(.system(size: 17, weight: .medium)).monospacedDigit()
                Button {
                    let width = session.scanWidth
                    scan.finish(width: width) { image in
                        session.insertScan(image)
                        // Ce qu'aucune photo n'a vu reste transparent : on le dit plutôt que de laisser croire que tout est pris.
                        let step = 16
                        var empty = 0, total = 0
                        for i in stride(from: 0, to: image.pixels.count, by: step) {
                            total += 1
                            if image.pixels[i].w < 0.5 { empty += 1 }
                        }
                        let share = total > 0 ? Double(empty) / Double(total) : 0
                        if share > 0.005 {
                            session.showToast(String(format: tr("%.0f %% du tour n'a été vu par aucune photo (zones transparentes)"),
                                                     share * 100))
                        }
                    }
                } label: {
                    Label("Terminer", systemImage: "checkmark")
                        .font(.system(size: 16, weight: .semibold))
                        .foregroundStyle(DockStyle.background)
                        .padding(.horizontal, 18)
                        .frame(height: 50)
                        .background(RoundedRectangle(cornerRadius: 14).fill(Color.white))
                        .contentShape(Rectangle())
                }
                .buttonStyle(.plain)
                .disabled(scan.photoCount == 0)
                .opacity(scan.photoCount == 0 ? 0.4 : 1)
            }
            .padding(12)
            .background(RoundedRectangle(cornerRadius: 20).fill(DockStyle.background))
            .padding(.bottom, 18)
        }
    }

    private var stitching: some View {
        VStack(spacing: 18) {
            if let preview = scan.preview {
                Image(decorative: preview, scale: 1).resizable().aspectRatio(2, contentMode: .fit)
                    .frame(maxWidth: 560)
                    .clipShape(RoundedRectangle(cornerRadius: 18))
            }
            Text("Assemblage du panorama…").font(.system(size: 18, weight: .semibold))
            ProgressView(value: scan.progress).frame(width: 300)
            Button("Annuler") { session.showScan = false }
        }
        .padding(30)
    }

    private func notice(_ text: String, symbol: String, settings: (() -> Void)? = nil) -> some View {
        VStack(spacing: 16) {
            Image(systemName: symbol).font(.system(size: 44)).foregroundStyle(.white.opacity(0.6))
            Text(tr(text)).multilineTextAlignment(.center).frame(maxWidth: 420)
            if let settings { Button("Ouvrir Réglages", action: settings) }
        }
    }
}

// MARK: - Vers la toile

extension CanvasSession {
    /// Largeur de la toile qui recevra le scan : celle ouverte, ou celle des nouveaux projets depuis la galerie.
    var scanWidth: Int { showingGallery ? preferences.canvasWidth : stack.width }

    /// Ouvre le scan depuis la toile (barre du haut, ou Importer). Les bulles ouvertes se ferment d'abord : un plein
    /// écran demandé pendant la fermeture d'une bulle peut être ignoré par le système. Le cache de tuiles du GPU est
    /// rendu (la caméra, la profondeur et l'assemblage demandent beaucoup de mémoire) ; la toile ne se redessine plus
    /// tant que le scan est ouvert (`CanvasCoordinator.render(in:)`).
    func openScan() {
        guard !showScan else { return }
        if !showingGallery {
            // Le scan se pose sur un nouveau calque : le dire avant de filmer, pas après.
            guard stack.canAddLayer else {
                showToast("Nombre maximal de calques atteint")
                return
            }
            strokeCancelled()
            applyTransform()
            if isPlaying { stopPlayback() }
            canvas?.releaseMemory()
            relieveMemory()
        }
        let popover = menuSection != nil || showLayers || showColorPicker || showAdjustments || showBrushes
        menuSection = nil
        showLayers = false
        showColorPicker = false
        showAdjustments = false
        showBrushes = false
        dockPanel = nil
        guard popover else {
            showScan = true
            return
        }
        Task { @MainActor [weak self] in
            try? await Task.sleep(for: .milliseconds(400))
            self?.showScan = true
        }
    }

    /// Pose le scan sur un calque, avec un calque vide au-dessus pour peindre sans l'abîmer (une entrée d'historique).
    func insertScan(_ image: ImportedImage) {
        let isNewProject = showingGallery
        if isNewProject {
            createProject(width: preferences.canvasWidth)
            projectName = tr("Scan")
        }
        strokeCancelled()
        applyTransform()
        showScan = false
        let before = stack.items
        // Nouveau projet : le calque vide de départ reçoit le scan.
        let target: StackItem? = isNewProject ? stack.item(activeID) : stack.addLayer(above: activeID, name: tr("Scan"))
        guard let target, let layer = target.layer else {
            fileMessage = "Nombre maximal de calques atteint"
            return
        }
        layer.beginOperation()
        PanoramaImport.equirectangular(image, into: layer, fit: .stretch)
        let deltas = layer.endOperation()
        stack.update(target.id) { $0.name = tr("Scan") }
        let paint = stack.addLayer(above: target.id, name: tr("Peinture"))
        history.record(HistoryEntry(name: "Scan", layerID: layer.id, deltas: deltas, structure: (before, stack.items)))
        refreshHistory()
        selectLayer(paint?.id ?? target.id)
    }
}
