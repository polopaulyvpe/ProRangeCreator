import Foundation
import ImageIO
import PRCore
import PRImaging
import PRStorage
import SwiftUI
import UIKit

/// Drapeau d'annulation partagé avec la tâche d'export en arrière-plan.
final class CancelFlag: @unchecked Sendable {
    private let lock = NSLock()
    private var value = false

    var isCancelled: Bool {
        lock.lock()
        defer { lock.unlock() }
        return value
    }

    func cancel() {
        lock.lock()
        value = true
        lock.unlock()
    }
}

/// Écritures de projet l'une après l'autre, hors du fil principal (sauvegarde automatique). `wait` attend celles en
/// cours avant toute autre opération sur les fichiers des projets (enregistrer, ouvrir, renommer…).
final class ProjectSaveQueue: @unchecked Sendable {
    private let queue = DispatchQueue(label: "ProRangeCreator.enregistrement", qos: .utility)

    func async(_ work: @escaping @Sendable () -> Void) { queue.async(execute: work) }

    func wait() { queue.sync {} }
}

/// La pile passe à la tâche d'export : la feuille d'export est modale, personne ne peint pendant ce temps.
private struct UncheckedStack: @unchecked Sendable {
    let stack: LayerStack
    let space: BlendSpace
}

struct ProjectInfo: Identifiable, Hashable {
    let url: URL
    let modified: Date
    var id: URL { url }
    var name: String { url.deletingPathExtension().lastPathComponent }
}

enum ExportKind: String, CaseIterable {
    case exr
    case hdr
    case png
    case jpeg
    case tiff
    case psd

    var label: String {
        switch self {
        case .exr: tr("OpenEXR (.exr)")
        case .hdr: tr("Radiance (.hdr)")
        case .png: tr("PNG")
        case .jpeg: tr("JPG")
        case .tiff: tr("TIFF flottant")
        case .psd: tr("Photoshop à calques (.psd)")
        }
    }
}

extension CanvasSession {
    /// Projets dans Documents (visibles aussi dans l'app Fichiers).
    static var projectsDirectory: URL {
        let url = URL.documentsDirectory.appendingPathComponent("Projets", isDirectory: true)
        try? FileManager.default.createDirectory(at: url, withIntermediateDirectories: true)
        return url
    }

    static var exportsDirectory: URL {
        let url = URL.documentsDirectory.appendingPathComponent("Exports", isDirectory: true)
        try? FileManager.default.createDirectory(at: url, withIntermediateDirectories: true)
        return url
    }

    func listProjects() -> [ProjectInfo] {
        let urls = (try? FileManager.default.contentsOfDirectory(at: Self.projectsDirectory,
                                                                 includingPropertiesForKeys: [.contentModificationDateKey])) ?? []
        return urls.filter { $0.pathExtension == "prrange" }
            .map { url in
                let date = (try? url.resourceValues(forKeys: [.contentModificationDateKey]).contentModificationDate) ?? .distantPast
                return ProjectInfo(url: url, modified: date)
            }
            .sorted { $0.modified > $1.modified }
    }

    static var library: ProjectLibrary { ProjectLibrary(directory: projectsDirectory) }
    private static let lastProjectKey = "dernierProjet"

    func newProject() {
        if hasUnsavedChanges { saveProject(silently: true) }
        timeline = Timeline()
        setCurrentFrame(0)
        showTimeline = false
        replaceStack(LayerStack(width: preferences.canvasWidth, height: preferences.canvasWidth / 2))
        setBlendSpace(preferences.blendSpace)
        projectName = "Sans titre"
        projectURL = nil
        projectCreatedAt = Date()
        bookmarks = []
        perspective = PerspectiveSettings()
        setPaintPlane(.none)
        hasUnsavedChanges = false
        fileMessage = nil
        // Nouveau projet : timelapse dans un dossier de travail neuf (celui du projet précédent reste à côté de lui).
        timelapseRecorder?.switchTo(URL.cachesDirectory.appendingPathComponent("Timelapse/\(UUID().uuidString)", isDirectory: true))
        timelapseFrames = 0
    }

