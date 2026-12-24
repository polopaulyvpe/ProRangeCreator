import PRCore
import PREngine
import PRImaging
import PRStorage
import QuartzCore
import SwiftUI
import simd

/// Calque transmis à une tâche d'arrière-plan (lecture seule pendant la tâche, ou créé par elle).
private struct LayerBox: @unchecked Sendable {
    let layer: TiledLayer
}

private struct LayersBox: @unchecked Sendable {
    let previous: [TiledLayer]
    let next: [TiledLayer]
}

/// Animation : ligne de temps, lecture, clés, cellules image par image, pelures d'oignon, cycle jour / nuit.
extension CanvasSession {
    /// Au moins un élément animé.
    var isAnimated: Bool { stack.items.contains { $0.animation != nil } }

    /// Animation du calque actif.
    var activeAnimation: ItemAnimation? { activeItem?.animation }

    // MARK: - Image courante

    /// Affiche une image : calques montrés, opacités, lumières ; pelures d'oignon mises à jour.
    func showFrame(_ frame: Int) {
        guard frame != currentFrame || !isPlaying else { return }
        strokeCancelled()
        setCurrentFrame(frame)
        applyFrame()
    }

    /// Applique l'image courante à la pile (après un changement d'image, de clé, une annulation, une ouverture).
    func applyFrame() {
        guard isAnimated else {
            canvas?.setOnion(nil)
            return
        }
        let changed = frameEvaluator.apply(frame: currentFrame, fps: timeline.fps, to: stack)
        if changed { canvas?.setNeedsRefresh() }
        if !frameEvaluator.missingLights.isEmpty { renderMissingLights() }
        // En lecture, le panneau des calques et les aperçus ne suivent pas chaque image (fluidité).
        if !isPlaying {
            if changed { layersVersion += 1 }
            updateOnion()
            scheduleLightingRefresh()
        } else {
            canvas?.setOnion(nil)
        }
    }

    /// Lumières animées pas encore calculées : rastérisées en arrière-plan, puis montrées.
    private func renderMissingLights() {
        let missing = frameEvaluator.missingLights
        let width = stack.width, height = stack.height, format = stack.format
        lightRenderTask?.cancel()
        lightRenderTask = Task { [weak self] in
            for (item, light) in missing {
                let box = await Task.detached(priority: .userInitiated) { () -> LayerBox in
                    let layer = TiledLayer(name: "Lumière", width: width, height: height, format: format)
                    LightRasterizer.render(light, into: layer)
                    layer.packResidentTiles()
                    return LayerBox(layer: layer)
                }.value
                guard !Task.isCancelled, let self else { return }
                self.frameEvaluator.insertLight(box.layer, item: item, light: light)
            }
            guard !Task.isCancelled, let self else { return }
            if self.frameEvaluator.apply(frame: self.currentFrame, fps: self.timeline.fps, to: self.stack) {
                self.canvas?.setNeedsRefresh()
            }
        }
    }

    /// Pelures d'oignon du calque actif (image par image), calculées en arrière-plan.
    func updateOnion() {
        onionTask?.cancel()
        guard onionEnabled, !isPlaying, let animation = activeAnimation, animation.isFrameByFrame else {
            canvas?.setOnion(nil)
            return
        }
        let neighbours = animation.neighbours(of: currentFrame, before: onionBefore, after: onionAfter)
        let box = LayersBox(previous: neighbours.previous.map(\.layer), next: neighbours.next.map(\.layer))
        let width = stack.width, height = stack.height
        onionTask = Task { [weak self] in
            let result = await Task.detached(priority: .userInitiated) { () -> LayerBox? in
                OnionSkin.build(previous: box.previous, next: box.next, width: width, height: height).map { LayerBox(layer: $0) }
            }.value
            guard !Task.isCancelled, let self else { return }
            self.canvas?.setOnion(result?.layer)
        }
    }

    // MARK: - Lecture

    func togglePlayback() {
        if isPlaying {
            stopPlayback()
        } else {
            strokeCancelled()
            applyTransform()
            if !timeline.range.contains(currentFrame) || (!timeline.loop && currentFrame >= timeline.range.upperBound) {
                setCurrentFrame(timeline.range.lowerBound)
            }
            playbackStart = (CACurrentMediaTime(), currentFrame)
            isPlaying = true
            canvas?.setOnion(nil)
        }
    }

    func stopPlayback() {
        guard isPlaying else { return }
        isPlaying = false
        playbackStart = nil
        applyFrame()
        layersVersion += 1
    }

    /// Appelé à chaque image affichée : avance selon l'horloge (des images sont sautées si le rendu prend du retard).
    func advancePlayback(now: CFTimeInterval) {
        guard let start = playbackStart else { return }
        let frame = timeline.frame(startingAt: start.frame, elapsed: now - start.time)
        if frame != currentFrame {
            setCurrentFrame(frame)
            applyFrame()
        }
        if !timeline.loop, frame >= timeline.range.upperBound { stopPlayback() }
    }

    func stepFrame(_ delta: Int) {
        if isPlaying { stopPlayback() }
        let count = timeline.frameCount
        showFrame(((currentFrame + delta) % count + count) % count)
    }

    // MARK: - Historique des changements d'animation

    /// Modification de l'animation (clés, cellules, ligne de temps des éléments) : une entrée d'historique.
    func recordAnimation(_ name: String, _ body: () -> Void) {
        strokeCancelled()
        let before = stack.items
        body()
        history.record(HistoryEntry(name: name, layerID: activeID, deltas: [], structure: (before, stack.items)))
        refreshHistory()
        animationChanged()
    }

    func animationChanged() {
        animationRevision += 1
        // Un élément dont l'animation est vide redevient fixe (il garde ce qu'il montre).
        for item in stack.items {
            if let animation = item.animation, animation.isEmpty {
                stack.update(item.id) { current in
                    if let base = animation.base { current.kind = .layer(base) }
                    current.animation = nil
                    current.displayIsDerived = false
                }
            }
        }
        applyFrame()
        structureChanged()
    }

    /// Animation de l'élément, créée au besoin (sa base est le calque qu'il montre).
    private func editAnimation(_ id: UUID, _ change: (inout ItemAnimation) -> Void) {
        stack.update(id) { item in
            var animation = item.animation ?? ItemAnimation(base: item.layer)
            change(&animation)
            item.animation = animation
        }
    }

    // MARK: - Peinture sur un calque animé

