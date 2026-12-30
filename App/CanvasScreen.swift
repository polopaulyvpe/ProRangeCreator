import MetalKit
import PRCore
import PREngine
import PRImaging
import PRStorage
import simd
import SwiftUI
import UIKit

enum PaintTool: String, CaseIterable {
    case brush
    case eraser
    case smudge
    case clone
    case fill
    case gradient
    case select
    case liquify
    case effect

    var label: String {
        switch self {
        case .brush: tr("Pinceau")
        case .eraser: tr("Gomme")
        case .smudge: tr("Doigt")
        case .clone: tr("Clonage")
        case .fill: tr("Remplissage")
        case .gradient: tr("Dégradé")
        case .select: tr("Sélection")
        case .liquify: tr("Déformer")
        case .effect: tr("Pinceau d'effet")
        }
    }

    var symbol: String {
        switch self {
        case .brush: "paintbrush.pointed"
        case .eraser: "eraser"
        case .smudge: "hand.point.up.left"
        case .clone: "square.on.square.dashed"
        case .fill: "drop"
        case .gradient: "circle.lefthalf.striped.horizontal"
        case .select: "lasso"
        case .liquify: "tornado"
        case .effect: "wand.and.rays"
        }
    }

    /// Outils qui lisent les pixels pendant le trait : chemin CPU.
    // Le doigt n'en fait pas partie : il a son kernel GPU (`StackCanvas.smudge`).
    var needsCPU: Bool { self == .clone || self == .liquify || self == .effect }
}

/// État de l'écran Toile : un calque, l'historique, la vue, les outils et l'affichage.
@MainActor
@Observable
final class CanvasSession {
    static let canvasWidth = 8192
    static let morphDuration = 0.6
    static let maxRecentColors = 10

    /// La pile est une classe : `layersVersion` signale ses changements à SwiftUI.
    @ObservationIgnored private(set) var stack = LayerStack(width: CanvasSession.canvasWidth, height: CanvasSession.canvasWidth / 2)
    private(set) var history = UndoRedoManager()
    var layersVersion = 0
    var activeID = UUID()
    private(set) var paintingMask = false
    /// Calques garantis par la mémoire disponible au dernier contrôle (voir `MemoryBudget`).
    private(set) var guaranteedLayers = LayerStack.maxLayers
    var showLayers = false
    /// Calques ajoutés à la sélection multiple du panneau (le calque actif en fait toujours partie).
    var layerSelection: Set<UUID> = []
    /// Suppression refusée : l'un des éléments est verrouillé.
    var lockedDeleteAlert = false
    /// Presse-papiers de l'app (Copier dans les options du calque).
    @ObservationIgnored var copiedLayer: TiledLayer?
    /// La feuille d'export s'ouvre sur « calque actif seulement » (Partager un calque).
    var exportActiveLayerOnly = false
    @ObservationIgnored var propertyEditID: UUID?
    // Interface (voir ToolDock.swift et TopBar.swift)
    var showingGallery = true
    /// Change quand une vignette vient d'être écrite : la galerie la relit.
    var thumbnailRevision = 0
    /// Scan de l'environnement avec la caméra (voir ScanUI.swift).
    var showScan = false
    /// Loupe de la pipette, tant que le doigt est posé.
    var eyedropper: EyedropperLoupe?
    @ObservationIgnored var eyedropperTiles = EyedropperTiles()
    /// Réglage de taille en cours : un cercle montre la taille du pinceau sur la toile.
    var showSizePreview = false
    /// Panneau ouvert depuis la barre du projet.
    var menuSection: ProjectSection?
    /// Ligne dépliée à côté de la barre d'outils.
    var dockPanel: DockPanel?
    var showAdjustments = false
    var showBrushes = false
    var exportKind: ExportKind = .exr
    var toast: String?
    /// Gestes de navigation en cours : la grille s'affiche pour qu'on voie la sphère tourner.
    var isNavigating = false
    /// Change quand la vue a bougé : `view` est hors observation, les surcouches posées sur la toile (boîte de transformation,
    /// tracé du lasso) lisent ce compteur pour la suivre.
    var viewRevision = 0
    @ObservationIgnored var lastDrawnView: ViewState?
    /// Change à chaque opération (vignettes des calques).
    var historyRevision = 0
    @ObservationIgnored var toastTask: Task<Void, Never>?
    @ObservationIgnored var structureBeforeEdit: [StackItem]?

    /// Créé par le coordinateur Metal (il faut le GPU).
    @ObservationIgnored var canvas: StackCanvas?
    @ObservationIgnored var device: (any MTLDevice)? = MTLCreateSystemDefaultDevice()

    // Fichier (voir ProjectFiles.swift)
    var projectName = "Sans titre"
    var projectCreatedAt = Date()
    /// Fichier du projet (nil tant qu'il n'a jamais été enregistré).
    var projectURL: URL?
    var hasUnsavedChanges = false
    @ObservationIgnored var autosaveTask: Task<Void, Never>?
    /// Écritures des sauvegardes automatiques, l'une après l'autre hors du fil principal.
    @ObservationIgnored let saveQueue = ProjectSaveQueue()
    /// Dernière capture de la vue dépliée (vignette de la galerie).
    /// Rendu hors écran (vignette de la galerie, timelapse), fourni par la vue Metal.
    @ObservationIgnored var renderer: PanoramaRenderer?
    var showProjects = false
    var showSnapshots = false
    var showExport = false
    var fileMessage: String?
    var isExporting = false
    var exportProgress = 0.0
    var lastExportURLs: [URL] = []
    @ObservationIgnored var exportCancel: CancelFlag?
    /// Lu à chaque image et modifié par les gestes : hors observation pour ne pas redessiner SwiftUI en continu.
    @ObservationIgnored var view: ViewState = {
        var state = ViewState()
        state.canvasWidth = CanvasSession.canvasWidth
        return state
    }()

    private(set) var mode: ViewMode = .sphere
    private(set) var horizonLocked = false
    private(set) var fovDegrees = 90.0
    /// Champ de vision affiché, au dixième de degré sous 10° (zoom jusqu'au pixel près).
    var fovLabel: String { fovDegrees < 10 ? String(format: tr("%.1f°"), fovDegrees) : "\(Int(fovDegrees))°" }
    private(set) var historyCanUndo = false
    private(set) var historyCanRedo = false
    /// Un lasso pas encore fermé s'annule morceau par morceau, avant l'historique.
    var canUndo: Bool { historyCanUndo || (tool == .select && !lassoPoints.isEmpty) }
    var canRedo: Bool { historyCanRedo || (tool == .select && !lassoRedo.isEmpty) }
    var recentColors: [SIMD3<Double>] = []
    private(set) var blendSpace: BlendSpace = .perceptual
    var tool: PaintTool = .brush {
        didSet {
            // On quitte la sélection : un tracé à main levée resté ouvert est fermé.
            if oldValue == .select, tool != .select, !lassoPoints.isEmpty { closeLasso() }
        }
    }
    var brush = BrushSettings.defaultBrush {
        didSet { rememberBrushesSoon() }
    }
    var eraser = BrushSettings.defaultEraser {
        didSet { rememberBrushesSoon() }
    }
    /// Pinceau de la bibliothèque choisi pour le pinceau et pour la gomme (mémoire de taille et d'opacité, voir BrushMemory).
    var brushID: String?
    var eraserID: String?
    @ObservationIgnored var brushMemoryTask: Task<Void, Never>?
    /// Fichier de « Mes pinceaux » d'où viennent le pinceau et la gomme (nil : pinceau intégré ou jamais enregistré).
    var brushFile: URL?
    var eraserFile: URL?
    /// Couleur courante, composantes encodées sRGB dans [0, 1].
    var color: SIMD3<Double> = [0.15, 0.35, 0.85]
    /// Couleur secondaire (dynamique de couleur), en sRGB encodé comme `color`.
    var secondaryColor: SIMD3<Double> = [0.95, 0.85, 0.3]
    var toneMapping: ToneMapping = .clip
    var exposure = 0.0
    /// Intensité HDR de la couleur, en EV : la couleur peinte vaut couleur × 2^EV (lampes, soleil, reflets).
    var colorEV = 0.0
    /// Zébrures sur les zones écrêtées à l'affichage (luminance exposée ≥ 1).
    var zebra = false
    /// Panneau des lumières (soleil, disque, softbox, ciel physique) et aperçu d'éclairage (sphères, mesures).
    var showLights = false
    var showLightingPreview = false {
        didSet { if showLightingPreview { scheduleLightingRefresh() } }
    }
    var lightingSpheres: [CGImage] = []
    var lightingStats: LuminanceStats?
    /// Radiance au centre de la vue (sonde), en RGB linéaire.
    var probe: SIMD3<Float>?
    @ObservationIgnored var lightingTask: Task<Void, Never>?
    /// Lumière du calque actif en cours de réglage (montrée avant d'être validée dans l'historique).
    var editingLight: LightSource?

    // Animation (voir AnimationUI.swift)
    var timeline = Timeline()
    /// Image affichée et peinte.
    private(set) var currentFrame = 0
    var isPlaying = false
    var showTimeline = false
    var showAnimationPanel = false
    var showAnimationExport = false
    /// Clé automatique : régler l'opacité ou une lumière pose une clé à l'image courante.
    var autoKey = false
    var onionEnabled = true
    var onionBefore = 1
    var onionAfter = 1
    let frameEvaluator = FrameEvaluator()
    @ObservationIgnored var playbackStart: (time: CFTimeInterval, frame: Int)?
    @ObservationIgnored var lightRenderTask: Task<Void, Never>?
    @ObservationIgnored var onionTask: Task<Void, Never>?
    /// Change quand l'animation (clés, cellules) change : la ligne de temps se redessine.
    var animationRevision = 0

    // Performances (voir PerformanceUI.swift)
    var showPerformance = false
    var performanceSummary = PerformanceSummary()
    @ObservationIgnored var performance = PerformanceLog()
    @ObservationIgnored var performanceStart = CACurrentMediaTime()
    @ObservationIgnored var lastFrameTime: CFTimeInterval = 0
    /// À 120 Hz, une image a 8,3 ms : au-delà, de façon répétée pendant un geste, l'affichage passe à 60 Hz réguliers.
    @ObservationIgnored var adaptiveQuality = AdaptiveQuality(budget: 8.3)
    @ObservationIgnored var lastTouchTime: CFTimeInterval?
    @ObservationIgnored var performanceSummaryTime: CFTimeInterval = 0

    // Regard au gyroscope (voir ImmersiveUI.swift)
    var motionLookEnabled = false
    @ObservationIgnored var motionLook: MotionLook?

    // Aperçu sur un modèle 3D (voir ModelPreviewUI.swift)
    var showModelPreview = false {
        didSet { if showModelPreview { scheduleModelRefresh() } }
    }
    var modelBackground = true
    var modelPreviewRevision = 0
    let modelPreview = ModelPreviewStore()
    @ObservationIgnored var modelTask: Task<Void, Never>?

    /// Change pour mettre à jour la ligne de temps quand l'image courante change.
    func setCurrentFrame(_ frame: Int) {
        currentFrame = min(max(0, frame), timeline.frameCount - 1)
    }
    var showColorPicker = false

