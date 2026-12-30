import Foundation
import PRCore

/// Calque équirectangulaire en tuiles éparses.
/// - Une tuile jamais peinte n'existe pas ; une tuile uniforme ne garde qu'un pixel.
/// - Les tuiles inactives peuvent être recompressées en mémoire (`compact`) ou déversées sur disque (`spill`).
/// - Toute écriture passe par `takePixels` / `putPixels`, qui enregistrent l'état d'avant pour l'historique.
/// Pas thread-safe : un calque appartient à un seul contexte d'exécution.
public final class TiledLayer {
    public let id: UUID
    public var name: String
    public let width: Int
    public let height: Int
    public let format: LayerPixelFormat
    public let geometry: EquirectGeometry
    public var opacity: Float = 1
    public var isVisible = true
    /// Dossier où déverser les tuiles inactives ; sans lui, `spill` ne fait rien.
    public var spillStore: TileStore?

    private enum Content {
        case uniform(Data)
        case pixels([UInt8])
        case packed(Data)
        /// Compressée dans `spillStore`, plus rien en mémoire.
        case spilled
    }

    private var tiles: [TileCoord: Content] = [:]
    /// Change à chaque écriture de tuile (vignettes et caches à refaire seulement pour les calques modifiés).
    public private(set) var contentVersion = 0
    /// Version de chaque tuile stockée (`contentVersion` à sa dernière écriture) : l'enregistrement d'un calque modifié
    /// ne réécrit que les tuiles changées depuis le précédent.
    public private(set) var tileVersions: [TileCoord: Int] = [:]
    /// Identité de cet objet (différente pour deux chargements d'un même calque) : sert à l'enregistrement incrémental.
    public let instanceToken = UUID()
    /// États d'avant des tuiles touchées pendant l'opération en cours.
    private var recording: [TileCoord: TileState]?

    public init(id: UUID = UUID(), name: String, width: Int, height: Int, format: LayerPixelFormat = .rgba16Float) {
        self.id = id
        self.name = name
        self.width = width
        self.height = height
        self.format = format
        geometry = EquirectGeometry(width: width, height: height)
    }

    public var tilesAcross: Int { (width + TileSize.side - 1) / TileSize.side }
    public var tilesDown: Int { (height + TileSize.side - 1) / TileSize.side }

    /// Toutes les coordonnées de tuiles de la toile.
    public var allTileCoords: [TileCoord] {
        (0..<tilesDown).flatMap { ty in (0..<tilesAcross).map { TileCoord(x: $0, y: ty) } }
    }

    /// Tuiles réellement stockées (les autres sont transparentes).
    public var storedTiles: [TileCoord] { Array(tiles.keys) }

    /// Octets occupés en mémoire par les pixels de ce calque.
    public var residentBytes: Int {
        tiles.values.reduce(0) { sum, content in
            switch content {
            case .uniform(let d), .packed(let d): sum + d.count
            case .pixels(let p): sum + p.count
            case .spilled: sum
            }
        }
    }

    /// Nombre de tuiles actuellement sur disque.
    public var spilledTileCount: Int {
        tiles.values.reduce(0) { sum, content in
            if case .spilled = content { return sum + 1 }
            return sum
        }
    }

    // MARK: - Lecture

    public func pixel(x: Int, y: Int) -> SIMD4<Float> {
        let coord = TileCoord.containing(x: x, y: y)
        let index = (y % TileSize.side) * TileSize.side + (x % TileSize.side)
        switch tiles[coord] {
        case nil:
            return .zero
        case .uniform(let d):
            return d.withUnsafeBytes { Self.read($0.baseAddress!, 0, format) }
        case .pixels(let p):
            return p.withUnsafeBytes { Self.read($0.baseAddress!, index, format) }
        case .packed, .spilled:
            // Lecture répétée probable : on garde la tuile décompressée (même contenu, pas d'historique).
            let p = Self.unpack(packedData(coord), format: format)
            setContent(.pixels(p), at: coord)
            return p.withUnsafeBytes { Self.read($0.baseAddress!, index, format) }
        }
    }

