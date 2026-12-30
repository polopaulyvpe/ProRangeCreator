import Metal
import PRCore
import PRStorage

/// La pile de calques côté GPU, avec le cycle de vie d'un trait.
///
/// **Chemin rapide (GPU)** : quand c'est exact, on garde trois textures :
/// - *dessous* : papier + éléments racine sous le calque actif, composés sur le CPU ;
/// - *actif* : le calque actif seul, que le pinceau GPU peint directement ;
/// - *dessus* : éléments racine au-dessus, composés sur transparent.
/// Le shader d'affichage fait `dessus ⊕ (actif ⊕mode dessous)`. C'est exact si le calque actif est à la racine, sans masque
/// ni écrêtage, et si tout ce qui est visible au-dessus est en mode Normal (le Normal est associatif), sans écrêtage sur le calque actif.
///
/// **Chemin GPU composé** (`composesAbove`) : des calques simples au-dessus du calque actif (Normal compris, sauf aperçu
/// demandé par `requestSeparateDisplay`). La texture *dessus* reçoit alors l'image finale, recomposée sur le GPU à chaque
/// image sous les seules tuiles touchées (`GPUCompositor.composeFinal`), et c'est elle que l'affichage montre.
///
/// **Changer de calque ne recompose rien** : l'image montrée ne change pas (même `Signature`), elle est gardée (ramenée
/// dans *dessus* si besoin) ; le cache *dessous* est refait tuile par tuile, à la demande sous les tuiles à composer et au
/// fil des images de repos. Un changement de la pile (mode, visibilité…) recompose l'image finale au fil des images, en
/// commençant par les tuiles touchées. Seul le tout premier affichage est composé d'un coup.
///
/// **Chemin GPU général** (`usesProgram`) : calque actif dans un groupe, masqué ou écrêté, ou groupes, masques, écrêtage
/// au-dessus. Un `CompositionProgram` refait la composition CPU sur le GPU sous les tuiles touchées : ce qui ne dépend pas
/// du calque actif est aplati une fois sur le CPU (copies gardées tant que leur contenu ne change pas).
///
/// **Sélection** : les traits sont posés sur le calque CPU (limités à la sélection) sans quitter le chemin GPU.
///
/// **Chemin CPU** sinon (peinture du masque, toile > 8K) :
/// le pinceau peint le calque CPU et les tuiles touchées sont recomposées entièrement sur le CPU dans la texture *dessous*.
///
/// Les outils qui lisent les pixels (doigt, clonage, liquéfier, effet : `forceCPU`) modifient le calque CPU ; sur le chemin
/// GPU, les tuiles touchées sont renvoyées à la texture du calque actif à chaque image (pas de changement de chemin).
public final class StackCanvas {
    public private(set) var stack: LayerStack
    public var activeID: UUID {
        didSet { setNeedsRefresh() }
    }
    /// Affichage séparé demandé pour un aperçu (`requestSeparateDisplay`) : pris en compte par le rafraîchissement
    /// suivant seulement. Le suivant (fin de l'aperçu, autre calque…) revient au chemin composé, sans rien recomposer.
    private var separateRequested = false
    /// Le pinceau peint le masque du calque actif au lieu de ses pixels.
    public var paintingMask = false {
        didSet { setNeedsRefresh() }
    }
    public var blendSpace: BlendSpace = .perceptual {
        didSet { setNeedsRefresh() }
    }
    /// Couleur d'arrière-plan de la pile (nil : cachée, fond transparent).
    public var paper: SIMD3<Float>? { stack.backgroundVisible ? stack.background : nil }
    /// Outils qui lisent les pixels pendant le trait (doigt, clonage…) : les traits suivants modifient le calque CPU
    /// (`edit`), sans changer de chemin d'affichage.
    public var forceCPU = false
    /// Sélection active : la peinture et les outils y sont limités (traits posés sur le calque CPU), et l'affichage
    /// assombrit le reste. Le chemin d'affichage ne change pas.
    public var selection: SelectionMask? {
        didSet { selectionChanged() }
    }
    /// Texture de la sélection pour l'affichage, et contenu flottant pendant une transformation.
    public let selectionTexture: DisplayTexture?
    public let floatingTexture: DisplayTexture?
    /// Pelures d'oignon de l'animation (résolution d'aperçu).
    public let onionTexture: DisplayTexture?
    public private(set) var hasOnion = false
    public private(set) var hasFloating = false

    public let below: DisplayTexture?
    public let active: DisplayTexture?
    public let above: DisplayTexture?
    public private(set) var usesFastPath = false
    /// Chemin GPU composé : la texture *dessus* tient l'image finale (calques non Normal au-dessus du calque actif).
    public private(set) var composesAbove = false
    /// Vrai si l'affichage montre le calque actif à part (aperçus en direct de sa rotation, de son opacité…).
    public var showsActiveSeparately: Bool { usesFastPath && !composesAbove }
    private var aboveIsEmpty = true
    /// Chemin GPU général : l'image finale est calculée par un programme de composition (groupes, masques, écrêtage).
    private var usesProgram = false
    /// Programme en cours (reconstruit après un rafraîchissement ou un changement hors du calque actif).
    private var program: CompositionProgram?
    private let programBuilder = CompositionProgramBuilder()
    /// Tuiles de l'image finale à recomposer dès cette image (pinceau, calque actif ; chemin GPU composé).
    private var finalDirty = Set<TileCoord>()
    /// Tuiles de l'image finale à recomposer sans urgence (rafraîchissement, propriétés, filtre) : quelques-unes par
    /// image, dans l'ordre de la toile ; d'ici là, l'écran garde leur état précédent.
    private var finalPending = Set<TileCoord>()
    /// Tuiles du cache *dessous* à refaire (chemin composé) : à la demande sous les tuiles composées, et au repos.
    private var belowStale = Set<TileCoord>()
    /// Rien au-dessus du calque actif : affichage séparé dès que le cache *dessous* est prêt (image finale d'ici là).
    private var separateWhenReady = false
    /// Ce que tiennent les textures, pour garder l'image affichée quand seule la décomposition change.
    private enum Shown {
        case nothing
        /// *dessous* = image finale (chemin CPU).
        case cpu
        /// Le shader compose *dessous*, *actif* (ce mode, cette opacité) et, s'il y en a, *dessus*.
        case separate(withAbove: Bool, mode: PRCore.BlendMode, opacity: Float)
        /// *dessus* = image finale.
        case composed
    }
    private var shown = Shown.nothing
    /// Pile vers laquelle tend l'image montrée (tuiles en attente comprises) ; nil : inconnue.
    private var shownSignature: Signature?
    /// Calque (et version) que tient la texture *actif*, hors tuiles de `activeDirty` et hors trait GPU en cours ;
    /// nil : à renvoyer en entier au prochain rafraîchissement.
    private var activeUpload: (layer: ObjectIdentifier, version: Int)?
    /// Tampon d'image où le calque actif a été envoyé (copies GPU peut-être pas encore exécutées) : à attendre avant que
    /// le processeur ou une autre file de commandes n'écrive dans sa texture.
    private var activeUploadCommands: (any MTLCommandBuffer)?
    /// Le trait en cours modifie le calque CPU (chemin CPU, ou outil qui lit les pixels).
    private var cpuStroke = false
    /// Le trait en cours est peint par le pinceau GPU dans la texture du calque actif.
    private var gpuStroke: Bool { usesFastPath && !cpuStroke }

    private let brush: BrushEngine?
    private let queue: (any MTLCommandQueue)?
    private var needsRefresh = true
    private var pending: [SphericalDab] = []
    private var strokeTiles = Set<TileCoord>()
    /// Tuiles du calque actif à renvoyer au GPU (chemin rapide).
    private var activeDirty = Set<TileCoord>()
    /// Tuiles à recomposer sur le CPU (dessous et dessus en chemin rapide, tout en chemin CPU).
    private var compositeDirty = Set<TileCoord>()
    private var stroking = false
    private var strokeLayer: TiledLayer?
    /// Trait à masque (glacis, flux, pinceau double) ; nil = chaque dab est posé directement.
    private var strokeStyle: StrokeStyle?
    private var strokeBuffer: StrokeBuffer?
    /// Masque du trait et copie du calque actif d'avant le trait (chemin rapide), créés au premier trait.
    private var strokeMaskTexture: (any MTLTexture)?
    private var strokeOriginalTexture: (any MTLTexture)?
    /// Couleur par texel d'un pinceau à couleur variable (créée au premier besoin).
    private var strokeColorTexture: (any MTLTexture)?
    /// Textures du trait préparées d'avance (`startWarmUp`, une fois par toile) : tuiles encore à toucher, quelques-unes
    /// par image, dans le tampon de l'image (même file que les dabs du trait : l'ordre est celui des images).
    private var warmUpTiles: [(texture: any MTLTexture, coord: TileCoord)] = []
    private var warmUpZeros: (any MTLBuffer)?
    private var didWarmUp = false
    /// Une image encodée avec des tuiles de préparation : le trait suivant attend qu'elle soit finie.
    private var warmUpInFlight = false
    /// Tuiles préparées par image : 16 (8 Mo de zéros), environ 0,1 ms de GPU sur l'iPad.
    private static let warmUpPerFrame = 16

    /// Vrai tant que les textures du trait se préparent (quelques tuiles par image, toile au repos).
    public var isPreparingStrokeTextures: Bool { !warmUpTiles.isEmpty }

