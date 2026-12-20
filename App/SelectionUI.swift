import PRCore
import PREngine
import PRStorage
import simd
import SwiftUI

enum SelectionKind: String, CaseIterable {
    case automatic, freehand, rectangle, ellipse

    var label: String {
        switch self {
        case .automatic: tr("Auto")
        case .freehand: tr("Lasso")
        case .rectangle: tr("Rectangle")
        case .ellipse: tr("Ellipse")
        }
    }

    var symbol: String {
        switch self {
        case .automatic: "wand.and.stars"
        case .freehand: "lasso"
        case .rectangle: "rectangle.dashed"
        case .ellipse: "circle.dashed"
        }
    }
}

/// Sélection mise de côté (« Gardées »), le temps de la session.
struct SavedSelection: Identifiable {
    let id = UUID()
    let name: String
    let layer: TiledLayer
}

/// L'historique peut restaurer la pile et la sélection.
final class SessionHistoryTarget: HistoryTarget {
    let stack: LayerStack
    let selection: SelectionMask?

    init(stack: LayerStack, selection: SelectionMask?) {
        self.stack = stack
        self.selection = selection
    }

    func tiledLayer(id: UUID) -> TiledLayer? {
        if let selection, selection.layer.id == id { return selection.layer }
        return stack.tiledLayer(id: id)
    }

    func restoreStructure(_ snapshot: [StackItem]) {
        stack.restoreStructure(snapshot)
    }
}

/// Point d'écran (points, origine en haut à gauche) d'une direction, dans une vue de taille `size`.
func screenPoint(of d: Vec3, _ parameters: ProjectionParameters, _ size: CGSize) -> CGPoint? {
    parameters.ndc(of: d).map { CGPoint(x: ($0.x + 1) / 2 * size.width, y: (1 - $0.y) / 2 * size.height) }
}

extension CanvasSession {
    private func makeSelectionIfNeeded() -> SelectionMask {
        if let selection { return selection }
        let mask = SelectionMask(width: stack.width, height: stack.height)
        selection = mask
        return mask
    }

    /// Modifie la sélection et l'enregistre dans l'historique.
    private func recordSelection(_ name: String, _ body: (SelectionMask) -> Void) {
        strokeCancelled()
        let mask = makeSelectionIfNeeded()
        mask.layer.beginOperation()
        body(mask)
        let deltas = mask.layer.endOperation()
        if !deltas.isEmpty {
            history.record(HistoryEntry(name: name, layerID: mask.layer.id, deltas: deltas))
            refreshHistory()
        }
        selectionUpdated()
    }

    /// Après tout changement de la sélection : affichage, chemin de peinture.
    func selectionUpdated() {
        guard let selection else { return }
        selection.invalidateCache()
        let visible = !selection.isEmpty
        if visible != hasSelection || (visible && canvas?.selection !== selection) {
            // Présence de la sélection changée : chemin de peinture et caches à revoir.
            canvas?.selection = visible ? selection : nil
        } else if visible {
            canvas?.selectionChanged()
        }
        hasSelection = visible
    }

    private var currentParameters: ProjectionParameters { view.parameters(aspect: lastAspect) }

    /// Distance à l'écran (points) entre deux directions ; infinie si l'une n'est pas visible.
    private func screenDistance(_ a: Vec3, _ b: Vec3) -> Double {
        let p = currentParameters
        guard let pa = screenPoint(of: a, p, viewSize), let pb = screenPoint(of: b, p, viewSize) else { return .infinity }
        return hypot(pa.x - pb.x, pa.y - pb.y)
    }

    // MARK: - Gestes

    func selectionBegan(ndc: SIMD2<Double>) {
        selectionTouchActive = true
        let d = view.direction(atNDC: ndc, aspect: lastAspect)
        switch selectionKind {
        case .automatic:
            guard let d else { return }
            automaticStart = (ndc, d, selectionThreshold)
        case .freehand:
            guard let d else { return }
            lassoTouchStart = lassoPoints.count
            // Toucher le point de départ (gris) ferme le tracé.
            if lassoPoints.count >= 3, let first = lassoPoints.first, screenDistance(first, d) < 22 {
                lassoClosing = true
                return
            }
            lassoClosing = false
            lassoRedo = []
            lassoTouches.append(lassoPoints.count)
            // Depuis le point précédent (toucher d'avant, peut-être dans une autre vue) : un côté droit à l'écran.
            if let last = lassoPoints.last { lassoPoints += lassoSegment(from: last, to: d) }
            lassoPoints.append(d)
        case .rectangle, .ellipse:
            selectionDrag = [ndc]
        }
    }

