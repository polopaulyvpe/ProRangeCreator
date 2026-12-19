import Foundation

/// Exposition automatique du scan. Chaque image de la caméra est mesurée, et l'exposition (durée × sensibilité) suit la
/// lumière de ce qui est filmé : un coin sombre est éclairci, une fenêtre assombrie. Elle change par petits pas et seulement
/// quand l'écart est net, pour que deux photos voisines restent comparables. Chaque photo garde son exposition, et
/// l'assemblage les ramène toutes à la même échelle de lumière.
public struct ScanMeter: Sendable {
    /// Mesure d'une image.
    public struct Reading: Sendable, Equatable {
        /// Moyenne géométrique de la luminance linéaire (0…1).
        public var mean: Double
        /// Part des points brûlés et des points presque noirs.
        public var burnt: Double
        public var blocked: Double

        public init(mean: Double, burnt: Double, blocked: Double) {
            self.mean = mean
            self.burnt = burnt
            self.blocked = blocked
        }
    }

    /// Gris moyen visé (luminance linéaire).
    public static let target = 0.18
    /// Écart (EV) au-delà duquel l'exposition change, et écart où elle s'arrête une fois lancée.
    static let tolerance = 0.4
    static let settle = 0.12
    /// Pas le plus grand (EV) : la caméra le suit en quelques images.
    static let maxStep = 0.5

    /// Un réglage est en cours : il continue jusqu'à `settle`.
    private var adjusting = false

    public init() {}

    /// Luminance linéaire de chaque valeur encodée (courbe sRGB), en log2, plancher à 1/1024.
    private static let logLinear: [Double] = (0..<256).map { value in
        let v = Double(value) / 255
        let linear = v <= 0.04045 ? v / 12.92 : pow((v + 0.055) / 1.055, 2.4)
        return log2(Swift.max(linear, 1.0 / 1024))
    }

    /// Mesure des valeurs de luminance encodées (0…255).
    public static func read(_ values: some Sequence<UInt8>) -> Reading {
        var sum = 0.0
        var count = 0, high = 0, low = 0
        for value in values {
            sum += logLinear[Int(value)]
            if value > 238 { high += 1 } else if value < 34 { low += 1 }
            count += 1
        }
        guard count > 0 else { return Reading(mean: target, burnt: 0, blocked: 0) }
        let n = Double(count)
        return Reading(mean: exp2(sum / n), burnt: Double(high) / n, blocked: Double(low) / n)
    }

    /// Écart (EV) entre l'image et l'exposition voulue : positif s'il faut éclaircir.
    public static func correction(_ reading: Reading) -> Double {
        var ev = log2(target / Swift.max(reading.mean, 1e-4))
        // Une grande fenêtre ou une lampe brûlée : on n'éclaircit plus, et on assombrit si elle prend beaucoup de place.
        // Les photos sous-exposées (fourchette) gardent le détail des plus fortes lumières.
        if reading.burnt > 0.06 { ev = Swift.min(ev, 0) }
        if reading.burnt > 0.2 { ev = Swift.min(ev, -0.5) }
        return ev
    }

    /// Exposition à demander après une image prise à `exposure` ; nil : ne rien changer.
    public mutating func next(exposure: Double, reading: Reading) -> Double? {
        let ev = Self.correction(reading)
        if adjusting ? abs(ev) < Self.settle : abs(ev) < Self.tolerance {
            adjusting = false
            return nil
        }
        adjusting = true
        let step = Swift.min(Self.maxStep, Swift.max(-Self.maxStep, ev))
        return exposure * exp2(step)
    }
}