    /// Durées (ms) de la dernière fin de trait GPU : derniers dabs et attente du GPU, relecture des tuiles, rangement dans
    /// le calque (banc d'essai).
    public private(set) var lastStrokeEndTimings: (gpu: Double, read: Double, store: Double) = (0, 0, 0)
    /// Anticipation : copies du masque et de la couleur où sont posés les dabs prédits, tuiles qu'ils recouvrent,
    /// dabs à poser à la prochaine image.
    private var predictionMaskTexture: (any MTLTexture)?
    private var predictionColorTexture: (any MTLTexture)?
    private var predictionTiles = Set<TileCoord>()
    private var predicted: [SphericalDab] = []
    private var lastCommands: (any MTLCommandBuffer)?
    /// Humidité de la peinture du calque peint (voir `WetMap`), et sa copie GPU ; créées au premier trait à médium.
    public private(set) var wetMap: WetMap?
    private var wetTexture: (any MTLTexture)?
    /// Dabs du trait en cours (la carte d'humidité est mouillée d'après eux à la fin).
    private var strokeDabs: [SphericalDab] = []
    /// Tuiles touchées par le trait en cours (relues à la fin) ; `strokeTiles` comprend aussi celles du lavis prolongé.
    private var penTiles = Set<TileCoord>()
    /// Lavis d'aquarelle encore mouillé : un trait du même pinceau posé avant `until` (horloge de la toile) le prolonge
    /// (même masque, même couleur, même original), et les deux se fondent sans bord entre eux.
    private struct Wash {
        var layerID: UUID
        var style: StrokeStyle
        var until: Float
    }
    private var wash: Wash?
    private var continuesWash = false

    public init(stack: LayerStack, device: (any MTLDevice)?, maxDisplayWidth: Int = 8192) {
        self.stack = stack
        activeID = stack.items.last { !$0.isGroup }!.id
        func texture() -> DisplayTexture? {
            device.flatMap { try? DisplayTexture(device: $0, layerWidth: stack.width, maxWidth: maxDisplayWidth) }
        }
        let belowTexture = texture()
        below = belowTexture
        active = texture()
        above = texture()
        // Sélection et contenu flottant : l'affichage suffit, une résolution réduite convient.
        func preview() -> DisplayTexture? {
            device.flatMap { try? DisplayTexture(device: $0, layerWidth: stack.width, maxWidth: min(maxDisplayWidth, 4096)) }
        }
        selectionTexture = preview()
        floatingTexture = preview()
        onionTexture = preview()
        let fullResolution = belowTexture?.isFullResolution == true && stack.format == .rgba16Float
        brush = fullResolution ? device.flatMap { try? BrushEngine(device: $0) } : nil
        queue = device?.makeCommandQueue()
    }

    public var isStroking: Bool { stroking }

    /// Même taille seulement : les textures d'affichage sont dimensionnées pour la toile d'origine.
    public func replaceStack(_ newStack: LayerStack) {
        precondition(newStack.width == stack.width && newStack.height == stack.height,
                     "toile de taille différente : créer un nouveau StackCanvas")
        cancelStroke()
        wash = nil
        stack = newStack
        activeID = newStack.items.last { !$0.isGroup }!.id
        paintingMask = false
        // Autre pile : rien de l'image affichée n'est réutilisable.
        shown = .nothing
        shownSignature = nil
        activeUpload = nil
    }

    /// La structure ou des propriétés ont changé : caches à reconstruire à la prochaine image.
    public func setNeedsRefresh() {
        needsRefresh = true
    }

    /// Des pixels d'un calque (ou masque) ont changé hors pinceau (annuler, rétablir…).
    public func invalidate(_ tiles: some Sequence<TileCoord>, layerID: UUID) {
        // Pixels remplacés (annuler…) : le lavis s'arrête et la peinture de ces tuiles est sèche.
        wash = nil
        if let wetMap, wetMap.layerID == layerID { uploadWet(wetMap.dry(tiles)) }
        if usesFastPath, layerID == stack.item(activeID)?.layer?.id {
            activeDirty.formUnion(tiles)
        } else {
            compositeDirty.formUnion(tiles)
        }
    }

    // MARK: - Trait

    private var paintTarget: TiledLayer? {
        guard let item = stack.item(activeID) else { return nil }
        return paintingMask ? item.mask : item.layer
    }

    /// Commence un trait. Avec `style`, les dabs s'accumulent dans le masque du trait (voir `StrokeMask`) ;
    /// sans, chacun est posé directement sur le calque.
    public func beginStroke(style: StrokeStyle? = nil) {
        cancelStroke()
        if needsRefresh { refresh() }
        settleActiveUpload()
        guard let target = paintTarget else { return }
        stroking = true
        strokeLayer = target
        // Sélection : dabs posés sur le calque CPU (la référence, limitée à la sélection), renvoyés au GPU à chaque image.
        cpuStroke = !usesFastPath || forceCPU || selection != nil
        let wet = style.map { $0.watercolor != nil || $0.medium != nil || $0.dryTime > 0 } ?? false
        if wet { prepareWet(for: target) }
        // Aquarelle posée sur le lavis encore mouillé du même pinceau : elle s'y fond.
        continuesWash = false
        if let style, let current = wash, gpuStroke, style.mode == .paint, current.layerID == target.id,
           style.clock < current.until, let water = style.watercolor, let old = current.style.watercolor, water.sameWash(as: old) {
            continuesWash = true
        } else {
            wash = nil
            strokeTiles = []
        }
        penTiles = []
        strokeDabs = []
        if continuesWash, let style, var kept = wash?.style {
            // Le lavis garde son tirage et ses réglages : ses parties déjà peintes ne bougent pas.
            kept.clock = style.clock
            strokeStyle = kept
        } else {
            strokeStyle = style
        }
        strokeBuffer = style == nil ? nil : StrokeBuffer(wet: wet ? wetMap : nil)
        if cpuStroke { target.beginOperation() }
        if gpuStroke, let style, let brush, let active {
            // Préparation arrêtée : ses zéros ne doivent jamais tomber sur un trait (ni sur un lavis gardé ensuite). Les
            // images qui en contiennent sont finies avant (presque toujours déjà le cas).
            warmUpTiles = []
            warmUpZeros = nil
            if warmUpInFlight {
                waitForGPU()
                warmUpInFlight = false
            }
            let width = active.texture.width, height = active.texture.height
            if strokeMaskTexture == nil {
                strokeMaskTexture = brush.makeStrokeTexture(width: width, height: height)
                strokeOriginalTexture = brush.makeStrokeTexture(width: width, height: height)
            }
            if style.varyingColor, strokeColorTexture == nil { strokeColorTexture = brush.makeStrokeTexture(width: width, height: height) }
            if wet, wetTexture == nil, let wetMap {
                wetTexture = brush.makeWetTexture(canvasWidth: wetMap.canvasWidth, canvasHeight: wetMap.canvasHeight)
                uploadWet(wetMap.wetTiles)
            }
        }
    }

    /// Carte d'humidité du calque `target`, créée au besoin ; passer à un autre calque sèche toute la peinture.
    private func prepareWet(for target: TiledLayer) {
        if wetMap == nil { wetMap = WetMap(canvasWidth: stack.width, canvasHeight: stack.height) }
        guard let wetMap, wetMap.layerID != target.id else { return }
        uploadWet(wetMap.dryAll())
        wetMap.layerID = target.id
        wash = nil
    }

    /// Recopie ces tuiles de la carte d'humidité sur le GPU.
    private func uploadWet(_ tiles: Set<TileCoord>) {
        guard !tiles.isEmpty, let wetMap, let wetTexture, let brush else { return }
        waitForGPU()
        brush.upload(wetMap, tiles: tiles, into: wetTexture)
    }

    /// Humidité de la peinture du calque peint dans la direction `d`, à l'instant `clock` (0 = sèche).
    public func wetness(at d: Vec3, clock: Float) -> Float {
        guard let wetMap, let target = paintTarget, wetMap.layerID == target.id else { return 0 }
        return wetMap.wetness(at: d, now: clock)
    }

    /// Sèche d'un coup toute la peinture (et arrête le lavis en cours).
    public func dryAll() {
        wash = nil
        if let wetMap { uploadWet(wetMap.dryAll()) }
    }

    /// Anticipation : dabs des touches prédites du Pencil, montrés à la prochaine image seulement (remplacés par les
    /// suivants, effacés avant chaque nouveau dab réel). Chemin GPU et trait à masque seulement ; vide = aucune.
    public func setPrediction(_ dabs: [SphericalDab]) {
        guard stroking, gpuStroke, strokeStyle != nil else { return }
        predicted = dabs
    }

    /// Efface l'anticipation affichée (avant de poser des dabs réels ou de finir le trait).
    private func revertPrediction(into commands: any MTLCommandBuffer) {
        guard !predictionTiles.isEmpty else { return }
        if let brush, let active, let style = strokeStyle, let mask = strokeMaskTexture, let original = strokeOriginalTexture {
            brush.revertPrediction(tiles: predictionTiles, known: strokeTiles, style: style, space: blendSpace, alphaLock: alphaLocked,
                                   layer: active.texture, original: original, mask: mask, color: strokeColorTexture,
                                   wet: wetTexture, commandBuffer: commands)
            activeTextureChanged(predictionTiles)
        }
        predictionTiles = []
    }

    /// Pose l'anticipation demandée par-dessus le trait.
    private func drawPrediction(into commands: any MTLCommandBuffer) {
        guard !predicted.isEmpty, stroking, let brush, let active, let style = strokeStyle, let mask = strokeMaskTexture,
              let original = strokeOriginalTexture else { return }
        let width = active.texture.width, height = active.texture.height
        if predictionMaskTexture == nil { predictionMaskTexture = brush.makeStrokeTexture(width: width, height: height) }
        if style.varyingColor, predictionColorTexture == nil {
            predictionColorTexture = brush.makeStrokeTexture(width: width, height: height)
        }
        guard let scratch = predictionMaskTexture else { return }
        predictionTiles = brush.encodePrediction(predicted, style: style, space: blendSpace, alphaLock: alphaLocked,
                                                 layer: active.texture, original: original, mask: mask, color: strokeColorTexture,
                                                 scratchMask: scratch, scratchColor: predictionColorTexture, wet: wetTexture,
                                                 known: strokeTiles, commandBuffer: commands)
        activeTextureChanged(predictionTiles)
    }

