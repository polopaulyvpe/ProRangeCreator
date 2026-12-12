import PRCore
import SwiftUI

// Interface de la toile, dessinée pour les panoramas : trois éléments seulement, sur fond d'image.
// - en haut : « Galerie », puis la barre du projet, accrochée au bord de l'écran, toujours visible ;
// - bord gauche : le bloc du pinceau (une jauge, le point qui passe de la taille à l'opacité, annuler, rétablir,
//   pinceau, gomme) ; la valeur de la jauge n'apparaît que pendant le geste ;
// - bord droit : la barre d'outils (calques, couleur, raccourcis choisis par l'utilisateur, « + »).
// Dessin de Paul, 2026-12-12.
// Le mode gaucher échange les deux bords.

/// Fond et rayon communs aux éléments posés sur la toile.
enum DockStyle {
    static let background = Color(red: 0.082, green: 0.094, blue: 0.118)
    static let button: CGFloat = 50
    static let radius: CGFloat = 18
    /// Place prise par la barre d'outils ou le bloc du pinceau sur un bord : les panneaux flottants restent à côté.
    static let sideInset: CGFloat = 92
    /// Hauteur de la barre du projet : ce qui s'affiche en haut passe dessous.
    static let menuInset: CGFloat = 64
    /// Les barres des bords sont centrées entre celle du projet et celles du bas (sélection, transformation).
    static let sideBottomInset: CGFloat = 110
}

/// Hauteur de la barre d'outils : un peu au-dessus du milieu. La place libre est partagée, 28 % au-dessus et 72 % dessous.
private enum DockHeight: AlignmentID {
    static func defaultValue(in context: ViewDimensions) -> CGFloat { context.height * 0.28 }
}

extension VerticalAlignment {
    static var dock: VerticalAlignment { VerticalAlignment(DockHeight.self) }
}

/// Ce qui est déplié à côté d'un bouton : la liste du « + » ou les pinceaux récents.
enum DockPanel {
    case tools, brushes
}

/// Outils du bouton « + », qu'on peut aussi poser dans la barre comme raccourcis.
enum DockTool: String, CaseIterable, Identifiable {
    case smudge, select, transform, fill, gradient, clone, liquify, adjustments, lights, drawing360, text, reference
    case unfold, timeline, guides, lightingPreview, modelPreview, straighten

    var id: String { rawValue }

    var label: String {
        switch self {
        case .smudge: tr("Doigt")
        case .select: tr("Sélection")
        case .transform: tr("Déplacer")
        case .fill: tr("Remplir")
        case .gradient: tr("Dégradé")
        case .clone: tr("Cloner")
        case .liquify: tr("Déformer")
        case .adjustments: tr("Ajustements")
        case .lights: tr("Lumières")
        case .drawing360: tr("Dessin 360")
        case .text: tr("Texte")
        case .reference: tr("Référence")
        case .unfold: tr("Déplier")
        case .timeline: tr("Animation")
        case .guides: tr("Guides")
        case .lightingPreview: tr("Éclairage")
        case .modelPreview: tr("Modèle 3D")
        case .straighten: tr("Redresser")
        }
    }

    var symbol: String {
        switch self {
        case .smudge: "hand.point.up.left"
        case .select: "lasso"
        case .transform: "arrow.up.and.down.and.arrow.left.and.right"
        case .fill: "drop"
        case .gradient: "circle.lefthalf.filled"
        case .clone: "square.on.square.dashed"
        case .liquify: "tornado"
        case .adjustments: "slider.horizontal.3"
        case .lights: "lightbulb"
        case .drawing360: "cube.transparent"
        case .text: "textformat"
        case .reference: "map"
        case .unfold: "rectangle.expand.vertical"
        case .timeline: "film"
        case .guides: "globe"
        case .lightingPreview: "sun.max"
        case .modelPreview: "cube.fill"
        case .straighten: "level"
        }
    }

    /// Outil de peinture correspondant, pour ceux qui en sont un.
    var paintTool: PaintTool? {
        switch self {
        case .smudge: .smudge
        case .select: .select
        case .fill: .fill
        case .gradient: .gradient
        case .clone: .clone
        case .liquify: .liquify
        default: nil
        }
    }

    init?(paintTool: PaintTool) {
        guard let match = DockTool.allCases.first(where: { $0.paintTool == paintTool }) else { return nil }
        self = match
    }
}