    /// Vignette (un point par case) : chaque tuile compressée est lue une fois (en parallèle) et n'est pas gardée
    /// décompressée.
    public func thumbnail(width w: Int, height h: Int) -> [SIMD4<Float>] {
        let side = TileSize.side
        var out = [SIMD4<Float>](repeating: .zero, count: w * h)
        var samples: [TileCoord: [(out: Int, index: Int)]] = [:]
        for ty in 0..<h {
            let y = min(height - 1, Int((Double(ty) + 0.5) / Double(h) * Double(height)))
            for tx in 0..<w {
                let x = min(width - 1, Int((Double(tx) + 0.5) / Double(w) * Double(width)))
                samples[TileCoord.containing(x: x, y: y), default: []].append((ty * w + tx, (y % side) * side + x % side))
            }
        }
        let format = format
        var packedCoords: [TileCoord] = []
        for (coord, points) in samples {
            switch tiles[coord] {
            case nil:
                continue
            case .uniform(let d):
                let value = d.withUnsafeBytes { Self.read($0.baseAddress!, 0, format) }
                for point in points { out[point.out] = value }
            case .pixels(let p):
                p.withUnsafeBytes { raw in for point in points { out[point.out] = Self.read(raw.baseAddress!, point.index, format) } }
            case .packed, .spilled:
                packedCoords.append(coord)
            }
        }
        // Tuiles compressées (toutes, après un enregistrement) : décodées en parallèle par paquets (mémoire bornée),
        // lecture seule du calque.
        var start = 0
        while start < packedCoords.count {
            let chunk = Array(packedCoords[start..<min(packedCoords.count, start + 32)])
            start += 32
            var unpacked = [[UInt8]](repeating: [], count: chunk.count)
            unpacked.withUnsafeMutableBufferPointer { slots in
                DispatchQueue.concurrentPerform(iterations: chunk.count) { i in
                    slots[i] = Self.unpack(packedData(chunk[i]), format: format)
                }
            }
            for (coord, pixels) in zip(chunk, unpacked) {
                guard let points = samples[coord] else { continue }
                pixels.withUnsafeBytes { raw in for point in points { out[point.out] = Self.read(raw.baseAddress!, point.index, format) } }
            }
        }
        return out
    }

    /// Pixels bruts d'une tuile, dans le format du calque (zéros si absente).
    public func tileBytes(_ coord: TileCoord) -> [UInt8] {
        switch tiles[coord] {
        case nil: [UInt8](repeating: 0, count: format.bytesPerTile)
        case .uniform(let d): Self.repeated(d)
        case .pixels(let p): p
        case .packed, .spilled: Self.unpack(packedData(coord), format: format)
        }
    }

    /// Copie indépendante (mêmes pixels, nouvel identifiant), sans historique ni déversement.
    public func duplicate(name: String? = nil) -> TiledLayer {
        let copy = TiledLayer(name: name ?? self.name, width: width, height: height, format: format)
        copy.opacity = opacity
        copy.isVisible = isVisible
        // Contenus repris tels quels (pixels et données partagés jusqu'à la première écriture) : rien n'est compressé.
        for (coord, content) in tiles {
            if case .spilled = content {
                copy.setContent(.packed(packedData(coord)), at: coord)
            } else {
                copy.setContent(content, at: coord)
            }
        }
        return copy
    }

    /// Vrai si la tuile existe (sinon elle est transparente).
    public func isStored(_ coord: TileCoord) -> Bool { tiles[coord] != nil }

    /// Couleur d'une tuile d'une seule couleur (remplissage, fond), lue sans rien décompresser ; nil sinon.
    public func uniformPixel(at coord: TileCoord) -> SIMD4<Float>? {
        guard case .uniform(let d)? = tiles[coord] else { return nil }
        let format = format
        return d.withUnsafeBytes { Self.read($0.baseAddress!, 0, format) }
    }

    /// Pixels d'une tuile décodés en RGBA linéaire prémultiplié (ligne par ligne, `TileSize.side` de large).
    public func tileFloatPixels(_ coord: TileCoord) -> [SIMD4<Float>] {
        let bytes = tileBytes(coord)
        let format = format
        return bytes.withUnsafeBytes { raw in
            (0..<TileSize.pixelCount).map { Self.read(raw.baseAddress!, $0, format) }
        }
    }

    /// État sérialisable d'une tuile.
    public func state(of coord: TileCoord) -> TileState {
        switch tiles[coord] {
        case nil: .absent
        case .uniform(let d): .uniform(d)
        case .pixels(let p): .packed(Self.pack(p))
        case .packed, .spilled: .packed(packedData(coord))
        }
    }

    /// Remet une tuile dans un état donné, sans l'enregistrer dans l'historique (annulation, chargement).
    public func restore(_ state: TileState, at coord: TileCoord) {
        switch state {
        case .absent: setContent(nil, at: coord)
        case .uniform(let d): setContent(.uniform(d), at: coord)
        case .packed(let d): setContent(.packed(d), at: coord)
        }
    }

    /// Déverse sur disque les tuiles compressibles hors de `keep`. Renvoie les octets libérés en mémoire.
    @discardableResult
    public func spill(keeping keep: Set<TileCoord> = []) throws -> Int {
        guard let store = spillStore else { return 0 }
        var freed = 0
        for (coord, content) in tiles where !keep.contains(coord) {
            let data: Data
            switch content {
            case .pixels(let p):
                data = Self.pack(p)
                freed += p.count
            case .packed(let d):
                data = d
                freed += d.count
            case .uniform, .spilled:
                continue // un pixel ne vaut pas un fichier
            }
            try store.write(.packed(data), at: coord)
            tiles[coord] = .spilled
        }
        return freed
    }

    /// Supprime tous les fichiers déversés (après les avoir rechargés en mémoire compressée).
    public func unspillAll() {
        for (coord, content) in tiles {
            if case .spilled = content { setContent(.packed(packedData(coord)), at: coord) }
        }
    }

    // MARK: - Écriture

