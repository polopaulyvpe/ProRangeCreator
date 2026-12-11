import PRCore
import PRImaging
import simd
import SwiftUI
import UIKit
import UniformTypeIdentifiers

/// Sections de l'Atelier de pinceaux : l'empreinte, puis le geste, la matière déposée, et la fiche du pinceau.
enum StudioSection: String, CaseIterable, Identifiable {
    case shape, grain, strokePath, taper, stabilization, pencil, dynamics, rendering, colorDynamics, wetMix, preview, properties, about, materials

    var id: String { rawValue }

    var label: String {
        switch self {
        case .strokePath: tr("Tracé du trait")
        case .stabilization: tr("Stabilisation")
        case .taper: tr("Effilement")
        case .shape: tr("Forme")
        case .grain: tr("Grain")
        case .rendering: tr("Rendu")
        case .wetMix: tr("Mélange humide")
        case .colorDynamics: tr("Dynamique de couleur")
        case .dynamics: tr("Dynamique")
        case .pencil: tr("Apple Pencil")
        case .properties: tr("Propriétés")
        case .materials: tr("Matériaux")
        case .preview: tr("Aperçu")
        case .about: tr("À propos de ce pinceau")
        }
    }

    var symbol: String {
        switch self {
        case .strokePath: "point.topleft.down.to.point.bottomright.curvepath"
        case .stabilization: "waveform.path"
        case .taper: "scribble"
        case .shape: "seal.fill"
        case .grain: "square.grid.3x3.fill"
        case .rendering: "mountain.2.fill"
        case .wetMix: "drop.fill"
        case .colorDynamics: "fanblades.fill"
        case .dynamics: "gauge.with.dots.needle.33percent"
        case .pencil: "applepencil"
        case .properties: "list.bullet"
        case .materials: "cube"
        case .preview: "rectangle.portrait.on.rectangle.portrait"
        case .about: "info.circle.fill"
        }
    }
}

extension CanvasSession {
    /// Image (PNG ou autre) en forme ou grain, sans l'appliquer.
    func loadBrushTexture(_ url: URL, invert: Bool) -> BrushTexture? {
        let access = url.startAccessingSecurityScopedResource()
        defer { if access { url.stopAccessingSecurityScopedResource() } }
        guard let image = try? ImageDecoder.decode(url) else {
            fileMessage = "Image illisible"
            return nil
        }
        return BrushTextureImport.texture(from: image, name: url.deletingPathExtension().lastPathComponent, invert: invert)
    }
}

/// L'Atelier : sections à gauche, réglages au centre, bloc à dessin à droite ; Annuler ou valider (✓).
struct BrushStudioView: View {
    @Bindable var session: CanvasSession
    @Environment(\.dismiss) private var dismiss
    @State private var draft: BrushSettings
    @State private var section: StudioSection = .shape
    @State private var clearToken = 0
    @State private var importing: (asGrain: Bool, invert: Bool)?
    @State private var showImporter = false
    /// Pinceau double : pendant qu'on règle le secondaire, `draft` est le secondaire et le principal attend ici.
    @State private var parkedPrimary: BrushSettings?
    /// Fichier de « Mes pinceaux » modifié (nil : pinceau intégré, « Enregistrer » en crée un).
    @State private var file: URL?
    @State private var askingCopyName = false
    @State private var copyName = ""

    /// Le pinceau complet (principal avec son secondaire), tel qu'il sera appliqué.
    private var combined: BrushSettings {
        guard var primary = parkedPrimary else { return draft }
        primary.secondary = draft
        return primary
    }

    private func editSecondary(_ secondary: Bool) {
        if secondary, parkedPrimary == nil, let second = draft.secondary {
            parkedPrimary = draft
            draft = second
        } else if !secondary, parkedPrimary != nil {
            draft = combined
            parkedPrimary = nil
        }
    }

    init(session: CanvasSession) {
        self.session = session
        var settings = session.settings
        if settings.grainSource == nil { settings.grainSource = settings.grain }
        _draft = State(initialValue: settings)
        _file = State(initialValue: session.settingsFile)
    }

    /// Change le nom du pinceau complet (le principal, même pendant qu'on règle le secondaire).
    private func rename(_ name: String) {
        if parkedPrimary != nil { parkedPrimary?.name = name } else { draft.name = name }
    }

    /// Enregistre dans le fichier d'origine, ou crée l'entrée de « Mes pinceaux » pour un pinceau intégré.
    private func save() {
        let brush = combined
        let preset = BrushPreset(name: brush.name, settings: brush)
        let saved = if let file { session.overwriteBrush(preset, at: file) } else { session.saveBrush(preset) }
        guard let url = saved else { return }
        file = url
        session.settings = brush
        session.settingsFile = url
        // Réglages changés : la ligne des pinceaux récents ne doit pas rendre l'ancienne version.
        session.recentBrushes.removeAll { $0.file == url }
        session.showToast("« \(brush.name) » enregistré")
    }