/// Pinceau choisi récemment (ligne de pinceaux récents).
struct RecentBrush: Identifiable {
    let id: String
    let name: String
    let settings: BrushSettings
    let file: URL?
}

extension CanvasSession {
    static let maxRecentBrushes = 4

    /// Action d'un bouton posé sur la toile : ignorée pendant un trait (paume ou doigt qui touche la barre).
    func dock(_ action: () -> Void) {
        guard canvas?.isStroking != true else { return }
        action()
    }

    /// Un trait commence : la ligne dépliée à côté de la barre d'outils se referme.
    func closeDockPanels() {
        if dockPanel != nil { dockPanel = nil }
    }

    func rememberRecentBrush(_ brush: RecentBrush) {
        recentBrushes.removeAll { $0.id == brush.id }
        recentBrushes.insert(brush, at: 0)
        if recentBrushes.count > Self.maxRecentBrushes { recentBrushes.removeLast() }
    }

    /// Un premier toucher choisit l'outil, un second montre ses pinceaux.
    func tapPaintTool(_ target: PaintTool) {
        if transform != nil {
            // Choisir un outil termine la transformation.
            applyTransform()
            tool = target
            dockPanel = nil
        } else if tool != target {
            tool = target
            dockPanel = nil
        } else if recentBrushes.isEmpty {
            showBrushes = true
        } else {
            dockPanel = dockPanel == .brushes ? nil : .brushes
        }
    }

    func isActive(_ item: DockTool) -> Bool {
        switch item {
        case .select: (tool == .select && transform == nil) || transformFromSelection
        case .transform: transform != nil
        case .adjustments: showAdjustments || activeFilter != nil || tool == .effect
        case .lights: showLights
        case .drawing360: perspective.isEnabled || paintPlane != nil
        case .text: false
        case .reference: showReference
        case .unfold: mode == .unfolded
        case .timeline: showTimeline
        case .guides: guidesEnabled
        case .lightingPreview: showLightingPreview
        case .modelPreview: showModelPreview
        case .straighten: false
        default: transform == nil && tool == item.paintTool
        }
    }

    /// Outil touché dans la barre, ou choisi dans la liste du « + » (`fromList` : on l'ouvre, on ne le quitte pas).
    func use(_ item: DockTool, fromList: Bool = false) {
        if fromList { dockPanel = nil }
        switch item {
        case .smudge:
            if fromList, tool == .smudge, transform == nil { return }
            tapPaintTool(.smudge)
        case .select:
            if transform != nil {
                // Depuis la transformation : le contenu est recollé et l'outil Sélection s'ouvre.
                applyTransform()
                tool = .select
            } else {
                tool = tool == .select && !fromList ? .brush : .select
            }
        case .transform:
            if transform == nil { startTransform() } else if !fromList { applyTransform() }
        case .fill, .gradient, .clone, .liquify:
            guard let target = item.paintTool else { return }
            if transform != nil {
                applyTransform()
                tool = target
            } else {
                tool = tool == target && !fromList ? .brush : target
            }
        case .adjustments: showAdjustments = true
        case .lights: showLights = fromList || !showLights
        case .drawing360: show360Panel = true
        case .text: showTextSheet = true
        case .reference: showReference = fromList || !showReference
        case .unfold: toggleUnfold()
        case .timeline: showTimeline.toggle()
        case .guides: guidesEnabled.toggle()
        case .lightingPreview: showLightingPreview.toggle()
        case .modelPreview: showModelPreview.toggle()
        case .straighten: straightenView()
        }
    }

    /// Diamètre du pinceau à l'écran, en points (vue actuelle).
    var brushDiameterOnScreen: CGFloat {
        let parameters = view.parameters(aspect: Double(viewSize.width / Swift.max(viewSize.height, 1)))
        let radiansPerPoint = parameters.pixelAngle(viewportHeight: Double(viewSize.height))
        return CGFloat(2 * settings.radius(pressure: 1) / Swift.max(radiansPerPoint, 1e-6))
    }
}

// MARK: - Briques

/// Icône d'une barre posée sur la toile ; sur fond blanc quand elle est active.
struct DockIcon: View {
    let symbol: String
    var active = false
    var size = CGSize(width: DockStyle.button, height: DockStyle.button)

