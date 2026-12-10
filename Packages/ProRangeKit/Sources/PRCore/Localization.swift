import Foundation

/// Traduction d'un texte calculé (libellé, message) d'après le catalogue `Localizable.xcstrings` de l'app.
/// Le texte français sert de clé ; sans traduction (ou dans les tests), il est rendu tel quel.
/// Les textes littéraux des vues SwiftUI sont traduits sans passer par ici.
public func tr(_ key: String) -> String {
    NSLocalizedString(key, bundle: .main, comment: "")
}