    /// Enregistre dans le fichier du projet (créé au premier enregistrement, renommé si le nom a changé),
    /// avec la vignette de la galerie et le timelapse.
    /// `inBackground` : l'app va être suspendue, la vignette est écrite tout de suite.
    /// `thumbnailNow` : la galerie va s'ouvrir, la vignette est écrite tout de suite aussi.
    /// `writeLater` (sauvegarde automatique) : le contenu est relevé tout de suite (quelques millisecondes), écrit
    /// ensuite en arrière-plan ; peindre pendant ce temps ne change rien à ce qui est écrit. Seulement pour un projet
    /// déjà enregistré sous ce nom (sinon le paquet doit exister tout de suite : renommage, timelapse).
    func saveProject(silently: Bool = false, inBackground: Bool = false, thumbnailNow: Bool = false, writeLater: Bool = false) {
        strokeCancelled()
        // Le contenu d'une transformation en cours est découpé du calque : il est recollé avant d'enregistrer.
        applyTransform()
        let library = Self.library
        do {
            var url = projectURL ?? library.uniqueURL(for: projectName)
            let renamed = projectURL != nil && url.deletingPathExtension().lastPathComponent != ProjectLibrary.sanitized(projectName)
            if writeLater, projectURL != nil, !renamed {
                let content = try ProjectPackage.snapshot(stack: stack, to: url, createdAt: projectCreatedAt, bookmarks: bookmarks,
                                                          perspective: perspective, timeline: timeline)
                hasUnsavedChanges = false
                let target = url
                saveQueue.async {
                    do {
                        let written = try ProjectPackage.write(content)
                        Task { @MainActor [weak self] in self?.backgroundSaveFinished(written, url: target, silently: silently) }
                    } catch {
                        let message = error.localizedDescription
                        Task { @MainActor [weak self] in self?.backgroundSaveFailed(message) }
                    }
                }
                return
            }
            // Une écriture en arrière-plan encore en cours passe d'abord (même paquet, dans l'ordre).
            saveQueue.wait()
            if renamed {
                url = try library.rename(url, to: projectName)
            }
            try ProjectPackage.save(stack: stack, to: url, createdAt: projectCreatedAt, bookmarks: bookmarks, perspective: perspective,
                                     timeline: timeline)
            // Vignette de la galerie, rendue à l'enregistrement seulement (pas après chaque opération).
            writeThumbnail(for: url, now: inBackground || thumbnailNow)
            projectURL = url
            // Le timelapse vit à côté du paquet : déplacé au premier enregistrement, jamais recopié ensuite. Un échec ici
            // n'empêche ni la vignette ni la suite de l'enregistrement.
            do {
                try timelapseRecorder?.relocate(to: library.timelapseDirectory(for: url))
            } catch {
                Self.trace("timelapse non déplacé : \(error)")
            }
            projectName = url.deletingPathExtension().lastPathComponent
            hasUnsavedChanges = false
            UserDefaults.standard.set(url.lastPathComponent, forKey: Self.lastProjectKey)
            if !silently { fileMessage = "Enregistré : \(projectName)" }
        } catch {
            fileMessage = "Échec de l'enregistrement : \(error.localizedDescription)"
        }
    }

    /// Fin d'une sauvegarde écrite en arrière-plan : tuiles compressées rendues aux calques, vignette de la galerie.
    private func backgroundSaveFinished(_ written: ProjectPackage.Written, url: URL, silently: Bool) {
        written.adopt(into: stack.allTiledLayers)
        guard projectURL == url else { return }
        writeThumbnail(for: url)
        if !silently { fileMessage = "Enregistré : \(projectName)" }
    }

    private func backgroundSaveFailed(_ message: String) {
        hasUnsavedChanges = true
        fileMessage = "Échec de l'enregistrement : \(message)"
    }

