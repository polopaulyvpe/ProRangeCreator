import Foundation
import Metal
import PRCore
import PRStorage

/// Composition des calques sur le GPU, pour les caches d'affichage (dessous et dessus du calque actif) et l'image finale.
/// Même mélange que le shader d'affichage (`compositeLayer`, copie exacte de `Compositing.composite`), appliqué tuile par
/// tuile : seules les tuiles peintes de chaque calque sont fondues.
///
/// **Une passe par tuile** (`composeStack`) : chaque fil part de sa couleur de départ et fond dans l'ordre les tuiles de
/// tous les calques présents (jusqu'à `passLayers` par passe), la couleur restant en registres. Une passe par calque
/// relisait et réécrivait la cible 30 fois pour 30 calques, avec une attente entre chaque passe.
///
/// **Cache de tuiles** : chaque tuile de calque envoyée au GPU est gardée (un tampon de 512 Ko, un pixel pour une tuile
/// d'une seule couleur) avec sa version, et réutilisée tant qu'elle ne change pas. Peindre sous de nombreux calques de fusion ne recopie donc plus rien
/// à chaque image. Au-delà du budget, les tuiles les plus anciennes sont libérées.
/// Groupes, masques et écrêtage : `runProgram` exécute un `CompositionProgram` (accumulateurs par niveau de groupe).
final class GPUCompositor {
    private let device: any MTLDevice
    private let queue: any MTLCommandQueue
    private let stackPipeline: any MTLComputePipelineState
    private let flattenPipeline: any MTLComputePipelineState
    private let fillPipeline: any MTLComputePipelineState
    private let library: any MTLLibrary

    /// Paramètres de `composeStack` et `flattenSeparate` (même disposition que la structure MSL : 48 octets).
    struct StackParams {
        var base: SIMD4<Float>
        var origin: SIMD2<Int32>
        var count: Int32
        var perceptual: Int32
        var tileSide: Int32
        /// 0 : la cible (passe suivante) ; 1 : `base` ; 2 : dessous ⊕ calque actif.
        var start: Int32
        var activeMode: Int32
        var activeOpacity: Float
    }

    /// Un calque d'une passe : mode, opacité ; `uniform` : tuile d'une seule couleur, tampon d'un pixel lu à l'indice 0.
    struct StackEntry {
        var mode: Int32
        var opacity: Float
        var uniform: Int32 = 0
        var pad: Int32 = 0
    }

    /// Couleur de départ d'une composition.
    private enum StackStart {
        case value(SIMD4<Float>)
        /// Dessous ⊕ calque actif (son mode, son opacité), comme le shader d'affichage.
        case under(below: any MTLTexture, active: any MTLTexture, mode: PRCore.BlendMode, opacity: Float)
    }

    /// Calques fondus par passe (un tampon lié par calque, indices 2 à 29).
    static let passLayers = 28

    private struct TileKey: Hashable {
        let layer: UUID
        let object: ObjectIdentifier
        let coord: TileCoord
    }

    private struct CachedTile {
        var buffer: any MTLBuffer
        var version: Int
        var lastUse: Int
        /// Tuile d'une seule couleur gardée en un pixel (8 octets) : seulement pour `composeStack`.
        var compact = false
    }

    private var cache: [TileKey: CachedTile] = [:]
    private var cachedBytes = 0
    /// Compteur de passes : les tuiles utilisées par la passe en cours ne sont jamais libérées.
    private var pass = 0
    /// Budget du cache de tuiles : un huitième de la mémoire de l'appareil, entre 256 Mo et 1 Go (1 Go, soit 2 000 tuiles
    /// RGBA16F, sur un iPad de 8 Go). Trop petit, 30 calques détaillés se relisaient et se recopiaient à chaque passe.
    static let cacheBudget: Int = {
        let physical = Int(clamping: ProcessInfo.processInfo.physicalMemory)
        return min(1 << 30, max(256 << 20, physical / 8))
    }()
    private static let tileBytes = TileSize.pixelCount * 8
    /// Tuiles recomposées par tampon de commandes quand il y en a beaucoup (mémoire bornée).
    static let batch = 48

    init?(device: any MTLDevice, queue: any MTLCommandQueue) {
        guard let library = try? device.makeLibrary(source: PanoramaShaders.source + Self.kernels + Self.stackKernels, options: nil),
              let stack = library.makeFunction(name: "composeStack"), let flatten = library.makeFunction(name: "flattenSeparate"),
              let fill = library.makeFunction(name: "fillTiles"),
              let stackPipeline = try? device.makeComputePipelineState(function: stack),
              let flattenPipeline = try? device.makeComputePipelineState(function: flatten),
              let fillPipeline = try? device.makeComputePipelineState(function: fill) else { return nil }
        self.device = device
        self.queue = queue
        self.stackPipeline = stackPipeline
        self.flattenPipeline = flattenPipeline
        self.fillPipeline = fillPipeline
        self.library = library
    }

    /// Vrai si ces éléments se composent sur le GPU : calques simples (ni groupe, ni masque, ni écrêtage).
    static func supports(_ items: [StackItem]) -> Bool {
        items.allSatisfy { !$0.isGroup && $0.mask == nil && !$0.isClipped }
    }

