import Foundation

/// Contenu d'une tuile relevé sans le compresser : un état prêt, ou des pixels en clair (valeur, partagée sans copie)
/// à compresser plus tard, sur n'importe quel fil.
enum TileSnapshot: Sendable {
    case state(TileState)
    case raw([UInt8])

    /// L'état sérialisable (compression LZFSE des pixels en clair).
    var packed: TileState {
        switch self {
        case .state(let state): state
        case .raw(let pixels): .packed(TiledLayer.pack(pixels))
        }
    }
}

/// Deltas d'une opération dont la compression se fait hors du fil principal (fin d'un trait) : les tuiles avant et après
/// sont relevées en clair, compressées en parallèle en arrière-plan. Lever le Pencil ne gèle plus l'affichage le temps de
/// compresser chaque tuile touchée deux fois.
///
/// `wait()` (sur le fil du calque) attend la fin et renvoie les deltas ; les tuiles restées telles quelles gardent alors
/// leur version compressée (rien à recompresser au trait suivant ni à l'enregistrement).
public final class DeferredDeltas: @unchecked Sendable {
    struct Job: Sendable {
        let coord: TileCoord
        let before: TileSnapshot
        let after: TileSnapshot
        /// Version de la tuile juste après l'opération (pour garder sa version compressée si elle n'a pas changé depuis).
        let version: Int
    }

    private let lock = NSLock()
    private let group = DispatchGroup()
    private var result: [TileDelta]?
    private var packed: [(coord: TileCoord, version: Int, data: Data)] = []
    private var adopted = false
    /// Lu et utilisé seulement sur le fil du calque (`wait`).
    private weak var layer: TiledLayer?

    init(layer: TiledLayer, jobs: [Job]) {
        self.layer = layer
        let needsWork = jobs.contains { job in
            if case .raw = job.before { return true }
            if case .raw = job.after { return true }
            return false
        }
        group.enter()
        guard needsWork else {
            finish(Self.compute(jobs))
            return
        }
        DispatchQueue.global(qos: .userInitiated).async { [self] in
            finish(Self.compute(jobs))
        }
    }

    /// Deltas déjà calculés, sans rien attendre.
    public convenience init(ready deltas: [TileDelta]) {
        self.init(layer: nil, ready: deltas)
    }

    private init(layer: TiledLayer?, ready deltas: [TileDelta]) {
        self.layer = layer
        group.enter()
        finish((deltas, []))
    }

    private func finish(_ computed: (deltas: [TileDelta], packed: [(coord: TileCoord, version: Int, data: Data)])) {
        lock.lock()
        result = computed.deltas
        packed = computed.packed
        lock.unlock()
        group.leave()
    }

    /// Vrai si les deltas sont prêts (`wait` ne bloquera pas).
    public var isReady: Bool {
        lock.lock()
        defer { lock.unlock() }
        return result != nil
    }

    /// Les deltas (en attendant la fin de la compression). À appeler sur le fil qui possède le calque.
    public func wait() -> [TileDelta] {
        group.wait()
        lock.lock()
        let deltas = result ?? []
        let keep = adopted ? [] : packed
        adopted = true
        packed = []
        lock.unlock()
        if let layer {
            for tile in keep { layer.adoptPacked(tile.data, at: tile.coord, version: tile.version) }
        }
        return deltas
    }

    /// `body` sur la file principale quand les deltas sont prêts.
    public func notify(_ body: @escaping @Sendable () -> Void) {
        group.notify(queue: .main, execute: body)
    }

    /// Compression en parallèle des tuiles en clair, puis deltas des tuiles réellement modifiées (dans l'ordre des lignes).
    private static func compute(_ jobs: [Job]) -> (deltas: [TileDelta], packed: [(coord: TileCoord, version: Int, data: Data)]) {
        var before = [TileState](repeating: .absent, count: jobs.count)
        var after = [TileState](repeating: .absent, count: jobs.count)
        var unchanged = [Bool](repeating: false, count: jobs.count)
        before.withUnsafeMutableBufferPointer { outBefore in
            after.withUnsafeMutableBufferPointer { outAfter in
                unchanged.withUnsafeMutableBufferPointer { outSame in
                    DispatchQueue.concurrentPerform(iterations: jobs.count) { i in
                        let job = jobs[i]
                        // Mêmes pixels avant et après (trait sans effet sur la tuile) : rien à compresser.
                        if case .raw(let a) = job.before, case .raw(let b) = job.after, a == b {
                            outSame[i] = true
                            return
                        }
                        outBefore[i] = job.before.packed
                        outAfter[i] = job.after.packed
                    }
                }
            }
        }
        var deltas: [TileDelta] = []
        var packed: [(coord: TileCoord, version: Int, data: Data)] = []
        for (i, job) in jobs.enumerated() where !unchanged[i] {
            if case .raw = job.after, case .packed(let d) = after[i] { packed.append((job.coord, job.version, d)) }
            guard before[i] != after[i] else { continue }
            deltas.append(TileDelta(coord: job.coord, before: before[i], after: after[i]))
        }
        deltas.sort { ($0.coord.y, $0.coord.x) < ($1.coord.y, $1.coord.x) }
        return (deltas, packed)
    }
}
