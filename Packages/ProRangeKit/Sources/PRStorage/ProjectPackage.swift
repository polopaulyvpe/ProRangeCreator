import Foundation
import PRCore

/// Paquet de projet `.prrange` (dossier) :
/// `manifest.json`, `layers/{id}/tiles/0/{x}_{y}.tile.lzfse|.uniform` (via `TileStore`), `journal.bin` (timelapse).
public enum ProjectPackage {
    public static let formatVersion = 3

    public struct Manifest: Codable, Sendable, Equatable {
        public var formatVersion: Int
        public var width: Int
        public var height: Int
        public var tileSize: Int
        public var colorSpace: String
        public var createdAt: Date
        public var modifiedAt: Date
        public var layers: [LayerRecord]
        /// Structure de la pile (v2). Absente en v1 : chaque calque est alors un élément racine.
        public var items: [ItemRecord]?
        /// Couleur d'arrière-plan (RGB linéaire) et sa visibilité. Absentes : fond blanc visible.
        public var background: [Float]? = nil
        public var backgroundVisible: Bool? = nil
        /// Regards enregistrés et perspective 360. Absents dans les projets plus anciens.
        public var bookmarks: [ViewBookmark]? = nil
        public var perspective: PerspectiveSettings? = nil
        /// Ligne de temps (v3). Absente : projet sans animation.
        public var timeline: Timeline? = nil
    }

    public struct LayerRecord: Codable, Sendable, Equatable {
        public var id: UUID
        public var name: String
        public var format: LayerPixelFormat
        public var opacity: Float
        public var isVisible: Bool
    }

    public enum Failure: Error, CustomStringConvertible {
        case invalidManifest
        case unsupportedVersion(Int)
        case tileSizeMismatch(Int)
        case noLayers

        public var description: String {
            switch self {
            case .invalidManifest: tr("Manifest invalide ou manquant")
            case .unsupportedVersion(let v): "Version de projet non gérée : \(v)"
            case .tileSizeMismatch(let s): "Taille de tuile du projet (\(s)) différente de celle de l'app (\(TileSize.side))"
            case .noLayers: tr("Projet sans calque")
            }
        }
    }

    public static func journalURL(in package: URL) -> URL { package.appendingPathComponent("journal.bin") }

    /// Fichiers du paquet que l'enregistrement ne produit pas mais doit garder.
    static let preservedFiles = [ProjectLibrary.thumbnailName]

    /// Enregistre les calques tout de suite (relevé puis écriture sur ce fil, voir `snapshot` et `write`).
    public static func save(layers: [TiledLayer], to url: URL, createdAt: Date = Date(), items: [ItemRecord]? = nil,
                            background: SIMD3<Float>? = nil, backgroundVisible: Bool? = nil,
                            bookmarks: [ViewBookmark]? = nil, perspective: PerspectiveSettings? = nil,
                            timeline: Timeline? = nil) throws {
        let content = try snapshot(layers: layers, to: url, createdAt: createdAt, items: items, background: background,
                                   backgroundVisible: backgroundVisible, bookmarks: bookmarks, perspective: perspective,
                                   timeline: timeline)
        let written = try write(content)
        written.adopt(into: layers)
    }

    /// Ce qu'écrit un enregistrement, relevé sur le fil des calques sans rien compresser ni écrire (quelques
    /// millisecondes même pour 30 calques 8K). `write` l'écrit ensuite sur n'importe quel fil, pendant que les calques
    /// continuent de changer : les pixels relevés sont des valeurs (partagées, jamais modifiées sur place).
    public struct Snapshot: Sendable {
        let url: URL
        let manifest: Manifest
        let layers: [LayerContent]

        struct LayerContent: Sendable {
            let id: UUID
            let mark: SavedVersions.Mark
            let tiles: [TileCoord: TileSnapshot]
        }

        /// Paquet où il sera écrit.
        public var destination: URL { url }
    }

    /// Tuiles compressées par un enregistrement (pixels en clair au relevé).
    public struct Written: Sendable {
        let packed: [UUID: [(coord: TileCoord, version: Int, data: Data)]]