    /// Peint un dab sphérique. `selection` (valeurs par tuile, nil = rien de sélectionné) limite la couverture.
    /// Renvoie les tuiles modifiées.
    @discardableResult
    public func stamp(_ dab: SphericalDab, space: BlendSpace = .perceptual, alphaLock: Bool = false,
                      selection: ((TileCoord) -> [Float]?)? = nil) -> Set<TileCoord> {
        let evaluator = DabEvaluator(dab, pixelAngle: geometry.pixelAngle)
        let span = evaluator.span(in: geometry)
        let side = TileSize.side
        var touched = Set<TileCoord>()
        for columns in span.columns {
            for ty in (span.rows.lowerBound / side)...(span.rows.upperBound / side) {
                for tx in (columns.lowerBound / side)...(columns.upperBound / side) {
                    let xs = max(columns.lowerBound, tx * side)...min(columns.upperBound, tx * side + side - 1)
                    let ys = max(span.rows.lowerBound, ty * side)...min(span.rows.upperBound, ty * side + side - 1)
                    let coord = TileCoord(x: tx, y: ty)
                    var mask: [Float]?
                    if let selection {
                        guard let values = selection(coord) else { continue }
                        mask = values
                    }
                    if stampTile(coord, xs: xs, ys: ys, evaluator: evaluator, space: space, alphaLock: alphaLock, mask: mask) {
                        touched.insert(coord)
                    }
                }
            }
        }
        return touched
    }

    /// Ajoute un dab au trait en cours : sa couverture s'accumule dans le masque du trait (`buffer`), puis les texels touchés
    /// sont recalculés depuis leur état d'avant le trait (voir `StrokeMask`). Même découpage et même sélection que `stamp`.
    @discardableResult
    public func stamp(_ dab: SphericalDab, into buffer: StrokeBuffer, style: StrokeStyle, space: BlendSpace = .perceptual,
                      alphaLock: Bool = false, selection: ((TileCoord) -> [Float]?)? = nil) -> Set<TileCoord> {
        if let medium = MediumStamp(dab, pixelAngle: geometry.pixelAngle) {
            return stampMedium(medium, into: buffer, style: style, space: space, alphaLock: alphaLock, selection: selection)
        }
        let evaluator = DabEvaluator(dab, pixelAngle: geometry.pixelAngle)
        let span = evaluator.span(in: geometry)
        let side = TileSize.side
        var touched = Set<TileCoord>()
        for columns in span.columns {
            for ty in (span.rows.lowerBound / side)...(span.rows.upperBound / side) {
                for tx in (columns.lowerBound / side)...(columns.upperBound / side) {
                    let xs = max(columns.lowerBound, tx * side)...min(columns.upperBound, tx * side + side - 1)
                    let ys = max(span.rows.lowerBound, ty * side)...min(span.rows.upperBound, ty * side + side - 1)
                    let coord = TileCoord(x: tx, y: ty)
                    var mask: [Float]?
                    if let selection {
                        guard let values = selection(coord) else { continue }
                        mask = values
                    }
                    if strokeTile(coord, xs: xs, ys: ys, evaluator: evaluator, buffer: buffer, style: style, space: space,
                                  alphaLock: alphaLock, mask: mask) {
                        touched.insert(coord)
                    }
                }
            }
        }
        return touched
    }

    /// Tampon d'un pinceau à médium (aquarelle, peinture) : même découpage et même sélection que `stamp`.
    private func stampMedium(_ medium: MediumStamp, into buffer: StrokeBuffer, style: StrokeStyle, space: BlendSpace,
                             alphaLock: Bool, selection: ((TileCoord) -> [Float]?)?) -> Set<TileCoord> {
        let span = medium.span(in: geometry)
        let side = TileSize.side
        var touched = Set<TileCoord>()
        for columns in span.columns {
            for ty in (span.rows.lowerBound / side)...(span.rows.upperBound / side) {
                for tx in (columns.lowerBound / side)...(columns.upperBound / side) {
                    let xs = max(columns.lowerBound, tx * side)...min(columns.upperBound, tx * side + side - 1)
                    let ys = max(span.rows.lowerBound, ty * side)...min(span.rows.upperBound, ty * side + side - 1)
                    let coord = TileCoord(x: tx, y: ty)
                    var mask: [Float]?
                    if let selection {
                        guard let values = selection(coord) else { continue }
                        mask = values
                    }
                    if mediumStrokeTile(coord, xs: xs, ys: ys, stamp: medium, buffer: buffer, style: style, space: space,
                                        alphaLock: alphaLock, mask: mask) {
                        touched.insert(coord)
                    }
                }
            }
        }
        return touched
    }

    /// Remet les tuiles du trait en cours dans leur état d'avant le trait et vide son masque (pour le repeindre autrement).
    /// Renvoie les tuiles remises.
    @discardableResult
    public func resetStroke(_ buffer: StrokeBuffer) -> Set<TileCoord> {
        for (coord, bytes) in buffer.originals {
            willModify(coord)
            setContent(nil, at: coord)
            putPixels(bytes, at: coord)
            buffer.masks[coord] = [SIMD4<Float16>](repeating: .zero, count: TileSize.pixelCount)
        }
        return Set(buffer.originals.keys)
    }

