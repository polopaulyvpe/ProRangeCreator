import Foundation
import PRCore
import simd

/// Une cellule d'un calque image par image : un dessin exposé de `start` à `start + duration - 1`.
public struct Cel: Identifiable {
    public let id: UUID
    public var start: Int
    public var duration: Int
    public var layer: TiledLayer

    public init(id: UUID = UUID(), start: Int, duration: Int = 1, layer: TiledLayer) {
        self.id = id
        self.start = start
        self.duration = max(1, duration)
        self.layer = layer
    }

    public var end: Int { start + duration - 1 }
    public func covers(_ frame: Int) -> Bool { frame >= start && frame <= end }
}

/// Animation d'un élément de la pile. Valeur (comme `StackItem`) : un instantané de structure la garde avec l'historique.
///
/// L'élément affiche, à chaque image, un calque choisi par `FrameEvaluator` : la cellule exposée, une lumière
/// rastérisée pour l'image, ou une copie tournée (lacet animé). `base` est le calque propre de l'élément.
public struct ItemAnimation {
    /// Calque de l'élément hors cellule (contenu d'un calque animé par ses pistes ; vide pour l'image par image).
    public var base: TiledLayer?
    /// Cellules triées par début ; vide = pas d'image par image.
    public var cels: [Cel] = []
    public var opacity = Track<Double>()
    /// 1 = visible, 0 = caché (clés constantes).
    public var visibility = Track<Double>()
    /// Rotation du contenu autour de la verticale, en degrés (nuages qui défilent).
    public var yaw = Track<Double>()
    /// Inclinaison du contenu (degrés, autour de l'axe est-ouest de la vue de face) et roulis (autour de l'axe avant).
    public var pitch = Track<Double>()
    public var roll = Track<Double>()
    public var light = Track<LightSource>()
    public var lightEffect = LightEffect()

    public init(base: TiledLayer?) {
        self.base = base
    }

    public var isFrameByFrame: Bool { !cels.isEmpty }

    /// Plus rien d'animé : l'élément redevient ordinaire.
    public var isEmpty: Bool {
        cels.isEmpty && opacity.isEmpty && visibility.isEmpty && yaw.isEmpty && pitch.isEmpty && roll.isEmpty
            && light.isEmpty && lightEffect.kind == .none
    }

    /// Cellule exposée à une image (la plus récente si plusieurs se chevauchent).
    public func cel(at frame: Int) -> Cel? { cels.last { $0.covers(frame) } }

    public func celIndex(at frame: Int) -> Int? { cels.lastIndex { $0.covers(frame) } }

    /// Cellules avant et après celle de `frame` (pelures d'oignon), les plus proches d'abord.
    public func neighbours(of frame: Int, before: Int, after: Int) -> (previous: [Cel], next: [Cel]) {
        let current = cel(at: frame)
        let previous = cels.filter { $0.end < (current?.start ?? frame) }.sorted { $0.start > $1.start }.prefix(before)
        let next = cels.filter { $0.start > (current?.end ?? frame) }.sorted { $0.start < $1.start }.prefix(after)
        return (Array(previous), Array(next))
    }

    public mutating func sortCels() { cels.sort { $0.start < $1.start } }

    /// Images portant une clé ou un début de cellule (repères de la ligne de temps).
    public var keyFrames: Set<Int> {
        var frames = Set(opacity.frames + visibility.frames + yaw.frames + light.frames)
        frames.formUnion(pitch.frames + roll.frames)
        for cel in cels { frames.insert(cel.start) }
        return frames
    }

    /// Calques sources (enregistrés, historique) : la base et les cellules.
    public var sourceLayers: [TiledLayer] { [base].compactMap { $0 } + cels.map(\.layer) }

    /// Copie indépendante (calques dupliqués) pour Dupliquer.
    public func deepCopy() -> ItemAnimation {
        var copy = self
        copy.base = base?.duplicate()
        copy.cels = cels.map { Cel(start: $0.start, duration: $0.duration, layer: $0.layer.duplicate()) }
        return copy
    }
}

