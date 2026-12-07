import Foundation
import Metal
import PRCore
import PRStorage

/// Composition des calques sur le GPU, pour les caches d'affichage (dessous et dessus du calque actif) et l'image finale.
/// Même mélange que le shader d'affichage (`compositeLayer`, copie exacte de `Compositing.composite`), appliqué tuile par
/// tuile : seules les tuiles peintes de chaque calque sont fondues.
///
/// **Cache de tuiles** : chaque tuile de calque envoyée au GPU est gardée (un tampon de 512 Ko) avec la version du calque,
/// et réutilisée tant que le calque ne change pas. Peindre sous de nombreux calques de fusion ne recopie donc plus rien
/// à chaque image. Au-delà du budget, les tuiles les plus anciennes sont libérées.
/// Groupes, masques et écrêtage : `runProgram` exécute un `CompositionProgram` (accumulateurs par niveau de groupe).
final class GPUCompositor {
    private let device: any MTLDevice
    private let queue: any MTLCommandQueue
    private let fillPipeline: any MTLComputePipelineState
    private let basePipeline: any MTLComputePipelineState
    private let layerTilesPipeline: any MTLComputePipelineState
    private let library: any MTLLibrary

    struct BlendParams {
        var mode: Int32
        var opacity: Float
        var perceptual: Int32
        var tileSide: Int32
    }

    private struct TileKey: Hashable {
        let layer: UUID
        let object: ObjectIdentifier
        let coord: TileCoord
    }

    private struct CachedTile {
        var buffer: any MTLBuffer
        var version: Int
        var lastUse: Int
    }

    private var cache: [TileKey: CachedTile] = [:]
    private var cachedBytes = 0
    /// Compteur de passes : les tuiles utilisées par la passe en cours ne sont jamais libérées.
    private var pass = 0
    /// Budget du cache de tuiles (environ 1 000 tuiles RGBA16F).
    static let cacheBudget = 512 << 20
    private static let tileBytes = TileSize.pixelCount * 8
    /// Tuiles recomposées par tampon de commandes quand il y en a beaucoup (mémoire bornée).
    static let batch = 48

