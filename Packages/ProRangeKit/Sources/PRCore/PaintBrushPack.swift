import Foundation

/// Pinceaux d'huile et d'acrylique : de vrais médiums (voir `MediumStyle`, `BristleTip`). Les poils, la toile et la
/// charge du pinceau sont calculés ; aucune forme ni texture n'est reprise d'une autre app.
extension BuiltInBrushes {
    static let oilCategory = "Huile"
    static let acrylicCategory = "Acrylique"

    private static func paint(_ category: String, _ name: String, medium: PaintMedium, radius: Double,
                              _ edit: (inout BrushSettings) -> Void) -> BuiltInBrush {
        var s = BrushSettings(radiusDegrees: radius, opacity: 1, hardness: 0.8, spacing: 0.04,
                              pressureAffectsSize: true, pressureAffectsOpacity: false, minimumSize: 0.35)
        s.name = name
        s.paintMedium = medium
        s.pressureSizeAmount = 0.45
        s.pressureFlowAmount = 0.5
        s.flow = 0.7
        // La brosse se couche dans le sens du trait.
        s.followStroke = true
        if medium == .acrylic {
            s.paintDryTime = 40
            s.paintPickup = 0.25
            s.paintGloss = 0.2
            s.paintLoadLength = 12
        }
        edit(&s)
        return BuiltInBrush(category: category, name: name, settings: s)
    }

    static func paintPack() -> [BuiltInBrush] {
        [
            // MARK: Huile
            // Pâte épaisse, brosse plate : chaque poil laisse son sillon, la peinture fraîche se mêle au trait.
            paint(oilCategory, "Brosse plate", medium: .oil, radius: 2.5) { _ in },
            paint(oilCategory, "Brosse ronde", medium: .oil, radius: 2) { s in
                s.paintFlatBrush = false
                s.paintBristles = 16
                s.paintLoadLength = 14
            },
            // Pâte lissée au couteau : pas de poils, beaucoup de matière, un bord net.
            paint(oilCategory, "Couteau", medium: .oil, radius: 3) { s in
                s.paintBristleStrength = 0
                s.paintBody = 2.2
                s.paintRelief = 0.35
                s.paintGloss = 0.8
                s.paintPickup = 0.8
                s.paintLoadLength = 30
                s.hardness = 0.95
                s.pressureSizeAmount = 0.15
            },
            // Couche mince et transparente sur la peinture sèche : beaucoup de médium, peu de pigment. Elle couvre sans
            // trou (le médium remplit la toile) et laisse voir dessous.
            paint(oilCategory, "Glacis", medium: .oil, radius: 4) { s in
                s.paintFlatBrush = false
                s.paintBristles = 32
                s.paintBristleStrength = 0.35
                s.paintBody = 1.1
                s.opacity = 0.35
                s.paintPickup = 0.3
                s.paintRelief = 0.2
                s.paintLoadLength = 40
            },
            // Mélange à la toile : peu de peinture, le pinceau traîne surtout celle qui est fraîche.
            paint(oilCategory, "Mélangeur", medium: .oil, radius: 3) { s in
                s.paintFlatBrush = false
                s.paintBristles = 28
                s.paintBristleStrength = 0.5
                s.paintBody = 0.7
                s.opacity = 0.55
                s.paintPickup = 1
                s.paintLoadLength = 8
            },

            // MARK: Acrylique
            paint(acrylicCategory, "Brosse plate", medium: .acrylic, radius: 2.5) { _ in },
            paint(acrylicCategory, "Pinceau rond", medium: .acrylic, radius: 1.2) { s in
                s.paintFlatBrush = false
                s.paintBristles = 12
                s.paintBristleStrength = 0.6
                s.pressureSizeAmount = 0.8
                s.minimumSize = 0.15
                s.paintLoadLength = 16
            },
            // Presque vide : le trait se casse sur les fils de la toile.
            paint(acrylicCategory, "Brosse sèche", medium: .acrylic, radius: 3) { s in
                s.paintLoadLength = 4
                s.paintBody = 0.6
                s.paintCanvasDepth = 1
                s.paintRelief = 0.4
            },
            // Grand aplat couvrant et mat.
            paint(acrylicCategory, "Aplat", medium: .acrylic, radius: 6) { s in
                s.paintBristles = 40
                s.paintBristleStrength = 0.3
                s.paintBody = 1
                s.paintRelief = 0.2
                s.paintGloss = 0.1
                s.paintLoadLength = 30
                s.pressureSizeAmount = 0.2
            },
            // Gouache : mate et couvrante, un ton qui suit la pression, des bords doux aux poils fins, sans brillance.
            paint(acrylicCategory, "Gouache", medium: .acrylic, radius: 2.5) { s in
                s.paintFlatBrush = false
                s.paintBristles = 36
                s.paintBristleStrength = 0.45
                s.paintBody = 1.1
                s.paintRelief = 0.12
                s.paintGloss = 0
                s.paintCanvasDepth = 0.35
                s.paintPickup = 0.15
                s.paintDryTime = 25
                s.paintLoadLength = 22
                s.hardness = 0.6
                s.pressureFlowAmount = 0.8
            },
        ]
    }
}
