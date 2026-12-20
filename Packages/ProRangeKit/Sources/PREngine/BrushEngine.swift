import Foundation
import Metal
import PRCore
import PRStorage

/// Pinceau sphérique sur GPU : chaque dab est rendu texel par texel sur la texture équirectangulaire du calque.
/// Même calcul que `DabEvaluator` + `SphericalRasterizer.apply` (PRCore), en float, testé contre eux.
///
/// Deux façons de peindre :
/// - `encode` pose chaque dab directement sur le calque (accumulation simple) ;
/// - `encodeStroke` accumule les dabs dans le masque du trait (`stampMask`), puis recalcule les tuiles touchées depuis
///   leur état d'avant le trait (`applyStroke`) : glacis, flux et pinceau double. Référence CPU : `StrokeMask`.
public final class BrushEngine {
    public enum Failure: Error {
        case noFunction
    }

    /// Paramètres d'un dab pour le kernel (même disposition qu'en MSL : dix vecteurs de 16 octets).
    struct GPUDab {
        var center: SIMD4<Float>   // direction, rayon
        var params: SIMD4<Float>   // dureté, taille angulaire d'un texel, cos(portée), mode (0 peindre, 1 effacer)
        var color: SIMD4<Float>    // RGB linéaire non prémultiplié, opacité
        var options: SIMD4<Float>  // espace de fusion (0 perceptuel, 1 linéaire), verrou alpha, secondaire, flux
        var tip: SIMD4<Float>      // cos(rotation), sin(rotation), forme présente, grain présent
        var grain: SIMD4<Float>    // 1 / taille du grain, profondeur, miroir de la forme, rondeur
        var grain2: SIMD4<Float>   // décalage du grain mobile (x, y), cos et sin de sa rotation
        var extra: SIMD4<Float>    // fusion du grain (index de `DualBlendMode`), largeur de la forme, niveaux de réduction de la forme et du grain
        var squash: SIMD4<Float>   // cos et sin de l'axe écrasé, rapport (1 = rond), inutilisé
        // Médium (voir `DabMedium`, `MediumStamp`)
        var medium0: SIMD4<Float> = .zero // genre (0 aucun, 1 aquarelle, 2 peinture), étalement, force du pigment, auréoles
        var medium1: SIMD4<Float> = .zero // poils : cos et sin de l'angle, nombre de touffes (0 = rond), charge
        var medium2: SIMD4<Float> = .zero // poils : distance parcourue, tirage, brosse plate, marque des sillons
        var medium3: SIMD4<Float> = .zero // horloge de la toile, inutilisés
        var region: SIMD4<Int32>   // x0, y0, largeur, hauteur (en texels)
    }

    /// Paramètres de `applyStroke`.
    struct GPUStroke {
        var color: SIMD4<Float>    // RGB linéaire non prémultiplié, mode (0 peindre, 1 effacer)
        var options: SIMD4<Float>  // plafond du principal, plafond du secondaire, combinaison (−1 aucune), espace (1 linéaire)
        var lock: SIMD4<Float>     // verrou alpha, couleur par texel (texture 3), fusion Multiplier, bords humides
        var grain: SIMD4<Float>    // grain du trait présent, 1 / taille du motif, profondeur, mode (index de `DualBlendMode`)
        var grainExtra: SIMD4<Float> // niveau de réduction, inutilisés
        // Aquarelle (voir `WatercolorStyle`)
        var water0: SIMD4<Float> = .zero // présente, rayon, taille d'un texel, taille du grain du papier
        var water1: SIMD4<Float> = .zero // contour irrégulier, contour fusé, bord foncé, pigment promené
        var water2: SIMD4<Float> = .zero // granulation, auréoles, pinceau sec, force
        var water3: SIMD4<Float> = .zero // tirage du trait
        // Peinture et graphite (voir `MediumStyle`)
        var medium0: SIMD4<Float> = .zero // genre (0 aucun, 2 peinture, 3 graphite), horloge, quantité, opacité
        var medium1: SIMD4<Float> = .zero // mélange avec le frais, relief, brillance, pas de la toile (graphite : x = rayon du trait)
        var medium2: SIMD4<Float> = .zero // marque de la toile, dureté de la mine, grain du papier, taille d'un texel
    }

    /// Paramètres de `smudgeDab` (doigt).
    struct GPUSmudge {
        var m0: SIMD4<Float>       // colonnes de la rotation dab → dab précédent
        var m1: SIMD4<Float>
        var m2: SIMD4<Float>
        var params: SIMD4<Float>   // force (× opacité), rayon du flou (radians), garder la couverture, inutilisé
    }

    /// Un dab du doigt : la couleur est reprise autour de `previous` (centre du dab précédent).
    public struct SmudgeDab: Sendable {
        public var dab: SphericalDab
        public var previous: Vec3
        public var strength: Float

        public init(dab: SphericalDab, previous: Vec3, strength: Float) {
            self.dab = dab
            self.previous = previous
            self.strength = strength
        }
    }

    public let device: any MTLDevice
    private let smudgePipeline: any MTLComputePipelineState
    private let pipeline: any MTLComputePipelineState
    private let maskPipeline: any MTLComputePipelineState
    private let maskColorPipeline: any MTLComputePipelineState
    private let applyPipeline: any MTLComputePipelineState
    private let mediumPipeline: any MTLComputePipelineState
    /// Carte d'humidité 1 × 1 à zéro, liée quand le trait n'en a pas (tout est sec).
    private let dryTexture: any MTLTexture
    private let clampSampler: any MTLSamplerState
    private let repeatSampler: any MTLSamplerState
    /// Texture 1 × 1 blanche liée quand le dab n'a pas de forme ou de grain.
    private let blank: any MTLTexture
    /// Tuile de zéros recopiée dans le masque au premier passage du trait.
    private let zeroTile: any MTLTexture
    private var tipTextures: [BrushTexture: any MTLTexture] = [:]

    public init(device: any MTLDevice) throws {
        self.device = device
        let library = try device.makeLibrary(source: Self.source, options: nil)
        func pipeline(_ name: String) throws -> any MTLComputePipelineState {
            guard let function = library.makeFunction(name: name) else { throw Failure.noFunction }
            return try device.makeComputePipelineState(function: function)
        }
        self.pipeline = try pipeline("stampDab")
        maskPipeline = try pipeline("stampMask")
        maskColorPipeline = try pipeline("stampMaskColor")
        applyPipeline = try pipeline("applyStroke")
        mediumPipeline = try pipeline("stampMedium")
        smudgePipeline = try pipeline("smudgeDab")
        func sampler(_ mode: MTLSamplerAddressMode) throws -> any MTLSamplerState {
            let desc = MTLSamplerDescriptor()
            desc.minFilter = .linear
            desc.magFilter = .linear
            desc.mipFilter = .linear
            desc.sAddressMode = mode
            desc.tAddressMode = mode
            guard let state = device.makeSamplerState(descriptor: desc) else { throw Failure.noFunction }
            return state
        }
        clampSampler = try sampler(.clampToEdge)
        repeatSampler = try sampler(.repeat)
        blank = try Self.makeTexture(device: device, BrushTexture(name: "blanc", size: 1, values: [1]))
        let side = TileSize.side
        let desc = MTLTextureDescriptor.texture2DDescriptor(pixelFormat: .rgba16Float, width: side, height: side, mipmapped: false)
        desc.usage = .shaderRead
        desc.storageMode = .shared
        guard let zero = device.makeTexture(descriptor: desc) else { throw Failure.noFunction }
        let zeros = [Float16](repeating: 0, count: side * side * 4)
        zeros.withUnsafeBytes { zero.replace(region: MTLRegionMake2D(0, 0, side, side), mipmapLevel: 0, withBytes: $0.baseAddress!, bytesPerRow: side * 8) }
        zeroTile = zero
        let dryDesc = MTLTextureDescriptor.texture2DDescriptor(pixelFormat: .r32Float, width: 1, height: 1, mipmapped: false)
        dryDesc.usage = .shaderRead
        dryDesc.storageMode = .shared
        guard let dry = device.makeTexture(descriptor: dryDesc) else { throw Failure.noFunction }
        var nothing: Float = 0
        dry.replace(region: MTLRegionMake2D(0, 0, 1, 1), mipmapLevel: 0, withBytes: &nothing, bytesPerRow: 4)
        dryTexture = dry
    }

    /// Carte d'humidité d'une toile (moitié de sa taille, un flottant par texel), remplie par le CPU (`WetMap`).
    public func makeWetTexture(canvasWidth: Int, canvasHeight: Int) -> (any MTLTexture)? {
        let width = (canvasWidth + 1) / 2, height = (canvasHeight + 1) / 2
        let desc = MTLTextureDescriptor.texture2DDescriptor(pixelFormat: .r32Float, width: width, height: height, mipmapped: false)
        desc.usage = .shaderRead
        desc.storageMode = .shared
        guard let texture = device.makeTexture(descriptor: desc) else { return nil }
        // Tout sec au départ (une texture neuve n'est pas forcément à zéro).
        let rows = 64
        let zeros = [Float](repeating: 0, count: width * rows)
        zeros.withUnsafeBytes { raw in
            var y = 0
            while y < height {
                let h = min(rows, height - y)
                texture.replace(region: MTLRegionMake2D(0, y, width, h), mipmapLevel: 0, withBytes: raw.baseAddress!,
                                bytesPerRow: width * 4)
                y += h
            }
        }
        return texture
    }

    /// Copie dans `texture` les tuiles `tiles` de la carte d'humidité.
    public func upload(_ wet: WetMap, tiles: some Sequence<TileCoord>, into texture: any MTLTexture) {
        guard texture.width == wet.width, texture.height == wet.height else { return }
        wet.values.withUnsafeBytes { raw in
            for coord in tiles {
                let r = wet.region(of: coord)
                guard r.width > 0, r.height > 0 else { continue }
                texture.replace(region: MTLRegionMake2D(r.x, r.y, r.width, r.height), mipmapLevel: 0,
                                withBytes: raw.baseAddress! + (r.y * wet.width + r.x) * 4, bytesPerRow: wet.width * 4)
            }
        }
    }