    init?(device: any MTLDevice, queue: any MTLCommandQueue) {
        guard let library = try? device.makeLibrary(source: PanoramaShaders.source + Self.kernels, options: nil),
              let fill = library.makeFunction(name: "fillTiles"),
              let base = library.makeFunction(name: "composeBase"), let layerTiles = library.makeFunction(name: "composeLayerTiles"),
              let fillPipeline = try? device.makeComputePipelineState(function: fill),
              let basePipeline = try? device.makeComputePipelineState(function: base),
              let layerTilesPipeline = try? device.makeComputePipelineState(function: layerTiles) else { return nil }
        self.device = device
        self.queue = queue
        self.fillPipeline = fillPipeline
        self.basePipeline = basePipeline
        self.layerTilesPipeline = layerTilesPipeline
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
            if let encoder = commands.makeComputeCommandEncoder() {
                var value = base
                encoder.setComputePipelineState(fillPipeline)
                encoder.setTexture(target, index: 0)
                encoder.setBytes(&value, length: MemoryLayout<SIMD4<Float>>.stride, index: 0)
                dispatch(encoder, tiles: slice)
                encoder.endEncoding()
            }
            encodeLayers(items, space: space, tiles: slice, into: target, commands: commands)
            commands.commit()
            commands.waitUntilCompleted()
        }
    }

    /// Image finale quand des calques en mode non Normal sont au-dessus du calque actif (le shader d'affichage ne sait
    /// composer au-dessus que du Normal) : `target` = `upper` ⊕ (`active` ⊕mode `below`), sur les tuiles données.
    /// Encodé dans `commands`, après la peinture du calque actif de la même image : aucune attente.
    func composeFinal(below: any MTLTexture, active: any MTLTexture, activeMode: PRCore.BlendMode, activeOpacity: Float,
                      upper: [StackItem], space: BlendSpace, tiles: [TileCoord], into target: any MTLTexture,
                      commands: any MTLCommandBuffer) {
        guard !tiles.isEmpty, let encoder = commands.makeComputeCommandEncoder() else { return }
        var params = BlendParams(mode: Self.modeIndex(activeMode), opacity: activeOpacity, perceptual: space == .perceptual ? 1 : 0,
                                 tileSide: Int32(TileSize.side))
        encoder.setComputePipelineState(basePipeline)
        encoder.setTexture(target, index: 0)
        encoder.setTexture(below, index: 1)
        encoder.setTexture(active, index: 2)
        encoder.setBytes(&params, length: MemoryLayout<BlendParams>.stride, index: 0)
        dispatch(encoder, tiles: tiles)
        encoder.endEncoding()
        encodeLayers(upper, space: space, tiles: tiles, into: target, commands: commands)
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

    /// Fond chaque calque visible sur `target`, tuile par tuile, depuis le cache (un seul encodeur : les dispatchs
    /// s'exécutent dans l'ordre, donc calque après calque).
    private func encodeLayers(_ items: [StackItem], space: BlendSpace, tiles: [TileCoord], into target: any MTLTexture,
                              commands: any MTLCommandBuffer) {
        pass &+= 1
        var work: [(item: StackItem, coords: [TileCoord], buffers: [any MTLBuffer])] = []
        for item in items where item.isVisible && item.opacity > 0 {
            guard let layer = item.layer else { continue }
            let painted = tiles.filter { layer.isStored($0) }
            guard !painted.isEmpty else { continue }
            let found = buffers(layer, painted)
            work.append((item, found.coords, found.buffers))
        }
        evictIfNeeded()
        guard !work.isEmpty, let encoder = commands.makeComputeCommandEncoder() else { return }
        let side = TileSize.side
        let perceptual: Int32 = space == .perceptual ? 1 : 0
        encoder.setComputePipelineState(layerTilesPipeline)
        encoder.setTexture(target, index: 0)
        let groups = MTLSize(width: side / 16, height: side / 16, depth: 1)
        let group = MTLSize(width: 16, height: 16, depth: 1)
        for entry in work {
            var params = BlendParams(mode: Self.modeIndex(entry.item.blendMode), opacity: entry.item.opacity,
                                     perceptual: perceptual, tileSide: Int32(side))
            encoder.setBytes(&params, length: MemoryLayout<BlendParams>.stride, index: 0)
            for (coord, buffer) in zip(entry.coords, entry.buffers) {
                var origin = SIMD2<Int32>(Int32(coord.x * side), Int32(coord.y * side))
                encoder.setBytes(&origin, length: MemoryLayout<SIMD2<Int32>>.stride, index: 1)
                encoder.setBuffer(buffer, offset: 0, index: 2)
                encoder.dispatchThreadgroups(groups, threadsPerThreadgroup: group)
            }
        }
        encoder.endEncoding()
    }

    /// Tampons des tuiles d'un calque : depuis le cache, ou décodés en parallèle et ajoutés au cache.
    private func buffers(_ layer: TiledLayer, _ coords: [TileCoord]) -> (coords: [TileCoord], buffers: [any MTLBuffer]) {
        var result: [(any MTLBuffer)?] = Array(repeating: nil, count: coords.count)
        var missing: [Int] = []
        let version = layer.contentVersion
        for (i, coord) in coords.enumerated() {
            let key = TileKey(layer: layer.id, object: ObjectIdentifier(layer), coord: coord)
            if var hit = cache[key], hit.version == version {
                hit.lastUse = pass
                cache[key] = hit
                result[i] = hit.buffer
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
                if cache[key] == nil { cachedBytes += bytes }
                cache[key] = CachedTile(buffer: buffer, version: version, lastUse: pass)
                result[index] = buffer
            }
        }
        var outCoords: [TileCoord] = []
        var outBuffers: [any MTLBuffer] = []
        for (i, buffer) in result.enumerated() {
            guard let buffer else { continue }
            outCoords.append(coords[i])
            outBuffers.append(buffer)
        }
        return (outCoords, outBuffers)
    }

    /// Au-delà du budget : libère les tuiles les plus anciennes (jamais celles de la passe en cours).
    private func evictIfNeeded() {
        guard cachedBytes > Self.cacheBudget else { return }
        let target = Self.cacheBudget * 3 / 4
        let candidates = cache.filter { $0.value.lastUse != pass }.sorted { $0.value.lastUse < $1.value.lastUse }
        for (key, _) in candidates {
            guard cachedBytes > target else { break }
            cache[key] = nil
            cachedBytes -= Self.tileBytes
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

    struct BlendParams {
        int mode;
        float opacity;
        int perceptual;
        int tileSide;
    };

    // Image finale, base : dessous puis calque actif avec son mode et son opacité (comme le shader d'affichage).
    kernel void composeBase(texture2d<float, access::write> target [[texture(0)]],
                            texture2d<float, access::read> below [[texture(1)]],
                            texture2d<float, access::read> active [[texture(2)]],
                            constant BlendParams& p [[buffer(0)]],
                            constant int2* origins [[buffer(1)]],
                            uint3 gid [[thread_position_in_grid]]) {
        uint2 pos = uint2(origins[gid.z]) + gid.xy;
        if (pos.x >= target.get_width() || pos.y >= target.get_height()) { return; }
        float4 c = below.read(pos);
        if (p.opacity > 0.0) { c = compositeLayer(c, active.read(pos), p.mode, p.opacity, p.perceptual != 0); }
        target.write(c, pos);
    }

    // Une tuile d'un calque (tampon RGBA16F, ligne par ligne) fondue sur `target` à l'origine donnée.
    kernel void composeLayerTiles(texture2d<float, access::read_write> target [[texture(0)]],
                                  constant BlendParams& p [[buffer(0)]],
                                  constant int2* origins [[buffer(1)]],
                                  device const half4* tiles [[buffer(2)]],
                                  uint3 gid [[thread_position_in_grid]]) {
        uint2 pos = uint2(origins[gid.z]) + gid.xy;
        if (pos.x >= target.get_width() || pos.y >= target.get_height()) { return; }
        uint side = uint(p.tileSide);
        float4 s = float4(tiles[gid.z * side * side + gid.y * side + gid.x]);
        if (s.w <= 0.0) { return; }
        float4 b = target.read(pos);
        target.write(compositeLayer(b, s, p.mode, p.opacity, p.perceptual != 0), pos);
    }

    kernel void fillTiles(texture2d<float, access::read_write> target [[texture(0)]],
                          constant float4& value [[buffer(0)]],
                          constant int2* origins [[buffer(1)]],
                          uint3 gid [[thread_position_in_grid]]) {
        uint2 pos = uint2(origins[gid.z]) + gid.xy;
        if (pos.x >= target.get_width() || pos.y >= target.get_height()) { return; }
        target.write(value, pos);
    }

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
}