        /// Sur le fil des calques : les tuiles inchangées depuis le relevé gardent leur version compressée (moins de
        /// mémoire, rien à recompresser ensuite).
        public func adopt(into layers: [TiledLayer]) {
            for layer in layers {
                for tile in packed[layer.id] ?? [] { layer.adoptPacked(tile.data, at: tile.coord, version: tile.version) }
            }
        }
    }

    public static func snapshot(layers: [TiledLayer], to url: URL, createdAt: Date = Date(), items: [ItemRecord]? = nil,
                                background: SIMD3<Float>? = nil, backgroundVisible: Bool? = nil,
                                bookmarks: [ViewBookmark]? = nil, perspective: PerspectiveSettings? = nil,
                                timeline: Timeline? = nil) throws -> Snapshot {
        guard let first = layers.first else { throw Failure.noLayers }
        let manifest = Manifest(
            formatVersion: formatVersion, width: first.width, height: first.height, tileSize: TileSize.side,
            colorSpace: "linear-display-p3-premultiplied", createdAt: createdAt, modifiedAt: Date(),
            layers: layers.map { LayerRecord(id: $0.id, name: $0.name, format: $0.format, opacity: $0.opacity, isVisible: $0.isVisible) },
            items: items, background: background.map { [$0.x, $0.y, $0.z] }, backgroundVisible: backgroundVisible,
            bookmarks: bookmarks, perspective: perspective, timeline: timeline)
        let contents = layers.map { layer in
            Snapshot.LayerContent(id: layer.id, mark: SavedVersions.Mark(layer), tiles: layer.snapshotTiles())
        }
        return Snapshot(url: url, manifest: manifest, layers: contents)
    }

    /// Écrit un relevé (sur n'importe quel fil ; deux écritures d'un même paquet jamais en même temps). Écrit dans un
    /// dossier temporaire puis remplace l'ancien paquet (le journal et la vignette sont conservés).
    @discardableResult
    public static func write(_ snapshot: Snapshot) throws -> Written {
        let url = snapshot.url
        let fm = FileManager.default
        let staging = url.deletingLastPathComponent().appendingPathComponent(".\(url.lastPathComponent).saving")
        if fm.fileExists(atPath: staging.path) { try fm.removeItem(at: staging) }
        try fm.createDirectory(at: staging, withIntermediateDirectories: true)

        // Enregistrement incrémental : un calque déjà enregistré dans ce paquet est recopié (clone APFS, instantané) ;
        // s'il a changé depuis, seules ses tuiles modifiées sont réécrites (ou supprimées). Un trait sur un calque de
        // 300 tuiles n'écrit plus que les quelques tuiles qu'il a touchées. Les versions d'avant sont lues ici, au moment
        // d'écrire : l'enregistrement précédent est fini (écritures l'une après l'autre).
        let previous = SavedVersions.shared.versions(for: url)
        var saved: [UUID: SavedVersions.Mark] = [:]
        var packed: [UUID: [(coord: TileCoord, version: Int, data: Data)]] = [:]
        try fm.createDirectory(at: staging.appendingPathComponent("layers"), withIntermediateDirectories: true)
        for layer in snapshot.layers {
            let mark = layer.mark
            let destination = staging.appendingPathComponent("layers/\(layer.id.uuidString)")
            let old = url.appendingPathComponent("layers/\(layer.id.uuidString)")
            saved[layer.id] = mark
            if let before = previous[layer.id], before.token == mark.token, fm.fileExists(atPath: old.path) {
                do {
                    try fm.copyItem(at: old, to: destination)
                    if before.version != mark.version {
                        let changed = mark.tiles.compactMap { coord, version in before.tiles[coord] == version ? nil : coord }
                        let removed = before.tiles.keys.filter { mark.tiles[$0] == nil }
                        packed[layer.id] = try writeTiles(of: layer, changed + removed, to: TileStore(baseURL: destination))
                    }
                    continue
                } catch {
                    try? fm.removeItem(at: destination)
                }
            }
            packed[layer.id] = try writeTiles(of: layer, Array(layer.tiles.keys), to: TileStore(baseURL: destination))
        }
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.prettyPrinted, .sortedKeys]
        encoder.dateEncodingStrategy = .iso8601
        try encoder.encode(snapshot.manifest).write(to: staging.appendingPathComponent("manifest.json"), options: .atomic)