/// Ce que montre un élément animé à une image.
public struct FrameDisplay {
    public var layer: TiledLayer?
    public var opacity: Float?
    public var isVisible: Bool?
    public var light: LightSource?
    /// Le calque montré est calculé (lumière, copie tournée) : on ne peut pas peindre dessus.
    public var isDerived: Bool
}

/// Calcule l'état affiché de la pile à une image. Garde en cache les calques calculés (lumières rastérisées,
/// copies tournées) dans un budget mémoire ; les cellules et la base ne sont jamais copiées.
public final class FrameEvaluator {
    /// Octets maximum des calques calculés gardés en mémoire.
    public var budgetBytes: Int

    private struct Entry {
        var key: Key
        var layer: TiledLayer
        var bytes: Int
        var lastUse: Int
    }

    private enum Key: Equatable {
        case light(item: UUID, light: LightSource)
        case shift(source: UUID, version: Int, pixels: Int)
        /// Rotation (inclinaison, roulis) en dixièmes de degré.
        case rotate(source: UUID, version: Int, pitch: Int, roll: Int)
    }

    private var entries: [Entry] = []
    private var clock = 0
    /// Calques vides des images sans cellule (un par élément, jamais peint : une cellule est créée avant).
    private var blanks: [UUID: TiledLayer] = [:]

    public init(budgetBytes: Int = 640 << 20) {
        self.budgetBytes = budgetBytes
    }

    /// Lumières manquantes au dernier `apply` sans rendu (à rastériser en arrière-plan puis `insertLight`).
    public private(set) var missingLights: [(item: UUID, light: LightSource)] = []

    /// Vide les caches (nouvelle pile, avertissement mémoire).
    public func purge() {
        entries.removeAll()
        blanks.removeAll()
    }

    public var cachedBytes: Int { entries.reduce(0) { $0 + $1.bytes } }

    /// État d'un élément animé à `frame`. `renderLights` : rastérise tout de suite les lumières absentes du cache
    /// (export) ; sinon elles sont notées dans `missingLights` et la plus proche déjà calculée est montrée.
    public func display(of item: StackItem, frame: Int, fps: Int, width: Int, height: Int,
                        renderLights: Bool) -> FrameDisplay? {
        guard let animation = item.animation else { return nil }
        var layer: TiledLayer? = animation.base ?? item.layer
        var derived = false
        if animation.isFrameByFrame {
            if let cel = animation.cel(at: frame) {
                layer = cel.layer
            } else {
                layer = blank(for: item.id, width: width, height: height, format: (animation.base ?? item.layer)?.format ?? .rgba16Float)
            }
        }
        var light: LightSource?
        let baseLight = animation.light.value(at: frame) ?? item.light
        if var current = baseLight, !animation.light.isEmpty || animation.lightEffect.kind != .none {
            current.ev += animation.lightEffect.evOffset(at: Double(frame) / Double(max(1, fps)))
            light = current
            if let cached = lightLayer(item: item.id, light: current) {
                layer = cached
                derived = true
            } else if renderLights {
                let rendered = TiledLayer(name: item.name, width: width, height: height, format: (animation.base ?? item.layer)?.format ?? .rgba16Float)
                LightRasterizer.render(current, into: rendered)
                rendered.packResidentTiles()
                store(.light(item: item.id, light: current), rendered)
                layer = rendered
                derived = true
            } else {
                missingLights.append((item.id, current))
                if let nearest = nearestLightLayer(item: item.id) {
                    layer = nearest
                    derived = true
                }
            }
        }
        let pitchDegrees = animation.pitch.value(at: frame) ?? 0
        let rollDegrees = animation.roll.value(at: frame) ?? 0
        if pitchDegrees != 0 || rollDegrees != 0, let source = layer {
            layer = rotated(source, pitch: pitchDegrees, roll: rollDegrees)
            derived = true
        }
        if let degrees = animation.yaw.value(at: frame), let source = layer {
            let pixels = Self.shiftPixels(degrees: degrees, width: width)
            if pixels != 0 {
                layer = shifted(source, by: pixels)
                derived = true
            }
        }
        let opacity = animation.opacity.value(at: frame).map { Float(min(1, max(0, $0))) }
        let visible = animation.visibility.value(at: frame).map { $0 >= 0.5 }
        return FrameDisplay(layer: layer, opacity: opacity, isVisible: visible, light: light, isDerived: derived)
    }