    /// Forme ou grain avec sa pyramide de réductions (`BrushTexture.levels`, calculée sur le CPU : mêmes données des deux
    /// côtés). Demi-flottants : format filtrable sur tous les GPU Apple (le filtrage des flottants 32 bits ne l'est pas partout).
    private static func makeTexture(device: any MTLDevice, _ texture: BrushTexture) throws -> any MTLTexture {
        let desc = MTLTextureDescriptor.texture2DDescriptor(pixelFormat: .r16Float, width: texture.size, height: texture.size,
                                                            mipmapped: texture.levels.count > 1)
        desc.mipmapLevelCount = texture.levels.count
        desc.usage = .shaderRead
        desc.storageMode = .shared
        guard let gpu = device.makeTexture(descriptor: desc) else { throw Failure.noFunction }
        for (level, values) in texture.levels.enumerated() {
            let n = texture.levelSizes[level]
            let half = values.map { Float16($0) }
            half.withUnsafeBytes { raw in
                gpu.replace(region: MTLRegionMake2D(0, 0, n, n), mipmapLevel: level, withBytes: raw.baseAddress!, bytesPerRow: n * 2)
            }
        }
        return gpu
    }

    /// Texture GPU d'une forme ou d'un grain (créée une fois, gardée tant que le moteur vit ; au plus 16).
    private func gpuTexture(_ texture: BrushTexture?) -> any MTLTexture {
        guard let texture else { return blank }
        if let cached = tipTextures[texture] { return cached }
        if tipTextures.count >= 16 { tipTextures.removeAll() }
        let gpu = (try? Self.makeTexture(device: device, texture)) ?? blank
        tipTextures[texture] = gpu
        return gpu
    }

    /// Texture du masque d'un trait ou de la copie d'avant le trait, à la taille du calque (RGBA16F, privée au GPU).
    public func makeStrokeTexture(width: Int, height: Int) -> (any MTLTexture)? {
        let desc = MTLTextureDescriptor.texture2DDescriptor(pixelFormat: .rgba16Float, width: width, height: height, mipmapped: false)
        desc.usage = [.shaderRead, .shaderWrite]
        desc.storageMode = .private
        return device.makeTexture(descriptor: desc)
    }

    /// Un dab prêt pour le kernel : paramètres et zones (une par bloc de colonnes, deux à la couture).
    private struct Prepared {
        var gpu: GPUDab
        var regions: [SIMD4<Int32>]
        var tiles: [TileCoord]
        var shape: BrushTexture?
        var grain: BrushTexture?
        /// Tampon d'un pinceau à médium (kernel `stampMedium`).
        var isMedium = false
    }

    private func prepare(_ input: SphericalDab, width: Int, height: Int, space: BlendSpace, alphaLock: Bool) -> Prepared {
        let pixelAngle = Double.pi / Double(height)
        let evaluator = DabEvaluator(input, pixelAngle: pixelAngle)
        // Pinceau à médium : sa portée comprend l'étalement dans le mouillé, ses poils sont limités à sa taille.
        let medium = MediumStamp(input, pixelAngle: pixelAngle)
        let reach = medium?.reach ?? evaluator.reach
        // Le dab tel que rendu (agrandi s'il est plus petit qu'un texel), comme sur le CPU.
        let dab = evaluator.dab
        let span = EquirectSpan(center: evaluator.frame.center, radius: reach, width: width, height: height)
        let c = evaluator.frame.center
        let center = SIMD4<Float>(Float(c.x), Float(c.y), Float(c.z), Float(dab.radius))
        let modeFlag: Float = dab.mode == .erase ? 1 : 0
        let params = SIMD4<Float>(Float(dab.hardness), Float(pixelAngle), Float(cos(reach)), modeFlag)
        let spaceFlag: Float = space == .linear ? 1 : 0
        let lockFlag: Float = alphaLock ? 1 : 0
        let tip = dab.tip
        let rotation = tip?.rotation ?? 0
        let grainMode: Float = tip?.grain == nil ? 0 : (tip?.grainMoving == true ? 2 : 1)
        let tipVector = SIMD4<Float>(Float(cos(rotation)), Float(sin(rotation)), tip?.shape != nil ? 1 : 0, grainMode)
        let grainVector = SIMD4<Float>(Float(1 / (tip?.grainScale ?? 1)), Float(tip?.grainDepth ?? 0),
                                       tip?.flipX == true ? 1 : 0, Float(max(0.05, tip?.roundness ?? 1)))
        let grainRotation = tip?.grainRotation ?? 0
        let offset = tip?.grainOffset ?? .zero
        let grain2Vector = SIMD4<Float>(Float(offset.x), Float(offset.y), Float(cos(grainRotation)), Float(sin(grainRotation)))
        var gpu = GPUDab(center: center, params: params, color: dab.color,
                         options: SIMD4<Float>(spaceFlag, lockFlag, dab.secondary ? 1 : 0, dab.flow), tip: tipVector,
                         grain: grainVector, grain2: grain2Vector,
                         extra: SIMD4<Float>(Float(tip?.grainBlend.index ?? 0), Float(max(0.05, tip?.width ?? 1)),
                                             evaluator.shapeLOD, evaluator.grainLOD),
                         squash: SIMD4<Float>(Float(dab.squash?.cosine ?? 1), Float(dab.squash?.sine ?? 0),
                                              Float(dab.squash?.ratio ?? 1), 0),
                         region: .zero)
        if let m = medium?.medium {
            gpu.medium0 = SIMD4<Float>(Float(m.kind.rawValue), m.spread, m.strength, m.backruns)
            if let b = m.bristles {
                gpu.medium1 = SIMD4<Float>(Float(cos(b.rotation)), Float(sin(b.rotation)), b.count, b.load)
                gpu.medium2 = SIMD4<Float>(b.travel, b.seed, b.flat ? 1 : 0, b.strength)
            }
            gpu.medium3 = SIMD4<Float>(m.clock, 0, 0, 0)
        }
        var regions: [SIMD4<Int32>] = []
        var tiles: [TileCoord] = []
        for columns in span.columns {
            regions.append(SIMD4<Int32>(Int32(columns.lowerBound), Int32(span.rows.lowerBound),
                                        Int32(columns.count), Int32(span.rows.count)))
            tiles.append(contentsOf: Self.tiles(columns: columns, rows: span.rows))
        }
        return Prepared(gpu: gpu, regions: regions, tiles: tiles, shape: tip?.shape, grain: tip?.grain, isMedium: medium != nil)
    }

    private func dispatch(_ prepared: [Prepared], encoder: any MTLComputeCommandEncoder) {
        let group = MTLSize(width: 16, height: 16, depth: 1)
        for item in prepared {
            encoder.setTexture(gpuTexture(item.shape), index: 1)
            encoder.setTexture(gpuTexture(item.grain), index: 2)
            for region in item.regions {
                var gpu = item.gpu
                gpu.region = region
                encoder.setBytes(&gpu, length: MemoryLayout<GPUDab>.stride, index: 0)
                let groups = MTLSize(width: (Int(region.z) + group.width - 1) / group.width,
                                     height: (Int(region.w) + group.height - 1) / group.height, depth: 1)
                encoder.dispatchThreadgroups(groups, threadsPerThreadgroup: group)
            }
        }
    }

    /// Encode les dabs, dans l'ordre, sur `texture` (RGBA16F lecture/écriture). Renvoie les tuiles touchées.
    @discardableResult
    public func encode(_ dabs: [SphericalDab], space: BlendSpace, alphaLock: Bool = false, into texture: any MTLTexture,
                       commandBuffer: any MTLCommandBuffer) -> Set<TileCoord> {
        guard !dabs.isEmpty, let encoder = commandBuffer.makeComputeCommandEncoder() else { return [] }
        let prepared = dabs.map { prepare($0, width: texture.width, height: texture.height, space: space, alphaLock: alphaLock) }
        encoder.setComputePipelineState(pipeline)
        encoder.setTexture(texture, index: 0)
        encoder.setSamplerState(clampSampler, index: 0)
        encoder.setSamplerState(repeatSampler, index: 1)
        dispatch(prepared, encoder: encoder)
        encoder.endEncoding()
        return Set(prepared.flatMap(\.tiles))
    }

    /// Ajoute des dabs au trait en cours. `known` : tuiles déjà touchées par ce trait (leur copie d'avant et leur masque
    /// existent). Les nouvelles tuiles sont d'abord recopiées de `layer` vers `original` et leur masque remis à zéro ;
    /// puis les dabs s'accumulent dans `mask` (et leur couleur dans `color` pour un pinceau à couleur variable) et les
    /// tuiles touchées sont recalculées dans `layer`. Renvoie ces tuiles.
    @discardableResult
    public func encodeStroke(_ dabs: [SphericalDab], style: StrokeStyle, space: BlendSpace, alphaLock: Bool = false,
                             layer: any MTLTexture, original: any MTLTexture, mask: any MTLTexture, color: (any MTLTexture)? = nil,
                             wet: (any MTLTexture)? = nil, known: Set<TileCoord>,
                             commandBuffer: any MTLCommandBuffer) -> Set<TileCoord> {
        guard !dabs.isEmpty else { return [] }
        let prepared = dabs.map { prepare($0, width: layer.width, height: layer.height, space: space, alphaLock: alphaLock) }
        let touched = Set(prepared.flatMap(\.tiles))
        let fresh = touched.subtracting(known)
        if !fresh.isEmpty, let blit = commandBuffer.makeBlitCommandEncoder() {
            for coord in fresh {
                copyTile(coord, from: layer, to: original, blit: blit)
                copyTile(coord, from: zeroTile, to: mask, blit: blit)
            }
            blit.endEncoding()
        }
        guard let encoder = commandBuffer.makeComputeCommandEncoder() else { return [] }
        let colors = style.varyingColor ? color : nil
        stamp(prepared, mask: mask, color: colors, wet: wet, encoder: encoder)
        apply(touched, style: style, space: space, alphaLock: alphaLock, layer: layer, original: original, mask: mask,
              color: colors, wet: wet, encoder: encoder)
        encoder.endEncoding()
        return touched
    }