    /// Nouvelle entrée de « Mes pinceaux » sous un autre nom ; l'Atelier continue sur la copie, l'original reste intact.
    private func saveCopy(named name: String) {
        let trimmed = name.trimmingCharacters(in: .whitespaces)
        guard !trimmed.isEmpty else { return }
        rename(trimmed)
        let brush = combined
        guard let url = session.saveBrush(BrushPreset(name: trimmed, settings: brush)) else { return }
        file = url
        session.settings = brush
        session.settingsFile = url
        // Réglages changés : la ligne des pinceaux récents ne doit pas rendre l'ancienne version.
        session.recentBrushes.removeAll { $0.file == url }
        session.showToast("Copie « \(trimmed) » enregistrée")
    }

    var body: some View {
        HStack(spacing: 0) {
            sidebar
            settingsColumn
            pad
        }
        .background(Color(white: 0.1).ignoresSafeArea())
        .environment(\.colorScheme, .dark)
        .fileImporter(isPresented: $showImporter, allowedContentTypes: [.image]) { result in
            guard case .success(let url) = result, let request = importing,
                  let texture = session.loadBrushTexture(url, invert: request.invert) else { return }
            if request.asGrain {
                draft.grainSource = texture
                draft.refreshGrain()
            } else {
                draft.shape = texture
            }
        }
    }

    // MARK: - Colonnes

    private var sidebar: some View {
        VStack(alignment: .leading, spacing: 14) {
            Text("Atelier de pinceaux").font(.system(size: 26, weight: .bold)).foregroundStyle(.white.opacity(0.9))
            if let image = FlatBrushPainter.preview(combined, width: 240, height: 80, radiusPixels: 16) {
                Image(decorative: image, scale: 1).resizable().aspectRatio(contentMode: .fit)
                    .padding(.vertical, 6)
            }
            if draft.secondary != nil || parkedPrimary != nil {
                // Pinceau double : on règle l'un ou l'autre ; le bloc à dessin montre toujours les deux ensemble.
                Picker("Pinceau réglé", selection: Binding(get: { parkedPrimary != nil }, set: { editSecondary($0) })) {
                    Text("Principal").tag(false)
                    Text("Secondaire").tag(true)
                }
                .pickerStyle(.segmented)
            }
            ScrollView {
                VStack(spacing: 4) {
                    ForEach(StudioSection.allCases) { s in
                        Button { section = s } label: {
                            HStack(spacing: 14) {
                                Image(systemName: s.symbol).frame(width: 24)
                                Text(s.label).font(.system(size: 18))
                                Spacer()
                            }
                            .padding(.horizontal, 14)
                            .padding(.vertical, 11)
                            .foregroundStyle(s == .materials ? Color.white.opacity(0.35) : Color.white.opacity(0.85))
                            .background(RoundedRectangle(cornerRadius: 22).fill(section == s ? Color.accentColor : .clear))
                        }
                        .buttonStyle(.plain)
                    }
                }
            }
        }
        .padding(22)
        .frame(width: 300)
        .background(RoundedRectangle(cornerRadius: 24).fill(Color(white: 0.15)).padding(8))
    }

