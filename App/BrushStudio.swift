import PRCore
import PRImaging
import simd
import SwiftUI
import UIKit
import UniformTypeIdentifiers

/// Onglets des réglages d'un pinceau : on suit l'ordre du geste, de la pointe à la couleur déposée.
enum StudioGroup: String, CaseIterable, Identifiable {
    case tip, stroke, pencil, deposit, color, sheet

    var id: String { rawValue }

    var label: String {
        switch self {
        case .tip: tr("Pointe")
        case .stroke: tr("Tracé")
        case .pencil: tr("Stylet")
        case .deposit: tr("Dépôt")
        case .color: tr("Couleur")
        case .sheet: tr("Fiche")
        }
    }

    var symbol: String {
        switch self {
        case .tip: "seal"
        case .stroke: "scribble"
        case .pencil: "applepencil"
        case .deposit: "drop"
        case .color: "paintpalette"
        case .sheet: "list.bullet"
        }
    }

    var sections: [StudioSection] {
        switch self {
        case .tip: [.shape, .grain]
        case .stroke: [.spacing, .ends, .steadiness, .variation]
        case .pencil: [.pencil]
        case .deposit: [.medium, .rendering, .wet]
        case .color: [.color]
        case .sheet: [.about, .preview, .limits]
        }
    }
}

/// Blocs de réglages, montrés côte à côte dans leur onglet.
enum StudioSection: String, Identifiable {
    case shape, grain, spacing, ends, steadiness, variation, pencil, medium, rendering, wet, color, about, preview, limits

    var id: String { rawValue }

    var label: String {
        switch self {
        case .shape: tr("Empreinte")
        case .grain: tr("Grain")
        case .spacing: tr("Espacement")
        case .ends: tr("Début et fin du trait")
        case .steadiness: tr("Main plus sûre")
        case .variation: tr("Vitesse et hasard")
        case .pencil: tr("Stylet")
        case .medium: tr("Médium")
        case .rendering: tr("Recouvrement")
        case .wet: tr("Mélange à la toile")
        case .color: tr("Couleur")
        case .about: tr("Identité")
        case .preview: tr("Aperçu")
        case .limits: tr("Limites des jauges")
        }
    }
}

/// Range ses éléments en colonnes, chacun dans la colonne la plus courte. Une colonne reste d'une largeur lisible.
struct ColumnsLayout: Layout {
    var minWidth: CGFloat = 320
    var maxWidth: CGFloat = 460
    var spacing: CGFloat = 18

    private func arrange(_ available: CGFloat, _ subviews: Subviews) -> (frames: [CGRect], height: CGFloat) {
        guard !subviews.isEmpty, available > 0 else { return ([], 0) }
        let fitting = Int((available + spacing) / (minWidth + spacing))
        let count = Swift.max(1, Swift.min(subviews.count, fitting))
        let free = (available - CGFloat(count - 1) * spacing) / CGFloat(count)
        let width = Swift.min(maxWidth, free)
        let used = CGFloat(count) * width + CGFloat(count - 1) * spacing
        let left = Swift.max(0, (available - used) / 2)
        var heights = [CGFloat](repeating: 0, count: count)
        var frames: [CGRect] = []
        for view in subviews {
            let column = heights.indices.min { heights[$0] < heights[$1] } ?? 0
            let size = view.sizeThatFits(ProposedViewSize(width: width, height: nil))
            let x = left + CGFloat(column) * (width + spacing)
            frames.append(CGRect(x: x, y: heights[column], width: width, height: size.height))
            heights[column] += size.height + spacing
        }
        let tallest = heights.max() ?? 0
        return (frames, Swift.max(0, tallest - spacing))
    }

    func sizeThatFits(proposal: ProposedViewSize, subviews: Subviews, cache: inout ()) -> CGSize {
        let proposed = proposal.width ?? minWidth
        let width = proposed.isFinite ? proposed : maxWidth
        return CGSize(width: width, height: arrange(width, subviews).height)
    }

    func placeSubviews(in bounds: CGRect, proposal: ProposedViewSize, subviews: Subviews, cache: inout ()) {
        let frames = arrange(bounds.width, subviews).frames
        for (index, frame) in frames.enumerated() {
            subviews[index].place(at: CGPoint(x: bounds.minX + frame.minX, y: bounds.minY + frame.minY), anchor: .topLeading,
                                  proposal: ProposedViewSize(width: frame.width, height: frame.height))
        }
    }
}

extension CanvasSession {
    /// Image (PNG ou autre) en forme ou grain, sans l'appliquer.
    func loadBrushTexture(_ url: URL, invert: Bool) -> BrushTexture? {
        let access = url.startAccessingSecurityScopedResource()
        defer { if access { url.stopAccessingSecurityScopedResource() } }
        guard let image = try? ImageDecoder.decode(url) else {
            fileMessage = "Image illisible"
            return nil
        }
        return BrushTextureImport.texture(from: image, name: url.deletingPathExtension().lastPathComponent, invert: invert)
    }
}

/// Réglages du pinceau : zone d'essai en haut sur toute la largeur, onglets, puis les blocs de réglages côte à côte.
struct BrushStudioView: View {
    @Bindable var session: CanvasSession
    @Environment(\.dismiss) private var dismiss
    @State private var draft: BrushSettings
    /// Aperçu à taille fixe, calculé à côté (voir `previewSection`).
    @State private var previewImage: CGImage?
    @State private var group: StudioGroup = .tip
    @State private var clearToken = 0
    @State private var importing: (asGrain: Bool, invert: Bool)?
    @State private var showImporter = false
    /// Pinceau double : pendant qu'on règle le secondaire, `draft` est le secondaire et le principal attend ici.
    @State private var parkedPrimary: BrushSettings?
    /// Fichier de « Mes pinceaux » modifié (nil : pinceau intégré, « Enregistrer » en crée un).
    @State private var file: URL?
    @State private var askingCopyName = false
    @State private var copyName = ""

    /// Le pinceau complet (principal avec son secondaire), tel qu'il sera appliqué.
    private var combined: BrushSettings {
        guard var primary = parkedPrimary else { return draft }
        primary.secondary = draft
        return primary
    }

