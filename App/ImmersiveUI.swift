import CoreMotion
import PRCore
import QuartzCore
import SwiftUI
import simd

/// Regard au gyroscope : la vue sphère suit l'iPad, comme une fenêtre ouverte sur le panorama.
/// La hauteur vient de la gravité (absolue : l'horizon reste à sa place), l'azimut de la rotation de l'iPad autour
/// de la verticale (relatif : on part de la vue actuelle). Le roulis n'est pas suivi : l'horizon reste droit.
@MainActor
final class MotionLook {
    private let manager = CMMotionManager()
    private var lastTimestamp: TimeInterval?

    var isAvailable: Bool { manager.isDeviceMotionAvailable }

    func start() {
        guard manager.isDeviceMotionAvailable else { return }
        manager.deviceMotionUpdateInterval = 1.0 / 120
        manager.startDeviceMotionUpdates()
        lastTimestamp = nil
    }

    func stop() {
        manager.stopDeviceMotionUpdates()
        lastTimestamp = nil
    }

    /// Applique le dernier mouvement à la vue (appelé à chaque image).
    func step(_ view: inout ViewState) {
        guard let motion = manager.deviceMotion else { return }
        let g = motion.gravity
        let length = (g.x * g.x + g.y * g.y + g.z * g.z).squareRoot()
        guard length > 0.1 else { return }
        let gz = g.z / length
        // Dos de l'iPad (−Z de l'appareil) : vers le ciel quand l'écran regarde le sol (gravité vers +Z).
        let target = MotionLookMath.pitch(gravityZ: gz)
        view.pitch += (target - view.pitch) * 0.5
        // Rotation autour de la verticale (haut = −gravité), intégrée depuis la dernière image.
        let rate = motion.rotationRate
        let yawRate = MotionLookMath.yawRate(rotation: [rate.x, rate.y, rate.z], gravity: [g.x, g.y, g.z])
        if let last = lastTimestamp {
            let dt = Swift.min(0.1, Swift.max(0, motion.timestamp - last))
            view.yaw = MotionLookMath.wrap(view.yaw + yawRate * dt)
        }
        lastTimestamp = motion.timestamp
        view.roll = 0
    }
}

/// Calculs du regard au gyroscope (testés dans l'app : pas de CoreMotion sur le runner).
enum MotionLookMath {
    /// Hauteur de visée (radians) du dos de l'iPad, d'après la composante Z de la gravité normalisée.
    static func pitch(gravityZ: Double) -> Double {
        asin(Swift.min(1, Swift.max(-1, gravityZ)))
    }

    /// Vitesse de changement d'azimut (radians/s) : tourner l'iPad vers la gauche (sens direct vu d'en haut) fait
    /// diminuer l'azimut de la vue (l'azimut croît vers la droite).
    static func yawRate(rotation: SIMD3<Double>, gravity: SIMD3<Double>) -> Double {
        let length = simd_length(gravity)
        guard length > 1e-6 else { return 0 }
        let up = -gravity / length
        return -simd_dot(rotation, up)
    }

    static func wrap(_ angle: Double) -> Double {
        var a = angle.truncatingRemainder(dividingBy: 2 * .pi)
        if a > .pi { a -= 2 * .pi }
        if a < -.pi { a += 2 * .pi }
        return a
    }
}

extension CanvasSession {
    /// Active ou coupe le regard au gyroscope (vue sphère seulement).
    func setMotionLook(_ enabled: Bool) {
        if enabled {
            if mode != .sphere { setMode(.sphere) }
            let look = motionLook ?? MotionLook()
            guard look.isAvailable else {
                showToast("Gyroscope indisponible sur cet appareil")
                return
            }
            motionLook = look
            look.start()
            motionLookEnabled = true
            showToast("Bouge l'iPad pour regarder autour · à couper dans le menu de la vue")
        } else {
            motionLook?.stop()
            motionLookEnabled = false
            refreshViewInfo()
        }
    }

    /// Appelé à chaque image : la vue suit l'iPad.
    func stepMotionLook() {
        guard motionLookEnabled, let motionLook, mode == .sphere else { return }
        motionLook.step(&view)
    }
}
