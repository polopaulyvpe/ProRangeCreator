import PRCore
import PRStorage
import QuartzCore
import SwiftUI
import UIKit

/// Chiffres montrés par le panneau de performances (copiés deux fois par seconde : l'interface ne suit pas chaque image).
struct PerformanceSummary: Equatable {
    var fps = 0.0
    var cpu = 0.0
    var gpu = 0.0
    var p99 = 0.0
    var hitches = 0
    var hitchRate = 0.0
    var memoryMB: Double?
    var latency = 0.0
    var reduced = false
    var worst: [String] = []
}

/// Mesures en continu : cadence, temps CPU et GPU par image, saccades et ce qui se passait, latence du Pencil.
extension CanvasSession {
    /// Mémoire disponible au lancement : la croissance depuis donne une idée de ce que l'app occupe.
    static let launchAvailableBytes: Int? = MemoryBudgetManager.systemAvailableBytes()

    /// Ce que fait l'utilisateur pendant une image (classement des saccades).
    var performanceActivity: String {
        if isExporting { return "Export" }
        if isPlaying { return "Lecture" }
        if canvas?.isStroking == true { return "Trait" }
        if isNavigating { return "Navigation" }
        if transform != nil { return "Transformation" }
        if activeFilter != nil { return "Filtre" }
        return "Repos"
    }

    /// Mémoire prise depuis le lancement, en Mo (nil hors iPad).
    var memoryGrowthMB: Double? {
        guard let launch = Self.launchAvailableBytes, let now = MemoryBudgetManager.systemAvailableBytes() else { return nil }
        return Double(launch - now) / 1_048_576
    }

    /// Une image vient d'être envoyée au GPU (`start` : début du rendu, `end` : après l'envoi).
    /// Rend l'instant de l'image dans le journal (pour y rattacher le temps GPU) et vrai si la qualité adaptative a changé.
    func recordFrame(start: CFTimeInterval, end: CFTimeInterval) -> (time: Double, qualityChanged: Bool) {
        let interval: Double = lastFrameTime > 0 ? (start - lastFrameTime) * 1000 : 0
        lastFrameTime = start
        let time: Double = start - performanceStart
        let cpu: Double = (end - start) * 1000
        // Un écart d'une seconde ou plus est une pause (app en arrière-plan), pas une saccade.
        if interval > 0, interval < 1000 {
            let slow = interval > performance.hitchThreshold || cpu > performance.hitchThreshold
            performance.record(PerformanceLog.Frame(time: time, interval: interval, cpu: cpu), activity: performanceActivity,
                               memoryMB: slow ? memoryGrowthMB : nil)
        }
        if let touch = lastTouchTime {
            // Du toucher à l'envoi de l'image (l'écran l'affiche à la synchronisation suivante).
            performance.recordInputLatency((end - touch) * 1000)
            lastTouchTime = nil
        }
        let interacting = canvas?.isStroking == true || isNavigating || isPlaying
        let changed = adaptiveQuality.observe(frameMilliseconds: cpu, interacting: interacting)
        if showPerformance, end - performanceSummaryTime > 0.5 {
            performanceSummaryTime = end
            updatePerformanceSummary()
        }
        return (time, changed)
    }

    func updatePerformanceSummary() {
        var summary = PerformanceSummary()
        summary.fps = performance.fps
        summary.cpu = performance.averageCPU
        summary.gpu = performance.averageGPU
        summary.p99 = performance.intervalPercentile(99)
        summary.hitches = performance.hitches.count
        summary.hitchRate = performance.hitchRate
        summary.memoryMB = memoryGrowthMB
        summary.latency = performance.averageInputLatency
        summary.reduced = adaptiveQuality.reduced
        summary.worst = performance.worstActivities.prefix(3).map { row in
            "\(row.activity) : \(row.count) (pire \(Int(row.worst)) ms)"
        }
        if summary != performanceSummary { performanceSummary = summary }
    }

    /// Rapport JSON (appareil, projet, saccades) écrit dans les exports, à partager.
    func writePerformanceReport() -> URL? {
        let device = UIDevice.current.model + " " + UIDevice.current.systemVersion
        var context: [String: String] = [:]
        context["résolution"] = "\(stack.width)×\(stack.height)"
        context["calques"] = "\(stack.items.count)"
        context["animé"] = isAnimated ? "oui" : "non"
        context["espace de fusion"] = blendSpace.label
        let data = performance.reportJSON(device: device, context: context)
        let url = Self.exportsDirectory.appendingPathComponent("Rapport-performances.json")
        do {
            try data.write(to: url, options: .atomic)
            return url
        } catch {
            showToast("Rapport non écrit : \(error.localizedDescription)")
            return nil
        }
    }

    func resetPerformance() {
        performance.reset()
        adaptiveQuality = AdaptiveQuality(budget: adaptiveQuality.budget)
        updatePerformanceSummary()
    }
}

/// Petit panneau des mesures, en haut à gauche (Préférences > Performances).
struct PerformanceHUD: View {
    @Bindable var session: CanvasSession
    @State private var reportURL: URL?

    var body: some View {
        let s = session.performanceSummary
        VStack(alignment: .leading, spacing: 3) {
            HStack {
                Text(String(format: tr("%.0f i/s"), s.fps)).font(.system(size: 15, weight: .bold).monospacedDigit())
                    .foregroundStyle(s.fps >= 55 ? Color.green : (s.fps >= 40 ? Color.yellow : Color.red))
                if s.reduced {
                    Text("60 Hz").font(.caption2).padding(.horizontal, 4).background(Capsule().fill(Color.orange.opacity(0.5)))
                }
                Spacer()
                Button { session.showPerformance = false } label: { Image(systemName: "xmark.circle.fill") }
            }
            Text(String(format: tr("CPU %.1f ms · GPU %.1f ms"), s.cpu, s.gpu))
            Text(String(format: tr("99 %% des images en moins de %.1f ms"), s.p99))
            Text(String(format: tr("Saccades : %d (%.1f %%)"), s.hitches, s.hitchRate * 100))
            if s.latency > 0 {
                Text(String(format: tr("Pencil → image : %.1f ms"), s.latency))
            }
            if let memory = s.memoryMB {
                Text(String(format: tr("Mémoire depuis l'ouverture : %.0f Mo"), memory))
            }
            ForEach(s.worst, id: \.self) { Text($0).foregroundStyle(.white.opacity(0.7)) }
            HStack {
                Button("Remettre à zéro") { session.resetPerformance() }
                Spacer()
                if let reportURL {
                    ShareLink(item: reportURL) { Label("Partager", systemImage: "square.and.arrow.up") }
                } else {
                    Button("Rapport") { reportURL = session.writePerformanceReport() }
                }
            }
            .padding(.top, 4)
        }
        .font(.system(size: 12).monospacedDigit())
        .foregroundStyle(.white)
        .padding(10)
        .frame(width: 270)
        .background(RoundedRectangle(cornerRadius: 10).fill(Color.black.opacity(0.75)))
        .onChange(of: s.hitches) { _, _ in reportURL = nil }
    }
}
