#if DEBUG
import PRCore
import PRImaging
import PRStorage
import SwiftUI

/// Essai lancé par la CI dans un simulateur d'iPad (argument `-smokeTest`) : ouvre une toile et trace un trait avec chaque
/// pinceau, puis la gomme, par le même chemin que le Pencil. Un arrêt de l'app fait échouer la CI.
@MainActor
enum SmokeTest {
    static var isRequested: Bool { CommandLine.arguments.contains("-smokeTest") }

    static func run(_ session: CanvasSession) async {
        say("début")
        // 4K : les détails des médiums (poils, grain, auréoles) se voient sur l'image de la toile récupérée par la CI.
        session.createProject(width: 4096)
        var found: CanvasMTKView?
        for _ in 0..<50 where found == nil {
            try? await Task.sleep(for: .milliseconds(200))
            found = canvas()
        }
        guard let view = found else {
            say("ECHEC : pas de toile")
            exit(1)
        }
        say("toile prête, GPU : \(session.canvas != nil)")
        // Chaque pinceau sur sa ligne, en couleurs alternées ; les médiums repassent avec la couleur suivante (couches,
        // mélange dans le frais) : les images de l'écran prises par la CI montrent le rendu.
        let colors: [SIMD3<Double>] = [[0.12, 0.3, 0.8], [0.95, 0.78, 0.1], [0.8, 0.15, 0.1], [0.12, 0.1, 0.08]]
        let brushes = BuiltInBrushes.all
        for (index, brush) in brushes.enumerated() {
            say("pinceau \(brush.category) / \(brush.name)")
            session.tool = .brush
            session.choose(brush.settings, id: brush.id, file: nil)
            session.color = colors[index % colors.count]
            let y = 0.85 - 1.7 * (Double(index) + 0.5) / Double(brushes.count)
            await view.smokeStroke(y: y, from: -0.7, to: 0.1)
            if brush.settings.medium != .none {
                session.color = colors[(index + 1) % colors.count]
                await view.smokeStroke(y: y - 0.012, from: -0.2, to: 0.6)
            }
        }
        // Le temps des coulures et d'une image de l'écran.
        try? await Task.sleep(for: .seconds(4))
        // Toile entière, dépliée, pour juger le rendu (récupérée par scripts/smoke-test.sh dans Library/Caches de l'app).
        if let rgba = session.renderUnfolded(width: 4096, height: 2048) {
            TimelapseRecorder.writeJPEG(rgba, width: 4096, height: 2048,
                                        to: URL.cachesDirectory.appendingPathComponent("essai-toile.jpg"))
            say("image de la toile écrite")
        }
        say("gomme")
        session.tool = .eraser
        await view.smokeStroke(y: 0, from: 0.65, to: 0.9)
        try? await Task.sleep(for: .seconds(1))
        // Vignettes de la galerie : enregistrées, puis relues comme le fait la galerie.
        say("rendu de la vignette : \(session.renderUnfoldedHalves(width: 64, height: 32) == nil ? "impossible" : "possible")")
        say("modifications non enregistrées : \(session.hasUnsavedChanges), projet : \(session.projectURL?.lastPathComponent ?? "aucun")")
        session.returnToGallery()
        say("enregistrement : \(session.fileMessage ?? "aucun message"), projet : \(session.projectURL?.lastPathComponent ?? "aucun")")
        try? await Task.sleep(for: .seconds(3))
        let projects = session.listProjects()
        guard !projects.isEmpty else {
            say("ECHEC : aucun projet enregistré")
            exit(1)
        }
        for project in projects {
            let url = project.url.appendingPathComponent(ProjectLibrary.thumbnailName)
            let exists = FileManager.default.fileExists(atPath: url.path)
            let contents = (try? FileManager.default.contentsOfDirectory(atPath: project.url.path)) ?? []
            say("projet \(project.url.lastPathComponent) : \(contents.sorted().joined(separator: ", "))")
            let image = await ProjectCard.load(url, size: 900)
            say("vignette \(project.name) : fichier \(exists ? "présent" : "absent"), image \(image.map { "\($0.width) × \($0.height)" } ?? "illisible")")
            guard image != nil else {
                say("ECHEC : vignette illisible")
                exit(1)
            }
        }
        say("REUSSI")
        // La CI prend une image de l'écran ; l'app doit encore tourner ensuite, puis partir d'elle-même.
        try? await Task.sleep(for: .seconds(20))
        say("FIN")
        exit(0)
    }

    private static func say(_ text: String) {
        print("SMOKE \(text)")
        fflush(nil)
    }

    private static func canvas() -> CanvasMTKView? {
        func search(_ view: UIView) -> CanvasMTKView? {
            if let canvas = view as? CanvasMTKView { return canvas }
            for child in view.subviews { if let canvas = search(child) { return canvas } }
            return nil
        }
        let windows = UIApplication.shared.connectedScenes.compactMap { $0 as? UIWindowScene }.flatMap(\.windows)
        return windows.compactMap { search($0) }.first
    }
}
#endif