    private var settingsColumn: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 16) {
                Text(parkedPrimary == nil ? draft.name : "\(combined.name) — secondaire")
                    .font(.system(size: 26, weight: .semibold)).foregroundStyle(.white.opacity(0.75))
                content
            }
            .padding(22)
        }
        .frame(width: 330)
    }

    private var pad: some View {
        ZStack(alignment: .top) {
            BrushPadView(settings: combined, clearToken: clearToken)
                .ignoresSafeArea()
            HStack(spacing: 14) {
                Menu {
                    Button("Effacer le bloc à dessin", systemImage: "trash") { clearToken += 1 }
                } label: {
                    Label("Bloc à dessin", systemImage: "scribble.variable")
                        .font(.system(size: 18, weight: .semibold))
                        .padding(.horizontal, 18).padding(.vertical, 11)
                        .background(Capsule().stroke(Color.white.opacity(0.2)))
                }
                Spacer()
                Menu {
                    Button(file == nil ? "Enregistrer dans Mes pinceaux" : "Enregistrer « \(combined.name) »",
                           systemImage: "square.and.arrow.down") { save() }
                    Button("Enregistrer une copie…", systemImage: "plus.square.on.square") {
                        copyName = "\(combined.name) copie"
                        askingCopyName = true
                    }
                } label: {
                    Label("Enregistrer", systemImage: "square.and.arrow.down")
                        .font(.system(size: 18, weight: .semibold))
                        .padding(.horizontal, 18).padding(.vertical, 11)
                        .background(Capsule().stroke(Color.white.opacity(0.2)))
                }
                .alert("Enregistrer une copie", isPresented: $askingCopyName) {
                    TextField("Nom du pinceau", text: $copyName)
                    Button("Annuler", role: .cancel) {}
                    Button("Enregistrer") { saveCopy(named: copyName) }
                } message: {
                    Text("La copie rejoint Mes pinceaux ; le pinceau d'origine ne change pas.")
                }
                Button("Annuler") { dismiss() }
                    .font(.system(size: 18))
                    .padding(.horizontal, 18).padding(.vertical, 11)
                    .background(Capsule().stroke(Color.white.opacity(0.2)))
                Button {
                    session.settings = combined
                    session.showToast(combined.name)
                    dismiss()
                } label: {
                    Image(systemName: "checkmark").font(.system(size: 22, weight: .bold)).foregroundStyle(.white)
                        .frame(width: 54, height: 54).background(Circle().fill(Color.accentColor))
                }
            }
            .foregroundStyle(.white.opacity(0.9))
            .padding(20)
        }
    }

    // MARK: - Sections

    @ViewBuilder private var content: some View {
        switch section {
        case .strokePath: strokePath
        case .stabilization: stabilization
        case .taper: taper
        case .shape: shape
        case .grain: grain
        case .rendering: rendering
        case .wetMix: wetMix
        case .colorDynamics: colorDynamics
        case .dynamics: dynamics
        case .pencil: pencil
        case .properties: properties
        case .materials: upcoming("Métal et rugosité servent aux modèles 3D (réglages lus dans certains pinceaux importés) : sans effet sur la peinture d'un panorama.")
        case .preview: previewSection
        case .about: about
        }
    }

    private var rendering: some View {
        Group {
            StudioCard {
                Text("Mode de rendu").font(.headline)
                Picker("Mode de rendu", selection: $draft.rendering) {
                    ForEach(BrushRendering.allCases, id: \.self) { Text($0.label).tag($0) }
                }
                .pickerStyle(.inline)
                .labelsHidden()
                Text("Glacis léger et uniforme : un trait ne fonce pas là où il repasse sur lui-même. Intense et épais : il s'accumule.")
                    .font(.caption).foregroundStyle(.white.opacity(0.5))
            }
            StudioCard {
                StudioSlider("Flux", value: $draft.flow, range: 0...1)
                Text("Part de l'opacité posée à chaque tampon : en dessous du maximum, le trait monte progressivement.")
                    .font(.caption).foregroundStyle(.white.opacity(0.5))
            }
            StudioCard {
                StudioSlider("Bords humides", value: $draft.wetEdges, range: 0...1)
                Text("Le bord du trait ressort plus foncé que son centre, comme une aquarelle qui sèche.")
                    .font(.caption).foregroundStyle(.white.opacity(0.5))
            }
            StudioCard {
                Toggle("Mode de fusion : Multiplier", isOn: $draft.multiplyBlend)
                Text("La couleur fonce la peinture déjà posée au lieu de la couvrir, comme de l'encre ou de l'aquarelle (Minke). Sur une zone vide, rien ne change.")
                    .font(.caption).foregroundStyle(.white.opacity(0.5))
            }
            if parkedPrimary == nil {
                StudioCard {
                    Text("Pinceau double").font(.headline)
                    if draft.secondary != nil {
                        Picker("Combinaison", selection: $draft.dualBlendMode) {
                            ForEach(DualBlendMode.allCases, id: \.self) { Text($0.label).tag($0) }
                        }
                        StudioSlider("Taille du secondaire", value: $draft.secondaryScale, range: 0.1...4) { String(format: tr("× %.2f"), $0) }
                        Button("Retirer le pinceau secondaire", role: .destructive) { draft.secondary = nil }
                    } else {
                        Button("Ajouter un pinceau secondaire") {
                            var second = draft
                            second.secondaryBrushes = []
                            draft.secondary = second
                            draft.dualBlendMode = .multiply
                            draft.secondaryScale = 1
                        }
                        Text("Un second pinceau dont la couverture se combine à celle du premier (texture, bords cassés…).")
                            .font(.caption).foregroundStyle(.white.opacity(0.5))
                    }
                }
            }
        }
    }

    private var wetMix: some View {
        Group {
            StudioCard {
                StudioSlider("Dilution", value: $draft.wetDilution, range: 0...1)
                StudioSlider("Charge", value: $draft.wetCharge, range: 0...1)
                StudioSlider("Attaque", value: $draft.wetAttack, range: 0...1)
                StudioSlider("Tirage", value: $draft.wetPull, range: 0...1)
                StudioSlider("Grade", value: $draft.wetGrade, range: 0...1)
                StudioSlider("Flou", value: $draft.wetBlur, range: 0...1)
                StudioSlider("Variation du flou", value: $draft.wetBlurJitter, range: 0...1)
                StudioSlider("Variation d'humidité", value: $draft.wetnessJitter, range: 0...1)
            }
            StudioCard {
                Text("Le pinceau se mélange à la peinture déjà posée sur le calque : la dilution l'éclaircit et lui fait prendre la couleur de la toile, le tirage traîne cette couleur, la charge fixe la longueur avant que le pinceau soit vide (lever le stylet le recharge). Tout part de la dilution : à 0 (et sans flou), les autres réglages n'ont aucun effet. L'aperçu ci-dessous ne montre pas le mélange : essaie sur la toile.")
                    .font(.caption).foregroundStyle(.white.opacity(0.5))
            }
        }
    }

    private var colorDynamics: some View {
        Group {
            StudioCard {
                Text("Variation par tampon").font(.headline)
                StudioSlider("Teinte", value: $draft.stampHueJitter, range: 0...1)
                StudioSlider("Saturation", value: $draft.stampSaturationJitter, range: 0...1)
                StudioSlider("Éclaircir", value: $draft.stampLightnessJitter, range: 0...1)
                StudioSlider("Assombrir", value: $draft.stampDarknessJitter, range: 0...1)
                StudioSlider("Couleur secondaire", value: $draft.stampSecondaryJitter, range: 0...1)
            }
            StudioCard {
                Text("Variation par trait").font(.headline)
                StudioSlider("Teinte", value: $draft.strokeHueJitter, range: 0...1)
                StudioSlider("Saturation", value: $draft.strokeSaturationJitter, range: 0...1)
                StudioSlider("Éclaircir", value: $draft.strokeLightnessJitter, range: 0...1)
                StudioSlider("Assombrir", value: $draft.strokeDarknessJitter, range: 0...1)
                StudioSlider("Couleur secondaire", value: $draft.strokeSecondaryJitter, range: 0...1)
            }
            StudioCard {
                Text("Pression").font(.headline)
                StudioSlider("Teinte", value: $draft.pressureHue, range: 0...1)
                StudioSlider("Saturation", value: $draft.pressureSaturation, range: 0...1)
                StudioSlider("Luminosité", value: $draft.pressureBrightness, range: 0...1)
                StudioSlider("Couleur secondaire", value: $draft.pressureSecondary, range: 0...1)
            }
            StudioCard {
                Text("Inclinaison").font(.headline)
                StudioSlider("Teinte", value: $draft.tiltHue, range: 0...1)
                StudioSlider("Saturation", value: $draft.tiltSaturation, range: 0...1)
                StudioSlider("Luminosité", value: $draft.tiltBrightness, range: 0...1)
                StudioSlider("Couleur secondaire", value: $draft.tiltSecondary, range: 0...1)
                Text("La couleur secondaire se choisit dans le panneau Couleur. L'aperçu montre la forme du trait, pas ses couleurs.")
                    .font(.caption).foregroundStyle(.white.opacity(0.5))
            }
        }
    }

    private var taper: some View {
        StudioCard {
            StudioSlider("Longueur au début", value: $draft.taperStartLength, range: 0...10) { $0 == 0 ? "Aucune" : String(format: tr("%.1f ⌀"), $0) }
            StudioSlider("Longueur à la fin", value: $draft.taperEndLength, range: 0...10) { $0 == 0 ? "Aucune" : String(format: tr("%.1f ⌀"), $0) }
            StudioSlider("Taille", value: $draft.taperSize, range: 0...1)
            StudioSlider("Opacité", value: $draft.taperOpacity, range: 0...1)
            Text("La fin du trait s'affine au lever du stylet : le trait est alors repeint avec sa pointe.")
                .font(.caption).foregroundStyle(.white.opacity(0.5))
        }
    }

    private var shape: some View {
        Group {
            StudioCard {
                HStack {
                    if let texture = draft.shape { TexturePreview(texture: texture).frame(width: 90, height: 90) }
                    VStack(alignment: .leading, spacing: 8) {
                        Text(draft.shape?.name ?? "Ronde (dureté)").font(.headline)
                        Button("Importer une image…") { importing = (false, false); showImporter = true }
                        Button("Importer, inversée…") { importing = (false, true); showImporter = true }
                        if draft.shape != nil { Button("Retirer", role: .destructive) { draft.shape = nil } }
                    }
                }
                if draft.shape == nil {
                    StudioSlider("Dureté", value: $draft.hardness, range: 0...1)
                }
            }
            StudioCard {
                StudioSlider("Angle", value: $draft.shapeRotationDegrees, range: -180...180) { "\(Int($0))°" }
                Toggle("Suit la direction du trait", isOn: $draft.followStroke)
                StudioSlider("Dispersion", value: $draft.rotationJitter, range: 0...Double.pi) { "±\(Int($0 * 180 / .pi))°" }
                Toggle("Angle de départ aléatoire", isOn: $draft.randomizeRotation)
                Toggle("Retournement aléatoire", isOn: $draft.randomFlip)
            }
            StudioCard {
                StudioSlider("Nombre", value: Binding(get: { Double(draft.stampCount) }, set: { draft.stampCount = Int($0.rounded()) }),
                             range: 1...16) { "\(Int($0))" }
                StudioSlider("Variation du nombre", value: $draft.stampCountJitter, range: 0...1)
                StudioSlider("Rondeur", value: $draft.shapeRoundness, range: 0.05...1)
                StudioSlider("Variation de rondeur verticale", value: $draft.roundnessJitter, range: 0...1)
                StudioSlider("Variation de rondeur horizontale", value: $draft.roundnessJitterX, range: 0...1)
            }
        }
    }

    private var grain: some View {
        Group {
            StudioCard {
                HStack {
                    if let texture = draft.grain { TexturePreview(texture: texture).frame(width: 90, height: 90) }
                    VStack(alignment: .leading, spacing: 8) {
                        Text(draft.grainSource?.name ?? "Aucun grain").font(.headline)
                        Button("Importer une image…") { importing = (true, false); showImporter = true }
                        if draft.grainSource != nil {
                            Button("Retirer", role: .destructive) {
                                draft.grainSource = nil
                                draft.grain = nil
                            }
                        }
                    }
                }
                Picker("Comportement", selection: $draft.grainMoving) {
                    Text("Mobile").tag(true)
                    Text("Texturé").tag(false)
                }
                .pickerStyle(.segmented)
                if draft.grainMoving {
                    StudioSlider("Mouvement", value: $draft.grainMovement, range: 0...1) { v in
                        v <= 0 ? "Glisse" : v >= 1 ? "Rouleau" : "\(Int((v * 100).rounded())) %"
                    }
                }
            }
            StudioCard {
                StudioSlider("Échelle", value: $draft.grainScaleDegrees, range: 0.2...30) { String(format: tr("%.1f°"), $0) }
                StudioSlider("Rotation", value: $draft.grainRotationDegrees, range: -180...180) { "\(Int($0))°" }
                StudioSlider("Profondeur", value: $draft.grainDepth, range: 0...1)
                StudioSlider("Profondeur minimale", value: $draft.grainDepthMinimum, range: 0...1)
                StudioSlider("Variation de profondeur", value: $draft.grainDepthJitter, range: 0...1)
                Toggle("Décalage aléatoire", isOn: $draft.grainOffsetJitter)
                Picker("Mode de fusion", selection: $draft.grainBlendMode) {
                    ForEach(DualBlendMode.allCases, id: \.self) { Text($0.label).tag($0) }
                }
            }
            StudioCard {
                StudioSlider("Contraste", value: $draft.grainContrast, range: -1...1, signed: true)
                StudioSlider("Luminosité", value: $draft.grainBrightness, range: -1...1, signed: true)
                Toggle("Inverser", isOn: $draft.grainInverted)
            }
            .onChange(of: draft.grainContrast) { draft.refreshGrain() }
            .onChange(of: draft.grainBrightness) { draft.refreshGrain() }
            .onChange(of: draft.grainInverted) { draft.refreshGrain() }
        }
    }

    private var strokePath: some View {
        StudioCard {
            StudioSlider("Espacement", value: $draft.spacing, range: 0.02...4) { "\(Int($0 * 50)) %" }
            StudioSlider("Variation d'espacement", value: $draft.spacingJitter, range: 0...1)
            StudioSlider("Dispersion latérale", value: $draft.scatter, range: 0...2)
            StudioSlider("Variation linéaire", value: $draft.longitudinalJitter, range: 0...2)
        }
    }

    private var stabilization: some View {
        Group {
            StudioCard {
                Text("Lissage").font(.headline)
                StudioSlider("Quantité", value: $draft.streamLine, range: 0...1)
                Text("Le trait suit la main avec un léger retard, ce qui lisse les courbes ; il rattrape la main au lever du stylet.")
                    .font(.caption).foregroundStyle(.white.opacity(0.5))
            }
            StudioCard {
                Text("Stabilisation").font(.headline)
                StudioSlider("Quantité", value: $draft.stabilization, range: 0...1)
                Text("Moyenne des derniers points : gomme les tremblements, surtout quand on trace lentement.")
                    .font(.caption).foregroundStyle(.white.opacity(0.5))
            }
            StudioCard {
                Text("Filtrage du mouvement").font(.headline)
                StudioSlider("Quantité", value: $draft.motionFiltering, range: 0...1)
                Text("Ignore les petits écarts de la main autour du trait.")
                    .font(.caption).foregroundStyle(.white.opacity(0.5))
            }
            StudioCard {
                Text("Pression").font(.headline)
                StudioSlider("Lissage", value: $draft.pressureSmoothing, range: 0...1)
            }
        }
    }

    private var dynamics: some View {
        Group {
            StudioCard {
                StudioSlider("Vitesse → taille", value: $draft.speedSize, range: -1...1, signed: true)
                StudioSlider("Vitesse → opacité", value: $draft.speedOpacity, range: -1...1, signed: true)
                StudioSlider("Vitesse → espacement", value: $draft.speedSpacing, range: 0...1)
            }
            StudioCard {
                StudioSlider("Variation de taille", value: $draft.sizeJitter, range: 0...1)
                StudioSlider("Variation d'opacité", value: $draft.opacityJitter, range: 0...1)
            }
        }
    }

    private var pencil: some View {
        Group {
            StudioCard {
                Text("Courbe de pression").font(.headline)
                PressureCurveEditor(curve: $draft.pressureCurve)
                    .frame(height: 220)
                Button("Réinitialiser la courbe") { draft.pressureCurve = .linear }
                    .disabled(draft.pressureCurve.isLinear)
                Text("Glisse un point pour le déplacer ; touche la grille pour en ajouter un.")
                    .font(.caption).foregroundStyle(.white.opacity(0.5))
            }
            StudioCard {
                Text("Pression").font(.headline)
                StudioSlider("Taille", value: Binding(get: { draft.pressureAffectsSize ? draft.pressureSizeAmount : 0 },
                                                      set: { draft.pressureSizeAmount = $0; draft.pressureAffectsSize = $0 > 0 }),
                             range: 0...1)
                StudioSlider("Taille minimale", value: $draft.minimumSize, range: 0...1)
                StudioSlider("Opacité", value: Binding(get: { draft.pressureAffectsOpacity ? draft.pressureOpacityAmount : 0 },
                                                         set: { draft.pressureOpacityAmount = $0; draft.pressureAffectsOpacity = $0 > 0 }),
                             range: 0...1)
                StudioSlider("Flux", value: $draft.pressureFlowAmount, range: 0...1)
            }
            StudioCard {
                Text("Inclinaison").font(.headline)
                StudioSlider("Angle", value: $draft.tiltAngleDegrees, range: 0...89) { "\(Int($0))°" }
                StudioSlider("Opacité", value: $draft.tiltOpacity, range: 0...1)
                StudioSlider("Taille", value: $draft.tiltSize, range: 0...2)
                StudioSlider("Dégradé", value: $draft.tiltGradation, range: 0...1)
                StudioSlider("Bavure", value: $draft.tiltBleed, range: 0...1)
                StudioSlider("Rondeur", value: $draft.tiltRoundness, range: 0...1)
            }
            StudioCard {
                Text("Pression (forme)").font(.headline)
                StudioSlider("Bavure", value: $draft.pressureBleed, range: 0...1)
                StudioSlider("Rondeur", value: $draft.pressureRoundness, range: 0...1)
                Toggle("La forme suit l'azimut du Pencil", isOn: $draft.azimuthRotation)
                Text("Azimut : la forme tourne avec la direction vers laquelle penche le Pencil (au doigt, la rotation habituelle). Rondeur : la forme s'écrase à pression légère ou Pencil couché (formes importées seulement). Bavure : bord adouci et grain plus marqué.")
                    .font(.caption).foregroundStyle(.white.opacity(0.5))
            }
        }
    }

    private var properties: some View {
        StudioCard {
            StudioSlider("Taille maximale", value: $draft.maxSizeDegrees, range: 1...60) { String(format: tr("%.1f°"), $0) }
            StudioSlider("Taille minimale", value: $draft.minSizeDegrees, range: 0.05...10) { String(format: tr("%.2f°"), $0) }
            StudioSlider("Opacité maximale", value: $draft.maxOpacity, range: 0.05...1)
            StudioSlider("Opacité minimale", value: $draft.minOpacity, range: 0...1)
            Text("Bornes des curseurs de taille et d'opacité de la toile.")
                .font(.caption).foregroundStyle(.white.opacity(0.5))
        }
        .onChange(of: draft.maxSizeDegrees) { draft.radiusDegrees = min(draft.radiusDegrees, draft.maxSizeDegrees) }
        .onChange(of: draft.maxOpacity) { draft.opacity = min(draft.opacity, draft.maxOpacity) }
    }

    private var previewSection: some View {
        StudioCard {
            if let image = FlatBrushPainter.preview(draft, width: 300, height: 120, radiusPixels: 24) {
                Image(decorative: image, scale: 1).resizable().aspectRatio(contentMode: .fit)
            }
            Text("Aperçu à taille fixe ; le bloc à dessin montre la taille réelle.")
                .font(.caption).foregroundStyle(.white.opacity(0.5))
        }
    }

    private var about: some View {
        Group {
            StudioCard {
                TextField("Nom du pinceau", text: $draft.name).font(.title3)
                TextField("Auteur", text: $draft.author)
            }
            StudioCard {
                Button("Créer un point de réinitialisation") {
                    session.brushResetPoints[combined.name] = BrushResetPoint(settings: combined, date: Date())
                }
                if let point = session.brushResetPoints[combined.name] {
                    Button("Réinitialiser le pinceau") {
                        parkedPrimary = nil
                        draft = point.settings
                    }
                    Text("Dernier point de réinitialisation : \(point.date.formatted(date: .numeric, time: .shortened))")
                        .font(.caption).foregroundStyle(.white.opacity(0.6))
                }
            }
            StudioCard {
                Button(file == nil ? "Enregistrer dans Mes pinceaux" : "Enregistrer « \(combined.name) »",
                       systemImage: "square.and.arrow.down") { save() }
                Button("Enregistrer une copie…", systemImage: "plus.square.on.square") {
                    copyName = "\(combined.name) copie"
                    askingCopyName = true
                }
                Text(file == nil ? "Pinceau intégré : « Enregistrer » le copie dans Mes pinceaux."
                                 : "« Enregistrer » remplace ce pinceau dans Mes pinceaux (renommé si le nom a changé).")
                    .font(.caption).foregroundStyle(.white.opacity(0.6))
            }
        }
    }

    private func upcoming(_ text: String) -> some View {
        StudioCard {
            Label("Bientôt", systemImage: "clock").font(.headline)
            Text(tr(text)).font(.callout).foregroundStyle(.white.opacity(0.6))
        }
    }
}