    /// Applique l'image `frame` à la pile (calques montrés, opacités, visibilités, lumières). Vrai si quelque chose a changé.
    @discardableResult
    public func apply(frame: Int, fps: Int, to stack: LayerStack, renderLights: Bool = false) -> Bool {
        missingLights = []
        var changed = false
        for item in stack.items where item.animation != nil {
            guard let display = display(of: item, frame: frame, fps: fps, width: stack.width, height: stack.height,
                                        renderLights: renderLights) else { continue }
            stack.update(item.id) { current in
                if let layer = display.layer, current.layer !== layer {
                    current.kind = .layer(layer)
                    changed = true
                }
                if let opacity = display.opacity, current.opacity != opacity {
                    current.opacity = opacity
                    changed = true
                }
                if let visible = display.isVisible, current.isVisible != visible {
                    current.isVisible = visible
                    changed = true
                }
                if let light = display.light, current.light != light {
                    current.light = light
                }
                current.displayIsDerived = display.isDerived
            }
        }
        return changed
    }

    /// Pile indépendante montrant l'image `frame` (export en arrière-plan : la pile de l'écran n'est pas touchée).
    public func evaluatedCopy(of stack: LayerStack, frame: Int, fps: Int) -> LayerStack {
        let copy = LayerStack(width: stack.width, height: stack.height, format: stack.format, items: stack.items)
        copy.background = stack.background
        copy.backgroundVisible = stack.backgroundVisible
        apply(frame: frame, fps: fps, to: copy, renderLights: true)
        return copy
    }

    /// Ajoute une lumière rastérisée en arrière-plan.
    public func insertLight(_ layer: TiledLayer, item: UUID, light: LightSource) {
        store(.light(item: item, light: light), layer)
    }

    // MARK: - Caches

    private func lightLayer(item: UUID, light: LightSource) -> TiledLayer? {
        find(.light(item: item, light: light))
    }

    private func nearestLightLayer(item: UUID) -> TiledLayer? {
        var best: Entry?
        for entry in entries {
            if case .light(let id, _) = entry.key, id == item, entry.lastUse > (best?.lastUse ?? -1) { best = entry }
        }
        return best?.layer
    }

    private func find(_ key: Key) -> TiledLayer? {
        guard let i = entries.firstIndex(where: { $0.key == key }) else { return nil }
        clock += 1
        entries[i].lastUse = clock
        return entries[i].layer
    }

    private func store(_ key: Key, _ layer: TiledLayer) {
        clock += 1
        entries.removeAll { $0.key == key }
        entries.append(Entry(key: key, layer: layer, bytes: max(1, layer.residentBytes), lastUse: clock))
        // Éviction des moins récents au-delà du budget (le dernier ajouté reste).
        while cachedBytes > budgetBytes, entries.count > 1,
              let oldest = entries.indices.dropLast().min(by: { entries[$0].lastUse < entries[$1].lastUse }) {
            entries.remove(at: oldest)
        }
    }

    private func blank(for id: UUID, width: Int, height: Int, format: LayerPixelFormat) -> TiledLayer {
        if let layer = blanks[id] { return layer }
        let layer = TiledLayer(name: "Vide", width: width, height: height, format: format)
        blanks[id] = layer
        return layer
    }

    private func rotated(_ source: TiledLayer, pitch: Double, roll: Double) -> TiledLayer {
        let p = Int((pitch * 10).rounded()), r = Int((roll * 10).rounded())
        let key = Key.rotate(source: source.id, version: source.contentVersion, pitch: p, roll: r)
        if let cached = find(key) { return cached }
        let rotation = Self.contentRotation(pitch: Double(p) / 10, roll: Double(r) / 10)
        let layer = Self.rotatedCopy(source, by: rotation)
        layer.packResidentTiles()
        store(key, layer)
        return layer
    }