    private func editSecondary(_ secondary: Bool) {
        if secondary, parkedPrimary == nil, let second = draft.secondary {
            parkedPrimary = draft
            draft = second
        } else if !secondary, parkedPrimary != nil {
            draft = combined
            parkedPrimary = nil
        }
    }

    init(session: CanvasSession) {
        self.session = session
        var settings = session.settings
        if settings.grainSource == nil { settings.grainSource = settings.grain }
        _draft = State(initialValue: settings)
        _file = State(initialValue: session.settingsFile)
    }

    /// Change le nom du pinceau complet (le principal, même pendant qu'on règle le secondaire).
    private func rename(_ name: String) {
        if parkedPrimary != nil { parkedPrimary?.name = name } else { draft.name = name }
    }

    /// Enregistre dans le fichier d'origine, ou crée l'entrée de « Mes pinceaux » pour un pinceau intégré.
    private func save() {
        let brush = combined
        let preset = BrushPreset(name: brush.name, settings: brush)
        let saved = if let file { session.overwriteBrush(preset, at: file) } else { session.saveBrush(preset) }
        guard let url = saved else { return }
        file = url
        session.settings = brush
        session.settingsFile = url
        session.showToast("« \(brush.name) » enregistré")
    }

    /// Nouvelle entrée de « Mes pinceaux » sous un autre nom ; l'Atelier continue sur la copie, l'original reste intact.
    private func saveCopy(named name: String) {
        let trimmed = name.trimmingCharacters(in: .whitespaces)
        guard !trimmed.isEmpty else { return }
        rename(trimmed)
        let brush = combined
        guard let url = session.saveBrush(BrushPreset(name: trimmed, settings: brush)) else { return }
        file = url
        session.settings = brush
        session.settingsFile = url
        session.showToast("Copie « \(trimmed) » enregistrée")
    }

    var body: some View {
        GeometryReader { geo in
            VStack(spacing: 0) {
                topBar
                tryout.frame(height: Swift.max(180, geo.size.height * 0.3))
                tabs
                blocks
            }
        }
        .background(DockStyle.background.ignoresSafeArea())
        .environment(\.colorScheme, .dark)
        .fileImporter(isPresented: $showImporter, allowedContentTypes: [.image]) { result in
            guard case .success(let url) = result, let request = importing,
                  let texture = session.loadBrushTexture(url, invert: request.invert) else { return }
            if request.asGrain {
                draft.grainSource = texture
                draft.refreshGrain()
            } else {
                draft.shape = texture
            }
        }
    }

    // MARK: - Disposition

    /// Barre du haut : ce qu'on règle à gauche, quoi en faire à droite.
    private var topBar: some View {
        HStack(spacing: 10) {
            barButton("Fermer sans garder", symbol: "xmark") { dismiss() }
            Text(verbatim: combined.name).font(.system(size: 18, weight: .semibold)).lineLimit(1)
            if draft.secondary != nil || parkedPrimary != nil {
                // Pinceau double : on règle l'un ou l'autre ; la zone d'essai montre toujours les deux ensemble.
                Picker("Pinceau réglé", selection: Binding(get: { parkedPrimary != nil }, set: { editSecondary($0) })) {
                    Text("Principal").tag(false)
                    Text("Secondaire").tag(true)
                }
                .pickerStyle(.segmented)
                .frame(width: 220)
            }
            Spacer(minLength: 0)
            Menu {
                Button(file == nil ? tr("Enregistrer dans Mes pinceaux") : tr("Enregistrer") + " « \(combined.name) »",
                       systemImage: "square.and.arrow.down") { save() }
                Button("Enregistrer une copie…", systemImage: "plus.square.on.square") {
                    copyName = combined.name + " " + tr("copie")
                    askingCopyName = true
                }
            } label: {
                barLabel("Enregistrer", symbol: "square.and.arrow.down", filled: false)
            }
            .alert("Enregistrer une copie", isPresented: $askingCopyName) {
                TextField("Nom du pinceau", text: $copyName)
                Button("Annuler", role: .cancel) {}
                Button("Enregistrer") { saveCopy(named: copyName) }
            } message: {
                Text("La copie rejoint Mes pinceaux ; le pinceau d'origine ne change pas.")
            }
            barButton("Peindre avec", symbol: "paintbrush.pointed", filled: true) {
                session.settings = combined
                session.showToast(combined.name)
                dismiss()
            }
        }
        .foregroundStyle(.white)
        .padding(.horizontal, 18)
        .frame(height: 64)
    }

    private func barButton(_ title: String, symbol: String, filled: Bool = false, action: @escaping () -> Void) -> some View {
        Button(action: action) { barLabel(title, symbol: symbol, filled: filled) }.buttonStyle(.plain)
    }

    private func barLabel(_ title: String, symbol: String, filled: Bool) -> some View {
        Label(tr(title), systemImage: symbol)
            .font(.system(size: 15, weight: filled ? .semibold : .regular))
            .lineLimit(1)
            .foregroundStyle(filled ? DockStyle.background : Color.white)
            .padding(.horizontal, 14)
            .frame(height: 44)
            .background(RoundedRectangle(cornerRadius: 13).fill(filled ? Color.white : Color.white.opacity(0.09)))
            .contentShape(Rectangle())
    }

    /// Zone d'essai sur toute la largeur : on y trace pendant qu'on règle.
    private var tryout: some View {
        BrushPadView(settings: combined, clearToken: clearToken)
            .clipShape(RoundedRectangle(cornerRadius: 18))
            .overlay(RoundedRectangle(cornerRadius: 18).strokeBorder(Color.white.opacity(0.14)))
            .overlay(alignment: .topLeading) {
                Text("Trace ici pour essayer").font(.system(size: 13)).foregroundStyle(.white.opacity(0.5))
                    .padding(14)
                    .allowsHitTesting(false)
            }
            .overlay(alignment: .topTrailing) {
                Button { clearToken += 1 } label: {
                    Label("Vider", systemImage: "eraser")
                        .font(.system(size: 14))
                        .foregroundStyle(.white)
                        .padding(.horizontal, 12)
                        .frame(height: 40)
                        .background(RoundedRectangle(cornerRadius: 12).fill(DockStyle.background.opacity(0.85)))
                }
                .buttonStyle(.plain)
                .padding(10)
            }
            .padding(.horizontal, 18)
    }

