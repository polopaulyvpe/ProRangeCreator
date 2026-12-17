import QuartzCore
import UIKit

/// Affichage au plus tôt pendant un trait au Pencil (iPadOS 18 et plus).
///
/// D'ordinaire, une image est dessinée au début du rafraîchissement, avec les mesures du Pencil reçues jusque-là, puis
/// montrée au suivant. `UIUpdateLink` livre les mesures du Pencil une seconde fois, au milieu du rafraîchissement, et
/// demande une présentation immédiate : l'image est alors dessinée avec des points plus récents.
///
/// Pendant le trait, la vue Metal est mise en pause et dessinée d'ici. Si le système n'appelle pas ce lien (version plus
/// ancienne, refus), la vue garde ou reprend sa propre cadence : l'affichage ne s'arrête jamais.
@MainActor
final class LowLatencyInk {
    private weak var view: CanvasMTKView?
    /// `UIUpdateLink`, gardé sans type : il n'existe qu'à partir d'iPadOS 18.
    private var link: AnyObject?
    private var active = false
    private var lastTick: CFTimeInterval = 0
    private var watchdog: Timer?

    /// Témoin posé pendant le tout premier trait et retiré à la fin : s'il est encore là au lancement, l'app s'est arrêtée
    /// net à ce moment, et la fonction reste coupée. Peindre passe avant gagner quelques millisecondes.
    private static let witness = URL.applicationSupportDirectory.appending(path: "trait-faible-latence")
    private static var isBlocked = FileManager.default.fileExists(atPath: witness.path)
    private static var isProven = false

    init(view: CanvasMTKView) {
        self.view = view
    }

    /// Nouvel essai, quand la préférence est remise en marche à la main.
    static func forgetFailure() {
        try? FileManager.default.removeItem(at: witness)
        isBlocked = false
    }

    func begin() {
        guard #available(iOS 18.0, *), let view, !active, !Self.isBlocked else { return }
        if !Self.isProven {
            try? FileManager.default.createDirectory(at: .applicationSupportDirectory, withIntermediateDirectories: true)
            try? Data().write(to: Self.witness)
        }
        active = true
        lastTick = CACurrentMediaTime()
        let updates: UIUpdateLink
        if let known = link as? UIUpdateLink {
            updates = known
        } else {
            updates = UIUpdateLink(view: view)
            #if DEBUG
            // Preuve pour la CI (SmokeTest.swift) : l'ordre qui arrêtait l'app au premier trait.
            if CommandLine.arguments.contains("-oldLinkOrder") { updates.requiresContinuousUpdates = true }
            #endif
            // L'action d'abord : UIKit arrête l'app si un lien sans action demande des mises à jour continues.
            updates.addAction(to: .afterLowLatencyEventDispatch) { [weak self] _, _ in self?.tick() }
            updates.wantsLowLatencyEventDispatch = true
            updates.wantsImmediatePresentation = true
            updates.requiresContinuousUpdates = true
            link = updates
        }
        updates.isEnabled = true
        watchdog?.invalidate()
        watchdog = Timer.scheduledTimer(withTimeInterval: 0.1, repeats: true) { [weak self] _ in
            MainActor.assumeIsolated { self?.check() }
        }
    }

    func end() {
        guard active else { return }
        active = false
        watchdog?.invalidate()
        watchdog = nil
        if #available(iOS 18.0, *), let updates = link as? UIUpdateLink { updates.isEnabled = false }
        view?.isPaused = false
        if !Self.isProven {
            Self.isProven = true
            try? FileManager.default.removeItem(at: Self.witness)
        }
    }

    private func tick() {
        guard active, let view else { return }
        lastTick = CACurrentMediaTime()
        if !view.isPaused { view.isPaused = true }
        view.draw()
    }

    /// Plus aucun appel depuis un dixième de seconde : la vue reprend sa propre cadence.
    private func check() {
        if active, CACurrentMediaTime() - lastTick > 0.1 { view?.isPaused = false }
    }
}