    var body: some View {
        Image(systemName: symbol)
            .font(.system(size: 21))
            .foregroundStyle(active ? DockStyle.background : Color.white)
            .frame(width: size.width, height: size.height)
            .background(RoundedRectangle(cornerRadius: 13).fill(active ? Color.white : Color.clear))
            .contentShape(Rectangle())
    }
}

/// Bouton carré d'une barre posée sur la toile.
struct DockButton: View {
    let symbol: String
    let label: String
    var active = false
    var size = CGSize(width: DockStyle.button, height: DockStyle.button)
    let action: () -> Void

    var body: some View {
        Button(action: action) { DockIcon(symbol: symbol, active: active, size: size) }
            .buttonStyle(.plain)
            .accessibilityLabel(Text(label))
            .accessibilityAddTraits(active ? .isSelected : [])
    }
}

/// Icône au-dessus de son nom (liste des outils).
struct DockItemLabel: View {
    let title: String
    let symbol: String
    var active = false

    var body: some View {
        VStack(spacing: 4) {
            Image(systemName: symbol).font(.system(size: 20)).frame(height: 24)
            Text(title).font(.system(size: 12)).lineLimit(1).minimumScaleFactor(0.75)
        }
        .foregroundStyle(active ? DockStyle.background : Color.white)
        .frame(width: 72, height: DockStyle.button)
        .background(RoundedRectangle(cornerRadius: 13).fill(active ? Color.white : Color.clear))
        .contentShape(Rectangle())
    }
}

extension View {
    /// Fond des éléments posés sur la toile.
    func dockBackground() -> some View {
        padding(5).background(RoundedRectangle(cornerRadius: DockStyle.radius).fill(DockStyle.background))
    }

    /// Plusieurs panneaux peuvent s'ouvrir du même bouton : chacun a son ancre, posée derrière.
    func dockPopover<Content: View>(isPresented: Binding<Bool>, @ViewBuilder content: @escaping () -> Content) -> some View {
        background(Color.clear.popover(isPresented: isPresented, content: content))
    }
}

// MARK: - Barre d'outils

struct ToolDock: View {
    @Bindable var session: CanvasSession
    /// Raccourcis choisis, dans l'ordre, séparés par des virgules.
    @AppStorage("dockShortcuts") private var stored = "select"
    /// La liste du « + » sert à choisir les raccourcis au lieu d'ouvrir les outils.
    @State private var editing = false

    /// Au-delà, la barre toucherait celle de la sélection, en bas, sur un iPad en paysage.
    private static let maxShortcuts = 7

    private var leftHanded: Bool { session.preferences.leftHanded }

    private var shortcuts: [DockTool] {
        stored.split(separator: ",").compactMap { DockTool(rawValue: String($0)) }
    }

    var body: some View {
        HStack(spacing: 10) {
            if leftHanded {
                bar
                sidePanel
            } else {
                sidePanel
                bar
            }
        }
        .environment(\.colorScheme, .dark)
        .onChange(of: session.dockPanel) { _, panel in
            if panel != .tools { editing = false }
        }
    }

    private var bar: some View {
        VStack(spacing: 3) {
            DockButton(symbol: "square.3.layers.3d", label: tr("Calques"), active: session.showLayers) {
                session.dock { session.showLayers = true }
            }
            .popover(isPresented: $session.showLayers) {
                LayersPanel(session: session).frame(width: 400, height: 620)
            }
            colorButton
            ForEach(shortcuts) { item in shortcutButton(item) }
            moreButton
        }
        .dockBackground()
    }