    /// Avant de peindre : refuse un calque calculé (lumière animée, lacet), crée une cellule s'il n'y en a pas à
    /// l'image courante d'un calque image par image. Vrai si la peinture est refusée.
    func refuseAnimatedPaint() -> Bool {
        guard let item = activeItem, let animation = item.animation else { return false }
        if isPlaying { stopPlayback() }
        if item.displayIsDerived {
            showToast(animation.light.isEmpty && animation.lightEffect.kind == .none
                      ? "Calque tourné à cette image : peins à une image sans rotation"
                      : "Lumière animée : règle-la dans le panneau Lumières")
            return true
        }
        if animation.isFrameByFrame, animation.cel(at: currentFrame) == nil {
            newCel(copy: false)
        }
        return false
    }

    // MARK: - Image par image

    /// Le calque actif devient un calque image par image : son dessin est la première cellule, sur toute la durée.
    func convertToFrameByFrame() {
        guard let item = activeItem, let layer = item.layer, item.light == nil else {
            showToast("Choisis un calque de pixels")
            return
        }
        guard item.animation?.isFrameByFrame != true else { return }
        recordAnimation("Image par image") {
            stack.update(item.id) { current in
                var animation = current.animation ?? ItemAnimation(base: nil)
                animation.base = nil
                animation.cels = [Cel(start: 0, duration: timeline.frameCount, layer: layer)]
                current.animation = animation
            }
        }
        showTimeline = true
    }

    /// Nouvelle cellule à l'image courante (vide, ou copie du dessin exposé) : la cellule exposée s'arrête juste avant.
    func newCel(copy: Bool) {
        guard let item = activeItem, let animation = item.animation, animation.isFrameByFrame else { return }
        let frame = currentFrame
        let exposed = animation.cel(at: frame)
        if let exposed, exposed.start == frame, !copy {
            showToast("Une cellule commence déjà à cette image")
            return
        }
        let layer = copy && exposed != nil ? exposed!.layer.duplicate(name: item.name)
            : TiledLayer(name: item.name, width: stack.width, height: stack.height, format: stack.format)
        recordAnimation(copy ? "Copier la cellule" : "Nouvelle cellule") {
            editAnimation(item.id) { animation in
                let duration: Int
                if let i = animation.celIndex(at: frame) {
                    let old = animation.cels[i]
                    duration = old.end - frame + 1
                    if old.start == frame {
                        animation.cels.remove(at: i)
                    } else {
                        animation.cels[i].duration = frame - old.start
                    }
                } else {
                    let next = animation.cels.map(\.start).filter { $0 > frame }.min() ?? timeline.frameCount
                    duration = max(1, next - frame)
                }
                animation.cels.append(Cel(start: frame, duration: duration, layer: layer))
                animation.sortCels()
            }
        }
    }

    /// Supprime la cellule exposée à l'image courante (l'image devient vide).
    func deleteCel() {
        guard let animation = activeAnimation, let index = animation.celIndex(at: currentFrame) else { return }
        guard animation.cels.count > 1 else {
            showToast("Il faut garder au moins une cellule")
            return
        }
        recordAnimation("Supprimer la cellule") {
            editAnimation(activeID) { $0.cels.remove(at: index) }
        }
    }

    /// Allonge (+1) ou raccourcit (−1) la cellule exposée ; les suivantes glissent d'autant.
    func changeCelDuration(_ delta: Int) {
        guard let animation = activeAnimation, let index = animation.celIndex(at: currentFrame) else { return }
        let cel = animation.cels[index]
        guard cel.duration + delta >= 1 else { return }
        recordAnimation(delta > 0 ? "Allonger la cellule" : "Raccourcir la cellule") {
            editAnimation(activeID) { animation in
                animation.cels[index].duration += delta
                for i in animation.cels.indices where animation.cels[i].start > cel.start {
                    animation.cels[i].start = max(0, animation.cels[i].start + delta)
                }
            }
            let end = (stack.item(activeID)?.animation?.cels.map(\.end).max() ?? 0) + 1
            if end > timeline.frameCount { timeline.frameCount = end }
        }
    }

    /// Le calque image par image redevient un calque fixe, avec le dessin de l'image courante.
    func flattenFrameByFrame() {
        guard let item = activeItem, let animation = item.animation, animation.isFrameByFrame else { return }
        let layer = animation.cel(at: currentFrame)?.layer
            ?? TiledLayer(name: item.name, width: stack.width, height: stack.height, format: stack.format)
        recordAnimation("Calque fixe") {
            stack.update(item.id) { current in
                current.animation?.cels = []
                current.animation?.base = layer
                current.kind = .layer(layer)
            }
        }
    }

    // MARK: - Clés

    /// Clé d'opacité à l'image courante (valeur actuelle du calque).
    func toggleOpacityKey() {
        guard let item = activeItem else { return }
        let hasKey = item.animation?.opacity.key(at: currentFrame) != nil
        recordAnimation(hasKey ? "Supprimer la clé d'opacité" : "Clé d'opacité") {
            editAnimation(item.id) { animation in
                if hasKey { animation.opacity.remove(at: currentFrame) } else { animation.opacity.set(Double(item.opacity), at: currentFrame) }
            }
        }
    }

    func toggleVisibilityKey() {
        guard let item = activeItem else { return }
        let hasKey = item.animation?.visibility.key(at: currentFrame) != nil
        recordAnimation(hasKey ? "Supprimer la clé de visibilité" : "Clé de visibilité") {
            editAnimation(item.id) { animation in
                if hasKey {
                    animation.visibility.remove(at: currentFrame)
                } else {
                    animation.visibility.set(item.isVisible ? 1 : 0, at: currentFrame, easing: .constant)
                }
            }
        }
    }

    /// Clé de lacet (rotation autour de la verticale, en degrés).
    func setYawKey(_ degrees: Double) {
        guard let item = activeItem, item.light == nil || item.animation?.light.isEmpty != false else { return }
        recordAnimation("Clé de rotation") {
            editAnimation(item.id) { $0.yaw.set(degrees, at: currentFrame) }
        }
    }

    func removeYawKey() {
        guard activeAnimation?.yaw.key(at: currentFrame) != nil else { return }
        recordAnimation("Supprimer la clé de rotation") {
            editAnimation(activeID) { $0.yaw.remove(at: currentFrame) }
        }
    }

    /// Clé d'inclinaison ou de roulis du contenu (degrés) : le calque tourne sur toute la sphère.
    func setTiltKey(pitch: Double, roll: Double) {
        guard let item = activeItem, item.layer != nil, item.light == nil else { return }
        recordAnimation("Clé d'inclinaison") {
            editAnimation(item.id) { animation in
                animation.pitch.set(pitch, at: currentFrame)
                animation.roll.set(roll, at: currentFrame)
            }
        }
    }

