import Foundation

/// Changement d'une tuile pendant une opération.
public struct TileDelta: Equatable, Sendable {
    public let coord: TileCoord
    public let before: TileState
    public let after: TileState
}

/// Ce que l'historique sait modifier : les pixels des calques et la structure de la pile.
public protocol HistoryTarget: AnyObject {
    func tiledLayer(id: UUID) -> TiledLayer?
    func restoreStructure(_ snapshot: [StackItem])
}

/// Une opération annulable : les deltas de tuiles d'un calque (en mémoire ou déversés sur disque)
/// et, éventuellement, la structure de la pile avant / après (ajout, suppression, fusion, propriétés).
public struct HistoryEntry {
    public let name: String
    public let layerID: UUID
    /// Vide quand l'entrée est déversée (`spillURL` non nil).
    public internal(set) var deltas: [TileDelta]
    public internal(set) var spillURL: URL?
    public let structure: (before: [StackItem], after: [StackItem])?
    /// Deltas d'autres calques modifiés par la même opération (rotation de la sphère…). Jamais déversés.
    public let otherLayers: [(layerID: UUID, deltas: [TileDelta])]

    public init(name: String, layerID: UUID, deltas: [TileDelta], structure: (before: [StackItem], after: [StackItem])? = nil,
                otherLayers: [(layerID: UUID, deltas: [TileDelta])] = []) {
        self.name = name
        self.layerID = layerID
        self.deltas = deltas
        self.structure = structure
        self.otherLayers = otherLayers
        spillURL = nil
    }

    /// Toutes les tuiles touchées, calque par calque (pour rafraîchir l'affichage).
    public var allChanges: [(layerID: UUID, coords: [TileCoord])] {
        [(layerID, deltas.map(\.coord))] + otherLayers.map { ($0.layerID, $0.deltas.map(\.coord)) }
    }

    /// Octets occupés en mémoire (les instantanés de structure ne référencent que des calques existants).
    public var byteSize: Int {
        (deltas + otherLayers.flatMap(\.deltas)).reduce(0) { $0 + $1.before.byteSize + $1.after.byteSize }
    }
    public var isSpilled: Bool { spillURL != nil }
}

/// Adaptateur pour une simple liste de calques, sans structure.
private final class LayerListTarget: HistoryTarget {
    let layers: [TiledLayer]
    init(_ layers: [TiledLayer]) { self.layers = layers }
    func tiledLayer(id: UUID) -> TiledLayer? { layers.first { $0.id == id } }
    func restoreStructure(_ snapshot: [StackItem]) {}
}

/// Annuler / rétablir par deltas de tuiles compressés : exact au bit près, sans rejouer les traits.
/// Plafond réglable (défaut 1 000 pas) ; les entrées anciennes peuvent être déversées sur disque (`spill`).
public final class UndoRedoManager {
    /// Entrées enregistrées (sans celles qui se compressent encore : voir `settleDeferred`).
    public private(set) var entries: [HistoryEntry] = []
    /// Traits dont les deltas se compressent encore (dans l'ordre) : rangés dès qu'ils sont prêts, et au plus tard au
    /// prochain accès à l'historique, qui les attend.
    private var deferred: [(name: String, layerID: UUID, deltas: DeferredDeltas)] = []
    /// Nombre d'entrées appliquées (les suivantes peuvent être rétablies).
    public private(set) var appliedCount = 0
    public var maxSteps: Int {
        didSet { trim() }
    }
    /// Dossier où déverser les entrées anciennes ; sans lui, `spill` ne fait rien.
    public var spillDirectory: URL?

    public init(maxSteps: Int = 1000) {
        self.maxSteps = maxSteps
    }

    deinit {
        for entry in entries { Self.deleteSpill(of: entry) }
    }

    public var canUndo: Bool { appliedCount > 0 || !deferred.isEmpty }
    public var canRedo: Bool { deferred.isEmpty && appliedCount < entries.count }
    /// Octets de l'historique encore en mémoire.
    public var byteSize: Int { entries.reduce(0) { $0 + $1.byteSize } }