/// Point de réinitialisation d'un pinceau (réglages et date).
struct BrushResetPoint {
    let settings: BrushSettings
    let date: Date
}

/// Carte sombre qui regroupe des réglages.
struct StudioCard<Content: View>: View {
    @ViewBuilder let content: Content

    var body: some View {
        VStack(alignment: .leading, spacing: 12) { content }
            .padding(16)
            .frame(maxWidth: .infinity, alignment: .leading)
            .background(RoundedRectangle(cornerRadius: 18).fill(Color(white: 0.17)))
            .foregroundStyle(.white.opacity(0.85))
    }
}

/// Curseur de l'Atelier : nom à gauche, valeur à droite, glissière dessous.
struct StudioSlider: View {
    let title: String
    @Binding var value: Double
    let range: ClosedRange<Double>
    let format: (Double) -> String

    init(_ title: String, value: Binding<Double>, range: ClosedRange<Double>, signed: Bool = false,
         format: ((Double) -> String)? = nil) {
        self.title = title
        _value = value
        self.range = range
        self.format = format ?? { v in
            let percent = Int((v * 100).rounded())
            if signed { return percent > 0 ? "+\(percent) %" : "\(percent) %" }
            return percent == 0 ? "Aucun" : percent == 100 ? "Max" : "\(percent) %"
        }
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 4) {
            HStack {
                Text(tr(title))
                Spacer()
                Text(format(value)).monospacedDigit().foregroundStyle(.white.opacity(0.6))
            }
            .font(.system(size: 16))
            Slider(value: $value, in: range)
        }
    }
}

