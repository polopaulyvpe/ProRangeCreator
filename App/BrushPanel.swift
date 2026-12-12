import CoreGraphics
import PRCore
import PRImaging
import SwiftUI

/// Aperçu d'un trait (blanc sur transparent) : la forme ou le dab rond tamponné le long d'une courbe, effilé aux bouts.
@MainActor
enum StrokePreview {
    private static var cache: [String: CGImage] = [:]
    static let width = 280
    static let height = 52

    static func image(id: String, settings: BrushSettings) -> CGImage? {
        if let cached = cache[id] { return cached }
        let image = render(settings)
        cache[id] = image
        return image
    }

    static func cached(_ id: String) -> CGImage? { cache[id] }
    static func store(_ id: String, _ image: CGImage) { cache[id] = image }

    /// Oublie l'aperçu d'un pinceau de « Mes pinceaux » réenregistré sous le même fichier.
    static func forget(file url: URL) {
        cache["mes/\(url.lastPathComponent)"] = nil
    }

    /// Même calcul que la toile (`FlatBrushPainter`), rayon de 15 pixels (22 pour un tampon).
    static func render(_ s: BrushSettings) -> CGImage? {
        FlatBrushPainter.preview(s, width: width, height: height, radiusPixels: s.spacing >= 10 ? 22 : 15)
    }
}

/// Aperçu d'un trait, dessiné hors du fil principal (une case grise le temps du calcul).
struct BrushStrokePreview: View {
    let id: String
    let settings: BrushSettings
    @State private var image: CGImage?

    var body: some View {
        Group {
            if let image {
                Image(decorative: image, scale: 1).resizable().aspectRatio(contentMode: .fit)
            } else {
                RoundedRectangle(cornerRadius: 6).fill(Color.white.opacity(0.06))
                    .aspectRatio(CGFloat(StrokePreview.width) / CGFloat(StrokePreview.height), contentMode: .fit)
            }
        }
        .task(id: id) { image = await StrokePreview.imageAsync(id: id, settings: settings) }
    }
}

/// Une entrée de la bibliothèque (intégrée, de base ou enregistrée).
struct BrushEntry: Identifiable {
    let id: String
    let name: String
    let settings: BrushSettings
    /// Fichier de « Mes pinceaux » (nil pour un pinceau intégré).
    var file: URL? = nil
}

/// Bibliothèque de pinceaux : les jeux en haut, sur deux rangées, et les traits en grille dessous.
struct BrushPanel: View {
    @Bindable var session: CanvasSession
    @State private var category = "Base"
    @State private var saved: [LibraryBrush] = []
    /// Jeux de ProCraft déjà lus (chargés hors du fil principal).
    @State private var procraft: [String: [BrushPreset]] = [:]

    /// Base, puis les jeux de ProCraft (aquarelles d'abord), nos pinceaux du ciel, et « Mes pinceaux ».
    private var categories: [String] {
        var names: [String] = ["Base"]
        names.append(contentsOf: ProCraftLibrary.sets.map { $0.name })
        names.append(contentsOf: BuiltInBrushes.categories)
        names.append("Mes pinceaux")
        return names
    }

    /// Encre : bord net, pointes effilées au début et à la fin, léger lissage, pression douce.
    static var ink: BrushSettings {
        var s = BrushSettings(radiusDegrees: 0.8, hardness: 1, spacing: 0.05, minimumSize: 0.05)
        s.name = "Encre"
        s.taperStartLength = 2
        s.taperEndLength = 3
        s.taperSize = 0.85
        s.streamLine = 0.2
        s.pressureCurve = PressureCurve(points: [[0, 0], [0.4, 0.55], [1, 1]])
        return s
    }