    /// Le pinceau GPU a modifié ces tuiles du calque actif : mipmaps et image finale à refaire dessous.
    private func activeTextureChanged(_ tiles: Set<TileCoord>) {
        active?.markChanged(tiles)
        if composesAbove { finalDirty.formUnion(tiles) }
    }

    /// Tuiles modifiées sur le calque CPU pendant un trait : renvoyées au GPU à la prochaine image.
    private func cpuEdited(_ tiles: Set<TileCoord>) {
        if usesFastPath { activeDirty.formUnion(tiles) } else { compositeDirty.formUnion(tiles) }
    }

    /// Verrou alpha du chemin GPU (le même que `flushPending`).
    private var alphaLocked: Bool { stack.item(activeID)?.alphaLock == true }

    public func add(_ dabs: [SphericalDab]) {
        guard stroking, let target = strokeLayer, !dabs.isEmpty else { return }
        if (strokeStyle?.dryTime ?? 0) > 0 { strokeDabs.append(contentsOf: dabs) }
        if gpuStroke {
            pending.append(contentsOf: dabs)
        } else {
            let lock = !paintingMask && stack.item(activeID)?.alphaLock == true
            let limit: ((TileCoord) -> [Float]?)? = selection.map { mask in { mask.tileValues($0) } }
            for dab in dabs {
                if let style = strokeStyle, let buffer = strokeBuffer {
                    cpuEdited(target.stamp(dab, into: buffer, style: style, space: blendSpace, alphaLock: lock, selection: limit))
                } else {
                    cpuEdited(target.stamp(dab, space: blendSpace, alphaLock: lock, selection: limit))
                }
            }
        }
    }

    /// Repeint tout le trait à masque en cours avec ces dabs (effilement de fin calculé au lever) : les tuiles touchées
    /// reviennent à leur état d'avant le trait, le masque est vidé, puis les dabs sont reposés.
    public func replaceStroke(with dabs: [SphericalDab]) {
        // Un trait qui prolonge un lavis ne peut pas être repeint seul (le masque est commun).
        guard stroking, !continuesWash, let target = strokeLayer, let style = strokeStyle else { return }
        if style.dryTime > 0 { strokeDabs = dabs }
        let lock = !paintingMask && stack.item(activeID)?.alphaLock == true
        if gpuStroke {
            guard let brush, let active, let queue, let mask = strokeMaskTexture, let original = strokeOriginalTexture,
                  let commands = queue.makeCommandBuffer() else { return }
            predicted = []
            revertPrediction(into: commands)
            flushPending(into: commands)
            brush.resetStroke(tiles: strokeTiles, layer: active.texture, original: original, mask: mask, commandBuffer: commands)
            let touched = brush.encodeStroke(dabs, style: style, space: blendSpace, alphaLock: lock, layer: active.texture,
                                             original: original, mask: mask, color: strokeColorTexture, wet: wetTexture,
                                             known: strokeTiles, commandBuffer: commands)
            strokeTiles.formUnion(touched)
            penTiles.formUnion(touched)
            commands.commit()
            lastCommands = commands
            activeTextureChanged(strokeTiles)
        } else if let buffer = strokeBuffer {
            cpuEdited(target.resetStroke(buffer))
            let limit: ((TileCoord) -> [Float]?)? = selection.map { mask in { mask.tileValues($0) } }
            for dab in dabs {
                cpuEdited(target.stamp(dab, into: buffer, style: style, space: blendSpace, alphaLock: lock, selection: limit))
            }
        }
    }

    /// Doigt : sur le chemin GPU, les dabs sont posés par le kernel `smudgeDab` à la prochaine image (aucun calcul CPU) ;
    /// sinon, sur le calque CPU (`TiledLayer.smudge`, la référence).
    public func smudge(_ dabs: [BrushEngine.SmudgeDab], blur: Float, keepCoverage: Bool) {
        guard stroking, !dabs.isEmpty else { return }
        if gpuStroke, brush != nil {
            pendingSmudge.append(contentsOf: dabs)
            smudgeBlur = blur
            smudgeKeepsCoverage = keepCoverage
        } else {
            for item in dabs {
                edit { $0.smudge(item.dab, from: item.previous, strength: item.strength, blur: blur, keepCoverage: keepCoverage) }
            }
        }
    }

    private var pendingSmudge: [BrushEngine.SmudgeDab] = []
    private var smudgeBlur: Float = 0
    private var smudgeKeepsCoverage = false

    /// Pose les dabs du doigt en attente sur la texture du calque actif ; l'instantané réutilise la copie d'avant le trait.
    private func flushSmudge(into commands: any MTLCommandBuffer) {
        guard let brush, let active, !pendingSmudge.isEmpty else { return }
        if strokeOriginalTexture == nil {
            strokeOriginalTexture = brush.makeStrokeTexture(width: active.texture.width, height: active.texture.height)
        }
        guard let snapshot = strokeOriginalTexture else { return }
        let touched = brush.encodeSmudge(pendingSmudge, blur: smudgeBlur, keepCoverage: smudgeKeepsCoverage,
                                         layer: active.texture, snapshot: snapshot, commandBuffer: commands)
        pendingSmudge = []
        strokeTiles.formUnion(touched)
        penTiles.formUnion(touched)
        activeTextureChanged(touched)
    }

    /// Modification libre du calque CPU pendant un trait commencé avec `forceCPU` (doigt, clonage) ou sur le chemin CPU :
    /// `body` renvoie les tuiles touchées. Avec une sélection, le résultat y est limité.
    public func edit(_ body: (TiledLayer) -> Set<TileCoord>) {
        guard stroking, cpuStroke, let target = strokeLayer else { return }
        let tiles = body(target)
        if let selection { target.constrainCurrentOperation(to: selection, tiles: tiles) }
        cpuEdited(tiles)
    }

    /// La sélection a changé (tracé, annulation…) : on la renvoie à l'affichage.
    public func selectionChanged() {
        selection?.invalidateCache()
        guard let selectionTexture else { return }
        if let selection { selectionTexture.uploadAll(selection.layer) }
    }

    // MARK: - Ajustements et filtres

    /// Copie GPU du calque cible au début de l'aperçu d'un filtre (source de chaque aperçu).
    private var filterOriginal: (any MTLTexture)?
    private var filterResult: (any MTLTexture)?
    /// Calque et version au début du filtre : `filterOriginal` en est une copie exacte tant que la version n'a pas bougé.
    private var filterMark: (layer: ObjectIdentifier, version: Int)?
    private var filterEngineStorage: FilterEngine?

    public var filterEngine: FilterEngine? {
        if filterEngineStorage == nil, let device = queue?.device { filterEngineStorage = try? FilterEngine(device: device) }
        return filterEngineStorage
    }

    /// Vrai si l'aperçu s'affiche en direct (chemin GPU : on écrit dans la texture du calque actif).
    public var filterPreviewIsLive: Bool { filterOriginal != nil && livePreview }

    /// Aperçu écrit dans la texture du calque actif (pas avec une sélection : il déborderait).
    private var livePreview: Bool { usesFastPath && selection == nil }

    /// Prépare l'aperçu d'un filtre sur le calque cible.
    public func beginFilter() {
        cancelStroke()
        if needsRefresh { refresh() }
        settleActiveUpload()
        guard let engine = filterEngine, let target = paintTarget, target.format == .rgba16Float else { return }
        // Copie d'abord (la texture du calque actif peut servir de source), puis l'aperçu y écrira.
        filterOriginal = filterSource(target, engine: engine)
        filterMark = (ObjectIdentifier(target), target.contentVersion)
        activeUpload = nil
        filterResult = livePreview ? active?.texture : (try? engine.makeTexture(width: target.width, height: target.height))
    }

    /// Vrai si la texture du calque actif tient exactement `target` (pleine résolution, rien en attente) : elle peut servir
    /// de copie du calque sur le GPU.
    private func activeTextureHolds(_ target: TiledLayer) -> Bool {
        guard usesFastPath, !stroking, activeDirty.isEmpty, let active, active.isFullResolution,
              target === stack.item(activeID)?.layer, active.texture.width == target.width,
              active.texture.height == target.height, let upload = activeUpload else { return false }
        return upload.layer == ObjectIdentifier(target) && upload.version == target.contentVersion
    }

    /// Copie le niveau 0 d'une texture dans une autre de même taille, encodé dans `commands`.
    private static func encodeCopy(from source: any MTLTexture, to destination: any MTLTexture,
                                   commands: any MTLCommandBuffer) -> Bool {
        guard source.width == destination.width, source.height == destination.height,
              let blit = commands.makeBlitCommandEncoder() else { return false }
        blit.copy(from: source, sourceSlice: 0, sourceLevel: 0, sourceOrigin: MTLOrigin(x: 0, y: 0, z: 0),
                  sourceSize: MTLSize(width: source.width, height: source.height, depth: 1), to: destination,
                  destinationSlice: 0, destinationLevel: 0, destinationOrigin: MTLOrigin(x: 0, y: 0, z: 0))
        blit.endEncoding()
        return true
    }

    /// Met `copy` (copie exacte du contenu actuel de `layer`, calque actif) dans la texture du calque actif, par le GPU :
    /// rien à renvoyer depuis le processeur. `tiles` : tuiles dont l'image change (nil : toutes). Faux si impossible.
    private func showInActive(_ copy: any MTLTexture, layer: TiledLayer, tiles: [TileCoord]?) -> Bool {
        guard usesFastPath, let active, active.isFullResolution, layer === stack.item(activeID)?.layer, let queue,
              let commands = queue.makeCommandBuffer(),
              Self.encodeCopy(from: copy, to: active.texture, commands: commands) else { return false }
        // Les images (autre file) lisent cette texture : elles finissent avant, et la copie est finie avant la suivante.
        waitForGPU()
        commands.commit()
        commands.waitUntilCompleted()
        guard commands.status == .completed else { return false }
        if let tiles { active.markChanged(tiles) } else { active.markChanged() }
        if composesAbove { finalPending.formUnion(tiles ?? allTiles) }
        activeUpload = (ObjectIdentifier(layer), layer.contentVersion)
        return true
    }