    func selectionMoved(ndc: SIMD2<Double>) {
        switch selectionKind {
        case .automatic:
            guard let start = automaticStart else { return }
            // Glisser vers la droite ou la gauche règle le seuil, appliqué au lever.
            let dx = (ndc.x - start.ndc.x) * viewSize.width / 2
            selectionThreshold = min(1, max(0.005, start.threshold + dx / 700))
            showToast("Seuil de sélection : \(Int((selectionThreshold * 100).rounded())) %")
        case .freehand:
            guard !lassoClosing, let d = view.direction(atNDC: ndc, aspect: lastAspect) else { return }
            if let last = lassoPoints.last, screenDistance(last, d) < 3 { return }
            lassoPoints.append(d)
        case .rectangle, .ellipse:
            guard !selectionDrag.isEmpty else { return }
            selectionDrag = [selectionDrag[0], ndc]
        }
    }

    func selectionEnded() {
        selectionTouchActive = false
        switch selectionKind {
        case .automatic:
            guard let start = automaticStart, let target = readTarget else { return }
            automaticStart = nil
            let mask = target.floodMask(from: start.direction, threshold: Float(selectionThreshold))
            let mode = selectionCombine
            recordSelection("Sélection automatique") { $0.apply(mask, mode: mode) }
            afterSelectionShape()
        case .freehand:
            // Lever le crayon près du point de départ ferme aussi le tracé ; sinon il reste ouvert (toucher ajoute un sommet).
            if lassoClosing || (lassoPoints.count >= 3 && screenDistance(lassoPoints[0], lassoPoints[lassoPoints.count - 1]) < 22) {
                closeLasso()
            }
            lassoClosing = false
        case .rectangle, .ellipse:
            defer { selectionDrag = [] }
            guard selectionDrag.count == 2 else { return }
            let (first, last) = (selectionDrag[0], selectionDrag[1])
            guard simd_distance(first, last) > 0.005 else { return }
            let shape: SelectionShape = selectionKind == .rectangle ? .rectangle(first, last) : .ellipse(first, last)
            let projection = currentParameters
            let mode = selectionCombine
            recordSelection("Sélection") { $0.apply(shape, in: projection, mode: mode) }
            afterSelectionShape()
        }
    }

    /// Second doigt posé : le geste de sélection commencé est oublié.
    func selectionCancelled() {
        selectionTouchActive = false
        if lassoTouchStart <= lassoPoints.count { lassoPoints.removeLast(lassoPoints.count - lassoTouchStart) }
        while let last = lassoTouches.last, last >= lassoPoints.count { lassoTouches.removeLast() }
        lassoClosing = false
        selectionDrag = []
        automaticStart = nil
    }

    /// Ferme le tracé à main levée et l'ajoute à la sélection (ou l'en retire). Il est rempli sur la sphère, pas dans la vue
    /// où on le ferme : il peut faire le tour complet (voir `SphericalLasso`).
    func closeLasso() {
        var points = lassoPoints
        if let first = points.first, let last = points.last { points += lassoSegment(from: last, to: first) }
        discardLasso()
        guard let lasso = SphericalLasso(points) else { return }
        let mode = selectionCombine
        recordSelection("Sélection") { $0.apply(lasso, mode: mode) }
        afterSelectionShape()
    }

    /// Oublie le tracé en cours et ses morceaux annulés.
    func discardLasso() {
        lassoPoints = []
        lassoTouches = []
        lassoRedo = []
        lassoTouchStart = 0
        lassoClosing = false
    }

    /// Annuler pendant un tracé au lasso pas encore fermé : retire son dernier morceau (un toucher), au lieu du dernier
    /// trait de pinceau. Un tracé fermé est une sélection, que l'historique annule comme le reste.
    func undoLassoPiece() -> Bool {
        guard tool == .select, !lassoPoints.isEmpty else { return false }
        let start = min(lassoTouches.popLast() ?? 0, lassoPoints.count)
        lassoRedo.append(Array(lassoPoints[start...]))
        lassoPoints.removeSubrange(start...)
        lassoClosing = false
        showToast(lassoPoints.isEmpty ? "Annuler : lasso" : "Annuler : morceau du lasso")
        return true
    }

