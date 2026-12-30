import PRCore
import PREngine
import PRStorage
import simd
import SwiftUI
import UIKit

/// Lot C : liquify, QuickShape, texte (la distorsion est un mode de la transformation, voir TransformUI.swift).
extension CanvasSession {
    // MARK: - Liquify

    func applyLiquify(_ centers: [Vec3], pressure: Double) {
        let strength = Float(liquifyStrength)
        let mode = liquifyMode
        // Tous les dabs de l'événement d'un coup (dans le même ordre) : chaque tuile n'est décodée et réencodée qu'une fois.
        var steps: [(dab: SphericalDab, previous: Vec3)] = []
        for center in centers {
            for (i, image) in symmetry.images(of: center).enumerated() where i < smudgePrevious.count {
                steps.append((dab(at: image, pressure: pressure), smudgePrevious[i]))
                smudgePrevious[i] = image
            }
        }
        canvas?.edit { $0.liquify(steps, mode: mode, strength: strength) }
    }

    // MARK: - Forme parfaite

    /// Point d'écran (en points) d'une position NDC.
    private func screenPoint(_ ndc: SIMD2<Double>) -> SIMD2<Double> {
        SIMD2((ndc.x + 1) / 2 * Double(viewSize.width), (1 - ndc.y) / 2 * Double(viewSize.height))
    }

    private func ndcPoint(_ p: SIMD2<Double>) -> SIMD2<Double> {
        SIMD2(p.x / max(1, Double(viewSize.width)) * 2 - 1, 1 - p.y / max(1, Double(viewSize.height)) * 2)
    }

    /// Commence à surveiller le trait : si le stylet reste posé une demi-seconde sans bouger, le trait devient une forme
    /// parfaite (ligne, cercle, ellipse, polygone, ligne brisée).
    func beginQuickShapeWatch(at ndc: SIMD2<Double>, pressure: Double) {
        quickShapeApplied = false
        quickShape = nil
        quickShapeConstrained = false
        let p = screenPoint(ndc)
        quickShapePoints = [p]
        quickShapeHold = (p, CACurrentMediaTime())
        quickShapePressure = pressure
        stopQuickShapeWatch()
        // La perspective et le plan guident déjà le trait : pas de forme parfaite par-dessus.
        guard quickShapeEnabled, !perspective.isEnabled, activePlane == nil, tool == .brush || tool == .eraser else { return }
        quickShapeTimer = Timer.scheduledTimer(withTimeInterval: 0.05, repeats: true) { [weak self] _ in
            MainActor.assumeIsolated { self?.quickShapeTick() }
        }
    }

    /// Un point du trait. Le stylet « ne bouge pas » tant qu'il reste à moins de 8 points d'écran de là où il s'est posé :
    /// le léger tremblement d'une main immobile ne relance pas l'attente.
    func noteQuickShapePoint(_ ndc: SIMD2<Double>) {
        let p = screenPoint(ndc)
        if let last = quickShapePoints.last, simd_distance(last, p) < 1 { return }
        quickShapePoints.append(p)
        if let hold = quickShapeHold, simd_distance(hold.point, p) <= 8 { return }
        quickShapeHold = (p, CACurrentMediaTime())
    }

    func stopQuickShapeWatch() {
        quickShapeTimer?.invalidate()
        quickShapeTimer = nil
    }

    private func quickShapeTick() {
        guard let canvas, canvas.isStroking, !quickShapeApplied, let hold = quickShapeHold,
              CACurrentMediaTime() - hold.time > 0.5, quickShapePoints.count >= 4 else { return }
        stopQuickShapeWatch()
        guard let shape = ScreenShape.fit(quickShapePoints) else { return }
        quickShape = shape
        quickShapeGrab = quickShapePoints.last ?? hold.point
        quickShapePen = quickShapeGrab
        quickShapeApplied = true
        paintQuickShape(shape)
        showToast("Forme : \(shape.label) — glisse pour l'ajuster, un doigt posé pour la rendre parfaite")
    }

    /// Le stylet, toujours posé, règle la forme : la ligne suit son extrémité, les autres formes grandissent et tournent.
    func adjustQuickShape(ndc: SIMD2<Double>) {
        let p = screenPoint(ndc)
        guard simd_distance(p, quickShapePen) >= 1 else { return }
        quickShapePen = p
        repaintQuickShape()
    }

    /// Un doigt posé (ou levé) pendant le réglage : forme contrainte (cercle parfait, ligne calée tous les 15°).
    func setQuickShapeConstrained(_ on: Bool) {
        guard quickShapeApplied, quickShapeConstrained != on else { return }
        quickShapeConstrained = on
        repaintQuickShape()
    }

    private func repaintQuickShape() {
        guard let shape = quickShape else { return }
        paintQuickShape(shape.adjusted(from: quickShapeGrab, to: quickShapePen, constrained: quickShapeConstrained))
    }

    /// Le trait est repeint avec la forme : son contour à l'écran, ramené sur la sphère, puis des dabs à l'espacement du
    /// pinceau (et de son secondaire), avec la symétrie.
    private func paintQuickShape(_ shape: ScreenShape) {
        guard let canvas, canvas.isStroking else { return }
        let aspect = Double(viewSize.width / max(1, viewSize.height))
        let directions = shape.outline(step: 2).compactMap { view.direction(atNDC: ndcPoint($0), aspect: aspect) }
        guard let first = directions.first else { return }
        func centers(spacing: Double) -> [Vec3] {
            var sampler = SphericalStrokeSampler()
            var out = sampler.begin(at: first)
            for d in directions.dropFirst() { out += sampler.add(d, spacing: spacing) }
            return out
        }
        restartStrokeTracking()
        let pressure = quickShapePressure
        var dabs = symmetricDabs(centers(spacing: max(settings.radius(pressure: pressure) * settings.spacing, 1e-4)),
                                 pressure: pressure)
        if let secondary = settings.resolvedSecondary {
            dabs += secondaryDabs(centers(spacing: max(secondary.radius(pressure: pressure) * secondary.spacing, 1e-4)),
                                  pressure: pressure)
        }
        canvas.replaceStroke(with: dabs)
    }