    private var tabs: some View {
        HStack(spacing: 6) {
            ForEach(StudioGroup.allCases) { item in
                let chosen = group == item
                Button { group = item } label: {
                    VStack(spacing: 3) {
                        Image(systemName: item.symbol).font(.system(size: 18)).frame(height: 22)
                        Text(item.label).font(.system(size: 13, weight: .medium)).lineLimit(1)
                    }
                    .foregroundStyle(chosen ? DockStyle.background : Color.white.opacity(0.9))
                    .frame(maxWidth: 150)
                    .frame(height: 54)
                    .background(RoundedRectangle(cornerRadius: 14).fill(chosen ? Color.white : Color.white.opacity(0.07)))
                    .contentShape(Rectangle())
                }
                .buttonStyle(.plain)
                .accessibilityAddTraits(chosen ? .isSelected : [])
            }
        }
        .padding(.horizontal, 18)
        .padding(.vertical, 14)
    }

    /// Un onglet d'un seul bloc étale ses cartes ; sinon chaque bloc garde son titre.
    private var blocks: some View {
        ScrollView {
            ColumnsLayout {
                if group.sections.count == 1 {
                    content(group.sections[0])
                } else {
                    ForEach(group.sections) { section in
                        VStack(alignment: .leading, spacing: 10) {
                            Text(section.label).font(.system(size: 15, weight: .semibold)).foregroundStyle(.white.opacity(0.65))
                            content(section)
                        }
                    }
                }
            }
            .padding(.horizontal, 18)
            .padding(.bottom, 24)
        }
        .id(group)
    }

    // MARK: - Blocs

    @ViewBuilder private func content(_ section: StudioSection) -> some View {
        switch section {
        case .shape: shape
        case .grain: grain
        case .spacing: strokePath
        case .ends: taper
        case .steadiness: stabilization
        case .variation: dynamics
        case .pencil: pencil
        case .medium: mediumSettings
        case .rendering: rendering
        case .wet: wetMix
        case .color: colorDynamics
        case .about: about
        case .preview: previewSection
        case .limits: properties
        }
    }

    /// Choix du médium : l'aquarelle passe par la force du pigment, les autres par `paintMedium`.
    private var mediumChoice: Binding<PaintMedium> {
        Binding(get: { draft.medium }, set: { choice in
            if choice == .watercolor {
                draft.paintMedium = .none
                if draft.waterStrength <= 0 { draft.waterStrength = 0.7 }
            } else {
                draft.waterStrength = 0
                draft.paintMedium = choice
            }
        })
    }

    private var mediumSettings: some View {
        Group {
            StudioCard {
                Picker("Médium", selection: mediumChoice) {
                    ForEach(PaintMedium.allCases, id: \.self) { Text($0.label).tag($0) }
                }
                .pickerStyle(.segmented)
                Text(mediumExplanation).font(.caption).foregroundStyle(.white.opacity(0.5))
            }
            switch draft.medium {
            case .watercolor:
                StudioCard {
                    StudioSlider("Étalement dans le mouillé", value: $draft.waterSpread, range: 0...1)
                    StudioSlider("Séchage", value: $draft.waterDryTime, range: 0...120) { String(format: tr("%.0f s"), $0) }
                    StudioSlider("Coulures", value: $draft.drips, range: 0...1)
                    Text("Une touche posée sur une zone encore mouillée s'y étale en franges et s'y fond ; les couleurs se mélangent comme des pigments (bleu et jaune donnent du vert). Sur un lavis presque sec, l'eau repousse le pigment en auréole.")
                        .font(.caption).foregroundStyle(.white.opacity(0.5))
                }
            case .oil, .acrylic:
                StudioCard {
                    StudioSlider("Épaisseur", value: $draft.paintBody, range: 0.2...3) { String(format: tr("× %.1f"), $0) }
                    StudioSlider("Charge du pinceau", value: $draft.paintLoadLength, range: 2...60) { String(format: tr("%.0f rayons"), $0) }
                    StudioSlider("Mélange au frais", value: $draft.paintPickup, range: 0...1)
                    StudioSlider("Séchage", value: $draft.paintDryTime, range: 0...3600) { String(format: tr("%.0f s"), $0) }
                    StudioSlider("Coulures", value: $draft.drips, range: 0...1)
                }
                StudioCard {
                    Text("Poils").font(.headline)
                    StudioSlider("Nombre de touffes", value: $draft.paintBristles, range: 0...48) { $0 < 2 ? tr("Rond lisse") : String(format: "%.0f", $0) }
                    StudioSlider("Marque des poils", value: $draft.paintBristleStrength, range: 0...1)
                    Toggle("Brosse plate", isOn: $draft.paintFlatBrush)
                    StudioSlider("Relief", value: $draft.paintRelief, range: 0...1)
                    StudioSlider("Brillant", value: $draft.paintGloss, range: 0...1)
                }
                StudioCard {
                    Text("Toile").font(.headline)
                    StudioSlider("Trame", value: $draft.paintCanvasDegrees, range: 0.05...1.5) { String(format: tr("%.2f°"), $0) }
                    StudioSlider("Relief de la toile", value: $draft.paintCanvasDepth, range: 0...1)
                }
            case .graphite:
                StudioCard {
                    StudioSlider("Mine (dure à tendre)", value: $draft.graphiteGrade, range: 0...1) { graphiteGradeLabel($0) }
                    StudioSlider("Grain du papier", value: $draft.graphiteToothDegrees, range: 0.02...0.5) { String(format: tr("%.2f°"), $0) }
                    Text("La mine accroche d'abord le haut du grain du papier ; appuyer ou repasser remplit les creux. Une mine dure ne fonce jamais autant qu'une tendre, et le noir brille un peu.")
                        .font(.caption).foregroundStyle(.white.opacity(0.5))
                }
            case .none:
                EmptyView()
            }
        }
    }

