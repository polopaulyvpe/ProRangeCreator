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
/// **Chemin GPU composé** (`composesAbove`) : des calques simples au-dessus en mode non Normal (Différence, Ajout…).
/// La texture *dessus* reçoit alors l'image finale, recomposée sur le GPU à chaque image sous les seules tuiles touchées
/// (`GPUCompositor.composeFinal`), et c'est elle que l'affichage montre.
///
/// **Chemin GPU général** (`usesProgram`) : calque actif dans un groupe, masqué ou écrêté, ou groupes, masques, écrêtage
/// au-dessus. Un `CompositionProgram` refait la composition CPU sur le GPU sous les tuiles touchées : ce qui ne dépend pas
/// du calque actif est aplati une fois sur le CPU (copies gardées tant que leur contenu ne change pas).
///
/// **Chemin CPU** sinon (peinture du masque, sélection, toile > 8K) :
/// le pinceau peint le calque CPU et les tuiles touchées sont recomposées entièrement sur le CPU dans la texture *dessous*.
///
/// Les outils qui lisent les pixels (doigt, clonage, liquéfier, effet : `forceCPU`) modifient le calque CPU ; sur le chemin
/// GPU, les tuiles touchées sont renvoyées à la texture du calque actif à chaque image (pas de changement de chemin).
public final class StackCanvas {
    public private(set) var stack: LayerStack
    public var activeID: UUID {
        didSet { setNeedsRefresh() }
    }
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
    /// Sélection active : la peinture et les outils y sont limités (chemin CPU), et l'affichage assombrit le reste.
    public var selection: SelectionMask? {
        didSet {
            setNeedsRefresh()
            selectionChanged()
        }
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
    /// Tuiles de l'image finale à recomposer (chemin GPU composé).
    private var finalDirty = Set<TileCoord>()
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
        guard let target = paintTarget else { return }
        stroking = true
        strokeLayer = target
        cpuStroke = !usesFastPath || forceCPU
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
    private var filterEngineStorage: FilterEngine?

    public var filterEngine: FilterEngine? {
        if filterEngineStorage == nil, let device = queue?.device { filterEngineStorage = try? FilterEngine(device: device) }
        return filterEngineStorage
    }

    /// Vrai si l'aperçu s'affiche en direct (chemin GPU : on écrit dans la texture du calque actif).
    public var filterPreviewIsLive: Bool { filterOriginal != nil && usesFastPath }

    /// Prépare l'aperçu d'un filtre sur le calque cible.
    public func beginFilter() {
        cancelStroke()
        if needsRefresh { refresh() }
        guard let engine = filterEngine, let target = paintTarget, target.format == .rgba16Float else { return }
        filterOriginal = try? engine.upload(target)
        filterResult = usesFastPath ? active?.texture : (try? engine.makeTexture(width: target.width, height: target.height))
    }

    /// Calcule le filtre ; en chemin GPU, le résultat s'affiche aussitôt.
    public func previewFilter(_ operation: FilterOperation) {
        guard let engine = filterEngine, let original = filterOriginal, let result = filterResult else { return }
        try? engine.run(operation, source: original, destination: result)
        if usesFastPath {
            active?.markChanged()
            if composesAbove { finalDirty.formUnion(allTiles) }
        }
    }

    /// Opacité, mode ou visibilité du calque actif changés (aperçu en direct) : sur le chemin GPU composé, l'image finale
    /// est à refaire ; sinon ce sont des uniformes du shader, rien à faire.
    public func activePropertiesChanged() {
        program = nil
        if usesFastPath, composesAbove { finalDirty.formUnion(allTiles) }
    }

    /// Termine : applique le dernier aperçu au calque (deltas enregistrés, limités à la sélection) ou l'abandonne.
    public func endFilter(apply: Bool) -> (layerID: UUID, deltas: [TileDelta])? {
        defer {
            filterOriginal = nil
            filterResult = nil
        }
        guard let engine = filterEngine, let result = filterResult, let target = paintTarget else { return nil }
        guard apply else {
            if usesFastPath, let layer = stack.item(activeID)?.layer { activeDirty.formUnion(layer.allTileCoords) }
            return nil
        }
        let deltas = engine.readBack(result, into: target, selection: selection)
        if usesFastPath {
            // Avec une sélection, la texture montre le filtre partout : on la recale sur le calque.
            if let layer = stack.item(activeID)?.layer { activeDirty.formUnion(layer.allTileCoords) }
        } else {
            compositeDirty.formUnion(deltas.map(\.coord))
        }
        return (target.id, deltas)
    }

    /// Résultat du dernier aperçu, relu dans un calque à part (pour peindre l'effet au pinceau).
    public func filterResultLayer() -> TiledLayer? {
        guard let engine = filterEngine, let result = filterResult, let target = paintTarget else { return nil }
        let copy = TiledLayer(name: "Effet", width: target.width, height: target.height, format: .rgba16Float)
        _ = engine.readBack(result, into: copy, selection: nil)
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
            return (target.id, target.endOperation())
        }

        if let commands = queue.makeCommandBuffer() {
            predicted = []
            revertPrediction(into: commands)
            flushPending(into: commands)
            commands.commit()
            lastCommands = commands
        }
        waitForGPU()
        target.beginOperation()
        target.replaceTiles(penTiles.map { (coord: $0, bytes: active.readTile($0)) })
        penTiles = []
        // Aquarelle : le lavis reste ouvert tant qu'il est mouillé (ses tuiles gardent masque, couleur et original).
        if let style, style.mode == .paint, style.watercolor != nil, style.dryTime > 0 {
            wash = Wash(layerID: target.id, style: style, until: style.clock + style.dryTime)
        } else {
            wash = nil
            strokeTiles = []
        }
        return (target.id, target.endOperation())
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
        if needsRefresh, !stroking { refresh() }
        if let active, !activeDirty.isEmpty, let layer = stack.item(activeID)?.layer {
            active.upload(layer, tiles: activeDirty)
            if composesAbove { finalDirty.formUnion(activeDirty) }
            activeDirty.removeAll()
        }
        if !compositeDirty.isEmpty {
            // Un autre calque a changé : les copies aplaties du programme sont à revoir.
            program = nil
            recomposite(compositeDirty)
            if usesFastPath, composesAbove { finalDirty.formUnion(compositeDirty) }
            compositeDirty.removeAll()
        }
        let composing = usesFastPath && composesAbove
        // Beaucoup de tuiles (rafraîchissement, filtre, opacité) : image finale par paquets, avant la peinture de l'image.
        if composing, finalDirty.count > 64 { composeFinalNow() }
        // Anticipation : effacée avant les nouveaux dabs réels, puis reposée plus loin (une image d'avance sur la main).
        if stroking, usesFastPath, !predictionTiles.isEmpty || !predicted.isEmpty {
            revertPrediction(into: commands)
            flushPending(into: commands)
            drawPrediction(into: commands)
        } else {
            flushPending(into: commands)
        }
        if composing {
            // Tuiles peintes dans cette image : recomposées après le pinceau, dans le même tampon de commandes.
            if !finalDirty.isEmpty {
                encodeFinal(Array(finalDirty), into: commands)
                finalDirty.removeAll(keepingCapacity: true)
            }
            // Seule l'image finale est affichée.
            above?.finishUpdates(commands, mipmapper: mipmapper)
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
    }

    /// Mipmaps partielles (tuiles modifiées seulement).
    private lazy var mipmapper: MipmapUpdater? = queue.flatMap { MipmapUpdater(device: $0.device) }

    /// Encode l'image finale (chemin GPU composé) sous ces tuiles.
    private func encodeFinal(_ tiles: [TileCoord], into commands: any MTLCommandBuffer) {
        guard let gpu = gpuCompositor, let below, let active, let above, let index = rootIndexOfActive,
              let item = stack.item(activeID) else { return }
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

    /// Toutes les tuiles de l'image finale en attente, par paquets de 48 (mémoire bornée), en attendant chaque paquet.
    private func composeFinalNow() {
        guard let queue else { return }
        waitForGPU()
        let tiles = Array(finalDirty)
        finalDirty.removeAll()
        var start = 0
        while start < tiles.count {
            let slice = Array(tiles[start..<min(tiles.count, start + 48)])
            if let commands = queue.makeCommandBuffer() {
                encodeFinal(slice, into: commands)
                commands.commit()
                commands.waitUntilCompleted()
            }
            start += 48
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

    /// Chemin GPU possible ? Met aussi `composesAbove` à jour (modes non Normal au-dessus, composés sur le GPU).
    private func fastPathPossible() -> Bool {
        composesAbove = false
        usesProgram = false
        program = nil
        guard brush != nil, selection == nil, !paintingMask, let item = stack.item(activeID), let layer = item.layer,
              layer.format == .rgba16Float, let index = rootIndexOfActive else { return false }
        if item.parent == nil, !item.isClipped, item.mask == nil {
            let aboveItems = stack.children(of: nil).dropFirst(index + 1)
            if aboveItems.first?.isClipped != true {
                let visible = aboveItems.filter(\.isVisible)
                if visible.allSatisfy({ $0.blendMode == .normal }) { return true }
                // Calques simples au-dessus (ni groupe, ni masque, ni écrêtage) : image finale composée sur le GPU.
                if gpuCompositor != nil, below?.isFullResolution == true, above != nil, GPUCompositor.supports(visible) {
                    composesAbove = true
                    return true
                }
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

    private func refresh() {
        needsRefresh = false
        activeDirty.removeAll()
        compositeDirty.removeAll()
        usesFastPath = fastPathPossible()
        if usesFastPath, let layer = stack.item(activeID)?.layer {
            active?.uploadAll(layer)
            let index = rootIndexOfActive!
            aboveIsEmpty = !stack.children(of: nil).dropFirst(index + 1).contains { $0.isVisible }
        }
        recomposite(Set(allTiles))
        finalDirty = usesFastPath && composesAbove ? Set(allTiles) : []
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