    // MARK: - Texte

    /// Ajoute un nouveau calque avec le texte posé face à la vue (une seule entrée d'historique).
    func addText(_ text: String, angularWidthDegrees: Double) {
        strokeCancelled()
        let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty, stack.canAddLayer, let image = Self.renderText(trimmed, color: color) else { return }
        let center = view.direction(atNDC: .zero, aspect: lastAspect) ?? [0, 0, -1]
        let before = stack.items
        guard let item = stack.addLayer(above: activeID, name: "Texte : \(trimmed.prefix(20))"), let layer = item.layer else { return }
        layer.beginOperation()
        layer.placeImage(image.pixels, width: image.width, height: image.height, center: center,
                         angularWidth: angularWidthDegrees * .pi / 180)
        let deltas = layer.endOperation()
        history.record(HistoryEntry(name: "Texte", layerID: layer.id, deltas: deltas, structure: (before, stack.items)))
        refreshHistory()
        selectLayer(item.id)
    }

    /// Texte rendu par UIKit en RGBA linéaire prémultiplié (lignes de haut en bas).
    static func renderText(_ text: String, color: SIMD3<Double>) -> (pixels: [SIMD4<Float>], width: Int, height: Int)? {
        let font = UIFont.systemFont(ofSize: 160, weight: .bold)
        let uiColor = UIColor(red: color.x, green: color.y, blue: color.z, alpha: 1)
        let attributes: [NSAttributedString.Key: Any] = [.font: font, .foregroundColor: uiColor]
        let size = (text as NSString).size(withAttributes: attributes)
        let width = Int(size.width.rounded(.up)) + 16
        let height = Int(size.height.rounded(.up)) + 16
        guard width > 16, height > 16, width * height < 40_000_000, let space = CGColorSpace(name: CGColorSpace.sRGB) else { return nil }
        var bytes = [UInt8](repeating: 0, count: width * height * 4)
        let drawn = bytes.withUnsafeMutableBytes { raw -> Bool in
            guard let context = CGContext(data: raw.baseAddress, width: width, height: height, bitsPerComponent: 8,
                                          bytesPerRow: width * 4, space: space,
                                          bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue) else { return false }
            // Repère UIKit (origine en haut à gauche) : la première ligne en mémoire est le haut du texte.
            context.translateBy(x: 0, y: CGFloat(height))
            context.scaleBy(x: 1, y: -1)
            UIGraphicsPushContext(context)
            (text as NSString).draw(at: CGPoint(x: 8, y: 8), withAttributes: attributes)
            UIGraphicsPopContext()
            return true
        }
        guard drawn else { return nil }
        var pixels = [SIMD4<Float>](repeating: .zero, count: width * height)
        for i in pixels.indices {
            let a = Float(bytes[i * 4 + 3]) / 255
            guard a > 0 else { continue }
            let straight = SIMD3<Float>(Float(bytes[i * 4]), Float(bytes[i * 4 + 1]), Float(bytes[i * 4 + 2])) / 255 / a
            let linear = ColorTransfer.toLinear(simd_clamp(straight, .zero, .one))
            pixels[i] = SIMD4<Float>(linear.x * a, linear.y * a, linear.z * a, a)
        }
        return (pixels, width, height)
    }
}

/// Réglages du liquify.
struct LiquifyOptions: View {
    @Bindable var session: CanvasSession

    var body: some View {
        Picker("Mode", selection: $session.liquifyMode) {
            ForEach(LiquifyMode.allCases, id: \.self) { Text($0.label).tag($0) }
        }
        .pickerStyle(.segmented)
        .frame(width: 280)
        VStack(alignment: .leading, spacing: 2) {
            Text("Force \(Int(session.liquifyStrength * 100)) %").font(.caption)
            Slider(value: $session.liquifyStrength, in: 0.05...1)
        }
        .frame(width: 130)
    }
}

/// Saisie d'un texte, posé sur un nouveau calque face à la vue.
struct TextSheet: View {
    @Bindable var session: CanvasSession
    @Environment(\.dismiss) private var dismiss
    @State private var text = ""
    @State private var width = 30.0

    var body: some View {
        NavigationStack {
            Form {
                TextField("Texte", text: $text)
                VStack(alignment: .leading) {
                    Text("Largeur sur la sphère : \(Int(width))°")
                    Slider(value: $width, in: 5...120)
                }
                Text("Le texte est posé face à la direction regardée, dans la couleur courante, sur un nouveau calque. Il est ensuite peint comme une image : il ne se modifie plus comme un texte.")
                    .font(.caption)
                    .foregroundStyle(.secondary)
            }
            .navigationTitle("Ajouter du texte")
            .toolbar {
                ToolbarItem(placement: .cancellationAction) { Button("Annuler") { dismiss() } }
                ToolbarItem(placement: .confirmationAction) {
                    Button("Ajouter") {
                        session.addText(text, angularWidthDegrees: width)
                        dismiss()
                    }
                    .disabled(text.trimmingCharacters(in: .whitespaces).isEmpty)
                }
            }
        }
    }
}