    /// Anticipation (touches prédites du Pencil) : pose `dabs` par-dessus le trait sans le modifier. Le masque et la couleur
    /// des tuiles déjà touchées sont recopiés dans `scratchMask` / `scratchColor`, les dabs y sont accumulés et les tuiles
    /// recalculées depuis ces copies ; les tuiles neuves gardent leur original comme pour un vrai dab. `revertPrediction`
    /// remet ensuite ces tuiles dans l'état du trait. Renvoie les tuiles touchées.
    public func encodePrediction(_ dabs: [SphericalDab], style: StrokeStyle, space: BlendSpace, alphaLock: Bool = false,
                                 layer: any MTLTexture, original: any MTLTexture, mask: any MTLTexture, color: (any MTLTexture)?,
                                 scratchMask: any MTLTexture, scratchColor: (any MTLTexture)?, wet: (any MTLTexture)? = nil,
                                 known: Set<TileCoord>, commandBuffer: any MTLCommandBuffer) -> Set<TileCoord> {
        guard !dabs.isEmpty else { return [] }
        let prepared = dabs.map { prepare($0, width: layer.width, height: layer.height, space: space, alphaLock: alphaLock) }
        let touched = Set(prepared.flatMap(\.tiles))
        let colors = style.varyingColor ? scratchColor : nil
        if let blit = commandBuffer.makeBlitCommandEncoder() {
            for coord in touched {
                if known.contains(coord) {
                    copyTile(coord, from: mask, to: scratchMask, blit: blit)
                    if let colors, let color { copyTile(coord, from: color, to: colors, blit: blit) }
                } else {
                    copyTile(coord, from: layer, to: original, blit: blit)
                    copyTile(coord, from: zeroTile, to: scratchMask, blit: blit)
                }
            }
            blit.endEncoding()
        }
        guard let encoder = commandBuffer.makeComputeCommandEncoder() else { return [] }
        stamp(prepared, mask: scratchMask, color: colors, wet: wet, encoder: encoder)
        apply(touched, style: style, space: space, alphaLock: alphaLock, layer: layer, original: original, mask: scratchMask,
              color: colors, wet: wet, encoder: encoder)
        encoder.endEncoding()
        return touched
    }

    /// Efface l'anticipation posée sur `tiles` : les tuiles hors du trait (`known`) reprennent leur original, les autres
    /// sont recalculées depuis le vrai masque.
    public func revertPrediction(tiles: Set<TileCoord>, known: Set<TileCoord>, style: StrokeStyle, space: BlendSpace,
                                 alphaLock: Bool = false, layer: any MTLTexture, original: any MTLTexture, mask: any MTLTexture,
                                 color: (any MTLTexture)?, wet: (any MTLTexture)? = nil, commandBuffer: any MTLCommandBuffer) {
        let outside = tiles.subtracting(known)
        if !outside.isEmpty, let blit = commandBuffer.makeBlitCommandEncoder() {
            for coord in outside { copyTile(coord, from: original, to: layer, blit: blit) }
            blit.endEncoding()
        }
        let inside = tiles.intersection(known)
        guard !inside.isEmpty, let encoder = commandBuffer.makeComputeCommandEncoder() else { return }
        apply(inside, style: style, space: space, alphaLock: alphaLock, layer: layer, original: original, mask: mask,
              color: style.varyingColor ? color : nil, wet: wet, encoder: encoder)
        encoder.endEncoding()
    }

    /// Remet les tuiles d'un trait dans leur état d'avant le trait (copie `original` → `layer`) et vide leur masque :
    /// le trait peut ensuite être repeint autrement (effilement de fin appliqué au lever).
    public func resetStroke(tiles: Set<TileCoord>, layer: any MTLTexture, original: any MTLTexture, mask: any MTLTexture,
                            commandBuffer: any MTLCommandBuffer) {
        guard !tiles.isEmpty, let blit = commandBuffer.makeBlitCommandEncoder() else { return }
        for coord in tiles {
            copyTile(coord, from: original, to: layer, blit: blit)
            copyTile(coord, from: zeroTile, to: mask, blit: blit)
        }
        blit.endEncoding()
    }

    /// Copie une tuile de `source` vers `destination` (même position ; depuis l'origine pour la tuile de zéros).
    private func copyTile(_ coord: TileCoord, from source: any MTLTexture, to destination: any MTLTexture,
                          blit: any MTLBlitCommandEncoder) {
        let side = TileSize.side
        let x = coord.x * side, y = coord.y * side
        guard x < destination.width, y < destination.height else { return }
        let size = MTLSize(width: min(side, destination.width - x), height: min(side, destination.height - y), depth: 1)
        let origin = MTLOrigin(x: x, y: y, z: 0)
        let from = source === zeroTile ? MTLOrigin(x: 0, y: 0, z: 0) : origin
        blit.copy(from: source, sourceSlice: 0, sourceLevel: 0, sourceOrigin: from, sourceSize: size,
                  to: destination, destinationSlice: 0, destinationLevel: 0, destinationOrigin: origin)
    }

    /// Accumule les dabs dans `mask` (et leur couleur dans `color` s'il y en a une).
    /// Les tampons à médium passent par `stampMedium` (qui lit la carte d'humidité `wet`).
    private func stamp(_ prepared: [Prepared], mask: any MTLTexture, color: (any MTLTexture)?, wet: (any MTLTexture)?,
                       encoder: any MTLComputeCommandEncoder) {
        encoder.setTexture(mask, index: 0)
        if let color { encoder.setTexture(color, index: 3) }
        encoder.setTexture(wet ?? dryTexture, index: 5)
        encoder.setSamplerState(clampSampler, index: 0)
        encoder.setSamplerState(repeatSampler, index: 1)
        var current = -1
        for item in prepared {
            // Sans texture de couleur, un tampon à médium est posé comme un tampon ordinaire.
            let kind = item.isMedium && color != nil ? 2 : (color == nil ? 0 : 1)
            if kind != current {
                encoder.setComputePipelineState(kind == 2 ? mediumPipeline : (kind == 1 ? maskColorPipeline : maskPipeline))
                current = kind
            }
            dispatch([item], encoder: encoder)
        }
    }

    /// Recalcule les tuiles depuis leur original et le masque (une grille de 256 × 256 par tuile, z = index de la tuile).
    private func apply(_ tiles: Set<TileCoord>, style: StrokeStyle, space: BlendSpace, alphaLock: Bool, layer: any MTLTexture,
                       original: any MTLTexture, mask: any MTLTexture, color: (any MTLTexture)?, wet: (any MTLTexture)?,
                       encoder: any MTLComputeCommandEncoder) {
        guard !tiles.isEmpty else { return }
        var stroke = GPUStroke(color: SIMD4<Float>(style.color.x, style.color.y, style.color.z, style.mode == .erase ? 1 : 0),
                               options: SIMD4<Float>(style.capsPrimary ? 1 : 0, style.capsSecondary ? 1 : 0,
                                                     Float(style.dual?.index ?? -1), space == .linear ? 1 : 0),
                               lock: SIMD4<Float>(alphaLock ? 1 : 0, color == nil ? 0 : 1, style.multiply ? 1 : 0, style.wetEdges),
                               grain: SIMD4<Float>(style.grain == nil ? 0 : 1, Float(1 / (style.grain?.scale ?? 1)),
                                                   style.grain?.depth ?? 0, Float(style.grain?.mode.index ?? 0)),
                               grainExtra: SIMD4<Float>(style.grain?.lod(pixelAngle: Double.pi / Double(layer.height)) ?? 0, 0, 0, 0))
        if let water = style.watercolor {
            stroke.water0 = SIMD4<Float>(1, water.radius, Float(Double.pi / Double(layer.height)), water.paper)
            stroke.water1 = SIMD4<Float>(water.wobble, water.softness, water.edge, water.flow)
            stroke.water2 = SIMD4<Float>(water.granulation, water.blooms, water.dryness, water.strength)
            stroke.water3 = SIMD4<Float>(water.seed.x, water.seed.y, water.seed.z, 0)
        }
        if let medium = style.medium, style.mode == .paint {
            stroke.medium0 = SIMD4<Float>(Float(medium.kind.rawValue), style.clock, medium.body, medium.opacity)
            stroke.medium1 = medium.kind == .graphite ? SIMD4<Float>(medium.lead, 0, 0, 0)
                                                      : SIMD4<Float>(medium.pickup, medium.relief, medium.gloss, medium.canvas)
            stroke.medium2 = SIMD4<Float>(medium.canvasDepth, medium.grade, medium.tooth, Float(Double.pi / Double(layer.height)))
        }
        let coords = tiles.map { SIMD2<Int32>(Int32($0.x), Int32($0.y)) }
        encoder.setComputePipelineState(applyPipeline)
        encoder.setTexture(layer, index: 0)
        encoder.setTexture(original, index: 1)
        encoder.setTexture(mask, index: 2)
        // Sans couleur par texel, le masque tient lieu de texture 3 (jamais lue).
        encoder.setTexture(color ?? mask, index: 3)
        encoder.setTexture(gpuTexture(style.grain?.texture), index: 4)
        encoder.setTexture(wet ?? dryTexture, index: 5)
        encoder.setSamplerState(repeatSampler, index: 0)
        encoder.setBytes(&stroke, length: MemoryLayout<GPUStroke>.stride, index: 0)
        let bytes = coords.count * MemoryLayout<SIMD2<Int32>>.stride
        if bytes <= 4096 {
            coords.withUnsafeBytes { encoder.setBytes($0.baseAddress!, length: bytes, index: 1) }
        } else if let buffer = device.makeBuffer(bytes: coords, length: bytes, options: .storageModeShared) {
            encoder.setBuffer(buffer, offset: 0, index: 1)
        }
        let side = TileSize.side
        let group = MTLSize(width: 16, height: 16, depth: 1)
        encoder.dispatchThreadgroups(MTLSize(width: side / 16, height: side / 16, depth: coords.count), threadsPerThreadgroup: group)
    }

