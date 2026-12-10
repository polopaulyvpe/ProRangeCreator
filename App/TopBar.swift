import PhotosUI
import PRCore
import PRImaging
import PRStorage
import SwiftUI

// Interface de la toile, organisée comme Procreate (barre du haut, colonne de curseurs, panneaux flottants),
// avec des icônes SF Symbols et une identité propre (rien n'est repris de Procreate).

extension CanvasSession {
    /// Message bref en haut de l'écran (annuler, rétablir, enregistrement…).
    func showToast(_ text: String) {
        toast = tr(text)
        toastTask?.cancel()
        toastTask = Task { [weak self] in
            try? await Task.sleep(for: .seconds(1.4))
            guard !Task.isCancelled else { return }
            self?.toast = nil
        }
    }

    /// Retour à la galerie : le projet est enregistré (avec sa vignette) avant.
    func returnToGallery() {
        strokeCancelled()
        if hasUnsavedChanges { saveProject(silently: true) }
        showingGallery = true
    }

    func openFromGallery(_ project: ProjectInfo) {
        openProject(project)
        showingGallery = false
    }

    func createProject(width: Int) {
        var prefs = preferences
        prefs.canvasWidth = width
        preferences = prefs
        newProject()
        showingGallery = false
    }

    /// Pinceau, doigt ou gomme : un premier toucher choisit l'outil, un second ouvre la bibliothèque (comme Procreate).
    func tapPaintTool(_ target: PaintTool) {
        if transform != nil {
            // Choisir un outil termine la transformation.
            applyTransform()
            tool = target
            return
        }
        if tool == target {
            showBrushes = true
        } else {
            tool = target
        }
    }
}

// MARK: - Barre du haut

struct TopBar: View {
    @Bindable var session: CanvasSession

    var body: some View {
        HStack(spacing: 14) {
            Button("Galerie") { session.returnToGallery() }
                .font(.system(size: 19, weight: .regular))
                .foregroundStyle(.white.opacity(0.9))
                .padding(.trailing, 6)

            BarCircleButton(symbol: "wrench.adjustable.fill", active: session.showActions) { session.showActions = true }
                .popover(isPresented: $session.showActions, arrowEdge: .top) { ActionsPanel(session: session) }
            BarCircleButton(symbol: "wand.and.stars", active: session.showAdjustments || session.activeFilter != nil) {
                session.showAdjustments = true
            }
            .popover(isPresented: $session.showAdjustments, arrowEdge: .top) { AdjustmentsPanel(session: session) }
            BarCircleButton(symbol: "lasso", active: (session.tool == .select && session.transform == nil) || session.transformFromSelection) {
                if session.transform != nil {
                    // Depuis la transformation : le contenu est recollé et l'outil Sélection s'ouvre.
                    session.applyTransform()
                    session.tool = .select
                } else {
                    session.tool = session.tool == .select ? .brush : .select
                }
            }
            BarCircleButton(symbol: "location.north.fill", active: session.transform != nil) {
                if session.transform == nil { session.startTransform() } else { session.applyTransform() }
            }
            BarCircleButton(symbol: "cube.transparent", active: session.perspective.isEnabled || session.paintPlane != nil) {
                session.show360Panel = true
            }
            .popover(isPresented: $session.show360Panel, arrowEdge: .top) { Drawing360Panel(session: session) }

            Spacer(minLength: 8)
            ViewModeControl(session: session)
            Spacer(minLength: 8)

            BarToolButton(symbol: "paintbrush.pointed.fill", active: session.tool == .brush) { session.tapPaintTool(.brush) }
                .popover(isPresented: Binding(get: { session.showBrushes && session.tool == .brush },
                                              set: { session.showBrushes = $0 }), arrowEdge: .top) { BrushPanel(session: session) }
            BarToolButton(symbol: "hand.point.up.left.fill", active: session.tool == .smudge) { session.tapPaintTool(.smudge) }
                .popover(isPresented: Binding(get: { session.showBrushes && session.tool == .smudge },
                                              set: { session.showBrushes = $0 }), arrowEdge: .top) { BrushPanel(session: session) }
            BarToolButton(symbol: "eraser.fill", active: session.tool == .eraser) { session.tapPaintTool(.eraser) }
                .popover(isPresented: Binding(get: { session.showBrushes && session.tool == .eraser },
                                              set: { session.showBrushes = $0 }), arrowEdge: .top) { BrushPanel(session: session) }
            BarToolButton(symbol: "square.on.square.fill", active: session.showLayers) { session.showLayers = true }
                .popover(isPresented: $session.showLayers, arrowEdge: .top) {
                    LayersPanel(session: session).frame(width: 400, height: 620)
                }
            Button { session.showColorPicker = true } label: {
                Circle()
                    .fill(Color(.sRGB, red: session.color.x, green: session.color.y, blue: session.color.z))
                    .frame(width: 34, height: 34)
                    .overlay(Circle().stroke(.white.opacity(0.85), lineWidth: 2))
            }
            // Glisser la pastille sur la toile : remplissage là où on la lâche.
            .simultaneousGesture(DragGesture(minimumDistance: 16, coordinateSpace: .global)
                .onChanged { session.colorDragLocation = $0.location }
                .onEnded { session.dropColor(at: $0.location) })
            .popover(isPresented: $session.showColorPicker, arrowEdge: .top) { ColorPanel(session: session) }
        }
        .padding(.horizontal, 18)
        .frame(height: 56)
        .background(Color(white: 0.16))
    }
}