    /// Octets gardés dans le cache de tuiles.
    var cacheBytes: Int { cachedBytes }

    /// Vide le cache (mémoire faible).
    func purgeCache() {
        cache.removeAll()
        cachedBytes = 0
    }

    /// Compose `items` (de bas en haut) sur `base` dans les tuiles `tiles` de `target`, par paquets, en attendant la fin.
    func composite(_ items: [StackItem], base: SIMD4<Float>, space: BlendSpace, tiles: [TileCoord], into target: any MTLTexture) {
        var start = 0
        while start < tiles.count {
            let slice = Array(tiles[start..<min(tiles.count, start + Self.batch)])
            start += Self.batch
            guard let commands = queue.makeCommandBuffer() else { return }
            encodeComposite(items, base: base, space: space, tiles: slice, into: target, commands: commands)
            commands.commit()
            commands.waitUntilCompleted()
        }
    }

    /// Compose `items` sur `base` sous ces tuiles de `target`, encodé dans `commands` (aucune attente).
    func encodeComposite(_ items: [StackItem], base: SIMD4<Float>, space: BlendSpace, tiles: [TileCoord], into target: any MTLTexture,
                         commands: any MTLCommandBuffer) {
        encodeStack(items, start: .value(base), space: space, tiles: tiles, into: target, commands: commands)
    }

    /// Tout le calque dans `target` (pleine résolution, RGBA16F), sur le GPU, encodé dans `commands` (aucune attente) :
    /// tuiles peintes copiées depuis le cache de tuiles (déjà là si le calque vient d'être composé ; sinon décodées en
    /// parallèle et gardées), tuiles d'une seule couleur et tuiles vides remplies par un kernel. Plus aucune recopie par le
    /// processeur à chaque changement de calque. Référence CPU : `DisplayTexture.uploadAll` (mêmes octets).
    /// Faux (rien d'encodé) si un tampon n'a pas pu être créé.
    func encodeLayerUpload(_ layer: TiledLayer, tiles: [TileCoord]? = nil, into target: any MTLTexture,
                           commands: any MTLCommandBuffer) -> Bool {
        let side = TileSize.side
        var coords: [TileCoord] = []
        // `tiles` : seulement ces tuiles (remplissage, annuler…) ; sinon tout le calque.
        for coord in tiles ?? layer.allTileCoords {
            guard coord.x >= 0, coord.y >= 0, (coord.x + 1) * side <= target.width, (coord.y + 1) * side <= target.height else {
                continue
            }
            coords.append(coord)
        }
        pass &+= 1
        let stored = coords.filter { layer.isStored($0) }
        let found = buffers(layer, stored, compactUniform: true)
        guard found.coords.count == stored.count else { return false }
        evictIfNeeded()
        // Tuiles remplies d'une valeur (un pixel du cache, ou transparent) : une couleur par tuile.
        var filled: [TileCoord] = []
        var colors: [SIMD4<Float16>] = []
        var copied: [(coord: TileCoord, buffer: any MTLBuffer)] = []
        for k in found.coords.indices {
            if found.uniform[k] {
                filled.append(found.coords[k])
                colors.append(found.buffers[k].contents().load(as: SIMD4<Float16>.self))
            } else {
                copied.append((found.coords[k], found.buffers[k]))
            }
        }
        for coord in coords where !layer.isStored(coord) {
            filled.append(coord)
            colors.append(.zero)
        }
        if !copied.isEmpty {
            guard let blit = commands.makeBlitCommandEncoder() else { return false }
            for (coord, buffer) in copied {
                blit.copy(from: buffer, sourceOffset: 0, sourceBytesPerRow: side * 8, sourceBytesPerImage: side * side * 8,
                          sourceSize: MTLSize(width: side, height: side, depth: 1), to: target, destinationSlice: 0,
                          destinationLevel: 0, destinationOrigin: MTLOrigin(x: coord.x * side, y: coord.y * side, z: 0))
            }
            blit.endEncoding()
        }
        if !filled.isEmpty {
            guard let palette = colors.withUnsafeBytes({ device.makeBuffer(bytes: $0.baseAddress!, length: $0.count,
                                                                            options: .storageModeShared) }),
                  let encoder = commands.makeComputeCommandEncoder() else { return false }
            encoder.setComputePipelineState(fillPipeline)
            encoder.setTexture(target, index: 0)
            encoder.setBuffer(palette, offset: 0, index: 2)
            dispatch(encoder, tiles: filled)
            encoder.endEncoding()
        }
        return true
    }