    /// Rétablir un morceau du lasso annulé (tant qu'on n'a rien tracé depuis).
    func redoLassoPiece() -> Bool {
        guard tool == .select, selectionKind == .freehand, let piece = lassoRedo.popLast() else { return false }
        lassoTouches.append(lassoPoints.count)
        lassoPoints += piece
        showToast("Rétablir : morceau du lasso")
        return true
    }

    /// Points entre deux points du tracé, ni l'un ni l'autre compris : droits à l'écran si les deux sont visibles (on
    /// sélectionne ce qu'on voit), sinon le long du grand cercle (plus court chemin sur la sphère).
    private func lassoSegment(from a: Vec3, to b: Vec3) -> [Vec3] {
        let p = currentParameters
        if let pa = p.ndc(of: a), let pb = p.ndc(of: b), p.morph < 0.5 || abs(pb.x - pa.x) < 1 {
            let dx: Double = (pb.x - pa.x) * Double(viewSize.width) / 2
            let dy: Double = (pb.y - pa.y) * Double(viewSize.height) / 2
            let n = Int((dx * dx + dy * dy).squareRoot() / 3)
            guard n > 1 else { return [] }
            return (1..<n).compactMap { k in
                let t = Double(k) / Double(n)
                return view.direction(atNDC: pa + (pb - pa) * t, aspect: lastAspect)
            }
        }
        let n = Int(Sphere.angle(a, b) / (0.5 * .pi / 180))
        guard n > 1 else { return [] }
        return (1..<n).map { Sphere.slerp(a, b, Double($0) / Double(n)) }
    }

    private func afterSelectionShape() {
        if selectionColorFill { fillSelectionWithColor() }
    }

    // MARK: - Actions de la barre

    func invertSelection() { recordSelection("Inverser la sélection") { $0.invert() } }
    func selectAll() { recordSelection("Tout sélectionner") { $0.selectAll() } }

    /// Effacer : la sélection disparaît (le tracé en cours aussi).
    func clearSelection() {
        discardLasso()
        guard hasSelection else { return }
        recordSelection("Désélectionner") { $0.clear() }
    }

    func featherSelection(degrees: Double) {
        guard hasSelection, degrees > 0 else { return }
        recordSelection("Adoucir le bord") { $0.feather(radius: degrees * .pi / 180) }
    }

    /// Peindre : la sélection est peinte de la couleur courante sur le calque actif.
    func fillSelectionWithColor() {
        guard hasSelection, let selection, let target = editTarget else { return }
        strokeCancelled()
        let dab = SphericalDab(center: [0, 0, -1], radius: 1, hardness: 1, color: SIMD4<Float>(linearColor, 1))
        let space = blendSpace
        target.beginOperation()
        var touched = Set<TileCoord>()
        for coord in selection.layer.storedTiles {
            guard let values = selection.tileValues(coord) else { continue }
            var pixels = target.tileFloatPixels(coord)
            for i in pixels.indices where values[i] > 0 {
                SphericalRasterizer.apply(dab, coverage: values[i], to: &pixels[i], space: space)
            }
            target.replaceTile(coord, withPixels: pixels)
            touched.insert(coord)
        }
        let deltas = target.endOperation()
        guard !deltas.isEmpty else { return }
        history.record(HistoryEntry(name: "Peindre la sélection", layerID: target.id, deltas: deltas))
        canvas?.invalidate(touched, layerID: target.id)
        refreshHistory()
        rememberColor()
    }

    /// Sélectionner (options du calque) : la sélection devient le contenu du calque, et l'outil Sélection s'ouvre.
    func selectLayerContent() {
        guard let source = readTarget else { return }
        applyTransform()
        recordSelection("Sélectionner le calque") { $0.selectContent(of: source) }
        guard hasSelection else {
            showToast("Calque vide : rien à sélectionner")
            return
        }
        tool = .select
        showLayers = false
    }

    /// Dupliquer : le contenu sélectionné part sur un nouveau calque, au-dessus, prêt à être transformé.
    func copyPasteSelection() {
        guard hasSelection, let selection, let source = readTarget, stack.canAddLayer else { return }
        strokeCancelled()
        let copy = source.masked(by: selection)
        let before = stack.items
        guard let item = stack.addLayer(above: activeID, name: "Copie de la sélection"), let layer = item.layer else { return }
        layer.beginOperation()
        for coord in copy.storedTiles { layer.replaceTile(coord, withPixels: copy.tileFloatPixels(coord)) }
        let deltas = layer.endOperation()
        selection.layer.beginOperation()
        selection.clear()
        let selectionDeltas = selection.layer.endOperation()
        history.record(HistoryEntry(name: "Dupliquer la sélection", layerID: layer.id, deltas: deltas, structure: (before, stack.items),
                                    otherLayers: selectionDeltas.isEmpty ? [] : [(selection.layer.id, selectionDeltas)]))
        refreshHistory()
        selectionUpdated()
        selectLayer(item.id)
        showToast("Nouveau calque à partir de la sélection")
        startTransform()
    }

