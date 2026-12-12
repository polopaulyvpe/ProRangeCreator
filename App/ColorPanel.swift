import PRCore
import SwiftUI

// Panneau Couleurs, pensé pour peindre de la lumière : la couleur et ses deux voisines en haut, un champ et sa barre de
// teintes, l'intensité et la température toujours visibles, puis un tiroir (récentes, accords, palettes, chiffres).

/// Contenu du tiroir, sous le champ de couleur. Le dernier ouvert est gardé.
enum ColorDrawer: String, CaseIterable {
    case recent, chords, palettes, numbers

    var label: String {
        switch self {
        case .recent: tr("Récentes")
        case .chords: tr("Accords")
        case .palettes: tr("Palettes")
        case .numbers: tr("Chiffres")
        }
    }
}

/// Accords de couleurs : décalages de teinte autour de la couleur courante.
enum ColorHarmony: String, CaseIterable {
    case complementary, splitComplementary, analogous, triadic, tetradic

    var label: String {
        switch self {
        case .complementary: tr("Opposée")
        case .splitComplementary: tr("Voisines de l'opposée")
        case .analogous: tr("Voisines")
        case .triadic: tr("Trois teintes")
        case .tetradic: tr("Quatre teintes")
        }
    }

    var offsets: [Double] {
        switch self {
        case .complementary: [0, 0.5]
        case .splitComplementary: [0, 0.4167, 0.5833]
        case .analogous: [0, -0.0833, 0.0833]
        case .triadic: [0, 0.3333, 0.6667]
        case .tetradic: [0, 0.25, 0.5, 0.75]
        }
    }
}

/// Palettes fournies (générées, aucun contenu repris) pour peindre ciels et paysages.
private let builtInPalettes: [(String, [SIMD3<Double>])] = [
    ("Ciel de jour", (0..<10).map { i in HSBColor(hue: 0.58, saturation: 0.15 + 0.07 * Double(i), brightness: 1 - 0.05 * Double(i)).rgb }),
    ("Coucher de soleil", (0..<10).map { i in HSBColor(hue: 0.0 + 0.012 * Double(i) - (i > 6 ? 0.25 : 0), saturation: 0.55 + 0.04 * Double(i), brightness: 1 - 0.06 * Double(i)).rgb }),
    ("Nuit", (0..<10).map { i in HSBColor(hue: 0.64 + 0.01 * Double(i), saturation: 0.55, brightness: 0.05 + 0.06 * Double(i)).rgb }),
    ("Terre et végétation", (0..<10).map { i in HSBColor(hue: 0.08 + 0.025 * Double(i), saturation: 0.45, brightness: 0.25 + 0.05 * Double(i)).rgb }),
    ("Gris", (0..<10).map { i in HSBColor(hue: 0, saturation: 0, brightness: Double(i) / 9).rgb }),
]

struct ColorPanel: View {
    @Bindable var session: CanvasSession
    @AppStorage("colorDrawer") private var drawer: ColorDrawer = .recent
    @State private var hsb: HSBColor
    @State private var hexText: String
    @State private var kelvin = 5500.0
    private let previous: SIMD3<Double>

    private static let hues: [Color] = (0...12).map { Color(hue: Double($0) / 12, saturation: 1, brightness: 1) }
    private static let kelvinRange = 1000.0...20000.0

    init(session: CanvasSession) {
        self.session = session
        _hsb = State(initialValue: HSBColor(rgb: session.color))
        _hexText = State(initialValue: HexColor.format(session.color))
        previous = session.recentColors.first ?? session.color
    }

    var body: some View {
        VStack(spacing: 16) {
            swatches
            HStack(spacing: 12) {
                SaturationBrightnessField(hsb: $hsb, onChange: apply)
                    .clipShape(RoundedRectangle(cornerRadius: 14))
                HueBar(hue: $hsb.hue, colors: Self.hues, onChange: apply)
                    .frame(width: 36)
            }
            .frame(height: 230)
            light
            drawerPicker
            drawerContent
                .frame(height: 170, alignment: .top)
        }
        .padding(18)
        .frame(width: 400)
        .background(DockStyle.background)
        .environment(\.colorScheme, .dark)
        .presentationCompactAdaptation(.popover)
        .onChange(of: session.color) { _, c in hexText = HexColor.format(c) }
    }

    // MARK: - Couleur courante, précédente et secondaire