    private var mediumExplanation: String {
        switch draft.medium {
        case .none: tr("Pinceau numérique : la couleur se pose telle quelle.")
        case .watercolor: tr("Pigment dans l'eau : transparent, il fonce en séchant au bord et s'accumule par couches.")
        case .oil: tr("Pâte épaisse et lente à sécher : chaque poil laisse un sillon, et le pinceau ramasse la peinture fraîche qu'il traverse.")
        case .acrylic: tr("Pâte couvrante qui sèche vite : le trait se casse sur la trame de la toile quand le pinceau se vide.")
        case .graphite: tr("Mine de crayon : grise et brillante, elle prend le grain du papier.")
        }
    }

    private func graphiteGradeLabel(_ grade: Double) -> String {
        let names = ["4H", "2H", "H", "HB", "B", "2B", "4B", "6B", "8B"]
        return names[min(names.count - 1, max(0, Int((grade * Double(names.count - 1)).rounded())))]
    }

    private var rendering: some View {
        Group {
            StudioCard {
                Text("Quand le trait repasse sur lui-même").font(.headline)
                Picker("Recouvrement", selection: $draft.rendering) {
                    ForEach(BrushRendering.allCases, id: \.self) { Text($0.label).tag($0) }
                }
                .pickerStyle(.inline)
                .labelsHidden()
                Text("Voile : un trait ne fonce pas là où il repasse sur lui-même. Couches : il s'accumule.")
                    .font(.caption).foregroundStyle(.white.opacity(0.5))
            }
            StudioCard {
                StudioSlider("Flux", value: $draft.flow, range: 0...1)
                Text("Part de l'opacité posée à chaque tampon : en dessous du maximum, le trait monte progressivement.")
                    .font(.caption).foregroundStyle(.white.opacity(0.5))
            }
            if draft.isWatercolor {
                StudioCard {
                    Text("Aquarelle").font(.headline)
                    StudioSlider("Pigment", value: $draft.waterStrength, range: 0.01...1)
                    Text("Le trait est une tache d'eau : le pigment va au bord, se dépose dans le papier et ne se répète jamais.")
                        .font(.caption).foregroundStyle(.white.opacity(0.5))
                    Group {
                        StudioSlider("Bord foncé", value: $draft.waterEdge, range: 0...1)
                        StudioSlider("Contour irrégulier", value: $draft.waterWobble, range: 0...1)
                        StudioSlider("Papier mouillé", value: $draft.waterSoftness, range: 0...1)
                        StudioSlider("Pigment promené par l'eau", value: $draft.waterFlow, range: 0...1)
                        StudioSlider("Auréoles", value: $draft.waterBlooms, range: 0...1)
                        StudioSlider("Granulation", value: $draft.waterGranulation, range: 0...1)
                        StudioSlider("Pinceau sec", value: $draft.waterDryness, range: 0...1)
                    }
                }
            }
            StudioCard {
                StudioSlider("Bords humides", value: $draft.wetEdges, range: 0...1)
                Text("Le bord du trait ressort plus foncé que son centre, comme une aquarelle qui sèche.")
                    .font(.caption).foregroundStyle(.white.opacity(0.5))
            }
            StudioCard {
                Toggle("Foncer la peinture dessous", isOn: $draft.multiplyBlend)
                Text("La couleur fonce la peinture déjà posée au lieu de la couvrir, comme de l'encre ou de l'aquarelle. Sur une zone vide, rien ne change.")
                    .font(.caption).foregroundStyle(.white.opacity(0.5))
            }
            if parkedPrimary == nil {
                StudioCard {
                    Text("Pinceau double").font(.headline)
                    if draft.secondary != nil {
                        Picker("Combinaison", selection: $draft.dualBlendMode) {
                            ForEach(DualBlendMode.allCases, id: \.self) { Text($0.label).tag($0) }
                        }
                        StudioSlider("Taille du secondaire", value: $draft.secondaryScale, range: 0.1...4) { String(format: tr("× %.2f"), $0) }
                        Button("Retirer le pinceau secondaire", role: .destructive) { draft.secondary = nil }
                    } else {
                        Button("Ajouter un pinceau secondaire") {
                            var second = draft
                            second.secondaryBrushes = []
                            draft.secondary = second
                            draft.dualBlendMode = .multiply
                            draft.secondaryScale = 1
                        }
                        Text("Un second pinceau dont la couverture se combine à celle du premier (texture, bords cassés…).")
                            .font(.caption).foregroundStyle(.white.opacity(0.5))
                    }
                }
            }
        }
    }

    private var wetMix: some View {
        Group {
            StudioCard {
                StudioSlider("Eau", value: $draft.wetDilution, range: 0...1)
                StudioSlider("Réserve de peinture", value: $draft.wetCharge, range: 0...1)
                StudioSlider("Adhérence", value: $draft.wetAttack, range: 0...1)
                StudioSlider("Entraînement", value: $draft.wetPull, range: 0...1)
                StudioSlider("Marque du grain", value: $draft.wetGrade, range: 0...1)
                StudioSlider("Flou", value: $draft.wetBlur, range: 0...1)
                StudioSlider("Variation du flou", value: $draft.wetBlurJitter, range: 0...1)
                StudioSlider("Variation de l'eau", value: $draft.wetnessJitter, range: 0...1)
            }
            StudioCard {
                Text("Le pinceau se mélange à la peinture déjà posée sur le calque : l'eau l'éclaircit et lui fait prendre la couleur de la toile, l'entraînement traîne cette couleur, la réserve fixe la longueur avant que le pinceau soit vide (lever le stylet le recharge). Sans eau ni flou, les autres réglages n'ont aucun effet. La zone d'essai ne montre pas le mélange : essaie sur la toile.")
                    .font(.caption).foregroundStyle(.white.opacity(0.5))
            }
        }
    }