    /// Met la sélection de côté (« Gardées »).
    func saveSelection() {
        guard hasSelection, let selection else { return }
        savedSelections.append(SavedSelection(name: "Sélection \(savedSelections.count + 1)", layer: selection.layer.duplicate()))
    }

    /// Recharge une sélection mise de côté à la place de l'actuelle.
    func loadSelection(_ saved: SavedSelection) {
        recordSelection("Charger la sélection") { mask in
            mask.clear()
            for coord in saved.layer.storedTiles { mask.layer.replaceTile(coord, withPixels: saved.layer.tileFloatPixels(coord)) }
        }
    }
}

// MARK: - Affichage du tracé

/// Tracé en cours par-dessus la toile : pointillés noirs, point de départ gris (le toucher ferme le tracé).
/// Les points du tracé à main levée sont sur la sphère : il suit la vue si on navigue pendant qu'on le trace.
struct SelectionDragOverlay: View {
    let session: CanvasSession

    var body: some View {
        if session.tool == .select, !session.lassoPoints.isEmpty || session.selectionDrag.count == 2 {
            GeometryReader { geo in
                let _ = session.viewRevision
                let parameters = session.view.parameters(aspect: Double(geo.size.width / max(geo.size.height, 1)))
                let lasso = session.lassoPoints.map { screenPoint(of: $0, parameters, geo.size) }
                let drag = session.selectionDrag.map { CGPoint(x: ($0.x + 1) / 2 * geo.size.width, y: (1 - $0.y) / 2 * geo.size.height) }
                let path = Path { path in
                    if session.selectionKind == .freehand {
                        // Coupé là où le tracé sort de la vue (derrière la caméra, ou de l'autre côté de la couture).
                        let jump = max(geo.size.width, geo.size.height) / 2
                        var previous: CGPoint?
                        for point in lasso {
                            if let point, let before = previous, hypot(point.x - before.x, point.y - before.y) < jump {
                                path.addLine(to: point)
                            } else if let point {
                                path.move(to: point)
                            }
                            previous = point
                        }
                    } else if drag.count == 2 {
                        let rect = CGRect(x: min(drag[0].x, drag[1].x), y: min(drag[0].y, drag[1].y),
                                          width: abs(drag[1].x - drag[0].x), height: abs(drag[1].y - drag[0].y))
                        if session.selectionKind == .ellipse { path.addEllipse(in: rect) } else { path.addRect(rect) }
                    }
                }
                ZStack {
                    path.stroke(.white.opacity(0.7), lineWidth: 2.5)
                    path.stroke(.black, style: StrokeStyle(lineWidth: 1.2, dash: [5, 4]))
                    if session.selectionKind == .freehand, let first = lasso.first, let start = first {
                        Circle().fill(Color.white)
                            .frame(width: 18, height: 18)
                            .shadow(color: .black.opacity(0.25), radius: 1.5)
                            .position(start)
                    }
                }
            }
        }
    }
}

// MARK: - Barre de l'outil Sélection

/// Une seule rangée en bas : la forme du tracé, ajouter ou enlever, puis les actions. Ce qui est actif est blanc.
struct SelectionToolbar: View {
    @Bindable var session: CanvasSession