    /// Vignette aussi fine que la grande image de la galerie (2048 × 1024). Le rendu est immédiat ; la conversion et
    /// l'écriture se font à côté, pour ne pas retarder un trait.
    func writeThumbnail(for project: URL, now: Bool = false) {
        let width = Self.thumbnailWidth, height = Self.thumbnailWidth / 2
        guard let halves = renderUnfoldedHalves(width: width, height: height) else {
            Self.trace("vignette : rendu impossible")
            return
        }
        let url = project.appendingPathComponent(ProjectLibrary.thumbnailName)
        // Pas pendant qu'une écriture remplace le paquet (la vignette y serait perdue).
        saveQueue.wait()
        if now {
            TimelapseRecorder.writeJPEG(Self.encoded(halves), width: width, height: height, to: url)
            Self.trace("vignette \(FileManager.default.fileExists(atPath: url.path) ? "écrite" : "NON écrite") tout de suite")
            thumbnailRevision += 1
            return
        }
        // Priorité haute : en priorité basse, l'écriture pouvait attendre plusieurs secondes pendant que la toile s'affiche.
        Task { [weak self] in
            await Task.detached(priority: .userInitiated) {
                TimelapseRecorder.writeJPEG(Self.encoded(halves), width: width, height: height, to: url)
            }.value
            Self.trace("vignette \(FileManager.default.fileExists(atPath: url.path) ? "écrite" : "NON écrite") : \(url.path)")
            self?.thumbnailRevision += 1
        }
    }

    /// Trace de l'essai en simulateur (CI) ; rien en dehors.
    static func trace(_ text: String) {
        #if DEBUG
        if SmokeTest.isRequested {
            print("SMOKE \(text)")
            fflush(nil)
        }
        #endif
    }

    static var thumbnailWidth: Int { 2048 }

    /// Projet d'une ancienne version : sa vignette est refaite en grand la première fois qu'on l'ouvre.
    private func refreshOldThumbnail(of project: URL) {
        let url = project.appendingPathComponent(ProjectLibrary.thumbnailName)
        if let source = CGImageSourceCreateWithURL(url as CFURL, nil),
           let info = CGImageSourceCopyPropertiesAtIndex(source, 0, nil) as? [CFString: Any],
           let width = info[kCGImagePropertyPixelWidth] as? Int, width >= Self.thumbnailWidth { return }
        // La toile doit d'abord avoir affiché ce projet.
        Task { [weak self] in
            try? await Task.sleep(for: .seconds(1.5))
            guard let self, self.projectURL == project, !self.hasUnsavedChanges, self.canvas?.isStroking != true else { return }
            self.writeThumbnail(for: project)
        }
    }

    func openProject(_ project: ProjectInfo) {
        if hasUnsavedChanges, projectURL != project.url { saveProject(silently: true) }
        saveQueue.wait()
        do {
            let (manifest, loaded) = try ProjectPackage.loadStack(from: project.url)
            timeline = manifest.timeline ?? Timeline()
            setCurrentFrame(0)
            replaceStack(loaded)
            showTimeline = isAnimated
            projectName = project.name
            projectURL = project.url
            projectCreatedAt = manifest.createdAt
            bookmarks = manifest.bookmarks ?? []
            perspective = manifest.perspective ?? PerspectiveSettings()
            setPaintPlane(.none)
            hasUnsavedChanges = false
            // Le timelapse suit le projet (vide s'il n'en a pas).
            let sibling = Self.library.timelapseDirectory(for: project.url)
            let legacy = project.url.appendingPathComponent("timelapse", isDirectory: true)
            if !FileManager.default.fileExists(atPath: sibling.path), FileManager.default.fileExists(atPath: legacy.path) {
                // Ancien format (timelapse dans le paquet) : sorti une fois pour toutes.
                try? FileManager.default.copyItem(at: legacy, to: sibling)
            }
            timelapseRecorder?.switchTo(sibling)
            timelapseFrames = timelapseRecorder?.frameCount ?? 0
            UserDefaults.standard.set(project.url.lastPathComponent, forKey: Self.lastProjectKey)
            refreshOldThumbnail(of: project.url)
            fileMessage = "Ouvert : \(project.name)"
        } catch {
            fileMessage = "Impossible d'ouvrir \(project.name) : \(error)"
        }
    }

    /// Au lancement : rouvre le dernier projet (après un plantage, on perd au plus les 30 s avant la sauvegarde automatique).
    func restoreLastProject() {
        guard projectURL == nil, !hasUnsavedChanges,
              let name = UserDefaults.standard.string(forKey: Self.lastProjectKey) else { return }
        let url = Self.projectsDirectory.appendingPathComponent(name)
        guard FileManager.default.fileExists(atPath: url.path) else { return }
        openProject(ProjectInfo(url: url, modified: Date()))
    }