    /// Copie du calque cible pour un filtre ou un dégradé : par le GPU depuis son cache (une tuile d'une couleur en un pixel,
    /// tuiles déjà là réutilisées), sinon tuile par tuile depuis le processeur.
    private func filterSource(_ target: TiledLayer, engine: FilterEngine) -> (any MTLTexture)? {
        let side = TileSize.side
        // La texture du calque actif le tient déjà : copie de GPU à GPU.
        if activeTextureHolds(target), let active, let queue,
           let texture = try? engine.makeTexture(width: target.width, height: target.height),
           let commands = queue.makeCommandBuffer(), Self.encodeCopy(from: active.texture, to: texture, commands: commands) {
            waitForGPU()
            commands.commit()
            commands.waitUntilCompleted()
            if commands.status == .completed { return texture }
        }
        if target.width % side == 0, target.height % side == 0, let gpu = gpuCompositor, let queue,
           let texture = try? engine.makeTexture(width: target.width, height: target.height),
           let commands = queue.makeCommandBuffer(), gpu.encodeLayerUpload(target, into: texture, commands: commands) {
            commands.commit()
            commands.waitUntilCompleted()
            if commands.status == .completed { return texture }
        }
        return try? engine.upload(target)
    }

    /// Dégradé sur tout le calque cible, calculé par le GPU (même calcul que `TiledLayer.applyGradient`, la référence),
    /// relu dans le calque, limité à la sélection s'il y en a une, et enregistré. Nil sans GPU ou si une étape échoue :
    /// l'appelant passe par le processeur.
    public func applyGradient(_ gradient: SphericalGradient, from: SIMD4<Float>, to: SIMD4<Float>,
                              space: BlendSpace) -> (layerID: UUID, deltas: [TileDelta])? {
        cancelStroke()
        if needsRefresh { refresh() }
        settleActiveUpload()
        guard let engine = filterEngine, let target = paintTarget, target.format == .rgba16Float,
              let source = filterSource(target, engine: engine),
              let result = try? engine.makeTexture(width: target.width, height: target.height) else { return nil }
        // Texture du calque actif à jour avant : seules les tuiles relues changent d'aspect ; sinon toutes.
        let inSync = activeTextureHolds(target)
        do {
            try engine.runGradient(gradient, from: from, to: to, space: space, source: source, destination: result)
        } catch {
            return nil
        }
        let deltas = engine.readBack(result, into: target, selection: selection)
        let coords = deltas.map(\.coord)
        // Sans sélection, le résultat est exactement le calque relu : copié dans la texture du calque actif par le GPU
        // (comme `invalidate`, le lavis s'arrête et ces tuiles sèchent).
        if selection == nil, !stroking, activeDirty.isEmpty, showInActive(result, layer: target, tiles: inSync ? coords : nil) {
            wash = nil
            if let wetMap, wetMap.layerID == target.id { uploadWet(wetMap.dry(coords)) }
        } else {
            invalidate(coords, layerID: target.id)
        }
        return (target.id, deltas)
    }

    /// Calcule le filtre ; en chemin GPU, le résultat s'affiche aussitôt.
    public func previewFilter(_ operation: FilterOperation) {
        guard let engine = filterEngine, let original = filterOriginal, let result = filterResult else { return }
        try? engine.run(operation, source: original, destination: result)
        if livePreview {
            active?.markChanged()
            if composesAbove { finalPending.formUnion(allTiles) }
        }
    }

    /// Opacité, mode ou visibilité du calque actif changés (aperçu en direct) : sur le chemin GPU composé, l'image finale
    /// est à refaire ; sinon ce sont des uniformes du shader, rien à faire.
    public func activePropertiesChanged() {
        program = nil
        // Seules les tuiles peintes du calque actif changent d'aspect.
        if usesFastPath, composesAbove { finalPending.formUnion(stack.item(activeID)?.layer?.storedTiles ?? allTiles) }
    }

    /// Aperçus du calque actif seul (opacité, mode, rotation) : affichage séparé tout de suite si la pile le permet
    /// (rien, ou seulement du Normal, au-dessus), quitte à refaire les caches maintenant. Sans effet sinon.
    public func requestSeparateDisplay() {
        guard !stroking, !needsRefresh, usesFastPath, composesAbove, !usesProgram, let index = rootIndexOfActive,
              stack.item(activeID)?.parent == nil else { return }
        if separateWhenReady {
            settleNow()
            return
        }
        let visible = stack.children(of: nil).dropFirst(index + 1).filter(\.isVisible)
        guard visible.allSatisfy({ $0.blendMode == .normal }) else { return }
        separateRequested = true
        refresh()
    }

    /// Composition encore en cours (image finale ou cache *dessous* à refaire au fil des images).
    public var hasPendingComposition: Bool { !finalPending.isEmpty || !belowStale.isEmpty || separateWhenReady }

    /// Termine tout de suite la composition en cours (attend le GPU).
    public func settleNow() {
        guard let queue else { return }
        settleActiveUpload()
        if !finalPending.isEmpty || !finalDirty.isEmpty { composeFinalNow() }
        while !belowStale.isEmpty {
            guard let commands = queue.makeCommandBuffer() else { break }
            rebuildBelow(Self.firstTiles(of: belowStale, count: GPUCompositor.batch), into: commands)
            commands.commit()
            commands.waitUntilCompleted()
        }
        if separateWhenReady {
            separateWhenReady = false
            composesAbove = false
        }
        noteShownMode()
    }

    /// Mémoire basse : cache de tuiles du GPU vidé, textures de travail du trait libérées (recréées au prochain trait).
    public func releaseMemory() {
        gpuCompositor?.purgeCache()
        guard !stroking, wash == nil else { return }
        warmUpTiles = []
        warmUpZeros = nil
        strokeMaskTexture = nil
        strokeOriginalTexture = nil
        strokeColorTexture = nil
        predictionMaskTexture = nil
        predictionColorTexture = nil
        predictionTiles = []
    }

    /// Termine : applique le dernier aperçu au calque (deltas enregistrés, limités à la sélection) ou l'abandonne.
    public func endFilter(apply: Bool) -> (layerID: UUID, deltas: [TileDelta])? {
        defer {
            filterOriginal = nil
            filterResult = nil
        }
        guard let engine = filterEngine, let result = filterResult, let target = paintTarget else { return nil }
        let mark = filterMark
        filterMark = nil
        let previewed = active.map { result === $0.texture } ?? false
        guard apply else {
            if previewed, let layer = stack.item(activeID)?.layer {
                // L'original, copie exacte du calque s'il n'a pas changé, revient dans la texture par le GPU.
                let unchanged = mark.map { $0.layer == ObjectIdentifier(layer) && $0.version == layer.contentVersion } ?? false
                if !(unchanged && filterOriginal.map { showInActive($0, layer: layer, tiles: nil) } == true) {
                    activeDirty.formUnion(layer.allTileCoords)
                }
            }
            return nil
        }
        let deltas = engine.readBack(result, into: target, selection: selection)
        if usesFastPath {
            if previewed, selection == nil, let layer = stack.item(activeID)?.layer, layer === target {
                // La texture montre déjà le résultat, identique au calque relu : rien à renvoyer.
                activeUpload = (ObjectIdentifier(layer), layer.contentVersion)
            } else if let layer = stack.item(activeID)?.layer {
                // Avec une sélection, la texture montre le filtre partout : on la recale sur le calque.
                activeDirty.formUnion(layer.allTileCoords)
            }
        } else {
            compositeDirty.formUnion(deltas.map(\.coord))
        }
        return (target.id, deltas)
    }

    /// Résultat du dernier aperçu, relu dans un calque à part (pour peindre l'effet au pinceau).
    public func filterResultLayer() -> TiledLayer? {
        guard let engine = filterEngine, let result = filterResult, let target = paintTarget else { return nil }
        let copy = TiledLayer(name: "Effet", width: target.width, height: target.height, format: .rgba16Float)
        // Calque de travail du pinceau d'effet : pas d'historique, donc rien à compresser.
        _ = engine.readBack(result, into: copy, selection: nil, record: false)
        return copy
    }

    /// Contenu à montrer pendant une transformation (le calque actif limité à la sélection), ou nil pour arrêter.
    public func setFloating(_ layer: TiledLayer?) {
        guard let floatingTexture else { return }
        hasFloating = layer != nil
        if let layer { floatingTexture.uploadAll(layer) }
    }

    /// Pelures d'oignon à montrer par-dessus la toile (dessins des images voisines, déjà teintés), ou nil pour les cacher.
    public func setOnion(_ layer: TiledLayer?) {
        guard let onionTexture else { return }
        hasOnion = layer != nil
        if let layer { onionTexture.uploadAll(layer) }
    }

    /// Termine le trait : renvoie le calque modifié et ses deltas (vides si rien n'a changé).
    public func endStroke() -> (layerID: UUID, deltas: [TileDelta])? {
        endStrokeDeferred().map { ($0.layerID, $0.deltas.wait()) }
    }