    private var swatches: some View {
        HStack(spacing: 10) {
            HStack(spacing: 0) {
                Rectangle().fill(swatch(session.color))
                    .overlay(alignment: .leading) {
                        Text(hexText)
                            .font(.system(size: 14, weight: .medium).monospaced())
                            .foregroundStyle(isLight(session.color) ? Color.black : Color.white)
                            .padding(.leading, 14)
                    }
                Button { set(previous) } label: { Rectangle().fill(swatch(previous)).frame(width: 76) }
                    .buttonStyle(.plain)
                    .accessibilityLabel(Text(tr("Couleur précédente")))
            }
            .frame(height: 50)
            .clipShape(RoundedRectangle(cornerRadius: 14))
            .overlay(RoundedRectangle(cornerRadius: 14).strokeBorder(.white.opacity(0.25)))
            // Couleur secondaire (variations de couleur des pinceaux) : toucher l'échange avec la couleur principale.
            Button {
                let primary = session.color
                set(session.secondaryColor)
                session.secondaryColor = primary
            } label: {
                RoundedRectangle(cornerRadius: 14)
                    .fill(swatch(session.secondaryColor))
                    .overlay(RoundedRectangle(cornerRadius: 14).strokeBorder(.white.opacity(0.25)))
                    .overlay {
                        Image(systemName: "arrow.left.arrow.right")
                            .font(.system(size: 14, weight: .bold))
                            .foregroundStyle(isLight(session.secondaryColor) ? Color.black : Color.white)
                    }
                    .frame(width: 50, height: 50)
            }
            .buttonStyle(.plain)
            .accessibilityLabel(Text(tr("Échanger avec la couleur secondaire")))
            .contextMenu {
                Button("Couleur actuelle en secondaire", systemImage: "square.on.square") { session.secondaryColor = session.color }
            }
        }
    }

    // MARK: - Lumière

    /// Intensité HDR (la couleur peinte vaut couleur × 2^EV : lampes, soleil, reflets) et couleur par température.
    private var light: some View {
        let intensity = Binding<Double>(get: { session.colorEV / 16 },
                                        set: { session.colorEV = ($0 * 16 * 4).rounded() / 4 })
        let span = Self.kelvinRange.upperBound - Self.kelvinRange.lowerBound
        let temperature = Binding<Double>(get: { (kelvin - Self.kelvinRange.lowerBound) / span },
                                          set: { kelvin = ((Self.kelvinRange.lowerBound + $0 * span) / 100).rounded() * 100 })
        let kelvinColors = [1000.0, 2500, 4000, 6500, 10000, 15000, 20000].map { swatch(Self.blackBody($0)) }
        return VStack(spacing: 10) {
            lightRow("sun.max", tr("Intensité HDR"), String(format: tr("+%.2f EV"), session.colorEV)) {
                GradientSlider(value: intensity, colors: [Color(white: 0.25), swatch(session.color), .white], onChange: {})
            }
            lightRow("thermometer.medium", tr("Température"), "\(Int(kelvin)) K") {
                GradientSlider(value: temperature, colors: kelvinColors, onChange: { set(Self.blackBody(kelvin)) })
            }
        }
    }

    private func lightRow<Control: View>(_ symbol: String, _ label: String, _ value: String,
                                        @ViewBuilder slider: () -> Control) -> some View {
        HStack(spacing: 10) {
            Image(systemName: symbol).font(.system(size: 17)).frame(width: 24)
            slider()
            Text(value).font(.system(size: 14)).monospacedDigit().frame(width: 82, alignment: .trailing)
        }
        .foregroundStyle(.white.opacity(0.85))
        .accessibilityElement(children: .combine)
        .accessibilityLabel(Text(label))
    }

    /// Couleur d'un corps noir à la température choisie (sa composante la plus forte à 1), en sRGB encodé.
    private static func blackBody(_ kelvin: Double) -> SIMD3<Double> {
        let c = ColorTemperature.linearRGB(kelvin: kelvin)
        let encoded = ColorTransfer.toEncoded(c / max(c.max(), 1e-6))
        return SIMD3<Double>(Double(encoded.x), Double(encoded.y), Double(encoded.z))
    }

    // MARK: - Tiroir