    /// Image finale reconstituée depuis l'affichage séparé, toute la texture : `above` (calques Normal au-dessus, si
    /// `withAbove`) ⊕ (`active` ⊕mode `below`), écrite dans `above`. Même calcul que le shader d'affichage.
    func flattenSeparate(below: any MTLTexture, active: any MTLTexture, above: any MTLTexture, activeMode: PRCore.BlendMode,
                         activeOpacity: Float, withAbove: Bool, space: BlendSpace, commands: any MTLCommandBuffer) {
        guard let encoder = commands.makeComputeCommandEncoder() else { return }
        var params = StackParams(base: .zero, origin: .zero, count: withAbove ? 1 : 0, perceptual: space == .perceptual ? 1 : 0,
                                 tileSide: Int32(TileSize.side), start: 2, activeMode: Self.modeIndex(activeMode),
                                 activeOpacity: activeOpacity)
        encoder.setComputePipelineState(flattenPipeline)
        encoder.setTexture(above, index: 0)
        encoder.setTexture(below, index: 1)
        encoder.setTexture(active, index: 2)
        encoder.setBytes(&params, length: MemoryLayout<StackParams>.stride, index: 0)
        let group = threadgroup(flattenPipeline)
        let groups = MTLSize(width: (above.width + group.width - 1) / group.width,
                             height: (above.height + group.height - 1) / group.height, depth: 1)
        encoder.dispatchThreadgroups(groups, threadsPerThreadgroup: group)
        encoder.endEncoding()
    }

    /// Image finale quand des calques en mode non Normal sont au-dessus du calque actif (le shader d'affichage ne sait
    /// composer au-dessus que du Normal) : `target` = `upper` ⊕ (`active` ⊕mode `below`), sur les tuiles données.
    /// Encodé dans `commands`, après la peinture du calque actif de la même image : aucune attente.
    func composeFinal(below: any MTLTexture, active: any MTLTexture, activeMode: PRCore.BlendMode, activeOpacity: Float,
                      upper: [StackItem], space: BlendSpace, tiles: [TileCoord], into target: any MTLTexture,
                      commands: any MTLCommandBuffer) {
        guard !tiles.isEmpty else { return }
        encodeStack(upper, start: .under(below: below, active: active, mode: activeMode, opacity: activeOpacity), space: space,
                    tiles: tiles, into: target, commands: commands)
    }

    // MARK: - Programme (groupes, masques, écrêtage)

    struct ProgramParams {
        var mode: Int32
        var opacity: Float
        var perceptual: Int32
        var tileSide: Int32
        /// 0 : pas de facteur ; 1 : tampon de facteur ; 2 : facteur nul (tuile absente).
        var factorMode: Int32
        /// Couche : écrêtage sur l'alpha vivant ; élément vivant : source lue dans l'accumulateur enfant.
        var flag: Int32
        var columns: Int32
    }

    private struct ProgramPipelines {
        let load: any MTLComputePipelineState
        let clear: any MTLComputePipelineState
        let layer: any MTLComputePipelineState
        let live: any MTLComputePipelineState
        let store: any MTLComputePipelineState
    }

    /// Accumulateurs du programme : un atlas de 8 × 8 tuiles par niveau d'imbrication, et l'alpha vivant.
    static let atlasColumns = 8
    static let atlasSlots = atlasColumns * atlasColumns
    private var atlases: [any MTLTexture] = []
    private var liveAtlas: (any MTLTexture)?
    private lazy var dummyBuffer: (any MTLBuffer)? = device.makeBuffer(length: 16, options: .storageModeShared)

    private lazy var programPipelines: ProgramPipelines? = {
        func pipeline(_ name: String) -> (any MTLComputePipelineState)? {
            guard let function = library.makeFunction(name: name) else { return nil }
            return try? device.makeComputePipelineState(function: function)
        }
        guard let load = pipeline("programLoad"), let clear = pipeline("programClear"), let layer = pipeline("programLayer"),
              let live = pipeline("programLive"), let store = pipeline("programStore") else { return nil }
        return ProgramPipelines(load: load, clear: clear, layer: layer, live: live, store: store)
    }()

    /// Vrai si le programme de composition est utilisable (kernels compilés).
    var supportsPrograms: Bool { programPipelines != nil }

    private func prepareAtlases(levels: Int) -> Bool {
        let size = Self.atlasColumns * TileSize.side
        func make(_ format: MTLPixelFormat) -> (any MTLTexture)? {
            let descriptor = MTLTextureDescriptor.texture2DDescriptor(pixelFormat: format, width: size, height: size, mipmapped: false)
            descriptor.usage = [.shaderRead, .shaderWrite]
            descriptor.storageMode = .private
            return device.makeTexture(descriptor: descriptor)
        }
        while atlases.count < levels {
            guard let texture = make(.rgba16Float) else { return false }
            atlases.append(texture)
        }
        if liveAtlas == nil { liveAtlas = make(.r16Float) }
        return liveAtlas != nil
    }

