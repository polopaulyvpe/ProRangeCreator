import PRCore
import PREngine
import PRStorage
import SwiftUI
import simd

/// Lumières pour la 3D : calques de lumière modifiables (soleil, disque, softbox, ciel physique), aperçu d'éclairage
/// sur des sphères d'essai, histogramme des luminances, sonde au centre de la vue.
extension CanvasSession {
    /// Lumière du calque actif (nil : calque de pixels ordinaire).
    var activeLight: LightSource? { activeItem?.light }

    /// Ajoute une lumière sur un nouveau calque, visée au centre de la vue (le ciel va tout en bas de la pile).
    func addLight(_ kind: LightSource.Kind) {
        addLight(LightPreset.standard(kind))
    }

    /// Ajoute une lumière préréglée (bande, dégradé, cache…), visée au centre de la vue.
    func addLight(_ preset: LightPreset) {
        let center = view.direction(atNDC: .zero, aspect: lastAspect) ?? [0, 0, -1]
        var light = preset.light
        light.longitude = Equirect.longitude(of: center)
        light.latitude = Equirect.latitude(of: center)
        addLight(light, name: preset.name)
    }

    /// Ajoute une lumière donnée sur un nouveau calque (une entrée d'historique).
    func addLight(_ source: LightSource, name: String) {
        strokeCancelled()
        guard stack.canAddLayer else {
            fileMessage = "Limite de \(LayerStack.maxLayers) calques atteinte"
            return
        }
        let kind = source.kind
        var light = source
        if kind == .sky { light.latitude = min(1.2, max(0.2, light.latitude)) }
        let before = stack.items
        guard let item = stack.addLayer(above: kind == .sky ? nil : activeID, name: name), let layer = item.layer else { return }
        if kind == .sky {
            for _ in 0..<stack.items.count {
                guard let position = stack.children(of: nil).firstIndex(where: { $0.id == item.id }), position > 0 else { break }
                stack.move(item.id, by: -1)
            }
        }
        stack.update(item.id) { $0.light = light }
        layer.beginOperation()
        LightRasterizer.render(light, into: layer)
        let deltas = layer.endOperation()
        history.record(HistoryEntry(name: name, layerID: layer.id, deltas: deltas, structure: (before, stack.items)))
        refreshHistory()
        selectLayer(item.id)
        showLights = true
        warnIfClipped(light)
    }

    /// Applique de nouveaux réglages à la lumière du calque actif (une entrée d'historique).
    /// Lumière animée (ou clé automatique) : le réglage devient une clé à l'image courante.
    func commitLight(_ light: LightSource) {
        guard let item = activeItem, item.light != nil, item.light != light else { return }
        if activeIsLocked {
            showToast("Le calque est verrouillé")
            return
        }
        if keyLightIfAnimated(light) {
            warnIfClipped(light)
            return
        }
        // Un calque animé montre un calque calculé : c'est sa base qui garde les pixels de la lumière.
        guard let layer = item.animation?.base ?? item.layer else { return }
        strokeCancelled()
        let before = stack.items
        layer.beginOperation()
        LightRasterizer.render(light, into: layer)
        let deltas = layer.endOperation()
        stack.update(item.id) { $0.light = light }
        history.record(HistoryEntry(name: "Lumière", layerID: layer.id, deltas: deltas, structure: (before, stack.items)))
        refreshHistory()
        applyFrame()
        structureChanged()
        warnIfClipped(light)
    }

    /// Le calque garde ses pixels mais n'est plus une lumière : on peut peindre dessus sans qu'un réglage l'efface.
    func rasterizeLight() {
        guard activeLight != nil else { return }
        strokeCancelled()
        let before = stack.items
        stack.update(activeID) { item in
            item.light = nil
            item.animation?.light.removeAll()
            item.animation?.lightEffect = LightEffect()
        }
        history.record(HistoryEntry(name: "Rastériser la lumière", layerID: activeID, deltas: [], structure: (before, stack.items)))
        refreshHistory()
        animationChanged()
    }

