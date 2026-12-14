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

// Scan de l'environnement : la caméra, guidée par le suivi 3D d'ARKit, photographie tout autour de soi ; les photos sont
// assemblées en panorama (`PanoramaAssembler`) et posées sur un calque, prêt à être peint. ARKit suffit (pas de LiDAR).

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
    /// Prise juste après la précédente, au même repère, avec une autre exposition.
    let sameAim: Bool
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
    }

    private struct ScanInfo {
        let focal: SIMD2<Double>
        let center: SIMD2<Double>
        let pose: ScanPose
        let exposure: Double
        let position: Vec3
        let sameAim: Bool
    }

    private let context = CIContext()
    private var shots: [Shot] = []
    private let preview = PanoramaAccumulator(width: 512)

    /// Garde la photo et rend l'aperçu à jour ; nil si la photo n'a pas pu être lue.
    func add(_ capture: ScanCapture) -> ScanPreviewImage? {
        let source = CIImage(cvPixelBuffer: capture.buffer)
        guard let space = CGColorSpace(name: CGColorSpace.sRGB),
              let data = context.jpegRepresentation(of: source, colorSpace: space,
                                                    options: [kCGImageDestinationLossyCompressionQuality as CIImageRepresentationOption: 0.95])
        else { return nil }
        let info = ScanInfo(focal: capture.focal, center: capture.center, pose: capture.pose,
                            exposure: capture.exposure, position: capture.position, sameAim: capture.sameAim)
        let shot = Shot(data: data, capture: info)
        // L'aperçu ne montre que les photos principales.
        if capture.sameAim, !shots.isEmpty {
            shots.append(shot)
            return nil
        }
        guard let photo = Self.decode(shot) else { return nil }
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
        }, progress: { value in
            progress(value)
            return !Task.isCancelled
        })
    }

    private static func decode(_ shot: Shot) -> ScanPhoto? {
        guard let image = try? ImageDecoder.decode(data: shot.data) else { return nil }
        let info = shot.capture
        return ScanPhoto(image: image, focal: info.focal, center: info.center, pose: info.pose, exposure: info.exposure,
                         position: info.position)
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

/// Suit la caméra, choisit le moment de chaque photo et tient à jour les repères affichés.
@MainActor
@Observable
final class ScanController {
    enum Stage { case asking, denied, unsupported, ready, scanning, stitching, failed }

    struct Marker: Identifiable {
        let id: Int
        let point: CGPoint
        let isNext: Bool
    }

    private(set) var stage: Stage = .asking
    private(set) var markers: [Marker] = []
    /// Angle (radians, 0 à droite, sens horaire) vers le prochain repère quand il est hors de l'écran.
    private(set) var arrow: Double?
    /// Part du temps de pose immobile déjà écoulée (0…1).
    private(set) var hold = 0.0
    private(set) var hint = ""
    private(set) var doneCount = 0
    private(set) var preview: CGImage?
    private(set) var progress = 0.0

    let total = ScanTargets.all.count

    @ObservationIgnored private(set) lazy var view: ARSCNView = {
        let view = ARSCNView(frame: .zero)
        view.automaticallyUpdatesLighting = false
        view.rendersCameraGrain = false
        return view
    }()
    @ObservationIgnored private lazy var store = ScanStore()
    @ObservationIgnored private var captured = Set<Int>()
    @ObservationIgnored private var loop: Task<Void, Never>?
    @ObservationIgnored private var stitching: Task<Void, Never>?
    /// Cap et place de départ : le premier regard devient le centre du panorama.
    @ObservationIgnored private var origin: (longitude: Double, position: Vec3)?
    @ObservationIgnored private var lastForward: Vec3?
    @ObservationIgnored private var lastTime: TimeInterval = 0
    @ObservationIgnored private var steadySince: TimeInterval?
    @ObservationIgnored private var speed = 0.0
    /// Exposition (durée × sensibilité) gardée pour tout le scan : sans elle, la lumière change d'une photo à l'autre.
    @ObservationIgnored private var locked: Double?
    /// Expositions encore à prendre au repère en cours.
    @ObservationIgnored private var brackets: [Bracket] = []

    private struct Bracket {
        let target: Int
        /// Part de l'exposition gardée.
        let factor: Double
        /// Moment de la demande, et exposition que la caméra a acceptée.
        var requested: (time: TimeInterval, exposure: Double)?
    }

    private static let aimTolerance = 5 * Double.pi / 180
    /// Au-delà, la photo serait floue.
    private static let maxSpeed = 4 * Double.pi / 180
    private static let holdTime = 0.35
    /// 4 EV de moins : une fenêtre ou une lampe n'est plus brûlée. 2 EV de plus : un coin sombre n'est plus bouché.
    private static let darkFactor = 1.0 / 16
    private static let brightFactor = 4.0
    /// Écart à la place de départ (mètres) : à corriger, puis refusé.
    private static let driftWarning = 0.15
    private static let driftLimit = 0.35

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
        guard stage == .scanning, doneCount > 0 else { return }
        loop?.cancel()
        releaseCamera()
        view.session.pause()
        markers = []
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
            hint = Self.message(camera.trackingState)
            markers = []
            arrow = nil
            steadySince = nil
            return
        }
        let pose = Self.pose(camera.transform)
        let place = camera.transform.columns.3
        let position = Vec3(Double(place.x), Double(place.y), Double(place.z))
        if origin == nil { origin = (Equirect.longitude(of: pose.forward), position) }
        guard let origin else { return }

        // Vitesse de rotation, mesurée entre deux images de la caméra.
        if let last = lastForward, frame.timestamp > lastTime {
            let now = Sphere.angle(last, pose.forward) / (frame.timestamp - lastTime)
            speed = speed * 0.6 + now * 0.4
        }
        if frame.timestamp > lastTime {
            lastForward = pose.forward
            lastTime = frame.timestamp
        }

        let turned = pose.recentred(onLongitude: origin.longitude)
        let place3 = ScanPose.recentre(position - origin.position, onLongitude: origin.longitude)
        if !brackets.isEmpty {
            advanceBrackets(frame: frame, pose: turned, position: place3)
            return
        }
        guard let next = nearestTarget(to: turned.forward) else {
            markers = []
            arrow = nil
            hint = tr("Tout est pris : touche Terminer")
            return
        }
        updateMarkers(frame: frame, pose: turned, origin: origin.longitude, next: next)

        let distance = Sphere.angle(turned.forward, ScanTargets.all[next])
        let drift = simd_distance(position, origin.position)
        guard distance < Self.aimTolerance else {
            steadySince = nil
            hold = 0
            hint = drift > Self.driftWarning ? returnHint(frame, to: origin.position) : tr("Vise le rond blanc")
            return
        }
        guard drift < Self.driftLimit else {
            steadySince = nil
            hold = 0
            hint = returnHint(frame, to: origin.position)
            return
        }
        guard speed < Self.maxSpeed else {
            steadySince = nil
            hold = 0
            hint = tr("Ne bouge plus")
            return
        }
        let start = steadySince ?? frame.timestamp
        steadySince = start
        hold = Swift.min(1, (frame.timestamp - start) / Self.holdTime)
        hint = tr("Ne bouge plus")
        // L'exposition gardée est revenue après les photos du repère précédent, ou on a assez attendu.
        let isSettled = locked.map { matches(frame, $0) } ?? true
        if hold >= 1, isSettled || frame.timestamp - start > 1.5 { take(next, frame: frame, pose: turned, position: place3) }
    }

    private func nearestTarget(to forward: Vec3) -> Int? {
        var best: (index: Int, dot: Double)?
        for (i, d) in ScanTargets.all.enumerated() where !captured.contains(i) {
            let dot = simd_dot(d, forward)
            if dot > (best?.dot ?? -2) { best = (i, dot) }
        }
        return best?.index
    }

    // MARK: Photos

    private func take(_ target: Int, frame: ARFrame, pose: ScanPose, position: Vec3) {
        keep(frame, pose: pose, position: position, sameAim: false)
        captured.insert(target)
        doneCount = captured.count
        steadySince = nil
        hold = 0
        UIImpactFeedbackGenerator(style: .light).impactOccurred()
        guard locked != nil else { return }
        // D'autres expositions seulement là où la photo en a besoin.
        let (burnt, blocked) = Self.extremes(frame.capturedImage)
        if burnt > 0.002 { brackets.append(Bracket(target: target, factor: Self.darkFactor)) }
        if blocked > 0.08 { brackets.append(Bracket(target: target, factor: Self.brightFactor)) }
    }

    /// Demande l'exposition suivante, puis attend la première image qui l'a vraiment reçue.
    private func advanceBrackets(frame: ARFrame, pose: ScanPose, position: Vec3) {
        guard let locked, let current = brackets.first else { return }
        hint = tr("Ne bouge plus")
        guard let requested = current.requested else {
            let accepted = setExposure(locked * current.factor) ?? locked
            // La caméra ne peut pas aller plus loin que l'exposition gardée : photo inutile.
            if abs(log2(accepted / locked)) < 0.7 { dropBracket() } else { brackets[0].requested = (frame.timestamp, accepted) }
            return
        }
        let elapsed = frame.timestamp - requested.time
        let arrived = elapsed > 0.1 && matches(frame, requested.exposure)
        guard arrived || elapsed > 0.8 else { return }
        if arrived, Sphere.angle(pose.forward, ScanTargets.all[current.target]) < 3 * Self.aimTolerance {
            keep(frame, pose: pose, position: position, sameAim: true)
        }
        dropBracket()
    }

    private func dropBracket() {
        brackets.removeFirst()
        if brackets.isEmpty, let locked { setExposure(locked) }
    }

    /// Part des points brûlés et des points presque noirs de l'image (plan de luminance, un point sur 16 dans chaque sens).
    private static func extremes(_ buffer: CVPixelBuffer) -> (burnt: Double, blocked: Double) {
        CVPixelBufferLockBaseAddress(buffer, .readOnly)
        defer { CVPixelBufferUnlockBaseAddress(buffer, .readOnly) }
        guard let base = CVPixelBufferGetBaseAddressOfPlane(buffer, 0) else { return (0, 0) }
        let width = CVPixelBufferGetWidthOfPlane(buffer, 0), height = CVPixelBufferGetHeightOfPlane(buffer, 0)
        let rowBytes = CVPixelBufferGetBytesPerRowOfPlane(buffer, 0)
        let bytes = base.assumingMemoryBound(to: UInt8.self)
        var high = 0, low = 0, count = 0
        for y in stride(from: 8, to: height, by: 16) {
            for x in stride(from: 8, to: width, by: 16) {
                let value = bytes[y * rowBytes + x]
                if value > 238 { high += 1 } else if value < 34 { low += 1 }
                count += 1
            }
        }
        guard count > 0 else { return (0, 0) }
        return (Double(high) / Double(count), Double(low) / Double(count))
    }

    private func keep(_ frame: ARFrame, pose: ScanPose, position: Vec3, sameAim: Bool) {
        let k = frame.camera.intrinsics
        let capture = ScanCapture(buffer: frame.capturedImage,
                                  focal: [Double(k.columns.0.x), Double(k.columns.1.y)],
                                  center: [Double(k.columns.2.x), Double(k.columns.2.y)],
                                  pose: pose, exposure: Swift.max(1e-7, Self.exposure(of: frame)), position: position, sameAim: sameAim)
        let store = self.store
        Task { [weak self] in
            if let made = await store.add(capture) { self?.preview = made.image }
        }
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

    /// Rien ne doit changer d'une photo à l'autre : exposition, couleurs et courbe de contraste sont figées sur le premier regard.
    private func lockCamera() {
        guard let device = Self.device, (try? device.lockForConfiguration()) != nil else { return }
        // Sans cela, iPadOS éclaircit ou assombrit chaque zone de l'image à sa façon.
        if device.activeFormat.isGlobalToneMappingSupported { device.isGlobalToneMappingEnabled = true }
        if device.isWhiteBalanceModeSupported(.locked) { device.whiteBalanceMode = .locked }
        device.unlockForConfiguration()
        guard device.isExposureModeSupported(.custom) else { return }
        locked = setExposure(device.exposureDuration.seconds * Double(device.iso))
    }

    /// Répartit l'exposition entre durée et sensibilité : 1/60 s au plus tant que la sensibilité le permet, contre le flou.
    /// Rend l'exposition vraiment demandée, bornée par la caméra.
    @discardableResult
    private func setExposure(_ value: Double) -> Double? {
        guard let device = Self.device, value > 0, (try? device.lockForConfiguration()) != nil else { return nil }
        let format = device.activeFormat
        let lowISO = Double(format.minISO), highISO = Double(format.maxISO)
        var duration = Swift.min(1.0 / 60, value / lowISO)
        var iso = value / duration
        if iso > highISO {
            iso = highISO
            duration = Swift.min(1.0 / 30, value / highISO)
        }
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
        guard locked != nil else { return }
        locked = nil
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

    // MARK: Repères

    private func updateMarkers(frame: ARFrame, pose: ScanPose, origin: Double, next: Int) {
        let size = view.bounds.size
        guard size.width > 1, size.height > 1 else { return }
        let orientation = self.orientation
        let place = frame.camera.transform.columns.3
        let eye = SIMD3<Float>(place.x, place.y, place.z)
        let c = cos(origin), s = sin(origin)
        func project(_ d: Vec3) -> CGPoint {
            // Du repère du panorama à celui d'ARKit.
            let world = SIMD3<Float>(Float(d.x * c - d.z * s), Float(d.y), Float(d.z * c + d.x * s))
            return frame.camera.projectPoint(eye + world * 3, orientation: orientation, viewportSize: size)
        }
        let frameRect = CGRect(origin: .zero, size: size)
        var visible: [Marker] = []
        for (i, d) in ScanTargets.all.enumerated() where !captured.contains(i) && simd_dot(d, pose.forward) > 0.3 {
            let point = project(d)
            if frameRect.contains(point) { visible.append(Marker(id: i, point: point, isNext: i == next)) }
        }
        markers = visible
        guard !visible.contains(where: { $0.isNext }) else {
            arrow = nil
            return
        }
        // Hors de l'écran : un petit pas dans sa direction donne l'angle de la flèche.
        let target = ScanTargets.all[next]
        let aside: Vec3 = target - pose.forward * simd_dot(target, pose.forward)
        guard simd_length(aside) > 1e-6 else { return }
        let hinted = project(simd_normalize(pose.forward + simd_normalize(aside) * 0.1))
        let middle = project(pose.forward)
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
            if scan.doneCount > 0 { confirmQuit = true } else { session.showScan = false }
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
            Text("Garde l'iPad au même endroit et tourne autour de lui, comme s'il était posé sur un pied. Vise chaque rond blanc sans bouger : la photo se prend toute seule.")
                .fixedSize(horizontal: false, vertical: true)
            Text("Commence par viser ce que tu veux au centre du panorama, avec une lumière moyenne : ni une fenêtre, ni un coin sombre.")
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

    /// Ronds à viser, viseur au centre, flèche vers le prochain rond.
    private var guides: some View {
        GeometryReader { geo in
            let middle = CGPoint(x: geo.size.width / 2, y: geo.size.height / 2)
            ZStack {
                ForEach(scan.markers) { marker in
                    Circle()
                        .fill(Color.white.opacity(marker.isNext ? 1 : 0.35))
                        .frame(width: marker.isNext ? 34 : 20, height: marker.isNext ? 34 : 20)
                        .shadow(color: .black.opacity(0.6), radius: 4)
                        .position(marker.point)
                }
                Circle().strokeBorder(Color.white.opacity(0.9), lineWidth: 3)
                    .frame(width: 76, height: 76)
                    .shadow(color: .black.opacity(0.6), radius: 3)
                    .position(middle)
                Circle().trim(from: 0, to: scan.hold)
                    .stroke(Color.accentColor, style: StrokeStyle(lineWidth: 8, lineCap: .round))
                    .rotationEffect(.degrees(-90))
                    .frame(width: 90, height: 90)
                    .position(middle)
                if let arrow = scan.arrow {
                    Image(systemName: "arrow.right")
                        .font(.system(size: 34, weight: .bold))
                        .shadow(color: .black.opacity(0.7), radius: 4)
                        .rotationEffect(.radians(arrow))
                        .position(x: middle.x + 100 * cos(arrow), y: middle.y + 100 * sin(arrow))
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
                .background(RoundedRectangle(cornerRadius: 14).fill(DockStyle.background))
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
                Text(verbatim: "\(scan.doneCount) / \(scan.total)").font(.system(size: 17, weight: .medium)).monospacedDigit()
                Button {
                    let width = session.scanWidth
                    scan.finish(width: width) { image in session.insertScan(image) }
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
                .disabled(scan.doneCount == 0)
                .opacity(scan.doneCount == 0 ? 0.4 : 1)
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