    func removeTiltKey() {
        guard activeAnimation?.pitch.key(at: currentFrame) != nil || activeAnimation?.roll.key(at: currentFrame) != nil else { return }
        recordAnimation("Supprimer la clé d'inclinaison") {
            editAnimation(activeID) { animation in
                animation.pitch.remove(at: currentFrame)
                animation.roll.remove(at: currentFrame)
            }
        }
    }

    // MARK: - Caméra et exposition de la vidéo (ligne de temps)

    /// Clé de caméra à l'image courante : le cadrage de la vue actuelle (vidéo plate « trajet de caméra »).
    func setCameraKeyFromView() {
        let look = view.sphereLook
        var track = timeline.camera ?? Track()
        let key = CameraKey(yaw: look.yaw * 180 / .pi, pitch: look.pitch * 180 / .pi, fov: Swift.min(150, look.fov * 180 / .pi))
        track.set(key, at: currentFrame)
        timeline.camera = track
        animationRevision += 1
        scheduleAutosave()
        showToast(String(format: tr("Clé de caméra : %.0f° · %.0f° · champ %.0f°"), key.yaw, key.pitch, key.fov))
    }

    func removeCameraKey() {
        timeline.camera?.remove(at: currentFrame)
        if timeline.camera?.isEmpty == true { timeline.camera = nil }
        animationRevision += 1
        scheduleAutosave()
    }

    /// Montre dans la vue le cadrage de la caméra à l'image courante.
    func lookThroughCamera() {
        let key = timeline.cameraKey(at: currentFrame)
        if mode != .sphere { setMode(.sphere) }
        var look = view.sphereLook
        look.yaw = key.yaw * .pi / 180
        look.pitch = key.pitch * .pi / 180
        look.roll = 0
        look.fov = key.fov * .pi / 180
        view.sphereLook = look
        refreshViewInfo()
    }

    /// Clé d'exposition des vidéos (EV) à l'image courante.
    func setExposureKey(_ ev: Double) {
        var track = timeline.exposure ?? Track()
        track.set(ev, at: currentFrame)
        timeline.exposure = track
        animationRevision += 1
        scheduleAutosave()
    }

    func removeExposureKey() {
        timeline.exposure?.remove(at: currentFrame)
        if timeline.exposure?.isEmpty == true { timeline.exposure = nil }
        animationRevision += 1
        scheduleAutosave()
    }

    /// Défilement en boucle parfaite : un tour complet (360°) sur la plage de lecture, vitesse constante.
    func makeYawLoop(turns: Double) {
        guard activeItem?.layer != nil else { return }
        let range = timeline.range
        recordAnimation("Rotation en boucle") {
            editAnimation(activeID) { animation in
                animation.yaw = Track([Keyframe(frame: range.lowerBound, value: 0, easing: .linear),
                                       Keyframe(frame: range.upperBound + 1, value: 360 * turns, easing: .linear)])
            }
        }
    }

    /// Opacité du calque changée dans le panneau : avec une piste d'opacité (ou la clé automatique), c'est une clé.
    func keyOpacityIfAnimated(_ id: UUID) {
        guard let item = stack.item(id) else { return }
        let animated = item.animation?.opacity.isEmpty == false
        guard animated || autoKey else { return }
        editAnimation(id) { $0.opacity.set(Double(item.opacity), at: currentFrame) }
        animationRevision += 1
    }

    /// Lumière réglée dans le panneau : avec une piste de lumière (ou la clé automatique), une clé à l'image courante.
    /// Rend vrai si la lumière a été posée en clé (le calque n'est alors pas rastérisé de nouveau).
    func keyLightIfAnimated(_ light: LightSource) -> Bool {
        guard let item = activeItem, item.light != nil else { return false }
        let animated = item.animation?.light.isEmpty == false
        guard animated || autoKey else { return false }
        recordAnimation("Clé de lumière") {
            editAnimation(item.id) { $0.light.set(light, at: currentFrame) }
        }
        return true
    }

    func removeLightKey() {
        guard activeAnimation?.light.key(at: currentFrame) != nil else { return }
        recordAnimation("Supprimer la clé de lumière") {
            editAnimation(activeID) { $0.light.remove(at: currentFrame) }
        }
    }

    /// Courbe de la clé posée à l'image courante (toutes les pistes du calque actif).
    func setEasing(_ easing: Easing) {
        guard let animation = activeAnimation else { return }
        recordAnimation("Courbe de la clé") {
            editAnimation(activeID) { a in
                if var key = animation.opacity.key(at: currentFrame) { key.easing = easing; a.opacity.set(key) }
                if var key = animation.yaw.key(at: currentFrame) { key.easing = easing; a.yaw.set(key) }
                if var key = animation.light.key(at: currentFrame) { key.easing = easing; a.light.set(key) }
            }
        }
    }

    /// Courbe de la clé à l'image courante, s'il y en a une.
    var currentEasing: Easing? {
        guard let animation = activeAnimation else { return nil }
        return animation.opacity.key(at: currentFrame)?.easing ?? animation.yaw.key(at: currentFrame)?.easing
            ?? animation.light.key(at: currentFrame)?.easing
    }

    /// Effet automatique d'intensité (scintillement, pulsation, clignotement) d'une lumière.
    func setLightEffect(_ effect: LightEffect) {
        guard activeItem?.light != nil else { return }
        recordAnimation("Effet de lumière") {
            editAnimation(activeID) { $0.lightEffect = effect }
        }
    }

    /// Cycle jour / nuit sur la plage de lecture, pour le ciel physique actif.
    func applyDayCycle(_ cycle: DayCycle, step: Int) {
        guard let item = activeItem, let light = item.light, light.kind == .sky else {
            showToast("Choisis un calque de ciel physique")
            return
        }
        let base = item.animation?.light.value(at: currentFrame) ?? light
        recordAnimation("Cycle jour / nuit") {
            editAnimation(item.id) { $0.light = Track(cycle.keys(base: base, frames: timeline.range, step: step)) }
        }
    }

    /// Boucle parfaite : chaque piste reprend à la fin de la plage la valeur de son début.
    func closeLoops() {
        let range = timeline.range
        recordAnimation("Boucler") {
            for item in stack.items where item.animation != nil {
                stack.update(item.id) { current in
                    current.animation?.opacity.closeLoop(start: range.lowerBound, end: range.upperBound)
                    current.animation?.visibility.closeLoop(start: range.lowerBound, end: range.upperBound)
                    current.animation?.light.closeLoop(start: range.lowerBound, end: range.upperBound)
                }
            }
        }
    }