    private var colorButton: some View {
        Button { session.dock { session.showColorPicker = true } } label: {
            Circle()
                .fill(Color(.sRGB, red: session.color.x, green: session.color.y, blue: session.color.z))
                .frame(width: 36, height: 36)
                .overlay(Circle().stroke(Color.white, lineWidth: 2.5))
                .frame(width: DockStyle.button, height: DockStyle.button)
                .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .accessibilityLabel(Text(tr("Couleur")))
        // Glisser la pastille sur la toile : remplissage là où on la lâche.
        .simultaneousGesture(DragGesture(minimumDistance: 16, coordinateSpace: .global)
            .onChanged { session.colorDragLocation = $0.location }
            .onEnded { session.dropColor(at: $0.location) })
        .popover(isPresented: $session.showColorPicker) { ColorPanel(session: session) }
    }

    /// Bibliothèque ouverte pour l'outil Doigt ; celle du pinceau et de la gomme s'ouvre du bloc du pinceau.
    private var smudgeBrushes: Binding<Bool> {
        Binding(get: { session.showBrushes && session.tool == .smudge }, set: { session.showBrushes = $0 })
    }

    /// Raccourci choisi par l'utilisateur ; l'appui long le déplace ou le retire.
    private func shortcutButton(_ item: DockTool) -> some View {
        DockButton(symbol: item.symbol, label: item.label, active: session.isActive(item)) {
            session.dock { session.use(item) }
        }
        .contextMenu {
            Button("Monter", systemImage: "arrow.up") { move(item, by: -1) }
                .disabled(item == shortcuts.first)
            Button("Descendre", systemImage: "arrow.down") { move(item, by: 1) }
                .disabled(item == shortcuts.last)
            Button("Retirer de la barre", systemImage: "minus.circle", role: .destructive) { toggleShortcut(item) }
        }
        .dockPopover(isPresented: anchored(item == .smudge, smudgeBrushes)) { BrushPanel(session: session) }
        .dockPopover(isPresented: anchored(item == .adjustments, $session.showAdjustments)) { AdjustmentsPanel(session: session) }
        .dockPopover(isPresented: anchored(item == .drawing360, $session.show360Panel)) { Drawing360Panel(session: session) }
    }

    /// « + » : tous les outils. Les panneaux des outils absents de la barre s'ouvrent d'ici.
    private var moreButton: some View {
        let pinned = shortcuts
        return DockButton(symbol: "plus", label: tr("Autres outils"), active: session.dockPanel == .tools) {
            session.dock { session.dockPanel = session.dockPanel == .tools ? nil : .tools }
        }
        .dockPopover(isPresented: anchored(!pinned.contains(.smudge), smudgeBrushes)) { BrushPanel(session: session) }
        .dockPopover(isPresented: anchored(!pinned.contains(.adjustments), $session.showAdjustments)) { AdjustmentsPanel(session: session) }
        .dockPopover(isPresented: anchored(!pinned.contains(.drawing360), $session.show360Panel)) { Drawing360Panel(session: session) }
    }

    /// Le même panneau peut s'ouvrir de deux boutons : un seul est son ancre à la fois.
    private func anchored(_ here: Bool, _ binding: Binding<Bool>) -> Binding<Bool> {
        Binding(get: { here && binding.wrappedValue }, set: { if here { binding.wrappedValue = $0 } })
    }

    // MARK: Raccourcis

    private func toggleShortcut(_ item: DockTool) {
        var list = shortcuts
        if let index = list.firstIndex(of: item) {
            list.remove(at: index)
        } else if list.count < Self.maxShortcuts {
            list.append(item)
        } else {
            session.showToast("Barre pleine : retire d'abord un raccourci")
            return
        }
        store(list)
    }

    private func move(_ item: DockTool, by offset: Int) {
        var list = shortcuts
        guard let index = list.firstIndex(of: item), list.indices.contains(index + offset) else { return }
        list.swapAt(index, index + offset)
        store(list)
    }

    private func store(_ list: [DockTool]) {
        stored = list.map(\.rawValue).joined(separator: ",")
    }

    // MARK: Lignes dépliées à côté de la barre

    @ViewBuilder private var sidePanel: some View {
        switch session.dockPanel {
        case .tools: toolList
        case .brushes:
            if session.tool == .smudge { RecentBrushRow(session: session) }
        case nil: EmptyView()
        }
    }

    private var toolList: some View {
        let columns = Array(repeating: GridItem(.fixed(72), spacing: 3), count: 6)
        return VStack(spacing: 6) {
            LazyVGrid(columns: columns, spacing: 3) {
                ForEach(DockTool.allCases) { item in toolCell(item) }
            }
            HStack(spacing: 12) {
                Text(editing ? tr("Touche un outil pour l'ajouter à la barre ou l'en retirer") : tr("Ajoute à la barre les outils que tu utilises souvent"))
                    .font(.system(size: 13))
                    .foregroundStyle(.white.opacity(0.7))
                Spacer(minLength: 0)
                Button { editing.toggle() } label: {
                    Text(editing ? tr("Terminé") : tr("Modifier la barre"))
                        .font(.system(size: 14, weight: .semibold))
                        .foregroundStyle(DockStyle.background)
                        .padding(.horizontal, 14)
                        .frame(height: 44)
                        .background(RoundedRectangle(cornerRadius: 13).fill(Color.white))
                }
                .buttonStyle(.plain)
            }
            .padding(.leading, 8)
        }
        .frame(width: 447)
        .dockBackground()
    }

    private func toolCell(_ item: DockTool) -> some View {
        let pinned = shortcuts.contains(item)
        return Button {
            session.dock {
                if editing { toggleShortcut(item) } else { session.use(item, fromList: true) }
            }
        } label: {
            DockItemLabel(title: item.label, symbol: item.symbol, active: !editing && session.isActive(item))
                .overlay(alignment: .topTrailing) {
                    if editing {
                        Image(systemName: pinned ? "checkmark.circle.fill" : "plus.circle")
                            .font(.system(size: 17))
                            .foregroundStyle(pinned ? Color.green : Color.white.opacity(0.7))
                    }
                }
        }
        .buttonStyle(.plain)
        .contextMenu {
            Button(pinned ? tr("Retirer de la barre") : tr("Ajouter à la barre"), systemImage: pinned ? "minus.circle" : "plus.circle") {
                toggleShortcut(item)
            }
        }
    }

}

// MARK: - Pinceaux récents

/// Les derniers pinceaux choisis, puis la bibliothèque. S'ouvre à côté de l'outil touché une seconde fois.
struct RecentBrushRow: View {
    @Bindable var session: CanvasSession