/// Éditeur de courbe de pression : pression du Pencil en abscisse, effet en ordonnée.
/// On glisse le point le plus proche ; une touche loin de tout point en ajoute un ; les extrémités restent en x = 0 et x = 1.
struct PressureCurveEditor: View {
    @Binding var curve: PressureCurve
    @State private var dragged: Int?

    var body: some View {
        GeometryReader { geo in
            let size = geo.size
            let points = curve.points
            let position: (SIMD2<Double>) -> CGPoint = { p in
                CGPoint(x: CGFloat(p.x) * size.width, y: CGFloat(1 - p.y) * size.height)
            }
            ZStack {
                Path { path in
                    for i in 1..<4 {
                        let x = size.width * CGFloat(i) / 4, y = size.height * CGFloat(i) / 4
                        path.move(to: CGPoint(x: x, y: 0))
                        path.addLine(to: CGPoint(x: x, y: size.height))
                        path.move(to: CGPoint(x: 0, y: y))
                        path.addLine(to: CGPoint(x: size.width, y: y))
                    }
                }
                .stroke(Color.white.opacity(0.08))
                Path { path in
                    let steps = 64
                    for i in 0...steps {
                        let x = Double(i) / Double(steps)
                        let p = position([x, curve.value(x)])
                        if i == 0 { path.move(to: p) } else { path.addLine(to: p) }
                    }
                }
                .stroke(Color.white.opacity(0.8), lineWidth: 2)
                ForEach(points.indices, id: \.self) { i in
                    Circle().fill(Color.accentColor).frame(width: 14, height: 14).position(position(points[i]))
                }
            }
            .contentShape(Rectangle())
            .gesture(DragGesture(minimumDistance: 0).onChanged { value in
                let fx = Double(value.location.x / size.width)
                let fy = Double(1 - value.location.y / size.height)
                let p = SIMD2<Double>(min(1, max(0, fx)), min(1, max(0, fy)))
                var list = curve.points
                if dragged == nil {
                    let nearest = list.indices.min { simd_distance(list[$0], p) < simd_distance(list[$1], p) }!
                    if simd_distance(list[nearest], p) < 0.08 {
                        dragged = nearest
                    } else {
                        list.append(p)
                        curve = PressureCurve(points: list)
                        dragged = curve.points.firstIndex { simd_distance($0, p) < 1e-9 }
                        return
                    }
                }
                guard let index = dragged, index < list.count else { return }
                // Extrémités : seule la hauteur bouge. Points intérieurs : gardés entre leurs voisins.
                var moved = p
                if index == 0 { moved.x = 0 } else if index == list.count - 1 { moved.x = 1 } else {
                    moved.x = min(list[index + 1].x - 0.01, max(list[index - 1].x + 0.01, p.x))
                }
                list[index] = moved
                curve = PressureCurve(points: list)
            }.onEnded { _ in dragged = nil })
        }
        .background(RoundedRectangle(cornerRadius: 10).fill(Color.black.opacity(0.25)))
    }
}

