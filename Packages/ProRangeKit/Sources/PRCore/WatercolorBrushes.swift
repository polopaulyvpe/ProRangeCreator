import Foundation

/// Pinceaux d'aquarelle de l'app. Chacun correspond à une technique réelle (lavis, mouillé sur mouillé, pigment
/// granuleux, pinceau sec, auréoles, glacis, projections) et règle autrement le même calcul : voir `WatercolorStyle`.
extension BuiltInBrushes {
    static let watercolorCategory = "Aquarelle"

    private static func watercolor(_ name: String, radius: Double, strength: Double,
                                   _ edit: (inout BrushSettings) -> Void) -> BuiltInBrush {
        // Bord assez net : la tache s'étale seulement dans le mouillé (voir `WetSurface`).
        var s = BrushSettings(radiusDegrees: radius, opacity: 1, hardness: 0.55, spacing: 0.1,
                              pressureAffectsSize: true, pressureAffectsOpacity: false, minimumSize: 0.1)
        s.name = name
        s.waterStrength = strength
        // Le trait charge la couche peu à peu : repasser ajoute du pigment sans refaire la tache.
        s.flow = 0.09
        s.pressureSizeAmount = 0.6
        s.multiplyBlend = true
        edit(&s)
        return BuiltInBrush(category: watercolorCategory, name: name, settings: s)
    }

    static func watercolorPack() -> [BuiltInBrush] {
        let drops = shape("Gouttes") { x, y in
            var v: Float = 0
            for i in 0..<15 {
                let cx = hash(i, 1, 511) * 1.6 - 0.8, cy = hash(i, 2, 511) * 1.6 - 0.8
                let r = 0.05 + 0.2 * pow(hash(i, 3, 511), 3)
                let d = ((x - cx) * (x - cx) + (y - cy) * (y - cy)).squareRoot()
                v = max(v, 1 - smoothstep(0, r, d))
            }
            return v
        }
        return [
            // Couche d'eau posée sur papier sec : bord net et foncé.
            watercolor("Lavis", radius: 4, strength: 0.5) { _ in },
            // Papier déjà mouillé : la couleur fuse en doigts irréguliers ; bord doux mais net, jamais flou (demande de Paul).
            watercolor("Mouillé sur mouillé", radius: 6, strength: 0.5) { s in
                s.hardness = 0.5
                s.waterSpread = 1
                s.waterSoftness = 0.2
                s.waterWobble = 0.9
                s.waterEdge = 0.1
                s.waterFlow = 1
                s.waterBlooms = 0.25
            },
            watercolor("Rond fin", radius: 0.9, strength: 0.68) { s in
                s.minimumSize = 0.04
                s.pressureSizeAmount = 1
                s.waterEdge = 0.9
                s.waterWobble = 0.35
                s.waterFlow = 0.5
                s.waterBlooms = 0
                s.taperEndLength = 2
                s.taperSize = 0.8
            },
            // Pigment lourd : il tombe dans les creux du papier.
            watercolor("Pigment granuleux", radius: 4, strength: 0.52) { s in
                s.waterGranulation = 1
                s.waterFlow = 0.8
                s.waterEdge = 0.5
                s.waterBlooms = 0.15
            },
            // Pinceau presque sec : il n'accroche que les crêtes ; appuyer dépose plus d'eau.
            watercolor("Pinceau sec", radius: 3, strength: 0.7) { s in
                s.waterDryness = 0.95
                s.waterWobble = 0.25
                s.waterEdge = 0.25
                s.waterBlooms = 0
                s.waterGranulation = 0.15
                s.waterFlow = 0.4
                s.pressureSizeAmount = 0.3
                s.pressureAffectsOpacity = true
                s.pressureOpacityAmount = 0.65
            },
            // Trop d'eau : elle repousse le pigment en séchant.
            watercolor("Auréoles", radius: 5.5, strength: 0.5) { s in
                s.waterBlooms = 1
                s.waterEdge = 0.8
                s.waterFlow = 1
            },
            // Pinceau gorgé d'eau sur une feuille droite : le trop-plein coule vers le bas.
            watercolor("Coulures", radius: 4, strength: 0.55) { s in
                s.drips = 0.8
                s.flow = 0.16
                s.waterFlow = 1
                s.waterEdge = 0.7
                s.waterBlooms = 0.3
                s.waterSpread = 0.8
            },
            // Couche très diluée et régulière, à superposer.
            watercolor("Glacis", radius: 7, strength: 0.24) { s in
                s.waterEdge = 0.4
                s.waterFlow = 0.35
                s.waterBlooms = 0
                s.waterGranulation = 0.2
                s.waterWobble = 0.3
            },
            watercolor("Projections", radius: 4, strength: 0.62) { s in
                s.shape = drops
                s.spacing = 1.1
                s.flow = 0.8
                s.scatter = 0.6
                s.rotationJitter = .pi
                s.randomFlip = true
                s.sizeJitter = 0.5
                s.pressureSizeAmount = 0.5
                s.waterEdge = 0.9
                s.waterWobble = 0.25
                s.waterBlooms = 0
            },
        ]
    }
}