    /// Comme `endStroke`, les deltas étant compressés hors du fil principal : lever le Pencil ne fait plus que relire
    /// les tuiles du trait. `deltas.wait()` les donne (l'historique les attend au besoin, voir
    /// `UndoRedoManager.record(_:layerID:deferred:)`).
    public func endStrokeDeferred() -> (layerID: UUID, deltas: DeferredDeltas)? {
        guard stroking, let target = strokeLayer else { return nil }
        stroking = false
        strokeLayer = nil
        strokeBuffer = nil
        let style = strokeStyle
        let dabs = strokeDabs
        strokeDabs = []
        defer {
            strokeStyle = nil
            // La peinture posée mouille la carte (elle sèchera dans `dryTime` secondes).
            if let style, style.dryTime > 0, let wetMap, !dabs.isEmpty {
                uploadWet(wetMap.commit(dabs, now: style.clock, dryTime: style.dryTime))
            }
        }
        guard gpuStroke, let active, let queue else {
            wash = nil
            penTiles = []
            return (target.id, target.endOperationDeferred())
        }

        let started = CFAbsoluteTimeGetCurrent()
        var copied: (any MTLBuffer)?
        var coords: [TileCoord] = []
        if let commands = queue.makeCommandBuffer() {
            predicted = []
            revertPrediction(into: commands)
            flushPending(into: commands)
            // Tuiles du trait copiées par le GPU dans un tampon partagé, à la suite des derniers dabs.
            coords = Array(penTiles)
            copied = Self.encodeReadBack(coords, from: active.texture, into: commands)
            commands.commit()
            lastCommands = commands
        }
        waitForGPU()
        let waited = CFAbsoluteTimeGetCurrent()
        // Relues depuis la copie du GPU (lecture linéaire) ; sinon depuis la texture, en parallèle. Compressées ensuite en
        // arrière-plan.
        if coords.isEmpty { coords = Array(penTiles) }
        let pixels = copied.map { Self.tiles(in: $0, count: coords.count) } ?? active.readTiles(coords)
        let read = CFAbsoluteTimeGetCurrent()
        var updates: [(coord: TileCoord, bytes: [UInt8])] = []
        for (coord, bytes) in zip(coords, pixels) { updates.append((coord, bytes)) }
        let deltas = target.replaceTilesDeferred(updates)
        lastStrokeEndTimings = ((waited - started) * 1000, (read - waited) * 1000, (CFAbsoluteTimeGetCurrent() - read) * 1000)
        penTiles = []
        // Les tuiles du trait viennent d'être relues : la texture tient de nouveau exactement le calque.
        if activeUpload?.layer == ObjectIdentifier(target) { activeUpload = (ObjectIdentifier(target), target.contentVersion) }
        // Aquarelle : le lavis reste ouvert tant qu'il est mouillé (ses tuiles gardent masque, couleur et original).
        if let style, style.mode == .paint, style.watercolor != nil, style.dryTime > 0 {
            wash = Wash(layerID: target.id, style: style, until: style.clock + style.dryTime)
        } else {
            wash = nil
            strokeTiles = []
        }
        return (target.id, deltas)
    }

    /// Abandonne le trait en cours : la toile revient exactement à son état d'avant.
    public func cancelStroke() {
        guard stroking, let target = strokeLayer else { return }
        stroking = false
        strokeLayer = nil
        strokeBuffer = nil
        strokeStyle = nil
        strokeDabs = []
        penTiles = []
        wash = nil
        if gpuStroke {
            pending = []
            pendingSmudge = []
            predicted = []
            waitForGPU()
            activeDirty.formUnion(strokeTiles.union(predictionTiles))
            strokeTiles = []
            predictionTiles = []
        } else {
            for delta in target.endOperation() {
                target.restore(delta.before, at: delta.coord)
                cpuEdited([delta.coord])
            }
        }
    }

    // MARK: - Image

    /// À appeler une fois par image : met les caches à jour, peint les dabs en attente, régénère les mipmaps.
    public func encodeFrame(into commands: any MTLCommandBuffer) {
        if needsRefresh, !stroking { refresh(into: commands) }
        if let active, !activeDirty.isEmpty, let layer = stack.item(activeID)?.layer {
            settleActiveUpload()
            // Hors trait GPU (remplissage, dégradé, annuler, trait du processeur…) : tuiles copiées par le GPU depuis son
            // cache, une tuile d'une couleur en un pixel, dans cette image ; sinon envoyées depuis le processeur.
            // Trait du processeur (clonage, effet, déformer, sélection) aussi : écrire la texture depuis le processeur coûte
            // au GPU environ 15 ms à l'image suivante.
            if !stroking || cpuStroke, active.isFullResolution, let gpu = gpuCompositor,
               gpu.encodeLayerUpload(layer, tiles: Array(activeDirty), into: active.texture, commands: commands) {
                active.markChanged(activeDirty)
                activeUploadCommands = commands
            } else {
                active.upload(layer, tiles: activeDirty)
            }
            if composesAbove { finalDirty.formUnion(activeDirty) }
            activeDirty.removeAll()
            // Hors trait GPU, tout changement du calque actif passe par ces tuiles : la texture le suit de nouveau.
            if !(stroking && !cpuStroke), activeUpload?.layer == ObjectIdentifier(layer) {
                activeUpload = (ObjectIdentifier(layer), layer.contentVersion)
            }
        }
        if !compositeDirty.isEmpty {
            // Un autre calque a changé : les copies aplaties du programme sont à revoir.
            program = nil
            if usesFastPath, composesAbove {
                // Chemin composé : dessous refait à la demande, image finale de ces tuiles dès cette image.
                belowStale.formUnion(compositeDirty)
                finalDirty.formUnion(compositeDirty)
            } else {
                recomposite(compositeDirty)
            }
            compositeDirty.removeAll()
        }
        // Beaucoup de tuiles hors d'un trait (annuler un remplissage…) : au fil des images plutôt qu'une longue image.
        if !stroking, finalDirty.count > Self.urgentLimit {
            finalPending.formUnion(finalDirty)
            finalDirty.removeAll()
        }
        // Anticipation : effacée avant les nouveaux dabs réels, puis reposée plus loin (une image d'avance sur la main).
        if stroking, usesFastPath, !predictionTiles.isEmpty || !predicted.isEmpty {
            revertPrediction(into: commands)
            flushPending(into: commands)
            drawPrediction(into: commands)
        } else {
            flushPending(into: commands)
        }
        if usesFastPath && composesAbove {
            // Tuiles peintes dans cette image (après le pinceau, même tampon de commandes), puis une part de l'attente.
            encodeComposition(into: commands)
            // Seule l'image finale est affichée.
            above?.finishUpdates(commands, mipmapper: mipmapper)
            if separateWhenReady, !stroking, belowStale.isEmpty, finalPending.isEmpty, finalDirty.isEmpty {
                // Dessous prêt : l'affichage montre de nouveau le calque actif à part (même image).
                separateWhenReady = false
                composesAbove = false
                below?.finishUpdates(commands, mipmapper: mipmapper)
                active?.finishUpdates(commands, mipmapper: mipmapper)
            }
        } else {
            below?.finishUpdates(commands, mipmapper: mipmapper)
            if usesFastPath {
                active?.finishUpdates(commands, mipmapper: mipmapper)
                above?.finishUpdates(commands, mipmapper: mipmapper)
            }
        }
        if selection != nil { selectionTexture?.finishUpdates(commands) }
        if hasFloating { floatingTexture?.finishUpdates(commands) }
        if hasOnion { onionTexture?.finishUpdates(commands) }
        lastCommands = commands
        rememberShown()
        // Toile au repos pour la première fois : textures du trait préparées, quelques tuiles par image, pour que le
        // premier trait ne paie pas leur mise en place.
        if !didWarmUp, !stroking, !needsRefresh, usesFastPath, finalPending.isEmpty, belowStale.isEmpty { startWarmUp() }
        if !stroking, !warmUpTiles.isEmpty { encodeWarmUp(into: commands) }
    }

    /// Crée le masque, l'original et la couleur du trait (8K : 256 Mo chacun, ceux que le premier trait de pinceau à
    /// médium aurait créés) et prévoit de les toucher une fois sur le GPU, par des copies
    /// de zéros réparties sur les images suivantes (`encodeWarmUp`). Sans cela, la première image du premier trait payait
    /// leur mise en place (≈ 0,3 s sur la CI). Une fois par toile ; libérées par `releaseMemory`, elles sont recréées au
    /// trait suivant comme avant. Un trait commencé avant la fin arrête la préparation (il touche lui-même le reste).
    private func startWarmUp() {
        didWarmUp = true
        let side = TileSize.side
        // Un trait GPU a déjà eu lieu (textures créées, peut-être un lavis gardé) : rien à préparer, rien à effacer.
        guard strokeMaskTexture == nil, wash == nil, let brush, let active, active.isFullResolution,
              let device = queue?.device else { return }
        let width = active.texture.width, height = active.texture.height
        guard width % side == 0, height % side == 0 else { return }
        // Masque et original (tout trait à masque les crée) et couleur par texel (aquarelle, huile, acrylique, dynamique
        // de couleur). Les copies de l'anticipation restent créées au besoin.
        strokeMaskTexture = brush.makeStrokeTexture(width: width, height: height)
        strokeOriginalTexture = brush.makeStrokeTexture(width: width, height: height)
        if strokeColorTexture == nil { strokeColorTexture = brush.makeStrokeTexture(width: width, height: height) }
        let textures = [strokeMaskTexture, strokeOriginalTexture, strokeColorTexture].compactMap { $0 }
        // Zéros partagés, mis à zéro par Metal à la création.
        guard let zeros = device.makeBuffer(length: side * side * 8, options: .storageModeShared) else { return }
        warmUpZeros = zeros
        var tiles: [(texture: any MTLTexture, coord: TileCoord)] = []
        for texture in textures {
            for ty in 0..<(height / side) {
                for tx in 0..<(width / side) { tiles.append((texture, TileCoord(x: tx, y: ty))) }
            }
        }
        // Pris par la fin : le masque et l'original d'abord.
        warmUpTiles = tiles.reversed()
    }