    /// Remplace une tuile par des pixels bruts du format du calque (résultat d'un trait peint sur le GPU). Enregistré dans l'historique.
    public func replaceTile(_ coord: TileCoord, with bytes: [UInt8]) {
        precondition(bytes.count == format.bytesPerTile, "taille de tuile invalide")
        willModify(coord)
        setContent(nil, at: coord)
        putPixels(bytes, at: coord)
    }

    /// Remplace une tuile par des pixels RGBA linéaires prémultipliés (encodés dans le format du calque). Enregistré.
    public func replaceTile(_ coord: TileCoord, withPixels pixels: [SIMD4<Float>]) {
        precondition(pixels.count == TileSize.pixelCount, "taille de tuile invalide")
        var bytes = [UInt8](repeating: 0, count: format.bytesPerTile)
        let format = format
        bytes.withUnsafeMutableBytes { raw in
            for i in pixels.indices { Self.write(raw.baseAddress!, i, pixels[i], format) }
        }
        replaceTile(coord, with: bytes)
    }

    /// Remplace une tuile par une seule couleur (RGBA linéaire prémultiplié) : même contenu que `replaceTile(_:withPixels:)`
    /// avec des pixels tous égaux, sans les écrire un à un. Zéro la supprime. Enregistré.
    public func replaceTile(_ coord: TileCoord, withUniform value: SIMD4<Float>) {
        willModify(coord)
        let pixel = Self.encode(value, format: format)
        setContent(pixel.allSatisfy { $0 == 0 } ? nil : .uniform(pixel), at: coord)
    }

    /// Remplit tout le calque d'une valeur (RGB linéaire prémultiplié). Zéro vide le calque.
    public func fill(_ value: SIMD4<Float>) {
        let pixel = Self.encode(value, format: format)
        let isZero = pixel.allSatisfy { $0 == 0 }
        for ty in 0..<tilesDown {
            for tx in 0..<tilesAcross {
                let coord = TileCoord(x: tx, y: ty)
                willModify(coord)
                setContent(isZero ? nil : .uniform(pixel), at: coord)
            }
        }
    }

    /// Recompresse en mémoire les tuiles décompressées, sauf celles de `keep` (zone de travail en cours).
    public func compact(keeping keep: Set<TileCoord> = []) {
        // Compressées en parallèle (lecture seule), rangées ensuite : 30 calques détaillés se compactent sans geler l'app.
        let resident = tiles.compactMap { coord, content -> TileCoord? in
            if case .pixels = content, !keep.contains(coord) { return coord }
            return nil
        }
        guard !resident.isEmpty else { return }
        var packed = [Data](repeating: Data(), count: resident.count)
        packed.withUnsafeMutableBufferPointer { out in
            DispatchQueue.concurrentPerform(iterations: resident.count) { i in
                if case .pixels(let p)? = tiles[resident[i]] { out[i] = Self.pack(p) }
            }
        }
        for (coord, data) in zip(resident, packed) where !data.isEmpty { tiles[coord] = .packed(data) }
    }

    // MARK: - Historique

    /// Commence à enregistrer les tuiles touchées.
    public func beginOperation() {
        precondition(recording == nil, "opération déjà en cours")
        recording = [:]
    }

    /// Termine l'enregistrement et renvoie les deltas (avant/après) des tuiles réellement modifiées.
    public func endOperation() -> [TileDelta] {
        guard let before = recording else { return [] }
        recording = nil
        // États d'après compressés en parallèle (lecture seule du calque) : c'est le coût principal d'une fin de trait.
        let touched = Array(before)
        var after = [TileState](repeating: .absent, count: touched.count)
        after.withUnsafeMutableBufferPointer { out in
            DispatchQueue.concurrentPerform(iterations: touched.count) { i in
                out[i] = state(of: touched[i].key)
            }
        }
        return zip(touched, after)
            .compactMap { entry, new -> TileDelta? in
                entry.value == new ? nil : TileDelta(coord: entry.key, before: entry.value, after: new)
            }
            .sorted { ($0.coord.y, $0.coord.x) < ($1.coord.y, $1.coord.x) }
    }

    /// Remplace plusieurs tuiles d'un coup (fin d'un trait peint sur le GPU) : les états d'avant, nécessaires à
    /// l'annulation, sont compressés en parallèle au lieu d'une tuile après l'autre.
    public func replaceTiles(_ updates: [(coord: TileCoord, bytes: [UInt8])]) {
        recordBeforeStates(updates.map(\.coord))
        for update in updates { replaceTile(update.coord, with: update.bytes) }
    }

    /// Opération en cours : enregistre d'avance, en parallèle, l'état d'avant de ces tuiles (lecture seule du calque). Les
    /// écritures qui suivent n'ont plus rien à compresser. Sans opération en cours, rien.
    public func recordBeforeStates(_ coords: [TileCoord]) {
        guard let recorded = recording else { return }
        let fresh = coords.filter { recorded[$0] == nil }
        guard !fresh.isEmpty else { return }
        var states = [TileState](repeating: .absent, count: fresh.count)
        states.withUnsafeMutableBufferPointer { out in
            DispatchQueue.concurrentPerform(iterations: fresh.count) { i in
                out[i] = state(of: fresh[i])
            }
        }
        for (coord, state) in zip(fresh, states) { recording?[coord] = state }
    }

