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

    /// Crayon graphite (voir `MediumStyle.graphite`) : `grade` de 0 (mine dure) à 1 (mine tendre).
    private static func graphite(_ name: String, grade: Double, radius: Double) -> BuiltInBrush {
        // Trait franc : la mine laisse un bord net, que le grain du papier casse (jamais flou).
        BuiltInBrush(category: "Dessin", name: name, settings: preset(radius: radius, hardness: 0.85, spacing: 0.05, opacity: 1) { s in
            s.name = name
            s.paintMedium = .graphite
            s.graphiteGrade = grade
            // Grain du papier nettement plus fin que le trait : sinon le trait devient une ligne de points.
            s.graphiteToothDegrees = 0.06 + 0.04 * grade
            // La pression fonce le trait (la mine descend dans le grain) ; la largeur bouge à peine : une mine est rigide.
            s.pressureAffectsOpacity = true
            s.pressureOpacityAmount = 0.6
            s.pressureSizeAmount = 0.15
            s.minimumSize = 0.6
            s.flow = 0.3 + 0.25 * grade
            // Crayon couché pour ombrer : la mine s'élargit et appuie moins. Seulement au-delà de 55° depuis la verticale :
            // la main tient le Pencil entre 30 et 50°, et le trait changeait de largeur sans qu'on le veuille.
            s.tiltSize = 2
            s.tiltOpacity = 0.45
            s.tiltAngleDegrees = 55
            s.pressureCurve = PressureCurve(points: [[0, 0], [0.35, 0.5], [1, 1]])
        })
    }

    static func drawingPack() -> [BuiltInBrush] {
        // MARK: Grains (raccordables)
        // Grain étendu : la taille des fibres est celle d'un papier, mais le motif ne revient que tous les 5 à 9 degrés.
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
        let pastelStick = shape("Bâton de pastel") { x, y in
            let body = (1 - smoothstep(0.75, 0.95, abs(y))) * (1 - smoothstep(0.45, 0.7, abs(x)))
            return body * (0.5 + 0.6 * fbm(x * 7 + 6, y * 7 + 6, octaves: 3, period: 64, seed: 431))
        }

        // Courbes de pression courantes.
        let soft = PressureCurve(points: [[0, 0], [0.35, 0.5], [1, 1]])
        let firm = PressureCurve(points: [[0, 0], [0.6, 0.4], [1, 1]])

        return [
            // MARK: Dessin
            graphite("Crayon 2H", grade: 0.1, radius: 0.22),
            graphite("Crayon HB", grade: 0.38, radius: 0.28),
            graphite("Crayon 4B", grade: 0.68, radius: 0.36),
            graphite("Crayon 8B", grade: 0.95, radius: 0.48),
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
            // Pinceaux numériques de base (sans médium) : un rond net et un aérographe, pour les aplats et les dégradés.
            BuiltInBrush(category: "Encre", name: "Rond dur", settings: preset(radius: 2, hardness: 0.9, spacing: 0.08) { s in
                s.name = "Rond dur"
                s.minimumSize = 0.15
            }),
            BuiltInBrush(category: "Ciel", name: "Aérographe doux", settings: preset(radius: 6, hardness: 0, spacing: 0.08, opacity: 0.4) { s in
                s.name = "Aérographe doux"
                s.pressureAffectsSize = false
                s.pressureAffectsOpacity = true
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