    /// Supprime toutes les clés et cellules du calque actif (il garde ce qu'il montre).
    func clearAnimation() {
        guard let item = activeItem, item.animation != nil else { return }
        let shown = item.layer
        recordAnimation("Supprimer l'animation") {
            stack.update(item.id) { current in
                if let shown, current.displayIsDerived == false { current.kind = .layer(shown) }
                else if let base = current.animation?.base { current.kind = .layer(base) }
                current.animation = nil
                current.displayIsDerived = false
            }
        }
    }

    // MARK: - Ligne de temps

    func setFrameCount(_ count: Int) {
        let minimum = stack.items.compactMap { $0.animation?.cels.map(\.end).max() }.max().map { $0 + 1 } ?? 1
        timeline.frameCount = max(minimum, min(10_000, count))
        timeline.rangeEnd = min(timeline.rangeEnd, timeline.frameCount - 1)
        if timeline.rangeEnd < timeline.rangeStart { timeline.rangeEnd = timeline.frameCount - 1 }
        if currentFrame >= timeline.frameCount { showFrame(timeline.frameCount - 1) }
        animationRevision += 1
        scheduleAutosave()
    }

    // MARK: - Export de l'animation

    /// Séquence d'images (une par image de la plage) ou vidéo 360.
    func startAnimationExport(format: PanoramaFormat, options: PanoramaExportOptions, video: AnimationExporter.VideoCodec?,
                              videoWidth: Int, flatVideo: (width: Int, height: Int)? = nil) {
        guard !isExporting else { return }
        stopPlayback()
        strokeCancelled()
        // Instantané de la pile : les éléments sont des valeurs, les calques sont lus seulement (feuille modale).
        let snapshot = LayerStack(width: stack.width, height: stack.height, format: stack.format, items: stack.items)
        snapshot.background = stack.background
        snapshot.backgroundVisible = stack.backgroundVisible
        let job = AnimationJob(stack: snapshot, timeline: timeline, space: blendSpace)
        let name = projectName.components(separatedBy: CharacterSet(charactersIn: "/\\:?%*|\"<>")).joined(separator: "-")
        let folder = Self.exportsDirectory.appendingPathComponent(name.isEmpty ? "Animation" : name, isDirectory: true)
        try? FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        let cancel = CancelFlag()
        exportCancel = cancel
        isExporting = true
        exportProgress = 0
        lastExportURLs = []
        Task.detached(priority: .userInitiated) {
            let report: ExportProgress = { progress in
                Task { @MainActor in self.exportProgress = progress }
                return !cancel.isCancelled
            }
            var result: Result<[URL], Error>
            do {
                if let video, let flat = flatVideo {
                    let url = folder.appendingPathComponent("\(name)-camera.mp4")
                    try AnimationExporter.exportCameraVideo(job.stack, timeline: job.timeline, frames: job.timeline.range,
                                                            width: flat.width, height: flat.height, codec: video,
                                                            display: options.display, paper: options.paper,
                                                            space: job.space, to: url, progress: report)
                    result = .success([url])
                } else if let video {
                    let url = folder.appendingPathComponent("\(name)-360.mp4")
                    try AnimationExporter.exportVideo(job.stack, timeline: job.timeline, frames: job.timeline.range, width: videoWidth,
                                                      codec: video, display: options.display, paper: options.paper,
                                                      space: job.space, to: url, progress: report)
                    result = .success([url])
                } else {
                    let base = folder.appendingPathComponent("\(name).\(format.fileExtension)")
                    let urls = try AnimationExporter.exportSequence(job.stack, timeline: job.timeline, frames: job.timeline.range,
                                                                    as: format, options: options, space: job.space, to: base,
                                                                    progress: report)
                    result = .success(urls)
                }
            } catch {
                result = .failure(error)
            }
            let final = result
            await MainActor.run {
                self.isExporting = false
                self.exportCancel = nil
                switch final {
                case .success(let urls):
                    self.lastExportURLs = urls
                    self.fileMessage = urls.count == 1 ? "Exporté : \(urls[0].lastPathComponent)"
                        : "Séquence exportée : \(urls.count) images dans Exports/\(folder.lastPathComponent)"
                case .failure(let error as ExportError) where error == .cancelled:
                    self.fileMessage = "Export annulé (les images déjà écrites sont gardées : relancer reprend la suite)"
                case .failure(let error):
                    self.fileMessage = "Échec de l'export : \(error)"
                }
            }
        }
    }
}

/// Pile, ligne de temps et espace de fusion passés à la tâche d'export.
private struct AnimationJob: @unchecked Sendable {
    let stack: LayerStack
    let timeline: Timeline
    let space: BlendSpace
}

// MARK: - Ligne de temps

/// Barre de la ligne de temps, en bas de l'écran : lecture, image courante, cellules et clés des calques animés.
struct TimelineBar: View {
    @Bindable var session: CanvasSession
    private let frameWidth: CGFloat = 16

    var body: some View {
        let _ = session.animationRevision
        VStack(spacing: 6) {
            controls
            track
        }
        .padding(10)
        .background(RoundedRectangle(cornerRadius: 14).fill(Color(white: 0.1).opacity(0.94)))
        .overlay(RoundedRectangle(cornerRadius: 14).stroke(Color.white.opacity(0.18)))
        .padding(.horizontal, 12)
    }

    private var controls: some View {
        HStack(spacing: 14) {
            Button { session.stepFrame(-1) } label: { Image(systemName: "backward.frame.fill") }
            Button { session.togglePlayback() } label: {
                Image(systemName: session.isPlaying ? "pause.fill" : "play.fill").frame(width: 24)
            }
            Button { session.stepFrame(1) } label: { Image(systemName: "forward.frame.fill") }
            Text("\(session.currentFrame + 1) / \(session.timeline.frameCount)")
                .monospacedDigit()
                .frame(minWidth: 84, alignment: .leading)
            Text(session.timeline.timecode(session.currentFrame))
                .monospacedDigit()
                .foregroundStyle(.white.opacity(0.55))
            Spacer()
            Menu {
                ForEach(Timeline.frameRates, id: \.self) { fps in
                    Button("\(fps) i/s") {
                        session.timeline.fps = fps
                        session.animationRevision += 1
                    }
                }
                Divider()
                ForEach([24, 48, 96, 120, 240, 480], id: \.self) { count in
                    Button("\(count) images") { session.setFrameCount(count) }
                }
                Button("+ 24 images") { session.setFrameCount(session.timeline.frameCount + 24) }
                Divider()
                Button("Début de lecture ici") {
                    session.timeline.rangeStart = session.currentFrame
                    session.animationRevision += 1
                }
                Button("Fin de lecture ici") {
                    session.timeline.rangeEnd = session.currentFrame
                    session.animationRevision += 1
                }
                Button("Lire toute la durée") {
                    session.timeline.rangeStart = 0
                    session.timeline.rangeEnd = session.timeline.frameCount - 1
                    session.animationRevision += 1
                }
            } label: {
                Label("\(session.timeline.fps) i/s", systemImage: "timer")
            }
            Toggle(isOn: $session.timeline.loop) { Image(systemName: "repeat") }
                .toggleStyle(.button)
            Toggle(isOn: Binding(get: { session.onionEnabled }, set: { session.onionEnabled = $0; session.updateOnion() })) {
                Image(systemName: "square.3.layers.3d")
            }
            .toggleStyle(.button)
            Toggle(isOn: $session.autoKey) {
                Image(systemName: "record.circle").foregroundStyle(session.autoKey ? Color.red : Color.white)
            }
            .toggleStyle(.button)
            Button { session.showAnimationPanel.toggle() } label: { Image(systemName: "slider.horizontal.3") }
            Button { session.showTimeline = false } label: { Image(systemName: "xmark.circle.fill") }
        }
        .font(.system(size: 17))
        .foregroundStyle(.white)
    }