    private var colorDynamics: some View {
        Group {
            StudioCard {
                Text("Variation par tampon").font(.headline)
                StudioSlider("Teinte", value: $draft.stampHueJitter, range: 0...1)
                StudioSlider("Saturation", value: $draft.stampSaturationJitter, range: 0...1)
                StudioSlider("Éclaircir", value: $draft.stampLightnessJitter, range: 0...1)
                StudioSlider("Assombrir", value: $draft.stampDarknessJitter, range: 0...1)
                StudioSlider("Couleur secondaire", value: $draft.stampSecondaryJitter, range: 0...1)
            }
            StudioCard {
                Text("Variation par trait").font(.headline)
                StudioSlider("Teinte", value: $draft.strokeHueJitter, range: 0...1)
                StudioSlider("Saturation", value: $draft.strokeSaturationJitter, range: 0...1)
                StudioSlider("Éclaircir", value: $draft.strokeLightnessJitter, range: 0...1)
                StudioSlider("Assombrir", value: $draft.strokeDarknessJitter, range: 0...1)
                StudioSlider("Couleur secondaire", value: $draft.strokeSecondaryJitter, range: 0...1)
            }
            StudioCard {
                Text("Pression").font(.headline)
                StudioSlider("Teinte", value: $draft.pressureHue, range: 0...1)
                StudioSlider("Saturation", value: $draft.pressureSaturation, range: 0...1)
                StudioSlider("Luminosité", value: $draft.pressureBrightness, range: 0...1)
                StudioSlider("Couleur secondaire", value: $draft.pressureSecondary, range: 0...1)
            }
            StudioCard {
                Text("Inclinaison").font(.headline)
                StudioSlider("Teinte", value: $draft.tiltHue, range: 0...1)
                StudioSlider("Saturation", value: $draft.tiltSaturation, range: 0...1)
                StudioSlider("Luminosité", value: $draft.tiltBrightness, range: 0...1)
                StudioSlider("Couleur secondaire", value: $draft.tiltSecondary, range: 0...1)
                Text("La couleur secondaire se choisit dans le panneau Couleur. L'aperçu montre la forme du trait, pas ses couleurs.")
                    .font(.caption).foregroundStyle(.white.opacity(0.5))
            }
        }
    }

    private var taper: some View {
        StudioCard {
            StudioSlider("Longueur au début", value: $draft.taperStartLength, range: 0...10) { $0 == 0 ? "Aucune" : String(format: tr("%.1f ⌀"), $0) }
            StudioSlider("Longueur à la fin", value: $draft.taperEndLength, range: 0...10) { $0 == 0 ? "Aucune" : String(format: tr("%.1f ⌀"), $0) }
            StudioSlider("Taille", value: $draft.taperSize, range: 0...1)
            StudioSlider("Opacité", value: $draft.taperOpacity, range: 0...1)
            Text("La fin du trait s'affine au lever du stylet : le trait est alors repeint avec sa pointe.")
                .font(.caption).foregroundStyle(.white.opacity(0.5))
        }
    }

    private var shape: some View {
        Group {
            StudioCard {
                HStack {
                    if let texture = draft.shape { TexturePreview(texture: texture).frame(width: 90, height: 90) }
                    VStack(alignment: .leading, spacing: 8) {
                        Text(draft.shape?.name ?? "Ronde (dureté)").font(.headline)
                        Button("Importer une image…") { importing = (false, false); showImporter = true }
                        Button("Importer, inversée…") { importing = (false, true); showImporter = true }
                        if draft.shape != nil { Button("Retirer", role: .destructive) { draft.shape = nil } }
                    }
                }
                if draft.shape == nil {
                    StudioSlider("Dureté", value: $draft.hardness, range: 0...1)
                }
            }
            StudioCard {
                StudioSlider("Angle", value: $draft.shapeRotationDegrees, range: -180...180) { "\(Int($0))°" }
                Toggle("Suit la direction du trait", isOn: $draft.followStroke)
                StudioSlider("Dispersion", value: $draft.rotationJitter, range: 0...Double.pi) { "±\(Int($0 * 180 / .pi))°" }
                Toggle("Angle de départ aléatoire", isOn: $draft.randomizeRotation)
                Toggle("Retournement aléatoire", isOn: $draft.randomFlip)
            }
            StudioCard {
                StudioSlider("Nombre", value: Binding(get: { Double(draft.stampCount) }, set: { draft.stampCount = Int($0.rounded()) }),
                             range: 1...16) { "\(Int($0))" }
                StudioSlider("Variation du nombre", value: $draft.stampCountJitter, range: 0...1)
                StudioSlider("Rondeur", value: $draft.shapeRoundness, range: 0.05...1)
                StudioSlider("Variation de rondeur verticale", value: $draft.roundnessJitter, range: 0...1)
                StudioSlider("Variation de rondeur horizontale", value: $draft.roundnessJitterX, range: 0...1)
            }
        }
    }

    private var grain: some View {
        Group {
            StudioCard {
                HStack {
                    if let texture = draft.grain { TexturePreview(texture: texture).frame(width: 90, height: 90) }
                    VStack(alignment: .leading, spacing: 8) {
                        Text(draft.grainSource?.name ?? "Aucun grain").font(.headline)
                        Button("Importer une image…") { importing = (true, false); showImporter = true }
                        if draft.grainSource != nil {
                            Button("Retirer", role: .destructive) {
                                draft.grainSource = nil
                                draft.grain = nil
                            }
                        }
                    }
                }
                Picker("Comportement", selection: $draft.grainMoving) {
                    Text("Avec le pinceau").tag(true)
                    Text("Sur la toile").tag(false)
                }
                .pickerStyle(.segmented)
                if draft.grainMoving {
                    StudioSlider("Mouvement", value: $draft.grainMovement, range: 0...1) { v in
                        v <= 0 ? tr("Entraîné") : v >= 1 ? tr("Posé") : "\(Int((v * 100).rounded())) %"
                    }
                }
            }
            StudioCard {
                StudioSlider("Échelle", value: $draft.grainScaleDegrees, range: 0.2...30) { String(format: tr("%.1f°"), $0) }
                StudioSlider("Rotation", value: $draft.grainRotationDegrees, range: -180...180) { "\(Int($0))°" }
                StudioSlider("Profondeur", value: $draft.grainDepth, range: 0...1)
                StudioSlider("Profondeur minimale", value: $draft.grainDepthMinimum, range: 0...1)
                StudioSlider("Variation de profondeur", value: $draft.grainDepthJitter, range: 0...1)
                Toggle("Décalage aléatoire", isOn: $draft.grainOffsetJitter)
                Picker("Mode de fusion", selection: $draft.grainBlendMode) {
                    ForEach(DualBlendMode.allCases, id: \.self) { Text($0.label).tag($0) }
                }
            }
            StudioCard {
                StudioSlider("Contraste", value: $draft.grainContrast, range: -1...1, signed: true)
                StudioSlider("Luminosité", value: $draft.grainBrightness, range: -1...1, signed: true)
                Toggle("Inverser", isOn: $draft.grainInverted)
            }
            .onChange(of: draft.grainContrast) { draft.refreshGrain() }
            .onChange(of: draft.grainBrightness) { draft.refreshGrain() }
            .onChange(of: draft.grainInverted) { draft.refreshGrain() }
        }
    }