// MARK: - Bloc à dessin

/// Bloc à dessin de l'Atelier : on y essaie le pinceau en cours de réglage (Pencil ou doigt, pression et inclinaison).
struct BrushPadView: UIViewRepresentable {
    let settings: BrushSettings
    let clearToken: Int

    func makeUIView(context: Context) -> BrushPadUIView { BrushPadUIView() }

    func updateUIView(_ view: BrushPadUIView, context: Context) {
        view.settings = settings
        if view.clearToken != clearToken {
            view.clearToken = clearToken
            view.clear()
        }
    }
}

final class BrushPadUIView: UIView {
    var settings = BrushSettings.defaultBrush {
        didSet { painter?.settings = settings }
    }
    var clearToken = 0
    private var painter: FlatBrushPainter?
    /// Le bloc est peint à demi-résolution puis agrandi : assez fin pour juger, assez léger pour suivre le Pencil.
    private let scale: CGFloat = 0.5
    /// Échelle : 4 pixels du bloc par degré de pinceau.
    private let pixelsPerRadian = 4 * 180 / Double.pi

    override init(frame: CGRect) {
        super.init(frame: frame)
        backgroundColor = UIColor(white: 0.12, alpha: 1)
        isMultipleTouchEnabled = false
        layer.contentsGravity = .resize
        layer.magnificationFilter = .linear
    }