    /// Exécute `body` sur `layer` en enregistrant les tuiles touchées. Une opération sans effet n'est pas enregistrée.
    @discardableResult
    public func perform(_ name: String, on layer: TiledLayer, _ body: () -> Void) -> HistoryEntry? {
        layer.beginOperation()
        body()
        let deltas = layer.endOperation()
        guard !deltas.isEmpty else { return nil }
        let entry = HistoryEntry(name: name, layerID: layer.id, deltas: deltas)
        record(entry)
        return entry
    }

    public func record(_ entry: HistoryEntry) {
        settleDeferred()
        for dropped in entries[appliedCount...] { Self.deleteSpill(of: dropped) }
        entries.removeSubrange(appliedCount...)
        entries.append(entry)
        appliedCount = entries.count
        trim()
    }

    @discardableResult
    public func undo(in layers: [TiledLayer]) throws -> HistoryEntry? {
        try undo(in: LayerListTarget(layers))
    }

    @discardableResult
    public func redo(in layers: [TiledLayer]) throws -> HistoryEntry? {
        try redo(in: LayerListTarget(layers))
    }

    /// Annule : pixels d'abord (le calque existe encore), puis structure.
    /// Enregistre une opération dont les deltas se compressent encore (fin de trait) : ce qui pouvait être rétabli ne le
    /// peut plus, l'entrée est rangée quand ses deltas sont prêts (`settleDeferred`). Sans effet sur les pixels : rien.
    public func record(_ name: String, layerID: UUID, deferred deltas: DeferredDeltas) {
        if deferred.isEmpty {
            for dropped in entries[appliedCount...] { Self.deleteSpill(of: dropped) }
            entries.removeSubrange(appliedCount...)
        }
        deferred.append((name, layerID, deltas))
    }

    /// Range les opérations différées, dans l'ordre : toutes (en attendant leur compression), ou seulement celles déjà
    /// prêtes (`waiting` faux). Sur le fil qui possède les calques.
    public func settleDeferred(waiting: Bool = true) {
        while let first = deferred.first, waiting || first.deltas.isReady {
            deferred.removeFirst()
            let deltas = first.deltas.wait()
            guard !deltas.isEmpty else { continue }
            for dropped in entries[appliedCount...] { Self.deleteSpill(of: dropped) }
            entries.removeSubrange(appliedCount...)
            entries.append(HistoryEntry(name: first.name, layerID: first.layerID, deltas: deltas))
            appliedCount = entries.count
            trim()
        }
    }

    @discardableResult
    public func undo(in target: HistoryTarget) throws -> HistoryEntry? {
        settleDeferred()
        guard canUndo else { return nil }
        let entry = entries[appliedCount - 1]
        let deltas = try deltas(of: entry)
        if !deltas.isEmpty {
            guard let layer = target.tiledLayer(id: entry.layerID) else { return nil }
            for delta in deltas { layer.restore(delta.before, at: delta.coord) }
        }
        for other in entry.otherLayers {
            guard let layer = target.tiledLayer(id: other.layerID) else { continue }
            for delta in other.deltas { layer.restore(delta.before, at: delta.coord) }
        }
        if let structure = entry.structure { target.restoreStructure(structure.before) }
        appliedCount -= 1
        return entry
    }

    /// Rétablit : structure d'abord (le calque réapparaît), puis pixels.
    @discardableResult
    public func redo(in target: HistoryTarget) throws -> HistoryEntry? {
        settleDeferred()
        guard canRedo else { return nil }
        let entry = entries[appliedCount]
        if let structure = entry.structure { target.restoreStructure(structure.after) }
        let deltas = try deltas(of: entry)
        if !deltas.isEmpty {
            guard let layer = target.tiledLayer(id: entry.layerID) else { return nil }
            for delta in deltas { layer.restore(delta.after, at: delta.coord) }
        }
        for other in entry.otherLayers {
            guard let layer = target.tiledLayer(id: other.layerID) else { continue }
            for delta in other.deltas { layer.restore(delta.after, at: delta.coord) }
        }
        appliedCount += 1
        return entry
    }