    private var strokePath: some View {
        StudioCard {
            StudioSlider("Espacement", value: $draft.spacing, range: 0.02...4) { "\(Int($0 * 50)) %" }
            StudioSlider("Variation d'espacement", value: $draft.spacingJitter, range: 0...1)
            StudioSlider("Dispersion latérale", value: $draft.scatter, range: 0...2)
            StudioSlider("Variation linéaire", value: $draft.longitudinalJitter, range: 0...2)
        }
    }

    private var stabilization: some View {
        Group {
            StudioCard {
                Text("Lissage").font(.headline)
                StudioSlider("Quantité", value: $draft.streamLine, range: 0...1)
                Text("Le trait suit la main avec un léger retard, ce qui lisse les courbes ; il rattrape la main au lever du stylet.")
                    .font(.caption).foregroundStyle(.white.opacity(0.5))
            }
            StudioCard {
                Text("Moyenne").font(.headline)
                StudioSlider("Quantité", value: $draft.stabilization, range: 0...1)
                Text("Moyenne des derniers points : gomme les tremblements, surtout quand on trace lentement.")
                    .font(.caption).foregroundStyle(.white.opacity(0.5))
            }
            StudioCard {
                Text("Anti-tremblement").font(.headline)
                StudioSlider("Quantité", value: $draft.motionFiltering, range: 0...1)
                Text("Ignore les petits écarts de la main autour du trait.")
                    .font(.caption).foregroundStyle(.white.opacity(0.5))
            }
            StudioCard {
                Text("Pression").font(.headline)
                StudioSlider("Lissage", value: $draft.pressureSmoothing, range: 0...1)
            }
        }
    }

    private var dynamics: some View {
        Group {
            StudioCard {
                StudioSlider("Vitesse → taille", value: $draft.speedSize, range: -1...1, signed: true)
                StudioSlider("Vitesse → opacité", value: $draft.speedOpacity, range: -1...1, signed: true)
                StudioSlider("Vitesse → espacement", value: $draft.speedSpacing, range: 0...1)
            }
            StudioCard {
                StudioSlider("Variation de taille", value: $draft.sizeJitter, range: 0...1)
                StudioSlider("Variation d'opacité", value: $draft.opacityJitter, range: 0...1)
            }
        }
    }

    private var pencil: some View {
        Group {
            StudioCard {
                Text("Courbe de pression").font(.headline)
                PressureCurveEditor(curve: $draft.pressureCurve)
                    .frame(height: 220)
                Button("Réinitialiser la courbe") { draft.pressureCurve = .linear }
                    .disabled(draft.pressureCurve.isLinear)
                Text("Glisse un point pour le déplacer ; touche la grille pour en ajouter un.")
                    .font(.caption).foregroundStyle(.white.opacity(0.5))
            }
            StudioCard {
                Text("Pression").font(.headline)
                StudioSlider("Taille", value: Binding(get: { draft.pressureAffectsSize ? draft.pressureSizeAmount : 0 },
                                                      set: { draft.pressureSizeAmount = $0; draft.pressureAffectsSize = $0 > 0 }),
                             range: 0...1)
                StudioSlider("Taille minimale", value: $draft.minimumSize, range: 0...1)
                StudioSlider("Opacité", value: Binding(get: { draft.pressureAffectsOpacity ? draft.pressureOpacityAmount : 0 },
                                                         set: { draft.pressureOpacityAmount = $0; draft.pressureAffectsOpacity = $0 > 0 }),
                             range: 0...1)
                StudioSlider("Flux", value: $draft.pressureFlowAmount, range: 0...1)
            }
            StudioCard {
                Text("Inclinaison").font(.headline)
                StudioSlider("Angle", value: $draft.tiltAngleDegrees, range: 0...89) { "\(Int($0))°" }
                StudioSlider("Opacité", value: $draft.tiltOpacity, range: 0...1)
                StudioSlider("Taille", value: $draft.tiltSize, range: 0...2)
                StudioSlider("Dégradé", value: $draft.tiltGradation, range: 0...1)
                StudioSlider("Diffusion", value: $draft.tiltBleed, range: 0...1)
                StudioSlider("Rondeur", value: $draft.tiltRoundness, range: 0...1)
            }
            StudioCard {
                Text("Pression (forme)").font(.headline)
                StudioSlider("Diffusion", value: $draft.pressureBleed, range: 0...1)
                StudioSlider("Rondeur", value: $draft.pressureRoundness, range: 0...1)
                Toggle("La forme suit l'azimut du Pencil", isOn: $draft.azimuthRotation)
                Text("Azimut : la forme tourne avec la direction vers laquelle penche le Pencil (au doigt, la rotation habituelle). Rondeur : la forme s'écrase à pression légère ou Pencil couché (formes importées seulement). Diffusion : bord adouci et grain plus marqué.")
                    .font(.caption).foregroundStyle(.white.opacity(0.5))
            }
        }
    }