    /// Image finale par le programme : niveau racine = `below`, puis chaque opération, tuile par tuile, dans `target`.
    /// Encodé dans `commands` (après la peinture du calque actif de la même image) : aucune attente.
    func runProgram(_ program: CompositionProgram, below: any MTLTexture, active: any MTLTexture, space: BlendSpace,
                    tiles: [TileCoord], into target: any MTLTexture, commands: any MTLCommandBuffer) {
        guard !tiles.isEmpty, let pipes = programPipelines, prepareAtlases(levels: program.depth + 1),
              let liveAtlas, let dummy = dummyBuffer else { return }
        pass &+= 1
        // Tampons des tuiles de chaque source et de chaque facteur (depuis le cache).
        var tables: [ObjectIdentifier: [TileCoord: any MTLBuffer]] = [:]
        func load(_ layer: TiledLayer) {
            let id = ObjectIdentifier(layer)
            guard tables[id] == nil else { return }
            let found = buffers(layer, tiles.filter { layer.isStored($0) })
            var table: [TileCoord: any MTLBuffer] = [:]
            for (coord, buffer) in zip(found.coords, found.buffers) { table[coord] = buffer }
            tables[id] = table
        }
        for op in program.ops {
            switch op {
            case .layer(let layer, _, _, _): load(layer)
            case .active(_, _, let factor), .endGroup(_, _, let factor): if let factor { load(factor) }
            case .beginGroup: break
            }
        }
        evictIfNeeded()

        let side = TileSize.side
        let groups = MTLSize(width: side / 16, height: side / 16, depth: 1)
        let group = MTLSize(width: 16, height: 16, depth: 1)
        let paramsLength = MemoryLayout<ProgramParams>.stride
        var start = 0
        while start < tiles.count {
            let chunk = Array(tiles[start..<min(tiles.count, start + Self.atlasSlots)])
            start += Self.atlasSlots
            guard let encoder = commands.makeComputeCommandEncoder() else { return }
            var params = ProgramParams(mode: 0, opacity: 1, perceptual: space == .perceptual ? 1 : 0, tileSide: Int32(side),
                                       factorMode: 0, flag: 0, columns: Int32(Self.atlasColumns))
            encoder.setComputePipelineState(pipes.load)
            encoder.setTexture(atlases[0], index: 0)
            encoder.setTexture(below, index: 1)
            encoder.setBytes(&params, length: paramsLength, index: 0)
            dispatch(encoder, tiles: chunk)

            var level = 0
            for op in program.ops {
                switch op {
                case .layer(let layer, let mode, let opacity, let clip):
                    guard opacity > 0, let table = tables[ObjectIdentifier(layer)], !table.isEmpty else { continue }
                    params.mode = Self.modeIndex(mode)
                    params.opacity = opacity
                    params.flag = clip ? 1 : 0
                    encoder.setComputePipelineState(pipes.layer)
                    encoder.setTexture(atlases[level], index: 0)
                    encoder.setTexture(liveAtlas, index: 1)
                    encoder.setBytes(&params, length: paramsLength, index: 0)
                    for (slot, coord) in chunk.enumerated() {
                        guard let buffer = table[coord] else { continue }
                        var index = UInt32(slot)
                        encoder.setBytes(&index, length: MemoryLayout<UInt32>.stride, index: 1)
                        encoder.setBuffer(buffer, offset: 0, index: 2)
                        encoder.dispatchThreadgroups(groups, threadsPerThreadgroup: group)
                    }
                case .beginGroup:
                    level += 1
                    encoder.setComputePipelineState(pipes.clear)
                    encoder.setTexture(atlases[level], index: 0)
                    encoder.setBytes(&params, length: paramsLength, index: 0)
                    encoder.dispatchThreadgroups(MTLSize(width: side / 16, height: side / 16, depth: chunk.count),
                                                 threadsPerThreadgroup: group)
                case .active(let mode, let opacity, let factor):
                    params.flag = 0
                    encodeLive(encoder, pipes.live, params: &params, mode: mode, opacity: opacity, factor: factor, tables: tables,
                               source: active, target: atlases[level], live: liveAtlas, dummy: dummy, chunk: chunk)
                case .endGroup(let mode, let opacity, let factor):
                    guard level > 0 else { continue }
                    params.flag = 1
                    encodeLive(encoder, pipes.live, params: &params, mode: mode, opacity: opacity, factor: factor, tables: tables,
                               source: atlases[level], target: atlases[level - 1], live: liveAtlas, dummy: dummy, chunk: chunk)
                    level -= 1
                }
            }

            encoder.setComputePipelineState(pipes.store)
            encoder.setTexture(target, index: 0)
            encoder.setTexture(atlases[0], index: 1)
            encoder.setBytes(&params, length: paramsLength, index: 0)
            dispatch(encoder, tiles: chunk)
            encoder.endEncoding()
        }
    }

    /// Élément vivant (calque actif ou groupe qui le contient) : source × facteur fondue sur `target`, alpha vivant écrit.
    private func encodeLive(_ encoder: any MTLComputeCommandEncoder, _ pipeline: any MTLComputePipelineState,
                            params: inout ProgramParams, mode: PRCore.BlendMode, opacity: Float, factor: TiledLayer?,
                            tables: [ObjectIdentifier: [TileCoord: any MTLBuffer]], source: any MTLTexture,
                            target: any MTLTexture, live: any MTLTexture, dummy: any MTLBuffer, chunk: [TileCoord]) {
        let side = TileSize.side
        params.mode = Self.modeIndex(mode)
        params.opacity = opacity
        encoder.setComputePipelineState(pipeline)
        encoder.setTexture(target, index: 0)
        encoder.setTexture(live, index: 1)
        encoder.setTexture(source, index: 2)
        let table = factor.flatMap { tables[ObjectIdentifier($0)] }
        for (slot, coord) in chunk.enumerated() {
            var buffer = dummy
            if factor == nil {
                params.factorMode = 0
            } else if let found = table?[coord] {
                params.factorMode = 1
                buffer = found
            } else {
                params.factorMode = 2
            }
            var index = UInt32(slot)
            var origin = SIMD2<Int32>(Int32(coord.x * side), Int32(coord.y * side))
            encoder.setBytes(&params, length: MemoryLayout<ProgramParams>.stride, index: 0)
            encoder.setBytes(&index, length: MemoryLayout<UInt32>.stride, index: 1)
            encoder.setBuffer(buffer, offset: 0, index: 2)
            encoder.setBytes(&origin, length: MemoryLayout<SIMD2<Int32>>.stride, index: 3)
            encoder.dispatchThreadgroups(MTLSize(width: side / 16, height: side / 16, depth: 1),
                                         threadsPerThreadgroup: MTLSize(width: 16, height: 16, depth: 1))
        }
        params.factorMode = 0
    }

