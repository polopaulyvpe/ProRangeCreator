import PRCore
import PRImaging
import PRStorage
import SwiftUI

/// Points de départ : des panoramas peints par des formules (un calque par élément) et deux projets de lumières réglables,
/// plus la visite guidée du premier lancement.
enum ProjectTemplate: Identifiable, Hashable, CaseIterable {
    case scene(ExampleScene)
    case studio, dayNight

    static var allCases: [ProjectTemplate] { ExampleScene.allCases.map(ProjectTemplate.scene) + [.studio, .dayNight] }

    var id: Self { self }

    var label: String {
        switch self {
        case .scene(.dawnLake): tr("Lac de montagne à l'aube")
        case .scene(.aurora): tr("Aurore boréale")
        case .scene(.oceanSunset): tr("Coucher de soleil en mer")
        case .scene(.neonRoom): tr("Pièce au néon")
        case .scene(.ringedPlanet): tr("Planète aux anneaux")
        case .studio: tr("Studio produit")
        case .dayNight: tr("Jour et nuit animés")
        }
    }

    var detail: String {
        switch self {
        case .scene(.dawnLake): tr("Soleil bas en HDR, sommets enneigés et reflets sur l'eau. 5 calques.")
        case .scene(.aurora): tr("Voie lactée, rideaux de lumière, sapins et neige. 4 calques.")
        case .scene(.oceanSunset): tr("Ciel en feu et traînée du soleil sur les vagues. 3 calques.")
        case .scene(.neonRoom): tr("Tubes très lumineux et sol brillant, pour éclairer un objet. 2 calques.")
        case .scene(.ringedPlanet): tr("Dunes sous une géante gazeuse, étoiles en plein jour. 3 calques.")
        case .studio: tr("Fond noir, softbox principale, bande de contre-jour, dégradé du haut et cache. Pour les objets brillants.")
        case .dayNight: tr("Ciel physique qui suit la course du soleil sur 10 s. Export en séquence EXR.")
        }
    }

    /// Lumières du projet, de bas en haut (vide pour une scène peinte).
    var lights: [(light: LightSource, name: String)] {
        let degrees = Double.pi / 180
        switch self {
        case .scene:
            return []
        case .studio:
            var key = LightSource(kind: .rectangle, longitude: -45 * degrees, latitude: 20 * degrees)
            key.size = 50 * degrees
            key.height = 40 * degrees
            key.ev = 3
            var strip = LightPreset.strip.light
            strip.longitude = 135 * degrees
            strip.latitude = 10 * degrees
            strip.ev = 2
            var top = LightPreset.gradientBox.light
            top.longitude = 0
            top.latitude = 75 * degrees
            top.size = 70 * degrees
            top.height = 50 * degrees
            top.ev = 1.5
            var flag = LightPreset.flag.light
            flag.longitude = 45 * degrees
            flag.latitude = 5 * degrees
            return [(key, "Softbox principale"), (strip, "Bande de contre-jour"), (top, "Dégradé du haut"), (flag, "Cache")]
        case .dayNight:
            var sky = LightSource(kind: .sky, longitude: 0, latitude: 40 * degrees)
            sky.turbidity = 3
            return [(sky, "Ciel")]
        }
    }

    /// Ce que montre la carte : la scène elle-même, ou ses lumières sur fond noir.
    var previewLayers: [ExampleLayer] {
        if case .scene(let scene) = self { return scene.layers }
        return lights.map { light, name in
            if light.kind == .sky {
                let sky = PhysicalSky(light)
                return ExampleLayer(name: name) { d, _ in
                    let c = sky.radiance(Vec3(Double(d.x), Double(d.y), Double(d.z)))
                    return SIMD4<Float>(c.x, c.y, c.z, 1)
                }
            }
            let color = light.radiance
            return ExampleLayer(name: name) { d, _ in
                let direction = Vec3(Double(d.x), Double(d.y), Double(d.z))
                let cover = Float(light.coverage(direction))
                let c = color * (cover * Float(light.intensity(direction)))
                return SIMD4<Float>(c.x, c.y, c.z, cover)
            }
        }
    }
}

/// La pile calculée à côté n'est touchée que par la tâche qui la fait, puis remise telle quelle à la session.
private struct ReadyStack: @unchecked Sendable {
    let stack: LayerStack
}