    private var properties: some View {
        StudioCard {
            StudioSlider("Taille maximale", value: $draft.maxSizeDegrees, range: 1...60) { String(format: tr("%.1f°"), $0) }
            StudioSlider("Taille minimale", value: $draft.minSizeDegrees, range: 0.05...10) { String(format: tr("%.2f°"), $0) }
            StudioSlider("Opacité maximale", value: $draft.maxOpacity, range: 0.05...1)
            StudioSlider("Opacité minimale", value: $draft.minOpacity, range: 0...1)
            Text("Valeurs entre lesquelles la jauge de la toile se déplace.")
                .font(.caption).foregroundStyle(.white.opacity(0.5))
        }
        .onChange(of: draft.maxSizeDegrees) { draft.radiusDegrees = min(draft.radiusDegrees, draft.maxSizeDegrees) }
        .onChange(of: draft.maxOpacity) { draft.opacity = min(draft.opacity, draft.maxOpacity) }
    }

    private var previewSection: some View {
        StudioCard {
            Group {
                if let previewImage {
                    Image(decorative: previewImage, scale: 1).resizable().interpolation(.high).aspectRatio(contentMode: .fit)
                } else {
                    Color.clear.aspectRatio(2.5, contentMode: .fit)
                }
            }
            // Net sur l'écran Retina, et calculé à côté juste après le dernier réglage : le curseur reste fluide.
            .task(id: draft) {
                try? await Task.sleep(for: .milliseconds(60))
                guard !Task.isCancelled else { return }
                let settings = draft
                let made = await Task.detached(priority: .userInitiated) {
                    FlatBrushPainter.preview(settings, width: 600, height: 240, radiusPixels: 48).map { PreviewImage(image: $0) }
                }.value
                if !Task.isCancelled, let made { previewImage = made.image }
            }
            Text("Aperçu à taille fixe ; la zone d'essai montre la taille réelle.")
                .font(.caption).foregroundStyle(.white.opacity(0.5))
        }
    }

    private var about: some View {
        Group {
            StudioCard {
                TextField("Nom du pinceau", text: $draft.name).font(.title3)
                TextField("Auteur", text: $draft.author)
            }
            StudioCard {
                Button("Garder cette version") {
                    session.brushResetPoints[combined.name] = BrushResetPoint(settings: combined, date: Date())
                }
                if let point = session.brushResetPoints[combined.name] {
                    Button("Revenir à la version gardée") {
                        parkedPrimary = nil
                        draft = point.settings
                    }
                    Text("Version gardée le \(point.date.formatted(date: .numeric, time: .shortened))")
                        .font(.caption).foregroundStyle(.white.opacity(0.6))
                }
            }
            StudioCard {
                Button(file == nil ? "Enregistrer dans Mes pinceaux" : "Enregistrer « \(combined.name) »",
                       systemImage: "square.and.arrow.down") { save() }
                Button("Enregistrer une copie…", systemImage: "plus.square.on.square") {
                    copyName = "\(combined.name) copie"
                    askingCopyName = true
                }
                Text(file == nil ? "Pinceau intégré : « Enregistrer » le copie dans Mes pinceaux."
                                 : "« Enregistrer » remplace ce pinceau dans Mes pinceaux (renommé si le nom a changé).")
                    .font(.caption).foregroundStyle(.white.opacity(0.6))
            }
        }
    }

}

/// Version gardée d'un pinceau (réglages et date).
struct BrushResetPoint {
    let settings: BrushSettings
    let date: Date
}

/// Carte sombre qui regroupe des réglages.
struct StudioCard<Content: View>: View {
    @ViewBuilder let content: Content

    var body: some View {
        VStack(alignment: .leading, spacing: 12) { content }
            .padding(16)
            .frame(maxWidth: .infinity, alignment: .leading)
            .background(RoundedRectangle(cornerRadius: 16).fill(Color.white.opacity(0.06)))
            .foregroundStyle(.white.opacity(0.85))
    }
}

/// Curseur de l'Atelier : nom à gauche, valeur à droite, glissière dessous.
struct StudioSlider: View {
    let title: String
    @Binding var value: Double
    let range: ClosedRange<Double>
    let format: (Double) -> String

    init(_ title: String, value: Binding<Double>, range: ClosedRange<Double>, signed: Bool = false,
         format: ((Double) -> String)? = nil) {
        self.title = title
        _value = value
        self.range = range
        self.format = format ?? { v in
            let percent = Int((v * 100).rounded())
            if signed { return percent > 0 ? "+\(percent) %" : "\(percent) %" }
            return percent == 0 ? "Aucun" : percent == 100 ? "Max" : "\(percent) %"
        }
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 4) {
            HStack {
                Text(tr(title))
                Spacer()
                Text(format(value)).monospacedDigit().foregroundStyle(.white.opacity(0.6))
            }
            .font(.system(size: 16))
            Slider(value: $value, in: range)
        }
    }
}

/// Éditeur de courbe de pression : pression du Pencil en abscisse, effet en ordonnée.
/// On glisse le point le plus proche ; une touche loin de tout point en ajoute un ; les extrémités restent en x = 0 et x = 1.
struct PressureCurveEditor: View {
    @Binding var curve: PressureCurve
    @State private var dragged: Int?