    /// Doigt sur le GPU (référence CPU : `TiledLayer.smudge`). Pour chaque dab, dans l'ordre : les tuiles du dab et de la
    /// zone source sont recopiées de `layer` dans `snapshot` (état d'avant ce dab), puis chaque texel du dab mélange sa
    /// couleur avec celle lue (bilinéaire, flou à 7 points) à travers la rotation dab → dab précédent.
    /// `blur` (0 à 1) et `keepCoverage` comme sur le CPU. Renvoie les tuiles modifiées.
    @discardableResult
    public func encodeSmudge(_ dabs: [SmudgeDab], blur: Float, keepCoverage: Bool, layer: any MTLTexture,
                             snapshot: any MTLTexture, commandBuffer: any MTLCommandBuffer) -> Set<TileCoord> {
        var touched = Set<TileCoord>()
        let width = layer.width, height = layer.height
        let pixelAngle = Double.pi / Double(height)
        for item in dabs {
            let prepared = prepare(item.dab, width: width, height: height, space: .perceptual, alphaLock: false)
            guard !prepared.regions.isEmpty else { continue }
            let reach = Double(min(1, max(0, blur))) * item.dab.radius * 0.5
            let evaluator = DabEvaluator(item.dab, pixelAngle: pixelAngle)
            let source = EquirectSpan(center: item.previous, radius: evaluator.reach + reach + 2 * pixelAngle,
                                      width: width, height: height)
            var copied = Set(prepared.tiles)
            for columns in source.columns {
                copied.formUnion(Self.tiles(columns: columns, rows: source.rows))
            }
            if let blit = commandBuffer.makeBlitCommandEncoder() {
                for coord in copied { copyTile(coord, from: layer, to: snapshot, blit: blit) }
                blit.endEncoding()
            }
            guard let encoder = commandBuffer.makeComputeCommandEncoder() else { break }
            let back = Sphere.rotation(from: item.dab.center, to: item.previous)
            func column(_ v: SIMD3<Double>) -> SIMD4<Float> { SIMD4<Float>(Float(v.x), Float(v.y), Float(v.z), 0) }
            var params = GPUSmudge(m0: column(back.columns.0), m1: column(back.columns.1), m2: column(back.columns.2),
                                   params: SIMD4<Float>(item.strength, Float(reach), keepCoverage ? 1 : 0, 0))
            encoder.setComputePipelineState(smudgePipeline)
            encoder.setTexture(layer, index: 0)
            encoder.setTexture(snapshot, index: 3)
            encoder.setBytes(&params, length: MemoryLayout<GPUSmudge>.stride, index: 1)
            encoder.setSamplerState(clampSampler, index: 0)
            encoder.setSamplerState(repeatSampler, index: 1)
            dispatch([prepared], encoder: encoder)
            encoder.endEncoding()
            touched.formUnion(prepared.tiles)
        }
        return touched
    }

    /// Source Metal : le gabarit, avec le mélange pigmentaire (`PigmentMix.metalSource`) inséré.
    static let source = sourceTemplate.replacingOccurrences(of: "// @PIGMENT_MIX@", with: PigmentMix.metalSource)