    // Outils sphériques (voir SphereToolsUI.swift)
    var symmetry = SymmetrySettings()
    var guidesEnabled = false
    var guideSpacing = 15.0
    var gradientShape: SphericalGradient.Shape = .linear
    var fillThreshold = 0.1
    var smudgeStrength = 0.6
    /// Doigt : la couleur reprise est fondue (0 = nette) ; il ne rend jamais la peinture plus transparente.
    var smudgeBlur = 0.3
    var smudgeKeepsCoverage = true
    // Fenêtre de référence (voir ReferenceWindow.swift)
    var showReference = false {
        didSet { if showReference { scheduleReferenceRefresh() } }
    }
    var referenceMode: ReferenceMode = .canvas
    var referenceCanvas: CGImage?
    var referencePhoto: CGImage?
    @ObservationIgnored var referenceTask: Task<Void, Never>?
    /// Pastille de couleur glissée vers la toile (position à l'écran), nil sinon.
    var colorDragLocation: CGPoint?
    var cloneSource: Vec3?
    var showRotation = false
    /// Aperçu de rotation de la sphère, en degrés (lacet, tangage, roulis).
    var sphereRotation: SIMD3<Double> = .zero
    @ObservationIgnored var warp: WarpEngine?
    @ObservationIgnored var cloneSampler: LayerSampler?
    @ObservationIgnored var cloneRotation = matrix_identity_double3x3
    @ObservationIgnored var gradientStart: Vec3?
    @ObservationIgnored var lastDirection: Vec3?
    @ObservationIgnored var smudgePrevious: [Vec3] = []
    @ObservationIgnored var lastAspect = 1.5

    // Dessin 360 (voir Drawing360UI.swift)
    var show360Panel = false
    var perspective = PerspectiveSettings()
    /// Poignées des points de fuite affichées sur la toile.
    var perspectiveEditing = false
    var perspectiveSelection: UUID?
    var paintPlaneKind: PaintPlaneKind = .none
    var paintPlane: PaintPlane?
    var paintPlaneGrid = true
    var bookmarks: [ViewBookmark] = []
    /// La rotation (panneau partagé avec celle de la sphère) ne concerne que le calque actif.
    var rotationLayerOnly = false
    /// Grand cercle du trait en cours ; choisi après quelques points de mouvement (`strokeLockPending`).
    @ObservationIgnored var strokeLock: GreatCircleLock?
    @ObservationIgnored var strokeLockPending = false
    @ObservationIgnored var strokeLockStart = Vec3(0, 0, -1)
    /// Facteur d'espacement des tampons sur le plan, recalculé à chaque point du trait.
    @ObservationIgnored var planeSpacingScale = 1.0
    @ObservationIgnored var lookAnimation: (from: ViewLook, to: ViewLook, start: CFTimeInterval)?
    @ObservationIgnored var bookmarkIndex = -1

    // Sélection (voir SelectionUI.swift)
    @ObservationIgnored var selection: SelectionMask?
    var hasSelection = false
    var selectionKind: SelectionKind = .freehand
    var selectionCombine: SelectionCombine = .add
    var selectionThreshold = 0.1
    /// Rectangle ou ellipse en cours, en NDC (affiché par-dessus la toile).
    var selectionDrag: [SIMD2<Double>] = []
    /// Tracé à main levée en cours, sur la sphère : il reste ouvert entre deux touchers jusqu'à ce qu'on le ferme.
    var lassoPoints: [Vec3] = []
    /// Début de chaque toucher du tracé ouvert (annuler retire le dernier morceau) et morceaux annulés (rétablir les remet).
    @ObservationIgnored var lassoTouches: [Int] = []
    var lassoRedo: [[Vec3]] = []
    @ObservationIgnored var lassoTouchStart = 0
    @ObservationIgnored var lassoClosing = false
    /// Un doigt ou le Pencil trace la sélection en ce moment.
    @ObservationIgnored var selectionTouchActive = false
    @ObservationIgnored var automaticStart: (ndc: SIMD2<Double>, direction: Vec3, threshold: Double)?
    var selectionColorFill = false
    var savedSelections: [SavedSelection] = []
    var showFeather = false
    var showSavedSelections = false
    /// Taille de la vue de la toile, en points (poignées et tracés à l'écran).
    @ObservationIgnored var viewSize = CGSize(width: 1180, height: 820)

    // Transformation (voir TransformUI.swift)
    var transform: FreeTransform?
    var transformMode: TransformMode = .uniform
    var transformSnapping = false
    var transformAdvancedMesh = false
    var transformFilter: ResamplingFilter = .bilinear
    /// Largeur et hauteur affichées pendant qu'on étire.
    var transformSize: SIMD2<Int>?
    var transformFromSelection = false
    @ObservationIgnored var transformWork: TransformWork?
    @ObservationIgnored var transformDrag: TransformDrag?

    // Lot C (voir DeformationUI.swift)
    var liquifyMode: LiquifyMode = .push
    var liquifyStrength = 0.6
    var quickShapeEnabled = true
    var showTextSheet = false

    // Phase 6 (voir AdjustmentsUI.swift)
    var activeFilter: FilterKind?
    var filterSettings = FilterSettings()
    var filterPreviewIsLive = false

    // Phase 7 (voir ImportUI.swift, BrushLibraryUI.swift)
    var pendingImport: PendingImport?
    var showImporter = false
    var isDecodingImport = false
    var showBrushLibrary = false
    var showBrushStudio = false
    /// Points de réinitialisation des pinceaux (Atelier > À propos), par nom.
    var brushResetPoints: [String: BrushResetPoint] = [:]
    var showTimelapse = false
    var interfaceHidden = false
    var showPreferences = false
    var showAbout = false
    var preferences = Preferences.decode(UserDefaults.standard.data(forKey: "preferences")) {
        didSet { UserDefaults.standard.set(preferences.encoded(), forKey: "preferences") }
    }
    /// Désactivé par défaut : une capture après chaque opération coûte du temps.
    var timelapseEnabled = false
    var timelapseFrames = 0
    @ObservationIgnored var timelapse: TimelapseRecorder?
    @ObservationIgnored var timelapseCaptureRequested = false
    @ObservationIgnored var previousDabCenter: Vec3?
    @ObservationIgnored var strokeRandom = StrokeRandom(seed: 1)
    /// Stabilisation du trait en cours (nil si le pinceau n'en a pas).
    @ObservationIgnored var stabilizer: StrokeStabilizer?
    // Contexte du trait en cours (effilement, vitesse, inclinaison, tirages du grain et de la forme).
    @ObservationIgnored var strokeDistance = 0.0
    @ObservationIgnored var strokeSpeed = 0.0
    @ObservationIgnored var strokeTilt = 0.0
    @ObservationIgnored var lastMoveTime: CFTimeInterval = 0
    /// Vitesse mesurée à l'écran (voir `StrokeSpeed`) et dernier point de mesure.
    @ObservationIgnored var speedMeter = StrokeSpeed()
    @ObservationIgnored var speedFrom: (ndc: SIMD2<Double>, time: Double)?
    @ObservationIgnored var strokeGrainOffset = SIMD2<Double>.zero
    @ObservationIgnored var strokeRotationOffset = 0.0
    /// Dernier azimut connu du Pencil (dans le plan tangent), tirages de couleur du trait.
    @ObservationIgnored var strokeAzimuth: Double?
    @ObservationIgnored var strokeColorDraw = ColorDraw.none
    /// Mélange humide : une réserve par copie de symétrie, et la toile d'avant le trait d'où elles prennent la couleur.
    @ObservationIgnored private var wetMixers: [WetMixer] = []
    @ObservationIgnored private var wetSampler: LayerSampler?
    /// Forme parfaite : trait en points d'écran, point et instant où le stylet s'est posé sans bouger, forme reconnue,
    /// point du stylet quand elle est apparue, dernier point du stylet, doigt posé (forme contrainte).
    @ObservationIgnored var quickShapePoints: [SIMD2<Double>] = []
    @ObservationIgnored var quickShapeHold: (point: SIMD2<Double>, time: CFTimeInterval)?
    @ObservationIgnored var quickShape: ScreenShape?
    @ObservationIgnored var quickShapeGrab = SIMD2<Double>.zero
    @ObservationIgnored var quickShapePen = SIMD2<Double>.zero
    @ObservationIgnored var quickShapeConstrained = false
    @ObservationIgnored var quickShapePressure = 1.0
    @ObservationIgnored var quickShapeLastMove: CFTimeInterval = 0
    @ObservationIgnored var quickShapeTimer: Timer?
    @ObservationIgnored var quickShapeApplied = false

    @ObservationIgnored private var sampler = SphericalStrokeSampler()
    /// Pinceau double : le secondaire a son propre espacement, ses propres tirages.
    @ObservationIgnored private var secondaryRandom = StrokeRandom(seed: 2)
    /// Pinceau et gomme : dabs posés le long d'une courbe lisse (pression et inclinaison interpolées dab par dab).
    @ObservationIgnored private var brushPath = SplineStrokeSampler()
    @ObservationIgnored private var secondaryPath = SplineStrokeSampler()
    /// Dabs du trait à masque avec leur distance au départ : l'effilement de fin les reprend au lever.
    @ObservationIgnored var strokeRecords: [(dab: SphericalDab, distance: Double)] = []
    /// Horloge de la toile (secondes depuis l'ouverture de la session) : humidité de la peinture (voir `WetMap`).
    private let clockEpoch = CACurrentMediaTime() - 1
    var canvasClock: Float { Float(CACurrentMediaTime() - clockEpoch) }
    /// Instant et tirage entier du trait en cours (poils des pinceaux à médium).
    @ObservationIgnored private var strokeClock: Float = 0
    @ObservationIgnored private var strokeMediumSeed: Float = 0
    /// Huile : une réserve de peinture par copie de symétrie, qui se salit de la peinture fraîche traversée, et le calque
    /// d'avant le trait où elle la prend.
    @ObservationIgnored private var reservoirs: [PaintReservoir] = []
    @ObservationIgnored private var paintSampler: LayerSampler?
    /// Coulures qui descendent encore après le lever du stylet (le trait reste ouvert jusqu'à la fin), dabs déjà posés de
    /// chacune, et départ de l'animation.
    @ObservationIgnored private var drips: [[SphericalDab]] = []
    @ObservationIgnored private var dripPosted: [Int] = []
    @ObservationIgnored private var dripStart: CFTimeInterval = 0
    static let dripDuration: CFTimeInterval = 1.4
    @ObservationIgnored var previousSecondaryCenter: Vec3?
    @ObservationIgnored private var morphAnimation: (from: Double, to: Double, start: CFTimeInterval)?
    @ObservationIgnored private var rollAnimation: (from: Double, to: Double, start: CFTimeInterval)?

    var settings: BrushSettings {
        get { tool == .brush ? brush : eraser }
        set { if tool == .brush { brush = newValue } else { eraser = newValue } }
    }

    /// Fichier de l'outil courant, comme `settings`.
    var settingsFile: URL? {
        get { tool == .brush ? brushFile : eraserFile }
        set { if tool == .brush { brushFile = newValue } else { eraserFile = newValue } }
    }

    // MARK: - Vues

    func setMode(_ newMode: ViewMode) {
        switch newMode {
        case .unfolded:
            guard mode != .unfolded else { return }
            if mode == .flat { view.morph = 0 }
            view.prepareUnfold()
            view.mode = .unfolded
            animateMorph(to: 1)
        case .sphere:
            if mode == .unfolded {
                view.prepareFold()
                view.mode = .sphere
                animateMorph(to: 0)
            } else {
                view.mode = .sphere
                view.morph = 0
            }
        case .flat:
            morphAnimation = nil
            view.morph = 0
            view.showFace(view.face)
        }
        mode = newMode
        refreshViewInfo()
    }