    // MARK: - Détails

    /// Fond les calques visibles de `items` sur la couleur de départ, sous chaque tuile, en une passe (deux au-delà de
    /// `passLayers` calques présents sous une même tuile). Les tuiles sont indépendantes : encodeur concurrent.
    private func encodeStack(_ items: [StackItem], start: StackStart, space: BlendSpace, tiles: [TileCoord],
                             into target: any MTLTexture, commands: any MTLCommandBuffer) {
        guard !tiles.isEmpty, let placeholder = dummyTexture, let dummy = dummyBuffer else { return }
        pass &+= 1
        var layers: [(entry: StackEntry, table: [TileCoord: (buffer: any MTLBuffer, uniform: Bool)])] = []
        for item in items where item.isVisible && item.opacity > 0 {
            guard let layer = item.layer else { continue }
            let painted = tiles.filter { layer.isStored($0) }
            guard !painted.isEmpty else { continue }
            // Tuiles d'une seule couleur (fond rempli) en un pixel : ni décodées ni recopiées.
            let found = buffers(layer, painted, compactUniform: true)
            var table: [TileCoord: (buffer: any MTLBuffer, uniform: Bool)] = [:]
            for k in found.coords.indices { table[found.coords[k]] = (found.buffers[k], found.uniform[k]) }
            layers.append((StackEntry(mode: Self.modeIndex(item.blendMode), opacity: item.opacity), table))
        }
        evictIfNeeded()

        var params = StackParams(base: .zero, origin: .zero, count: 0, perceptual: space == .perceptual ? 1 : 0,
                                 tileSide: Int32(TileSize.side), start: 1, activeMode: 0, activeOpacity: 0)
        var belowTexture: any MTLTexture = placeholder
        var activeTexture: any MTLTexture = placeholder
        switch start {
        case .value(let value):
            params.base = value
        case .under(let below, let active, let mode, let opacity):
            params.start = 2
            belowTexture = below
            activeTexture = active
            params.activeMode = Self.modeIndex(mode)
            params.activeOpacity = opacity
        }
        let first = params.start

        // Calques présents sous chaque tuile, dans l'ordre de la pile.
        var perTile: [(coord: TileCoord, entries: [StackEntry], buffers: [any MTLBuffer])] = []
        perTile.reserveCapacity(tiles.count)
        var rounds = 1
        for coord in tiles {
            var entries: [StackEntry] = []
            var found: [any MTLBuffer] = []
            for layer in layers {
                guard let slot = layer.table[coord] else { continue }
                var entry = layer.entry
                entry.uniform = slot.uniform ? 1 : 0
                entries.append(entry)
                found.append(slot.buffer)
            }
            rounds = max(rounds, (entries.count + Self.passLayers - 1) / Self.passLayers)
            perTile.append((coord, entries, found))
        }

        let side = TileSize.side
        let group = threadgroup(stackPipeline)
        let groups = MTLSize(width: side / group.width, height: side / group.height, depth: 1)
        let offsets = [Int](repeating: 0, count: Self.passLayers)
        let slots = 2..<(2 + Self.passLayers)
        for round in 0..<rounds {
            // Une passe suivante repart de la cible écrite par la précédente : encodeur suivant (dépendance suivie).
            guard let encoder = commands.makeComputeCommandEncoder(dispatchType: .concurrent) else { return }
            encoder.setComputePipelineState(stackPipeline)
            encoder.setTexture(target, index: 0)
            encoder.setTexture(belowTexture, index: 1)
            encoder.setTexture(activeTexture, index: 2)
            for tile in perTile {
                let from = round * Self.passLayers
                if round > 0, from >= tile.entries.count { continue }
                let to = min(tile.entries.count, from + Self.passLayers)
                params.origin = SIMD2<Int32>(Int32(tile.coord.x * side), Int32(tile.coord.y * side))
                params.count = Int32(to - from)
                params.start = round == 0 ? first : 0
                encoder.setBytes(&params, length: MemoryLayout<StackParams>.stride, index: 0)
                var entries: [StackEntry] = from < to ? Array(tile.entries[from..<to]) : []
                if entries.isEmpty { entries.append(StackEntry(mode: 0, opacity: 0)) }
                entries.withUnsafeBytes { raw in encoder.setBytes(raw.baseAddress!, length: raw.count, index: 1) }
                var bound: [(any MTLBuffer)?] = []
                bound.reserveCapacity(Self.passLayers)
                for k in from..<to { bound.append(tile.buffers[k]) }
                while bound.count < Self.passLayers { bound.append(dummy) }
                encoder.setBuffers(bound, offsets: offsets, range: slots)
                encoder.dispatchThreadgroups(groups, threadsPerThreadgroup: group)
            }
            encoder.endEncoding()
        }
    }