    var body: some View {
        GeometryReader { geo in
            let size = geo.size
            let points = curve.points
            let position: (SIMD2<Double>) -> CGPoint = { p in
                CGPoint(x: CGFloat(p.x) * size.width, y: CGFloat(1 - p.y) * size.height)
            }
            ZStack {
                Path { path in
                    for i in 1..<4 {
                        let x = size.width * CGFloat(i) / 4, y = size.height * CGFloat(i) / 4
                        path.move(to: CGPoint(x: x, y: 0))
                        path.addLine(to: CGPoint(x: x, y: size.height))
                        path.move(to: CGPoint(x: 0, y: y))
                        path.addLine(to: CGPoint(x: size.width, y: y))
                    }
                }
                .stroke(Color.white.opacity(0.08))
                Path { path in
                    let steps = 64
                    for i in 0...steps {
                        let x = Double(i) / Double(steps)
                        let p = position([x, curve.value(x)])
                        if i == 0 { path.move(to: p) } else { path.addLine(to: p) }
                    }
                }
                .stroke(Color.white.opacity(0.8), lineWidth: 2)
                ForEach(points.indices, id: \.self) { i in
                    Circle().fill(Color.accentColor).frame(width: 14, height: 14).position(position(points[i]))
                }
            }
            .contentShape(Rectangle())
            .gesture(DragGesture(minimumDistance: 0).onChanged { value in
                let fx = Double(value.location.x / size.width)
                let fy = Double(1 - value.location.y / size.height)
                let p = SIMD2<Double>(min(1, max(0, fx)), min(1, max(0, fy)))
                var list = curve.points
                if dragged == nil {
                    let nearest = list.indices.min { simd_distance(list[$0], p) < simd_distance(list[$1], p) }!
                    if simd_distance(list[nearest], p) < 0.08 {
                        dragged = nearest
                    } else {
                        list.append(p)
                        curve = PressureCurve(points: list)
                        dragged = curve.points.firstIndex { simd_distance($0, p) < 1e-9 }
                        return
                    }
                }
                guard let index = dragged, index < list.count else { return }
                // Extrémités : seule la hauteur bouge. Points intérieurs : gardés entre leurs voisins.
                var moved = p
                if index == 0 { moved.x = 0 } else if index == list.count - 1 { moved.x = 1 } else {
                    moved.x = min(list[index + 1].x - 0.01, max(list[index - 1].x + 0.01, p.x))
                }
                list[index] = moved
                curve = PressureCurve(points: list)
            }.onEnded { _ in dragged = nil })
        }
        .background(RoundedRectangle(cornerRadius: 10).fill(Color.black.opacity(0.25)))
    }
}

// MARK: - Bloc à dessin

/// Bloc à dessin de l'Atelier : on y essaie le pinceau en cours de réglage (Pencil ou doigt, pression et inclinaison).
struct BrushPadView: UIViewRepresentable {
    let settings: BrushSettings
    let clearToken: Int

    func makeUIView(context: Context) -> BrushPadUIView { BrushPadUIView() }

    func updateUIView(_ view: BrushPadUIView, context: Context) {
        view.settings = settings
        if view.clearToken != clearToken {
            view.clearToken = clearToken
            view.clear()
        }
    }
}

final class BrushPadUIView: UIView {
    var settings = BrushSettings.defaultBrush {
        didSet { painter?.settings = settings }
    }
    var clearToken = 0
    private var painter: FlatBrushPainter?
    /// Le bloc est peint à demi-résolution puis agrandi : assez fin pour juger, assez léger pour suivre le Pencil.
    private let scale: CGFloat = 0.5
    /// Échelle : 4 pixels du bloc par degré de pinceau.
    private let pixelsPerRadian = 4 * 180 / Double.pi

    override init(frame: CGRect) {
        super.init(frame: frame)
        backgroundColor = UIColor(white: 0.12, alpha: 1)
        isMultipleTouchEnabled = false
        layer.contentsGravity = .resize
        layer.magnificationFilter = .linear
    }

    required init?(coder: NSCoder) { nil }

    override func layoutSubviews() {
        super.layoutSubviews()
        ensurePainter()
    }

    private func ensurePainter() {
        let w = max(1, Int(bounds.width * scale)), h = max(1, Int(bounds.height * scale))
        guard painter?.width != w || painter?.height != h else { return }
        painter = FlatBrushPainter(width: w, height: h, settings: settings, pixelsPerRadian: pixelsPerRadian)
        refresh()
    }

    func clear() {
        painter?.clear()
        refresh()
    }

    private func refresh() {
        layer.contents = painter?.image()
    }

    /// Même stabilisation que sur la toile ; l'unité est la demi-hauteur du bloc.
    private var stabilizer: StrokeStabilizer?
    private var lastTilt = 0.0
    private var lastTime: TimeInterval = 0

    private func add(_ touch: UITouch, first: Bool = false) {
        let p = touch.preciseLocation(in: self)
        let pressure = touch.type == .pencil && touch.maximumPossibleForce > 0 ? Double(touch.force / touch.maximumPossibleForce) : 1
        let tilt = touch.type == .pencil ? min(1, max(0, 1 - Double(touch.altitudeAngle) / (.pi / 2))) : 0
        let point = SIMD2<Double>(Double(p.x * scale), Double(p.y * scale))
        lastTilt = tilt
        lastTime = touch.timestamp
        // Stabilisation : une mesure peut rendre aucun, un ou plusieurs points lissés.
        var points: [StrokeStabilizer.Output] = [(point, pressure)]
        if stabilizer != nil {
            points = first ? [stabilizer!.begin(point, pressure: pressure, time: touch.timestamp)]
                : stabilizer!.add(point, pressure: pressure, time: touch.timestamp)
        }
        for stable in points {
            painter?.addPoint(stable.point, pressure: stable.pressure, tilt: tilt, time: touch.timestamp)
        }
    }

    override func touchesBegan(_ touches: Set<UITouch>, with event: UIEvent?) {
        ensurePainter()
        guard let touch = touches.first else { return }
        painter?.begin(seed: UInt64.random(in: 1...UInt64.max))
        painter?.pointsPerPixel = Double(1 / scale)
        stabilizer = settings.stabilizer.isActive ? StrokeStabilizer(settings: settings.stabilizer, pen: touch.type == .pencil) : nil
        add(touch, first: true)
        refresh()
    }

    override func touchesEnded(_ touches: Set<UITouch>, with event: UIEvent?) {
        if var pending = stabilizer {
            stabilizer = nil
            for point in pending.finish() {
                lastTime += 0.002
                painter?.addPoint(point.point, pressure: point.pressure, tilt: lastTilt, time: lastTime)
            }
        }
        // Dernier segment de la courbe et effilement de fin, comme sur la toile.
        painter?.finish()
        refresh()
    }

    override func touchesCancelled(_ touches: Set<UITouch>, with event: UIEvent?) {
        stabilizer = nil
    }

    override func touchesMoved(_ touches: Set<UITouch>, with event: UIEvent?) {
        guard let touch = touches.first else { return }
        for t in event?.coalescedTouches(for: touch) ?? [touch] { add(t) }
        refresh()
    }
}
