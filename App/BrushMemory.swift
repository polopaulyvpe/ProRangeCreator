import CoreGraphics
import Foundation
import ImageIO
import PRCore
import PRImaging
import UniformTypeIdentifiers

/// Mémoire des pinceaux entre deux lancements :
/// - le dernier pinceau et la dernière gomme, avec tous leurs réglages (fichiers `.prbrush` dans Application Support) ;
/// - pour chaque pinceau de la bibliothèque, la dernière taille et la dernière opacité choisies, au pinceau et à la gomme.
@MainActor
enum BrushMemory {
    private static let sizesKey = "tailleEtOpaciteParPinceau"
    private static let lastIDKey = "dernierPinceau"

    private static var folder: URL {
        let url = URL.applicationSupportDirectory.appendingPathComponent("Pinceaux en cours", isDirectory: true)
        try? FileManager.default.createDirectory(at: url, withIntermediateDirectories: true)
        return url
    }

    private static func file(_ eraser: Bool) -> URL {
        folder.appendingPathComponent(eraser ? "gomme.prbrush" : "pinceau.prbrush")
    }

    private static func key(_ id: String, eraser: Bool) -> String { (eraser ? "gomme:" : "pinceau:") + id }

    /// [taille en degrés, opacité] par pinceau.
    private static var sizes: [String: [Double]] = UserDefaults.standard.dictionary(forKey: sizesKey) as? [String: [Double]] ?? [:]

    static func remembered(_ id: String, eraser: Bool) -> (radius: Double, opacity: Double)? {
        guard let values = sizes[key(id, eraser: eraser)], values.count == 2 else { return nil }
        return (values[0], values[1])
    }

    static func remember(_ id: String, eraser: Bool, radius: Double, opacity: Double) {
        sizes[key(id, eraser: eraser)] = [radius, opacity]
        UserDefaults.standard.set(sizes, forKey: sizesKey)
    }

    /// Enregistre le pinceau en cours (ou la gomme) et son identifiant dans la bibliothèque.
    static func saveLast(_ settings: BrushSettings, id: String?, eraser: Bool) {
        if let data = try? NativeBrushFile.data(BrushPreset(name: settings.name, settings: settings)) {
            try? data.write(to: file(eraser), options: .atomic)
        }
        var ids = UserDefaults.standard.dictionary(forKey: lastIDKey) as? [String: String] ?? [:]
        ids[eraser ? "gomme" : "pinceau"] = id
        UserDefaults.standard.set(ids, forKey: lastIDKey)
    }

    static func loadLast(eraser: Bool) -> (settings: BrushSettings, id: String?)? {
        guard let data = try? Data(contentsOf: file(eraser)), let preset = try? NativeBrushFile.preset(from: data) else { return nil }
        let ids = UserDefaults.standard.dictionary(forKey: lastIDKey) as? [String: String] ?? [:]
        return (preset.settings, ids[eraser ? "gomme" : "pinceau"])
    }
}

extension CanvasSession {
    /// Choisit un pinceau de la bibliothèque : sa dernière taille et sa dernière opacité reviennent s'il a déjà servi.
    func choose(_ chosen: BrushSettings, id: String?, file: URL?) {
        var s = chosen
        let eraser = tool == .eraser
        if let id, let memory = BrushMemory.remembered(id, eraser: eraser) {
            s.radiusDegrees = memory.radius
            s.opacity = memory.opacity
        }
        settings = s
        settingsFile = file
        if eraser { eraserID = id } else { brushID = id }
        rememberBrushesSoon()
    }

    /// Après un changement (taille, opacité, Atelier…), un peu plus tard pour ne pas écrire à chaque mouvement du curseur.
    func rememberBrushesSoon() {
        brushMemoryTask?.cancel()
        brushMemoryTask = Task { [weak self] in
            try? await Task.sleep(for: .milliseconds(600))
            guard !Task.isCancelled, let self else { return }
            BrushMemory.saveLast(self.brush, id: self.brushID, eraser: false)
            BrushMemory.saveLast(self.eraser, id: self.eraserID, eraser: true)
            if let id = self.brushID {
                BrushMemory.remember(id, eraser: false, radius: self.brush.radiusDegrees, opacity: self.brush.opacity)
            }
            if let id = self.eraserID {
                BrushMemory.remember(id, eraser: true, radius: self.eraser.radiusDegrees, opacity: self.eraser.opacity)
            }
        }
    }

    /// Au lancement : le pinceau et la gomme de la dernière fois.
    func restoreLastBrushes() {
        if let last = BrushMemory.loadLast(eraser: false) {
            brush = last.settings
            brushID = last.id
        }
        if let last = BrushMemory.loadLast(eraser: true) {
            eraser = last.settings
            eraserID = last.id
        }
    }
}

/// Image partageable entre fils (CGImage est immuable).
struct PreviewImage: @unchecked Sendable {
    let image: CGImage
}

extension StrokePreview {
    private static var diskFolder: URL {
        // « v6 » : à changer quand le moteur dessine autrement (les anciens aperçus sont alors refaits). v6 : bourrelet, halo.
        let url = URL.cachesDirectory.appendingPathComponent("Aperçus des pinceaux/v6", isDirectory: true)
        try? FileManager.default.createDirectory(at: url, withIntermediateDirectories: true)
        return url
    }

    private static func diskURL(_ id: String) -> URL {
        let safe = id.map { $0.isLetter || $0.isNumber ? String($0) : "_" }.joined()
        return diskFolder.appendingPathComponent("\(safe).png")
    }

    /// Aperçu calculé hors du fil principal (et gardé sur disque pour les pinceaux livrés) : l'écran ne se fige pas.
    static func imageAsync(id: String, settings: BrushSettings) async -> CGImage? {
        if let cached = cached(id) { return cached }
        let stable = !id.hasPrefix("mes/")
        let url = diskURL(id)
        let width = StrokePreview.width, height = StrokePreview.height, radius = StrokePreview.radiusPixels(settings)
        let made: PreviewImage? = await Task.detached(priority: .userInitiated) {
            if stable, let source = CGImageSourceCreateWithURL(url as CFURL, nil),
               let image = CGImageSourceCreateImageAtIndex(source, 0, nil) {
                return PreviewImage(image: image)
            }
            guard let image = FlatBrushPainter.preview(settings, width: width, height: height,
                                                       radiusPixels: radius) else { return nil }
            if stable, let destination = CGImageDestinationCreateWithURL(url as CFURL, UTType.png.identifier as CFString, 1, nil) {
                CGImageDestinationAddImage(destination, image, nil)
                CGImageDestinationFinalize(destination)
            }
            return PreviewImage(image: image)
        }.value
        if let made { store(id, made.image) }
        return made?.image
    }
}