/// Bouton rond sombre de gauche (Actions, Ajustements, Sélection, Transformation).
struct BarCircleButton: View {
    let symbol: String
    let active: Bool
    let action: () -> Void

    var body: some View {
        Button(action: action) {
            Image(systemName: symbol)
                .font(.system(size: 17, weight: .semibold))
                .foregroundStyle(.white)
                .frame(width: 40, height: 40)
                .background(Circle().fill(active ? Color.accentColor : Color(white: 0.08)))
        }
        .buttonStyle(.plain)
    }
}

/// Outil de droite : bleu quand il est actif.
struct BarToolButton: View {
    let symbol: String
    let active: Bool
    let action: () -> Void

    var body: some View {
        Button(action: action) {
            Image(systemName: symbol)
                .font(.system(size: 22, weight: .regular))
                .foregroundStyle(active ? Color.accentColor : Color.white.opacity(0.85))
                .frame(width: 44, height: 44)
        }
        .buttonStyle(.plain)
    }
}

/// Vue sphère / dépliée / fenêtre plane, au centre de la barre.
struct ViewModeControl: View {
    @Bindable var session: CanvasSession

    var body: some View {
        HStack(spacing: 10) {
            Button {
                session.toggleUnfold()
            } label: {
                Label(session.mode == .unfolded ? "Replier" : "Déplier",
                      systemImage: session.mode == .unfolded ? "globe" : "rectangle.expand.vertical")
                    .font(.callout.weight(.semibold))
                    .padding(.horizontal, 12)
                    .padding(.vertical, 7)
                    .background(Capsule().fill(Color.accentColor))
                    .foregroundStyle(.white)
            }
            .buttonStyle(.plain)
            Menu {
                Picker("Vue", selection: Binding(get: { session.mode }, set: { session.setMode($0) })) {
                    ForEach(ViewMode.allCases, id: \.self) { Text($0.label).tag($0) }
                }
                if session.mode == .flat {
                    Section("Face") {
                        ForEach(CubeFace.allCases, id: \.self) { face in Button(face.label) { session.showFace(face) } }
                    }
                }
                if session.mode != .unfolded {
                    Button("Redresser la vue", systemImage: "level") { session.straightenView() }
                    Toggle("Horizon verrouillé", isOn: Binding(get: { session.horizonLocked }, set: { session.setHorizonLocked($0) }))
                    Toggle("Regarder en bougeant l'iPad", systemImage: "gyroscope", isOn: Binding(get: { session.motionLookEnabled }, set: { session.setMotionLook($0) }))
                }
            } label: {
                Text(session.mode == .unfolded ? session.mode.label : "\(session.mode.label) · \(session.fovLabel)")
                    .font(.callout)
                    .monospacedDigit()
                    .foregroundStyle(.white.opacity(0.75))
            }
        }
    }
}

// MARK: - Colonne de gauche

/// Curseurs verticaux de taille et d'opacité, pipette, annuler / rétablir (comme la colonne de Procreate).
struct SideRail: View {
    @Bindable var session: CanvasSession