    func deleteProject(_ project: ProjectInfo) {
        saveQueue.wait()
        try? Self.library.delete(project.url)
        if project.url == projectURL {
            // Supprimé depuis la galerie : il ne doit pas réapparaître à la prochaine sauvegarde automatique.
            projectURL = nil
            autosaveTask?.cancel()
            hasUnsavedChanges = false
            timelapseRecorder?.switchTo(URL.cachesDirectory.appendingPathComponent("Timelapse/\(UUID().uuidString)", isDirectory: true))
        }
    }

    func duplicateProject(_ project: ProjectInfo) {
        if project.url == projectURL, hasUnsavedChanges { saveProject(silently: true) }
        saveQueue.wait()
        do {
            let copy = try Self.library.duplicate(project.url)
            fileMessage = "Dupliqué : \(copy.deletingPathExtension().lastPathComponent)"
        } catch {
            fileMessage = "Duplication impossible : \(error.localizedDescription)"
        }
    }

    func renameProject(_ project: ProjectInfo, to name: String) {
        saveQueue.wait()
        do {
            let renamed = try Self.library.rename(project.url, to: name)
            if project.url == projectURL {
                projectURL = renamed
                projectName = renamed.deletingPathExtension().lastPathComponent
                UserDefaults.standard.set(renamed.lastPathComponent, forKey: Self.lastProjectKey)
                timelapseRecorder?.switchTo(Self.library.timelapseDirectory(for: renamed))
            }
        } catch {
            fileMessage = "Renommage impossible : \(error.localizedDescription)"
        }
    }

    // MARK: - Sauvegarde automatique

    /// Appelé après chaque opération : enregistre 30 s après la dernière, sans interrompre un trait ni un outil en cours.
    func scheduleAutosave() {
        hasUnsavedChanges = true
        autosaveTask?.cancel()
        autosaveTask = Task { [weak self] in
            try? await Task.sleep(for: .seconds(30))
            guard !Task.isCancelled else { return }
            self?.autosaveIfIdle()
        }
    }

    private var isBusy: Bool {
        canvas?.isStroking == true || isExporting || activeFilter != nil || transform != nil
    }

    private func autosaveIfIdle() {
        guard hasUnsavedChanges else { return }
        if isBusy {
            scheduleAutosave()
            return
        }
        // Écrite en arrière-plan : commencer un trait pendant la sauvegarde ne le fait plus attendre.
        saveProject(silently: true, writeLater: true)
    }

    /// Passage en arrière-plan : enregistrement immédiat, avec du temps demandé au système.
    func saveForBackground() {
        finishDrips()
        let task = UIApplication.shared.beginBackgroundTask(withName: "Sauvegarde")
        defer { UIApplication.shared.endBackgroundTask(task) }
        // Une sauvegarde automatique encore en cours d'écriture se termine avant la suspension.
        saveQueue.wait()
        guard hasUnsavedChanges, canvas?.isStroking != true else { return }
        autosaveTask?.cancel()
        saveProject(silently: true, inBackground: true)
    }

    /// Exporte la pile visible (ou le calque actif seul) à une ou plusieurs résolutions.
    /// `psd` : un fichier Photoshop à calques (8 bits, première résolution cochée) au lieu du format panoramique.
    func startExport(format: PanoramaFormat, options: PanoramaExportOptions, downscales: [Int], activeLayerOnly: Bool, psd: Bool = false) {
        guard !isExporting, !downscales.isEmpty else { return }
        strokeCancelled()
        var source = stack
        var name = sanitized(projectName)
        if activeLayerOnly, let item = stack.item(activeID), let layer = item.layer {
            source = LayerStack(width: stack.width, height: stack.height, format: layer.format,
                                items: [StackItem(kind: .layer(layer), name: item.name)])
            name += "-" + sanitized(item.name)
        }
        let url = Self.exportsDirectory.appendingPathComponent("\(name).\(psd ? "psd" : format.fileExtension)")
        let cancel = CancelFlag()
        let job = UncheckedStack(stack: source, space: blendSpace)
        exportCancel = cancel
        isExporting = true
        exportProgress = 0
        lastExportURLs = []
        Task.detached(priority: .userInitiated) {
            let result: Result<[URL], Error>
            let report: ExportProgress = { progress in
                Task { @MainActor in self.exportProgress = progress }
                return !cancel.isCancelled
            }
            do {
                if psd {
                    result = .success([try PSDWriter.export(job.stack, downscale: downscales.first ?? 1, paper: options.paper,
                                                            space: job.space, to: url, progress: report)])
                } else if downscales == [1] {
                    var single = options
                    single.downscale = 1
                    result = .success(try PanoramaExporter.export(job.stack, as: format, options: single, space: job.space,
                                                                  to: url, progress: report))
                } else {
                    result = .success(try PanoramaExporter.exportBatch(job.stack, as: format, options: options, downscales: downscales,
                                                                       space: job.space, to: url, progress: report))
                }
            } catch {
                result = .failure(error)
            }
            await MainActor.run { self.finishExport(result) }
        }
    }