    private var drawerPicker: some View {
        HStack(spacing: 4) {
            ForEach(ColorDrawer.allCases, id: \.self) { item in
                let chosen = drawer == item
                Button { drawer = item } label: {
                    Text(item.label)
                        .font(.system(size: 14, weight: .medium))
                        .foregroundStyle(chosen ? DockStyle.background : Color.white.opacity(0.85))
                        .frame(maxWidth: .infinity)
                        .frame(height: 36)
                        .background(RoundedRectangle(cornerRadius: 11).fill(chosen ? Color.white : Color.white.opacity(0.08)))
                        .contentShape(Rectangle())
                }
                .buttonStyle(.plain)
                .accessibilityAddTraits(chosen ? .isSelected : [])
            }
        }
    }

    @ViewBuilder private var drawerContent: some View {
        switch drawer {
        case .recent: recent
        case .chords: chords
        case .palettes: palettes
        case .numbers: numbers
        }
    }

    private var recent: some View {
        VStack(alignment: .trailing, spacing: 12) {
            if session.recentColors.isEmpty {
                Text("Les couleurs que tu peins apparaissent ici.")
                    .font(.callout).foregroundStyle(.white.opacity(0.6))
                    .frame(maxWidth: .infinity, minHeight: 80)
            } else {
                dots(Array(session.recentColors.prefix(20)))
                Button("Effacer") { session.recentColors.removeAll() }.font(.callout)
            }
        }
    }

    /// Les cinq accords d'un coup d'œil : une ligne chacun.
    private var chords: some View {
        ScrollView {
            VStack(spacing: 8) {
                ForEach(ColorHarmony.allCases, id: \.self) { chord in
                    HStack(spacing: 8) {
                        Text(chord.label).font(.system(size: 14)).foregroundStyle(.white.opacity(0.8))
                            .lineLimit(1).minimumScaleFactor(0.8)
                            .frame(width: 136, alignment: .leading)
                        HStack(spacing: 0) {
                            ForEach(chord.offsets, id: \.self) { offset in
                                let c = shifted(offset)
                                Button { set(c) } label: { Rectangle().fill(swatch(c)) }.buttonStyle(.plain)
                            }
                        }
                        .frame(height: 34)
                        .clipShape(RoundedRectangle(cornerRadius: 10))
                    }
                }
            }
        }
    }

    private func shifted(_ offset: Double) -> SIMD3<Double> {
        let h = hsb.hue + offset
        return HSBColor(hue: h - floor(h), saturation: hsb.saturation, brightness: hsb.brightness).rgb
    }

    private var palettes: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 10) {
                ForEach(builtInPalettes, id: \.0) { name, colors in
                    Text(tr(name)).font(.system(size: 14)).foregroundStyle(.white.opacity(0.7))
                    dots(colors)
                }
            }
        }
    }

    private var numbers: some View {
        ScrollView {
            VStack(spacing: 8) {
                HStack {
                    Text("Code").frame(width: 92, alignment: .leading).foregroundStyle(.white.opacity(0.75))
                    TextField("#RRGGBB", text: $hexText)
                        .textFieldStyle(.roundedBorder)
                        .font(.body.monospaced())
                        .autocorrectionDisabled()
                        .textInputAutocapitalization(.characters)
                        .onSubmit {
                            if let c = HexColor.parse(hexText) { set(c) } else { hexText = HexColor.format(session.color) }
                        }
                }
                valueSlider("Rouge", value: channel(0), scale: 255, unit: "")
                valueSlider("Vert", value: channel(1), scale: 255, unit: "")
                valueSlider("Bleu", value: channel(2), scale: 255, unit: "")
                valueSlider("Teinte", value: hueValue, scale: 360, unit: "°")
                valueSlider("Saturation", value: saturationValue, scale: 100, unit: " %")
                valueSlider("Luminosité", value: brightnessValue, scale: 100, unit: " %")
            }
            .font(.system(size: 14))
        }
    }

    private func dots(_ colors: [SIMD3<Double>]) -> some View {
        let columns = Array(repeating: GridItem(.flexible(), spacing: 4), count: 10)
        return LazyVGrid(columns: columns, spacing: 8) {
            ForEach(Array(colors.enumerated()), id: \.offset) { _, c in
                Button { set(c) } label: {
                    Circle().fill(swatch(c))
                        .overlay(Circle().strokeBorder(.white.opacity(0.25)))
                        .frame(width: 32, height: 32)
                        .contentShape(Rectangle())
                }
                .buttonStyle(.plain)
            }
        }
    }

    private func valueSlider(_ title: String, value: Binding<Double>, scale: Double, unit: String) -> some View {
        HStack {
            Text(tr(title)).frame(width: 92, alignment: .leading).foregroundStyle(.white.opacity(0.75))
            Slider(value: value, in: 0...1)
            Text("\(Int((value.wrappedValue * scale).rounded()))\(unit)").monospacedDigit().frame(width: 52, alignment: .trailing)
        }
    }

    private func channel(_ index: Int) -> Binding<Double> {
        Binding(get: { session.color[index] }, set: { v in
            var c = session.color
            c[index] = v
            set(c)
        })
    }

    // Teinte, saturation et luminosité : la couleur suit chaque réglage.
    private var hueValue: Binding<Double> { Binding(get: { hsb.hue }, set: { hsb.hue = $0; apply() }) }
    private var saturationValue: Binding<Double> { Binding(get: { hsb.saturation }, set: { hsb.saturation = $0; apply() }) }
    private var brightnessValue: Binding<Double> { Binding(get: { hsb.brightness }, set: { hsb.brightness = $0; apply() }) }

    // MARK: - Application

    private func apply() { session.color = hsb.rgb }

    private func set(_ c: SIMD3<Double>) {
        session.color = c
        hsb = HSBColor(rgb: c)
    }

    private func isLight(_ c: SIMD3<Double>) -> Bool { 0.3 * c.x + 0.59 * c.y + 0.11 * c.z > 0.55 }

    private func swatch(_ c: SIMD3<Double>) -> Color { Color(.sRGB, red: c.x, green: c.y, blue: c.z) }
}

