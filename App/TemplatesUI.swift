import PRCore
import PRStorage
import SwiftUI

/// Points de départ : projets d'exemple faits de calques de lumière modifiables (rien n'est figé),
/// et visite guidée du premier lancement.
enum ProjectTemplate: String, CaseIterable, Identifiable {
    case clearSky, sunset, studio, dayNight

    var id: String { rawValue }

    var label: String {
        switch self {
        case .clearSky: tr("Ciel bleu de midi")
        case .sunset: tr("Fin de journée dorée")
        case .studio: tr("Studio produit")
        case .dayNight: tr("Jour et nuit animés")
        }
    }

    var detail: String {
        switch self {
        case .clearSky: tr("Ciel physique clair, soleil haut. Pour l'extérieur et l'architecture.")
        case .sunset: tr("Soleil bas et chaud, air un peu trouble. Ombres longues.")
        case .studio: tr("Fond noir, softbox principale, bande de contre-jour, dégradé du haut et cache. Pour les objets brillants.")
        case .dayNight: tr("Ciel physique qui suit la course du soleil sur 10 s. Export en séquence EXR.")
        }
    }

    var symbol: String {
        switch self {
        case .clearSky: "sun.max"
        case .sunset: "sun.horizon"
        case .studio: "lightbulb.2"
        case .dayNight: "moon.stars"
        }
    }
}

extension CanvasSession {
    /// Nouveau projet préparé à partir d'un exemple.
    func createProject(from template: ProjectTemplate) {
        createProject(width: preferences.canvasWidth)
        let degrees = Double.pi / 180
        switch template {
        case .clearSky:
            var sky = LightSource(kind: .sky, longitude: 30 * degrees, latitude: 60 * degrees)
            sky.turbidity = 2.5
            sky.sunEV = 2
            addLight(sky, name: "Ciel")
        case .sunset:
            var sky = LightSource(kind: .sky, longitude: -70 * degrees, latitude: 12 * degrees)
            sky.turbidity = 4.5
            sky.kelvin = 3600
            sky.sunEV = 2.5
            addLight(sky, name: "Ciel du soir")
        case .studio:
            setBackground(encoded: [0, 0, 0])
            var key = LightSource(kind: .rectangle, longitude: -45 * degrees, latitude: 20 * degrees)
            key.size = 50 * degrees
            key.height = 40 * degrees
            key.ev = 3
            addLight(key, name: "Softbox principale")
            var strip = LightPreset.strip.light
            strip.longitude = 135 * degrees
            strip.latitude = 10 * degrees
            strip.ev = 2
            addLight(strip, name: "Bande de contre-jour")
            var top = LightPreset.gradientBox.light
            top.longitude = 0
            top.latitude = 75 * degrees
            top.size = 70 * degrees
            top.height = 50 * degrees
            top.ev = 1.5
            addLight(top, name: "Dégradé du haut")
            var flag = LightPreset.flag.light
            flag.longitude = 45 * degrees
            flag.latitude = 5 * degrees
            addLight(flag, name: "Cache")
        case .dayNight:
            var sky = LightSource(kind: .sky, longitude: 0, latitude: 40 * degrees)
            sky.turbidity = 3
            addLight(sky, name: "Ciel")
            setFrameCount(240)
            timeline.rangeEnd = 239
            showTimeline = true
            applyDayCycle(DayCycle(), step: 4)
        }
        projectName = template.label
        showLights = false
    }
}

/// Feuille « Exemples » de la galerie.
struct TemplatesSheet: View {
    @Bindable var session: CanvasSession
    @Environment(\.dismiss) private var dismiss

    var body: some View {
        NavigationStack {
            List(ProjectTemplate.allCases) { template in
                Button {
                    dismiss()
                    session.createProject(from: template)
                } label: {
                    HStack(spacing: 14) {
                        Image(systemName: template.symbol).font(.system(size: 26)).frame(width: 40)
                        VStack(alignment: .leading, spacing: 3) {
                            Text(template.label).font(.headline)
                            Text(template.detail).font(.caption).foregroundStyle(.secondary)
                        }
                    }
                    .padding(.vertical, 6)
                }
            }
            .navigationTitle("Partir d'un exemple")
            .toolbar { ToolbarItem(placement: .cancellationAction) { Button("Fermer") { dismiss() } } }
        }
    }
}

/// Visite du premier lancement : cinq pages, à revoir depuis les Préférences.
struct WelcomeSheet: View {
    @Environment(\.dismiss) private var dismiss
    @State private var page = 0

    private struct Page {
        let symbol: String
        let title: String
        let text: String
    }

    private let pages: [Page] = [
        Page(symbol: "globe", title: "Peins tout autour de toi",
             text: "La toile est une sphère entière. Fais glisser deux doigts pour regarder autour, pince pour zoomer, « Déplier » pour voir le panorama à plat. Les pinceaux suivent la courbure : pas de couture, pas de pôles déformés."),
        Page(symbol: "sun.max", title: "Une vraie lumière HDR",
             text: "Les couleurs vont au-delà du blanc. Ajoute un soleil, une softbox, un anneau ou un ciel physique dans Lumières : ils restent réglables (EV, température, taille). Les caches noirs retirent la lumière."),
        Page(symbol: "circle.lefthalf.filled", title: "Vérifie l'éclairage",
             text: "L'aperçu d'éclairage montre trois sphères éclairées par ton panorama, l'histogramme en EV et les zones brûlées. Touche le reflet de la sphère chrome pour y placer une lumière. L'aperçu 3D éclaire ton propre modèle."),
        Page(symbol: "film", title: "Anime ton HDRI",
             text: "Ligne de temps, image par image, clés d'opacité, de rotation et de lumière, cycle jour / nuit. Exporte une séquence EXR pour Blender, Maya, Unreal, ou une vidéo 360 et une vidéo plate qui suit ta caméra."),
        Page(symbol: "square.and.arrow.up", title: "Pour ta scène 3D",
             text: "Exporte en EXR 32 bits, HDR ou cubemap avec l'orientation de ton logiciel. Les lumières gardent toute leur puissance. Commence par un exemple depuis la galerie si tu veux voir comment c'est fait."),
    ]

    var body: some View {
        VStack(spacing: 24) {
            TabView(selection: $page) {
                ForEach(pages.indices, id: \.self) { index in
                    let item = pages[index]
                    VStack(spacing: 20) {
                        Image(systemName: item.symbol).font(.system(size: 64)).foregroundStyle(.tint)
                        Text(tr(item.title)).font(.title.weight(.semibold))
                        Text(tr(item.text)).font(.body).multilineTextAlignment(.center).foregroundStyle(.secondary)
                            .frame(maxWidth: 520)
                    }
                    .padding(32)
                    .tag(index)
                }
            }
            .tabViewStyle(.page(indexDisplayMode: .always))
            .indexViewStyle(.page(backgroundDisplayMode: .always))
            HStack {
                Button("Passer") { dismiss() }
                Spacer()
                Button(page == pages.count - 1 ? "Commencer" : "Suivant") {
                    if page == pages.count - 1 { dismiss() } else { withAnimation { page += 1 } }
                }
                .buttonStyle(.borderedProminent)
            }
            .padding(.horizontal, 32)
            .padding(.bottom, 24)
        }
        .frame(minWidth: 560, minHeight: 520)
    }
}
