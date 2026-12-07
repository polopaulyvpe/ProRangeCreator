import Foundation
import PRCore
import PRStorage

/// Programme de l'image finale pour le chemin GPU général : calque actif dans un groupe, masqué ou écrêté, et groupes,
/// masques ou écrêtage au-dessus. Exécuté par `GPUCompositor.runProgram`, il refait exactement `LayerCompositor` :
/// - tout ce qui ne dépend pas du calque actif est une source fixe (le calque lui-même, ou une copie aplatie sur le CPU
///   une fois pour toutes : groupe composé, masque appliqué, écrêtage sur une base fixe) ;
/// - le calque actif (texture du pinceau) et les groupes qui le contiennent sont « vivants » : composés à chaque image,
///   et les éléments écrêtés sur eux sont limités à leur alpha sur le GPU.
struct CompositionProgram {
    enum Op {
        /// Source fixe fondue sur l'accumulateur du niveau courant ; `clipToLive` : limitée à l'alpha vivant.
        case layer(TiledLayer, mode: PRCore.BlendMode, opacity: Float, clipToLive: Bool)
        /// Calque actif × facteur (masque, alpha de la base d'écrêtage ; nil = 1), fondu ; son alpha devient l'alpha vivant.
        case active(mode: PRCore.BlendMode, opacity: Float, factor: TiledLayer?)
        /// Ouvre un groupe vivant : nouvel accumulateur transparent.
        case beginGroup
        /// Ferme le groupe : son contenu × facteur est fondu sur le niveau parent ; son alpha devient l'alpha vivant.
        case endGroup(mode: PRCore.BlendMode, opacity: Float, factor: TiledLayer?)
    }

    var ops: [Op] = []
    /// Nombre de groupes vivants imbriqués (accumulateurs en plus du niveau racine).
    var depth = 0
}

/// Construit le programme et garde les copies aplaties, reconstruites seulement quand leur contenu change
/// (signature : identité et version des calques et masques, propriétés des éléments composés).
final class CompositionProgramBuilder {
    private struct Proxy {
        var signature: Int
        var layer: TiledLayer
    }

    private enum ClipState {
        /// Pas de base (aucune, ou cachée) : les éléments écrêtés ne s'affichent pas.
        case none
        /// Base fixe : son alpha est appliqué une fois pour toutes à la copie aplatie.
        case fixed(StackItem)
        /// Base vivante (calque actif ou groupe qui le contient) : alpha appliqué sur le GPU.
        case live
    }

    private var proxies: [String: Proxy] = [:]
    private var used: Set<String> = []
    private var space: BlendSpace = .perceptual

    /// Nombre de copies aplaties gardées (tests).
    var proxyCount: Int { proxies.count }

    func build(stack: LayerStack, activeID: UUID, space: BlendSpace) -> CompositionProgram? {
        guard let active = stack.item(activeID), active.layer != nil else { return nil }
        if space != self.space {
            proxies.removeAll()
            self.space = space
        }
        var path = [active]
        while let parent = path[0].parent, let item = stack.item(parent) { path.insert(item, at: 0) }
        used = []
        var program = CompositionProgram()
        emit(level: 0, path: path, stack: stack, into: &program)
        proxies = proxies.filter { used.contains($0.key) }
        return program
    }