    /// Une ligne de la ligne de temps (valeurs copiées : le dessin n'accède pas à la session).
    private struct Row {
        var active: Bool
        var cels: [(start: Int, duration: Int)]
        var keys: [Int]
    }

    /// Règle des images (glisser dessus pour parcourir), puis une ligne par élément animé (cellules, clés).
    private var track: some View {
        let rows: [Row] = session.stack.items.reversed().compactMap { item -> Row? in
            guard let animation = item.animation else { return nil }
            let keys = Set(animation.opacity.frames + animation.visibility.frames + animation.yaw.frames + animation.light.frames)
            return Row(active: item.id == session.activeID, cels: animation.cels.map { (start: $0.start, duration: $0.duration) },
                       keys: Array(keys))
        }
        let count = session.timeline.frameCount
        let fps = session.timeline.fps
        let range = session.timeline.range
        let current = session.currentFrame
        let step = frameWidth
        let width = CGFloat(count) * step
        let rowHeight: CGFloat = 22
        let height = 22 + CGFloat(max(1, rows.count)) * rowHeight
        return ScrollViewReader { proxy in
            ScrollView(.horizontal, showsIndicators: false) {
                ZStack(alignment: .topLeading) {
                    Canvas { context, size in
                        context.fill(Path(CGRect(x: CGFloat(range.lowerBound) * step, y: 0,
                                                 width: CGFloat(range.count) * step, height: 18)),
                                     with: .color(Color.accentColor.opacity(0.18)))
                        for frame in 0..<count {
                            let x = CGFloat(frame) * step
                            let major = frame % fps == 0
                            context.fill(Path(CGRect(x: x, y: major ? 0 : 10, width: 1, height: major ? 18 : 8)),
                                         with: .color(.white.opacity(major ? 0.5 : 0.2)))
                            if major {
                                context.draw(Text("\(frame / fps)s").font(.system(size: 9)).foregroundColor(.white.opacity(0.6)),
                                             at: CGPoint(x: x + 10, y: 6))
                            }
                        }
                        for (index, row) in rows.enumerated() {
                            let y = 22 + CGFloat(index) * rowHeight
                            context.fill(Path(CGRect(x: 0, y: y, width: size.width, height: rowHeight - 2)),
                                         with: .color(.white.opacity(row.active ? 0.1 : 0.04)))
                            for cel in row.cels {
                                let rect = CGRect(x: CGFloat(cel.start) * step + 1, y: y + 2,
                                                  width: CGFloat(cel.duration) * step - 2, height: rowHeight - 6)
                                context.fill(Path(roundedRect: rect, cornerRadius: 4),
                                             with: .color(Color.accentColor.opacity(row.active ? 0.75 : 0.45)))
                            }
                            for frame in row.keys {
                                let c = CGPoint(x: CGFloat(frame) * step + step / 2, y: y + rowHeight / 2 - 1)
                                var diamond = Path()
                                diamond.move(to: CGPoint(x: c.x, y: c.y - 5))
                                diamond.addLine(to: CGPoint(x: c.x + 5, y: c.y))
                                diamond.addLine(to: CGPoint(x: c.x, y: c.y + 5))
                                diamond.addLine(to: CGPoint(x: c.x - 5, y: c.y))
                                diamond.closeSubpath()
                                context.fill(diamond, with: .color(.yellow))
                            }
                        }
                        let x = CGFloat(current) * step
                        context.fill(Path(CGRect(x: x, y: 0, width: step, height: size.height)), with: .color(.white.opacity(0.12)))
                        context.fill(Path(CGRect(x: x + step / 2 - 1, y: 0, width: 2, height: size.height)), with: .color(.red))
                    }
                    .frame(width: width, height: height)
                    .contentShape(Rectangle())
                    .onTapGesture { location in
                        session.showFrame(min(max(0, Int(location.x / step)), count - 1))
                    }
                    // Règle : glisser pour parcourir les images (le reste de la bande défile normalement).
                    Color.white.opacity(0.001)
                        .frame(width: width, height: 20)
                        .gesture(DragGesture(minimumDistance: 0).onChanged { drag in
                            session.showFrame(min(max(0, Int(drag.location.x / step)), count - 1))
                        })
                    Color.clear.frame(width: 1, height: 1)
                        .offset(x: CGFloat(current) * step)
                        .id("playhead")
                }
            }
            .frame(height: height)
            .onChange(of: session.isPlaying) { _, playing in
                if !playing { withAnimation { proxy.scrollTo("playhead", anchor: .center) } }
            }
        }
    }
}


// MARK: - Panneau d'animation du calque

/// Réglages d'animation du calque actif : image par image, clés, rotation, effets et cycle jour / nuit des lumières.
struct AnimationPanel: View {
    @Bindable var session: CanvasSession
    @State private var yaw = 0.0
    @State private var tilt = 0.0
    @State private var roll = 0.0
    @State private var videoExposure = 0.0
    @State private var effect = LightEffect()
    @State private var cycle = DayCycle()
    @State private var cycleStep = 4
    @State private var offset = CGSize.zero
    @State private var dragStart: CGSize?