extension CanvasSession {
    /// Nouveau projet préparé à partir d'un exemple. Rend `false` si c'est annulé en route.
    func createProject(from template: ProjectTemplate, progress: @escaping @MainActor (Double) -> Void) async -> Bool {
        switch template {
        case .scene(let scene):
            // Plus haut que 4K, le calcul et la mémoire ne servent à rien : ces scènes n'ont pas plus de détail.
            let width = min(4096, preferences.canvasWidth)
            let names = Dictionary(scene.layers.map { ($0.name, tr($0.name)) }, uniquingKeysWith: { first, _ in first })
            let cancel = CancelFlag()
            let made = await withTaskCancellationHandler {
                await Task.detached(priority: .userInitiated) { () -> ReadyStack? in
                    ExampleRasterizer.stack(scene, width: width, names: { names[$0] ?? $0 }, progress: { value in
                        Task { @MainActor in progress(value) }
                        return !cancel.isCancelled
                    }).map { ReadyStack(stack: $0) }
                }.value
            } onCancel: {
                cancel.cancel()
            }
            guard let made, !Task.isCancelled else { return false }
            newProject()
            replaceStack(made.stack)
            // Un calque vide au-dessus : on peint tout de suite sans abîmer l'exemple.
            if let paint = stack.addLayer(name: tr("Peinture")) {
                structureChanged()
                selectLayer(paint.id)
            }
            showingGallery = false
            scheduleAutosave()
        case .studio:
            createProject(width: preferences.canvasWidth)
            setBackground(encoded: [0, 0, 0])
            for (light, name) in template.lights { addLight(light, name: tr(name)) }
        case .dayNight:
            createProject(width: preferences.canvasWidth)
            for (light, name) in template.lights { addLight(light, name: tr(name)) }
            setFrameCount(240)
            timeline.rangeEnd = 239
            showTimeline = true
            applyDayCycle(DayCycle(), step: 4)
        }
        projectName = template.label
        showLights = false
        return true
    }
}

/// Feuille « Exemples » de la galerie : chaque exemple montre son vrai panorama.
struct TemplatesSheet: View {
    @Bindable var session: CanvasSession
    @Environment(\.dismiss) private var dismiss
    @State private var making: ProjectTemplate?
    @State private var progress = 0.0
    @State private var task: Task<Void, Never>?

    private let columns = [GridItem(.adaptive(minimum: 300), spacing: 18)]

    var body: some View {
        NavigationStack {
            ScrollView {
                LazyVGrid(columns: columns, spacing: 18) {
                    ForEach(ProjectTemplate.allCases) { template in
                        Button { open(template) } label: {
                            TemplateCard(template: template, progress: making == template ? progress : nil)
                        }
                        .buttonStyle(.plain)
                        .disabled(making != nil)
                    }
                }
                .padding(20)
            }
            .navigationTitle("Partir d'un exemple")
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Button(making == nil ? "Fermer" : "Annuler") { dismiss() }
                }
            }
        }
        .presentationSizing(wide: true)
        .interactiveDismissDisabled(making != nil)
        .onDisappear { task?.cancel() }
    }

    private func open(_ template: ProjectTemplate) {
        making = template
        progress = 0
        task = Task {
            if await session.createProject(from: template, progress: { progress = $0 }) { dismiss() }
            making = nil
        }
    }
}

private extension View {
    /// Feuille large quand le système le permet (iPadOS 18).
    @ViewBuilder
    func presentationSizing(wide: Bool) -> some View {
        if #available(iOS 18, *), wide { presentationSizing(.page) } else { self }
    }
}

private struct TemplateCard: View {
    let template: ProjectTemplate
    /// Avancement du calcul, quand cet exemple est en train de s'ouvrir.
    let progress: Double?
    @State private var image: CGImage?

    /// Aperçus gardés tant que l'app tourne : ils ne changent pas.
    @MainActor private static var cache: [ProjectTemplate: CGImage] = [:]

    var body: some View {
        VStack(alignment: .leading, spacing: 8) {
            ZStack {
                Color.black
                if let image {
                    Image(decorative: image, scale: 1).resizable().interpolation(.high)
                } else {
                    ProgressView().tint(.white)
                }
                if let progress {
                    Color.black.opacity(0.5)
                    ProgressView(value: progress).tint(.white).frame(maxWidth: 180)
                }
            }
            .aspectRatio(2, contentMode: .fit)
            .clipShape(RoundedRectangle(cornerRadius: 16))
            Text(template.label).font(.headline)
            Text(template.detail).font(.caption).foregroundStyle(.secondary).multilineTextAlignment(.leading)
        }
        .frame(maxHeight: .infinity, alignment: .top)
        .contentShape(Rectangle())
        .task(id: template) { await load() }
    }

    private func load() async {
        if let ready = Self.cache[template] {
            image = ready
            return
        }
        let layers = template.previewLayers
        let width = 800
        let pixels = await Task.detached(priority: .userInitiated) { ExampleRasterizer.preview(layers, width: width) }.value
        let made = CanvasSession.cgImage(rgba: pixels, width: width, height: width / 2)
        Self.cache[template] = made
        image = made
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