    func toggleUnfold() {
        setMode(mode == .unfolded ? .sphere : .unfolded)
    }

    func showFace(_ face: CubeFace) {
        morphAnimation = nil
        view.morph = 0
        view.showFace(face)
        mode = .flat
        refreshViewInfo()
    }

    func setHorizonLocked(_ locked: Bool) {
        view.horizonLocked = locked
        if locked { view.roll = 0 }
        horizonLocked = locked
    }

    func setBlendSpace(_ space: BlendSpace) {
        blendSpace = space
        canvas?.blendSpace = space
    }

    /// Avance les animations de dépliage et de roulis (appelé à chaque image).
    func advance(now: CFTimeInterval) {
        if isPlaying { advancePlayback(now: now) }
        advanceDrips(now: now)
        stepMotionLook()
        if let anim = lookAnimation {
            let t = min(1, (now - anim.start) / 0.45)
            view.sphereLook = ViewLook.interpolate(anim.from, anim.to, t * t * (3 - 2 * t))
            if t >= 1 {
                lookAnimation = nil
                refreshViewInfo()
            }
        }
        if let anim = rollAnimation {
            let t = min(1, (now - anim.start) / 0.2)
            let eased = t * t * (3 - 2 * t)
            view.roll = anim.from + (anim.to - anim.from) * eased
            if t >= 1 { rollAnimation = nil }
        }
        guard let anim = morphAnimation else { return }
        let t = min(1, (now - anim.start) / Self.morphDuration)
        let eased = t * t * (3 - 2 * t)
        view.morph = anim.from + (anim.to - anim.from) * eased
        if t >= 1 { morphAnimation = nil }
    }

    /// Le geste de rotation commence : une animation de calage en cours s'arrête là.
    func rotationBegan() {
        rollAnimation = nil
    }

    /// Fin du geste de rotation : près d'un angle droit, la vue s'y cale (aimant).
    func rotationEnded() {
        guard let target = ViewState.snappedRoll(view.roll) else { return }
        rollAnimation = (view.roll, target, CACurrentMediaTime())
    }

    /// Remet l'horizon droit (menu de la vue), par le plus court chemin.
    func straightenView() {
        let turn = 2 * Double.pi
        let target = (view.roll / turn).rounded() * turn
        rollAnimation = (view.roll, target, CACurrentMediaTime())
    }

    private func animateMorph(to target: Double) {
        morphAnimation = (view.morph, target, CACurrentMediaTime())
    }

    // MARK: - Regards

    /// Rejoint un regard enregistré, en vue sphère, par une courte animation.
    func go(to look: ViewLook) {
        morphAnimation = nil
        rollAnimation = nil
        if mode != .sphere {
            if mode == .unfolded { view.prepareFold() }
            view.mode = .sphere
            view.morph = 0
            mode = .sphere
        }
        var target = look
        if horizonLocked { target.roll = 0 }
        lookAnimation = (view.sphereLook, target, CACurrentMediaTime())
    }

    /// Regarde derrière soi, dans chacune des trois vues.
    func turnAround() {
        switch mode {
        case .sphere:
            morphAnimation = nil
            var target = view.sphereLook
            target.yaw += .pi
            lookAnimation = (view.sphereLook, target, CACurrentMediaTime())
        case .unfolded:
            let x = view.unfoldedCenter.x + 0.5
            view.unfoldedCenter.x = x - floor(x)
        case .flat:
            showFace(view.face.opposite)
        }
    }

    func refreshViewInfo() {
        fovDegrees = (mode == .flat ? view.flatFov : view.fov) * 180 / .pi
    }

    // MARK: - Peinture

    /// Couleur courante en RGB linéaire.
    var linearColor: SIMD3<Float> {
        ColorTransfer.toLinear(SIMD3<Float>(Float(color.x), Float(color.y), Float(color.z))) * Float(exp2(colorEV))
    }

    func dab(at center: Vec3, pressure: Double, strokeAngle: Double = 0, random: DabRandom = .none,
             context: StrokeContext = .none) -> SphericalDab {
        settings.dab(at: center, pressure: pressure, color: linearColor, mode: tool == .brush ? .paint : .erase,
                            strokeAngle: strokeAngle, random: random, context: context)
    }

    /// `azimuth` : point d'écran (NDC) un peu plus loin dans la direction de l'azimut du Pencil (nil au doigt).
    /// `time` : instant de la mesure (secondes, horloge de `UITouch.timestamp`) ; `pen` : Pencil ou doigt (rythme de mesure).
    func strokeBegan(ndc: SIMD2<Double>, aspect: Double, pressure: Double, tilt: Double = 0, azimuth: SIMD2<Double>? = nil,
                     time: Double = CACurrentMediaTime(), pen: Bool = true) {
        // Les coulures du trait précédent finissent tout de suite (il est enregistré avant le nouveau).
        finishDrips()
        closeDockPanels()
        strokeTilt = tilt
        strokeAzimuth = view.direction(atNDC: ndc, aspect: aspect).flatMap { azimuthAngle(at: $0, toward: azimuth, aspect: aspect) }
        let mapped = preferences.mappedPressure(pressure)
        // Stabilisation (Atelier) : un stabilisateur neuf par trait, pour les outils qui peignent.
        stabilizer = stabilizesStroke && settings.stabilizer.isActive ? StrokeStabilizer(settings: settings.stabilizer, pen: pen) : nil
        let start = stabilizer != nil ? stabilizer!.begin(ndc, pressure: mapped, time: time) : (point: ndc, pressure: mapped)
        let ndc = start.point
        let pressure = start.pressure
        speedMeter = StrokeSpeed()
        speedFrom = (ndc, time)
        lastAspect = aspect
        guard let canvas, let raw = view.direction(atNDC: ndc, aspect: aspect) else { return }
        strokeLock = nil
        strokeLockPending = false
        let d = activePlane?.clamped(raw) ?? raw
        lastDirection = d
        if transform != nil {
            transformBegan(ndc: ndc)
            return
        }
        if tool == .select {
            selectionBegan(ndc: ndc)
            return
        }
        // Calque verrouillé : aucun outil ne le peint.
        if refuseIfLocked() { return }
        switch tool {
        case .fill:
            fill(at: d)
            return
        case .gradient:
            gradientStart = d
            return
        case .clone where cloneSource == nil:
            cloneSource = d
            fileMessage = "Source du clonage définie : peins ailleurs pour la recopier"
            return
        default:
            break
        }
        // Perspective : le point de fuite est choisi quand le geste a pris sa direction.
        strokeLockPending = perspective.isEnabled && !perspective.points.isEmpty
        strokeLockStart = d
        planeSpacingScale = activePlane?.spacingScale(at: d, moving: nil) ?? 1
        canvas.forceCPU = tool.needsCPU
        // Pinceau et gomme : trait à masque (glacis, flux, pinceau double).
        let masked = tool == .brush || tool == .eraser
        strokeClock = canvasClock
        strokeMediumSeed = Float(Int.random(in: 0..<65_536))
        canvas.beginStroke(style: masked ? settings.strokeStyle(color: linearColor, mode: tool == .brush ? .paint : .erase,
                                                                 seed: UInt64.random(in: 1...UInt64.max), clock: strokeClock) : nil)
        if tool == .brush { rememberColor() }
        previousDabCenter = nil
        strokeRandom = StrokeRandom(seed: UInt64.random(in: 1...UInt64.max))
        strokeDistance = 0
        strokeSpeed = 0
        lastMoveTime = CACurrentMediaTime()
        strokeGrainOffset = [strokeRandom.next(), strokeRandom.next()]
        strokeRotationOffset = strokeRandom.next() * 2 * .pi
        secondaryRandom = StrokeRandom(seed: UInt64.random(in: 1...UInt64.max))
        previousSecondaryCenter = nil
        strokeRecords = []
        strokeColorDraw = strokeRandom.colorDraw()
        wetMixers = []
        wetSampler = tool == .brush && settings.wetMixActive ? canvas.stack.item(canvas.activeID)?.layer.map { LayerSampler($0) } : nil
        reservoirs = []
        paintSampler = tool == .brush && settings.medium == .oil && settings.paintPickup > 0
            ? canvas.stack.item(canvas.activeID)?.layer.map { LayerSampler($0) } : nil
        let first = StrokeSample(point: d, pressure: pressure, tilt: tilt, azimuth: strokeAzimuth)
        let firstDabs = brushPath.begin(first)
        let firstSecondary = secondaryPath.begin(first)
        let centers = sampler.begin(at: d)
        switch tool {
        case .smudge, .liquify:
            smudgePrevious = symmetry.images(of: d)
        case .effect:
            applyClone(centers, pressure: pressure)
        case .clone:
            beginClone(at: d)
            applyClone(centers, pressure: pressure)
        default:
            canvas.add(symmetricDabs(firstDabs) + secondaryDabs(settings.resolvedSecondary == nil ? [] : firstSecondary))
            beginQuickShapeWatch(at: ndc, pressure: pressure)
        }
    }

    func strokeMoved(ndc: SIMD2<Double>, aspect: Double, pressure: Double, tilt: Double = 0, azimuth: SIMD2<Double>? = nil,
                     alreadyMapped: Bool = false, time: Double = CACurrentMediaTime()) {
        strokeTilt = tilt
        if azimuth != nil, let raw = view.direction(atNDC: ndc, aspect: aspect) {
            strokeAzimuth = azimuthAngle(at: raw, toward: azimuth, aspect: aspect) ?? strokeAzimuth
        }
        // Stabilisation : chaque mesure peut rendre aucun, un ou plusieurs points lissés (les moyennes attendent la suite).
        if !alreadyMapped, stabilizer != nil {
            let smoothed = stabilizer!.add(ndc, pressure: preferences.mappedPressure(pressure), time: time)
            for point in smoothed {
                strokeMoved(ndc: point.point, aspect: aspect, pressure: point.pressure, tilt: tilt, alreadyMapped: true, time: time)
            }
            return
        }
        let pressure = alreadyMapped ? pressure : preferences.mappedPressure(pressure)
        lastAspect = aspect
        if transform != nil {
            transformMoved(ndc: ndc)
            return
        }
        if tool == .select {
            selectionMoved(ndc: ndc)
            return
        }
        // Forme parfaite apparue : le stylet, toujours posé, la règle au lieu de peindre.
        if quickShapeApplied, canvas?.isStroking == true {
            adjustQuickShape(ndc: ndc)
            return
        }
        guard let raw = view.direction(atNDC: ndc, aspect: aspect) else { return }
        if strokeLockPending {
            // Environ 6 points d'écran de mouvement : assez pour lire la direction du geste sans retard visible.
            let threshold = 6 * view.parameters(aspect: aspect).pixelAngle(viewportHeight: Double(viewSize.height))
            guard Sphere.angle(strokeLockStart, raw) >= threshold else { return }
            strokeLockPending = false
            strokeLock = perspective.lock(from: strokeLockStart, through: raw)
        }
        let d = assisted(raw)
        // Vitesse du trait (Dynamique > Vitesse), mesurée à l'écran ; les points d'une même mesure s'additionnent.
        if let from = speedFrom, time - from.time > 0.004 {
            let delta = (ndc - from.ndc) * SIMD2(Double(viewSize.width), Double(viewSize.height)) / 2
            speedMeter.add(points: simd_length(delta), seconds: time - from.time)
            strokeSpeed = speedMeter.value
            speedFrom = (ndc, time)
        }
        if let plane = activePlane, let last = lastDirection, Sphere.angle(last, d) > 1e-7 {
            planeSpacingScale = plane.spacingScale(at: d, moving: d - last)
        }
        lastDirection = d
        guard let canvas, canvas.isStroking, !quickShapeApplied else { return }
        switch tool {
        case .smudge, .liquify, .clone, .effect:
            let spacing = settings.spacing(radius: settings.radius(pressure: pressure), random: strokeRandom.next(), speed: strokeSpeed)
            let centers = sampler.add(d, spacing: spacing)
            switch tool {
            case .smudge: applySmudge(centers, pressure: pressure)
            case .liquify: applyLiquify(centers, pressure: pressure)
            default: applyClone(centers, pressure: pressure)
            }
        default:
            canvas.add(advancePaths(StrokeSample(point: d, pressure: pressure, tilt: tilt, azimuth: strokeAzimuth), finishing: false))
            noteQuickShapePoint(ndc)
        }
    }

