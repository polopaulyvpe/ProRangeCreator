#if DEBUG
import PRCore
import SwiftUI

/// Essai lancé par la CI dans un simulateur d'iPad (argument `-smokeTest`) : ouvre une toile et trace un trait avec chaque
/// pinceau, puis la gomme, par le même chemin que le Pencil. Un arrêt de l'app fait échouer la CI.
@MainActor
enum SmokeTest {
    static var isRequested: Bool { CommandLine.arguments.contains("-smokeTest") }

    static func run(_ session: CanvasSession) async {
        say("début")
        session.createProject(width: 2048)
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
        for brush in BuiltInBrushes.all {
            say("pinceau \(brush.name)")
            session.tool = .brush
            session.choose(brush.settings, id: brush.id, file: nil)
            await view.smokeStroke()
        }
        say("gomme")
        session.tool = .eraser
        await view.smokeStroke()
        try? await Task.sleep(for: .seconds(1))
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