    /// Rotation du contenu : inclinaison (vers le haut si positive, vue de face) puis roulis, en degrés.
    public static func contentRotation(pitch: Double, roll: Double) -> simd_double3x3 {
        ViewState.rotation(yaw: 0, pitch: pitch * .pi / 180, roll: roll * .pi / 180)
    }

    /// Copie de `source` dont le contenu est tourné par `rotation` (le texel de direction d prend la source en Rᵀ·d,
    /// bilinéaire), tuiles calculées en parallèle. Même résultat que `TiledLayer.rotateContent`.
    public static func rotatedCopy(_ source: TiledLayer, by rotation: simd_double3x3) -> TiledLayer {
        let width = source.width, height = source.height
        let side = TileSize.side
        let result = TiledLayer(name: source.name, width: width, height: source.height, format: source.format)
        let sampler = LayerSampler(source)
        sampler.prefetch(source.storedTiles)
        let inverse = rotation.transpose
        let coords = source.allTileCoords
        var tiles = [[SIMD4<Float>]?](repeating: nil, count: coords.count)
        tiles.withUnsafeMutableBufferPointer { out in
            DispatchQueue.concurrentPerform(iterations: coords.count) { i in
                let reader = sampler.copy()
                let coord = coords[i]
                var pixels = [SIMD4<Float>](repeating: .zero, count: TileSize.pixelCount)
                var any = false
                for y in 0..<side {
                    let gy = coord.y * side + y
                    guard gy < height else { continue }
                    for x in 0..<side {
                        let gx = coord.x * side + x
                        guard gx < width else { continue }
                        let d = inverse * Equirect.direction(x: gx, y: gy, width: width, height: height)
                        let c = reader.sample(direction: d)
                        pixels[y * side + x] = c
                        if c.w > 0 || c.x != 0 { any = true }
                    }
                }
                out[i] = any ? pixels : nil
            }
        }
        for (i, coord) in coords.enumerated() {
            if let pixels = tiles[i] { result.replaceTile(coord, withPixels: pixels) }
        }
        return result
    }

    /// Décalage en pixels (vers la droite) d'une rotation de `degrees` autour de la verticale.
    public static func shiftPixels(degrees: Double, width: Int) -> Int {
        let raw = Int((degrees / 360 * Double(width)).rounded())
        return ((raw % width) + width) % width
    }

    private func shifted(_ source: TiledLayer, by pixels: Int) -> TiledLayer {
        let key = Key.shift(source: source.id, version: source.contentVersion, pixels: pixels)
        if let cached = find(key) { return cached }
        let layer = Self.shift(source, by: pixels)
        layer.packResidentTiles()
        store(key, layer)
        return layer
    }