    /// Extrait le soleil du calque actif (HDRI importé) : il est retiré des pixels (remplacé par le ciel autour) et
    /// devient un calque de lumière modifiable au-dessus, de même énergie, couleur, taille et position.
    func extractSun() {
        strokeCancelled()
        applyTransform()
        guard activeLight == nil, let item = activeItem, let layer = item.layer else {
            showToast("Choisis d'abord le calque qui contient le HDRI")
            return
        }
        guard !refuseIfLocked() else { return }
        guard let sun = SunExtractor.find(in: layer) else {
            showToast("Aucun soleil trouvé : rien d'assez brillant dans ce calque")
            return
        }
        layer.beginOperation()
        SunExtractor.remove(sun, from: layer)
        let deltas = layer.endOperation()
        if !deltas.isEmpty {
            history.record(HistoryEntry(name: "Retirer le soleil", layerID: layer.id, deltas: deltas))
            refreshHistory()
            structureChanged()
        }
        addLight(sun.light, name: "Soleil extrait")
        let degrees = sun.light.size * 180 / .pi
        showToast(String(format: tr("Soleil extrait : %.2f° de diamètre, %+.1f EV d'éclairement"), degrees, sun.light.ev))
    }

    private func warnIfClipped(_ light: LightSource) {
        if light.exceedsHalfFloat {
            showToast("Lumière plus forte que ce que garde un calque 16 bits : écrêtée à l'écran, rendue entière à l'export EXR 32 bits.")
        }
    }

    /// Recalcule l'aperçu d'éclairage un peu après la dernière opération (une seule fois pour une rafale).
    func scheduleLightingRefresh() {
        guard showLightingPreview else { return }
        lightingTask?.cancel()
        lightingTask = Task { [weak self] in
            try? await Task.sleep(for: .milliseconds(300))
            guard !Task.isCancelled, let self else { return }
            self.refreshLighting()
        }
    }

    /// Sphères d'essai, mesures et sonde, d'après le panorama tel qu'il est affiché.
    func refreshLighting() {
        guard let canvas, let renderer, let environment = try? canvas.environment(renderer: renderer, width: 256) else { return }
        let preview = LightingPreview(environment: environment, width: 256, height: 128)
        let look = view.capturedLook
        let rotation = ViewState.rotation(yaw: look.yaw, pitch: look.pitch, roll: 0)
        let display = DisplayTransform(exposure: exposure, toneMapping: toneMapping)
        let side = 120
        lightingSpheres = LightingPreview.Material.allCases.compactMap { material in
            var rgba = preview.renderSphere(material, side: side, rotation: rotation, display: display)
            for i in stride(from: 0, to: rgba.count, by: 4) {
                let a = UInt16(rgba[i + 3])
                for k in 0..<3 { rgba[i + k] = UInt8(UInt16(rgba[i + k]) * a / 255) }
            }
            return Self.cgImage(rgba: rgba, width: side, height: side)
        }
        lightingStats = LuminanceStats(environment: environment, width: 256, height: 128, exposure: exposure)
        probe = probeCenter()
    }

    /// Place la lumière active (ou une nouvelle softbox) là où elle se reflète au point touché de la sphère chrome.
    func placeLight(reflectedAt sx: Double, _ sy: Double) {
        let look = view.capturedLook
        let rotation = ViewState.rotation(yaw: look.yaw, pitch: look.pitch, roll: 0)
        guard let d = LightingPreview.reflectedDirection(sx: sx, sy: sy, rotation: rotation) else { return }
        if var light = activeLight, light.kind != .sky {
            light.longitude = Equirect.longitude(of: d)
            light.latitude = Equirect.latitude(of: d)
            commitLight(light)
        } else {
            var light = LightSource(kind: .rectangle)
            light.longitude = Equirect.longitude(of: d)
            light.latitude = Equirect.latitude(of: d)
            addLight(light, name: "Softbox")
        }
        scheduleLightingRefresh()
    }

    /// Radiance exacte (calques composés sur le CPU) au centre de la vue.
    func probeCenter() -> SIMD3<Float>? {
        guard let d = view.direction(atNDC: .zero, aspect: lastAspect) else { return nil }
        let p = Equirect.pixel(from: d, width: stack.width, height: stack.height)
        let x = min(stack.width - 1, max(0, Int(p.x))), y = min(stack.height - 1, max(0, Int(p.y)))
        let side = TileSize.side
        let paper: SIMD3<Float>? = stack.backgroundVisible ? stack.background : nil
        let tile = LayerCompositor.compositeTile(TileCoord(x: x / side, y: y / side), stack: stack, paper: paper, space: blendSpace)
        let c = tile[(y % side) * side + x % side]
        return SIMD3<Float>(c.x, c.y, c.z)
    }
}

/// En-tête déplaçable des fenêtres flottantes d'éclairage.
struct FloatingHeader: View {
    let title: String
    @Binding var offset: CGSize
    @Binding var dragStart: CGSize?
    var trailing: AnyView? = nil
    let close: () -> Void

