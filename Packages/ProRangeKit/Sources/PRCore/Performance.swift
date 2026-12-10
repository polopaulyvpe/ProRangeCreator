import Foundation

/// Mesures de fluidité prises dans l'app (pas de Mac ni d'Instruments) : temps par image CPU et GPU,
/// latence du Pencil, mémoire, et journal des images trop lentes avec l'opération en cours.
public struct PerformanceLog: Codable, Sendable {
    /// Une image affichée.
    public struct Frame: Codable, Sendable, Equatable {
        /// Instant (secondes depuis le début de la mesure).
        public var time: Double
        /// Intervalle depuis l'image précédente (ms).
        public var interval: Double
        /// Temps CPU de préparation de l'image (ms).
        public var cpu: Double
        /// Temps GPU (ms), quand il est connu.
        public var gpu: Double?

        public init(time: Double, interval: Double, cpu: Double, gpu: Double? = nil) {
            self.time = time
            self.interval = interval
            self.cpu = cpu
            self.gpu = gpu
        }
    }

    /// Une image trop lente, avec ce qui se passait.
    public struct Hitch: Codable, Sendable, Equatable {
        public var time: Double
        public var interval: Double
        public var cpu: Double
        public var gpu: Double?
        public var activity: String
        public var memoryMB: Double?
    }

    /// Images au-delà de ce délai (ms) : notées comme saccades (60 Hz : 16,7 ms ; marge pour la gigue).
    public var hitchThreshold: Double
    /// Taille de la fenêtre glissante des statistiques.
    public var window: Int
    public private(set) var frames: [Frame] = []
    public private(set) var hitches: [Hitch] = []
    /// Latences Pencil → pixel (ms), fenêtre glissante.
    public private(set) var inputLatencies: [Double] = []
    public private(set) var peakMemoryMB: Double = 0
    /// Plafond du journal des saccades (les plus anciennes partent).
    public var maxHitches = 500

    public init(hitchThreshold: Double = 20, window: Int = 240) {
        self.hitchThreshold = hitchThreshold
        self.window = max(10, window)
    }

    public mutating func record(_ frame: Frame, activity: String, memoryMB: Double? = nil) {
        frames.append(frame)
        if frames.count > window { frames.removeFirst(frames.count - window) }
        if let memoryMB { peakMemoryMB = max(peakMemoryMB, memoryMB) }
        if frame.interval > hitchThreshold || frame.cpu > hitchThreshold || (frame.gpu ?? 0) > hitchThreshold {
            hitches.append(Hitch(time: frame.time, interval: frame.interval, cpu: frame.cpu, gpu: frame.gpu,
                                 activity: activity, memoryMB: memoryMB))
            if hitches.count > maxHitches { hitches.removeFirst(hitches.count - maxHitches) }
        }
    }

    /// Temps GPU arrivé après coup (fin du tampon de commandes) pour l'image commencée à `time`.
    public mutating func setGPU(_ milliseconds: Double, forFrameAt time: Double) {
        guard let i = frames.lastIndex(where: { $0.time == time }) else { return }
        frames[i].gpu = milliseconds
        if milliseconds > hitchThreshold, !hitches.contains(where: { $0.time == time }) {
            hitches.append(Hitch(time: time, interval: frames[i].interval, cpu: frames[i].cpu, gpu: milliseconds,
                                 activity: "GPU", memoryMB: nil))
        }
    }

    public mutating func recordInputLatency(_ milliseconds: Double) {
        inputLatencies.append(milliseconds)
        if inputLatencies.count > window { inputLatencies.removeFirst(inputLatencies.count - window) }
    }

    public mutating func reset() {
        frames = []
        hitches = []
        inputLatencies = []
        peakMemoryMB = 0
    }

    // MARK: - Statistiques

    /// Images par seconde sur la fenêtre (d'après les intervalles).
    public var fps: Double {
        let intervals = frames.map(\.interval).filter { $0 > 0 }
        guard !intervals.isEmpty else { return 0 }
        return 1000 / (intervals.reduce(0, +) / Double(intervals.count))
    }

    public var averageCPU: Double { Self.mean(frames.map(\.cpu)) }
    public var averageGPU: Double { Self.mean(frames.compactMap(\.gpu)) }
    public var worstInterval: Double { frames.map(\.interval).max() ?? 0 }
    public var averageInputLatency: Double { Self.mean(inputLatencies) }