    /// Fait avancer les courbes du pinceau (et de son secondaire) jusqu'à `sample`, ou les termine au lever ;
    /// renvoie les dabs des segments complétés.
    private func advancePaths(_ sample: StrokeSample?, finishing: Bool) -> [SphericalDab] {
        let brush = settings
        var path = brushPath
        // Sur un plan, les tampons rétrécissent au loin : l'espacement les suit, jusqu'au quart de texel.
        let planeScale = planeSpacingScale
        let onPlane = activePlane != nil
        let quarterTexel = 0.25 * Double.pi / Double(stack.height)
        func adjusted(_ spacing: Double) -> Double { onPlane ? max(spacing * planeScale, quarterTexel) : spacing }
        let primarySpacing: (Double) -> Double = { p in
            adjusted(brush.spacing(radius: brush.radius(pressure: p), random: self.strokeRandom.next(), speed: self.strokeSpeed))
        }
        let samples = sample.map { path.add($0, spacing: primarySpacing) } ?? (finishing ? path.finish(spacing: primarySpacing) : [])
        brushPath = path
        var dabs = symmetricDabs(samples)
        if let secondary = brush.resolvedSecondary {
            var second = secondaryPath
            let secondarySpacing: (Double) -> Double = { p in
                adjusted(secondary.spacing(radius: secondary.radius(pressure: p), random: self.secondaryRandom.next(), speed: self.strokeSpeed))
            }
            let secondSamples = sample.map { second.add($0, spacing: secondarySpacing) }
                ?? (finishing ? second.finish(spacing: secondarySpacing) : [])
            secondaryPath = second
            dabs += secondaryDabs(secondSamples)
        }
        return dabs
    }

    /// Dabs du trait et leurs copies par symétrie.
    /// Chaque copie garde l'angle de son propre trait (les reflets tournent dans l'autre sens).
    func symmetricDabs(_ centers: [Vec3], pressure: Double) -> [SphericalDab] {
        symmetricDabs(centers.map { StrokeSample(point: $0, pressure: pressure, tilt: strokeTilt) })
    }

    /// Dabs aux points du trait (pression et inclinaison propres à chacun) et leurs copies par symétrie.
    func symmetricDabs(_ samples: [StrokeSample]) -> [SphericalDab] {
        var dabs: [SphericalDab] = []
        let planeNormals = activePlane.map { symmetry.images(of: $0.normal) }
        for sample in samples {
            let center = sample.point
            if let previous = previousDabCenter { strokeDistance += Sphere.angle(previous, center) }
            let images = symmetry.images(of: center)
            let previous = symmetry.images(of: previousDabCenter ?? center)
            var context = strokeContext(tilt: sample.tilt)
            let azimuths = symmetricAzimuths(sample, images: images)
            // Plusieurs tampons par dab (Forme > Nombre) ; mêmes tirages pour toutes les copies de symétrie.
            let count = settings.stampCount(random: strokeRandom.next())
            for _ in 0..<count {
                let random = settings.hasJitter ? strokeRandom.dab() : .none
                for (i, image) in images.enumerated() {
                    let angle = i < previous.count ? BrushSettings.strokeAngle(from: previous[i], to: image) : 0
                    context.azimuth = azimuths[i]
                    var made = dab(at: image, pressure: sample.pressure, strokeAngle: angle, random: random, context: context)
                    // Grain texturé : posé une fois sur tout le trait (voir `StrokeGrain`), pas à chaque tampon.
                    if settings.texturizesStroke { made.tip?.grain = nil }
                    if let planeNormals, i < planeNormals.count { PaintPlane.foreshorten(&made, normal: planeNormals[i]) }
                    if wetSampler != nil { wetMix(&made, image: i, random: random) }
                    if paintSampler != nil { pickPaint(&made, image: i) }
                    strokeRecords.append((made, strokeDistance))
                    dabs.append(made)
                }
            }
            previousDabCenter = center
        }
        return dabs
    }

    func secondaryDabs(_ centers: [Vec3], pressure: Double) -> [SphericalDab] {
        secondaryDabs(centers.map { StrokeSample(point: $0, pressure: pressure, tilt: strokeTilt) })
    }

    /// Dabs du pinceau secondaire d'un pinceau double (vide sinon), avec leurs copies par symétrie.
    func secondaryDabs(_ samples: [StrokeSample]) -> [SphericalDab] {
        guard let secondary = settings.resolvedSecondary, !samples.isEmpty else { return [] }
        var dabs: [SphericalDab] = []
        let planeNormals = activePlane.map { symmetry.images(of: $0.normal) }
        let mode: DabMode = tool == .brush ? .paint : .erase
        for sample in samples {
            let center = sample.point
            let images = symmetry.images(of: center)
            let previous = symmetry.images(of: previousSecondaryCenter ?? center)
            var context = strokeContext(tilt: sample.tilt)
            let azimuths = symmetricAzimuths(sample, images: images)
            let count = secondary.stampCount(random: secondaryRandom.next())
            for _ in 0..<count {
                let random = secondary.hasJitter ? secondaryRandom.dab() : .none
                for (i, image) in images.enumerated() {
                    let angle = i < previous.count ? BrushSettings.strokeAngle(from: previous[i], to: image) : 0
                    context.azimuth = azimuths[i]
                    var dab = secondary.dab(at: image, pressure: sample.pressure, color: linearColor, mode: mode, strokeAngle: angle,
                                            random: random, context: context)
                    dab.secondary = true
                    if let planeNormals, i < planeNormals.count { PaintPlane.foreshorten(&dab, normal: planeNormals[i]) }
                    strokeRecords.append((dab, strokeDistance))
                    dabs.append(dab)
                }
            }
            previousSecondaryCenter = center
        }
        return dabs
    }

    /// Contexte d'un dab du trait en cours (l'azimut est propre à chaque copie de symétrie).
    private func strokeContext(tilt: Double) -> StrokeContext {
        var context = StrokeContext(distance: strokeDistance, speed: strokeSpeed, tilt: tilt, grainOffset: strokeGrainOffset,
                                    rotationOffset: strokeRotationOffset, colorDraw: strokeColorDraw,
                                    secondaryColor: ColorTransfer.toLinear(SIMD3<Float>(secondaryColor)))
        context.clock = strokeClock
        context.mediumSeed = strokeMediumSeed
        return context
    }

    /// Huile : la réserve de la copie `image` prend un peu de la peinture fraîche sous le tampon (le centre et six points),
    /// et le tampon prend la couleur de la réserve.
    private func pickPaint(_ dab: inout SphericalDab, image: Int) {
        guard let sampler = paintSampler, let canvas else { return }
        while reservoirs.count <= image { reservoirs.append(PaintReservoir(color: linearColor)) }
        let frame = TangentFrame(center: dab.center)
        var sum = SIMD3<Float>.zero
        var weight: Float = 0
        for k in 0..<7 {
            let a = Double(k - 1) * .pi / 3
            let d = k == 0 ? dab.center : frame.unproject([cos(a) * dab.radius * 0.6, sin(a) * dab.radius * 0.6])
            let p = sampler.sample(direction: d)
            guard p.w > 0.01 else { continue }
            let w = p.w * canvas.wetness(at: d, clock: strokeClock)
            guard w > 0 else { continue }
            sum += SIMD3<Float>(p.x, p.y, p.z) / p.w * w
            weight += w
        }
        if weight > 0 { reservoirs[image].pick(sum / weight, share: weight / 7, pickup: Float(settings.paintPickup)) }
        let c = reservoirs[image].color
        dab.color = SIMD4<Float>(c.x, c.y, c.z, dab.color.w)
    }

    /// Azimut du Pencil pour chaque copie de symétrie : un point voisin dans la direction de l'azimut est reflété avec
    /// le point du trait, et l'angle est relu dans le plan tangent de chaque copie (les reflets tournent dans l'autre sens).
    private func symmetricAzimuths(_ sample: StrokeSample, images: [Vec3]) -> [Double?] {
        guard let azimuth = sample.azimuth else { return images.map { _ in nil } }
        guard images.count > 1 else { return [azimuth] }
        let ahead = TangentFrame(center: sample.point).unproject([cos(azimuth) * 1e-3, sin(azimuth) * 1e-3])
        let aheadImages = symmetry.images(of: ahead)
        return images.indices.map { i in
            guard i < aheadImages.count else { return azimuth }
            return BrushSettings.strokeAngle(from: aheadImages[i], to: images[i]) + .pi
        }
    }

    /// Azimut du Pencil au point `d` du trait : direction de `d` vers le point d'écran `toward` (en NDC), dans le plan tangent.
    private func azimuthAngle(at d: Vec3, toward ndc: SIMD2<Double>?, aspect: Double) -> Double? {
        guard let ndc, let ahead = view.direction(atNDC: ndc, aspect: aspect), Sphere.angle(d, ahead) > 1e-9 else { return nil }
        return BrushSettings.strokeAngle(from: ahead, to: d) + .pi
    }

    /// Mélange humide d'un tampon du principal : la réserve de la copie `image` prend la couleur de la toile sous le tampon.
    private func wetMix(_ dab: inout SphericalDab, image: Int, random: DabRandom) {
        while wetMixers.count <= image { wetMixers.append(WetMixer()) }
        let pickup = canvasColor(around: dab.center, radius: dab.radius * 0.6)
        let wide = settings.wetBlur > 0 ? canvasColor(around: dab.center, radius: dab.radius * 2) : pickup
        wetMixers[image].apply(&dab, brush: settings, distance: strokeDistance, pickup: pickup, wide: wide, random: random)
    }

    /// Couleur moyenne de la toile (calque actif d'avant le trait) autour de `center` : le centre et six points sur un cercle.
    private func canvasColor(around center: Vec3, radius: Double) -> SIMD4<Float> {
        guard let sampler = wetSampler else { return .zero }
        let frame = TangentFrame(center: center)
        var sum = sampler.sample(direction: center)
        for k in 0..<6 {
            let a = Double(k) * .pi / 3
            sum += sampler.sample(direction: frame.unproject([cos(a) * radius, sin(a) * radius]))
        }
        return sum / 7
    }