    var body: some View {
        HStack(spacing: 10) {
            Image(systemName: "line.3.horizontal").foregroundStyle(.white.opacity(0.6))
            Text(tr(title)).font(.headline)
            Spacer()
            if let trailing { trailing }
            Button(action: close) { Image(systemName: "xmark.circle.fill") }
        }
        .font(.system(size: 17))
        .foregroundStyle(.white)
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
}

/// Réglages des lumières : ajout, puis réglage de la lumière du calque actif (validé au lâcher de chaque curseur).
struct LightsPanel: View {
    @Bindable var session: CanvasSession
    @State private var draft: LightSource?
    @State private var offset = CGSize.zero
    @State private var dragStart: CGSize?

    var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            FloatingHeader(title: "Lumières", offset: $offset, dragStart: $dragStart) { session.showLights = false }
            ScrollView {
                VStack(alignment: .leading, spacing: 10) {
                    LazyVGrid(columns: [GridItem(.adaptive(minimum: 112), spacing: 6)], alignment: .leading, spacing: 6) {
                        ForEach(LightPreset.all) { preset in
                            Button { session.addLight(preset) } label: {
                                Label(preset.name, systemImage: preset.symbol)
                                    .font(.system(size: 13, weight: .medium))
                                    .frame(maxWidth: .infinity, alignment: .leading)
                            }
                            .buttonStyle(.bordered)
                        }
                    }
                    Button("Extraire le soleil du calque actif (HDRI importé)", systemImage: "sun.and.horizon") {
                        session.extractSun()
                    }
                    .font(.system(size: 13))
                    if draft != nil {
                        editor
                    } else {
                        Text("Le calque actif n'est pas une lumière. Ajoute un soleil, un disque, une softbox ou un ciel : ils restent modifiables.")
                            .font(.caption).foregroundStyle(.white.opacity(0.7))
                    }
                }
                .padding(12)
            }
            .frame(maxHeight: 460)
        }
        .frame(width: 400)
        .background(RoundedRectangle(cornerRadius: 12).fill(Color(white: 0.12)))
        .clipShape(RoundedRectangle(cornerRadius: 12))
        .overlay(RoundedRectangle(cornerRadius: 12).stroke(Color.white.opacity(0.25)))
        .shadow(radius: 8)
        .offset(offset)
        .onAppear { draft = session.activeLight }
        .onChange(of: session.layersVersion) { _, _ in draft = session.activeLight }
        .onChange(of: session.activeID) { _, _ in draft = session.activeLight }
    }

    private func symbol(_ kind: LightSource.Kind) -> String {
        switch kind {
        case .sun: "sun.max.fill"
        case .disc: "circle.fill"
        case .rectangle: "rectangle.fill"
        case .sky: "cloud.sun.fill"
        case .ring: "circle.circle"
        }
    }

    private func commit() {
        if let draft { session.commitLight(draft) }
    }

    /// Valeur de la lumière en cours, en unités d'affichage (`scale` : radians → degrés).
    private func bind(_ path: WritableKeyPath<LightSource, Double>, scale: Double = 1) -> Binding<Double> {
        Binding(get: { (draft?[keyPath: path] ?? 0) * scale },
                set: { value in draft?[keyPath: path] = value / scale })
    }

    private func slider(_ title: String, _ value: Binding<Double>, _ range: ClosedRange<Double>, _ format: String) -> some View {
        HStack {
            Text(tr(title)).frame(width: 112, alignment: .leading)
            Slider(value: value, in: range) { editing in if !editing { commit() } }
            Text(String(format: format, value.wrappedValue)).monospacedDigit().frame(width: 74, alignment: .trailing)
        }
        .font(.system(size: 14))
        .foregroundStyle(.white.opacity(0.9))
    }

    private func toggle(_ title: String, _ value: Binding<Bool>) -> some View {
        Toggle(tr(title), isOn: Binding(get: { value.wrappedValue }, set: { value.wrappedValue = $0; commit() }))
            .font(.system(size: 14))
            .foregroundStyle(.white.opacity(0.9))
    }

    @ViewBuilder private var editor: some View {
        let degrees = 180 / Double.pi
        let kind = draft?.kind ?? .sun
        Text(kind.label).font(.headline).foregroundStyle(.white)
        slider(kind == .sky ? "Soleil : azimut" : "Azimut", bind(\.longitude, scale: degrees), -180...180, "%.1f°")
        slider(kind == .sky ? "Soleil : hauteur" : "Hauteur", bind(\.latitude, scale: degrees), kind == .sky ? 0...90 : -90...90, "%.1f°")
        Button("Viser le centre de la vue") {
            let center = session.view.direction(atNDC: .zero, aspect: session.lastAspect) ?? [0, 0, -1]
            draft?.longitude = Equirect.longitude(of: center)
            draft?.latitude = kind == .sky ? min(1.5, max(0.01, Equirect.latitude(of: center))) : Equirect.latitude(of: center)
            commit()
        }
        .font(.system(size: 14))
        switch kind {
        case .sun, .disc:
            slider("Diamètre", bind(\.size, scale: degrees), kind == .sun ? 0.1...5 : 1...120, "%.2f°")
            slider("Adoucissement", bind(\.softness), 0...1, "%.2f")
        case .rectangle:
            slider("Largeur", bind(\.size, scale: degrees), 1...150, "%.1f°")
            slider("Hauteur (taille)", bind(\.height, scale: degrees), 1...150, "%.1f°")
            slider("Rotation", bind(\.rotation, scale: degrees), -90...90, "%.0f°")
            slider("Adoucissement", bind(\.softness), 0...1, "%.2f")
            if draft?.blocks != true {
                slider("Dégradé", Binding(get: { draft?.gradient ?? 0 }, set: { draft?.gradient = $0 }), 0...1, "%.2f")
            }
        case .ring:
            slider("Diamètre", bind(\.size, scale: degrees), 2...120, "%.1f°")
            slider("Trou", Binding(get: { draft?.innerRatio ?? 0.7 }, set: { draft?.innerRatio = $0 }), 0...0.95, "%.2f")
            slider("Adoucissement", bind(\.softness), 0...1, "%.2f")
        case .sky:
            slider("Turbidité", bind(\.turbidity), 1.7...10, "%.1f")
            slider("Albédo du sol", bind(\.groundAlbedo), 0...1, "%.2f")
            slider("Luminance zénith", bind(\.ev), -8...8, "%+.1f EV")
            toggle("Soleil dans le ciel", Binding(get: { draft?.sunEV != nil },
                                                  set: { draft?.sunEV = $0 ? (draft?.sunEV ?? 1.5) : nil }))
            if draft?.sunEV != nil {
                slider("Soleil : éclairement", Binding(get: { draft?.sunEV ?? 0 }, set: { draft?.sunEV = $0 }), -4...8, "%+.1f EV")
                slider("Soleil : diamètre", bind(\.size, scale: degrees), 0.1...5, "%.2f°")
            }
        }
        if kind != .sky {
            toggle("Cache noir (retire la lumière)", Binding(get: { draft?.blocks ?? false },
                                                           set: { draft?.isBlocker = $0 ? true : nil }))
        }
        if kind != .sky, draft?.blocks != true {
            slider(draft?.constantEnergy == true ? "Éclairement" : "Radiance", bind(\.ev), -6...16, "%+.1f EV")
            toggle("Énergie constante (taille sans effet sur l'éclairage)", Binding(get: { draft?.constantEnergy ?? true },
                                                                                   set: { draft?.constantEnergy = $0 }))
        }
        toggle("Couleur par température", Binding(get: { draft?.usesKelvin ?? true }, set: { draft?.usesKelvin = $0 }))
        if draft?.usesKelvin == true {
            slider("Température", bind(\.kelvin), 1000...20000, "%.0f K")
        } else {
            Button("Prendre la couleur courante") {
                let c = ColorTransfer.toLinear(SIMD3<Float>(Float(session.color.x), Float(session.color.y), Float(session.color.z)))
                let y = max(1e-4, Photometry.luminance(c))
                draft?.color = SIMD3<Double>(Double(c.x / y), Double(c.y / y), Double(c.z / y))
                commit()
            }
            .font(.system(size: 14))
        }
        if let draft {
            Text(String(format: tr("Radiance au centre : %.4g · angle solide : %.3g sr"), Double(Photometry.luminance(draft.kind == .sky ? .zero : draft.radiance)), draft.solidAngle))
                .font(.caption).foregroundStyle(.white.opacity(0.6))
            if draft.exceedsHalfFloat {
                Text("Plus forte qu'un calque 16 bits (max 65 000) : écrêtée dans l'app, rendue à pleine puissance à l'export EXR 32 bits, TIFF 32 bits ou Radiance.")
                    .font(.caption).foregroundStyle(.orange)
            }
        }
        Button("Rastériser (peindre dessus)") { session.rasterizeLight() }
            .font(.system(size: 14))
        Text("Régler une lumière recalcule tout son calque : ce qui est peint dessus est effacé. Rastérise-la avant de peindre.")
            .font(.caption).foregroundStyle(.white.opacity(0.6))
    }
}