    /// Centile (0…100) des intervalles : le 99e montre les pires images ressenties.
    public func intervalPercentile(_ p: Double) -> Double { Self.percentile(frames.map(\.interval), p) }

    /// Part des images de la fenêtre au-delà du seuil.
    public var hitchRate: Double {
        guard !frames.isEmpty else { return 0 }
        return Double(frames.filter { $0.interval > hitchThreshold }.count) / Double(frames.count)
    }

    /// Activités classées par nombre de saccades (ce qui rame le plus d'abord).
    public var worstActivities: [(activity: String, count: Int, worst: Double)] {
        var table: [String: (Int, Double)] = [:]
        for hitch in hitches {
            let current = table[hitch.activity] ?? (0, 0)
            let worst: Double = Swift.max(hitch.interval, Swift.max(hitch.cpu, hitch.gpu ?? 0))
            table[hitch.activity] = (current.0 + 1, Swift.max(current.1, worst))
        }
        let rows: [(activity: String, count: Int, worst: Double)] = table.map { entry in
            (activity: entry.key, count: entry.value.0, worst: entry.value.1)
        }
        return rows.sorted { $0.count > $1.count }
    }

    static func mean(_ values: [Double]) -> Double {
        values.isEmpty ? 0 : values.reduce(0, +) / Double(values.count)
    }

    static func percentile(_ values: [Double], _ p: Double) -> Double {
        guard !values.isEmpty else { return 0 }
        let sorted = values.sorted()
        let rank = min(1, max(0, p / 100)) * Double(sorted.count - 1)
        let low = Int(rank.rounded(.down)), high = Int(rank.rounded(.up))
        let t = rank - Double(low)
        return sorted[low] + (sorted[high] - sorted[low]) * t
    }

    // MARK: - Rapport

    /// Rapport lisible et JSON (envoyé par Paul pour savoir ce qui rame).
    public struct Report: Codable, Sendable {
        public var device: String
        public var date: Date
        public var fps: Double
        public var averageCPU: Double
        public var averageGPU: Double
        public var p99Interval: Double
        public var worstInterval: Double
        public var hitchRate: Double
        public var averageInputLatency: Double
        public var peakMemoryMB: Double
        public var activities: [String: Int]
        public var hitches: [Hitch]
        public var context: [String: String]
    }

    public func report(device: String, context: [String: String] = [:], date: Date = Date()) -> Report {
        Report(device: device, date: date, fps: fps, averageCPU: averageCPU, averageGPU: averageGPU,
               p99Interval: intervalPercentile(99), worstInterval: worstInterval, hitchRate: hitchRate,
               averageInputLatency: averageInputLatency, peakMemoryMB: peakMemoryMB,
               activities: Dictionary(worstActivities.map { ($0.activity, $0.count) }, uniquingKeysWith: +),
               hitches: hitches, context: context)
    }

    public func reportJSON(device: String, context: [String: String] = [:]) -> Data {
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.prettyPrinted, .sortedKeys]
        encoder.dateEncodingStrategy = .iso8601
        return (try? encoder.encode(report(device: device, context: context))) ?? Data()
    }
}

/// Qualité adaptative : pendant un geste, si les images dépassent le budget, l'affichage passe en mode réduit
/// (dans l'app : 60 Hz réguliers au lieu de 120 Hz irréguliers)
/// et revient au mode plein quand tout redevient fluide (hystérésis : pas de clignotement).
public struct AdaptiveQuality: Sendable, Equatable {
    /// Budget par image (ms) : 16,7 à 60 Hz, 8,3 à 120 Hz.
    public var budget: Double
    public private(set) var reduced = false
    private var slowStreak = 0
    private var fastStreak = 0

    public init(budget: Double = 16.7) {
        self.budget = budget
    }

    /// Une image mesurée pendant un geste ; rend vrai si l'état a changé.
    @discardableResult
    public mutating func observe(frameMilliseconds: Double, interacting: Bool) -> Bool {
        let before = reduced
        if !interacting {
            reduced = false
            slowStreak = 0
            fastStreak = 0
            return before != reduced
        }
        if frameMilliseconds > budget * 1.15 {
            slowStreak += 1
            fastStreak = 0
            if slowStreak >= 3 { reduced = true }
        } else if frameMilliseconds < budget * 0.6 {
            fastStreak += 1
            slowStreak = 0
            if fastStreak >= 30 { reduced = false }
        }
        return before != reduced
    }
}
