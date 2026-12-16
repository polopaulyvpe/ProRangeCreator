import Foundation

/// Pinceaux de dessin et de peinture fournis avec l'app : peu de pinceaux, tous différents. Noms, formes et grains sont
/// les nôtres, générés par calcul : rien n'est repris de Procreate ni d'une autre app.
extension BuiltInBrushes {

    /// Réglages de départ d'un pinceau du pack, ajustés par `edit`.
    private static func preset(radius: Double, hardness: Double = 0.8, spacing: Double, opacity: Double = 1,
                               _ edit: (inout BrushSettings) -> Void) -> BrushSettings {
        var s = BrushSettings(radiusDegrees: radius, opacity: opacity, hardness: hardness, spacing: spacing,
                              pressureAffectsSize: true, pressureAffectsOpacity: false, minimumSize: 0)
        edit(&s)
        s.refreshGrain()
        return s
    }

    /// Grain : image source et grain dérivé (contraste, luminosité).
    private static func setGrain(_ s: inout BrushSettings, _ texture: BrushTexture, scale: Double, depth: Double,
                                 moving: Bool = false, blend: DualBlendMode = .multiply) {
        s.grainSource = texture
        s.grainScaleDegrees = scale
        s.grainDepth = depth
        s.grainMoving = moving
        s.grainBlendMode = blend
    }