    /// Compresse les tuiles gardées en clair (après peinture) : moins de mémoire, et un enregistrement qui n'a plus
    /// qu'à écrire des données déjà prêtes. Le contenu ne change pas.
    public func packResidentTiles() {
        let resident = tiles.compactMap { coord, content -> TileCoord? in
            if case .pixels = content { return coord }
            return nil
        }
        guard !resident.isEmpty else { return }
        var packed = [Data](repeating: Data(), count: resident.count)
        packed.withUnsafeMutableBufferPointer { out in
            DispatchQueue.concurrentPerform(iterations: resident.count) { i in
                if case .pixels(let p)? = tiles[resident[i]] { out[i] = Self.pack(p) }
            }
        }
        for (coord, data) in zip(resident, packed) where !data.isEmpty { tiles[coord] = .packed(data) }
    }

    /// Contenu de toutes les tuiles, sans compression (relevé d'un enregistrement écrit ensuite en arrière-plan).
    func snapshotTiles() -> [TileCoord: TileSnapshot] {
        var out: [TileCoord: TileSnapshot] = [:]
        out.reserveCapacity(tiles.count)
        for coord in tiles.keys { out[coord] = snapshot(of: coord) }
        return out
    }

    /// Contenu d'une tuile sans compression (pixels en clair partagés, pas recopiés).
    func snapshot(of coord: TileCoord) -> TileSnapshot {
        switch tiles[coord] {
        case nil: .state(.absent)
        case .uniform(let d): .state(.uniform(d))
        case .pixels(let p): .raw(p)
        case .packed, .spilled: .state(.packed(packedData(coord)))
        }
    }

    /// Comme `replaceTiles` dans sa propre opération, mais les deltas sont compressés hors du fil principal
    /// (`DeferredDeltas`) : fin d'un trait peint sur le GPU. Dans une opération déjà ouverte, les tuiles y sont
    /// enregistrées comme d'habitude (deltas vides ici).
    public func replaceTilesDeferred(_ updates: [(coord: TileCoord, bytes: [UInt8])]) -> DeferredDeltas {
        guard recording == nil else {
            replaceTiles(updates)
            return DeferredDeltas(ready: [])
        }
        let before = updates.map { snapshot(of: $0.coord) }
        for update in updates { replaceTile(update.coord, with: update.bytes) }
        let jobs = zip(updates, before).map { update, old in
            DeferredDeltas.Job(coord: update.coord, before: old, after: snapshot(of: update.coord),
                               version: tileVersions[update.coord] ?? -1)
        }
        return DeferredDeltas(layer: self, jobs: jobs)
    }

    /// Comme `endOperation`, les états d'après étant compressés hors du fil principal (`DeferredDeltas`).
    public func endOperationDeferred() -> DeferredDeltas {
        guard let recorded = recording else { return DeferredDeltas(ready: []) }
        recording = nil
        let jobs = recorded.map { coord, old in
            DeferredDeltas.Job(coord: coord, before: .state(old), after: snapshot(of: coord), version: tileVersions[coord] ?? -1)
        }
        return DeferredDeltas(layer: self, jobs: jobs)
    }

    /// Version compressée d'une tuile en clair, calculée ailleurs (fin de trait, enregistrement) : gardée à la place des
    /// pixels si la tuile n'a pas changé depuis (même contenu, moins de mémoire, plus rien à compresser ensuite).
    func adoptPacked(_ data: Data, at coord: TileCoord, version: Int) {
        guard tileVersions[coord] == version, case .pixels? = tiles[coord] else { return }
        tiles[coord] = .packed(data)
    }

    /// État d'une tuile au début de l'opération en cours (nil si elle n'a pas été touchée).
    func beforeState(of coord: TileCoord) -> TileState? {
        recording?[coord]
    }

    /// Pixels RGBA linéaires d'un état de tuile.
    func decode(_ state: TileState) -> [SIMD4<Float>] {
        let bytes: [UInt8]
        switch state {
        case .absent: return [SIMD4<Float>](repeating: .zero, count: TileSize.pixelCount)
        case .uniform(let d): bytes = Self.repeated(d)
        case .packed(let d): bytes = Self.unpack(d, format: format)
        }
        let format = format
        return bytes.withUnsafeBytes { raw in (0..<TileSize.pixelCount).map { Self.read(raw.baseAddress!, $0, format) } }
    }

    private func willModify(_ coord: TileCoord) {
        guard recording != nil, recording?[coord] == nil else { return }
        recording?[coord] = state(of: coord)
    }

    // MARK: - Tuiles