    var body: some View {
        HStack(spacing: 3) {
            ForEach(session.recentBrushes) { brush in
                Button {
                    session.dock {
                        session.dockPanel = nil
                        session.choose(brush.settings, id: brush.id, file: brush.file)
                        session.showToast(brush.name)
                    }
                } label: {
                    VStack(spacing: 4) {
                        BrushStrokePreview(id: brush.id, settings: brush.settings).frame(height: 22)
                        Text(brush.name).font(.system(size: 12)).lineLimit(1)
                    }
                    .foregroundStyle(.white)
                    .padding(.horizontal, 6)
                    .frame(width: 104, height: DockStyle.button)
                    .contentShape(Rectangle())
                }
                .buttonStyle(.plain)
            }
            Button {
                session.dock {
                    session.dockPanel = nil
                    session.showBrushes = true
                }
            } label: {
                DockItemLabel(title: tr("Tous"), symbol: "books.vertical")
            }
            .buttonStyle(.plain)
        }
        .dockBackground()
    }
}

// MARK: - Bloc du pinceau

/// Réglage montré par la jauge.
enum BrushGauge: String {
    case size, opacity

    var label: String { self == .size ? tr("Taille") : tr("Opacité") }
    var symbol: String { self == .size ? "circle.fill" : "circle.lefthalf.filled" }
    var other: BrushGauge { self == .size ? .opacity : .size }
}

/// Bloc accroché au bord de l'écran : une jauge, le point qui la fait passer de la taille à l'opacité, annuler, rétablir,
/// puis le pinceau et la gomme en deux ronds qui débordent du bloc.
/// Sur la jauge, on pose le doigt et on glisse : le réglage part de sa valeur actuelle et le geste peut dépasser la jauge.
/// La bulle avec la valeur n'existe que pendant le geste (`GestureState` : elle disparaît aussi si le système l'interrompt).
struct BrushRail: View {
    @Bindable var session: CanvasSession
    @AppStorage("brushGauge") private var gauge: BrushGauge = .size
    @GestureState private var touched = false
    @State private var start: Double?

    /// Pendant une sélection ou une transformation, la jauge ne règle rien : grisée, pour que rien ne bouge à l'écran.
    private var gaugeEnabled: Bool { session.tool != .select && session.transform == nil }
    private var leftHanded: Bool { session.preferences.leftHanded }
    private var edge: HorizontalAlignment { leftHanded ? .trailing : .leading }

    private static let width: CGFloat = 50
    private static let round: CGFloat = 62
    private static let trackHeight: CGFloat = 176
    /// Course du doigt pour parcourir toute la plage.
    private static let travel = 300.0

