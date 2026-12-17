import SwiftUI

@main
struct ProRangeCreatorApp: App {
    @State private var session = CanvasSession()

    var body: some Scene {
        WindowGroup {
            AppRootView(session: session)
        }
    }
}

/// La galerie au lancement, puis la toile du projet ouvert.
struct AppRootView: View {
    @Bindable var session: CanvasSession

    var body: some View {
        ZStack {
            if session.showingGallery {
                GalleryScreen(session: session)
            } else {
                CanvasScreen(session: session)
            }
        }
        .fullScreenCover(isPresented: $session.showScan) { ScanScreen(session: session) }
        .preferredColorScheme(session.colorScheme)
        .task {
            session.applyLaunchPreferences()
            #if DEBUG
            if SmokeTest.isRequested { await SmokeTest.run(session) }
            #endif
        }
    }
}