    var body: some View {
        let _ = session.animationRevision
        let _ = session.currentFrame
        VStack(alignment: .leading, spacing: 0) {
            header
            ScrollView {
                VStack(alignment: .leading, spacing: 12) {
                    if let item = session.activeItem {
                        Text(item.name).font(.headline)
                        frameByFrame(item)
                        Divider().overlay(Color.white.opacity(0.2))
                        keys(item)
                        if item.layer != nil, item.light == nil {
                            Divider().overlay(Color.white.opacity(0.2))
                            rotation
                        }
                        if let light = item.light {
                            Divider().overlay(Color.white.opacity(0.2))
                            lightEffects
                            if light.kind == .sky {
                                Divider().overlay(Color.white.opacity(0.2))
                                dayCycle
                            }
                        }
                        Divider().overlay(Color.white.opacity(0.2))
                        videoSettings
                        Divider().overlay(Color.white.opacity(0.2))
                        HStack {
                            Button("Boucler (fin = début)") { session.closeLoops() }
                            Spacer()
                            if item.animation != nil {
                                Button("Supprimer l'animation", role: .destructive) { session.clearAnimation() }
                            }
                        }
                    }
                }
                .padding(12)
            }
            .frame(maxHeight: 480)
        }
        .font(.system(size: 14))
        .foregroundStyle(.white)
        .frame(width: 380)
        .background(RoundedRectangle(cornerRadius: 12).fill(Color(white: 0.12)))
        .clipShape(RoundedRectangle(cornerRadius: 12))
        .overlay(RoundedRectangle(cornerRadius: 12).stroke(Color.white.opacity(0.25)))
        .shadow(radius: 8)
        .offset(offset)
        .onAppear(perform: load)
        .onChange(of: session.activeID) { _, _ in load() }
    }

    private func load() {
        effect = session.activeAnimation?.lightEffect ?? LightEffect()
        yaw = session.activeAnimation?.yaw.value(at: session.currentFrame) ?? 0
        tilt = session.activeAnimation?.pitch.value(at: session.currentFrame) ?? 0
        roll = session.activeAnimation?.roll.value(at: session.currentFrame) ?? 0
        videoExposure = session.timeline.exposureOffset(at: session.currentFrame)
    }

    private var header: some View {
        HStack {
            Image(systemName: "line.3.horizontal").foregroundStyle(.white.opacity(0.6))
            Text("Animation").font(.headline)
            Spacer()
            Button { session.showAnimationPanel = false } label: { Image(systemName: "xmark.circle.fill") }
        }
        .font(.system(size: 17))
        .padding(.horizontal, 12)
        .padding(.vertical, 8)
        .contentShape(Rectangle())
        .gesture(DragGesture(coordinateSpace: .global)
            .onChanged { drag in
                let start = dragStart ?? offset
                dragStart = start
                offset = CGSize(width: start.width + drag.translation.width, height: start.height + drag.translation.height)
            }
            .onEnded { _ in dragStart = nil })
    }

    @ViewBuilder private func frameByFrame(_ item: StackItem) -> some View {
        Text("Image par image").font(.subheadline.weight(.semibold))
        if item.animation?.isFrameByFrame == true {
            HStack(spacing: 8) {
                Button("Nouvelle") { session.newCel(copy: false) }
                Button("Copie") { session.newCel(copy: true) }
                Button("Supprimer", role: .destructive) { session.deleteCel() }
            }
            .buttonStyle(.bordered)
            HStack {
                Text("Durée de la cellule")
                Spacer()
                Button { session.changeCelDuration(-1) } label: { Image(systemName: "minus.circle") }
                Text("\(session.activeAnimation?.cel(at: session.currentFrame)?.duration ?? 0)").monospacedDigit().frame(width: 32)
                Button { session.changeCelDuration(1) } label: { Image(systemName: "plus.circle") }
            }
            HStack {
                Stepper("Pelures avant : \(session.onionBefore)", value: Binding(get: { session.onionBefore },
                                                                                set: { session.onionBefore = $0; session.updateOnion() }), in: 0...3)
            }
            Stepper("Pelures après : \(session.onionAfter)", value: Binding(get: { session.onionAfter },
                                                                           set: { session.onionAfter = $0; session.updateOnion() }), in: 0...3)
            Button("Revenir à un calque fixe") { session.flattenFrameByFrame() }
        } else if item.layer != nil, item.light == nil {
            Button("Convertir en calque image par image") { session.convertToFrameByFrame() }
                .buttonStyle(.bordered)
            Text("Chaque cellule est un dessin tenu pendant une ou plusieurs images. Peindre sur une image vide crée une cellule.")
                .font(.caption).foregroundStyle(.white.opacity(0.6))
        }
    }

    @ViewBuilder private func keys(_ item: StackItem) -> some View {
        let animation = item.animation
        Text("Clés à l'image \(session.currentFrame + 1)").font(.subheadline.weight(.semibold))
        HStack {
            keyButton("Opacité", on: animation?.opacity.key(at: session.currentFrame) != nil) { session.toggleOpacityKey() }
            keyButton("Visibilité", on: animation?.visibility.key(at: session.currentFrame) != nil) { session.toggleVisibilityKey() }
            if item.light != nil {
                keyButton("Lumière", on: animation?.light.key(at: session.currentFrame) != nil) {
                    if animation?.light.key(at: session.currentFrame) != nil {
                        session.removeLightKey()
                    } else if let light = item.light {
                        if !session.keyLightIfAnimated(light) { _ = session.forceLightKey(light) }
                    }
                }
            }
        }
        if let easing = session.currentEasing {
            Picker("Courbe vers la clé suivante", selection: Binding(get: { easing }, set: { session.setEasing($0) })) {
                ForEach(Easing.allCases, id: \.self) { Text($0.label).tag($0) }
            }
        }
        Text("Opacité : règle-la dans le panneau Calques, elle devient une clé. Clé auto (●) : tout réglage pose une clé.")
            .font(.caption).foregroundStyle(.white.opacity(0.6))
    }

    private func keyButton(_ title: String, on: Bool, action: @escaping () -> Void) -> some View {
        Button(action: action) {
            Label(tr(title), systemImage: on ? "diamond.fill" : "diamond")
        }
        .buttonStyle(.bordered)
        .tint(on ? .yellow : .gray)
    }