    var body: some View {
        // La bulle se place à côté de la jauge, les pinceaux récents à côté des deux ronds.
        HStack(alignment: touched ? .top : .bottom, spacing: 10) {
            if leftHanded {
                side
                column
            } else {
                column
                side
            }
        }
        .environment(\.colorScheme, .dark)
        .onChange(of: touched) { _, active in
            if !active { start = nil }
            session.showSizePreview = active && gauge == .size
        }
        .onDisappear { session.showSizePreview = false }
    }

    private var column: some View {
        VStack(alignment: edge, spacing: 2) {
            Group {
                track
                gaugeSwitch
            }
            .disabled(!gaugeEnabled)
            .opacity(gaugeEnabled ? 1 : 0.35)
            historyButton("arrow.uturn.backward", label: tr("Annuler (geste)"), enabled: session.canUndo) { session.undo() }
            historyButton("arrow.uturn.forward", label: tr("Rétablir"), enabled: session.canRedo) { session.redo() }
            paintButton(.brush, symbol: "paintbrush.pointed", label: tr("Pinceau")).padding(.top, 4)
            paintButton(.eraser, symbol: "eraser", label: tr("Gomme"))
        }
        .padding(.bottom, 8)
        .background(alignment: Alignment(horizontal: edge, vertical: .center)) {
            panelShape.fill(DockStyle.background).frame(width: Self.width)
        }
    }

    /// Coins arrondis du seul côté de la toile : le bloc sort du bord de l'écran.
    private var panelShape: UnevenRoundedRectangle {
        let radius = DockStyle.radius
        if leftHanded { return UnevenRoundedRectangle(topLeadingRadius: radius, bottomLeadingRadius: radius) }
        return UnevenRoundedRectangle(bottomTrailingRadius: radius, topTrailingRadius: radius)
    }

    // MARK: Boutons

