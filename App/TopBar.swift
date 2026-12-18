import PhotosUI
import PRCore
import PRImaging
import PRStorage
import SwiftUI

// Panneaux de la barre du projet, barre contextuelle, messages et briques communes aux panneaux.
// La barre d'outils, le bloc du pinceau et la barre du projet sont dans ToolDock.swift.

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
        if hasUnsavedChanges { saveProject(silently: true, thumbnailNow: true) }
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
}

// MARK: - Barre contextuelle

/// Réglages de l'outil ou de l'opération en cours, en haut au centre.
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

/// Message bref (annuler, rétablir, copier et coller…) : pastille en haut au centre.
struct ToastView: View {
    let text: String

    var body: some View {
        Text(tr(text))
            .font(.system(size: 16))
            .foregroundStyle(.white.opacity(0.9))
            .padding(.horizontal, 18)
            .padding(.vertical, 9)
            .background(Capsule().fill(DockStyle.background))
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

// MARK: - Panneaux de la barre du projet

/// Entrées de la barre du projet qui ouvrent un panneau.
enum ProjectSection: String, CaseIterable {
    case files, animation, options, help

    var label: String {
        switch self {
        case .files: tr("Importer et exporter")
        case .animation: tr("Animation")
        case .options: tr("Options")
        case .help: tr("Aide")
        }
    }

    var symbol: String {
        switch self {
        case .files: "square.and.arrow.down"
        case .animation: "film"
        case .options: "gearshape"
        case .help: "questionmark.circle"
        }
    }
}

struct ProjectPanel: View {
    @Bindable var session: CanvasSession
    let section: ProjectSection
    @State private var photo: PhotosPickerItem?
    @State private var confirmHalve = false

    var body: some View {
        PanelContainer(title: section.label, width: 400) {
            switch section {
            case .files:
                PanelHeading("Importer")
                addTab
                PanelHeading("Exporter")
                shareTab
            case .animation: animationTab
            case .options:
                PanelHeading("Toile")
                canvasTab
                PanelHeading("Préférences")
                prefsTab
            case .help: helpTab
            }
        }
        .confirmationDialog("Diviser la résolution par deux ? Plus léger et plus rapide ; l'historique est vidé et les détails les plus fins sont perdus.",
                            isPresented: $confirmHalve, titleVisibility: .visible) {
            Button("Réduire") {
                session.menuSection = nil
                session.halveResolution()
            }
        }
        .onChange(of: photo) { _, item in
            guard let item else { return }
            photo = nil
            session.menuSection = nil
            Task {
                if let data = try? await item.loadTransferable(type: Data.self) { session.loadImport(data: data, name: "Photo") }
            }
        }
    }

    private var addTab: some View {
        Group {
            PanelSection {
                PanelRow("Insérer un fichier") { session.menuSection = nil; session.showImporter = true }
                PhotosPicker(selection: $photo, matching: .images) {
                    PanelRowLabel("Insérer une photo")
                }
                .buttonStyle(.plain)
                PanelRow("Scanner autour de soi") { session.menuSection = nil; session.showScan = true }
                PanelRow("Ajouter du texte") { session.menuSection = nil; session.showTextSheet = true }
            }
            PanelSection {
                PanelRow("Coller une image") { session.menuSection = nil; session.pasteImport() }
                if session.copiedLayer != nil {
                    PanelRow("Coller le calque copié") { session.menuSection = nil; session.pasteLayer() }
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
                PanelRow("Tourner la sphère…") { session.menuSection = nil; session.showRotation = true }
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
                PanelRow("Lumières (soleil, softbox, ciel)…") { session.menuSection = nil; session.showLights = true }
                PanelToggle("Aperçu d'éclairage et mesures", isOn: $session.showLightingPreview)
                PanelToggle("Aperçu sur un modèle 3D", isOn: $session.showModelPreview)
            }
            PanelSection {
                PanelRow("Instantanés…") { session.menuSection = nil; session.showSnapshots = true }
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
                        session.menuSection = nil
                        session.showExport = true
                    }
                }
            }
            PanelSection {
                PanelRow("Cubemap, lot de résolutions, orientation…") {
                    session.menuSection = nil
                    session.showExport = true
                }
            }
        }
    }

    private var animationTab: some View {
        Group {
            PanelSection {
                PanelToggle("Ligne de temps (animation)", isOn: $session.showTimeline)
                PanelRow("Animation du calque…") { session.menuSection = nil; session.showTimeline = true; session.showAnimationPanel = true }
                if session.isAnimated {
                    PanelRow("Exporter l'animation…") { session.menuSection = nil; session.showAnimationExport = true }
                }
            }
            PanelSection {
                PanelToggle("Enregistrer le timelapse", isOn: $session.timelapseEnabled)
                PanelRow("Exporter la vidéo (\(session.timelapseFrames) images)…") {
                    session.menuSection = nil
                    session.showTimelapse = true
                }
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
                PanelRow("Toutes les préférences…") { session.menuSection = nil; session.showPreferences = true }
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
                helpLine("Glisser sur la jauge", "régler la taille ou l'opacité du pinceau")
                helpLine("Point sous la jauge", "passer de la taille à l'opacité")
                helpLine("Toucher l'outil actif", "choisir un autre pinceau")
                helpLine("Bouton +", "tous les outils, et les raccourcis de la barre")
                helpLine("Glisser la pastille", "remplir là où on lâche la couleur")
                helpLine("Déplier", "voir tout le panorama à plat")
            }
            .padding(14)
            PanelRow("Licences et confidentialité…", symbol: "info.circle") {
                session.menuSection = nil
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

/// Panneau flottant sombre à coins arrondis, titre en haut.
struct PanelContainer<Content: View>: View {
    let title: String
    let width: CGFloat
    @ViewBuilder let content: Content

    var body: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 14) {
                Text(tr(title)).font(.system(size: 20, weight: .semibold)).foregroundStyle(.white.opacity(0.9))
                content
            }
            .padding(20)
        }
        .frame(width: width)
        .frame(maxHeight: 700)
        .background(DockStyle.background)
        .environment(\.colorScheme, .dark)
        .presentationCompactAdaptation(.popover)
    }
}

/// Titre d'une partie de panneau.
struct PanelHeading: View {
    let text: String

    init(_ text: String) { self.text = text }

    var body: some View {
        Text(tr(text)).font(.system(size: 17, weight: .semibold)).foregroundStyle(.white.opacity(0.6))
    }
}

/// Groupe de lignes sur fond plus sombre.
struct PanelSection<Content: View>: View {
    @ViewBuilder let content: Content

    var body: some View {
        VStack(spacing: 0) { content }
            .background(RoundedRectangle(cornerRadius: 14).fill(Color.white.opacity(0.07)))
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

/// Cercle à la taille réelle du pinceau, au centre de la toile, quand il est trop grand pour la bulle de la jauge.
struct BrushSizePreview: View {
    @Bindable var session: CanvasSession

    var body: some View {
        let diameter = session.brushDiameterOnScreen
        if diameter > 84 {
            GeometryReader { geo in
                let shown = min(diameter, geo.size.height * 2)
                Circle()
                    .stroke(Color.white, lineWidth: 2)
                    .background(Circle().stroke(Color.black.opacity(0.6), lineWidth: 4))
                    .frame(width: shown, height: shown)
                    .position(x: geo.size.width / 2, y: geo.size.height / 2)
            }
            .ignoresSafeArea()
        }
    }
}