/// Aperçu d'éclairage : sphères chrome, gris 18 % et blanc mat éclairées par le panorama, histogramme et mesures.
struct LightingPreviewPanel: View {
    @Bindable var session: CanvasSession
    @State private var offset = CGSize.zero
    @State private var dragStart: CGSize?

    var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            FloatingHeader(title: "Aperçu d'éclairage", offset: $offset, dragStart: $dragStart,
                           trailing: AnyView(Button { session.refreshLighting() } label: { Image(systemName: "arrow.clockwise") })) {
                session.showLightingPreview = false
            }
            VStack(alignment: .leading, spacing: 10) {
                HStack(spacing: 8) {
                    ForEach(Array(zip(LightingPreview.Material.allCases, session.lightingSpheres)), id: \.0) { pair in
                        VStack(spacing: 4) {
                            Image(decorative: pair.1, scale: 1).resizable().frame(width: 104, height: 104)
                                .contentShape(Circle())
                                .onTapGesture(coordinateSpace: .local) { point in
                                    guard pair.0 == .chrome else { return }
                                    session.placeLight(reflectedAt: Double(point.x) / 52 - 1, 1 - Double(point.y) / 52)
                                }
                            Text(pair.0.label).font(.caption2).foregroundStyle(.white.opacity(0.75))
                        }
                    }
                }
                Text("Touche le reflet voulu sur la sphère chrome : la lumière active (ou une softbox) s'y place.")
                    .font(.caption).foregroundStyle(.white.opacity(0.6))
                if let stats = session.lightingStats {
                    histogram(stats).frame(height: 70)
                    HStack {
                        Text("−10 EV")
                        Spacer()
                        Text("0")
                        Spacer()
                        Text("+10")
                        Spacer()
                        Text("+20 EV")
                    }
                    .font(.caption2).foregroundStyle(.white.opacity(0.6))
                    Group {
                        if let range = stats.dynamicRange, let maxEV = stats.maxEV {
                            Text(String(format: tr("Plage dynamique : %.1f EV · maximum : %+.1f EV"), range, maxEV))
                        }
                        Text(String(format: tr("Écrêté à l'affichage : %.1f %% de la sphère"), stats.clippedFraction * 100))
                        Text(String(format: tr("Éclairement d'un sol horizontal : %.3g (%+.1f EV)"), stats.groundIrradiance,
                                    log2(max(1e-9, stats.groundIrradiance))))
                    }
                    .font(.system(size: 13)).foregroundStyle(.white.opacity(0.85))
                }
                if let probe = session.probe {
                    let luminance = Photometry.luminance(probe)
                    let kelvin = ColorTemperature.kelvin(of: probe).map { String(format: tr(" · ~%.0f K"), $0) } ?? ""
                    Text(String(format: tr("Sonde (centre) : R %.3g  V %.3g  B %.3g · L %.3g (%+.1f EV)"), probe.x, probe.y, probe.z,
                                luminance, log2(max(1e-9, Double(luminance)))) + kelvin)
                        .font(.system(size: 13)).foregroundStyle(.white.opacity(0.85))
                }
            }
            .padding(12)
        }
        .frame(width: 360)
        .background(RoundedRectangle(cornerRadius: 12).fill(Color(white: 0.12)))
        .clipShape(RoundedRectangle(cornerRadius: 12))
        .overlay(RoundedRectangle(cornerRadius: 12).stroke(Color.white.opacity(0.25)))
        .shadow(radius: 8)
        .offset(offset)
        .onAppear { session.refreshLighting() }
        .onChange(of: session.viewRevision) { _, _ in session.scheduleLightingRefresh() }
        .onChange(of: session.exposure) { _, _ in session.scheduleLightingRefresh() }
    }

    /// Histogramme des luminances (part de la sphère par demi-EV), avec le seuil d'écrêtage de l'affichage.
    private func histogram(_ stats: LuminanceStats) -> some View {
        Canvas { context, size in
            let bins = stats.bins
            let peak = max(bins.max() ?? 0, 1e-9)
            let w = size.width / CGFloat(bins.count)
            for (i, value) in bins.enumerated() where value > 0 {
                let h = CGFloat(sqrt(value / peak)) * size.height
                context.fill(Path(CGRect(x: CGFloat(i) * w, y: size.height - h, width: max(1, w - 1), height: h)),
                             with: .color(.white.opacity(0.75)))
            }
            let range = LuminanceStats.evRange
            let clip = (-session.exposure - range.lowerBound) / (range.upperBound - range.lowerBound)
            let x = CGFloat(clip) * size.width
            context.fill(Path(CGRect(x: x, y: 0, width: 2, height: size.height)), with: .color(.pink))
        }
        .background(Color.white.opacity(0.06))
    }
}