    /// Copie ces tuiles du niveau 0 de `texture` (RGBA16F) dans un tampon partagé, l'une après l'autre, encodé dans
    /// `commands` : à lire une fois le tampon fini (`tiles(in:count:)`). Lire une texture depuis le processeur la
    /// détuile pixel par pixel (8K, 9 tuiles : ≈ 20 ms sur la CI) ; le GPU copie en ligne. Nil si une tuile dépasse.
    private static func encodeReadBack(_ coords: [TileCoord], from texture: any MTLTexture,
                                       into commands: any MTLCommandBuffer) -> (any MTLBuffer)? {
        let side = TileSize.side
        let bytes = side * side * 8
        guard !coords.isEmpty, texture.pixelFormat == .rgba16Float,
              coords.allSatisfy({ $0.x >= 0 && $0.y >= 0 && ($0.x + 1) * side <= texture.width && ($0.y + 1) * side <= texture.height }),
              let buffer = texture.device.makeBuffer(length: bytes * coords.count, options: .storageModeShared),
              let blit = commands.makeBlitCommandEncoder() else { return nil }
        for (i, coord) in coords.enumerated() {
            blit.copy(from: texture, sourceSlice: 0, sourceLevel: 0, sourceOrigin: MTLOrigin(x: coord.x * side, y: coord.y * side, z: 0),
                      sourceSize: MTLSize(width: side, height: side, depth: 1), to: buffer, destinationOffset: i * bytes,
                      destinationBytesPerRow: side * 8, destinationBytesPerImage: bytes)
        }
        blit.endEncoding()
        return buffer
    }

    /// Tuiles copiées par `encodeReadBack`, une par tableau d'octets.
    private static func tiles(in buffer: any MTLBuffer, count: Int) -> [[UInt8]] {
        let bytes = TileSize.side * TileSize.side * 8
        let base = UnsafeRawPointer(buffer.contents())
        return (0..<count).map { i in Array(UnsafeRawBufferPointer(start: base + i * bytes, count: bytes)) }
    }

    /// Touche les tuiles suivantes des textures du trait (copie de zéros), dans le tampon de cette image.
    private func encodeWarmUp(into commands: any MTLCommandBuffer) {
        let side = TileSize.side
        guard let zeros = warmUpZeros, let blit = commands.makeBlitCommandEncoder() else {
            warmUpTiles = []
            return
        }
        for _ in 0..<min(Self.warmUpPerFrame, warmUpTiles.count) {
            let (texture, coord) = warmUpTiles.removeLast()
            blit.copy(from: zeros, sourceOffset: 0, sourceBytesPerRow: side * 8, sourceBytesPerImage: side * side * 8,
                      sourceSize: MTLSize(width: side, height: side, depth: 1), to: texture, destinationSlice: 0,
                      destinationLevel: 0, destinationOrigin: MTLOrigin(x: coord.x * side, y: coord.y * side, z: 0))
        }
        blit.endEncoding()
        warmUpInFlight = true
        if warmUpTiles.isEmpty { warmUpZeros = nil }
    }

    /// Tuiles composées d'un coup hors d'un trait ; au-delà, au fil des images.
    static let urgentLimit = 64
    /// Tuiles en attente composées par image : au repos, pendant un trait.
    static let pendingPerFrame = 24
    static let pendingWhileStroking = 4
    /// Temps CPU (secondes) laissé par image à l'attente : au repos, pendant un trait.
    static let pendingBudget = 0.006
    static let pendingBudgetWhileStroking = 0.002

    /// Chemin composé : tuiles urgentes, puis quelques tuiles en attente (bornées en nombre et en temps), puis, au repos,
    /// une part du cache *dessous* à refaire.
    private func encodeComposition(into commands: any MTLCommandBuffer) {
        let started = CFAbsoluteTimeGetCurrent()
        if !finalDirty.isEmpty {
            let urgent = Array(finalDirty)
            finalDirty.removeAll(keepingCapacity: true)
            finalPending.subtract(urgent)
            encodeFinal(urgent, into: commands)
        }
        let limit = stroking ? Self.pendingWhileStroking : Self.pendingPerFrame
        let budget = stroking ? Self.pendingBudgetWhileStroking : Self.pendingBudget
        var done = 0
        // Par 2 tuiles : une tuile dont les 30 calques sont à décoder (cache froid) dépasse vite le budget.
        while !finalPending.isEmpty, done < limit, CFAbsoluteTimeGetCurrent() - started < budget {
            let chunk = Self.firstTiles(of: finalPending, count: min(2, limit - done))
            finalPending.subtract(chunk)
            encodeFinal(chunk, into: commands)
            done += chunk.count
        }
        guard !stroking, finalPending.isEmpty else { return }
        done = 0
        while !belowStale.isEmpty, done < limit, CFAbsoluteTimeGetCurrent() - started < budget {
            let chunk = Self.firstTiles(of: belowStale, count: min(2, limit - done))
            rebuildBelow(chunk, into: commands)
            done += chunk.count
        }
    }

    /// Les `count` premières tuiles dans l'ordre de la toile (ligne par ligne).
    private static func firstTiles(of tiles: Set<TileCoord>, count: Int) -> [TileCoord] {
        Array(tiles.sorted { ($0.y, $0.x) < ($1.y, $1.x) }.prefix(count))
    }

    /// Refait le cache *dessous* sous ces tuiles (chemin composé), dans le tampon de commandes de l'image : ces tuiles
    /// n'étaient lues par aucun travail en cours (ni l'affichage, ni la composition, qui attend qu'elles soient refaites).
    private func rebuildBelow(_ tiles: [TileCoord], into commands: any MTLCommandBuffer) {
        belowStale.subtract(tiles)
        guard !tiles.isEmpty, let below, let index = rootIndexOfActive else { return }
        let lower = Array(stack.children(of: nil)[0..<index])
        let paperColor = paper
        let paperPixel = paperColor.map { SIMD4<Float>($0.x, $0.y, $0.z, 1) } ?? .zero
        if let gpu = gpuCompositor, GPUCompositor.supports(lower) {
            gpu.encodeComposite(lower, base: paperPixel, space: blendSpace, tiles: tiles, into: below.texture, commands: commands)
            below.markChanged(tiles)
            return
        }
        // Groupes, masques ou écrêtage dessous : composition CPU (la référence), en parallèle, envoyée au GPU.
        let source = stack
        let space = blendSpace
        var pixels = [[SIMD4<Float>]](repeating: [], count: tiles.count)
        pixels.withUnsafeMutableBufferPointer { out in
            DispatchQueue.concurrentPerform(iterations: tiles.count) { i in
                out[i] = LayerCompositor.compositeTile(tiles[i], stack: source, rootRange: 0..<index, paper: paperColor, space: space)
            }
        }
        for (coord, tile) in zip(tiles, pixels) { below.upload(coord, pixels: tile) }
    }

    /// Fin d'image : ce que tiennent les textures, et la pile vers laquelle tend l'image quand rien n'est en cours.
    private func rememberShown() {
        noteShownMode()
        // Pendant un trait GPU ou un aperçu de filtre, la texture du calque actif diffère du calque CPU.
        guard !stroking, filterOriginal == nil, !needsRefresh, activeDirty.isEmpty, compositeDirty.isEmpty else { return }
        shownSignature = currentSignature()
    }

    /// Ce que tiennent les textures maintenant.
    private func noteShownMode() {
        if !usesFastPath {
            shown = below?.isFullResolution == true ? .cpu : .nothing
        } else if composesAbove {
            shown = .composed
        } else if let item = stack.item(activeID) {
            shown = .separate(withAbove: !aboveIsEmpty, mode: item.blendMode, opacity: item.isVisible ? item.opacity : 0)
        } else {
            shown = .nothing
        }
    }

    /// Mipmaps partielles (tuiles modifiées seulement).
    private lazy var mipmapper: MipmapUpdater? = queue.flatMap { MipmapUpdater(device: $0.device) }

    /// Encode l'image finale (chemin GPU composé) sous ces tuiles.
    private func encodeFinal(_ tiles: [TileCoord], into commands: any MTLCommandBuffer) {
        guard let gpu = gpuCompositor, let below, let active, let above, let index = rootIndexOfActive,
              let item = stack.item(activeID) else { return }
        // Cache *dessous* pas encore refait sous ces tuiles (calque changé) : refait d'abord, dans le même tampon.
        if !belowStale.isEmpty {
            let stale = tiles.filter { belowStale.contains($0) }
            if !stale.isEmpty { rebuildBelow(stale, into: commands) }
        }
        if usesProgram {
            if program == nil { program = programBuilder.build(stack: stack, activeID: activeID, space: blendSpace) }
            guard let program else { return }
            gpu.runProgram(program, below: below.texture, active: active.texture, space: blendSpace, tiles: tiles,
                           into: above.texture, commands: commands)
            above.markChanged(tiles)
            return
        }
        let upper = Array(stack.children(of: nil).dropFirst(index + 1))
        gpu.composeFinal(below: below.texture, active: active.texture, activeMode: item.blendMode,
                         activeOpacity: item.isVisible ? item.opacity : 0, upper: upper, space: blendSpace, tiles: tiles,
                         into: above.texture, commands: commands)
        above.markChanged(tiles)
    }

    /// Toute l'image finale en attente, par paquets de 48 (mémoire bornée), en attendant chaque paquet.
    private func composeFinalNow() {
        guard let queue else { return }
        settleActiveUpload()
        waitForGPU()
        let tiles = Self.firstTiles(of: finalPending.union(finalDirty), count: Int.max)
        finalPending.removeAll()
        finalDirty.removeAll()
        var start = 0
        while start < tiles.count {
            let slice = Array(tiles[start..<min(tiles.count, start + GPUCompositor.batch)])
            if let commands = queue.makeCommandBuffer() {
                encodeFinal(slice, into: commands)
                commands.commit()
                commands.waitUntilCompleted()
            }
            start += GPUCompositor.batch
        }
    }

