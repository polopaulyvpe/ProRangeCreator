import PRCore
import SwiftUI

// Interface de la toile, dessinée pour les panoramas : trois éléments seulement, sur fond d'image.
// - bord droit : la barre d'outils (calques, couleur, pinceau, gomme, un outil au choix, « + », annuler, rétablir) ;
// - bord gauche : deux petites jauges, taille et opacité, dont la valeur n'apparaît que pendant le geste ;
// - en haut à gauche : le menu du projet, qui se déroule à l'horizontale.
// Le mode gaucher échange les deux bords.

/// Fond et rayon communs aux éléments posés sur la toile.
enum DockStyle {
    static let background = Color(red: 0.082, green: 0.094, blue: 0.118)
    static let button: CGFloat = 50
    static let radius: CGFloat = 18
    /// Place prise par la barre ou les jauges sur un bord : les panneaux flottants restent à côté.
    static let sideInset: CGFloat = 92
    /// Hauteur du menu déroulé : ce qui s'affiche en haut passe dessous.
    static let menuInset: CGFloat = 78
}

/// Ce qui est déplié à côté de la barre d'outils.
enum DockPanel {
    case tools, brushes
}

/// Outils du bouton « + ». Le dernier choisi reste dans la barre.
enum DockTool: String, CaseIterable, Identifiable {
    case smudge, select, transform, fill, gradient, clone, liquify, adjustments, lights, drawing360, text, reference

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

/// Pinceau choisi récemment (ligne de pinceaux de la barre d'outils).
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