    /// Anticipation : les touches prédites du Pencil (où la main sera dans quelques millisecondes) sont tracées à l'avance
    /// et montrées une image ; le trait réel les remplace dès qu'il arrive. Sans effet sur l'état du trait.
    ///
    /// Même sans touche prédite, l'encre va jusqu'à la pointe : la courbe retient son dernier segment et la stabilisation
    /// garde jusqu'à 50 ms de trait en réserve ; cette fin encore provisoire est montrée ici au lieu de manquer à l'écran.
    func strokePredicted(_ points: [(ndc: SIMD2<Double>, pressure: Double, tilt: Double, azimuth: SIMD2<Double>?, time: Double)],
                         aspect: Double) {
        guard let canvas, canvas.isStroking else { return }
        guard canvas.usesFastPath, tool == .brush || tool == .eraser, !quickShapeApplied,
              transform == nil, tool != .select, !strokeLockPending else {
            canvas.setPrediction([])
            return
        }
        let saved = (brushPath, secondaryPath, strokeRandom, secondaryRandom, previousDabCenter, previousSecondaryCenter,
                     strokeDistance, strokeRecords.count, wetMixers)
        let savedReservoirs = reservoirs
        var dabs: [SphericalDab] = []
        if var ahead = stabilizer {
            // Copie du stabilisateur : il reçoit les touches prédites, puis rattrape la pointe comme au lever.
            var smoothed: [StrokeStabilizer.Output] = []
            for point in points {
                smoothed += ahead.add(point.ndc, pressure: preferences.mappedPressure(point.pressure), time: point.time)
            }
            smoothed += ahead.finish()
            let tilt = points.last?.tilt ?? strokeTilt
            for point in smoothed {
                guard let raw = view.direction(atNDC: point.point, aspect: aspect) else { continue }
                dabs += advancePaths(StrokeSample(point: assisted(raw), pressure: point.pressure, tilt: tilt, azimuth: strokeAzimuth),
                                     finishing: false)
            }
        } else {
            for point in points {
                guard let raw = view.direction(atNDC: point.ndc, aspect: aspect) else { continue }
                let d = assisted(raw)
                let sample = StrokeSample(point: d, pressure: preferences.mappedPressure(point.pressure), tilt: point.tilt,
                                          azimuth: azimuthAngle(at: d, toward: point.azimuth, aspect: aspect) ?? strokeAzimuth)
                dabs += advancePaths(sample, finishing: false)
            }
        }
        dabs += advancePaths(nil, finishing: true)
        (brushPath, secondaryPath, strokeRandom, secondaryRandom, previousDabCenter, previousSecondaryCenter,
         strokeDistance, _, wetMixers) = saved
        reservoirs = savedReservoirs
        strokeRecords.removeLast(strokeRecords.count - saved.7)
        canvas.setPrediction(dabs)
    }

    /// Effilement de fin : au lever, le trait est repeint avec ses derniers dabs affinés (taille et opacité).
    private func applyEndTaper(_ canvas: StackCanvas) {
        let brush = settings
        let secondary = brush.resolvedSecondary
        guard brush.taperEndLength > 0 || (secondary?.taperEndLength ?? 0) > 0, !strokeRecords.isEmpty else { return }
        let total = strokeDistance
        var changed = false
        let dabs = strokeRecords.map { record -> SphericalDab in
            var dab = record.dab
            let taper = (dab.secondary ? secondary ?? brush : brush).endTaper(remaining: total - record.distance)
            if taper.size < 1 || taper.opacity < 1 {
                changed = true
                dab.radius = max(1e-5, dab.radius * taper.size)
                dab.color.w *= Float(taper.opacity)
            }
            return dab
        }
        if changed { canvas.replaceStroke(with: dabs) }
    }

    func strokeEnded() {
        // StreamLine : le trait rattrape la dernière position de la main avant de se terminer.
        if var pending = stabilizer {
            stabilizer = nil
            for point in pending.finish() {
                strokeMoved(ndc: point.point, aspect: lastAspect, pressure: point.pressure, tilt: strokeTilt, alreadyMapped: true)
            }
        }
        stopQuickShapeWatch()
        if transform != nil {
            transformEnded()
            return
        }
        if tool == .select {
            selectionEnded()
            return
        }
        if tool == .gradient, let start = gradientStart, let end = lastDirection {
            gradientStart = nil
            applyGradient(from: start, to: end)
            return
        }
        guard let canvas, canvas.isStroking else { return }
        // Pinceau et gomme : dernier segment de la courbe, puis effilement de fin (sauf forme rapide déjà posée).
        if tool == .brush || tool == .eraser, !quickShapeApplied {
            canvas.add(advancePaths(nil, finishing: true))
            applyEndTaper(canvas)
        }
        wetSampler = nil
        paintSampler = nil
        // Coulures : le trait reste ouvert le temps qu'elles descendent (voir `advanceDrips`).
        if tool == .brush, !quickShapeApplied, planDrips() { return }
        finishStroke(name: tool == .brush ? "Trait" : "Gomme")
    }

    /// Termine le trait sur la toile et l'enregistre dans l'historique.
    private func finishStroke(name: String) {
        guard let canvas else { return }
        // Deltas compressés en arrière-plan (lever le Pencil ne gèle plus l'affichage) : l'historique les range dès
        // qu'ils sont prêts, et les attend si on annule avant.
        if let result = canvas.endStrokeDeferred() {
            history.record(name, layerID: result.layerID, deferred: result.deltas)
            result.deltas.notify {
                Task { @MainActor [weak self] in self?.settleHistory() }
            }
        }
        refreshHistory()
        relieveMemory()
    }

    /// Range les traits dont les deltas viennent d'être compressés ; boutons annuler / rétablir à jour.
    private func settleHistory() {
        history.settleDeferred(waiting: false)
        historyCanUndo = history.canUndo
        historyCanRedo = history.canRedo
    }

    /// Moins d'1 Go disponible (ou alerte du système, `force`) : tuiles en clair des autres calques recompressées (sans
    /// perte, en parallèle) ; le calque peint garde les siennes pour le trait suivant.
    func relieveMemory(force: Bool = false) {
        if !force {
            guard let available = MemoryBudgetManager.systemAvailableBytes(), available < 1 << 30 else { return }
        }
        let painted = stack.item(activeID)?.layer
        for layer in stack.allTiledLayers where layer !== painted { layer.compact() }
    }

    /// Coulures du trait qui vient de finir (aquarelle, peinture), d'après ses tampons. Vrai s'il y en a.
    private func planDrips() -> Bool {
        let brush = settings
        guard brush.drips > 0, brush.medium == .watercolor || brush.medium.isPaint, !strokeRecords.isEmpty else { return false }
        let planned = DripPlanner.drips(for: strokeRecords.map { $0.dab }, amount: min(1, brush.drips),
                                        radius: brush.radiusDegrees * .pi / 180, pixelAngle: .pi / Double(stack.height),
                                        seed: UInt64.random(in: 1...UInt64.max))
        guard !planned.isEmpty else { return false }
        drips = planned
        dripPosted = planned.map { _ in 0 }
        dripStart = CACurrentMediaTime()
        return true
    }

    /// Fait descendre les coulures (à chaque image, de plus en plus lentement) ; à la fin, le trait est enregistré.
    private func advanceDrips(now: CFTimeInterval) {
        guard !drips.isEmpty, let canvas else { return }
        let t = min(1, (now - dripStart) / Self.dripDuration)
        let eased = 1 - (1 - t) * (1 - t)
        var dabs: [SphericalDab] = []
        for i in drips.indices {
            let reached = min(drips[i].count, Int((Double(drips[i].count) * eased).rounded(.up)))
            if reached > dripPosted[i] {
                dabs += drips[i][dripPosted[i]..<reached]
                dripPosted[i] = reached
            }
        }
        if !dabs.isEmpty { canvas.add(dabs) }
        if t >= 1 { finishDrips() }
    }

    /// Pose tout de suite le reste des coulures et enregistre le trait (nouveau trait, annuler, autre action…).
    func finishDrips() {
        guard !drips.isEmpty else { return }
        var rest: [SphericalDab] = []
        for i in drips.indices where dripPosted[i] < drips[i].count { rest += drips[i][dripPosted[i]...] }
        drips = []
        dripPosted = []
        canvas?.add(rest)
        finishStroke(name: "Trait")
    }

    /// Le trait est repeint depuis le début (forme parfaite) : longueur, dernier dab et effilement repartent de zéro.
    func restartStrokeTracking() {
        previousDabCenter = nil
        previousSecondaryCenter = nil
        strokeDistance = 0
        strokeRecords = []
    }

    /// Plan appliqué aux tampons de l'outil courant (le pinceau et la gomme seulement).
    var activePlane: PaintPlane? { tool == .brush || tool == .eraser ? paintPlane : nil }

    /// Point du trait après la perspective (grand cercle choisi) et le plan (côté visible de sa ligne de fuite).
    private func assisted(_ d: Vec3) -> Vec3 {
        let locked = strokeLock?.apply(d) ?? d
        return activePlane?.clamped(locked) ?? locked
    }

    /// Second doigt posé ou pipette : le trait commencé disparaît sans laisser de trace.
    func strokeCancelled() {
        // Des coulures en cours : le trait est fini et gardé, pas annulé.
        finishDrips()
        stabilizer = nil
        wetSampler = nil
        paintSampler = nil
        canvas?.cancelStroke()
        if transformDrag != nil { transformDragCancelled() }
        if tool == .select, selectionTouchActive { selectionCancelled() }
    }

    /// Outils dont le trait est stabilisé (pas la sélection, ni les poignées de transformation).
    private var stabilizesStroke: Bool {
        transform == nil && [PaintTool.brush, .eraser, .smudge, .clone, .effect, .liquify].contains(tool)
    }

    // MARK: - Historique

    func undo() {
        strokeCancelled()
        if undoLassoPiece() { return }
        cancelTransform()
        if let entry = try? history.undo(in: historyTarget) {
            invalidate(entry)
            animationRevision += 1
            applyFrame()
            showToast("Annuler : \(entry.name)")
        } else {
            showToast("Rien à annuler")
        }
        refreshHistory()
    }

    func redo() {
        strokeCancelled()
        if redoLassoPiece() { return }
        cancelTransform()
        if let entry = try? history.redo(in: historyTarget) {
            invalidate(entry)
            animationRevision += 1
            applyFrame()
            showToast("Rétablir : \(entry.name)")
        } else {
            showToast("Rien à rétablir")
        }
        refreshHistory()
    }

    /// La pile et la sélection : tout ce que l'historique peut restaurer.
    private var historyTarget: HistoryTarget { SessionHistoryTarget(stack: stack, selection: selection) }

    private func invalidate(_ entry: HistoryEntry) {
        let changes = entry.allChanges
        if let selection, changes.contains(where: { $0.layerID == selection.layer.id }) { selectionUpdated() }
        if entry.structure != nil || entry.isSpilled || changes.count > 1 {
            structureChanged()
        } else if entry.layerID != selection?.layer.id {
            canvas?.invalidate(entry.deltas.map(\.coord), layerID: entry.layerID)
        }
    }