    func cancelExport() {
        exportCancel?.cancel()
    }

    private func finishExport(_ result: Result<[URL], Error>) {
        isExporting = false
        exportCancel = nil
        switch result {
        case .success(let urls):
            lastExportURLs = urls
            fileMessage = urls.count == 1 ? "Exporté : \(urls[0].lastPathComponent)" : "Exporté : \(urls.count) fichiers"
        case .failure(let error as ExportError) where error == .cancelled:
            fileMessage = "Export annulé"
        case .failure(let error):
            fileMessage = "Échec de l'export : \(error)"
        }
    }

    private func sanitized(_ name: String) -> String {
        let cleaned = name.components(separatedBy: CharacterSet(charactersIn: "/\\:?%*|\"<>")).joined(separator: "-")
            .trimmingCharacters(in: .whitespaces)
        return cleaned.isEmpty ? "Sans titre" : cleaned
    }
}

struct FileMenu: View {
    @Bindable var session: CanvasSession

    var body: some View {
        Menu("Fichier", systemImage: "folder") {
            Button("Nouveau", systemImage: "doc") { session.newProject() }
            Button("Enregistrer", systemImage: "square.and.arrow.down") { session.saveProject() }
            Button("Galerie…", systemImage: "square.grid.2x2") { session.showProjects = true }
            Button("Instantanés…", systemImage: "clock.arrow.circlepath") { session.showSnapshots = true }
            Divider()
            ImportMenuItems(session: session)
            Divider()
            Button("Exporter…", systemImage: "square.and.arrow.up") { session.showExport = true }
            Button("Timelapse…", systemImage: "film") { session.showTimelapse = true }
            Divider()
            Button("Préférences…", systemImage: "gearshape") { session.showPreferences = true }
        }
        .sheet(isPresented: $session.showPreferences) { PreferencesSheet(session: session) }
        .sheet(isPresented: $session.showTimelapse) { TimelapseSheet(session: session) }
        .fileImporter(isPresented: $session.showImporter, allowedContentTypes: importableTypes, allowsMultipleSelection: true) { result in
            if case .success(let urls) = result { session.loadImport(urls: urls) }
        }
        .sheet(isPresented: $session.showProjects) { GallerySheet(session: session) }
        .sheet(isPresented: $session.showSnapshots) { SnapshotsSheet(session: session) }
        .sheet(isPresented: $session.showExport, onDismiss: { session.exportActiveLayerOnly = false }) { ExportSheet(session: session) }
    }
}

struct ExportSheet: View {
    @Bindable var session: CanvasSession
    @Environment(\.dismiss) private var dismiss
    @State private var kind: ExportKind

    init(session: CanvasSession, kind: ExportKind = .exr) {
        self.session = session
        _kind = State(initialValue: kind)
        _includePaper = State(initialValue: session.stack.backgroundVisible)
        _activeLayerOnly = State(initialValue: session.exportActiveLayerOnly)
    }
    @State private var pixelType: EXRPixelType = .half
    @State private var compression: EXRCompression = .zip
    @State private var includeAlpha = false
    @State private var includePaper = true
    @State private var pngDepth = 8
    @State private var tiffDepth = 32
    @State private var jpegQuality = 0.9
    @State private var downscales: Set<Int> = [1]
    @State private var layout: PanoramaLayout = .equirectangular
    @State private var preset: OrientationPreset = .blender
    @State private var extraYaw = 0.0
    @State private var flip = false
    @State private var activeLayerOnly = false
    @State private var exposure = 0.0
    @State private var toneMapping: ToneMapping = .clip
    @State private var upscale = false
    @State private var fullPower = true
    /// Lumières plus fortes que ce que gardent les calques 16 bits (soleil réel, lampes).
    private var hasClippedLights: Bool { session.stack.items.contains { $0.isVisible && $0.light?.exceedsHalfFloat == true } }