    /// Bornes réglées dans l'Atelier (Propriétés).
    private var sizeRange: ClosedRange<Double> {
        let s = session.settings
        let low = max(0.05, min(s.minSizeDegrees, s.maxSizeDegrees - 0.1))
        return low...max(low + 0.1, s.maxSizeDegrees)
    }

    private var opacityRange: ClosedRange<Double> {
        let s = session.settings
        let low = max(0, min(s.minOpacity, s.maxOpacity - 0.01))
        return low...max(low + 0.01, s.maxOpacity)
    }

    var body: some View {
        VStack(spacing: 18) {
            RailSlider(value: $session.settings.radiusDegrees, range: sizeRange, curve: 2) { session.showSizePreview = $0 }
            Button {
                session.showToast("Appui long sur la toile : pipette")
            } label: {
                RoundedRectangle(cornerRadius: 7).stroke(.white.opacity(0.85), lineWidth: 2).frame(width: 26, height: 26)
            }
            .buttonStyle(.plain)
            RailSlider(value: $session.settings.opacity, range: opacityRange)
            Button { session.undo() } label: { Image(systemName: "arrow.uturn.backward") }
                .disabled(!session.canUndo)
            Button { session.redo() } label: { Image(systemName: "arrow.uturn.forward") }
                .disabled(!session.canRedo)
        }
        .font(.system(size: 20))
        .foregroundStyle(.white.opacity(0.85))
        .padding(.vertical, 16)
        .frame(width: 54)
        .background(RoundedRectangle(cornerRadius: 16).fill(Color(white: 0.16)))
    }
}

/// Glissière verticale en capsule, poignée claire.
struct RailSlider: View {
    @Binding var value: Double
    let range: ClosedRange<Double>
    /// Exposant de la courbe : 2 donne plus de finesse en bas (petites tailles).
    var curve: Double = 1
    var onEditing: (Bool) -> Void = { _ in }
    private let height: CGFloat = 230

    var body: some View {
        let t = pow(min(1, max(0, (value - range.lowerBound) / (range.upperBound - range.lowerBound))), 1 / curve)
        ZStack(alignment: .bottom) {
            Capsule().fill(Color(white: 0.27)).frame(width: 40, height: height)
            Capsule().fill(Color(white: 0.85)).frame(width: 34, height: 22)
                .offset(y: -CGFloat(t) * (height - 26) - 2)
        }
        .frame(width: 40, height: height)
        .contentShape(Rectangle())
        .gesture(DragGesture(minimumDistance: 0)
            .onChanged { g in
                onEditing(true)
                let f = min(1, max(0, 1 - Double(g.location.y / height)))
                value = range.lowerBound + pow(f, curve) * (range.upperBound - range.lowerBound)
            }
            .onEnded { _ in onEditing(false) })
    }
}

// MARK: - Barre contextuelle

/// Réglages de l'outil ou de l'opération en cours, sous la barre du haut.
struct ContextBar: View {
    @Bindable var session: CanvasSession

    var body: some View {
        Group {
            if session.transform != nil {
                EmptyView()
            } else if session.perspectiveEditing {
                PerspectiveEditBar(session: session)
            } else if session.activeFilter != nil {
                FilterPanel(session: session)
            } else if session.tool != .brush, session.tool != .eraser, session.tool != .select {
                HStack(spacing: 14) {
                    Label(session.tool.label, systemImage: session.tool.symbol).font(.callout.weight(.semibold))
                    ToolOptions(session: session)
                    Button("Terminer") { session.tool = .brush }
                        .buttonStyle(.borderedProminent)
                }
                .padding(.horizontal, 16)
                .padding(.vertical, 10)
                .background(Capsule().fill(Color(white: 0.16)))
            }
        }
        .foregroundStyle(.white)
    }
}

/// Message bref (annuler, rétablir, copier et coller…) : bandeau gris sur toute la largeur, sous la barre du haut.
struct ToastView: View {
    let text: String

    var body: some View {
        Text(tr(text))
            .font(.system(size: 16))
            .foregroundStyle(.white.opacity(0.9))
            .frame(maxWidth: .infinity)
            .padding(.vertical, 6)
            .background(Color(white: 0.42).opacity(0.92))
            .transition(.opacity)
    }
}

// MARK: - Ajustements

struct AdjustmentsPanel: View {
    @Bindable var session: CanvasSession