    /// Un trait commence : tout ce qui était déplié se referme.
    func closeDockPanels() {
        if menuOpen { menuOpen = false }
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

/// Bouton carré d'une barre posée sur la toile ; blanc quand il est actif.
struct DockButton: View {
    let symbol: String
    let label: String
    var active = false
    let action: () -> Void

    var body: some View {
        Button(action: action) {
            Image(systemName: symbol)
                .font(.system(size: 21))
                .foregroundStyle(active ? DockStyle.background : Color.white)
                .frame(width: DockStyle.button, height: DockStyle.button)
                .background(RoundedRectangle(cornerRadius: 13).fill(active ? Color.white : Color.clear))
                .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .accessibilityLabel(Text(label))
        .accessibilityAddTraits(active ? .isSelected : [])
    }
}

/// Icône au-dessus de son nom (menu horizontal, liste des outils).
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
    /// Outil gardé à la troisième place, retrouvé au lancement suivant.
    @AppStorage("dockTool") private var slot: DockTool = .smudge

    private var leftHanded: Bool { session.preferences.leftHanded }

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
        .onChange(of: session.tool) { _, tool in
            // Outil choisi ailleurs (réglages, barre de sélection) : il prend la place.
            if let item = DockTool(paintTool: tool) { slot = item }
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
            paintButton(.brush, symbol: "paintbrush.pointed", label: tr("Pinceau"))
            paintButton(.eraser, symbol: "eraser", label: tr("Gomme"))
            slotButton
            DockButton(symbol: "plus", label: tr("Autres outils"), active: session.dockPanel == .tools) {
                session.dock { session.dockPanel = session.dockPanel == .tools ? nil : .tools }
            }
            Rectangle().fill(Color.white.opacity(0.25)).frame(width: 34, height: 1).padding(.vertical, 3)
            DockButton(symbol: "arrow.uturn.backward", label: tr("Annuler (geste)")) { session.dock { session.undo() } }
                .disabled(!session.canUndo)
                .opacity(session.canUndo ? 1 : 0.4)
            DockButton(symbol: "arrow.uturn.forward", label: tr("Rétablir")) { session.dock { session.redo() } }
                .disabled(!session.canRedo)
                .opacity(session.canRedo ? 1 : 0.4)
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

    private func paintButton(_ tool: PaintTool, symbol: String, label: String) -> some View {
        DockButton(symbol: symbol, label: label, active: session.tool == tool && session.transform == nil) {
            session.dock { session.tapPaintTool(tool) }
        }
        .popover(isPresented: brushesBinding(tool)) { BrushPanel(session: session) }
    }

    private func brushesBinding(_ tool: PaintTool) -> Binding<Bool> {
        Binding(get: { session.showBrushes && session.tool == tool }, set: { session.showBrushes = $0 })
    }

    private var slotButton: some View {
        DockButton(symbol: slot.symbol, label: slot.label, active: session.isActive(slot)) {
            session.dock { session.use(slot) }
        }
        .dockPopover(isPresented: brushesBinding(.smudge)) { BrushPanel(session: session) }
        .dockPopover(isPresented: $session.showAdjustments) { AdjustmentsPanel(session: session) }
        .dockPopover(isPresented: $session.show360Panel) { Drawing360Panel(session: session) }
    }

    // MARK: Lignes dépliées à côté de la barre

    @ViewBuilder private var sidePanel: some View {
        switch session.dockPanel {
        case .tools: toolList
        case .brushes: brushList
        case nil: EmptyView()
        }
    }

    private var toolList: some View {
        let columns = Array(repeating: GridItem(.fixed(72), spacing: 3), count: 6)
        return LazyVGrid(columns: columns, spacing: 3) {
            ForEach(DockTool.allCases) { item in
                Button {
                    session.dock {
                        slot = item
                        session.use(item, fromList: true)
                    }
                } label: {
                    DockItemLabel(title: item.label, symbol: item.symbol, active: session.isActive(item))
                }
                .buttonStyle(.plain)
            }
        }
        .fixedSize()
        .dockBackground()
    }

    private var brushList: some View {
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

// MARK: - Jauges de taille et d'opacité

/// Deux petites jauges. On pose le doigt et on glisse : le réglage part de sa valeur actuelle et le geste peut dépasser
/// la jauge. La bulle avec la valeur n'existe que pendant le geste (`GestureState` : elle disparaît aussi si le système
/// interrompt le geste).
struct BrushGauges: View {
    @Bindable var session: CanvasSession
    @GestureState private var touched: Gauge? = nil
    @State private var start: Double?

    enum Gauge {
        case size, opacity
    }

    private static let trackHeight: CGFloat = 120
    /// Course du doigt pour parcourir toute la plage.
    private static let travel = 300.0

    var body: some View {
        HStack(spacing: 10) {
            if session.preferences.leftHanded {
                bubble
                gauges
            } else {
                gauges
                bubble
            }
        }
        .onChange(of: touched) { _, gauge in
            if gauge == nil { start = nil }
            session.showSizePreview = gauge == .size
        }
        .onDisappear { session.showSizePreview = false }
    }

    private var gauges: some View {
        HStack(spacing: 0) {
            track(.size, symbol: "circle.circle", label: tr("Taille"))
            track(.opacity, symbol: "circle.lefthalf.filled", label: tr("Opacité"))
        }
        .dockBackground()
    }

    private func track(_ gauge: Gauge, symbol: String, label: String) -> some View {
        let filled = Swift.max(8, Self.trackHeight * CGFloat(fraction(gauge)))
        return VStack(spacing: 7) {
            ZStack(alignment: .bottom) {
                Capsule().fill(Color.white.opacity(0.25))
                Capsule().fill(Color.white).frame(height: filled)
            }
            .frame(width: 10, height: Self.trackHeight)
            Image(systemName: symbol).font(.system(size: 15)).foregroundStyle(.white)
        }
        .padding(.vertical, 8)
        .frame(width: 34)
        .contentShape(Rectangle())
        .gesture(DragGesture(minimumDistance: 0)
            .updating($touched) { _, state, _ in state = gauge }
            .onChanged { drag in
                let from = start ?? fraction(gauge)
                if start == nil { start = from }
                setFraction(gauge, from - Double(drag.translation.height) / Self.travel)
            }
            .onEnded { _ in start = nil })
        .accessibilityElement()
        .accessibilityLabel(Text(label))
        .accessibilityValue(Text(valueText(gauge)))
        .accessibilityAdjustableAction { direction in
            let step = direction == .increment ? 0.05 : -0.05
            setFraction(gauge, fraction(gauge) + step)
        }
    }

    @ViewBuilder private var bubble: some View {
        if let touched {
            let diameter = Swift.min(84, Swift.max(2, session.brushDiameterOnScreen))
            let tint = session.tool == .eraser ? SIMD3<Double>(1, 1, 1) : session.color
            VStack(spacing: 8) {
                Circle()
                    .fill(Color(.sRGB, red: tint.x, green: tint.y, blue: tint.z))
                    .opacity(session.settings.opacity)
                    .frame(width: diameter, height: diameter)
                    .frame(width: 88, height: 88)
                Text(valueText(touched))
                    .font(.system(size: 15, weight: .medium))
                    .monospacedDigit()
                    .foregroundStyle(.white)
            }
            .frame(width: 130)
            .padding(.vertical, 8)
            .dockBackground()
            .allowsHitTesting(false)
        }
    }

    // MARK: Valeurs

    /// Bornes réglées dans l'Atelier (Propriétés).
    private func range(_ gauge: Gauge) -> ClosedRange<Double> {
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
    private func fraction(_ gauge: Gauge) -> Double {
        let bounds = range(gauge)
        let value = gauge == .size ? session.settings.radiusDegrees : session.settings.opacity
        let t = (value - bounds.lowerBound) / (bounds.upperBound - bounds.lowerBound)
        let clamped = Swift.min(1, Swift.max(0, t))
        return gauge == .size ? clamped.squareRoot() : clamped
    }

    private func setFraction(_ gauge: Gauge, _ fraction: Double) {
        let bounds = range(gauge)
        let f = Swift.min(1, Swift.max(0, fraction))
        let t = gauge == .size ? f * f : f
        let value = bounds.lowerBound + t * (bounds.upperBound - bounds.lowerBound)
        switch gauge {
        case .size: session.settings.radiusDegrees = value
        case .opacity: session.settings.opacity = value
        }
    }

    private func valueText(_ gauge: Gauge) -> String {
        switch gauge {
        case .size:
            let degrees = session.settings.radiusDegrees.formatted(.number.precision(.fractionLength(1)))
            return tr("Taille") + " \(degrees)°"
        case .opacity:
            return tr("Opacité") + " \(Int((session.settings.opacity * 100).rounded())) %"
        }
    }
}

// MARK: - Menu du projet

/// Bouton en haut de l'écran ; touché, il se déroule à l'horizontale. Chaque entrée ouvre directement son panneau.
struct ProjectMenu: View {
    @Bindable var session: CanvasSession

    var body: some View {
        HStack(spacing: 3) {
            DockButton(symbol: session.menuOpen ? "xmark" : "line.3.horizontal", label: tr("Menu du projet")) {
                session.dock { session.menuOpen.toggle() }
            }
            if session.menuOpen { items }
        }
        .dockBackground()
        .environment(\.colorScheme, .dark)
    }

    @ViewBuilder private var items: some View {
        item(tr("Galerie"), symbol: "photo.on.rectangle") {
            session.menuOpen = false
            session.returnToGallery()
        }
        item(session.mode == .unfolded ? tr("Replier") : tr("Déplier"),
             symbol: session.mode == .unfolded ? "globe" : "rectangle.expand.vertical") { session.toggleUnfold() }
        Menu { viewOptions } label: { DockItemLabel(title: tr("Vue"), symbol: "eye") }
        ForEach(ProjectSection.allCases, id: \.self) { section in
            item(section.label, symbol: section.symbol, active: session.menuSection == section) { session.menuSection = section }
                .popover(isPresented: sectionBinding(section)) { ProjectPanel(session: session, section: section) }
        }
    }

    private func item(_ title: String, symbol: String, active: Bool = false, action: @escaping () -> Void) -> some View {
        Button { session.dock(action) } label: { DockItemLabel(title: title, symbol: symbol, active: active) }
            .buttonStyle(.plain)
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