    /// Remplace la pile (nouveau projet, ouverture) : caches GPU reconstruits, historique vidé.
    func replaceStack(_ newStack: LayerStack) {
        strokeCancelled()
        discardTransform()
        discardLasso()
        savedSelections = []
        layerSelection = []
        if let copied = copiedLayer, copied.width != newStack.width || copied.height != newStack.height { copiedLayer = nil }
        // Animation : la lecture s'arrête, les images calculées de l'ancienne pile sont oubliées.
        isPlaying = false
        playbackStart = nil
        lightRenderTask?.cancel()
        onionTask?.cancel()
        frameEvaluator.purge()
        canvas?.setOnion(nil)
        stack = newStack
        // Le zoom maximal dépend de la résolution : jusqu'au pixel près.
        view.canvasWidth = newStack.width
        history = UndoRedoManager(maxSteps: preferences.historyLimit)
        // Les textures d'affichage ont la taille de la toile : une autre résolution (projet 4K après un 8K,
        // résolution réduite) demande une toile neuve, sinon le calque n'occupe qu'une partie de la texture.
        if let canvas, canvas.stack.width == newStack.width, canvas.stack.height == newStack.height {
            canvas.replaceStack(newStack)
        } else {
            canvas = StackCanvas(stack: newStack, device: device)
        }
        canvas?.blendSpace = blendSpace
        // La sélection appartient à l'ancienne toile (et peut avoir une autre taille).
        selection = nil
        canvas?.selection = nil
        hasSelection = false
        activeID = canvas?.activeID ?? newStack.items.last { !$0.isGroup }!.id
        paintingMask = false
        refreshHistory()
        structureChanged()
        setCurrentFrame(currentFrame)
        animationRevision += 1
        applyFrame()
        // Un projet qu'on vient d'ouvrir ou de créer n'a rien à enregistrer.
        autosaveTask?.cancel()
        hasUnsavedChanges = false
    }

    /// Après tout changement de structure ou de propriété : calque actif valide, caches à refaire, interface à jour.
    func structureChanged() {
        if stack.item(activeID) == nil {
            activeID = stack.items.last { !$0.isGroup }?.id ?? stack.items.last!.id
        }
        if stack.item(activeID)?.mask == nil { paintingMask = false }
        canvas?.activeID = activeID
        canvas?.paintingMask = paintingMask
        canvas?.setNeedsRefresh()
        scheduleReferenceRefresh()
        scheduleLightingRefresh()
        scheduleModelRefresh()
        if let available = MemoryBudgetManager.systemAvailableBytes() {
            guaranteedLayers = stack.guaranteedLayers(availableBytes: available)
        }
        layersVersion += 1
    }

    func selectLayer(_ id: UUID) {
        strokeCancelled()
        applyTransform()
        activeID = id
        paintingMask = false
        structureChanged()
        if isAnimated { updateOnion() }
    }

    func setPaintingMask(_ value: Bool) {
        strokeCancelled()
        paintingMask = value && stack.item(activeID)?.mask != nil
        structureChanged()
    }

    func refreshHistory() {
        historyCanUndo = history.canUndo
        historyCanRedo = history.canRedo
        // Timelapse activé : une image par opération (et par annulation), capturée à la prochaine image affichée.
        timelapseCaptureRequested = timelapseEnabled
        historyRevision += 1
        scheduleAutosave()
        scheduleReferenceRefresh()
        scheduleLightingRefresh()
        scheduleModelRefresh()
    }

    // MARK: - Couleur

    /// Pipette : la couleur suit le doigt dans la loupe (voir EyedropperUI.swift) ; elle n'est prise qu'au lâcher.
    func pickColor(_ picked: SIMD3<Double>) {
        color = picked
        tool = .brush
    }

    func rememberColor() {
        recentColors.removeAll { simd_length($0 - color) < 1e-4 }
        recentColors.insert(color, at: 0)
        if recentColors.count > Self.maxRecentColors { recentColors.removeLast() }
    }
}

// MARK: - Vue Metal

/// Reçoit les touches : un doigt ou le Pencil peint ; un second doigt annule le trait commencé.
final class CanvasMTKView: MTKView {
    weak var coordinator: CanvasCoordinator?

    private var aspect: Double { Double(bounds.width / max(bounds.height, 1)) }

    func ndc(_ p: CGPoint) -> SIMD2<Double> {
        [Double(p.x / bounds.width) * 2 - 1, 1 - Double(p.y / bounds.height) * 2]
    }

    /// Inclinaison du Pencil : 0 = vertical, 1 = à plat ; le doigt n'en a pas (0).
    private func tilt(_ touch: UITouch) -> Double {
        guard touch.type == .pencil else { return 0 }
        return min(1, max(0, 1 - Double(touch.altitudeAngle) / (.pi / 2)))
    }

    /// Position du trait : précise au sous-point, Pencil comme doigt (`location` est arrondie au point d’écran,
    /// ce qui crénelle les traits lents et fins).
    private func point(_ touch: UITouch) -> CGPoint {
        touch.preciseLocation(in: self)
    }

    /// Pression normalisée du Pencil ; le doigt n'en a pas (1).
    private func pressure(_ touch: UITouch) -> Double {
        guard touch.type == .pencil, touch.maximumPossibleForce > 0 else { return 1 }
        return Double(touch.force / touch.maximumPossibleForce)
    }

    /// Touche qui trace le trait en cours (le Pencil ; le doigt seulement si la préférence l'autorise).
    private var drawingTouch: UITouch? {
        didSet { if drawingTouch == nil { lowLatency.end() } }
    }
    private lazy var lowLatency = LowLatencyInk(view: self)

    private var fingerPainting: Bool { coordinator?.session.preferences.fingerPainting ?? false }

    /// Le doigt trace aussi : préférence « dessiner au doigt », outil Sélection, ou poignées d'une transformation.
    private var fingerDraws: Bool {
        guard let session = coordinator?.session else { return false }
        return session.preferences.fingerPainting || session.tool == .select || session.transform != nil
    }

    private func canDraw(_ touch: UITouch) -> Bool { touch.type == .pencil || fingerDraws }

    /// La pipette prend la main sur le trait que ce même doigt venait de commencer ; faux si le Pencil dessine.
    func yieldToEyedropper() -> Bool {
        if drawingTouch?.type == .pencil { return false }
        drawingTouch = nil
        return true
    }

    /// Doigt posé pendant qu'une forme parfaite est affichée : il la contraint (cercle parfait, angles de 15°).
    private var constrainTouch: UITouch?

    override func touchesBegan(_ touches: Set<UITouch>, with event: UIEvent?) {
        guard let session = coordinator?.session else { return }
        if drawingTouch != nil, session.quickShapeApplied,
           let finger = touches.first(where: { $0.type != .pencil && $0 !== drawingTouch }) {
            constrainTouch = finger
            session.setQuickShapeConstrained(true)
            return
        }
        // Doigts : réservés à la navigation (reconnaisseurs de gestes), sauf en mode « dessiner au doigt ».
        if fingerDraws, (event?.allTouches?.filter { $0.type != .pencil }.count ?? 0) > 1 {
            session.strokeCancelled()
            drawingTouch = nil
            return
        }
        guard drawingTouch == nil, let touch = touches.first(where: canDraw) else { return }
        drawingTouch = touch
        if touch.type == .pencil, session.preferences.lowLatencyPencil { lowLatency.begin() }
        session.strokeBegan(ndc: ndc(point(touch)), aspect: aspect, pressure: pressure(touch), tilt: tilt(touch),
                            azimuth: azimuth(touch), time: touch.timestamp, pen: touch.type == .pencil)
    }

    override func touchesMoved(_ touches: Set<UITouch>, with event: UIEvent?) {
        guard let session = coordinator?.session, let touch = drawingTouch, touches.contains(touch) else { return }
        if touch.type != .pencil, !session.quickShapeApplied, (event?.allTouches?.filter { $0.type != .pencil }.count ?? 0) > 1 {
            session.strokeCancelled()
            drawingTouch = nil
            return
        }
        if session.showPerformance, session.lastTouchTime == nil { session.lastTouchTime = touch.timestamp }
        for t in event?.coalescedTouches(for: touch) ?? [touch] {
            session.strokeMoved(ndc: ndc(point(t)), aspect: aspect, pressure: pressure(t), tilt: tilt(t), azimuth: azimuth(t),
                                time: t.timestamp)
        }
        // Anticipation : le trait est prolongé jusqu'où UIKit prévoit le Pencil (une image d'avance sur la main).
        let predicted = touch.type == .pencil ? event?.predictedTouches(for: touch) ?? [] : []
        session.strokePredicted(predicted.map { (ndc: ndc(point($0)), pressure: pressure($0), tilt: tilt($0), azimuth: azimuth($0), time: $0.timestamp) },
                                aspect: aspect)
    }

    /// Point d'écran (NDC) à 12 points du Pencil dans la direction de son azimut ; nil au doigt.
    private func azimuth(_ touch: UITouch) -> SIMD2<Double>? {
        guard touch.type == .pencil else { return nil }
        let v = touch.azimuthUnitVector(in: self)
        let p = point(touch)
        return ndc(CGPoint(x: p.x + v.dx * 12, y: p.y + v.dy * 12))
    }

    override func touchesEnded(_ touches: Set<UITouch>, with event: UIEvent?) {
        if let finger = constrainTouch, touches.contains(finger) {
            constrainTouch = nil
            coordinator?.session.setQuickShapeConstrained(false)
        }
        guard let touch = drawingTouch, touches.contains(touch) else { return }
        constrainTouch = nil
        drawingTouch = nil
        coordinator?.session.strokeEnded()
    }

    override func touchesCancelled(_ touches: Set<UITouch>, with event: UIEvent?) {
        if let finger = constrainTouch, touches.contains(finger) {
            constrainTouch = nil
            coordinator?.session.setQuickShapeConstrained(false)
        }
        guard let touch = drawingTouch, touches.contains(touch) else { return }
        drawingTouch = nil
        coordinator?.session.strokeCancelled()
    }

    #if DEBUG
    /// Trait de l'essai automatique (SmokeTest.swift), par le chemin du Pencil : affichage à faible latence, mesures, anticipation, lever.
    /// Trait d'essai sur la ligne `y` de l'écran (NDC), de `x0` à `x1`.
    func smokeStroke(y: Double = Double.random(in: -0.6...0.6), from x0: Double = -0.5, to x1: Double = 0.5,
                     wobble: Double = 0.03) async {
        guard let session = coordinator?.session else { return }
        if session.preferences.lowLatencyPencil { lowLatency.begin() }
        let start = CACurrentMediaTime()
        session.strokeBegan(ndc: [x0, y], aspect: aspect, pressure: 0.2, tilt: 0.2, azimuth: [x0 + 0.05, y], time: start)
        for i in 1...12 {
            try? await Task.sleep(for: .milliseconds(16))
            let t = Double(i) / 12
            let p = SIMD2<Double>(x0 + t * (x1 - x0), y + wobble * sin(6 * t))
            let time = start + Double(i) * 0.016
            session.strokeMoved(ndc: p, aspect: aspect, pressure: 0.2 + 0.7 * t, tilt: 0.3, azimuth: p + [0.05, 0], time: time)
            session.strokePredicted([(ndc: p + [0.03, 0], pressure: 0.5, tilt: 0.3, azimuth: p + [0.08, 0], time: time + 0.016)], aspect: aspect)
        }
        lowLatency.end()
        session.strokeEnded()
    }
    #endif

    /// Navigation au doigt : un doigt (ou deux) fait tourner la vue quand seul le Pencil dessine.
    weak var panGesture: UIPanGestureRecognizer?

    func applyTouchPreferences() {
        panGesture?.minimumNumberOfTouches = fingerDraws ? 2 : 1
    }
}

@MainActor
final class CanvasCoordinator: NSObject, UIGestureRecognizerDelegate {
    let session: CanvasSession
    let device: (any MTLDevice)?
    private let queue: (any MTLCommandQueue)?
    private let renderer: PanoramaRenderer?
    private var rapidUndoTimer: Timer?
    private var scrub: ScrubDetector?

    init(session: CanvasSession) {
        self.session = session
        let device = MTLCreateSystemDefaultDevice()
        self.device = device
        queue = device?.makeCommandQueue()
        renderer = device.flatMap { try? PanoramaRenderer(device: $0) }
        session.renderer = renderer
        session.device = device
        if session.canvas == nil { session.replaceStack(session.stack) }
    }