    /// Déverse sur disque toutes les entrées sauf les `keepingRecent` plus proches de l'état courant
    /// (de part et d'autre : à annuler et à rétablir). Renvoie les octets libérés en mémoire.
    @discardableResult
    public func spill(keepingRecent: Int) throws -> Int {
        settleDeferred()
        guard let directory = spillDirectory else { return 0 }
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        let nearby = max(0, appliedCount - keepingRecent)..<min(entries.count, appliedCount + keepingRecent)
        var freed = 0
        for i in entries.indices where !nearby.contains(i) && !entries[i].isSpilled && !entries[i].deltas.isEmpty {
            let url = directory.appendingPathComponent("\(UUID().uuidString).history")
            try DeltaCoder.encode(entries[i].deltas).write(to: url, options: .atomic)
            freed += entries[i].byteSize
            entries[i].deltas = []
            entries[i].spillURL = url
        }
        return freed
    }

    private func deltas(of entry: HistoryEntry) throws -> [TileDelta] {
        guard let url = entry.spillURL else { return entry.deltas }
        return try DeltaCoder.decode(Data(contentsOf: url))
    }

    private func trim() {
        let excess = entries.count - maxSteps
        guard excess > 0 else { return }
        let dropped = min(excess, appliedCount)
        for entry in entries.prefix(dropped) { Self.deleteSpill(of: entry) }
        entries.removeFirst(dropped)
        appliedCount -= dropped
    }

    private static func deleteSpill(of entry: HistoryEntry) {
        if let url = entry.spillURL { try? FileManager.default.removeItem(at: url) }
    }
}

/// Encodage binaire des deltas (petit-boutiste) : `[nombre]` puis, par delta, `[level][x][y][avant][après]`,
/// chaque état étant `[type 0 absent | 1 uniforme | 2 compressé][longueur][octets]`.
enum DeltaCoder {
    enum Failure: Error {
        case truncated
        case unknownKind(UInt8)
    }

    static func encode(_ deltas: [TileDelta]) -> Data {
        var out = Data()
        append(UInt32(deltas.count), to: &out)
        for delta in deltas {
            append(Int32(delta.coord.level), to: &out)
            append(Int32(delta.coord.x), to: &out)
            append(Int32(delta.coord.y), to: &out)
            append(delta.before, to: &out)
            append(delta.after, to: &out)
        }
        return out
    }

    static func decode(_ data: Data) throws -> [TileDelta] {
        var reader = Reader(bytes: [UInt8](data))
        let count = try reader.read(UInt32.self)
        var deltas: [TileDelta] = []
        deltas.reserveCapacity(Int(count))
        for _ in 0..<count {
            let level = Int(try reader.read(Int32.self))
            let x = Int(try reader.read(Int32.self))
            let y = Int(try reader.read(Int32.self))
            let before = try reader.readState()
            let after = try reader.readState()
            deltas.append(TileDelta(coord: TileCoord(level: level, x: x, y: y), before: before, after: after))
        }
        return deltas
    }

    private static func append<T: FixedWidthInteger>(_ value: T, to out: inout Data) {
        withUnsafeBytes(of: value.littleEndian) { out.append(contentsOf: $0) }
    }

    private static func append(_ state: TileState, to out: inout Data) {
        switch state {
        case .absent:
            out.append(0)
            append(UInt32(0), to: &out)
        case .uniform(let d):
            out.append(1)
            append(UInt32(d.count), to: &out)
            out.append(d)
        case .packed(let d):
            out.append(2)
            append(UInt32(d.count), to: &out)
            out.append(d)
        }
    }

    private struct Reader {
        let bytes: [UInt8]
        var offset = 0

        mutating func read<T: FixedWidthInteger>(_: T.Type) throws -> T {
            let size = MemoryLayout<T>.size
            guard offset + size <= bytes.count else { throw Failure.truncated }
            var value: T = 0
            for i in 0..<size { value |= T(truncatingIfNeeded: bytes[offset + i]) << (8 * i) }
            offset += size
            return value
        }

        mutating func readState() throws -> TileState {
            guard offset < bytes.count else { throw Failure.truncated }
            let kind = bytes[offset]
            offset += 1
            let length = Int(try read(UInt32.self))
            guard offset + length <= bytes.count else { throw Failure.truncated }
            let payload = Data(bytes[offset..<(offset + length)])
            offset += length
            switch kind {
            case 0: return .absent
            case 1: return .uniform(payload)
            case 2: return .packed(payload)
            default: throw Failure.unknownKind(kind)
            }
        }
    }
}