    private func stampTile(_ coord: TileCoord, xs: ClosedRange<Int>, ys: ClosedRange<Int>, evaluator: DabEvaluator,
                           space: BlendSpace, alphaLock: Bool, mask: [Float]?) -> Bool {
        // Couverture d'abord : une tuile que le dab ne touche pas n'est ni créée ni enregistrée.
        var coverage = [Float](repeating: 0, count: xs.count * ys.count)
        var any = false
        var i = 0
        let side = TileSize.side
        for y in ys {
            for x in xs {
                var a = evaluator.coverage(at: geometry.direction(x: x, y: y))
                if let mask { a *= mask[(y - coord.y * side) * side + (x - coord.x * side)] }
                coverage[i] = a
                if a > 0 { any = true }
                i += 1
            }
        }
        guard any else { return false }

        let format = format
        let dab = evaluator.dab
        var pixels = takePixels(coord)
        pixels.withUnsafeMutableBytes { raw in
            let base = raw.baseAddress!
            var i = 0
            for y in ys {
                let row = (y - coord.y * side) * side
                for x in xs {
                    let a = coverage[i]
                    i += 1
                    if a <= 0 { continue }
                    let index = row + (x - coord.x * side)
                    var p = Self.read(UnsafeRawPointer(base), index, format)
                    SphericalRasterizer.apply(dab, coverage: a, to: &p, space: space, alphaLock: alphaLock)
                    Self.write(base, index, p, format)
                }
            }
        }
        putPixels(pixels, at: coord)
        return true
    }

    private func strokeTile(_ coord: TileCoord, xs: ClosedRange<Int>, ys: ClosedRange<Int>, evaluator: DabEvaluator,
                            buffer: StrokeBuffer, style: StrokeStyle, space: BlendSpace, alphaLock: Bool, mask: [Float]?) -> Bool {
        var coverage = [Float](repeating: 0, count: xs.count * ys.count)
        var ceilings = [Float](repeating: 0, count: xs.count * ys.count)
        var any = false
        var i = 0
        let side = TileSize.side
        for y in ys {
            for x in xs {
                let both = evaluator.coverageAndCeiling(at: geometry.direction(x: x, y: y))
                var a = both.coverage
                var top = both.ceiling
                if let mask {
                    let limit = mask[(y - coord.y * side) * side + (x - coord.x * side)]
                    a *= limit
                    top *= limit
                }
                coverage[i] = a
                ceilings[i] = top
                if a > 0 { any = true }
                i += 1
            }
        }
        guard any else { return false }

        let format = format
        let dab = evaluator.dab
        var pixels = takePixels(coord)
        // Premier passage du trait sur cette tuile : on garde ses pixels d'avant et on ouvre son masque.
        if buffer.originals[coord] == nil {
            buffer.originals[coord] = pixels
            buffer.masks[coord] = [SIMD4<Float16>](repeating: .zero, count: TileSize.pixelCount)
        }
        let original = buffer.originals[coord]!
        var strokeMask = buffer.masks.removeValue(forKey: coord)!
        let varying = style.varyingColor
        var colors = varying ? buffer.colors.removeValue(forKey: coord) ?? [SIMD4<Float16>](repeating: .zero, count: TileSize.pixelCount) : []
        let dabColor = SIMD3<Float>(dab.color.x, dab.color.y, dab.color.z)
        let grainLOD = style.grain?.lod(pixelAngle: geometry.pixelAngle) ?? 0
        original.withUnsafeBytes { source in
            pixels.withUnsafeMutableBytes { raw in
                let base = raw.baseAddress!
                var i = 0
                for y in ys {
                    let row = (y - coord.y * side) * side
                    for x in xs {
                        let a = coverage[i]
                        let ceiling = ceilings[i]
                        i += 1
                        if a <= 0 { continue }
                        let index = row + (x - coord.x * side)
                        var m = StrokeBuffer.widen(strokeMask[index])
                        var texel: SIMD3<Float>?
                        if varying {
                            let c4 = StrokeBuffer.widen(colors[index])
                            var c = SIMD3<Float>(c4.x, c4.y, c4.z)
                            if !dab.secondary {
                                StrokeMask.depositColor(&c, mask: m, coverage: a, opacity: dab.color.w, flow: dab.flow, color: dabColor)
                                let kept = StrokeBuffer.narrow(SIMD4<Float>(c.x, c.y, c.z, 0))
                                colors[index] = kept
                                c = SIMD3<Float>(Float(kept.x), Float(kept.y), Float(kept.z))
                            }
                            texel = c
                        }
                        StrokeMask.accumulate(&m, coverage: a, opacity: dab.color.w, flow: dab.flow, secondary: dab.secondary,
                                              ceiling: ceiling)
                        let stored = StrokeBuffer.narrow(m)
                        strokeMask[index] = stored
                        let before = Self.read(source.baseAddress!, index, format)
                        let alpha: Float
                        if style.watercolor != nil || style.medium != nil {
                            let c4 = varying ? StrokeBuffer.widen(colors[index]) : nil
                            let p = strokePixel(before, mask: StrokeBuffer.widen(stored), color: c4, style: style, x: x, y: y,
                                                wet: buffer.wet, space: space, alphaLock: alphaLock)
                            Self.write(base, index, p, format)
                            continue
                        } else {
                            let g = style.grain.map { $0.value(at: geometry.direction(x: x, y: y), lod: grainLOD) }
                            alpha = StrokeMask.alpha(StrokeBuffer.widen(stored), style: style, grain: g)
                        }
                        let p = StrokeMask.composite(before, alpha: alpha, style: style, space: space, alphaLock: alphaLock, color: texel)
                        Self.write(base, index, p, format)
                    }
                }
            }
        }
        buffer.masks[coord] = strokeMask
        if varying { buffer.colors[coord] = colors }
        putPixels(pixels, at: coord)
        return true
    }