    private static let sourceTemplate = """
    #include <metal_stdlib>
    using namespace metal;

    constant float PI = 3.14159265358979;
    constant float SLOPE_AT_ONE = 1.055 / 2.4;
    constant float WET_RAMP = \(WetSurface.ramp);
    constant float MAX_FINGERS = \(WetSurface.maxFingers);

    // @PIGMENT_MIX@

    struct Dab {
        float4 center;
        float4 params;
        float4 color;
        float4 options;
        float4 tip;
        float4 grain;
        float4 grain2;
        float4 extra;
        float4 squash;
        float4 medium0;
        float4 medium1;
        float4 medium2;
        float4 medium3;
        int4 region;
    };

    struct Stroke {
        float4 color;
        float4 options;
        float4 lock;
        float4 grain;
        float4 grainExtra;
        float4 water0;
        float4 water1;
        float4 water2;
        float4 water3;
        float4 medium0;
        float4 medium1;
        float4 medium2;
    };

    // Bruit sans période de l'aquarelle (voir `SpaceNoise`).
    static uint waterHash(int3 c) {
        uint h = uint(c.x) * 374761393u + uint(c.y) * 668265263u + uint(c.z) * 1440662683u;
        h = (h ^ (h >> 13)) * 1274126177u;
        return h ^ (h >> 16);
    }

    static float waterGradient(int3 c, int3 o, float3 f) {
        uint k = waterHash(c + o) & 15u;
        float3 q = f - float3(o);
        float u = k < 8u ? q.x : q.y;
        float v = k < 4u ? q.y : ((k == 12u || k == 14u) ? q.x : q.z);
        return ((k & 1u) == 0u ? u : -u) + ((k & 2u) == 0u ? v : -v);
    }

    static float waterNoise(float3 p) {
        float3 cell = floor(p);
        float3 f = p - cell;
        int3 c = int3(cell);
        float3 t = f * f * f * (f * (f * 6.0 - 15.0) + 10.0);
        float a = mix(waterGradient(c, int3(0, 0, 0), f), waterGradient(c, int3(1, 0, 0), f), t.x);
        float b = mix(waterGradient(c, int3(0, 1, 0), f), waterGradient(c, int3(1, 1, 0), f), t.x);
        float e = mix(waterGradient(c, int3(0, 0, 1), f), waterGradient(c, int3(1, 0, 1), f), t.x);
        float g = mix(waterGradient(c, int3(0, 1, 1), f), waterGradient(c, int3(1, 1, 1), f), t.x);
        return mix(mix(a, b, t.y), mix(e, g, t.y), t.z);
    }

    static float3 waterTurned(float3 p) {
        return float3(0.8 * p.y + 0.6 * p.z, -0.8 * p.x + 0.36 * p.y - 0.48 * p.z, -0.6 * p.x - 0.48 * p.y + 0.64 * p.z);
    }

    static float waterFbm(float3 p, float scale, float offset, int octaves, float cell) {
        float3 q = waterTurned(p);
        float sum = 0.0, amplitude = 1.0, total = 0.0, f = scale;
        for (int o = 0; o < octaves; o++) {
            float keep = clamp(0.5 / max(cell * f, 1e-6) - 1.0, 0.0, 1.0);
            if (keep > 0.0) {
                float k = float(o);
                sum += amplitude * keep * waterNoise(q * f + float3(offset + k * 19.1, offset * 1.7 + k * 7.3, offset * 0.6 - k * 11.9));
            }
            total += amplitude;
            amplitude *= 0.5;
            f *= 2.03;
            q = waterTurned(q);
        }
        return sum / total * 1.6;
    }

    static float waterStep(float a, float b, float x) {
        float t = clamp((x - a) / (b - a), 0.0, 1.0);
        return t * t * (3.0 - 2.0 * t);
    }

    /// Aquarelle : opacité du pigment (x) et exposant de la couleur (y), voir `WatercolorStyle.deposit`.
    static float2 waterDeposit(constant Stroke& stroke, float water, float load, float3 d, float bloom, float strength) {
        if (water <= 0.004) { return float2(0.0, 1.0); }
        float radius = stroke.water0.y;
        float wobble = stroke.water1.x, softness = stroke.water1.y, edge = stroke.water1.z, flow = stroke.water1.w;
        float granulation = stroke.water2.x, blooms = stroke.water2.y, dryness = stroke.water2.z;
        float3 p = d / radius + stroke.water3.xyz;
        float cell = stroke.water0.z / radius;
        float filled = clamp(load / max(water, 0.02), 0.0, 1.0);

        float big = waterFbm(p, 0.9, 3.0, 3, cell);
        float fine = waterFbm(p, 5.0, 41.0, 3, cell);
        float level = water * max(0.05, 1.0 + wobble * (1.5 * big + 0.8 * fine) * (1.0 - 0.55 * water));
        float low = 0.2 * (1.0 - 0.9 * softness);
        float high = low + max(mix(0.035, 0.75, softness), 2.0 * cell);
        float wet = waterStep(low, high, level);
        float halo = 0.0;
        if (softness < 1.0 && level < high) {
            float fibers = waterFbm(p, 7.0, 487.0, 2, cell);
            halo = (1.0 - softness) * waterStep(low * 0.3, low, level) * clamp(0.5 + 1.2 * fibers, 0.0, 1.0);
        }
        if (wet <= 0.0 && halo <= 0.0) { return float2(0.0, 1.0); }

        float inward = max(0.0, level - high);
        float uneven = clamp(0.75 + 1.1 * waterFbm(p, 1.6, 97.0, 2, cell), 0.1, 1.8);
        float ring = (1.15 * exp(-inward / 0.035) + 0.35 * exp(-inward / 0.2)) * uneven * (1.0 - 0.75 * softness);

        float bend = waterFbm(p, 1.4, 151.0, 2, cell);
        float3 carried = p + float3(0.5, -0.4, 0.35) * bend;
        float drift = waterFbm(carried, 0.75, 211.0, 4, cell);
        float density = mix(0.55, 1.05, filled) * (1.0 + flow * 0.5 * drift) * (1.0 - 0.35 * edge) + edge * 0.95 * ring;

        if (bloom > 0.01) {
            float g = bloom * (1.0 + 0.8 * waterFbm(p, 1.3, 401.0, 5, cell));
            float inside = waterStep(0.45, 0.6, g);
            float front = g < 0.5 ? exp((g - 0.5) / 0.12) : exp(-(g - 0.5) / 0.04);
            density = density * (1.0 - 0.35 * inside) + 1.3 * front * waterStep(0.1, 0.25, bloom);
        }

        if (blooms > 0.0) {
            float b = waterFbm(carried, 0.5, 307.0, 2, cell) + 0.1 * waterFbm(p, 4.0, 331.0, 3, cell);
            float front = 0.2;
            float line = b < front ? exp((b - front) / 0.07) : 1.0 - waterStep(front, front + 0.02, b);
            density *= 1.0 - 0.5 * blooms * waterStep(front - 0.02, front + 0.3, b);
            density += blooms * 0.45 * line * wet * waterStep(0.35, 0.8, water);
        }

        float3 onPaper = d / stroke.water0.w;
        float paperCell = stroke.water0.z / stroke.water0.w;
        float height = clamp(0.5 + 0.75 * waterFbm(onPaper, 1.0, 11.0, 3, paperCell), 0.0, 1.0);
        if (granulation > 0.0) {
            float clumps = waterFbm(onPaper, 0.31, 13.0, 2, paperCell);
            density *= max(0.25, 1.0 + granulation * (1.7 * (0.5 - height) + 0.3 * clumps));
        }
        float cover = wet;
        if (dryness > 0.0) {
            float coarse = waterFbm(onPaper, 0.23, 17.0, 3, paperCell);
            float threshold = dryness * (1.02 - 0.8 * level);
            float crest = waterStep(threshold - 0.05, threshold + 0.05, height * 0.75 + 0.125 + 0.35 * coarse);
            cover *= mix(1.0, crest, min(1.0, dryness * 1.5));
        }
        density = max(0.0, density);
        float left = pow(1.0 - clamp(strength, 0.0, 0.97), density);
        float veil = halo * 0.22 * clamp(strength, 0.0, 0.97) * (1.0 - min(1.0, dryness * 1.5));
        return float2(max(cover * (1.0 - left), veil), clamp(0.7 + 0.35 * density, 0.6, 1.7));
    }

    // Médiums : humidité, poils, supports (voir PaintMedia.swift).

    /// Humidité du texel `p` de la toile (carte de demi-résolution), voir `WetSurface.wetness`.
    static float wetness(texture2d<float> wet, uint2 p, float now) {
        uint2 q = min(p / 2u, uint2(wet.get_width() - 1, wet.get_height() - 1));
        return clamp((wet.read(q).r - now) / WET_RAMP, 0.0, 1.0);
    }

    /// Voir `WetSurface.dampness`.
    static float dampness(float wet) {
        if (wet <= 0.0 || wet >= 0.75) { return 0.0; }
        return sin(PI * min(1.0, wet / 0.75));
    }

    /// Voir `WetSurface.spreadFactor`.
    static float spreadFactor(float wet, float spread, float3 d, float radius, float pixel) {
        if (wet <= 0.0 || spread <= 0.0) { return 1.0; }
        float scale = 2.5 / max(radius, 1e-6);
        float fingers = clamp(0.35 + 1.3 * waterFbm(d * scale, 1.0, 59.0, 4, pixel * scale), 0.0, MAX_FINGERS);
        return 1.0 + spread * wet * fingers;
    }

    static float mediumUnit(int a, int b, int c) { return float(waterHash(int3(a, b, c))) / 4294967296.0; }

    /// Voir `BristleTip.ridge`.
    static float bristleRidge(float v, float count, int seed, float strength) {
        float bi = (v + 1.0) * 0.5 * count;
        float i = floor(bi);
        float f = bi - i;
        int ii = int(i);
        float a = mediumUnit(ii, 7, seed);
        float b = a + (mediumUnit(ii + 1, 7, seed) - a) * (f * f * (3.0 - 2.0 * f));
        float groove = 0.5 + 0.5 * cos(2.0 * PI * bi);
        float raw = clamp(0.35 + 0.65 * b * (0.55 + 0.45 * groove), 0.0, 1.0);
        return 0.8 + (raw - 0.8) * strength;
    }

    /// Voir `BristleTip.charge`.
    static float bristleCharge(float v, float count, float travel, int seed) {
        int t = int(floor((v + 1.0) * 0.25 * count));
        float k = floor(travel);
        float f = travel - k;
        int kk = int(k);
        float a = mediumUnit(t, kk * 7 + 11, seed);
        float b = mediumUnit(t, kk * 7 + 18, seed);
        return a + (b - a) * (f * f * (3.0 - 2.0 * f));
    }

    /// Tampon à poils au point (x, y) du plan tangent, en rayons (voir `BristleTip.texel`). Faux hors du tampon.
    /// b0 = cos, sin de l'angle, nombre de touffes, charge ; b1 = distance parcourue, tirage, brosse plate, marque.
    static bool bristleTexel(float x, float y, float4 b0, float4 b1, float soft, thread float& coverage, thread float& contact,
                             thread float& ridge, thread float& shade, thread float& weight) {
        float c = b0.x, s = b0.y, count = b0.z, load = b0.w;
        float u = x * c + y * s;
        float v = -x * s + y * c;
        bool flat = b1.z > 0.5;
        float depth = flat ? 0.32 : 0.75;
        float footprint;
        if (flat) {
            if (abs(v) >= 1.0 || abs(u) >= depth) { return false; }
            footprint = waterStep(1.0, 1.0 - soft, abs(v)) * waterStep(depth, depth - min(soft, depth * 0.45), abs(u));
        } else {
            float e = sqrt((u / depth) * (u / depth) + v * v);
            if (e >= 1.0) { return false; }
            footprint = waterStep(1.0, 1.0 - 1.4 * soft, e);
        }
        if (footprint <= 0.0) { return false; }
        int seed = int(b1.y);
        float strength = b1.w;
        float amount = clamp((load + 0.35 - (1.0 - bristleCharge(v, count, b1.x, seed)) * 0.6 * strength) * 2.2, 0.0, 1.0);
        if (amount <= 0.0) { return false; }
        float crest = bristleRidge(v, count, seed, strength);
        float e = 0.6 / count;
        float q = (abs(v) - 0.84) / 0.1;
        float lip = 0.035 * min(1.0, load * 1.5) * (-2.0 * q) * exp(-q * q) / 0.1 * (v < 0.0 ? -1.0 : 1.0);
        float slope = (bristleRidge(v + e, count, seed, strength) - bristleRidge(v - e, count, seed, strength)) / (2.0 * e) / count + lip;
        shade = clamp(-slope * (0.62 * s + 0.78 * c) * 2.2, -1.0, 1.0);
        coverage = footprint * amount * (0.6 + 0.4 * crest);
        contact = footprint;
        ridge = crest * amount;
        weight = footprint * amount;
        return true;
    }

    /// Grain du papier à dessin (voir `PaintSurface.tooth`).
    static float paperTooth(float3 d, float scale) {
        float3 p = d / max(scale, 1e-6);
        float a = waterNoise(p + float3(1.3, -0.91, 1.17));
        float b = waterNoise(p * 2.0 + float3(7.1, -4.97, 2.97));
        float c = waterNoise(p * (1.0 / 3.0) + float3(3.7, -2.59, 1.92));
        return clamp(0.5 + 0.5 * a + 0.32 * b + 0.28 * c, 0.0, 1.0);
    }

    static float weaveProfile(float d) {
        float t = 1.0 - (2.15 * d) * (2.15 * d);
        return t > 0.0 ? sqrt(t) : 0.0;
    }

    static float weaveArch(float d) { return pow(max(1e-6, cos(PI * d)), 0.35); }

    /// Armure toile dans un plan (voir `PaintSurface.weave`).
    static float weave(float u, float v, float plane) {
        float i = floor(u), j = floor(v);
        float dx = u - i - 0.5, dy = v - j - 0.5;
        bool warpOver = ((int(i) + int(j)) & 1) == 0;
        float warp = 0.8 + 0.3 * waterNoise(float3(i * 1.37 + 0.5, v * 0.21, 5.1 + plane * 13.0));
        float weft = 0.8 + 0.3 * waterNoise(float3(u * 0.19, j * 1.29 + 0.5, 9.7 + plane * 13.0));
        float knot = 0.55 + 0.6 * mediumUnit(int(i), int(j), int(plane) + 91);
        float top = (warpOver ? weaveProfile(dx) * weaveArch(dy) * warp : weaveProfile(dy) * weaveArch(dx) * weft) * knot;
        float under = warpOver ? weaveProfile(dy) * 0.4 * weft : weaveProfile(dx) * 0.4 * warp;
        float fuzz = 0.07 * waterNoise(float3(u * 4.4, v * 4.4, 2.2 + plane * 13.0));
        return clamp(max(top, under) * 0.9 + fuzz + 0.05, 0.0, 1.0);
    }

    /// Hauteur de la toile (voir `PaintSurface.canvas`).
    static float canvasHeight(float3 d, float pitch) {
        float3 w = abs(d);
        w = w * w;
        w = w * w;
        w = w * w;
        w /= (w.x + w.y + w.z);
        float s = 1.0 / max(pitch, 1e-6);
        float h = 0.0, kept = 0.0;
        if (w.x > 0.01) { h += w.x * weave(d.z * s, d.y * s, 0.0); kept += w.x; }
        if (w.y > 0.01) { h += w.y * weave(d.x * s, d.z * s, 1.0); kept += w.y; }
        if (w.z > 0.01) { h += w.z * weave(d.x * s, d.y * s, 2.0); kept += w.z; }
        return h / max(kept, 1e-6);
    }

    /// Graphite : opacité (x) et reflet (y), voir `MediumStyle.graphite`.
    static float2 graphiteDeposit(constant Stroke& stroke, float4 before, float4 m, float3 c, float3 d) {
        float soft = clamp(stroke.medium2.y, 0.0, 1.0);
        float scale = max(stroke.medium2.z, 2.5 * stroke.medium2.w);
        float height = paperTooth(d, scale);
        float a0 = before.w;
        float same = 0.0;
        if (a0 > 0.01) { same = clamp(1.0 - 4.0 * length(before.rgb / a0 - c), 0.0, 1.0); }
        float held = a0 * same;
        float level = 0.92 - m.y * (0.5 + 0.4 * soft) - 0.35 * held;
        float grained = waterStep(level - 0.22, level + 0.22, height);
        float even = waterStep(level - 0.4, level + 0.4, 0.5);
        float lead = stroke.medium1.x;
        float contrast = lead > 0.0 ? 0.3 + 0.7 * waterStep(1.5, 4.0, lead / scale) : 1.0;
        float peaks = even + (grained - even) * contrast;
        float valley = 0.1 * soft * m.y;
        float rub = 1.0 - exp(-m.x * (2.2 + 2.8 * soft));
        float cover = (peaks + valley * (1.0 - peaks)) * rub * (0.7 + 0.25 * soft);
        float darkest = 0.55 + 0.37 * soft;
        float room = max(0.0, darkest - held) / max(1e-3, 1.0 - held);
        float alpha = clamp(cover * room, 0.0, 1.0);
        return float2(alpha, 1.0 + 0.25 * waterStep(0.6, 0.95, held + alpha));
    }

    /// Peinture : couleur (rgb) et opacité (w), voir `MediumStyle.paint`. `wet` : humidité de la peinture dessous.
    static float4 paintDeposit(constant Stroke& stroke, float4 before, float4 m, float3 c, float3 d, float wet) {
        if (m.x <= 0.002) { return float4(c, 0.0); }
        float thick = m.x * stroke.medium0.z;
        float pixel = stroke.medium2.w;
        float pitch = max(stroke.medium1.w, 4.0 * pixel);
        float weaveGain = pixel > 0.0 ? clamp((pitch / pixel - 4.0) / 8.0, 0.0, 1.0) : 1.0;
        float grain = paperTooth(d, max(0.5 * pitch, 2.5 * pixel));
        float woven = weaveGain > 0.0 ? canvasHeight(d, pitch) : grain;
        float height = grain + (woven - grain) * weaveGain;
        float patchScale = 3.0 * pitch;
        float patch = waterFbm(d / patchScale, 1.0, 71.0, 3, stroke.medium2.w / patchScale);
        float level = 1.0 - 1.2 * thick + 0.3 * patch;
        float surface = 0.5 + (height - 0.5) * stroke.medium2.x * 0.55 + 0.7 * (m.z - 0.72);
        float cover = waterStep(level - 0.3, level + 0.3, surface) * m.y;
        float alpha = clamp(cover * (1.0 - exp(-3.5 * thick)), 0.0, 1.0) * stroke.medium0.w;
        float3 color = c;
        float pickup = stroke.medium1.x;
        float a0 = before.w;
        if (pickup > 0.0 && a0 > 0.01 && wet > 0.0) {
            float k = clamp(pickup * wet * a0 * (0.5 + 0.9 * (1.0 - m.z)) * (1.0 - 0.6 * min(1.0, thick)), 0.0, 0.9);
            color = pigmentMix(color, before.rgb / a0, k);
        }
        float relief = stroke.medium1.y;
        if (relief > 0.0) {
            float shade = m.w * relief;
            float x = clamp(m.w, 0.0, 1.0);
            float x3 = x * x * x;
            float lit = x3 * x3 * stroke.medium1.z * relief;
            color = color * clamp(1.0 + 0.45 * shade, 0.55, 1.5) + float3(lit * 0.3);
        }
        return float4(color, alpha);
    }

    static float toEncoded(float l) {
        float a = abs(l);
        float c = a <= 0.0031308 ? a * 12.92 : (a <= 1.0 ? 1.055 * pow(a, 1.0 / 2.4) - 0.055 : 1.0 + (a - 1.0) * SLOPE_AT_ONE);
        return l < 0.0 ? -c : c;
    }

    static float toLinear(float c) {
        float a = abs(c);
        float l = a <= 0.04045 ? a / 12.92 : (a <= 1.0 ? pow((a + 0.055) / 1.055, 2.4) : 1.0 + (a - 1.0) / SLOPE_AT_ONE);
        return c < 0.0 ? -l : l;
    }

    static float3 toEncoded3(float3 v) { return float3(toEncoded(v.x), toEncoded(v.y), toEncoded(v.z)); }
    static float3 toLinear3(float3 v) { return float3(toLinear(v.x), toLinear(v.y), toLinear(v.z)); }

    static float coverage(float distance, float radius, float hardness, float pixelSize) {
        float rho = distance / radius;
        float e = pixelSize / radius;
        float edge = clamp((1.0 - rho) / e + 0.5, 0.0, 1.0);
        if (hardness >= 1.0 || rho <= hardness) { return edge; }
        float t = min(1.0, (rho - hardness) / (1.0 - hardness));
        return edge * (1.0 - t * t * (3.0 - 2.0 * t));
    }

    static float sixth(float x) { float x2 = x * x; return x2 * x2 * x2; }

    /// Pinceau double en mode hauteur (voir `DualBlendMode.dualHeight`).
    static float dualHeight(float amount, float b) {
        float a = clamp(amount, 0.0, 1.0);
        float mid = 2.0 * (0.5 - abs(a - 0.5));
        float rise = 40.0 * max(0.2 - b, 0.0) * (sixth(a) + sixth(mid));
        return clamp(max(rise + 0.5 * a, (rise - a) * b + 2.0 * a), 0.0, 1.0);
    }

    /// Fusion de deux couvertures : pinceau double et grain (même ordre que `DualBlendMode.allCases`).
    static float combine(int mode, float p, float s) {
        float r;
        switch (mode) {
            case 0: r = p * s; break;
            case 1: r = min(p, s); break;
            case 2: r = p < 0.5 ? 2.0 * p * s : 1.0 - 2.0 * (1.0 - p) * (1.0 - s); break;
            case 3: r = s >= 1.0 ? (p > 0.0 ? 1.0 : 0.0) : p / (1.0 - s); break;
            case 4: r = s <= 0.0 ? 0.0 : 1.0 - (1.0 - p) / s; break;
            case 5: r = p + s - 1.0; break;
            case 6: r = (p + s - 1.0) / 0.1; break;
            case 7: r = p - s; break;
            case 8: r = p + (1.0 - p) * s; break;
            case 9: r = max(p, s); break;
            case 10: r = abs(p - s); break;
            case 11: r = min(1.0, p / max(s, 0.00006103515625)); break;
            case 12: case 13: r = dualHeight(p, s); break;
            default: r = p * s; break;
        }
        return clamp(r, 0.0, 1.0);
    }

    /// Grain combiné à un tampon (voir `DualBlendMode.grainCombine`).
    static float grainCombine(int mode, float a, float g, float depth) {
        if (a <= 0.0) { return 0.0; }
        float h = 12.0 * a * depth;
        if (mode == 12) { return clamp(h - g, 0.0, 1.0); }
        if (mode == 13) { return clamp(max(h * (1.0 - g), clamp(h - g, 0.0, 1.0)), 0.0, 1.0); }
        return clamp(a + depth * (combine(mode, a, g) - a), 0.0, 1.0);
    }

    /// Couverture du dab au texel `gid` de sa zone (forme × grain) ; faux si le texel est hors du dab.
    static bool dabTexel(constant Dab& dab, int width, int height, uint2 gid,
                         texture2d<float> shape, texture2d<float> grain, sampler clampSampler, sampler repeatSampler,
                         thread uint2& p, thread float& a, thread float& ceiling) {
        if (gid.x >= uint(dab.region.z) || gid.y >= uint(dab.region.w)) { return false; }
        int x = (dab.region.x + int(gid.x)) % width;
        int y = dab.region.y + int(gid.y);

        float theta = (float(y) + 0.5) / float(height) * PI;
        float phi = ((float(x) + 0.5) / float(width) - 0.5) * 2.0 * PI;
        float s = sin(theta);
        float3 d = float3(s * sin(phi), cos(theta), -s * cos(phi));

        float3 c = dab.center.xyz;
        float cosA = dot(c, d);
        if (cosA < dab.params.z) { return false; }
        float3 tangent = d - c * cosA;
        float sinA = length(tangent);
        float distance = atan2(sinA, cosA);
        // Coordonnées du plan tangent (azimutal équidistant) : pour la forme et pour le grain mobile.
        float px = 0.0, py = 0.0;
        float pixel = dab.params.y;
        bool squashed = dab.squash.z < 1.0;
        if (dab.tip.z > 0.5 || dab.tip.w > 1.5 || squashed) {
            float3 east = cross(c, float3(0.0, 1.0, 0.0));
            east = length(east) < 1e-6 ? float3(1.0, 0.0, 0.0) : normalize(east);
            float3 north = cross(east, c);
            float k = sinA > 1e-7 ? distance / sinA : 1.0;
            px = dot(tangent, east) * k;
            py = dot(tangent, north) * k;
        }
        if (squashed) {
            // Ellipse (peinture sur un plan) : le point est ramené dans le repère du disque (voir `DabSquash.unsquash`).
            float along = (px * dab.squash.x + py * dab.squash.y) / dab.squash.z;
            float across = -px * dab.squash.y + py * dab.squash.x;
            distance = sqrt(along * along + across * across);
            if (distance > 1e-7) {
                float slope = along / dab.squash.z;
                pixel *= sqrt(slope * slope + across * across) / distance;
            }
            px = along * dab.squash.x - across * dab.squash.y;
            py = along * dab.squash.y + across * dab.squash.x;
        }
        if (dab.tip.z > 0.5) {
            // Forme : tournée, retournée, écrasée selon la rondeur, ramenée au carré [-1, 1]².
            float qx = (px * dab.tip.x + py * dab.tip.y) / dab.center.w / dab.extra.y;
            if (dab.grain.z > 0.5) { qx = -qx; }
            float qy = (-px * dab.tip.y + py * dab.tip.x) / dab.center.w / max(0.05, dab.grain.w);
            if (abs(qx) > 1.0 || abs(qy) > 1.0) { return false; }
            a = shape.sample(clampSampler, float2((qx + 1.0) * 0.5, (1.0 - qy) * 0.5), level(dab.extra.z)).r;
        } else {
            a = coverage(distance, dab.center.w, dab.params.x, pixel);
        }
        if (a <= 0.0) { return false; }
        ceiling = a;
        if (dab.tip.w > 1.5) {
            // Grain mobile : dans le repère du tampon, tourné et décalé.
            float gu = (px * dab.grain2.z + py * dab.grain2.w) * dab.grain.x + dab.grain2.x;
            float gv = (-px * dab.grain2.w + py * dab.grain2.z) * dab.grain.x + dab.grain2.y;
            float g = grain.sample(repeatSampler, float2(gu, gv), level(dab.extra.w)).r;
            a = grainCombine(int(dab.extra.x), a, g, dab.grain.y);
        } else if (dab.tip.w > 0.5) {
            // Grain fixé à la sphère : trois projections planes mélangées (poids |d|^4).
            float3 w = abs(d);
            w = w * w;
            w = w * w;
            w /= (w.x + w.y + w.z);
            float s = dab.grain.x;
            float g = w.x * grain.sample(repeatSampler, d.yz * s, level(dab.extra.w)).r
                    + w.y * grain.sample(repeatSampler, d.xz * s, level(dab.extra.w)).r
                    + w.z * grain.sample(repeatSampler, d.xy * s, level(dab.extra.w)).r;
            a = grainCombine(int(dab.extra.x), a, g, dab.grain.y);
        }
        p = uint2(x, y);
        return a > 0.0;
    }

    /// Couleur `color` (opacité `sa` déjà multipliée) posée sur `dst` : même calcul que `SphericalRasterizer`.
    static float4 blendOver(float4 dst, float3 color, float sa, bool erase, bool linearSpace) {
        if (erase) { return dst * (1.0 - sa); }
        if (linearSpace) { return float4(color * sa, sa) + dst * (1.0 - sa); }
        float da = dst.w;
        float outA = sa + da * (1.0 - sa);
        if (outA <= 0.0) { return float4(0.0); }
        float3 src = toEncoded3(color);
        float3 below = da > 0.0 ? toEncoded3(dst.rgb / da) : float3(0.0);
        float3 mixed = (src * sa + below * (da * (1.0 - sa))) / outA;
        return float4(toLinear3(mixed) * outA, outA);
    }

    /// Fusion Multiplier du pinceau (voir `SphericalRasterizer.blendMultiply`).
    static float4 blendMultiply(float4 dst, float3 color, float sa, bool linearSpace) {
        float da = dst.w;
        float outA = sa + da * (1.0 - sa);
        if (outA <= 0.0) { return float4(0.0); }
        float3 below = da > 0.0 ? dst.rgb / da : float3(0.0);
        float3 cs = linearSpace ? color : toEncoded3(color);
        float3 cb = linearSpace ? below : toEncoded3(below);
        float3 mixed = (cs * (sa * (1.0 - da)) + cs * cb * (sa * da) + cb * (da * (1.0 - sa))) / outA;
        return float4((linearSpace ? mixed : toLinear3(mixed)) * outA, outA);
    }

    /// Ajoute un tampon d'opacité `o` et de flux `flow` au masque (voir `StrokeMask.accumulate`).
    /// `cap` : opacité avant le grain (plafond d'un glacis).
    static void accumulateMask(thread float4& m, float o, float flow, bool secondary, float cap) {
        float f = o * flow;
        if (secondary) {
            m.z += f * (1.0 - m.z);
            m.w = max(m.w, cap);
        } else {
            m.x += f * (1.0 - m.x);
            m.y = max(m.y, cap);
        }
    }

    /// Voir `StrokeMask.riseHeld`.
    static float riseHeld(float x, float laid) {
        if (x <= laid) { return x; }
        return laid + min(laid / 0.015686275, 1.0) * (x - laid);
    }

    /// Bords humides (voir `StrokeMask.wetEdged`).
    static float wetEdged(float a, float amount) {
        if (amount <= 0.0 || a <= 0.0) { return a; }
        float x = 4.5 * a;
        float pooled;
        if (x < 0.5) {
            float x2 = x * x;
            pooled = x2 * (1.0 / 6.0 - x2 / 120.0 + x2 * x2 / 5040.0);
        } else {
            pooled = 1.0 - abs(sin(x) / x);
        }
        return clamp(a + min(1.0, amount) * (pooled - a), 0.0, 1.0);
    }

    static float4 lockAlpha(float4 dst, float4 original) {
        return (original.w > 0.0 && dst.w > 0.0) ? float4(dst.rgb / dst.w * original.w, original.w) : original;
    }

    kernel void stampDab(texture2d<float, access::read_write> layer [[texture(0)]],
                         texture2d<float> shape [[texture(1)]],
                         texture2d<float> grain [[texture(2)]],
                         sampler clampSampler [[sampler(0)]],
                         sampler repeatSampler [[sampler(1)]],
                         constant Dab& dab [[buffer(0)]],
                         uint2 gid [[thread_position_in_grid]]) {
        uint2 p;
        float a;
        float ceiling;
        if (!dabTexel(dab, int(layer.get_width()), int(layer.get_height()), gid, shape, grain, clampSampler, repeatSampler, p, a, ceiling)) { return; }
        float4 original = layer.read(p);
        float4 dst = blendOver(original, dab.color.rgb, a * dab.color.w, dab.params.w > 0.5, dab.options.x > 0.5);
        if (dab.options.y > 0.5) { dst = lockAlpha(dst, original); }
        layer.write(dst, p);
    }

    /// Accumule le dab dans le masque du trait (voir `StrokeMask.accumulate`).
    kernel void stampMask(texture2d<float, access::read_write> mask [[texture(0)]],
                          texture2d<float> shape [[texture(1)]],
                          texture2d<float> grain [[texture(2)]],
                          sampler clampSampler [[sampler(0)]],
                          sampler repeatSampler [[sampler(1)]],
                          constant Dab& dab [[buffer(0)]],
                          uint2 gid [[thread_position_in_grid]]) {
        uint2 p;
        float a;
        float ceiling;
        if (!dabTexel(dab, int(mask.get_width()), int(mask.get_height()), gid, shape, grain, clampSampler, repeatSampler, p, a, ceiling)) { return; }
        float4 m = mask.read(p);
        accumulateMask(m, a * dab.color.w, dab.options.w, dab.options.z > 0.5, ceiling * dab.color.w);
        mask.write(m, p);
    }

    /// Comme `stampMask`, avec la couleur du dab déposée dans `colors` (voir `StrokeMask.depositColor`).
    kernel void stampMaskColor(texture2d<float, access::read_write> mask [[texture(0)]],
                               texture2d<float> shape [[texture(1)]],
                               texture2d<float> grain [[texture(2)]],
                               texture2d<float, access::read_write> colors [[texture(3)]],
                               sampler clampSampler [[sampler(0)]],
                               sampler repeatSampler [[sampler(1)]],
                               constant Dab& dab [[buffer(0)]],
                               uint2 gid [[thread_position_in_grid]]) {
        uint2 p;
        float a;
        float ceiling;
        if (!dabTexel(dab, int(mask.get_width()), int(mask.get_height()), gid, shape, grain, clampSampler, repeatSampler, p, a, ceiling)) { return; }
        float4 m = mask.read(p);
        float o = a * dab.color.w;
        bool secondary = dab.options.z > 0.5;
        float f = o * dab.options.w;
        if (!secondary && f > 0.0) {
            float added = f * (1.0 - m.x);
            float w = min(1.0, max(added / max(m.x + added, 1e-6), f));
            // Texel vierge : la couleur est posée telle quelle (l'ancien contenu de la texture n'est jamais lu).
            float3 c = w >= 1.0 ? dab.color.rgb : colors.read(p).rgb;
            if (w < 1.0) { c += (dab.color.rgb - c) * w; }
            colors.write(float4(c, 0.0), p);
        }
        accumulateMask(m, o, dab.options.w, secondary, ceiling * dab.color.w);
        mask.write(m, p);
    }

    /// Tampon d'un pinceau à médium (aquarelle, peinture) dans le masque et la couleur du trait (voir `MediumStamp.apply`).
    kernel void stampMedium(texture2d<float, access::read_write> mask [[texture(0)]],
                            texture2d<float, access::read_write> colors [[texture(3)]],
                            texture2d<float> wet [[texture(5)]],
                            constant Dab& dab [[buffer(0)]],
                            uint2 gid [[thread_position_in_grid]]) {
        if (gid.x >= uint(dab.region.z) || gid.y >= uint(dab.region.w)) { return; }
        int width = int(mask.get_width());
        int height = int(mask.get_height());
        int x = (dab.region.x + int(gid.x)) % width;
        int y = dab.region.y + int(gid.y);
        float theta = (float(y) + 0.5) / float(height) * PI;
        float phi = ((float(x) + 0.5) / float(width) - 0.5) * 2.0 * PI;
        float st = sin(theta);
        float3 d = float3(st * sin(phi), cos(theta), -st * cos(phi));
        float3 c = dab.center.xyz;
        float cosA = dot(c, d);
        if (cosA < dab.params.z) { return; }
        float3 tangent = d - c * cosA;
        float sinA = length(tangent);
        float distance = atan2(sinA, cosA);
        float r = dab.center.w, pixel = dab.params.y, o = dab.color.w, flow = dab.options.w;
        uint2 p = uint2(x, y);
        float4 m = mask.read(p);
        float3 brush = dab.color.rgb;
        if (int(dab.medium0.x + 0.5) == 1) {
            // Aquarelle : la touche s'étale dans le mouillé ; les couleurs se mélangent par masse de pigment.
            float spread = dab.medium0.y, backruns = dab.medium0.w;
            float wetHere = (spread > 0.0 || backruns > 0.0) ? wetness(wet, p, dab.medium3.x) : 0.0;
            float factor = spreadFactor(wetHere, spread, d, r, pixel);
            float a = coverage(distance, r * factor, dab.params.x * (1.0 - wetHere), pixel);
            if (a <= 0.0) { return; }
            float contact = a * o;
            float f = contact * flow;
            if (f > 0.0) {
                float4 col = m.w > 0.0 ? colors.read(p) : float4(brush, 0.0);
                float add = f * dab.medium0.z;
                if (add > 0.0) { col = float4(pigmentMix(col.rgb, brush, add / (col.w + add)), col.w + add); }
                colors.write(col, p);
            }
            m.x += f * (1.0 - m.x);
            m.y = max(m.y, contact);
            if (backruns > 0.0) { m.z = max(m.z, contact * dampness(wetHere) * backruns); }
            m.w += f;
            mask.write(m, p);
            return;
        }
        // Peinture : poils (ou tampon rond), couleur déposée comme `StrokeMask.depositColor`.
        float cov = 0.0, contact = 0.0, ridge = 0.0, shade = 0.0, weight = 0.0;
        bool bristles = dab.medium1.z >= 2.0;
        if (bristles) {
            float3 east = cross(c, float3(0.0, 1.0, 0.0));
            east = length(east) < 1e-6 ? float3(1.0, 0.0, 0.0) : normalize(east);
            float3 north = cross(east, c);
            float k = sinA > 1e-7 ? distance / sinA : 1.0;
            float px = dot(tangent, east) * k;
            float py = dot(tangent, north) * k;
            // Bord net : un texel et demi quelle que soit la taille (voir `BristleTip.edge`).
            float soft = min(0.14, max(0.02, 1.5 * pixel / max(r, 1e-9)));
            if (!bristleTexel(px / r, py / r, dab.medium1, dab.medium2, soft, cov, contact, ridge, shade, weight)) { return; }
        } else {
            float a = coverage(distance, r, dab.params.x, pixel);
            if (a <= 0.0) { return; }
            cov = a;
            contact = a;
            ridge = 0.8;
            weight = a;
        }
        float load = bristles ? dab.medium1.w : 1.0;
        float f = cov * o * flow * load;
        if (f > 0.0) {
            float added = f * (1.0 - m.x);
            float w = min(1.0, max(added / max(m.x + added, 1e-6), f));
            float3 col = w >= 1.0 ? brush : colors.read(p).rgb;
            if (w < 1.0) { col += (brush - col) * w; }
            colors.write(float4(col, 0.0), p);
        }
        m.x += f * (1.0 - m.x);
        m.y = max(m.y, contact * o);
        m.z = max(m.z, ridge);
        m.w += (shade - m.w) * min(1.0, weight * 0.5);
        mask.write(m, p);
    }

    /// Pose le trait : l'original d'avant le trait, avec la couleur à l'opacité du masque (voir `StrokeMask.composite`).
    kernel void applyStroke(texture2d<float, access::read_write> layer [[texture(0)]],
                            texture2d<float> original [[texture(1)]],
                            texture2d<float> mask [[texture(2)]],
                            texture2d<float> colors [[texture(3)]],
                            texture2d<float> strokeGrain [[texture(4)]],
                            texture2d<float> wet [[texture(5)]],
                            sampler repeatSampler [[sampler(0)]],
                            constant Stroke& stroke [[buffer(0)]],
                            constant int2* tiles [[buffer(1)]],
                            uint3 gid [[thread_position_in_grid]]) {
        int2 tile = tiles[gid.z];
        uint2 p = uint2(uint(tile.x) * 256u + gid.x, uint(tile.y) * 256u + gid.y);
        if (p.x >= layer.get_width() || p.y >= layer.get_height()) { return; }
        float4 m = mask.read(p);
        float4 before = original.read(p);
        // Peinture et graphite (voir `StrokeMask.mediumPixel`).
        int kind = int(stroke.medium0.x + 0.5);
        if (kind >= 2 && stroke.color.w < 0.5) {
            float theta = (float(p.y) + 0.5) / float(layer.get_height()) * PI;
            float phi = ((float(p.x) + 0.5) / float(layer.get_width()) - 0.5) * 2.0 * PI;
            float st = sin(theta);
            float3 d = float3(st * sin(phi), cos(theta), -st * cos(phi));
            float3 rgb = stroke.lock.y > 0.5 ? colors.read(p).rgb : stroke.color.rgb;
            float a = 0.0;
            if (kind == 2) {
                float wetHere = stroke.medium1.x > 0.0 ? wetness(wet, p, stroke.medium0.y) : 0.0;
                float4 laid = paintDeposit(stroke, before, m, rgb, d, wetHere);
                rgb = laid.rgb;
                a = laid.w;
            } else {
                float2 laid = graphiteDeposit(stroke, before, m, rgb, d);
                rgb *= laid.y;
                a = laid.x;
            }
            float4 out = before;
            if (a > 0.0) {
                out = stroke.lock.z > 0.5 ? blendMultiply(before, rgb, a, stroke.options.w > 0.5)
                                          : blendOver(before, rgb, a, false, stroke.options.w > 0.5);
                if (stroke.lock.x > 0.5) { out = lockAlpha(out, before); }
            }
            layer.write(out, p);
            return;
        }
        // Même ordre que `StrokeMask.alpha` : bords humides, grain texturé du trait, puis secondaire.
        float alpha = wetEdged(stroke.options.x > 0.5 ? min(m.x, m.y) : m.x, stroke.lock.w);
        int dual = int(stroke.options.z);
        if (stroke.grain.x > 0.5 && alpha > 0.0) {
            float theta = (float(p.y) + 0.5) / float(layer.get_height()) * PI;
            float phi = ((float(p.x) + 0.5) / float(layer.get_width()) - 0.5) * 2.0 * PI;
            float st = sin(theta);
            float3 d = float3(st * sin(phi), cos(theta), -st * cos(phi));
            float3 wt = abs(d);
            wt = wt * wt;
            wt = wt * wt;
            wt /= (wt.x + wt.y + wt.z);
            float sc = stroke.grain.y;
            float lod = stroke.grainExtra.x;
            float g = wt.x * strokeGrain.sample(repeatSampler, d.yz * sc, level(lod)).r
                    + wt.y * strokeGrain.sample(repeatSampler, d.xz * sc, level(lod)).r
                    + wt.z * strokeGrain.sample(repeatSampler, d.xy * sc, level(lod)).r;
            float laid = alpha;
            alpha = grainCombine(int(stroke.grain.w), alpha, g, stroke.grain.z);
            if (dual < 0) { alpha = riseHeld(alpha, laid); }
        }
        if (dual >= 0) {
            float s = stroke.options.y > 0.5 ? min(m.z, m.w) : m.z;
            alpha = combine(dual, alpha, s);
        }
        float tone = 1.0;
        if (stroke.water0.x > 0.5) {
            alpha = 0.0;
            if (m.y > 0.004) {
                float theta = (float(p.y) + 0.5) / float(layer.get_height()) * PI;
                float phi = ((float(p.x) + 0.5) / float(layer.get_width()) - 0.5) * 2.0 * PI;
                float st = sin(theta);
                // Force du pigment du texel : masse / flux (aquarelle à médium), sinon celle du trait.
                float strength = stroke.water2.w;
                if (stroke.lock.y > 0.5 && m.w > 1e-6) { strength = colors.read(p).w / m.w; }
                float2 laid = waterDeposit(stroke, m.y, m.x, float3(st * sin(phi), cos(theta), -st * cos(phi)), m.z, strength);
                alpha = laid.x;
                tone = laid.y;
            }
        }
        float4 dst = before;
        if (alpha > 0.0) {
            float3 rgb = stroke.lock.y > 0.5 ? colors.read(p).rgb : stroke.color.rgb;
            if (stroke.water0.x > 0.5) { rgb = pow(clamp(rgb, 0.0, 1.0), float3(tone)) * max(rgb, float3(1.0)); }
            dst = (stroke.lock.z > 0.5 && stroke.color.w < 0.5)
                ? blendMultiply(before, rgb, alpha, stroke.options.w > 0.5)
                : blendOver(before, rgb, alpha, stroke.color.w > 0.5, stroke.options.w > 0.5);
            if (stroke.lock.x > 0.5) { dst = lockAlpha(dst, before); }
        }
        layer.write(dst, p);
    }

    struct Smudge {
        float4 m0;
        float4 m1;
        float4 m2;
        float4 params;
    };

    // Texel de l'instantané, longitude bouclée, latitude bornée (comme `LayerSampler.texel`).
    static float4 snapshotTexel(texture2d<float, access::read> t, int x, int y) {
        int w = int(t.get_width());
        int h = int(t.get_height());
        x = ((x % w) + w) % w;
        y = clamp(y, 0, h - 1);
        return t.read(uint2(x, y));
    }

    // Lecture bilinéaire dans une direction (comme `LayerSampler.sample(direction:)`).
    static float4 snapshotSample(texture2d<float, access::read> t, float3 d) {
        float u = atan2(d.x, -d.z) / (2.0 * PI) + 0.5;
        float v = acos(clamp(d.y, -1.0, 1.0)) / PI;
        float fx = u * float(t.get_width()) - 0.5;
        float fy = v * float(t.get_height()) - 0.5;
        float x0 = floor(fx);
        float y0 = floor(fy);
        float tx = fx - x0;
        float ty = fy - y0;
        int ix = int(x0);
        int iy = int(y0);
        float4 top = mix(snapshotTexel(t, ix, iy), snapshotTexel(t, ix + 1, iy), tx);
        float4 bottom = mix(snapshotTexel(t, ix, iy + 1), snapshotTexel(t, ix + 1, iy + 1), tx);
        return mix(top, bottom, ty);
    }

    // Doigt : chaque texel du dab reprend la couleur lue à travers la rotation vers le dab précédent (voir `TiledLayer.smudge`).
    kernel void smudgeDab(texture2d<float, access::write> layer [[texture(0)]],
                          texture2d<float> shape [[texture(1)]],
                          texture2d<float> grain [[texture(2)]],
                          texture2d<float, access::read> snapshot [[texture(3)]],
                          constant Dab& dab [[buffer(0)]],
                          constant Smudge& sm [[buffer(1)]],
                          sampler clampSampler [[sampler(0)]],
                          sampler repeatSampler [[sampler(1)]],
                          uint2 gid [[thread_position_in_grid]]) {
        int width = int(layer.get_width());
        int height = int(layer.get_height());
        uint2 p = uint2(0, 0);
        float a = 0.0;
        float ceiling = 0.0;
        if (!dabTexel(dab, width, height, gid, shape, grain, clampSampler, repeatSampler, p, a, ceiling)) { return; }
        float theta = (float(p.y) + 0.5) / float(height) * PI;
        float phi = ((float(p.x) + 0.5) / float(width) - 0.5) * 2.0 * PI;
        float s = sin(theta);
        float3 d = float3(s * sin(phi), cos(theta), -s * cos(phi));
        float3 c = normalize(sm.m0.xyz * d.x + sm.m1.xyz * d.y + sm.m2.xyz * d.z);
        float reach = sm.params.y;
        float4 src = snapshotSample(snapshot, c);
        if (reach > 0.0) {
            float3 east = cross(c, float3(0.0, 1.0, 0.0));
            east = length(east) < 1e-6 ? float3(1.0, 0.0, 0.0) : normalize(east);
            float3 north = cross(east, c);
            for (int k = 0; k < 6; k++) {
                float angle = float(k) * PI / 3.0;
                float3 dir = east * cos(angle) + north * sin(angle);
                src += snapshotSample(snapshot, c * cos(reach) + dir * sin(reach));
            }
            src /= 7.0;
        }
        float4 dst = snapshot.read(p);
        float4 mixed = dst + (src - dst) * (a * sm.params.x);
        if (sm.params.z > 0.5 && mixed.w < dst.w) {
            mixed = mixed.w > 1e-6 ? float4(mixed.rgb * (dst.w / mixed.w), dst.w) : dst;
        }
        layer.write(mixed, p);
    }
    """
}

extension BrushEngine {
    static func tiles(columns: ClosedRange<Int>, rows: ClosedRange<Int>) -> [TileCoord] {
        let side = TileSize.side
        var out: [TileCoord] = []
        for ty in (rows.lowerBound / side)...(rows.upperBound / side) {
            for tx in (columns.lowerBound / side)...(columns.upperBound / side) { out.append(TileCoord(x: tx, y: ty)) }
        }
        return out
    }
}