    var body: some View {
        HStack(spacing: 2) {
            ForEach(SelectionKind.allCases, id: \.self) { kind in
                BarAction(kind.label, symbol: kind.symbol, highlighted: session.selectionKind == kind) {
                    if session.selectionKind == .freehand, kind != .freehand { session.discardLasso() }
                    session.selectionKind = kind
                }
            }
            BarSeparator()
            BarAction("Ajouter", symbol: "plus", highlighted: session.selectionCombine == .add) {
                session.selectionCombine = .add
            }
            BarAction("Enlever", symbol: "minus", highlighted: session.selectionCombine == .subtract) {
                session.selectionCombine = .subtract
            }
            BarSeparator()
            BarAction("Inverser", symbol: "arrow.left.arrow.right", enabled: session.hasSelection) { session.invertSelection() }
            BarAction("Adoucir", symbol: "camera.filters", enabled: session.hasSelection) { session.showFeather = true }
                .popover(isPresented: $session.showFeather) { FeatherPanel(session: session) }
            BarAction("Dupliquer", symbol: "plus.square.on.square", enabled: session.hasSelection) { session.copyPasteSelection() }
            BarAction("Peindre", symbol: "paintbrush", highlighted: session.selectionColorFill) {
                session.selectionColorFill.toggle()
                if session.selectionColorFill { session.fillSelectionWithColor() }
            }
            BarAction("Gardées", symbol: "bookmark") { session.showSavedSelections = true }
                .popover(isPresented: $session.showSavedSelections) { SavedSelectionsPanel(session: session) }
            BarAction("Vider", symbol: "xmark", enabled: session.hasSelection || !session.lassoPoints.isEmpty) {
                session.clearSelection()
            }
        }
        .dockBackground()
        .environment(\.colorScheme, .dark)
    }
}

/// Trait fin entre deux groupes d'une barre du bas.
struct BarSeparator: View {
    var body: some View {
        Rectangle().fill(Color.white.opacity(0.25)).frame(width: 1, height: 30).padding(.horizontal, 4)
    }
}

/// Case d'une barre du bas : icône au-dessus de son nom.
struct BarCell: View {
    let title: String
    let symbol: String
    var highlighted = false

    var body: some View {
        VStack(spacing: 4) {
            Image(systemName: symbol).font(.system(size: 19)).frame(height: 24)
            Text(title).font(.system(size: 12)).lineLimit(1).minimumScaleFactor(0.65)
        }
        .foregroundStyle(highlighted ? DockStyle.background : Color.white)
        .padding(.horizontal, 2)
        .frame(minWidth: 44, maxWidth: 76)
        .frame(height: 54)
        .background(RoundedRectangle(cornerRadius: 13).fill(highlighted ? Color.white : Color.clear))
        .contentShape(Rectangle())
    }
}

/// Action d'une barre du bas ; grisée quand elle est indisponible.
struct BarAction: View {
    let title: String
    let symbol: String
    var highlighted = false
    var enabled = true
    let action: () -> Void

    init(_ title: String, symbol: String, highlighted: Bool = false, enabled: Bool = true, action: @escaping () -> Void) {
        self.title = title
        self.symbol = symbol
        self.highlighted = highlighted
        self.enabled = enabled
        self.action = action
    }

    var body: some View {
        Button(action: action) { BarCell(title: tr(title), symbol: symbol, highlighted: highlighted) }
            .buttonStyle(.plain)
            .opacity(enabled ? 1 : 0.35)
            .disabled(!enabled)
            .accessibilityAddTraits(highlighted ? .isSelected : [])
    }
}

/// Adoucir : quantité d'adoucissement du bord de la sélection.
struct FeatherPanel: View {
    @Bindable var session: CanvasSession
    @State private var amount = 20.0

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            Text("Adoucir le bord").font(.headline)
            HStack {
                Text("Quantité")
                Slider(value: $amount, in: 0...100, step: 1)
                Text("\(Int(amount)) %").monospacedDigit().frame(width: 52, alignment: .trailing)
            }
            HStack {
                Spacer()
                Button("Appliquer") {
                    // 100 % : bord adouci sur 6°.
                    session.featherSelection(degrees: amount / 100 * 6)
                    session.showFeather = false
                }
                .buttonStyle(.borderedProminent)
            }
        }
        .padding(20)
        .frame(width: 360)
    }
}

/// Sélections gardées pendant la session.
struct SavedSelectionsPanel: View {
    @Bindable var session: CanvasSession

    var body: some View {
        NavigationStack {
            List {
                ForEach(session.savedSelections) { saved in
                    Button(saved.name) {
                        session.loadSelection(saved)
                        session.showSavedSelections = false
                    }
                }
                .onDelete { session.savedSelections.remove(atOffsets: $0) }
                if session.savedSelections.isEmpty {
                    Text("Aucune sélection gardée.").foregroundStyle(.secondary)
                }
            }
            .navigationTitle("Sélections gardées")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                Button("Garder la sélection", systemImage: "plus") { session.saveSelection() }
                    .disabled(!session.hasSelection)
            }
        }
        .frame(width: 340, height: 380)
    }
}