    private var entries: [BrushEntry] {
        switch category {
        case "Base":
            [BrushEntry(id: "base/rond", name: "Rond dur", settings: BrushSettings(radiusDegrees: 2, hardness: 0.9, spacing: 0.12)),
             BrushEntry(id: "base/doux", name: "Aérographe doux", settings: BrushSettings(radiusDegrees: 6, opacity: 0.4, hardness: 0, spacing: 0.1,
                                                                                          pressureAffectsSize: false, pressureAffectsOpacity: true)),
             BrushEntry(id: "base/encre", name: "Encre", settings: Self.ink),
             BrushEntry(id: "base/gomme", name: "Gomme douce", settings: BrushSettings.defaultEraser)]
        case "Mes pinceaux":
            saved.map { BrushEntry(id: "mes/\($0.url.lastPathComponent)", name: $0.preset.name, settings: $0.preset.settings, file: $0.url) }
        default:
            if let set = ProCraftLibrary.sets.first(where: { $0.name == category }) {
                (procraft[set.id] ?? ProCraftLibrary.loaded(set) ?? []).enumerated().map { i, preset in
                    BrushEntry(id: "\(set.id)/\(i)", name: preset.name, settings: preset.settings)
                }
            } else {
                BuiltInBrushes.all.filter { $0.category == category }.map { BrushEntry(id: $0.id, name: $0.name, settings: $0.settings) }
            }
        }
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 14) {
            HStack(spacing: 8) {
                Text("Pinceaux").font(.system(size: 20, weight: .semibold)).foregroundStyle(.white.opacity(0.9))
                Spacer()
                headerButton("Régler", symbol: "slider.horizontal.3") {
                    session.showBrushes = false
                    session.showBrushStudio = true
                }
                headerButton("Importer, enregistrer", symbol: "square.and.arrow.down") {
                    session.showBrushes = false
                    session.showBrushLibrary = true
                }
            }
            categoryStrip
            ScrollView {
                if ProCraftLibrary.sets.contains(where: { $0.name == category }), entries.isEmpty {
                    ProgressView("Chargement des pinceaux…").frame(maxWidth: .infinity).padding(40)
                } else if entries.isEmpty {
                    Text("Aucun pinceau enregistré. « Importer, enregistrer » en ajoute un, ou garde le pinceau actuel.")
                        .font(.callout).foregroundStyle(.white.opacity(0.6)).padding()
                }
                LazyVGrid(columns: Array(repeating: GridItem(.flexible(), spacing: 10), count: 2), spacing: 10) {
                    ForEach(entries) { entry in tile(entry) }
                }
            }
            .id(category)
        }
        .padding(18)
        .frame(width: 560, height: 640)
        .background(DockStyle.background)
        .environment(\.colorScheme, .dark)
        .presentationCompactAdaptation(.popover)
        .onAppear { saved = session.listBrushes() }
        .task(id: category) {
            guard let set = ProCraftLibrary.sets.first(where: { $0.name == category }), procraft[set.id] == nil else { return }
            procraft[set.id] = await ProCraftLibrary.load(set)
        }
    }

    private func headerButton(_ title: String, symbol: String, action: @escaping () -> Void) -> some View {
        Button(action: action) {
            Label(tr(title), systemImage: symbol)
                .font(.system(size: 14, weight: .medium))
                .foregroundStyle(.white)
                .padding(.horizontal, 12)
                .frame(height: 38)
                .background(RoundedRectangle(cornerRadius: 12).fill(Color.white.opacity(0.09)))
                .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
    }

    /// Les jeux sur deux rangées qui défilent ; le bouton de droite les liste tous, pour sauter directement à l'un d'eux.
    private var categoryStrip: some View {
        ScrollViewReader { proxy in
            HStack(spacing: 10) {
                ScrollView(.horizontal, showsIndicators: false) {
                    LazyHGrid(rows: [GridItem(.fixed(38), spacing: 8), GridItem(.fixed(38))], spacing: 8) {
                        ForEach(categories, id: \.self) { name in chip(name).id(name) }
                    }
                }
                Menu {
                    ForEach(categories, id: \.self) { name in
                        Button(tr(name), systemImage: symbol(name)) {
                            category = name
                            withAnimation { proxy.scrollTo(name, anchor: .center) }
                        }
                    }
                } label: {
                    Image(systemName: "list.bullet")
                        .font(.system(size: 18))
                        .foregroundStyle(.white)
                        .frame(width: 46, height: 84)
                        .background(RoundedRectangle(cornerRadius: 12).fill(Color.white.opacity(0.09)))
                }
                .accessibilityLabel(Text(tr("Tous les jeux")))
            }
            .frame(height: 84)
            .onAppear { proxy.scrollTo(category, anchor: .center) }
        }
    }

    private func chip(_ name: String) -> some View {
        let chosen = category == name
        return Button { category = name } label: {
            HStack(spacing: 7) {
                Image(systemName: symbol(name)).font(.system(size: 14))
                Text(tr(name)).font(.system(size: 14, weight: .medium)).lineLimit(1).fixedSize()
            }
            .foregroundStyle(chosen ? DockStyle.background : Color.white.opacity(0.9))
            .padding(.horizontal, 12)
            .frame(height: 38)
            .background(RoundedRectangle(cornerRadius: 12).fill(chosen ? Color.white : Color.white.opacity(0.09)))
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .accessibilityAddTraits(chosen ? .isSelected : [])
    }

    /// Un pinceau : son trait, puis son nom.
    private func tile(_ entry: BrushEntry) -> some View {
        let current = isCurrent(entry)
        return Button { pick(entry) } label: {
            VStack(spacing: 8) {
                BrushStrokePreview(id: entry.id, settings: entry.settings)
                Text(entry.name).font(.system(size: 14)).lineLimit(1)
            }
            .foregroundStyle(.white.opacity(0.9))
            .padding(12)
            .frame(maxWidth: .infinity)
            .background(RoundedRectangle(cornerRadius: 14).fill(Color.white.opacity(current ? 0.18 : 0.05)))
            .overlay(RoundedRectangle(cornerRadius: 14).strokeBorder(Color.white.opacity(current ? 0.95 : 0), lineWidth: 2))
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .contextMenu {
            Button("Régler ce pinceau", systemImage: "slider.horizontal.3") {
                pick(entry)
                session.showBrushes = false
                session.showBrushStudio = true
            }
        }
    }

    private func pick(_ entry: BrushEntry) {
        session.choose(entry.settings, id: entry.id, file: entry.file)
        session.rememberRecentBrush(RecentBrush(id: entry.id, name: entry.name, settings: entry.settings, file: entry.file))
        session.showToast(entry.name)
    }

    private func isCurrent(_ entry: BrushEntry) -> Bool {
        let s = session.settings
        return s.shape == entry.settings.shape && s.grain == entry.settings.grain
            && s.radiusDegrees == entry.settings.radiusDegrees && s.hardness == entry.settings.hardness
    }

    private func symbol(_ category: String) -> String {
        switch category {
        case "Base": "paintbrush.pointed"
        case "Nuages": "cloud"
        case "Ciel nocturne": "moon.stars"
        case "Atmosphère": "sun.haze"
        case "Végétation": "leaf"
        case "Tampons": "seal"
        case let name where name.hasPrefix("Aquarelle"): "drop"
        case let name where ProCraftLibrary.sets.contains(where: { $0.name == name }): "paintbrush"
        default: "folder"
        }
    }
}