    static func drawingPack() -> [BuiltInBrush] {
        // MARK: Grains (raccordables)
        // Grains étendus : la taille des fibres est celle d'un papier, mais le motif ne revient que tous les 5 à 9 degrés.
        let paper = grain("Papier à dessin", size: 512) { u, v in
            let fine = fbm(u * 170, v * 170, octaves: 2, period: 170, seed: 301)
            let tooth = fbm(u * 46, v * 46, octaves: 3, period: 46, seed: 302)
            let patches = fbm(u * 7, v * 7, octaves: 2, period: 7, seed: 303) - 0.5
            return 0.1 + 1.1 * (0.6 * fine + 0.4 * tooth) + 0.25 * patches
        }
        let roughPaper = grain("Papier torchon", size: 512) { u, v in
            let pits = smoothstep(0.32, 0.55, fbm(u * 38, v * 38, octaves: 4, period: 38, seed: 311))
            return pits * (0.55 + 0.6 * fbm(u * 150, v * 150, octaves: 2, period: 150, seed: 312))
        }

        // MARK: Formes
        let charcoal = shape("Bâton de fusain") { x, y in
            let wobble = 0.12 * (fbm(x * 3 + 2, y * 3 + 2, octaves: 3, period: 64, seed: 351) - 0.5)
            let d = (x * x / 0.75 + y * y).squareRoot() + wobble
            let edge = 1 - smoothstep(0.7, 0.95, d)
            return edge * (0.55 + 0.6 * fbm(x * 9 + 4, y * 9 + 4, octaves: 3, period: 64, seed: 352))
        }
        let roundBristles = shape("Poils ronds") { x, y in
            let r = (x * x + y * y).squareRoot()
            let a = atan2(y, x)
            let hairs = fbm(cos(a) * 6 + 10, sin(a) * 6 + 10, octaves: 3, period: 64, seed: 361)
            return (1 - smoothstep(0.6, 0.95, r)) * (0.55 + 0.6 * hairs)
        }
        // Brosse plate : largeur en travers du trait (y), poils le long du trait (x), avec la forme qui suit le trait.
        let flatBristles = shape("Brosse plate") { x, y in
            let body = (1 - smoothstep(0.7, 0.92, abs(y))) * (1 - smoothstep(0.18, 0.32, abs(x)))
            let hairs = smoothstep(0.3, 0.62, fbm(3, y * 28 + 3, octaves: 3, period: 64, seed: 371))
            return body * (0.35 + 0.75 * hairs)
        }
        let oilBristles = shape("Brosse à huile") { x, y in
            let body = (1 - smoothstep(0.62, 0.9, abs(y))) * (1 - smoothstep(0.25, 0.45, abs(x)))
            let hairs = smoothstep(0.25, 0.7, fbm(x * 2 + 5, y * 20 + 5, octaves: 4, period: 64, seed: 381))
            return body * (0.4 + 0.7 * hairs)
        }
        let pastelStick = shape("Bâton de pastel") { x, y in
            let body = (1 - smoothstep(0.75, 0.95, abs(y))) * (1 - smoothstep(0.45, 0.7, abs(x)))
            return body * (0.5 + 0.6 * fbm(x * 7 + 6, y * 7 + 6, octaves: 3, period: 64, seed: 431))
        }

        // Courbes de pression courantes.
        let soft = PressureCurve(points: [[0, 0], [0.35, 0.5], [1, 1]])
        let firm = PressureCurve(points: [[0, 0], [0.6, 0.4], [1, 1]])

        return [
            // MARK: Dessin
            BuiltInBrush(category: "Dessin", name: "Crayon HB", settings: preset(radius: 0.3, hardness: 0.7, spacing: 0.08, opacity: 0.85) { s in
                s.name = "Crayon HB"
                setGrain(&s, paper, scale: 4.6, depth: 0.85)
                s.pressureAffectsOpacity = true
                s.pressureOpacityAmount = 0.7
                s.pressureSizeAmount = 0.5
                s.rendering = .intenseGlaze
                s.flow = 0.6
                s.tiltSize = 2
                s.tiltOpacity = 0.4
                s.tiltAngleDegrees = 35
                s.pressureCurve = soft
            }),
            BuiltInBrush(category: "Dessin", name: "Crayon gras 6B", settings: preset(radius: 0.55, hardness: 0.5, spacing: 0.08, opacity: 0.95) { s in
                s.name = "Crayon gras 6B"
                setGrain(&s, roughPaper, scale: 6, depth: 0.9)
                s.pressureAffectsOpacity = true
                s.pressureOpacityAmount = 0.8
                s.pressureSizeAmount = 0.4
                s.rendering = .intenseGlaze
                s.flow = 0.7
                s.tiltSize = 2.5
                s.tiltOpacity = 0.5
                s.tiltAngleDegrees = 30
                s.pressureCurve = soft
            }),
            BuiltInBrush(category: "Dessin", name: "Fusain", settings: preset(radius: 0.9, hardness: 0.6, spacing: 0.06, opacity: 0.95) { s in
                s.name = "Fusain"
                s.shape = charcoal
                s.rotationJitter = .pi
                setGrain(&s, roughPaper, scale: 7, depth: 0.95)
                s.pressureAffectsOpacity = true
                s.pressureOpacityAmount = 0.7
                s.pressureSizeAmount = 0.3
                s.rendering = .intenseGlaze
                s.flow = 0.6
                s.tiltSize = 2
                s.tiltAngleDegrees = 30
            }),
            BuiltInBrush(category: "Dessin", name: "Pastel sec", settings: preset(radius: 1.4, hardness: 0.6, spacing: 0.05, opacity: 0.9) { s in
                s.name = "Pastel sec"
                s.shape = pastelStick
                s.followStroke = true
                s.rotationJitter = 0.3
                setGrain(&s, roughPaper, scale: 8.5, depth: 0.95, blend: .linearBurn)
                s.pressureAffectsOpacity = true
                s.pressureOpacityAmount = 0.6
                s.pressureSizeAmount = 0.3
                s.rendering = .intenseGlaze
                s.flow = 0.7
            }),
            // MARK: Encre
            BuiltInBrush(category: "Encre", name: "Plume", settings: preset(radius: 0.6, hardness: 1, spacing: 0.04) { s in
                s.name = "Plume"
                s.pressureSizeAmount = 1
                s.taperStartLength = 2
                s.taperEndLength = 3
                s.taperSize = 0.9
                s.streamLine = 0.08
                s.pressureCurve = soft
            }),
            BuiltInBrush(category: "Encre", name: "Feutre fin", settings: preset(radius: 0.18, hardness: 1, spacing: 0.04) { s in
                s.name = "Feutre fin"
                s.pressureAffectsSize = false
                s.streamLine = 0.1
            }),
            BuiltInBrush(category: "Encre", name: "Pinceau à encre", settings: preset(radius: 1.2, hardness: 0.95, spacing: 0.03) { s in
                s.name = "Pinceau à encre"
                s.pressureSizeAmount = 1
                s.pressureCurve = firm
                s.taperStartLength = 3
                s.taperEndLength = 5
                s.taperSize = 1
                s.shape = shape("Pointe de pinceau") { x, y in 1 - smoothstep(0.85, 0.98, (x * x + y * y / 0.55).squareRoot()) }
                s.shapeRoundness = 0.7
                s.followStroke = true
                s.streamLine = 0.1
            }),
            // MARK: Peinture
            BuiltInBrush(category: "Peinture", name: "Rond dur", settings: preset(radius: 2, hardness: 0.9, spacing: 0.08) { s in
                s.name = "Rond dur"
                s.minimumSize = 0.15
            }),
            BuiltInBrush(category: "Peinture", name: "Aérographe doux", settings: preset(radius: 6, hardness: 0, spacing: 0.08, opacity: 0.4) { s in
                s.name = "Aérographe doux"
                s.pressureAffectsSize = false
                s.pressureAffectsOpacity = true
            }),
            BuiltInBrush(category: "Peinture", name: "Huile", settings: preset(radius: 2.5, hardness: 0.8, spacing: 0.03) { s in
                s.name = "Huile"
                s.shape = oilBristles
                s.followStroke = true
                s.shapeRotationDegrees = 90
                s.rendering = .intenseGlaze
                s.flow = 0.45
                s.pressureFlowAmount = 0.7
                s.pressureSizeAmount = 0.5
                s.sizeJitter = 0.1
                setGrain(&s, paper, scale: 6, depth: 0.4)
            }),
            BuiltInBrush(category: "Peinture", name: "Gouache", settings: preset(radius: 3, hardness: 0.65, spacing: 0.05) { s in
                s.name = "Gouache"
                s.shape = roundBristles
                s.rotationJitter = .pi
                s.pressureSizeAmount = 0.5
                s.flow = 0.85
                s.pressureFlowAmount = 0.4
                setGrain(&s, paper, scale: 9, depth: 0.3)
            }),
            BuiltInBrush(category: "Peinture", name: "Brosse plate", settings: preset(radius: 2.5, hardness: 0.8, spacing: 0.03, opacity: 0.95) { s in
                s.name = "Brosse plate"
                s.shape = flatBristles
                s.followStroke = true
                s.shapeRotationDegrees = 90
                s.pressureSizeAmount = 0.4
                s.flow = 0.8
                s.pressureFlowAmount = 0.6
                setGrain(&s, paper, scale: 5, depth: 0.35)
            }),
            // MARK: Ciel
            BuiltInBrush(category: "Ciel", name: "Lueur", settings: preset(radius: 3, hardness: 0, spacing: 0.08, opacity: 0.35) { s in
                s.name = "Lueur"
                s.pressureAffectsSize = false
                s.pressureAffectsOpacity = true
                s.pressureOpacityAmount = 1
                s.rendering = .intenseGlaze
                s.flow = 0.2
            }),
        ]
    }
}