    func render(in view: MTKView) {
        // Scan ouvert par-dessus la toile : rien n'est dessiné (la caméra, la profondeur et l'assemblage gardent le GPU).
        // L'image suivante reprend d'elle-même quand il se ferme.
        if session.showScan { return }
        let frameStart = CACurrentMediaTime()
        session.advance(now: frameStart)
        guard let renderer, let queue, let canvas = session.canvas, let commands = queue.makeCommandBuffer() else { return }
        canvas.encodeFrame(into: commands)
        // L'image de l'écran n'est demandée qu'une fois la peinture encodée : l'attendre d'abord retarderait le trait.
        guard let layers = canvas.panoramaLayers(), let pass = view.currentRenderPassDescriptor,
              let drawable = view.currentDrawable else {
            commands.commit() // les dabs encodés ne doivent pas être perdus
            return
        }

        let size = view.drawableSize
        let parameters = session.view.parameters(aspect: Double(size.width / max(size.height, 1)))
        var uniforms = ViewUniforms(parameters, viewportHeight: Int(size.height), textureHeight: layers.below.height,
                                    exposure: session.exposure, toneMapping: session.toneMapping)
        canvas.configure(&uniforms)
        uniforms.setContentRotation(session.showRotation ? session.previewRotation : nil, activeOnly: session.rotationLayerOnly)
        uniforms.setGuides(enabled: session.guidesEnabled || session.isNavigating, spacingDegrees: session.guideSpacing)
        uniforms.setAnalysis(zebra: session.zebra)
        // Pendant une transformation, pas de hachures : seule la boîte est montrée.
        uniforms.setSelection(visible: session.hasSelection && session.transform == nil, freeTransform: session.transform,
                              time: CACurrentMediaTime(), filter: session.transformFilter)
        if session.viewSize != view.bounds.size { session.viewSize = view.bounds.size }
        if session.lastDrawnView != session.view {
            session.lastDrawnView = session.view
            session.viewRevision &+= 1
        }
        guard let encoder = commands.makeRenderCommandEncoder(descriptor: pass) else {
            commands.commit()
            return
        }
        try? renderer.encode(into: encoder, pixelFormat: view.colorPixelFormat, layers: layers, uniforms: uniforms)
        encoder.endEncoding()
        commands.present(drawable)
        if session.showPerformance {
            // Temps GPU de l'image, rattaché à son entrée du journal quand le tampon de commandes est terminé.
            let session = self.session
            let frameTime = frameStart - session.performanceStart
            commands.addCompletedHandler { buffer in
                let gpu = (buffer.gpuEndTime - buffer.gpuStartTime) * 1000
                Task { @MainActor in session.performance.setGPU(gpu, forFrameAt: frameTime) }
            }
        }
        commands.commit()
        let measured = session.recordFrame(start: frameStart, end: CACurrentMediaTime())
        if measured.qualityChanged {
            // Rendu trop lent pendant un geste : 60 images par seconde régulières plutôt que 120 irrégulières.
            view.preferredFramesPerSecond = session.adaptiveQuality.reduced ? 60 : 120
        }
        if session.timelapseCaptureRequested {
            session.timelapseCaptureRequested = false
            commands.waitUntilCompleted() // la capture doit voir les derniers dabs écrits dans les textures
            session.captureTimelapseFrame()
        }
    }

    // MARK: - Navigation

    @objc func handlePinch(_ gesture: UIPinchGestureRecognizer) {
        guard session.eyedropper == nil else {
            gesture.scale = 1
            return
        }
        trackNavigation(gesture)
        session.view.zoom(by: Double(gesture.scale))
        gesture.scale = 1
        session.refreshViewInfo()
    }

    @objc func handlePan(_ gesture: UIPanGestureRecognizer) {
        // La toile ne suit pas le doigt pendant la pipette : c'est le doigt qui se promène sur les couleurs.
        guard session.eyedropper == nil else {
            session.isNavigating = false
            gesture.setTranslation(.zero, in: gesture.view)
            return
        }
        trackNavigation(gesture)
        guard let view = gesture.view, view.bounds.width > 0, view.bounds.height > 0 else { return }
        let t = gesture.translation(in: view)
        let size = view.bounds.size
        session.view.pan(byNDC: [Double(t.x / size.width) * 2, -Double(t.y / size.height) * 2],
                         aspect: Double(size.width / size.height))
        gesture.setTranslation(.zero, in: view)
    }

    @objc func handleRotation(_ gesture: UIRotationGestureRecognizer) {
        trackNavigation(gesture)
        guard session.eyedropper == nil else {
            gesture.rotation = 0
            return
        }
        if gesture.state == .began { session.rotationBegan() }
        session.view.rotate(by: Double(gesture.rotation))
        gesture.rotation = 0
        if gesture.state == .ended || gesture.state == .cancelled { session.rotationEnded() }
    }

    /// Grille visible pendant les gestes de navigation : sur une toile vide, c'est elle qui montre que la vue tourne.
    private func trackNavigation(_ gesture: UIGestureRecognizer) {
        if gesture.state == .began { session.lookAnimation = nil } // la main reprend la vue
        switch gesture.state {
        case .began, .changed: session.isNavigating = true
        default: session.isNavigating = false
        }
    }

    // MARK: - Historique (D6)

    @objc func handleUndoTap(_ gesture: UITapGestureRecognizer) {
        session.perform(session.preferences.twoFingerDoubleTap)
    }

    @objc func handleRedoTap(_ gesture: UITapGestureRecognizer) {
        session.perform(session.preferences.threeFingerDoubleTap)
    }

    /// Frotté à trois doigts : efface le calque.
    @objc func handleScrub(_ gesture: UIPanGestureRecognizer) {
        guard let view = gesture.view else { return }
        let x = Double(gesture.translation(in: view).x)
        switch gesture.state {
        case .began:
            scrub = ScrubDetector(startX: x)
        case .changed:
            if scrub?.moved(to: x) == true { session.scrubToClear() }
        default:
            scrub = nil
        }
    }

    @objc func handleFourFingerTap(_ gesture: UITapGestureRecognizer) {
        session.strokeCancelled()
        session.perform(session.preferences.fourFingerTap)
    }

    /// Maintien à deux doigts : annulation rapide continue.
    @objc func handleUndoHold(_ gesture: UILongPressGestureRecognizer) {
        guard session.preferences.rapidUndoHold else { return }
        switch gesture.state {
        case .began:
            session.undo()
            rapidUndoTimer?.invalidate()
            rapidUndoTimer = Timer.scheduledTimer(withTimeInterval: 0.12, repeats: true) { [weak self] _ in
                MainActor.assumeIsolated { self?.session.undo() }
            }
        case .ended, .cancelled, .failed:
            rapidUndoTimer?.invalidate()
            rapidUndoTimer = nil
        default:
            break
        }
    }

    // MARK: - Pipette

    @objc func handleEyedropper(_ gesture: UILongPressGestureRecognizer) {
        guard let view = gesture.view as? CanvasMTKView else { return }
        switch gesture.state {
        case .began:
            // Pas pendant un trait au Pencil (main posée), ni quand le doigt tient une sélection ou une transformation.
            guard session.preferences.eyedropperHold, session.transform == nil, session.tool != .select,
                  !session.quickShapeApplied, view.yieldToEyedropper() else { return }
            session.strokeCancelled()
            session.eyedropperBegan(at: gesture.location(in: view), in: view.bounds.size)
        case .changed:
            session.eyedropperMoved(to: gesture.location(in: view), in: view.bounds.size)
        case .ended:
            session.eyedropperEnded()
        default:
            session.eyedropper = nil
        }
    }

    /// Pendant qu'une forme parfaite est réglée, un doigt la contraint : il ne déplace pas la vue.
    func gestureRecognizerShouldBegin(_ gestureRecognizer: UIGestureRecognizer) -> Bool {
        !(session.quickShapeApplied && session.canvas?.isStroking == true)
    }

    func gestureRecognizer(_ gestureRecognizer: UIGestureRecognizer,
                           shouldRecognizeSimultaneouslyWith other: UIGestureRecognizer) -> Bool {
        true
    }
}

extension CanvasCoordinator: @preconcurrency MTKViewDelegate {
    func mtkView(_ view: MTKView, drawableSizeWillChange size: CGSize) {}

    func draw(in view: MTKView) {
        render(in: view)
    }
}

struct MetalCanvas: UIViewRepresentable {
    let session: CanvasSession

    func makeCoordinator() -> CanvasCoordinator {
        CanvasCoordinator(session: session)
    }