        if fm.fileExists(atPath: journalURL(in: url).path) {
            try fm.copyItem(at: journalURL(in: url), to: journalURL(in: staging))
        }
        // Vignette de la galerie, écrite par l'app à côté : gardée (sinon chaque enregistrement l'effaçait, et la galerie
        // restait sans image si la nouvelle n'était pas encore écrite ou n'avait pas pu l'être).
        for name in preservedFiles {
            let old = url.appendingPathComponent(name)
            if fm.fileExists(atPath: old.path) { try? fm.copyItem(at: old, to: staging.appendingPathComponent(name)) }
        }
        if fm.fileExists(atPath: url.path) {
            _ = try fm.replaceItemAt(url, withItemAt: staging)
        } else {
            try fm.moveItem(at: staging, to: url)
        }
        SavedVersions.shared.set(saved, for: url)
        return Written(packed: packed)
    }

    /// Compression (des tuiles relevées en clair) et écriture de ces tuiles en parallèle, un fichier par tuile ; une
    /// tuile absente supprime son fichier. Renvoie les tuiles compressées ici.
    private static func writeTiles(of layer: Snapshot.LayerContent, _ coords: [TileCoord],
                                   to store: TileStore) throws -> [(coord: TileCoord, version: Int, data: Data)] {
        let failure = ErrorBox()
        var fresh = [Data?](repeating: nil, count: coords.count)
        fresh.withUnsafeMutableBufferPointer { out in
            DispatchQueue.concurrentPerform(iterations: coords.count) { i in
                let content = layer.tiles[coords[i]] ?? .state(.absent)
                let state = content.packed
                if case .raw = content, case .packed(let d) = state { out[i] = d }
                do {
                    try store.write(state, at: coords[i])
                } catch {
                    failure.set(error)
                }
            }
        }
        if let error = failure.error { throw error }
        var result: [(coord: TileCoord, version: Int, data: Data)] = []
        for (i, coord) in coords.enumerated() {
            if let data = fresh[i], let version = layer.mark.tiles[coord] { result.append((coord, version, data)) }
        }
        return result
    }

    public static func load(from url: URL) throws -> (manifest: Manifest, layers: [TiledLayer]) {
        let decoder = JSONDecoder()
        decoder.dateDecodingStrategy = .iso8601
        guard let data = try? Data(contentsOf: url.appendingPathComponent("manifest.json")),
              let manifest = try? decoder.decode(Manifest.self, from: data) else { throw Failure.invalidManifest }
        guard (1...formatVersion).contains(manifest.formatVersion) else { throw Failure.unsupportedVersion(manifest.formatVersion) }
        guard manifest.tileSize == TileSize.side else { throw Failure.tileSizeMismatch(manifest.tileSize) }

        let layers = try manifest.layers.map { record -> TiledLayer in
            let layer = TiledLayer(id: record.id, name: record.name, width: manifest.width, height: manifest.height, format: record.format)
            layer.opacity = record.opacity
            layer.isVisible = record.isVisible
            let store = try TileStore(baseURL: url.appendingPathComponent("layers/\(record.id.uuidString)"))
            // Lecture et validation des tuiles en parallèle, puis rangement dans le calque sur le fil courant.
            let coords = store.list(level: 0)
            var states = [TileState](repeating: .absent, count: coords.count)
            let failure = ErrorBox()
            let bytesPerTile = record.format.bytesPerTile
            states.withUnsafeMutableBufferPointer { out in
                DispatchQueue.concurrentPerform(iterations: coords.count) { i in
                    do {
                        let state = try store.read(coords[i])
                        if case .packed(let d) = state {
                            // Valide la tuile dès le chargement, pour ne jamais échouer plus tard en pleine peinture.
                            _ = try TileCodec.decompress(d, expectedSize: bytesPerTile)
                        }
                        out[i] = state
                    } catch {
                        failure.set(error)
                    }
                }
            }
            if let error = failure.error { throw error }
            for (coord, state) in zip(coords, states) { layer.restore(state, at: coord) }
            return layer
        }
        // Les calques lus sont identiques au disque : le prochain enregistrement peut les recopier tels quels.
        SavedVersions.shared.set(Dictionary(layers.map { ($0.id, SavedVersions.Mark($0)) }, uniquingKeysWith: { a, _ in a }), for: url)
        return (manifest, layers)
    }

    /// Un élément de la pile dans le manifest v2.
    public struct ItemRecord: Codable, Sendable, Equatable {
        public var id: UUID
        public var isGroup: Bool
        public var name: String
        public var opacity: Float
        public var isVisible: Bool
        public var blendMode: BlendMode
        public var alphaLock: Bool
        public var isClipped: Bool
        public var parent: UUID?
        public var layerID: UUID?
        public var maskID: UUID?
        /// Absents dans les projets plus anciens : faux.
        public var isLocked: Bool? = nil
        public var isReference: Bool? = nil
        public var isCollapsed: Bool? = nil
        /// Source de lumière modifiable du calque (absente : calque de pixels ordinaire).
        public var light: LightSource? = nil
        /// Animation de l'élément (v3) : `layerID` est alors sa base.
        public var animation: AnimationRecord? = nil
    }

    /// Enregistre une pile complète (calques, masques, groupes, propriétés, animation).
    public static func save(stack: LayerStack, to url: URL, createdAt: Date = Date(), bookmarks: [ViewBookmark]? = nil,
                            perspective: PerspectiveSettings? = nil, timeline: Timeline? = nil) throws {
        let content = try snapshot(stack: stack, to: url, createdAt: createdAt, bookmarks: bookmarks, perspective: perspective,
                                   timeline: timeline)
        let written = try write(content)
        written.adopt(into: stack.sourceTiledLayers)
    }

    /// Relevé d'une pile complète (voir `Snapshot`), à écrire avec `write`.
    public static func snapshot(stack: LayerStack, to url: URL, createdAt: Date = Date(), bookmarks: [ViewBookmark]? = nil,
                                perspective: PerspectiveSettings? = nil, timeline: Timeline? = nil) throws -> Snapshot {
        let records = stack.items.map { item in
            // Élément animé : sa base est enregistrée à la place du calque montré (cellule, lumière calculée…).
            let layerID = item.animation.map { $0.base?.id } ?? item.layer?.id
            return ItemRecord(id: item.id, isGroup: item.isGroup, name: item.name, opacity: item.opacity, isVisible: item.isVisible,
                              blendMode: item.blendMode, alphaLock: item.alphaLock, isClipped: item.isClipped, parent: item.parent,
                              layerID: layerID, maskID: item.mask?.id, isLocked: item.isLocked, isReference: item.isReference,
                              isCollapsed: item.isCollapsed, light: item.light, animation: item.animation.map(AnimationRecord.init))
        }
        return try snapshot(layers: stack.sourceTiledLayers, to: url, createdAt: createdAt, items: records,
                            background: stack.background, backgroundVisible: stack.backgroundVisible,
                            bookmarks: bookmarks, perspective: perspective, timeline: timeline)
    }

    /// Ouvre une pile (v2, v3), ou construit une pile plate à partir des calques d'un projet v1.
    /// Les éléments animés montrent leur base : appliquer ensuite l'image courante (`FrameEvaluator`).
    public static func loadStack(from url: URL) throws -> (manifest: Manifest, stack: LayerStack) {
        let (manifest, layers) = try load(from: url)
        guard let first = layers.first else { throw Failure.noLayers }
        let byID = Dictionary(layers.map { ($0.id, $0) }, uniquingKeysWith: { a, _ in a })
        let items: [StackItem]
        if let records = manifest.items {
            items = try records.map { record in
                let kind: StackItem.Kind
                var animation = try record.animation.map { try $0.animation(layers: byID) }
                if record.isGroup {
                    kind = .group
                } else if let id = record.layerID, let layer = byID[id] {
                    kind = .layer(layer)
                } else if let cel = animation?.cels.first {
                    // Image par image sans base enregistrée : on montre la première cellule.
                    kind = .layer(cel.layer)
                } else {
                    throw Failure.invalidManifest
                }
                if animation != nil, animation?.base == nil, let id = record.layerID { animation?.base = byID[id] }
                var item = StackItem(id: record.id, kind: kind, name: record.name, parent: record.parent)
                item.opacity = record.opacity
                item.isVisible = record.isVisible
                item.blendMode = record.blendMode
                item.alphaLock = record.alphaLock
                item.isClipped = record.isClipped
                item.mask = record.maskID.flatMap { byID[$0] }
                item.isLocked = record.isLocked ?? false
                item.isReference = record.isReference ?? false
                item.isCollapsed = record.isCollapsed ?? false
                item.light = record.light
                item.animation = animation
                return item
            }
        } else {
            items = layers.map { layer in
                var item = StackItem(kind: .layer(layer), name: layer.name)
                item.opacity = layer.opacity
                item.isVisible = layer.isVisible
                return item
            }
        }
        let stack = LayerStack(width: manifest.width, height: manifest.height, format: first.format, items: items)
        if let b = manifest.background, b.count == 3 { stack.background = [b[0], b[1], b[2]] }
        stack.backgroundVisible = manifest.backgroundVisible ?? true
        return (manifest, stack)
    }

    /// Animation d'un élément dans le manifest v3.
    public struct AnimationRecord: Codable, Sendable, Equatable {
        public struct CelRecord: Codable, Sendable, Equatable {
            public var id: UUID
            public var start: Int
            public var duration: Int
            public var layerID: UUID
        }

        public var baseID: UUID?
        public var cels: [CelRecord]
        public var opacity: Track<Double>
        public var visibility: Track<Double>
        public var yaw: Track<Double>
        /// Absents des projets d'avant la rotation complète.
        public var pitch: Track<Double>?
        public var roll: Track<Double>?
        public var light: Track<LightSource>
        public var lightEffect: LightEffect

        public init(_ animation: ItemAnimation) {
            baseID = animation.base?.id
            cels = animation.cels.map { CelRecord(id: $0.id, start: $0.start, duration: $0.duration, layerID: $0.layer.id) }
            opacity = animation.opacity
            visibility = animation.visibility
            yaw = animation.yaw
            pitch = animation.pitch.isEmpty ? nil : animation.pitch
            roll = animation.roll.isEmpty ? nil : animation.roll
            light = animation.light
            lightEffect = animation.lightEffect
        }

        func animation(layers: [UUID: TiledLayer]) throws -> ItemAnimation {
            var result = ItemAnimation(base: baseID.flatMap { layers[$0] })
            result.cels = try cels.map { record in
                guard let layer = layers[record.layerID] else { throw Failure.invalidManifest }
                return Cel(id: record.id, start: record.start, duration: record.duration, layer: layer)
            }
            result.sortCels()
            result.opacity = opacity
            result.visibility = visibility
            result.yaw = yaw
            result.pitch = pitch ?? Track()
            result.roll = roll ?? Track()
            result.light = light
            result.lightEffect = lightEffect
            return result
        }
    }
}