    /// Groupe de 16 × 16 fils, ou 8 × 8 si le kernel n'en accepte pas autant (registres).
    private func threadgroup(_ pipeline: any MTLComputePipelineState) -> MTLSize {
        pipeline.maxTotalThreadsPerThreadgroup >= 256 ? MTLSize(width: 16, height: 16, depth: 1) : MTLSize(width: 8, height: 8, depth: 1)
    }

    /// Texture d'un texel liée aux emplacements inutilisés.
    private lazy var dummyTexture: (any MTLTexture)? = {
        let descriptor = MTLTextureDescriptor.texture2DDescriptor(pixelFormat: .rgba16Float, width: 1, height: 1, mipmapped: false)
        descriptor.usage = [.shaderRead]
        descriptor.storageMode = .private
        return device.makeTexture(descriptor: descriptor)
    }()

    /// Tampons des tuiles d'un calque : depuis le cache, ou décodés en parallèle et ajoutés au cache. Avec
    /// `compactUniform` (kernel `composeStack`), une tuile d'une seule couleur tient en un pixel de 8 octets au lieu de
    /// 512 Ko (`uniform` vrai : à lire à l'indice 0).
    private func buffers(_ layer: TiledLayer, _ coords: [TileCoord], compactUniform: Bool = false)
        -> (coords: [TileCoord], buffers: [any MTLBuffer], uniform: [Bool]) {
        var result: [(any MTLBuffer)?] = Array(repeating: nil, count: coords.count)
        var isUniform = [Bool](repeating: false, count: coords.count)
        var missing: [Int] = []
        // Version de chaque tuile : un trait sur un calque ne fait redécoder que les tuiles qu'il a touchées.
        let versions = layer.tileVersions
        for (i, coord) in coords.enumerated() {
            let key = TileKey(layer: layer.id, object: ObjectIdentifier(layer), coord: coord)
            let version = versions[coord] ?? -1
            if var hit = cache[key], hit.version == version, compactUniform || !hit.compact {
                hit.lastUse = pass
                cache[key] = hit
                result[i] = hit.buffer
                isUniform[i] = hit.compact
            } else if compactUniform, let color = layer.uniformPixel(at: coord) {
                let pixel = [Float16(color.x), Float16(color.y), Float16(color.z), Float16(color.w)]
                guard let buffer = pixel.withUnsafeBytes({ device.makeBuffer(bytes: $0.baseAddress!, length: $0.count,
                                                                            options: .storageModeShared) }) else { continue }
                store(key, CachedTile(buffer: buffer, version: version, lastUse: pass, compact: true))
                result[i] = buffer
                isUniform[i] = true
            } else {
                missing.append(i)
            }
        }
        if !missing.isEmpty {
            let bytes = Self.tileBytes
            let fresh = missing.map { _ in device.makeBuffer(length: bytes, options: .storageModeShared) }
            let pointers = fresh.map { $0?.contents() }
            let direct = layer.format == .rgba16Float
            DispatchQueue.concurrentPerform(iterations: missing.count) { k in
                guard let destination = pointers[k] else { return }
                let coord = coords[missing[k]]
                if direct {
                    layer.tileBytes(coord).withUnsafeBytes { destination.copyMemory(from: $0.baseAddress!, byteCount: bytes) }
                } else {
                    var halves = [Float16](repeating: 0, count: TileSize.pixelCount * 4)
                    for (n, p) in layer.tileFloatPixels(coord).enumerated() {
                        halves[n * 4] = Float16(p.x)
                        halves[n * 4 + 1] = Float16(p.y)
                        halves[n * 4 + 2] = Float16(p.z)
                        halves[n * 4 + 3] = Float16(p.w)
                    }
                    halves.withUnsafeBytes { destination.copyMemory(from: $0.baseAddress!, byteCount: bytes) }
                }
            }
            for (k, index) in missing.enumerated() {
                guard let buffer = fresh[k] else { continue }
                let key = TileKey(layer: layer.id, object: ObjectIdentifier(layer), coord: coords[index])
                store(key, CachedTile(buffer: buffer, version: versions[coords[index]] ?? -1, lastUse: pass))
                result[index] = buffer
            }
        }
        var outCoords: [TileCoord] = []
        var outBuffers: [any MTLBuffer] = []
        var outUniform: [Bool] = []
        for (i, buffer) in result.enumerated() {
            guard let buffer else { continue }
            outCoords.append(coords[i])
            outBuffers.append(buffer)
            outUniform.append(isUniform[i])
        }
        return (outCoords, outBuffers, outUniform)
    }