    func makeUIView(context: Context) -> CanvasMTKView {
        let coordinator = context.coordinator
        let view = CanvasMTKView(frame: .zero, device: coordinator.device)
        view.coordinator = coordinator
        view.delegate = coordinator
        view.colorPixelFormat = .bgra8Unorm_srgb
        view.preferredFramesPerSecond = 120
        view.isMultipleTouchEnabled = true

        let pinch = UIPinchGestureRecognizer(target: coordinator, action: #selector(CanvasCoordinator.handlePinch(_:)))
        let pan = UIPanGestureRecognizer(target: coordinator, action: #selector(CanvasCoordinator.handlePan(_:)))
        pan.minimumNumberOfTouches = 1
        pan.maximumNumberOfTouches = 2
        view.panGesture = pan
        let rotation = UIRotationGestureRecognizer(target: coordinator, action: #selector(CanvasCoordinator.handleRotation(_:)))

        let undoTap = UITapGestureRecognizer(target: coordinator, action: #selector(CanvasCoordinator.handleUndoTap(_:)))
        undoTap.numberOfTouchesRequired = 2
        undoTap.numberOfTapsRequired = 1 // tap simple, comme Procreate : le double tap échouait souvent
        let redoTap = UITapGestureRecognizer(target: coordinator, action: #selector(CanvasCoordinator.handleRedoTap(_:)))
        redoTap.numberOfTouchesRequired = 3
        redoTap.numberOfTapsRequired = 1
        let undoHold = UILongPressGestureRecognizer(target: coordinator, action: #selector(CanvasCoordinator.handleUndoHold(_:)))
        undoHold.numberOfTouchesRequired = 2
        undoHold.minimumPressDuration = 0.6
        let eyedropper = UILongPressGestureRecognizer(target: coordinator, action: #selector(CanvasCoordinator.handleEyedropper(_:)))
        eyedropper.numberOfTouchesRequired = 1
        eyedropper.minimumPressDuration = 0.5

        let fourTap = UITapGestureRecognizer(target: coordinator, action: #selector(CanvasCoordinator.handleFourFingerTap(_:)))
        fourTap.numberOfTouchesRequired = 4
        fourTap.numberOfTapsRequired = 1

        // Double tap sur le Pencil 2 : l'action choisie dans les réglages d'iPadOS.
        let pencil = UIPencilInteraction()
        pencil.delegate = coordinator
        view.addInteraction(pencil)

        let scrub = UIPanGestureRecognizer(target: coordinator, action: #selector(CanvasCoordinator.handleScrub(_:)))
        scrub.minimumNumberOfTouches = 3
        scrub.maximumNumberOfTouches = 3

        for gesture in [pinch, pan, rotation, undoTap, redoTap, undoHold, eyedropper, fourTap, scrub] as [UIGestureRecognizer] {
            gesture.delegate = coordinator
            // Gestes au doigt seulement : le Pencil ne fait que dessiner.
            gesture.allowedTouchTypes = [NSNumber(value: UITouch.TouchType.direct.rawValue)]
            view.addGestureRecognizer(gesture)
        }
        view.applyTouchPreferences()
        return view
    }

    func updateUIView(_ uiView: CanvasMTKView, context: Context) {
        // Observés : la préférence, l'outil Sélection et la transformation s'appliquent tout de suite.
        _ = (session.preferences.fingerPainting, session.tool, session.transform != nil)
        uiView.applyTouchPreferences()
    }
}

// MARK: - Écran

struct CanvasScreen: View {
    @Bindable var session: CanvasSession
    @Environment(\.scenePhase) private var scenePhase

    var body: some View {
        ZStack(alignment: .top) {
            MetalCanvas(session: session)
                .ignoresSafeArea()
            SelectionDragOverlay(session: session)
                .ignoresSafeArea()
                .allowsHitTesting(false)
            TransformOverlay(session: session)
                .ignoresSafeArea()
                .allowsHitTesting(false)
            if session.shows360Grid {
                Drawing360Grid(session: session)
                    .ignoresSafeArea()
                    .allowsHitTesting(false)
            }
            if session.perspectiveEditing {
                VanishingHandles(session: session)
                    .ignoresSafeArea()
            }
            if !session.interfaceHidden {
                ContextBar(session: session)
                    .padding(.top, DockStyle.menuInset)
                BrushRail(session: session)
                    .padding(.top, 70)
                    .padding(.bottom, DockStyle.sideBottomInset)
                    .frame(maxWidth: .infinity, maxHeight: .infinity,
                           alignment: session.preferences.leftHanded ? .trailing : .leading)
                ToolDock(session: session)
                    .padding(.horizontal, 8)
                    .padding(.top, 70)
                    .padding(.bottom, DockStyle.sideBottomInset)
                    .frame(maxWidth: .infinity, maxHeight: .infinity,
                           alignment: Alignment(horizontal: session.preferences.leftHanded ? .leading : .trailing, vertical: .dock))
                ProjectBar(session: session)
                Group {
                    if session.transform != nil {
                        TransformToolbar(session: session)
                    } else if session.tool == .select {
                        SelectionToolbar(session: session)
                    }
                }
                .padding(.horizontal, 16)
                .padding(.bottom, 14)
                .frame(maxHeight: .infinity, alignment: .bottom)
            }
            if session.showReference, !session.interfaceHidden {
                ReferenceWindow(session: session)
                    .padding(.trailing, DockStyle.sideInset)
                    .padding(.bottom, 90)
                    .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .bottomTrailing)
            }
            if session.showLights, !session.interfaceHidden {
                LightsPanel(session: session)
                    .padding(.leading, DockStyle.sideInset)
                    .padding(.bottom, 90)
                    .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .bottomLeading)
            }
            if session.showTimeline, !session.interfaceHidden {
                TimelineBar(session: session)
                    .padding(.horizontal, DockStyle.sideInset - 12)
                    .padding(.bottom, 84)
                    .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .bottom)
            }
            if session.showAnimationPanel, !session.interfaceHidden {
                AnimationPanel(session: session)
                    .padding(.trailing, DockStyle.sideInset)
                    .padding(.bottom, session.showTimeline ? 200 : 90)
                    .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .bottomTrailing)
            }
            if session.showPerformance {
                PerformanceHUD(session: session)
                    .padding(.leading, DockStyle.sideInset)
                    .padding(.top, DockStyle.menuInset)
                    .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)
            }
            if session.showModelPreview, !session.interfaceHidden {
                ModelPreviewPanel(session: session)
                    .padding(.leading, DockStyle.sideInset)
                    .padding(.top, DockStyle.menuInset)
                    .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)
            }
            if session.showLightingPreview, !session.interfaceHidden {
                LightingPreviewPanel(session: session)
                    .padding(.trailing, DockStyle.sideInset)
                    .padding(.top, DockStyle.menuInset)
                    .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topTrailing)
            }
            ColorDropSwatch(session: session)
                .ignoresSafeArea()
            EyedropperOverlay(session: session)
                .ignoresSafeArea()
                .allowsHitTesting(false)
            if session.showSizePreview {
                BrushSizePreview(session: session)
                    .allowsHitTesting(false)
            }
            if let toast = session.toast {
                ToastView(text: toast)
                    .padding(.top, session.interfaceHidden ? 12 : DockStyle.menuInset)
                    .allowsHitTesting(false)
            }
        }
        .animation(.easeOut(duration: 0.2), value: session.toast)
        .statusBarHidden(true)
        .dropDestination(for: Data.self) { items, _ in
            guard let data = items.first else { return false }
            session.loadImport(data: data, name: "Glisser-déposer")
            return true
        }
        .sheet(item: $session.pendingImport) { pending in ImportSheet(session: session, pending: pending) }
        .sheet(isPresented: $session.showExport, onDismiss: { session.exportActiveLayerOnly = false }) { ExportSheet(session: session, kind: session.exportKind) }
        .sheet(isPresented: $session.showTimelapse) { TimelapseSheet(session: session) }
        .sheet(isPresented: $session.showAnimationExport) { AnimationExportSheet(session: session) }
        .sheet(isPresented: $session.showPreferences) { PreferencesSheet(session: session) }
        .sheet(isPresented: $session.showAbout) { AboutSheet() }
        .sheet(isPresented: $session.showSnapshots) { SnapshotsSheet(session: session) }
        .sheet(isPresented: $session.showTextSheet) { TextSheet(session: session) }
        .sheet(isPresented: $session.showBrushLibrary) { BrushLibrarySheet(session: session) }
        .fullScreenCover(isPresented: $session.showBrushStudio) { BrushStudioView(session: session) }
        .sheet(isPresented: $session.showRotation, onDismiss: {
            session.rotationLayerOnly = false
            session.sphereRotation = .zero
        }) {
            SphereRotationPanel(session: session)
                .padding(24)
                .presentationDetents([.medium])
        }
        .fileImporter(isPresented: $session.showImporter, allowedContentTypes: importableTypes, allowsMultipleSelection: true) { result in
            if case .success(let urls) = result { session.loadImport(urls: urls) }
        }
        .onChange(of: scenePhase) { _, phase in
            if phase == .background { session.saveForBackground() }
        }
        .onReceive(NotificationCenter.default.publisher(for: UIApplication.didReceiveMemoryWarningNotification)) { _ in
            session.handleMemoryWarning()
        }
    }
}

/// Colonne de gauche, comme dans Procreate : taille et opacité de l'outil, annuler / rétablir.
struct SideControls: View {
    @Bindable var session: CanvasSession

    var body: some View {
        VStack(spacing: 28) {
            VerticalSlider(value: $session.settings.radiusDegrees, range: 0.3...30, label: "Taille")
            VerticalSlider(value: $session.settings.opacity, range: 0.02...1, label: "Opacité")
            VStack(spacing: 14) {
                Button { session.undo() } label: { Image(systemName: "arrow.uturn.backward") }
                    .disabled(!session.canUndo)
                Button { session.redo() } label: { Image(systemName: "arrow.uturn.forward") }
                    .disabled(!session.canRedo)
            }
            .font(.title3)
        }
        .padding(.vertical, 22)
        .padding(.horizontal, 10)
        .background(.ultraThinMaterial, in: Capsule())
    }
}

struct VerticalSlider: View {
    @Binding var value: Double
    let range: ClosedRange<Double>
    let label: String

    var body: some View {
        VStack(spacing: 6) {
            Text(tr(label)).font(.caption2).foregroundStyle(.secondary)
            GeometryReader { geo in
                let span = range.upperBound - range.lowerBound
                let fraction = (value - range.lowerBound) / span
                ZStack(alignment: .bottom) {
                    Capsule().fill(.quaternary)
                    Capsule().fill(.tint).frame(height: max(10, geo.size.height * fraction))
                }
                .contentShape(Rectangle())
                .gesture(DragGesture(minimumDistance: 0).onChanged { drag in
                    let f = 1 - min(max(drag.location.y / geo.size.height, 0), 1)
                    value = range.lowerBound + f * span
                })
            }
            .frame(width: 26, height: 170)
        }
    }
}

struct CanvasToolbar: View {
    @Bindable var session: CanvasSession

    var body: some View {
        VStack(alignment: .leading, spacing: 10) {
            HStack(spacing: 14) {
                FileMenu(session: session)
                    .fixedSize()
                LayersButton(session: session)

                Picker("Vue", selection: Binding(get: { session.mode }, set: { session.setMode($0) })) {
                    ForEach(ViewMode.allCases, id: \.self) { Text($0.label).tag($0) }
                }
                .pickerStyle(.segmented)
                .frame(width: 280)

                Button(session.mode == .unfolded ? "Replier" : "Déplier",
                       systemImage: session.mode == .unfolded ? "globe" : "rectangle.expand.vertical") {
                    session.toggleUnfold()
                }
                .buttonStyle(.borderedProminent)

                if session.mode == .flat {
                    Menu("Face", systemImage: "cube") {
                        ForEach(CubeFace.allCases, id: \.self) { face in
                            Button(face.label) { session.showFace(face) }
                        }
                    }
                }
                if session.mode != .unfolded {
                    Toggle("Horizon verrouillé", isOn: Binding(get: { session.horizonLocked },
                                                              set: { session.setHorizonLocked($0) }))
                        .fixedSize()
                }
                if session.mode != .unfolded {
                    Text("Champ \(session.fovLabel)")
                        .monospacedDigit()
                        .foregroundStyle(.secondary)
                }
            }

            HStack(spacing: 16) {
                ToolPicker(session: session)
                AdjustmentsMenu(session: session)

                Button {
                    session.showColorPicker = true
                } label: {
                    Circle()
                        .fill(Color(.sRGB, red: session.color.x, green: session.color.y, blue: session.color.z))
                        .frame(width: 30, height: 30)
                        .overlay(Circle().stroke(.white.opacity(0.8), lineWidth: 2))
                }
                .popover(isPresented: $session.showColorPicker) {
                    ColorPickerPanel(session: session)
                        .padding(18)
                }

                ToolOptions(session: session)
                SphereToolsMenus(session: session)

                Menu("Fusion : \(session.blendSpace.label)") {
                    ForEach(BlendSpace.allCases, id: \.self) { space in
                        Button(space.label) { session.setBlendSpace(space) }
                    }
                }

                Picker("Affichage", selection: $session.toneMapping) {
                    ForEach(ToneMapping.allCases, id: \.self) { Text($0.label).tag($0) }
                }
                .pickerStyle(.menu)

                VStack(alignment: .leading, spacing: 2) {
                    Text("Exposition \(session.exposure, format: .number.precision(.fractionLength(1))) EV")
                    Slider(value: $session.exposure, in: -4...4)
                }
                .frame(width: 170)
            }
        }
        .font(.callout)
        .padding(12)
        .background(.ultraThinMaterial, in: RoundedRectangle(cornerRadius: 14))
    }
}

extension CanvasCoordinator: UIPencilInteractionDelegate {
    /// Double tap sur le Pencil 2, selon le réglage d'iPadOS (Réglages > Apple Pencil).
    func pencilInteractionDidTap(_ interaction: UIPencilInteraction) {
        switch UIPencilInteraction.preferredTapAction {
        case .switchEraser, .switchPrevious:
            session.tool = session.tool == .eraser ? .brush : .eraser
            session.showToast(session.tool.label)
        case .showColorPalette:
            session.showColorPicker.toggle()
        case .showInkAttributes:
            session.showBrushes.toggle()
        default:
            break
        }
    }
}