    /// Copie de `source` tournée autour de la verticale : le contenu se déplace de `pixels` vers la droite (couture comprise).
    public static func shift(_ source: TiledLayer, by pixels: Int) -> TiledLayer {
        let width = source.width
        let side = TileSize.side
        let result = TiledLayer(name: source.name, width: width, height: source.height, format: source.format)
        let shift = ((pixels % width) + width) % width
        let across = source.tilesAcross
        guard shift != 0 else {
            for coord in source.storedTiles { result.restore(source.state(of: coord), at: coord) }
            return result
        }
        // Tuile entière : on déplace les données compressées, sans rien décoder.
        if shift % side == 0 {
            let tiles = shift / side
            for coord in source.storedTiles {
                result.restore(source.state(of: coord), at: TileCoord(x: (coord.x + tiles) % across, y: coord.y))
            }
            return result
        }
        let bpp = source.format.bytesPerPixel
        let rowBytes = side * bpp
        let stored = Set(source.storedTiles)
        var targets = Set<TileCoord>()
        for coord in stored {
            // La tuile source se retrouve à cheval sur deux tuiles de destination.
            let first = (coord.x * side + shift) / side
            targets.insert(TileCoord(x: first % across, y: coord.y))
            targets.insert(TileCoord(x: (first + 1) % across, y: coord.y))
        }
        let list = Array(targets)
        var outputs = [[UInt8]?](repeating: nil, count: list.count)
        outputs.withUnsafeMutableBufferPointer { out in
            DispatchQueue.concurrentPerform(iterations: list.count) { i in
                let coord = list[i]
                // Pixel x de destination ← pixel (x − shift) de la source.
                let startX = coord.x * side
                let sourceStart = ((startX - shift) % width + width) % width
                let leftTile = sourceStart / side
                let offset = sourceStart % side
                let rightTile = (leftTile + 1) % across
                let left = TileCoord(x: leftTile, y: coord.y), right = TileCoord(x: rightTile, y: coord.y)
                let hasLeft = stored.contains(left), hasRight = stored.contains(right)
                guard hasLeft || hasRight else { return }
                let a = hasLeft ? source.tileBytes(left) : [UInt8](repeating: 0, count: source.format.bytesPerTile)
                let b = hasRight ? source.tileBytes(right) : [UInt8](repeating: 0, count: source.format.bytesPerTile)
                var bytes = [UInt8](repeating: 0, count: source.format.bytesPerTile)
                let leftCount = (side - offset) * bpp
                // Chaque ligne : la fin de la ligne de A (à partir de `offset`), puis le début de la ligne de B.
                bytes.withUnsafeMutableBytes { dst in
                    a.withUnsafeBytes { srcA in
                        b.withUnsafeBytes { srcB in
                            for row in 0..<side {
                                let base = row * rowBytes
                                dst.baseAddress!.advanced(by: base)
                                    .copyMemory(from: srcA.baseAddress!.advanced(by: base + offset * bpp), byteCount: leftCount)
                                dst.baseAddress!.advanced(by: base + leftCount)
                                    .copyMemory(from: srcB.baseAddress!.advanced(by: base), byteCount: rowBytes - leftCount)
                            }
                        }
                    }
                }
                out[i] = bytes
            }
        }
        for (i, coord) in list.enumerated() {
            if let bytes = outputs[i] { result.replaceTile(coord, with: bytes) }
        }
        return result
    }
}

/// Pelures d'oignon : dessins des cellules voisines teintés (rouge avant, vert après), plus pâles en s'éloignant.
public enum OnionSkin {
    public static let previousTint: SIMD3<Float> = [1, 0.25, 0.2]
    public static let nextTint: SIMD3<Float> = [0.2, 0.9, 0.35]

    /// Calque RGBA prémultiplié à poser par-dessus la toile, ou nil si aucune cellule voisine n'a de dessin.
    public static func build(previous: [TiledLayer], next: [TiledLayer], width: Int, height: Int,
                             opacity: Float = 0.45) -> TiledLayer? {
        var sources: [(layer: TiledLayer, tint: SIMD3<Float>, weight: Float)] = []
        for (i, layer) in previous.enumerated() { sources.append((layer, previousTint, opacity / Float(i + 1))) }
        for (i, layer) in next.enumerated() { sources.append((layer, nextTint, opacity / Float(i + 1))) }
        var tiles = Set<TileCoord>()
        for source in sources { tiles.formUnion(source.layer.storedTiles) }
        guard !tiles.isEmpty else { return nil }
        let result = TiledLayer(name: "Pelures", width: width, height: height, format: .rgba16Float)
        let list = Array(tiles)
        var outputs = [[SIMD4<Float>]](repeating: [], count: list.count)
        outputs.withUnsafeMutableBufferPointer { out in
            DispatchQueue.concurrentPerform(iterations: list.count) { i in
                var pixels = [SIMD4<Float>](repeating: .zero, count: TileSize.pixelCount)
                // Les plus lointaines d'abord, les plus proches par-dessus.
                for source in sources.reversed() where source.layer.isStored(list[i]) {
                    let src = source.layer.tileFloatPixels(list[i])
                    for p in 0..<TileSize.pixelCount {
                        let a = min(1, src[p].w) * source.weight
                        guard a > 0 else { continue }
                        let tinted = SIMD4<Float>(source.tint.x * a, source.tint.y * a, source.tint.z * a, a)
                        pixels[p] = tinted + pixels[p] * (1 - a)
                    }
                }
                out[i] = pixels
            }
        }
        for (i, coord) in list.enumerated() { result.replaceTile(coord, withPixels: outputs[i]) }
        return result
    }
}