    /// Range une tuile dans le cache (octets comptés selon la taille de son tampon).
    private func store(_ key: TileKey, _ tile: CachedTile) {
        cachedBytes += tile.buffer.length - (cache[key]?.buffer.length ?? 0)
        cache[key] = tile
    }

    /// Au-delà du budget : libère les tuiles les plus anciennes (jamais celles de la passe en cours).
    private func evictIfNeeded() {
        guard cachedBytes > Self.cacheBudget else { return }
        let target = Self.cacheBudget * 3 / 4
        let candidates = cache.filter { $0.value.lastUse != pass }.sorted { $0.value.lastUse < $1.value.lastUse }
        for (key, tile) in candidates {
            guard cachedBytes > target else { break }
            cache[key] = nil
            cachedBytes -= tile.buffer.length
        }
    }

    private func dispatch(_ encoder: any MTLComputeCommandEncoder, tiles: [TileCoord]) {
        let side = TileSize.side
        let origins = tiles.map { SIMD2<Int32>(Int32($0.x * side), Int32($0.y * side)) }
        let bytes = MemoryLayout<SIMD2<Int32>>.stride * origins.count
        if bytes <= 4096 {
            origins.withUnsafeBytes { encoder.setBytes($0.baseAddress!, length: bytes, index: 1) }
        } else if let buffer = device.makeBuffer(bytes: origins, length: bytes, options: .storageModeShared) {
            encoder.setBuffer(buffer, offset: 0, index: 1)
        } else {
            return
        }
        encoder.dispatchThreadgroups(MTLSize(width: side / 16, height: side / 16, depth: tiles.count),
                                     threadsPerThreadgroup: MTLSize(width: 16, height: 16, depth: 1))
    }

    private static func modeIndex(_ mode: PRCore.BlendMode) -> Int32 {
        Int32(PRCore.BlendMode.allCases.firstIndex(of: mode) ?? 0)
    }

    static let kernels = """

    // MARK: Programme (groupes, masques, écrêtage)

    struct ProgramParams {
        int mode;
        float opacity;
        int perceptual;
        int tileSide;
        int factorMode;
        int flag;
        int columns;
    };

    static uint2 atlasPosition(uint slot, uint2 xy, uint side, uint columns) {
        return uint2((slot % columns) * side, (slot / columns) * side) + xy;
    }

    // Niveau racine : l'image du dessous sous chaque tuile.
    kernel void programLoad(texture2d<float, access::write> acc [[texture(0)]],
                            texture2d<float, access::read> below [[texture(1)]],
                            constant ProgramParams& p [[buffer(0)]],
                            constant int2* origins [[buffer(1)]],
                            uint3 gid [[thread_position_in_grid]]) {
        uint2 pos = uint2(origins[gid.z]) + gid.xy;
        float4 c = float4(0.0);
        if (pos.x < below.get_width() && pos.y < below.get_height()) { c = below.read(pos); }
        acc.write(c, atlasPosition(gid.z, gid.xy, uint(p.tileSide), uint(p.columns)));
    }

    // Groupe vivant ouvert : accumulateur transparent.
    kernel void programClear(texture2d<float, access::write> acc [[texture(0)]],
                             constant ProgramParams& p [[buffer(0)]],
                             uint3 gid [[thread_position_in_grid]]) {
        acc.write(float4(0.0), atlasPosition(gid.z, gid.xy, uint(p.tileSide), uint(p.columns)));
    }

    // Source fixe (tampon RGBA16F d'une tuile), écrêtée sur l'alpha vivant si demandé, fondue sur l'accumulateur.
    kernel void programLayer(texture2d<float, access::read_write> acc [[texture(0)]],
                             texture2d<float, access::read> live [[texture(1)]],
                             constant ProgramParams& p [[buffer(0)]],
                             constant uint& slot [[buffer(1)]],
                             device const half4* tile [[buffer(2)]],
                             uint2 gid [[thread_position_in_grid]]) {
        uint side = uint(p.tileSide);
        uint2 a = atlasPosition(slot, gid, side, uint(p.columns));
        float4 s = float4(tile[gid.y * side + gid.x]);
        if (p.flag != 0) { s *= live.read(a).x; }
        if (s.w <= 0.0) { return; }
        acc.write(compositeLayer(acc.read(a), s, p.mode, p.opacity, p.perceptual != 0), a);
    }

    // Élément vivant : calque actif (texture du pinceau) ou accumulateur du groupe fermé, × facteur, fondu ;
    // son alpha devient l'alpha vivant (écrêtage des éléments suivants).
    kernel void programLive(texture2d<float, access::read_write> acc [[texture(0)]],
                            texture2d<float, access::write> live [[texture(1)]],
                            texture2d<float, access::read> source [[texture(2)]],
                            constant ProgramParams& p [[buffer(0)]],
                            constant uint& slot [[buffer(1)]],
                            device const half4* factor [[buffer(2)]],
                            constant int2& origin [[buffer(3)]],
                            uint2 gid [[thread_position_in_grid]]) {
        uint side = uint(p.tileSide);
        uint2 a = atlasPosition(slot, gid, side, uint(p.columns));
        float4 s = float4(0.0);
        if (p.flag != 0) {
            s = source.read(a);
        } else {
            uint2 pos = uint2(origin) + gid;
            if (pos.x < source.get_width() && pos.y < source.get_height()) { s = source.read(pos); }
        }
        if (p.factorMode == 1) {
            s *= clamp(float(factor[gid.y * side + gid.x].x), 0.0, 1.0);
        } else if (p.factorMode == 2) {
            s = float4(0.0);
        }
        live.write(float4(s.w), a);
        if (s.w <= 0.0) { return; }
        acc.write(compositeLayer(acc.read(a), s, p.mode, p.opacity, p.perceptual != 0), a);
    }

    // Résultat du niveau racine écrit dans l'image finale.
    kernel void programStore(texture2d<float, access::write> target [[texture(0)]],
                             texture2d<float, access::read> acc [[texture(1)]],
                             constant ProgramParams& p [[buffer(0)]],
                             constant int2* origins [[buffer(1)]],
                             uint3 gid [[thread_position_in_grid]]) {
        uint2 pos = uint2(origins[gid.z]) + gid.xy;
        if (pos.x >= target.get_width() || pos.y >= target.get_height()) { return; }
        target.write(acc.read(atlasPosition(gid.z, gid.xy, uint(p.tileSide), uint(p.columns))), pos);
    }
    """