    var body: some View {
        PanelContainer(title: "Ajustements", width: 340) {
            PanelSection {
                ForEach(FilterKind.allCases.filter(\.isColorAdjustment)) { kind in
                    PanelRow(kind.label) { session.showAdjustments = false; session.openFilter(kind) }
                }
            }
            PanelSection {
                ForEach(FilterKind.allCases.filter { !$0.isColorAdjustment }) { kind in
                    PanelRow(kind.label) { session.showAdjustments = false; session.openFilter(kind) }
                }
            }
            PanelSection {
                ForEach([PaintTool.liquify, .clone, .fill, .gradient], id: \.self) { tool in
                    PanelRow(tool.label, symbol: tool.symbol) { session.showAdjustments = false; session.tool = tool }
                }
            }
        }
    }
}

// MARK: - Actions

enum ActionsTab: String, CaseIterable {
    case add, canvas, share, video, prefs, help

    var label: String {
        switch self {
        case .add: tr("Ajouter")
        case .canvas: tr("Toile")
        case .share: tr("Partager")
        case .video: tr("Vidéo")
        case .prefs: tr("Préfs")
        case .help: tr("Aide")
        }
    }

    var symbol: String {
        switch self {
        case .add: "plus.square.on.square"
        case .canvas: "globe"
        case .share: "square.and.arrow.up"
        case .video: "play.fill"
        case .prefs: "switch.2"
        case .help: "questionmark.circle"
        }
    }
}

struct ActionsPanel: View {
    @Bindable var session: CanvasSession
    @State private var tab: ActionsTab = .add
    @State private var photo: PhotosPickerItem?
    @State private var confirmHalve = false

    var body: some View {
        PanelContainer(title: "Actions", width: 400) {
            HStack(spacing: 0) {
                ForEach(ActionsTab.allCases, id: \.self) { t in
                    Button { tab = t } label: {
                        VStack(spacing: 4) {
                            Image(systemName: t.symbol).font(.system(size: 20))
                            Text(t.label).font(.caption)
                        }
                        .frame(maxWidth: .infinity)
                        .foregroundStyle(tab == t ? Color.accentColor : .white.opacity(0.7))
                    }
                    .buttonStyle(.plain)
                }
            }
            .padding(.bottom, 4)
            switch tab {
            case .add: addTab
            case .canvas: canvasTab
            case .share: shareTab
            case .video: videoTab
            case .prefs: prefsTab
            case .help: helpTab
            }
        }
        .confirmationDialog("Diviser la résolution par deux ? Plus léger et plus rapide ; l'historique est vidé et les détails les plus fins sont perdus.",
                            isPresented: $confirmHalve, titleVisibility: .visible) {
            Button("Réduire") {
                session.showActions = false
                session.halveResolution()
            }
        }
        .onChange(of: photo) { _, item in
            guard let item else { return }
            photo = nil
            session.showActions = false
            Task {
                if let data = try? await item.loadTransferable(type: Data.self) { session.loadImport(data: data, name: "Photo") }
            }
        }
    }

    private var addTab: some View {
        Group {
            PanelSection {
                PanelRow("Insérer un fichier") { session.showActions = false; session.showImporter = true }
                PhotosPicker(selection: $photo, matching: .images) {
                    PanelRowLabel("Insérer une photo")
                }
                .buttonStyle(.plain)
                PanelRow("Ajouter du texte") { session.showActions = false; session.showTextSheet = true }
            }
            PanelSection {
                PanelRow("Coller une image") { session.showActions = false; session.pasteImport() }
                if session.copiedLayer != nil {
                    PanelRow("Coller le calque copié") { session.showActions = false; session.pasteLayer() }
                }
            }
        }
    }