    /// Textures et uniformes de composition pour le renderer.
    public func panoramaLayers() -> PanoramaLayers? {
        guard let below else { return nil }
        var layers: PanoramaLayers
        if usesFastPath, composesAbove, let above {
            layers = PanoramaLayers(below: above.texture)
        } else if usesFastPath {
            layers = PanoramaLayers(below: below.texture, active: active?.texture, above: aboveIsEmpty ? nil : above?.texture)
        } else {
            layers = PanoramaLayers(below: below.texture)
        }
        if selection != nil { layers.selection = selectionTexture?.texture }
        if hasFloating { layers.floating = floatingTexture?.texture }
        if hasOnion { layers.onion = onionTexture?.texture }
        return layers
    }

    public func configure(_ uniforms: inout ViewUniforms) {
        // Fond caché : alpha nul, le shader montre un damier sous les calques.
        uniforms.paper = paper.map { [$0.x, $0.y, $0.z, 1] } ?? .zero
        uniforms.tParams.w = hasOnion ? 1 : 0
        guard usesFastPath, !composesAbove, let item = stack.item(activeID) else {
            uniforms.setLayers(activeOpacity: 0, mode: .normal, aboveEnabled: false, space: blendSpace)
            return
        }
        uniforms.setLayers(activeOpacity: item.isVisible ? item.opacity : 0, mode: item.blendMode,
                           aboveEnabled: !aboveIsEmpty, space: blendSpace)
    }

    // MARK: - Caches

    /// Indice, parmi les éléments racine, du calque actif ou du groupe racine qui le contient.
    private var rootIndexOfActive: Int? {
        var id = activeID
        while let parent = stack.item(id)?.parent { id = parent }
        return stack.children(of: nil).firstIndex { $0.id == id }
    }

    /// Chemin GPU possible ? Met aussi `composesAbove` à jour (calques au-dessus composés sur le GPU dans l'image finale).
    private func fastPathPossible() -> Bool {
        composesAbove = false
        usesProgram = false
        program = nil
        guard brush != nil, !paintingMask, let item = stack.item(activeID), let layer = item.layer,
              layer.format == .rgba16Float, let index = rootIndexOfActive else { return false }
        if item.parent == nil, !item.isClipped, item.mask == nil {
            let aboveItems = stack.children(of: nil).dropFirst(index + 1)
            if aboveItems.first?.isClipped != true {
                let visible = aboveItems.filter(\.isVisible)
                let allNormal = visible.allSatisfy { $0.blendMode == .normal }
                // Rien au-dessus, ou du Normal et un aperçu du calque seul demandé : le shader compose les trois textures.
                if visible.isEmpty || (allNormal && separateRequested) { return true }
                // Calques simples au-dessus (ni groupe, ni masque, ni écrêtage) : image finale composée sur le GPU, et
                // changer de calque ne recompose rien.
                if gpuCompositor != nil, below?.isFullResolution == true, above != nil, GPUCompositor.supports(visible) {
                    composesAbove = true
                    return true
                }
                if allNormal { return true }
            }
        }
        // Cas général (calque actif dans un groupe, masqué ou écrêté ; groupes, masques, écrêtage au-dessus) :
        // programme de composition exécuté sur le GPU.
        guard let gpu = gpuCompositor, gpu.supportsPrograms, below?.isFullResolution == true, above != nil else { return false }
        composesAbove = true
        usesProgram = true
        return true
    }

    private var allTiles: [TileCoord] {
        let (across, down) = TileCoord.gridSize(at: 0, baseWidth: stack.width)
        return (0..<down).flatMap { ty in (0..<across).map { TileCoord(x: $0, y: ty) } }
    }

    /// `frame` : tampon de l'image en cours d'encodage (même file que les images précédentes) ; le travail GPU du
    /// rafraîchissement y est encodé quand l'image montrée est gardée, sans rien attendre. Sinon (premier affichage,
    /// appel hors d'une image), il passe par un tampon à part, attendu.
    private func refresh(into frame: (any MTLCommandBuffer)? = nil) {
        needsRefresh = false
        // Tuiles où l'image finale change depuis la dernière image montrée (nil : toutes).
        let changed = shownSignature.flatMap { Self.changedTiles(from: $0, to: currentSignature()) }
        // En attente, et tuiles du calque actif pas encore renvoyées (trait abandonné…) : l'image gardée peut en différer.
        let dirtyActive = activeDirty
        let carried = finalPending.union(finalDirty).union(dirtyActive)
        activeDirty.removeAll()
        compositeDirty.removeAll()
        finalDirty.removeAll()
        finalPending.removeAll()
        belowStale.removeAll()
        separateWhenReady = false
        let requested = separateRequested
        usesFastPath = fastPathPossible()
        separateRequested = false
        // L'image montrée reste à l'écran (ramenée dans *dessus*) pendant que ce qui a changé se refait ; inutile quand
        // l'affichage séparé est demandé (aperçu du calque seul).
        let kept = usesFastPath && (composesAbove || !requested) && canKeepShownImage
        // Image gardée dans une image en cours : tout dans son tampon. Sinon : tampon à part, après la fin des images
        // précédentes (elles lisent encore ces textures), attendu avant de composer.
        let inFrame = kept && frame != nil
        var exactKeep = true
        if !inFrame { settleActiveUpload(); waitForGPU() }
        let own = inFrame ? nil : queue?.makeCommandBuffer()
        if kept, let commands = own ?? frame { keepShownImage(into: commands) }
        if usesFastPath, let layer = stack.item(activeID)?.layer {
            // Même calque, même contenu, texture intacte depuis son dernier envoi : rien à renvoyer.
            let mark = (layer: ObjectIdentifier(layer), version: layer.contentVersion)
            if activeUpload?.layer != mark.layer || activeUpload?.version != mark.version {
                // Recopié par le processeur (repli) pendant que l'image gardée lit encore la texture : image à refaire.
                if !uploadActive(layer, into: own ?? frame) { exactKeep = false }
                activeUpload = mark
                if inFrame { activeUploadCommands = frame }
            } else if !dirtyActive.isEmpty {
                // Même calque, même contenu : seules les tuiles en attente sont renvoyées.
                settleActiveUpload()
                active?.upload(layer, tiles: dirtyActive)
            }
            let index = rootIndexOfActive!
            aboveIsEmpty = !stack.children(of: nil).dropFirst(index + 1).contains { $0.isVisible }
        }
        if let own {
            own.commit()
            own.waitUntilCompleted()
        }
        // Rien au-dessus : image gardée jusqu'à ce que le dessous soit refait, puis affichage séparé.
        if usesFastPath, !composesAbove, aboveIsEmpty, kept, gpuCompositor != nil {
            composesAbove = true
            separateWhenReady = true
        }
        if usesFastPath, composesAbove {
            belowStale = Set(allTiles)
            // Image gardée : ce qui était en attente et les tuiles touchées par le changement (aucune pour un autre calque
            // choisi ou un calque vide ajouté), au fil des images. Rien à garder (premier affichage) : composée d'un coup.
            finalPending = kept && exactKeep ? (changed.map { carried.union($0) } ?? Set(allTiles)) : Set(allTiles)
            if !kept { composeFinalNow() }
        } else {
            recomposite(Set(allTiles))
        }
        noteShownMode()
    }

    /// Tout le calque actif dans sa texture, sur le GPU (`GPUCompositor.encodeLayerUpload` : copies depuis le cache de
    /// tuiles, tuiles vides ou d'une couleur remplies), encodé dans `commands`. Sans GPU ni pleine résolution : recopie
    /// par le processeur.
    /// Vrai si l'envoi est passé par le GPU.
    @discardableResult
    private func uploadActive(_ layer: TiledLayer, into commands: (any MTLCommandBuffer)?) -> Bool {
        guard let active else { return true }
        if active.isFullResolution, let gpu = gpuCompositor, let commands,
           gpu.encodeLayerUpload(layer, into: active.texture, commands: commands) {
            active.markChanged()
            return true
        }
        settleActiveUpload()
        active.uploadAll(layer)
        return false
    }

    /// Attend les copies GPU du calque actif encodées dans une image (`activeUploadCommands`), avant une écriture par le
    /// processeur ou par une autre file. Elles sont presque toujours finies (une image plus tôt) : aucune attente réelle.
    private func settleActiveUpload() {
        // Pas encore validé (même image) : le travail encodé ensuite dans ce tampon passe après, dans l'ordre.
        guard let commands = activeUploadCommands, commands.status != .notEnqueued else { return }
        commands.waitUntilCompleted()
        activeUploadCommands = nil
    }

    /// Vrai si l'image affichée peut rester à l'écran (`keepShownImage`) pendant que les caches se refont ; faux si
    /// l'écran ne montrait rien de réutilisable (premier affichage, autre pile, toile réduite).
    private var canKeepShownImage: Bool {
        guard let below, active != nil, above != nil, below.isFullResolution, gpuCompositor != nil, queue != nil else { return false }
        if case .nothing = shown { return false }
        return true
    }

    /// Met l'image affichée dans *dessus*, encodé dans `commands` avant l'envoi du calque actif (lu avant d'être remplacé).
    private func keepShownImage(into commands: any MTLCommandBuffer) {
        guard let below, let active, let above, let gpu = gpuCompositor else { return }
        switch shown {
        case .nothing, .composed:
            return
        case .cpu:
            // *dessous* tient toute l'image : copiée telle quelle.
            guard let blit = commands.makeBlitCommandEncoder() else { return }
            let origin = MTLOrigin(x: 0, y: 0, z: 0)
            blit.copy(from: below.texture, sourceSlice: 0, sourceLevel: 0, sourceOrigin: origin,
                      sourceSize: MTLSize(width: below.texture.width, height: below.texture.height, depth: 1),
                      to: above.texture, destinationSlice: 0, destinationLevel: 0, destinationOrigin: origin)
            blit.endEncoding()
        case .separate(let withAbove, let mode, let opacity):
            // Ce que faisait le shader d'affichage, écrit dans *dessus* (avant que les textures ne changent de sens).
            gpu.flattenSeparate(below: below.texture, active: active.texture, above: above.texture, activeMode: mode,
                                activeOpacity: opacity, withAbove: withAbove, space: blendSpace, commands: commands)
        }
        above.markChanged()
        shown = .composed
    }