    private var upscaling: Bool { upscale && layout == .equirectangular }

    private var format: PanoramaFormat {
        switch kind {
        case .exr: .exr(pixelType, compression, includeAlpha: includeAlpha)
        case .hdr: .hdr
        case .png: .png(bitDepth: pngDepth, includeAlpha: includeAlpha)
        case .jpeg: .jpeg(quality: jpegQuality)
        case .tiff: .tiff(bitsPerSample: tiffDepth, includeAlpha: includeAlpha)
        case .psd: .png(bitDepth: 8, includeAlpha: true)
        }
    }

    private var supportsAlpha: Bool { kind == .exr || kind == .png || kind == .tiff }

    private var options: PanoramaExportOptions {
        let base = preset.orientation
        return PanoramaExportOptions(paper: includePaper || kind == .jpeg ? session.stack.background : nil,
                                     orientation: ExportOrientation(yawDegrees: base.yawDegrees + extraYaw, flipHorizontal: flip),
                                     layout: layout,
                                     display: DisplayTransform(exposure: exposure, toneMapping: toneMapping),
                                     upscale: upscaling ? 2 : 1,
                                     fullPowerLights: fullPower)
    }

    private var availableDownscales: [Int] { [1, 2, 4, 8, 16].filter { session.stack.width / $0 >= 512 } }

    var body: some View {
        NavigationStack {
            Form {
                renderSection
                formatSection
                Section("Contenu") {
                    Picker("Calques", selection: $activeLayerOnly) {
                        Text("Calques visibles").tag(false)
                        Text("Calque actif seul").tag(true)
                    }
                    Toggle("Couleur d'arrière-plan sous la peinture", isOn: $includePaper)
                        .disabled(kind == .jpeg)
                    Picker("Disposition", selection: $layout) {
                        ForEach(PanoramaLayout.allCases, id: \.self) { Text($0.label).tag($0) }
                    }
                }
                Section {
                    if layout == .equirectangular {
                        Toggle("Agrandir ×2 : \(session.stack.width * 2) × \(session.stack.height * 2)", isOn: $upscale)
                    }
                    if !upscaling {
                        ForEach(availableDownscales, id: \.self) { f in
                            Toggle(isOn: Binding(get: { downscales.contains(f) },
                                                 set: { on in if on { downscales.insert(f) } else if downscales.count > 1 { downscales.remove(f) } })) {
                                Text(resolutionText(f))
                            }
                        }
                    }
                } header: {
                    Text("Résolution")
                } footer: {
                    Text("Plusieurs résolutions cochées : un fichier par résolution, suffixé de sa largeur. « Agrandir » donne une image plus grande pour les logiciels qui l'exigent, sans détail en plus que la toile.")
                }
                Section("Orientation") {
                    Picker("Logiciel", selection: $preset) {
                        ForEach(OrientationPreset.allCases, id: \.self) { Text($0.label).tag($0) }
                    }
                    LabeledContent("Décalage de lacet") {
                        Slider(value: $extraYaw, in: -180...180, step: 5)
                        Text("\(Int(extraYaw))°").monospacedDigit().frame(width: 48, alignment: .trailing)
                    }
                    Toggle("Miroir horizontal", isOn: $flip)
                }
                if format.isDisplayReferred, kind != .psd {
                    Section("Rendu écran (PNG, JPG)") {
                        LabeledContent("Exposition") {
                            Slider(value: $exposure, in: -6...6, step: 0.25)
                            Text(String(format: tr("%+.2f EV"), exposure)).monospacedDigit().frame(width: 76, alignment: .trailing)
                        }
                        Picker("Courbe", selection: $toneMapping) {
                            ForEach(ToneMapping.allCases, id: \.self) { Text($0.label).tag($0) }
                        }
                    }
                }
                exportSection
            }
            .navigationTitle("Exporter la HDRI")
            .toolbar { Button("Fermer") { dismiss() }.disabled(session.isExporting) }
            .onAppear {
                exposure = session.exposure
                toneMapping = session.toneMapping
                if hasClippedLights { pixelType = .float }
            }
        }
        .interactiveDismissDisabled(session.isExporting)
    }