/// Carré saturation (x) × luminosité (y), avec sa poignée.
struct SaturationBrightnessField: View {
    @Binding var hsb: HSBColor
    let onChange: () -> Void

    var body: some View {
        GeometryReader { geo in
            ZStack(alignment: .topLeading) {
                Rectangle().fill(Color(hue: hsb.hue, saturation: 1, brightness: 1))
                LinearGradient(colors: [.white, .white.opacity(0)], startPoint: .leading, endPoint: .trailing)
                LinearGradient(colors: [.black.opacity(0), .black], startPoint: .top, endPoint: .bottom)
                Circle()
                    .stroke(.white, lineWidth: 3)
                    .shadow(radius: 2)
                    .frame(width: 26, height: 26)
                    .offset(x: hsb.saturation * geo.size.width - 13, y: (1 - hsb.brightness) * geo.size.height - 13)
            }
            .contentShape(Rectangle())
            .gesture(DragGesture(minimumDistance: 0).onChanged { g in
                hsb.saturation = min(1, max(0, Double(g.location.x / geo.size.width)))
                hsb.brightness = min(1, max(0, 1 - Double(g.location.y / geo.size.height)))
                onChange()
            })
        }
    }
}

/// Barre verticale des teintes, à côté du champ.
struct HueBar: View {
    @Binding var hue: Double
    let colors: [Color]
    let onChange: () -> Void

    var body: some View {
        GeometryReader { geo in
            ZStack(alignment: .top) {
                RoundedRectangle(cornerRadius: 14)
                    .fill(LinearGradient(colors: colors, startPoint: .top, endPoint: .bottom))
                RoundedRectangle(cornerRadius: 6)
                    .strokeBorder(.white, lineWidth: 3)
                    .shadow(radius: 2)
                    .frame(height: 16)
                    .offset(y: hue * (geo.size.height - 16))
            }
            .contentShape(Rectangle())
            .gesture(DragGesture(minimumDistance: 0).onChanged { g in
                hue = min(1, max(0, Double((g.location.y - 8) / (geo.size.height - 16))))
                onChange()
            })
        }
    }
}

/// Glissière horizontale sur un dégradé, avec un repère droit.
struct GradientSlider: View {
    @Binding var value: Double
    let colors: [Color]
    let onChange: () -> Void

    var body: some View {
        GeometryReader { geo in
            ZStack(alignment: .leading) {
                RoundedRectangle(cornerRadius: 7)
                    .fill(LinearGradient(colors: colors, startPoint: .leading, endPoint: .trailing))
                    .frame(height: 22)
                RoundedRectangle(cornerRadius: 5)
                    .strokeBorder(.white, lineWidth: 3)
                    .shadow(radius: 2)
                    .frame(width: 14, height: 30)
                    .offset(x: value * (geo.size.width - 14))
            }
            .frame(maxHeight: .infinity)
            .contentShape(Rectangle())
            .gesture(DragGesture(minimumDistance: 0).onChanged { g in
                value = min(1, max(0, Double((g.location.x - 7) / (geo.size.width - 14))))
                onChange()
            })
        }
        .frame(height: 34)
    }
}