    /// Pixel d'un trait à médium (aquarelle, peinture, graphite) au texel (x, y) : voir `StrokeMask.mediumPixel`.
    private func strokePixel(_ before: SIMD4<Float>, mask m: SIMD4<Float>, color: SIMD4<Float>?, style: StrokeStyle, x: Int, y: Int,
                             wet: WetMap?, space: BlendSpace, alphaLock: Bool) -> SIMD4<Float> {
        let d = geometry.direction(x: x, y: y)
        let wetness = style.medium?.kind == .paint ? (wet?.wetness(x: x, y: y, now: style.clock) ?? 0) : 0
        return StrokeMask.mediumPixel(before, mask: m, color: color, style: style,
                                      at: SIMD3<Float>(Float(d.x), Float(d.y), Float(d.z)), wetness: wetness,
                                      pixel: Float(geometry.pixelAngle), space: space, alphaLock: alphaLock) ?? before
    }

    private func mediumStrokeTile(_ coord: TileCoord, xs: ClosedRange<Int>, ys: ClosedRange<Int>, stamp: MediumStamp,
                                  buffer: StrokeBuffer, style: StrokeStyle, space: BlendSpace, alphaLock: Bool,
                                  mask: [Float]?) -> Bool {
        let side = TileSize.side
        // Couverture d'abord, sur un masque vide (elle n'en dépend pas) : une tuile que le tampon ne touche pas n'est ni
        // créée ni enregistrée.
        var any = false
        search: for y in ys {
            for x in xs {
                let limit = mask?[(y - coord.y * side) * side + (x - coord.x * side)] ?? 1
                if limit <= 0 { continue }
                var m = SIMD4<Float>.zero, c = SIMD4<Float>.zero
                if stamp.apply(at: geometry.direction(x: x, y: y), until: buffer.wet?.until(x: x, y: y) ?? 0, scale: limit,
                               mask: &m, color: &c) {
                    any = true
                    break search
                }
            }
        }
        guard any else { return false }

        let format = format
        var pixels = takePixels(coord)
        if buffer.originals[coord] == nil {
            buffer.originals[coord] = pixels
            buffer.masks[coord] = [SIMD4<Float16>](repeating: .zero, count: TileSize.pixelCount)
        }
        let original = buffer.originals[coord]!
        var strokeMask = buffer.masks.removeValue(forKey: coord)!
        var colors = buffer.colors.removeValue(forKey: coord) ?? [SIMD4<Float16>](repeating: .zero, count: TileSize.pixelCount)
        let varying = style.varyingColor
        original.withUnsafeBytes { source in
            pixels.withUnsafeMutableBytes { raw in
                let base = raw.baseAddress!
                for y in ys {
                    let row = (y - coord.y * side) * side
                    for x in xs {
                        let index = row + (x - coord.x * side)
                        let limit = mask?[index] ?? 1
                        if limit <= 0 { continue }
                        var m = StrokeBuffer.widen(strokeMask[index])
                        var c = StrokeBuffer.widen(colors[index])
                        guard stamp.apply(at: geometry.direction(x: x, y: y), until: buffer.wet?.until(x: x, y: y) ?? 0,
                                          scale: limit, mask: &m, color: &c) else { continue }
                        let stored = StrokeBuffer.narrow(m)
                        strokeMask[index] = stored
                        let kept = StrokeBuffer.narrow(c)
                        colors[index] = kept
                        let before = Self.read(source.baseAddress!, index, format)
                        let texel: SIMD4<Float>? = varying ? StrokeBuffer.widen(kept) : nil
                        let p = strokePixel(before, mask: StrokeBuffer.widen(stored), color: texel, style: style, x: x, y: y,
                                            wet: buffer.wet, space: space, alphaLock: alphaLock)
                        Self.write(base, index, p, format)
                    }
                }
            }
        }
        buffer.masks[coord] = strokeMask
        buffer.colors[coord] = colors
        putPixels(pixels, at: coord)
        return true
    }

    /// Sort une tuile du dictionnaire sous forme de pixels modifiables (copie unique, pas de copie à l'écriture).
    private func takePixels(_ coord: TileCoord) -> [UInt8] {
        willModify(coord)
        switch tiles.removeValue(forKey: coord) {
        case nil: return [UInt8](repeating: 0, count: format.bytesPerTile)
        case .uniform(let d): return Self.repeated(d)
        case .pixels(let p): return p
        case .packed(let d): return Self.unpack(d, format: format)
        case .spilled:
            let p = Self.unpack(readSpilled(coord), format: format)
            try? spillStore?.delete(coord)
            return p
        }
    }

    /// Remplace le contenu d'une tuile en supprimant son fichier déversé s'il y en avait un.
    private func setContent(_ content: Content?, at coord: TileCoord) {
        contentVersion &+= 1
        if case .spilled = tiles[coord] { try? spillStore?.delete(coord) }
        tiles[coord] = content
        tileVersions[coord] = content == nil ? nil : contentVersion
    }