    /// Élément vivant du niveau `level` (le calque actif, ou le groupe qui le contient), puis ses frères au-dessus.
    private func emit(level: Int, path: [StackItem], stack: LayerStack, into program: inout CompositionProgram) {
        let live = path[level]
        let siblings = stack.children(of: live.parent)
        guard let position = siblings.firstIndex(where: { $0.id == live.id }) else { return }
        // Base d'écrêtage juste sous l'élément vivant : le dernier élément non écrêté.
        let before: ClipState = {
            guard let base = siblings[..<position].last(where: { !$0.isClipped }), base.isVisible else { return .none }
            return .fixed(base)
        }()
        var state: ClipState
        var shown = live.isVisible
        var clipBase: StackItem?
        if live.isClipped {
            state = before
            if case .fixed(let base) = before { clipBase = base } else { shown = false }
        } else {
            state = live.isVisible ? .live : .none
        }

        if shown {
            let factor = factorLayer(live, clippedTo: clipBase, stack: stack)
            if level == path.count - 1 {
                program.ops.append(.active(mode: live.blendMode, opacity: live.opacity, factor: factor))
            } else {
                program.ops.append(.beginGroup)
                program.depth = max(program.depth, level + 1)
                let inner = stack.children(of: live.id)
                if let j = inner.firstIndex(where: { $0.id == path[level + 1].id }), j > 0 {
                    // Enfants sous l'élément vivant : leur composite sur transparent est le départ de l'accumulateur.
                    var hasher = Hasher()
                    for item in inner[..<j] { full(item, stack, &hasher) }
                    let tiles = inner[..<j].reduce(into: Set<TileCoord>()) { $0.formUnion(occupied($1, stack)) }
                    let parent = live.id
                    let lower = proxy("lower:\(live.id)", signature: hasher.finalize(), tiles: tiles, stack: stack) { coord, space in
                        LayerCompositor.compositeChildrenTile(coord, stack: stack, parent: parent, range: 0..<j, space: space)
                    }
                    program.ops.append(.layer(lower, mode: .normal, opacity: 1, clipToLive: false))
                }
                emit(level: level + 1, path: path, stack: stack, into: &program)
                program.ops.append(.endGroup(mode: live.blendMode, opacity: live.opacity, factor: factor))
            }
        }

        for item in siblings[(position + 1)...] {
            if item.isClipped {
                guard item.isVisible else { continue }
                switch state {
                case .none:
                    continue
                case .live:
                    program.ops.append(.layer(plainSource(item, stack), mode: item.blendMode, opacity: item.opacity, clipToLive: true))
                case .fixed(let base):
                    program.ops.append(.layer(clippedSource(item, base: base, stack), mode: item.blendMode, opacity: item.opacity,
                                              clipToLive: false))
                }
            } else {
                state = item.isVisible ? .fixed(item) : .none
                if item.isVisible {
                    program.ops.append(.layer(plainSource(item, stack), mode: item.blendMode, opacity: item.opacity, clipToLive: false))
                }
            }
        }
    }

    // MARK: - Sources

    /// Pixels de l'élément : le calque lui-même s'il est simple, sinon une copie aplatie (groupe composé, masque appliqué).
    private func plainSource(_ item: StackItem, _ stack: LayerStack) -> TiledLayer {
        if let layer = item.layer, item.mask == nil { return layer }
        var hasher = Hasher()
        content(item, stack, &hasher)
        return proxy("source:\(item.id)", signature: hasher.finalize(), tiles: occupied(item, stack), stack: stack) { coord, space in
            LayerCompositor.sourceTile(of: item, in: stack, coord: coord, space: space)
        }
    }

    /// Pixels de l'élément limités à l'alpha de sa base d'écrêtage fixe.
    private func clippedSource(_ item: StackItem, base: StackItem, _ stack: LayerStack) -> TiledLayer {
        var hasher = Hasher()
        content(item, stack, &hasher)
        content(base, stack, &hasher)
        let tiles = occupied(item, stack).intersection(occupied(base, stack))
        return proxy("clipped:\(item.id)", signature: hasher.finalize(), tiles: tiles, stack: stack) { coord, space in
            guard var pixels = LayerCompositor.sourceTile(of: item, in: stack, coord: coord, space: space),
                  let clip = LayerCompositor.sourceTile(of: base, in: stack, coord: coord, space: space) else { return nil }
            for i in pixels.indices { pixels[i] *= clip[i].w }
            return pixels
        }
    }

