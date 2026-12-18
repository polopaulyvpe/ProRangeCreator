import CoreGraphics
import PRCore
import PRImaging
import SwiftUI

/// Aperçu d'un trait (blanc sur transparent) : la forme ou le dab rond tamponné le long d'une courbe, effilé aux bouts.
@MainActor
enum StrokePreview {
    private static var cache: [String: CGImage] = [:]
    /// À la taille de la case sur l'écran Retina (deux colonnes dans un panneau de 560 points) : ni flou ni pixels.
    static let width = 600
    static let height = 112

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

    /// Même calcul que la toile (`FlatBrushPainter`), rayon de 32 pixels (46 pour un tampon).
    static func render(_ s: BrushSettings) -> CGImage? {
        FlatBrushPainter.preview(s, width: width, height: height, radiusPixels: radiusPixels(s))
    }

    static func radiusPixels(_ s: BrushSettings) -> Double { s.spacing >= 10 ? 46 : 32 }
}

/// Aperçu d'un trait, dessiné hors du fil principal (une case grise le temps du calcul).
struct BrushStrokePreview: View {
    let id: String
    let settings: BrushSettings
    @State private var image: CGImage?

    var body: some View {
        Group {
            if let image {
                Image(decorative: image, scale: 1).resizable().interpolation(.high).aspectRatio(contentMode: .fit)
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

/// Bibliothèque de pinceaux : les jeux en haut, sur une rangée, et les traits en grille dessous.
/// Elle s'ouvre dès qu'on touche le pinceau ou la gomme, sur le jeu du pinceau en cours ; choisir la referme.
struct BrushPanel: View {
    @Bindable var session: CanvasSession
    @State private var category = BuiltInBrushes.categories[0]
    @State private var saved: [LibraryBrush] = []

    /// Les jeux de l'app (précédés des gommes quand l'outil est la gomme), puis « Mes pinceaux ».
    private var categories: [String] {
        (session.tool == .eraser ? [Self.erasers] : []) + BuiltInBrushes.categories + [Self.mine]
    }

    private static let erasers = "Gommes"
    private static let mine = "Mes pinceaux"

    private var entries: [BrushEntry] {
        switch category {
        case Self.erasers:
            [BrushEntry(id: "gomme/nette", name: "Gomme nette", settings: BrushSettings(radiusDegrees: 2, hardness: 1, spacing: 0.08)),
             BrushEntry(id: "gomme/douce", name: "Gomme douce", settings: BrushSettings.defaultEraser),
             BrushEntry(id: "gomme/fondue", name: "Gomme fondue", settings: BrushSettings(radiusDegrees: 7, opacity: 0.4, hardness: 0, spacing: 0.08,
                                                                                          pressureAffectsSize: false, pressureAffectsOpacity: true))]
        case Self.mine:
            saved.map { BrushEntry(id: "mes/\($0.url.lastPathComponent)", name: $0.preset.name, settings: $0.preset.settings, file: $0.url) }
        default:
            BuiltInBrushes.all.filter { $0.category == category }.map { BrushEntry(id: $0.id, name: $0.name, settings: $0.settings) }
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
                if entries.isEmpty {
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
        .onAppear {
            saved = session.listBrushes()
            category = currentCategory
        }
    }

    private var currentID: String? { session.tool == .eraser ? session.eraserID : session.brushID }

    /// Jeu du pinceau en cours ; à défaut, le premier de la liste.
    private var currentCategory: String {
        let prefix = currentID?.split(separator: "/").first.map(String.init)
        if prefix == "mes" { return Self.mine }
        if let prefix, BuiltInBrushes.categories.contains(prefix) { return prefix }
        return categories[0]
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

    private var categoryStrip: some View {
        ScrollViewReader { proxy in
            ScrollView(.horizontal, showsIndicators: false) {
                HStack(spacing: 8) {
                    ForEach(categories, id: \.self) { name in chip(name).id(name) }
                }
            }
            .frame(height: 42)
            .onChange(of: category) { _, name in withAnimation { proxy.scrollTo(name, anchor: .center) } }
        }
    }

    private func chip(_ name: String) -> some View {
        let chosen = category == name
        return Button { category = name } label: {
            HStack(spacing: 6) {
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
        return Button {
            pick(entry)
            session.showBrushes = false
        } label: {
            VStack(spacing: 8) {
                BrushStrokePreview(id: entry.id, settings: entry.settings)
                Text(entry.file == nil ? tr(entry.name) : entry.name).font(.system(size: 14)).lineLimit(1)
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
        session.showToast(entry.file == nil ? tr(entry.name) : entry.name)
    }

    private func isCurrent(_ entry: BrushEntry) -> Bool { entry.id == currentID }

    private func symbol(_ category: String) -> String {
        switch category {
        case "Aquarelle": "drop"
        case "Dessin": "pencil"
        case "Encre": "pencil.tip"
        case "Huile": "paintbrush.pointed"
        case "Acrylique": "paintbrush"
        case "Ciel": "cloud"
        case "Nature": "leaf"
        case Self.erasers: "eraser"
        default: "folder"
        }
    }
}