    /// Données compressées d'une tuile `.packed` ou `.spilled`.
    private func packedData(_ coord: TileCoord) -> Data {
        switch tiles[coord] {
        case .packed(let d): d
        case .spilled: readSpilled(coord)
        default: preconditionFailure("tuile \(coord) ni compressée ni déversée")
        }
    }

    private func readSpilled(_ coord: TileCoord) -> Data {
        // Un fichier de déversement illisible veut dire des pixels perdus : on s'arrête net plutôt que de peindre sur du faux.
        guard let store = spillStore, case .packed(let d)? = try? store.read(coord) else {
            fatalError("Tuile déversée \(coord) illisible sur le disque")
        }
        return d
    }

    /// Range une tuile en la normalisant : uniforme → un pixel, transparente → supprimée.
    private func putPixels(_ pixels: [UInt8], at coord: TileCoord) {
        contentVersion &+= 1
        let bpp = format.bytesPerPixel
        let uniform = pixels.withUnsafeBytes { raw -> Bool in
            let base = raw.baseAddress!
            for offset in stride(from: bpp, to: raw.count, by: bpp) where memcmp(base, base + offset, bpp) != 0 {
                return false
            }
            return true
        }
        guard uniform else {
            tiles[coord] = .pixels(pixels)
            tileVersions[coord] = contentVersion
            return
        }
        let first = Data(pixels[0..<bpp])
        let empty = first.allSatisfy { $0 == 0 }
        tiles[coord] = empty ? nil : .uniform(first)
        tileVersions[coord] = empty ? nil : contentVersion
    }

    // MARK: - Encodage des pixels

    @inline(__always)
    static func read(_ raw: UnsafeRawPointer, _ index: Int, _ format: LayerPixelFormat) -> SIMD4<Float> {
        switch format {
        case .rgba16Float:
            let o = index * 8
            return SIMD4<Float>(Float(raw.loadUnaligned(fromByteOffset: o, as: Float16.self)),
                                Float(raw.loadUnaligned(fromByteOffset: o + 2, as: Float16.self)),
                                Float(raw.loadUnaligned(fromByteOffset: o + 4, as: Float16.self)),
                                Float(raw.loadUnaligned(fromByteOffset: o + 6, as: Float16.self)))
        case .rgba8:
            let o = index * 4
            let r = Float(raw.load(fromByteOffset: o, as: UInt8.self)) / 255
            let g = Float(raw.load(fromByteOffset: o + 1, as: UInt8.self)) / 255
            let b = Float(raw.load(fromByteOffset: o + 2, as: UInt8.self)) / 255
            let a = Float(raw.load(fromByteOffset: o + 3, as: UInt8.self)) / 255
            return SIMD4<Float>(ColorTransfer.toLinear(r), ColorTransfer.toLinear(g), ColorTransfer.toLinear(b), a)
        }
    }

    @inline(__always)
    static func write(_ raw: UnsafeMutableRawPointer, _ index: Int, _ value: SIMD4<Float>, _ format: LayerPixelFormat) {
        switch format {
        case .rgba16Float:
            let o = index * 8
            raw.storeBytes(of: Float16(value.x), toByteOffset: o, as: Float16.self)
            raw.storeBytes(of: Float16(value.y), toByteOffset: o + 2, as: Float16.self)
            raw.storeBytes(of: Float16(value.z), toByteOffset: o + 4, as: Float16.self)
            raw.storeBytes(of: Float16(value.w), toByteOffset: o + 6, as: Float16.self)
        case .rgba8:
            let o = index * 4
            raw.storeBytes(of: ColorTransfer.encode8(value.x), toByteOffset: o, as: UInt8.self)
            raw.storeBytes(of: ColorTransfer.encode8(value.y), toByteOffset: o + 1, as: UInt8.self)
            raw.storeBytes(of: ColorTransfer.encode8(value.z), toByteOffset: o + 2, as: UInt8.self)
            raw.storeBytes(of: UInt8(min(1, max(0, value.w)) * 255 + 0.5), toByteOffset: o + 3, as: UInt8.self)
        }
    }

    /// Un pixel encodé dans le format donné.
    public static func encode(_ value: SIMD4<Float>, format: LayerPixelFormat) -> Data {
        var bytes = [UInt8](repeating: 0, count: format.bytesPerPixel)
        bytes.withUnsafeMutableBytes { write($0.baseAddress!, 0, value, format) }
        return Data(bytes)
    }

    private static func repeated(_ pixel: Data) -> [UInt8] {
        var out = [UInt8]()
        out.reserveCapacity(pixel.count * TileSize.pixelCount)
        for _ in 0..<TileSize.pixelCount { out.append(contentsOf: pixel) }
        return out
    }

    static func pack(_ pixels: [UInt8]) -> Data {
        // Ne peut échouer qu'en cas d'allocation impossible : on préfère s'arrêter que corrompre l'historique.
        pixels.withUnsafeBytes { try! TileCodec.compress($0) }
    }

    private static func unpack(_ data: Data, format: LayerPixelFormat) -> [UInt8] {
        // Données produites par `pack` (ou validées au chargement du projet).
        try! TileCodec.decompress(data, expectedSize: format.bytesPerTile)
    }
}