    required init?(coder: NSCoder) { nil }

    override func layoutSubviews() {
        super.layoutSubviews()
        ensurePainter()
    }

    private func ensurePainter() {
        let w = max(1, Int(bounds.width * scale)), h = max(1, Int(bounds.height * scale))
        guard painter?.width != w || painter?.height != h else { return }
        painter = FlatBrushPainter(width: w, height: h, settings: settings, pixelsPerRadian: pixelsPerRadian)
        refresh()
    }

    func clear() {
        painter?.clear()
        refresh()
    }

    private func refresh() {
        layer.contents = painter?.image()
    }

    /// Même stabilisation que sur la toile ; l'unité est la demi-hauteur du bloc.
    private var stabilizer: StrokeStabilizer?
    private var lastTilt = 0.0
    private var lastTime: TimeInterval = 0

    private func add(_ touch: UITouch, first: Bool = false) {
        let p = touch.preciseLocation(in: self)
        let pressure = touch.type == .pencil && touch.maximumPossibleForce > 0 ? Double(touch.force / touch.maximumPossibleForce) : 1
        let tilt = touch.type == .pencil ? min(1, max(0, 1 - Double(touch.altitudeAngle) / (.pi / 2))) : 0
        let point = SIMD2<Double>(Double(p.x * scale), Double(p.y * scale))
        lastTilt = tilt
        lastTime = touch.timestamp
        // Stabilisation : une mesure peut rendre aucun, un ou plusieurs points lissés.
        var points: [StrokeStabilizer.Output] = [(point, pressure)]
        if stabilizer != nil {
            points = first ? [stabilizer!.begin(point, pressure: pressure, time: touch.timestamp)]
                : stabilizer!.add(point, pressure: pressure, time: touch.timestamp)
        }
        for stable in points {
            painter?.addPoint(stable.point, pressure: stable.pressure, tilt: tilt, time: touch.timestamp)
        }
    }