    /// Ce qui fait l'image finale : éléments (contenu, propriétés, ordre), fond, espace de mélange. Le choix du calque
    /// actif n'en fait pas partie : en changer garde l'image.
    private struct Signature: Equatable {
        struct Item: Equatable {
            let id: UUID
            let layer: ObjectIdentifier?
            let version: Int
            let mask: ObjectIdentifier?
            let maskVersion: Int
            let parent: UUID?
            let visible: Bool
            let opacity: Float
            let mode: PRCore.BlendMode
            let clipped: Bool
            let isGroup: Bool
            /// Version de chaque tuile du calque et du masque (tuiles réécrites depuis l'image montrée).
            let tiles: [TileCoord: Int]
            let maskTiles: [TileCoord: Int]
        }
        let items: [Item]
        let paper: SIMD3<Float>?
        let space: BlendSpace
    }

    private func currentSignature() -> Signature {
        let items = stack.items.map { item in
            Signature.Item(id: item.id, layer: item.layer.map { ObjectIdentifier($0) }, version: item.layer?.contentVersion ?? 0,
                           mask: item.mask.map { ObjectIdentifier($0) }, maskVersion: item.mask?.contentVersion ?? 0,
                           parent: item.parent, visible: item.isVisible, opacity: item.opacity, mode: item.blendMode,
                           clipped: item.isClipped, isGroup: item.isGroup, tiles: item.layer?.tileVersions ?? [:],
                           maskTiles: item.mask?.tileVersions ?? [:])
        }
        return Signature(items: items, paper: paper, space: blendSpace)
    }

    /// Tuiles où l'image finale peut différer entre deux piles : là où un calque ajouté, retiré, déplacé, montré, caché
    /// ou réglé a du contenu, et les tuiles réécrites depuis. nil : toute l'image (fond, espace de mélange, groupe touché,
    /// structure changée en présence de groupes ou d'écrêtage, dont les effets débordent du contenu d'un seul calque).
    private static func changedTiles(from old: Signature, to new: Signature) -> Set<TileCoord>? {
        guard old.paper == new.paper, old.space == new.space else { return nil }
        if old.items == new.items { return [] }
        let before = Dictionary(old.items.map { ($0.id, $0) }, uniquingKeysWith: { a, _ in a })
        let after = Dictionary(new.items.map { ($0.id, $0) }, uniquingKeysWith: { a, _ in a })
        let commonBefore = old.items.filter { after[$0.id] != nil }.map(\.id)
        let commonAfter = new.items.filter { before[$0.id] != nil }.map(\.id)
        var structural = commonBefore != commonAfter || commonBefore.count != old.items.count || commonAfter.count != new.items.count
        for item in new.items {
            guard let previous = before[item.id] else { continue }
            if previous.parent != item.parent || previous.clipped != item.clipped || previous.visible != item.visible {
                structural = true
            }
        }
        if structural, old.items.contains(where: { $0.isGroup || $0.clipped }) || new.items.contains(where: { $0.isGroup || $0.clipped }) {
            return nil
        }
        var tiles = Set<TileCoord>()
        // Retirés, puis déplacés (place changée parmi les éléments communs : tout couple dont l'ordre a changé en compte un).
        for item in old.items where after[item.id] == nil { tiles.formUnion(item.tiles.keys) }
        for (i, id) in commonAfter.enumerated() where commonBefore[i] != id {
            if let item = after[id] { tiles.formUnion(item.tiles.keys) }
        }
        for item in new.items {
            guard let previous = before[item.id] else {
                tiles.formUnion(item.tiles.keys)
                continue
            }
            guard previous != item else { continue }
            if item.isGroup || previous.isGroup { return nil }
            if previous.layer != item.layer || previous.visible != item.visible || previous.opacity != item.opacity
                || previous.mode != item.mode || previous.clipped != item.clipped || previous.mask != item.mask {
                tiles.formUnion(item.tiles.keys)
                tiles.formUnion(previous.tiles.keys)
                continue
            }
            // Même calque, même masque : seules leurs tuiles réécrites.
            for (coord, version) in item.tiles where previous.tiles[coord] != version { tiles.insert(coord) }
            for coord in previous.tiles.keys where item.tiles[coord] == nil { tiles.insert(coord) }
            for (coord, version) in item.maskTiles where previous.maskTiles[coord] != version { tiles.insert(coord) }
            for coord in previous.maskTiles.keys where item.maskTiles[coord] == nil { tiles.insert(coord) }
        }
        return tiles
    }

    /// Compositeur GPU des caches (créé à la première recomposition) ; nil sans GPU.
    private lazy var gpuCompositor: GPUCompositor? = {
        guard let queue else { return nil }
        return GPUCompositor(device: queue.device, queue: queue)
    }()

    /// Recomposition sur le GPU quand la pile s'y prête (calques simples, caches pleine résolution). Faux sinon : CPU.
    private func recompositeOnGPU(_ tiles: Set<TileCoord>) -> Bool {
        guard let below, below.isFullResolution, let gpu = gpuCompositor else { return false }
        let roots = stack.children(of: nil)
        let paperPixel = paper.map { SIMD4<Float>($0.x, $0.y, $0.z, 1) } ?? .zero
        let list = Array(tiles)
        if usesFastPath {
            guard let index = rootIndexOfActive, let above else { return false }
            let lower = Array(roots[0..<index])
            let upper = Array(roots[(index + 1)...])
            // Chemin composé : le dessus n'est pas mis en cache, il entre dans l'image finale.
            let withAbove = !aboveIsEmpty && !composesAbove
            guard GPUCompositor.supports(lower), !withAbove || GPUCompositor.supports(upper) else { return false }
            waitForGPU()
            gpu.composite(lower, base: paperPixel, space: blendSpace, tiles: list, into: below.texture)
            below.markChanged(list)
            if withAbove {
                gpu.composite(upper, base: .zero, space: blendSpace, tiles: list, into: above.texture)
                above.markChanged(list)
            }
            return true
        }
        guard GPUCompositor.supports(roots) else { return false }
        waitForGPU()
        gpu.composite(roots, base: paperPixel, space: blendSpace, tiles: list, into: below.texture)
        below.markChanged(list)
        return true
    }

    /// Recompose les tuiles données : calcul en parallèle sur tous les cœurs (lecture seule des calques),
    /// par paquets pour borner la mémoire, puis envoi au GPU sur le fil courant.
    private func recomposite(_ tiles: Set<TileCoord>) {
        if recompositeOnGPU(tiles) { return }
        let occupied = LayerCompositor.occupiedTiles(stack)
        let paperPixel = paper.map { SIMD4<Float>($0.x, $0.y, $0.z, 1) } ?? .zero
        let roots = stack.children(of: nil)
        let source = stack
        let paperColor = paper
        let space = blendSpace
        let fast = usesFastPath
        let index = rootIndexOfActive
        let withAbove = !aboveIsEmpty && !composesAbove
        var empty: [TileCoord] = []
        var painted: [TileCoord] = []
        for coord in tiles {
            if occupied.contains(coord) { painted.append(coord) } else { empty.append(coord) }
        }
        for coord in empty {
            // Rien de peint ici : papier dessous, rien dessus.
            below?.fill(coord, with: paperPixel)
            if fast, !composesAbove { above?.fill(coord, with: .zero) }
        }
        let chunk = 48
        var start = 0
        while start < painted.count {
            let slice = Array(painted[start..<min(painted.count, start + chunk)])
            var belowPixels = [[SIMD4<Float>]](repeating: [], count: slice.count)
            var abovePixels = [[SIMD4<Float>]](repeating: [], count: slice.count)
            belowPixels.withUnsafeMutableBufferPointer { belowOut in
                abovePixels.withUnsafeMutableBufferPointer { aboveOut in
                    DispatchQueue.concurrentPerform(iterations: slice.count) { i in
                        let coord = slice[i]
                        if fast, let index {
                            belowOut[i] = LayerCompositor.compositeTile(coord, stack: source, rootRange: 0..<index, paper: paperColor, space: space)
                            if withAbove {
                                aboveOut[i] = LayerCompositor.compositeTile(coord, stack: source, rootRange: (index + 1)..<roots.count,
                                                                            paper: nil, space: space)
                            }
                        } else {
                            belowOut[i] = LayerCompositor.compositeTile(coord, stack: source, paper: paperColor, space: space)
                        }
                    }
                }
            }
            for (i, coord) in slice.enumerated() {
                below?.upload(coord, pixels: belowPixels[i])
                if fast, withAbove { above?.upload(coord, pixels: abovePixels[i]) }
            }
            start += chunk
        }
    }

    private func flushPending(into commands: any MTLCommandBuffer) {
        flushBrush(into: commands)
        flushSmudge(into: commands)
    }

    private func flushBrush(into commands: any MTLCommandBuffer) {
        guard let brush, let active, !pending.isEmpty else { return }
        let lock = stack.item(activeID)?.alphaLock == true
        let touched: Set<TileCoord>
        if let style = strokeStyle, let mask = strokeMaskTexture, let original = strokeOriginalTexture {
            touched = brush.encodeStroke(pending, style: style, space: blendSpace, alphaLock: lock, layer: active.texture,
                                         original: original, mask: mask, color: strokeColorTexture, wet: wetTexture,
                                         known: strokeTiles, commandBuffer: commands)
        } else {
            touched = brush.encode(pending, space: blendSpace, alphaLock: lock, into: active.texture, commandBuffer: commands)
        }
        strokeTiles.formUnion(touched)
        penTiles.formUnion(touched)
        pending = []
        activeTextureChanged(touched)
    }

    private func waitForGPU() {
        guard let commands = lastCommands else { return }
        if commands.status != .notEnqueued { commands.waitUntilCompleted() }
    }
}