    /// Le point sous la jauge : un toucher passe de la taille à l'opacité, et retour.
    private var gaugeSwitch: some View {
        Button {
            session.dock {
                gauge = gauge.other
                session.showToast(gauge.label)
            }
        } label: {
            Image(systemName: gauge.symbol)
                .font(.system(size: 18))
                .foregroundStyle(.white)
                .frame(width: Self.width, height: 44)
                .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .accessibilityLabel(Text(tr("Passer de la taille à l'opacité")))
        .accessibilityValue(Text(gauge.label))
    }

    private func historyButton(_ symbol: String, label: String, enabled: Bool, action: @escaping () -> Void) -> some View {
        Button { session.dock(action) } label: {
            Image(systemName: symbol)
                .font(.system(size: 20))
                .foregroundStyle(.white)
                .frame(width: Self.width, height: 46)
                .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .disabled(!enabled)
        .opacity(enabled ? 1 : 0.4)
        .accessibilityLabel(Text(label))
    }

    private func paintButton(_ tool: PaintTool, symbol: String, label: String) -> some View {
        let active = session.tool == tool && session.transform == nil
        return Button { session.dock { session.tapPaintTool(tool) } } label: {
            Image(systemName: symbol)
                .font(.system(size: 25))
                .foregroundStyle(active ? DockStyle.background : Color.white)
                .frame(width: Self.round, height: Self.round)
                .background(Circle().fill(active ? Color.white : DockStyle.background))
                .overlay(Circle().strokeBorder(Color.white.opacity(active ? 1 : 0.35), lineWidth: 2))
                .contentShape(Circle())
        }
        .buttonStyle(.plain)
        .accessibilityLabel(Text(label))
        .accessibilityAddTraits(active ? .isSelected : [])
        .popover(isPresented: brushesBinding(tool)) { BrushPanel(session: session) }
        .padding(leftHanded ? .trailing : .leading, 5)
    }

    private func brushesBinding(_ tool: PaintTool) -> Binding<Bool> {
        Binding(get: { session.showBrushes && session.tool == tool }, set: { session.showBrushes = $0 })
    }

    // MARK: Jauge

    private var track: some View {
        let filled = Swift.max(8, Self.trackHeight * CGFloat(fraction))
        return ZStack(alignment: .bottom) {
            Capsule().fill(Color.white.opacity(0.25))
            Capsule().fill(Color.white).frame(height: filled)
        }
        .frame(width: 10, height: Self.trackHeight)
        .padding(.top, 20)
        .padding(.bottom, 8)
        .frame(width: Self.width)
        .contentShape(Rectangle())
        .gesture(DragGesture(minimumDistance: 0)
            .updating($touched) { _, state, _ in state = true }
            .onChanged { drag in
                let from = start ?? fraction
                if start == nil { start = from }
                setFraction(from - Double(drag.translation.height) / Self.travel)
            }
            .onEnded { _ in start = nil })
        .accessibilityElement()
        .accessibilityLabel(Text(gauge.label))
        .accessibilityValue(Text(valueText))
        .accessibilityAdjustableAction { direction in
            let step = direction == .increment ? 0.05 : -0.05
            setFraction(fraction + step)
        }
    }

    @ViewBuilder private var side: some View {
        if touched {
            bubble.padding(.top, 20)
        } else if session.dockPanel == .brushes, session.tool == .brush || session.tool == .eraser {
            RecentBrushRow(session: session).padding(.bottom, 40)
        }
    }

    private var bubble: some View {
        let diameter = Swift.min(84, Swift.max(2, session.brushDiameterOnScreen))
        let tint = session.tool == .eraser ? SIMD3<Double>(1, 1, 1) : session.color
        return VStack(spacing: 8) {
            Circle()
                .fill(Color(.sRGB, red: tint.x, green: tint.y, blue: tint.z))
                .opacity(session.settings.opacity)
                .frame(width: diameter, height: diameter)
                .frame(width: 88, height: 88)
            Text(valueText)
                .font(.system(size: 15, weight: .medium))
                .monospacedDigit()
                .foregroundStyle(.white)
        }
        .frame(width: 130)
        .padding(.vertical, 8)
        .dockBackground()
        .allowsHitTesting(false)
    }

    // MARK: Valeurs

    /// Bornes réglées dans l'Atelier (Propriétés).
    private var range: ClosedRange<Double> {
        let s = session.settings
        switch gauge {
        case .size:
            let low = Swift.max(0.05, Swift.min(s.minSizeDegrees, s.maxSizeDegrees - 0.1))
            return low...Swift.max(low + 0.1, s.maxSizeDegrees)
        case .opacity:
            let low = Swift.max(0, Swift.min(s.minOpacity, s.maxOpacity - 0.01))
            return low...Swift.max(low + 0.01, s.maxOpacity)
        }
    }

    /// Position de 0 à 1. La taille suit une courbe : plus de finesse pour les petits pinceaux.
    private var fraction: Double {
        let bounds = range
        let value = gauge == .size ? session.settings.radiusDegrees : session.settings.opacity
        let t = (value - bounds.lowerBound) / (bounds.upperBound - bounds.lowerBound)
        let clamped = Swift.min(1, Swift.max(0, t))
        return gauge == .size ? clamped.squareRoot() : clamped
    }

    private func setFraction(_ fraction: Double) {
        let bounds = range
        let f = Swift.min(1, Swift.max(0, fraction))
        let t = gauge == .size ? f * f : f
        let value = bounds.lowerBound + t * (bounds.upperBound - bounds.lowerBound)
        switch gauge {
        case .size: session.settings.radiusDegrees = value
        case .opacity: session.settings.opacity = value
        }
    }

    private var valueText: String {
        switch gauge {
        case .size:
            let degrees = session.settings.radiusDegrees.formatted(.number.precision(.fractionLength(1)))
            return gauge.label + " \(degrees)°"
        case .opacity:
            return gauge.label + " \(Int((session.settings.opacity * 100).rounded())) %"
        }
    }
}

// MARK: - Haut de l'écran

/// Contour de la barre du haut : elle pend du bord de l'écran, large en haut, resserrée en bas par deux courbes.
struct HangingBarShape: Shape {
    /// Largeur de chaque courbe.
    static let slope: CGFloat = 30

    func path(in rect: CGRect) -> Path {
        let slope = Swift.min(Self.slope, rect.width / 2)
        let left = rect.minX + slope
        let right = rect.maxX - slope
        var path = Path()
        path.move(to: CGPoint(x: rect.minX, y: rect.minY))
        path.addCurve(to: CGPoint(x: left, y: rect.maxY),
                      control1: CGPoint(x: rect.minX + slope * 0.6, y: rect.minY),
                      control2: CGPoint(x: rect.minX + slope * 0.4, y: rect.maxY))
        path.addLine(to: CGPoint(x: right, y: rect.maxY))
        path.addCurve(to: CGPoint(x: rect.maxX, y: rect.minY),
                      control1: CGPoint(x: rect.maxX - slope * 0.4, y: rect.maxY),
                      control2: CGPoint(x: rect.maxX - slope * 0.6, y: rect.minY))
        path.closeSubpath()
        return path
    }
}

/// Toujours visibles en haut : « Galerie » dans le coin, puis la barre du projet, accrochée au bord, au centre. Elle ne prend
/// que la place de ses icônes, en trois groupes : voir (déplier, vue), projet (fichiers, animation), app (options, aide).
struct ProjectBar: View {
    @Bindable var session: CanvasSession

    private static let button = CGSize(width: 46, height: 44)

    var body: some View {
        ZStack(alignment: .top) {
            galleryButton
                .padding(.leading, 16)
                .frame(maxWidth: .infinity, alignment: .leading)
            bar
        }
        .environment(\.colorScheme, .dark)
    }

    private var galleryButton: some View {
        Button { session.dock { session.returnToGallery() } } label: {
            Text(tr("Galerie"))
                .font(.system(size: 16, weight: .semibold))
                .foregroundStyle(.white)
                .lineLimit(1)
                .fixedSize()
                .padding(.horizontal, 14)
                .frame(height: 38)
                .background(RoundedRectangle(cornerRadius: 13).fill(DockStyle.background))
                .overlay(RoundedRectangle(cornerRadius: 13).strokeBorder(Color.white.opacity(0.85), lineWidth: 1.5))
                .padding(.vertical, 7)
                .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
    }

    private var bar: some View {
        HStack(spacing: 0) {
            DockButton(symbol: session.mode == .unfolded ? "globe" : "rectangle.expand.vertical",
                       label: session.mode == .unfolded ? tr("Replier") : tr("Déplier"), size: Self.button) {
                session.dock { session.toggleUnfold() }
            }
            Menu { viewOptions } label: { DockIcon(symbol: "eye", size: Self.button) }
                .accessibilityLabel(Text(tr("Vue")))
            separator
            sectionButton(.files)
            sectionButton(.animation)
            separator
            sectionButton(.options)
            sectionButton(.help)
        }
        .padding(.horizontal, HangingBarShape.slope)
        .padding(.vertical, 4)
        .background {
            HangingBarShape().fill(DockStyle.background).ignoresSafeArea(edges: .top)
        }
    }

    private var separator: some View {
        Rectangle().fill(Color.white.opacity(0.25)).frame(width: 1, height: 22).padding(.horizontal, 7)
    }

    private func sectionButton(_ section: ProjectSection) -> some View {
        DockButton(symbol: section.symbol, label: section.label, active: session.menuSection == section, size: Self.button) {
            session.dock { session.menuSection = section }
        }
        .popover(isPresented: sectionBinding(section)) { ProjectPanel(session: session, section: section) }
    }

    private func sectionBinding(_ section: ProjectSection) -> Binding<Bool> {
        Binding(get: { session.menuSection == section },
                set: { shown in if !shown, session.menuSection == section { session.menuSection = nil } })
    }

    /// Vue sphère, dépliée ou fenêtre plane, horizon et gyroscope.
    @ViewBuilder private var viewOptions: some View {
        Picker("Vue", selection: Binding(get: { session.mode }, set: { session.setMode($0) })) {
            ForEach(ViewMode.allCases, id: \.self) { Text($0.label).tag($0) }
        }
        if session.mode == .flat {
            Section("Face") {
                ForEach(CubeFace.allCases, id: \.self) { face in Button(face.label) { session.showFace(face) } }
            }
        }
        if session.mode != .unfolded {
            Section(session.fovLabel) {
                Button("Redresser la vue", systemImage: "level") { session.straightenView() }
                Toggle("Horizon verrouillé", isOn: Binding(get: { session.horizonLocked }, set: { session.setHorizonLocked($0) }))
                Toggle("Regarder en bougeant l'iPad", systemImage: "gyroscope",
                       isOn: Binding(get: { session.motionLookEnabled }, set: { session.setMotionLook($0) }))
            }
        }
    }
}