    override func touchesBegan(_ touches: Set<UITouch>, with event: UIEvent?) {
        ensurePainter()
        guard let touch = touches.first else { return }
        painter?.begin(seed: UInt64.random(in: 1...UInt64.max))
        painter?.pointsPerPixel = Double(1 / scale)
        stabilizer = settings.stabilizer.isActive ? StrokeStabilizer(settings: settings.stabilizer, pen: touch.type == .pencil) : nil
        add(touch, first: true)
        refresh()
    }

    override func touchesEnded(_ touches: Set<UITouch>, with event: UIEvent?) {
        if var pending = stabilizer {
            stabilizer = nil
            for point in pending.finish() {
                lastTime += 0.002
                painter?.addPoint(point.point, pressure: point.pressure, tilt: lastTilt, time: lastTime)
            }
        }
        // Dernier segment de la courbe et effilement de fin, comme sur la toile.
        painter?.finish()
        refresh()
    }

    override func touchesCancelled(_ touches: Set<UITouch>, with event: UIEvent?) {
        stabilizer = nil
    }

    override func touchesMoved(_ touches: Set<UITouch>, with event: UIEvent?) {
        guard let touch = touches.first else { return }
        for t in event?.coalescedTouches(for: touch) ?? [touch] { add(t) }
        refresh()
    }
}