/// Première erreur levée par des itérations parallèles.
final class ErrorBox: @unchecked Sendable {
    private let lock = NSLock()
    private(set) var error: (any Error)?

    func set(_ error: any Error) {
        lock.lock()
        if self.error == nil { self.error = error }
        lock.unlock()
    }
}

/// Versions des calques au dernier enregistrement de chaque paquet (enregistrement incrémental).
public final class SavedVersions: @unchecked Sendable {
    public struct Mark: Equatable, Sendable {
        public var token: UUID
        public var version: Int
        /// Version de chaque tuile à cet enregistrement (tuiles à réécrire au suivant).
        public var tiles: [TileCoord: Int]

        public init(_ layer: TiledLayer) {
            token = layer.instanceToken
            version = layer.contentVersion
            tiles = layer.tileVersions
        }
    }

    public static let shared = SavedVersions()
    private let lock = NSLock()
    private var byPackage: [String: [UUID: Mark]] = [:]

    func versions(for url: URL) -> [UUID: Mark] {
        lock.lock()
        defer { lock.unlock() }
        return byPackage[url.standardizedFileURL.path] ?? [:]
    }

    func set(_ marks: [UUID: Mark], for url: URL) {
        lock.lock()
        byPackage[url.standardizedFileURL.path] = marks
        lock.unlock()
    }

    /// Oublie un paquet (renommé, supprimé) : son prochain enregistrement réécrit tout.
    public func forget(_ url: URL) {
        lock.lock()
        byPackage[url.standardizedFileURL.path] = nil
        lock.unlock()
    }
}