    private var canvasTab: some View {
        Group {
            PanelSection {
                PanelToggle("Guides (grille sphérique)", isOn: $session.guidesEnabled)
                Picker("Espacement des guides", selection: $session.guideSpacing) {
                    ForEach([10.0, 15.0, 30.0, 45.0], id: \.self) { Text("\(Int($0))°").tag($0) }
                }
                .pickerStyle(.segmented)
                .padding(.horizontal, 14).padding(.vertical, 8)
                Menu {
                    ForEach(SymmetrySettings.Kind.allCases, id: \.self) { kind in Button(kind.label) { session.setSymmetry(kind) } }
                } label: {
                    PanelRowLabel("Symétrie : \(session.symmetry.kind.label)")
                }
                PanelRow("Tourner la sphère…") { session.showActions = false; session.showRotation = true }
                PanelToggle("Fenêtre de référence", isOn: $session.showReference)
            }
            PanelSection {
                Menu {
                    ForEach(ToneMapping.allCases, id: \.self) { curve in Button(curve.label) { session.toneMapping = curve } }
                } label: { PanelRowLabel("Affichage : \(session.toneMapping.label)") }
                HStack {
                    Text("Exposition").foregroundStyle(.white.opacity(0.85))
                    Slider(value: $session.exposure, in: -16...6)
                    Text(String(format: tr("%+.1f"), session.exposure)).monospacedDigit().frame(width: 48)
                }
                .padding(.horizontal, 14).padding(.vertical, 8)
                PanelToggle("Zébrures (zones écrêtées)", isOn: $session.zebra)
                Menu {
                    ForEach(BlendSpace.allCases, id: \.self) { space in Button(space.label) { session.setBlendSpace(space) } }
                } label: { PanelRowLabel("Fusion : \(session.blendSpace.label)") }
            }
            PanelSection {
                PanelRow("Lumières (soleil, softbox, ciel)…") { session.showActions = false; session.showLights = true }
                PanelToggle("Aperçu d'éclairage et mesures", isOn: $session.showLightingPreview)
                PanelToggle("Aperçu sur un modèle 3D", isOn: $session.showModelPreview)
            }
            PanelSection {
                PanelToggle("Ligne de temps (animation)", isOn: $session.showTimeline)
                PanelRow("Animation du calque…") { session.showActions = false; session.showTimeline = true; session.showAnimationPanel = true }
                if session.isAnimated {
                    PanelRow("Exporter l'animation…") { session.showActions = false; session.showAnimationExport = true }
                }
            }
            PanelSection {
                PanelRow("Instantanés…") { session.showActions = false; session.showSnapshots = true }
                if session.stack.width >= 4096 {
                    PanelRow("Réduire la résolution : \(session.stack.width / 1024)K → \(session.stack.width / 2048)K") { confirmHalve = true }
                } else {
                    PanelRowLabel("Résolution : \(session.stack.width) × \(session.stack.height)")
                }
                PanelRow("Enregistrer maintenant") { session.saveProject() }
            }
        }
    }

    private var shareTab: some View {
        Group {
            PanelSection {
                ForEach(ExportKind.allCases, id: \.self) { kind in
                    PanelRow(kind.label) {
                        session.exportKind = kind
                        session.showActions = false
                        session.showExport = true
                    }
                }
            }
            PanelSection {
                PanelRow("Cubemap, lot de résolutions, orientation…") {
                    session.showActions = false
                    session.showExport = true
                }
            }
        }
    }

    private var videoTab: some View {
        PanelSection {
            PanelToggle("Enregistrer le timelapse", isOn: $session.timelapseEnabled)
            PanelRow("Exporter la vidéo (\(session.timelapseFrames) images)…") {
                session.showActions = false
                session.showTimelapse = true
            }
        }
    }

    private var prefsTab: some View {
        Group {
            PanelSection {
                Menu {
                    ForEach(Preferences.Theme.allCases, id: \.self) { theme in Button(theme.label) { session.preferences.theme = theme } }
                } label: { PanelRowLabel("Thème : \(session.preferences.theme.label)") }
                PanelToggle("Mode gaucher", isOn: $session.preferences.leftHanded)
                PanelToggle("Forme parfaite (tracer puis maintenir)", isOn: $session.quickShapeEnabled)
                PanelToggle("Pression → taille", isOn: $session.settings.pressureAffectsSize)
                PanelToggle("Pression → opacité", isOn: $session.settings.pressureAffectsOpacity)
            }
            PanelSection {
                PanelRow("Toutes les préférences…") { session.showActions = false; session.showPreferences = true }
            }
        }
    }