    /// Composition en une passe : un tampon lié par calque (`t0` à `t27`), choisi par un `switch` uniforme
    /// (le même pour tous les fils), la couleur gardée en registres d'un calque à l'autre.
    static let stackKernels: String = {
        let slots = 0..<passLayers
        let arguments = slots.map { "                             device const half4* t\($0) [[buffer(\($0 + 2))]]," }
            .joined(separator: "\n")
        let cases = slots.map { "            case \($0): s = float4(t\($0)[j]); break;" }.joined(separator: "\n")
        return """

    struct StackParams {
        float4 base;
        int2 origin;
        int count;
        int perceptual;
        int tileSide;
        int start;
        int activeMode;
        float activeOpacity;
    };

    struct StackEntry {
        int mode;
        float opacity;
        int uniform;
        int pad;
    };

    // Départ : 0 = la cible (passe suivante), 1 = une valeur, 2 = dessous ⊕ calque actif ; puis les calques de la passe.
    kernel void composeStack(texture2d<float, access::read_write> target [[texture(0)]],
                             texture2d<float, access::read> below [[texture(1)]],
                             texture2d<float, access::read> active [[texture(2)]],
                             constant StackParams& p [[buffer(0)]],
                             constant StackEntry* entries [[buffer(1)]],
    \(arguments)
                             uint2 gid [[thread_position_in_grid]]) {
        uint2 pos = uint2(p.origin) + gid;
        if (pos.x >= target.get_width() || pos.y >= target.get_height()) { return; }
        bool perceptual = p.perceptual != 0;
        float4 c;
        if (p.start == 1) {
            c = p.base;
        } else if (p.start == 2) {
            c = below.read(pos);
            if (p.activeOpacity > 0.0) { c = compositeLayer(c, active.read(pos), p.activeMode, p.activeOpacity, perceptual); }
        } else {
            c = target.read(pos);
        }
        uint i = gid.y * uint(p.tileSide) + gid.x;
        for (int k = 0; k < p.count; ++k) {
            // Tuile d'une seule couleur : un pixel, lu à l'indice 0.
            uint j = entries[k].uniform != 0 ? 0u : i;
            float4 s = float4(0.0);
            switch (k) {
    \(cases)
            default: break;
            }
            c = compositeLayer(c, s, entries[k].mode, entries[k].opacity, perceptual);
        }
        target.write(c, pos);
    }

    // Tuiles remplies d'une valeur (une par tuile) : tuiles vides et d'une seule couleur du calque actif, sans recopie
    // depuis le CPU.
    kernel void fillTiles(texture2d<float, access::write> target [[texture(0)]],
                          constant int2* origins [[buffer(1)]],
                          constant half4* colors [[buffer(2)]],
                          uint3 gid [[thread_position_in_grid]]) {
        uint2 pos = uint2(origins[gid.z]) + gid.xy;
        if (pos.x >= target.get_width() || pos.y >= target.get_height()) { return; }
        target.write(float4(colors[gid.z]), pos);
    }

    // Affichage séparé ramené à l'image finale : dessous ⊕ actif, puis le cache *dessus* (Normal) si `count` > 0.
    kernel void flattenSeparate(texture2d<float, access::read_write> above [[texture(0)]],
                                texture2d<float, access::read> below [[texture(1)]],
                                texture2d<float, access::read> active [[texture(2)]],
                                constant StackParams& p [[buffer(0)]],
                                uint2 pos [[thread_position_in_grid]]) {
        if (pos.x >= above.get_width() || pos.y >= above.get_height()) { return; }
        bool perceptual = p.perceptual != 0;
        float4 c = below.read(pos);
        if (p.activeOpacity > 0.0) { c = compositeLayer(c, active.read(pos), p.activeMode, p.activeOpacity, perceptual); }
        if (p.count > 0) { c = compositeLayer(c, above.read(pos), 0, 1.0, perceptual); }
        above.write(c, pos);
    }
    """
    }()
}