    /// HDRI d'éclairage pour Blender, Maya, 3ds Max, Cinema 4D, Houdini, Unreal, Unity… : réglages conseillés en un geste.
    private var renderSection: some View {
        Section {
            Button("Réglages HDRI pour la 3D", systemImage: "cube.transparent") {
                kind = .exr
                pixelType = .float
                compression = .zip
                includeAlpha = false
                includePaper = true
                layout = .equirectangular
                fullPower = true
            }
            if hasClippedLights {
                Toggle("Lumières à pleine puissance", isOn: $fullPower)
                if fullPower, !format.keepsFullFloat {
                    Text("Ce format plafonne à 65 504 : choisis EXR 32 bits, TIFF 32 bits ou Radiance pour garder le soleil entier.")
                        .font(.caption).foregroundStyle(.orange)
                }
            }
        } header: {
            Text("Pour la 3D")
        } footer: {
            Text("EXR 32 bits linéaire (Rec.709), ZIP, sans alpha, équirectangulaire 2:1 : se charge tel quel dans un World de Blender, un aiSkyDomeLight de Maya, un dôme V-Ray ou Corona, Redshift, Octane, Karma ou Unreal. Les lumières à pleine puissance gardent l'énergie réelle du soleil (ombres nettes) au lieu de l'écrêter à 65 000. Si l'image arrive tournée dans ton logiciel, corrige-la avec le décalage de lacet.")
        }
    }

    private var formatSection: some View {
        Section("Format") {
            Picker("Format", selection: $kind) {
                ForEach(ExportKind.allCases, id: \.self) { Text($0.label).tag($0) }
            }
            switch kind {
            case .exr:
                Picker("Précision", selection: $pixelType) {
                    ForEach(EXRPixelType.allCases, id: \.self) { Text($0.label).tag($0) }
                }
                Picker("Compression", selection: $compression) {
                    ForEach(EXRCompression.allCases, id: \.self) { Text($0.label).tag($0) }
                }
            case .hdr:
                EmptyView()
            case .png:
                Picker("Profondeur", selection: $pngDepth) {
                    Text("8 bits").tag(8)
                    Text("16 bits").tag(16)
                }
            case .jpeg:
                LabeledContent("Qualité") {
                    Slider(value: $jpegQuality, in: 0.3...1, step: 0.05)
                    Text("\(Int(jpegQuality * 100)) %").monospacedDigit().frame(width: 52, alignment: .trailing)
                }
            case .tiff:
                Picker("Précision", selection: $tiffDepth) {
                    Text("16 bits (half)").tag(16)
                    Text("32 bits (float)").tag(32)
                }
            case .psd:
                Text("Un calque Photoshop par calque, 8 bits sRGB, avec noms, modes, opacités et masques appliqués ; les groupes sont aplatis en calques, les valeurs HDR écrêtées. Équirectangulaire seulement, à la plus grande résolution cochée.")
                    .font(.caption)
                    .foregroundStyle(.secondary)
            }
            if supportsAlpha {
                Toggle("Canal alpha (RGBA)", isOn: $includeAlpha)
            }
        }
    }

    private var exportSection: some View {
        Section {
            if session.isExporting {
                ProgressView(value: session.exportProgress)
                Button("Annuler l'export", role: .destructive) { session.cancelExport() }
            } else {
                Button("Exporter", systemImage: "square.and.arrow.up") {
                    session.startExport(format: format, options: options, downscales: upscaling ? [1] : downscales.sorted(),
                                        activeLayerOnly: activeLayerOnly, psd: kind == .psd)
                }
            }
            if !session.lastExportURLs.isEmpty {
                ShareLink(items: session.lastExportURLs) {
                    Label("Partager ou enregistrer dans Fichiers", systemImage: "square.and.arrow.up.on.square")
                }
            }
            if let message = session.fileMessage {
                Text(tr(message)).font(.caption).foregroundStyle(.secondary)
            }
        }
    }

    private func resolutionText(_ downscale: Int) -> String {
        let width = session.stack.width / downscale
        if layout.isCubemap { return "Faces de \(width / 4) × \(width / 4)" }
        return "\(width) × \(session.stack.height / downscale)"
    }
}