    @ViewBuilder private var rotation: some View {
        Text("Rotation autour de la verticale").font(.subheadline.weight(.semibold))
        HStack {
            Slider(value: $yaw, in: -180...180, step: 1, onEditingChanged: { editing in
                if !editing { session.setYawKey(yaw) }
            })
            Text("\(Int(yaw))°").monospacedDigit().frame(width: 48, alignment: .trailing)
        }
        HStack {
            Button("Défilement en boucle (1 tour)") { session.makeYawLoop(turns: 1) }
            Spacer()
            if session.activeAnimation?.yaw.key(at: session.currentFrame) != nil {
                Button("Retirer la clé", role: .destructive) { session.removeYawKey() }
            }
        }
        Text("Nuages qui défilent, ciel qui tourne : la fin rejoint le début sans saut.").font(.caption).foregroundStyle(.white.opacity(0.6))
        Text("Inclinaison et roulis (toute la sphère)").font(.subheadline.weight(.semibold))
        HStack {
            Text("Inclinaison").frame(width: 84, alignment: .leading)
            Slider(value: $tilt, in: -90...90, step: 1, onEditingChanged: { editing in
                if !editing { session.setTiltKey(pitch: tilt, roll: roll) }
            })
            Text("\(Int(tilt))°").monospacedDigit().frame(width: 48, alignment: .trailing)
        }
        HStack {
            Text("Roulis").frame(width: 84, alignment: .leading)
            Slider(value: $roll, in: -180...180, step: 1, onEditingChanged: { editing in
                if !editing { session.setTiltKey(pitch: tilt, roll: roll) }
            })
            Text("\(Int(roll))°").monospacedDigit().frame(width: 48, alignment: .trailing)
        }
        if session.activeAnimation?.pitch.key(at: session.currentFrame) != nil {
            Button("Retirer la clé d'inclinaison", role: .destructive) { session.removeTiltKey() }
        }
        Text("Déplace le contenu n'importe où sur la sphère (lune qui monte, objet qui passe au-dessus).")
            .font(.caption).foregroundStyle(.white.opacity(0.6))
    }

    /// Réglages de la vidéo (pour toute l'animation) : trajet de caméra de la vidéo plate et exposition animée.
    @ViewBuilder private var videoSettings: some View {
        let frame = session.currentFrame
        Text("Vidéo : caméra et exposition").font(.subheadline.weight(.semibold))
        HStack {
            Button("Clé de caméra = vue", systemImage: "video.badge.plus") { session.setCameraKeyFromView() }
            if session.timeline.camera?.key(at: frame) != nil {
                Button("Retirer", role: .destructive) { session.removeCameraKey() }
            }
        }
        if session.timeline.camera != nil {
            Button("Regarder par la caméra à cette image", systemImage: "eye") { session.lookThroughCamera() }
        }
        HStack {
            Text("Exposition").frame(width: 84, alignment: .leading)
            Slider(value: $videoExposure, in: -6...6, step: 0.1, onEditingChanged: { editing in
                if !editing { session.setExposureKey(videoExposure) }
            })
            Text(String(format: tr("%+.1f EV"), videoExposure)).monospacedDigit().frame(width: 64, alignment: .trailing)
        }
        if session.timeline.exposure?.key(at: frame) != nil {
            Button("Retirer la clé d'exposition", role: .destructive) { session.removeExposureKey() }
        }
        Text("La caméra sert à l'export « Vidéo plate 16:9 » ; l'exposition s'applique aux deux vidéos.")
            .font(.caption).foregroundStyle(.white.opacity(0.6))
    }

    @ViewBuilder private var lightEffects: some View {
        Text("Effet sur l'intensité").font(.subheadline.weight(.semibold))
        Picker("Effet", selection: $effect.kind) {
            ForEach(LightEffect.Kind.allCases, id: \.self) { Text($0.label).tag($0) }
        }
        .pickerStyle(.segmented)
        if effect.kind != .none {
            HStack {
                Text("Amplitude").frame(width: 90, alignment: .leading)
                Slider(value: $effect.amount, in: 0.1...6)
                Text(String(format: tr("%.1f EV"), effect.amount)).monospacedDigit().frame(width: 60)
            }
            HStack {
                Text("Vitesse").frame(width: 90, alignment: .leading)
                Slider(value: $effect.speed, in: 0.1...20)
                Text(String(format: tr("%.1f Hz"), effect.speed)).monospacedDigit().frame(width: 60)
            }
        }
        Button("Appliquer l'effet") { session.setLightEffect(effect) }.buttonStyle(.bordered)
    }

    @ViewBuilder private var dayCycle: some View {
        Text("Cycle jour / nuit (position réelle du soleil)").font(.subheadline.weight(.semibold))
        HStack {
            Text("Latitude").frame(width: 90, alignment: .leading)
            Slider(value: $cycle.latitude, in: -66...66)
            Text(String(format: tr("%.0f°"), cycle.latitude)).monospacedDigit().frame(width: 48)
        }
        DatePicker("Jour", selection: $cycle.day, displayedComponents: .date)
        HStack {
            Text("De").frame(width: 90, alignment: .leading)
            Slider(value: $cycle.startHour, in: 0...24, step: 0.25)
            Text(hour(cycle.startHour)).monospacedDigit().frame(width: 48)
        }
        HStack {
            Text("À").frame(width: 90, alignment: .leading)
            Slider(value: $cycle.endHour, in: 0...24, step: 0.25)
            Text(hour(cycle.endHour)).monospacedDigit().frame(width: 48)
        }
        HStack {
            Text("Nord").frame(width: 90, alignment: .leading)
            Slider(value: Binding(get: { cycle.northOffset * 180 / .pi }, set: { cycle.northOffset = $0 * .pi / 180 }), in: -180...180, step: 5)
            Text("\(Int(cycle.northOffset * 180 / .pi))°").monospacedDigit().frame(width: 48)
        }
        Stepper("Une clé toutes les \(cycleStep) images", value: $cycleStep, in: 1...24)
        Button("Créer le cycle sur la plage de lecture") { session.applyDayCycle(cycle, step: cycleStep) }
            .buttonStyle(.borderedProminent)
        Text("Heures solaires locales. Le soleil se lève et se couche à sa vraie position, plus chaud et plus faible près de l'horizon.")
            .font(.caption).foregroundStyle(.white.opacity(0.6))
    }

    private func hour(_ h: Double) -> String {
        String(format: tr("%02d:%02d"), Int(h) % 24, Int((h - h.rounded(.down)) * 60))
    }
}

extension CanvasSession {
    /// Clé de lumière posée à la demande (bouton losange), même sans piste ni clé automatique.
    func forceLightKey(_ light: LightSource) -> Bool {
        guard activeItem?.light != nil else { return false }
        recordAnimation("Clé de lumière") {
            stack.update(activeID) { item in
                var animation = item.animation ?? ItemAnimation(base: item.layer)
                animation.light.set(light, at: currentFrame)
                item.animation = animation
            }
        }
        return true
    }
}

// MARK: - Export de l'animation