    private var helpTab: some View {
        PanelSection {
            VStack(alignment: .leading, spacing: 8) {
                helpLine("Pencil", session.preferences.fingerPainting ? "peindre (le doigt aussi)" : "peindre (seul le Pencil dessine)")
                helpLine(session.preferences.fingerPainting ? "2 doigts glissés" : "1 ou 2 doigts glissés", "regarder autour (tourner la sphère)")
                helpLine("Pincer", "zoomer (champ de vision)")
                helpLine("2 doigts tournés", "pencher la vue (horizon déverrouillé)")
                helpLine("Tap 2 doigts", session.preferences.twoFingerDoubleTap.label)
                helpLine("Tap 3 doigts", session.preferences.threeFingerDoubleTap.label)
                helpLine("Tap 4 doigts", session.preferences.fourFingerTap.label)
                helpLine("Appui long au doigt", "pipette")
                helpLine("Frotter à 3 doigts", "effacer le calque")
                helpLine("Glisser la pastille", "remplir là où on lâche la couleur")
                helpLine("Déplier", "voir tout le panorama à plat")
            }
            .padding(14)
            PanelRow("Licences et confidentialité…", symbol: "info.circle") {
                session.showActions = false
                session.showAbout = true
            }
        }
    }

    private func helpLine(_ gesture: String, _ effect: String) -> some View {
        HStack(alignment: .top) {
            Text(tr(gesture)).fontWeight(.semibold).frame(width: 150, alignment: .leading)
            Text(tr(effect)).foregroundStyle(.white.opacity(0.75))
        }
        .font(.callout)
    }
}

// MARK: - Briques des panneaux

/// Panneau flottant sombre à coins arrondis, titre en gras.
struct PanelContainer<Content: View>: View {
    let title: String
    let width: CGFloat
    @ViewBuilder let content: Content

    var body: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 14) {
                Text(tr(title)).font(.system(size: 28, weight: .bold)).foregroundStyle(.white.opacity(0.85))
                content
            }
            .padding(20)
        }
        .frame(width: width)
        .frame(maxHeight: 700)
        .background(Color(white: 0.2))
        .environment(\.colorScheme, .dark)
        .presentationCompactAdaptation(.popover)
    }
}

/// Groupe de lignes sur fond plus sombre.
struct PanelSection<Content: View>: View {
    @ViewBuilder let content: Content

    var body: some View {
        VStack(spacing: 0) { content }
            .background(RoundedRectangle(cornerRadius: 14).fill(Color(white: 0.15)))
    }
}

struct PanelRowLabel: View {
    let text: String
    var symbol: String?

    init(_ text: String, symbol: String? = nil) {
        self.text = text
        self.symbol = symbol
    }

    var body: some View {
        HStack(spacing: 10) {
            if let symbol { Image(systemName: symbol).frame(width: 22) }
            Text(tr(text))
            Spacer()
        }
        .font(.system(size: 18))
        .foregroundStyle(.white.opacity(0.85))
        .padding(.horizontal, 16)
        .padding(.vertical, 13)
        .contentShape(Rectangle())
    }
}

struct PanelRow: View {
    let text: String
    var symbol: String?
    let action: () -> Void

    init(_ text: String, symbol: String? = nil, action: @escaping () -> Void) {
        self.text = text
        self.symbol = symbol
        self.action = action
    }

    var body: some View {
        Button(action: action) { PanelRowLabel(text, symbol: symbol) }
            .buttonStyle(.plain)
    }
}

struct PanelToggle: View {
    let text: String
    @Binding var isOn: Bool

    init(_ text: String, isOn: Binding<Bool>) {
        self.text = text
        _isOn = isOn
    }

    var body: some View {
        Toggle(tr(text), isOn: $isOn)
            .font(.system(size: 18))
            .foregroundStyle(.white.opacity(0.85))
            .padding(.horizontal, 16)
            .padding(.vertical, 9)
    }
}

/// Cercle à la taille réelle du pinceau, au centre de la toile, pendant le réglage de taille.
struct BrushSizePreview: View {
    @Bindable var session: CanvasSession

    var body: some View {
        GeometryReader { geo in
            let parameters = session.view.parameters(aspect: Double(geo.size.width / max(geo.size.height, 1)))
            let radiansPerPoint = parameters.pixelAngle(viewportHeight: Double(geo.size.height))
            let diameter = CGFloat(2 * session.settings.radius(pressure: 1) / max(radiansPerPoint, 1e-6))
            Circle()
                .stroke(Color.white, lineWidth: 2)
                .background(Circle().stroke(Color.black.opacity(0.6), lineWidth: 4))
                .frame(width: min(diameter, geo.size.height * 2), height: min(diameter, geo.size.height * 2))
                .position(x: geo.size.width / 2, y: geo.size.height / 2)
        }
        .ignoresSafeArea()
    }
}