    /// Facteur d'un élément vivant : son masque (canal rouge), multiplié par l'alpha de sa base d'écrêtage fixe ; nil = 1.
    private func factorLayer(_ item: StackItem, clippedTo base: StackItem?, stack: LayerStack) -> TiledLayer? {
        guard let base else { return item.mask }
        var hasher = Hasher()
        if let mask = item.mask {
            hasher.combine(ObjectIdentifier(mask))
            hasher.combine(mask.contentVersion)
        }
        content(base, stack, &hasher)
        var tiles = occupied(base, stack)
        if let mask = item.mask { tiles.formIntersection(mask.storedTiles) }
        let mask = item.mask
        return proxy("factor:\(item.id)", signature: hasher.finalize(), tiles: tiles, stack: stack) { coord, space in
            guard let clip = LayerCompositor.sourceTile(of: base, in: stack, coord: coord, space: space) else { return nil }
            let values = mask.map { $0.isStored(coord) ? $0.tileFloatPixels(coord) : [] }
            if let values, values.isEmpty { return nil }
            var out = [SIMD4<Float>](repeating: .zero, count: clip.count)
            for i in out.indices {
                var f = clip[i].w
                if let values { f *= min(1, max(0, values[i].x)) }
                out[i] = SIMD4<Float>(repeating: f)
            }
            return out
        }
    }

    /// Copie aplatie : reprise du cache si la signature est la même, sinon recalculée en parallèle par paquets.
    private func proxy(_ key: String, signature: Int, tiles: Set<TileCoord>, stack: LayerStack,
                       pixels: (TileCoord, BlendSpace) -> [SIMD4<Float>]?) -> TiledLayer {
        used.insert(key)
        if let cached = proxies[key], cached.signature == signature { return cached.layer }
        let layer = TiledLayer(name: key, width: stack.width, height: stack.height, format: .rgba16Float)
        let list = Array(tiles)
        let space = space
        let chunk = 48
        var start = 0
        while start < list.count {
            let slice = Array(list[start..<min(list.count, start + chunk)])
            var results = [[SIMD4<Float>]?](repeating: nil, count: slice.count)
            results.withUnsafeMutableBufferPointer { out in
                DispatchQueue.concurrentPerform(iterations: slice.count) { i in
                    out[i] = pixels(slice[i], space)
                }
            }
            for (i, coord) in slice.enumerated() {
                if let tile = results[i] { layer.replaceTile(coord, withPixels: tile) }
            }
            start += chunk
        }
        proxies[key] = Proxy(signature: signature, layer: layer)
        return layer
    }

    // MARK: - Signatures et tuiles

    /// Contenu de l'élément (pixels, masque, enfants avec leurs propriétés), sans ses propres mode, opacité ni visibilité.
    private func content(_ item: StackItem, _ stack: LayerStack, _ hasher: inout Hasher) {
        hasher.combine(item.id)
        if let layer = item.layer {
            hasher.combine(ObjectIdentifier(layer))
            hasher.combine(layer.contentVersion)
        }
        if let mask = item.mask {
            hasher.combine(ObjectIdentifier(mask))
            hasher.combine(mask.contentVersion)
        } else {
            hasher.combine(0)
        }
        if item.isGroup {
            for child in stack.children(of: item.id) { full(child, stack, &hasher) }
            hasher.combine(-1)
        }
    }

    /// Contenu et propriétés de composition de l'élément.
    private func full(_ item: StackItem, _ stack: LayerStack, _ hasher: inout Hasher) {
        content(item, stack, &hasher)
        hasher.combine(item.isVisible)
        hasher.combine(item.opacity)
        hasher.combine(item.blendMode)
        hasher.combine(item.isClipped)
    }

    /// Tuiles où l'élément peut avoir quelque chose (ses calques et ceux de ses descendants, limitées à son masque).
    private func occupied(_ item: StackItem, _ stack: LayerStack) -> Set<TileCoord> {
        var tiles = Set<TileCoord>(item.layer?.storedTiles ?? [])
        for id in stack.descendants(of: item.id) {
            if let layer = stack.item(id)?.layer { tiles.formUnion(layer.storedTiles) }
        }
        if let mask = item.mask { tiles.formIntersection(mask.storedTiles) }
        return tiles
    }
}