/// Feuille d'export : séquence d'images pour les logiciels 3D (EXR, HDR, PNG) ou vidéo 360 à partager.
struct AnimationExportSheet: View {
    @Bindable var session: CanvasSession
    @Environment(\.dismiss) private var dismiss

    enum Target: String, CaseIterable {
        case exr, hdr, png, video, cameraVideo

        var isVideo: Bool { self == .video || self == .cameraVideo }

        var label: String {
            switch self {
            case .exr: tr("Séquence EXR (HDRI animé)")
            case .hdr: tr("Séquence Radiance HDR")
            case .png: tr("Séquence PNG")
            case .video: tr("Vidéo 360 (MP4)")
            case .cameraVideo: tr("Vidéo plate 16:9 (trajet de caméra)")
            }
        }
    }

    @State private var target: Target = .exr
    @State private var pixelType: EXRPixelType = .half
    @State private var preset: OrientationPreset = .blender
    @State private var downscale = 1
    @State private var fullPower = true
    @State private var codec: AnimationExporter.VideoCodec = .h264
    @State private var videoWidth = 4096
    @State private var flatWidth = 1920
    @State private var exposure = 0.0
    @State private var toneMapping: ToneMapping = .aces

    private var format: PanoramaFormat {
        switch target {
        case .exr, .video, .cameraVideo: .exr(pixelType, .zip, includeAlpha: false)
        case .hdr: .hdr
        case .png: .png(bitDepth: 8, includeAlpha: false)
        }
    }

    private var options: PanoramaExportOptions {
        PanoramaExportOptions(downscale: downscale, paper: session.stack.background,
                              orientation: target.isVideo ? .identity : preset.orientation,
                              display: DisplayTransform(exposure: exposure, toneMapping: toneMapping),
                              fullPowerLights: fullPower)
    }

    private var frameCount: Int { session.timeline.range.count }

    private var rangeDescription: String {
        let range = session.timeline.range
        let seconds: Double = Double(frameCount) / Double(session.timeline.fps)
        let duration = String(format: tr("%.1f"), seconds)
        return "Images \(range.lowerBound + 1) à \(range.upperBound + 1) : \(frameCount) images à \(session.timeline.fps) i/s (\(duration) s)"
    }

    var body: some View {
        NavigationStack {
            Form {
                Section("Plage") {
                    Text(rangeDescription)
                    Text("La plage se règle dans le menu de la ligne de temps.").font(.caption).foregroundStyle(.secondary)
                }
                Section("Format") {
                    Picker("Sortie", selection: $target) {
                        ForEach(Target.allCases, id: \.self) { Text($0.label).tag($0) }
                    }
                    if target.isVideo {
                        Picker("Codec", selection: $codec) {
                            ForEach(AnimationExporter.VideoCodec.allCases, id: \.self) { Text($0.label).tag($0) }
                        }
                        if target == .cameraVideo {
                            Picker("Définition", selection: $flatWidth) {
                                Text("1280 × 720").tag(1280)
                                Text("1920 × 1080").tag(1920)
                                Text("3840 × 2160").tag(3840)
                            }
                            Text(session.timeline.camera == nil
                                 ? "Aucune clé de caméra : la vidéo regarde droit devant. Pose des clés dans le panneau Animation."
                                 : "La caméra suit ses clés (panneau Animation > Vidéo). Pour les réseaux sociaux et les présentations.")
                                .font(.caption).foregroundStyle(.secondary)
                        } else {
                            Picker("Largeur", selection: $videoWidth) {
                                ForEach([2048, 4096, 8192].filter { $0 <= session.stack.width }, id: \.self) { Text("\($0) × \($0 / 2)").tag($0) }
                            }
                            Text("Métadonnées sphériques incluses : la vidéo se lit en 360 (YouTube, casques).")
                                .font(.caption).foregroundStyle(.secondary)
                        }
                    } else {
                        if target == .exr {
                            Picker("Précision", selection: $pixelType) {
                                Text("16 bits (half)").tag(EXRPixelType.half)
                                Text("32 bits (float)").tag(EXRPixelType.float)
                            }
                        }
                        Picker("Orientation", selection: $preset) {
                            ForEach(OrientationPreset.allCases, id: \.self) { Text($0.label).tag($0) }
                        }
                        Picker("Résolution", selection: $downscale) {
                            ForEach([1, 2, 4].filter { session.stack.width / $0 >= 512 }, id: \.self) { d in
                                Text("\(session.stack.width / d) × \(session.stack.height / d)").tag(d)
                            }
                        }
                        if target != .png {
                            Toggle("Lumières à pleine puissance", isOn: $fullPower)
                        }
                        Text("Fichiers nom_0001, nom_0002… : dans Blender, Image Texture > Image Sequence ; dans Maya, « Use Image Sequence ».")
                            .font(.caption).foregroundStyle(.secondary)
                    }
                }
                if target == .png || target.isVideo {
                    Section("Rendu d'écran") {
                        HStack {
                            Text("Exposition")
                            Slider(value: $exposure, in: -6...6, step: 0.5)
                            Text(String(format: tr("%+.1f EV"), exposure)).monospacedDigit().frame(width: 70)
                        }
                        Picker("Courbe", selection: $toneMapping) {
                            ForEach(ToneMapping.allCases, id: \.self) { Text($0.label).tag($0) }
                        }
                    }
                }
                Section {
                    if session.isExporting {
                        ProgressView(value: session.exportProgress)
                        Button("Annuler l'export", role: .destructive) { session.cancelExport() }
                    } else {
                        Button("Exporter \(target.isVideo ? "la vidéo" : "les \(frameCount) images")", systemImage: "square.and.arrow.up") {
                            session.startAnimationExport(format: format, options: options, video: target.isVideo ? codec : nil,
                                                         videoWidth: videoWidth,
                                                         flatVideo: target == .cameraVideo ? (width: flatWidth, height: flatWidth * 9 / 16) : nil)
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
            .navigationTitle("Exporter l'animation")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar { Button("Fermer") { dismiss() }.disabled(session.isExporting) }
        }
        .interactiveDismissDisabled(session.isExporting)
    }
}

extension CanvasSession {
    /// iPadOS manque de mémoire : les images calculées de l'animation (lumières, rotations) sont oubliées,
    /// elles seront recalculées à la demande ; les calques affichés restent tenus par la pile.
    func handleMemoryWarning() {
        frameEvaluator.purge()
        if isPlaying { stopPlayback() }
        // Cache de tuiles du GPU et textures de travail du trait, puis tuiles des calques (recompressées).
        canvas?.releaseMemory()
        relieveMemory(force: true)
        if showPerformance { showToast("Mémoire basse : caches de l'animation vidés") }
    }
}
