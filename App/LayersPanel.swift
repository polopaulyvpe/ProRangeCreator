import PRCore
import PRStorage
import SwiftUI
import simd
import UIKit

/// Opérations sur la pile, toutes annulables.
extension CanvasSession {
    var activeItem: StackItem? { stack.item(activeID) }

    /// Calque actif verrouillé (lui-même ou par un groupe parent).
    var activeIsLocked: Bool { stack.isLocked(activeID) }

    /// Refuse une modification des pixels du calque actif s'il est verrouillé, avec un message.
    func refuseIfLocked() -> Bool {
        if activeIsLocked {
            showToast("Le calque est verrouillé")
            return true
        }
        // Calque animé : refusé s'il montre un calque calculé ; image par image sans cellule ici : une cellule est créée.
        return refuseAnimatedPaint()
    }

    /// Enregistre un changement de structure (instantané avant / après) dans l'historique.
    private func recordStructure(_ name: String, _ body: () -> Void) {
        strokeCancelled()
        let before = stack.items
        body()
        let after = stack.items
        history.record(HistoryEntry(name: name, layerID: activeID, deltas: [], structure: (before, after)))
        refreshHistory()
        structureChanged()
    }

    /// Éléments visés par une action sur une ligne : toute la sélection multiple si la ligne en fait partie,
    /// sinon la ligne seule. Dans l'ordre de la pile (de bas en haut).
    func targets(of id: UUID) -> [UUID] {
        let chosen = layerSelection.union([activeID])
        let ids: Set<UUID> = chosen.contains(id) && chosen.count > 1 ? chosen : [id]
        return stack.items.map(\.id).filter { ids.contains($0) }
    }

    /// Glisser vers la droite : ajoute la ligne à la sélection multiple (ou l'en retire).
    func toggleInSelection(_ id: UUID) {
        guard id != activeID else { return }
        if layerSelection.contains(id) { layerSelection.remove(id) } else { layerSelection.insert(id) }
    }

    func selectAllLayers() {
        layerSelection = Set(stack.items.map(\.id)).subtracting([activeID])
    }

    func addLayer() {
        guard stack.canAddLayer else {
            fileMessage = "Limite de \(LayerStack.maxLayers) calques atteinte"
            return
        }
        var added: StackItem?
        recordStructure("Nouveau calque") { added = stack.addLayer(above: activeID) }
        layerSelection = []
        if let added { selectLayer(added.id) }
    }

    /// Duplique les calques visés ; la copie (même nom, même verrou) se place au-dessus de l'original.
    func duplicate(_ ids: [UUID]) {
        let layers = ids.filter { stack.item($0)?.layer != nil }
        guard !layers.isEmpty else { return }
        guard stack.layerCount + layers.count <= LayerStack.maxLayers else {
            fileMessage = "Limite de \(LayerStack.maxLayers) calques atteinte"
            return
        }
        var copies: [StackItem] = []
        recordStructure("Dupliquer") {
            for id in layers { if let copy = stack.duplicate(id) { copies.append(copy) } }
        }
        layerSelection = []
        if let last = copies.last { selectLayer(last.id) }
    }

    /// Supprimer : rien n'est supprimé si l'un des éléments est verrouillé (une alerte le dit).
    func requestDelete(_ ids: [UUID]) {
        let doomed = ids.flatMap { [$0] + stack.descendants(of: $0) }
        if doomed.contains(where: { stack.isLocked($0) }) {
            lockedDeleteAlert = true
            return
        }
        recordStructure("Supprimer") { for id in ids { stack.remove(id) } }
        layerSelection = []
    }

    func toggleLock(_ id: UUID) {
        guard let item = stack.item(id) else { return }
        let locking = !item.isLocked
        recordStructure(locking ? "Verrouiller le calque" : "Déverrouiller le calque") { stack.update(id) { $0.isLocked = locking } }
        showToast(locking ? "Verrouiller le calque" : "Déverrouiller le calque")
    }

    func group(_ ids: [UUID]) {
        recordStructure("Grouper") { _ = stack.group(ids) }
        layerSelection = []
    }

    /// Fusionne les calques visés en un seul, à la place du plus bas.
    func merge(_ ids: [UUID]) {
        strokeCancelled()
        applyTransform()
        guard !ids.contains(where: { stack.isLocked($0) }) else {
            showToast("Un des calques est verrouillé")
            return
        }
        guard let entry = stack.merge(ids, space: blendSpace) else { return }
        history.record(entry)
        activeID = stack.items.first { $0.layer?.id == entry.layerID }?.id ?? activeID
        layerSelection = []
        refreshHistory()
        structureChanged()
    }

    /// Fusionne tous les calques d'un groupe (le groupe reste, avec un seul calque).
    func mergeGroup(_ id: UUID) {
        merge(stack.descendants(of: id).filter { stack.item($0)?.layer != nil })
    }

    func ungroup(_ id: UUID) {
        recordStructure("Dégrouper") { stack.ungroup(id) }
    }

    func groupWithBelow(_ id: UUID) {
        var group: StackItem?
        recordStructure("Grouper avec le dessous") { group = stack.groupWithBelow(id) }
        if group == nil { showToast("Rien dessous à grouper") }
    }

    func mergeActiveDown() {
        strokeCancelled()
        applyTransform()
        if let item = activeItem {
            let siblings = stack.children(of: item.parent)
            if let i = siblings.firstIndex(where: { $0.id == item.id }), i > 0,
               stack.isLocked(item.id) || stack.isLocked(siblings[i - 1].id) {
                showToast("Un des calques est verrouillé")
                return
            }
        }
        guard let entry = stack.mergeDown(activeID, space: blendSpace) else { return }
        history.record(entry)
        activeID = entry.layerID == activeID ? activeID : (stack.items.first { $0.layer?.id == entry.layerID }?.id ?? activeID)
        refreshHistory()
        structureChanged()
    }

    func flattenAll() {
        strokeCancelled()
        guard let entry = stack.flatten(space: blendSpace) else { return }
        history.record(entry)
        activeID = stack.items.first!.id
        refreshHistory()
        structureChanged()
    }

    /// Glisser-déposer d'une ligne du panneau : `destination` est l'indice de la ligne qui suivra l'élément.
    func moveRow(from source: Int, to destination: Int) {
        let rows = layerRows
        guard rows.indices.contains(source) else { return }
        let id = rows[source].id
        let above = destination > 0 ? rows[min(destination, rows.count) - 1].id : nil
        strokeCancelled()
        let before = stack.items
        guard stack.place(id, belowRow: above) else { return }
        history.record(HistoryEntry(name: "Déplacer", layerID: activeID, deltas: [], structure: (before, stack.items)))
        refreshHistory()
        structureChanged()
    }

    /// Replie ou déplie un groupe dans le panneau (pas d'historique : la toile ne change pas).
    func toggleCollapsed(_ id: UUID) {
        stack.update(id) { $0.isCollapsed.toggle() }
        layersVersion += 1
    }

    func toggleVisibility(_ id: UUID) {
        recordStructure("Visibilité") { stack.update(id) { $0.isVisible.toggle() } }
    }

    /// Ouverture du réglage d'opacité et de mode d'un calque : instantané pour une seule entrée d'historique à la fermeture.
    func beginOpacityEdit() {
        strokeCancelled()
        structureBeforeEdit = stack.items
        propertyEditID = activeID
    }

    /// Pendant le réglage : aperçu sans entrée d'historique.
    func previewOpacity(_ value: Float) {
        guard let item = activeItem, abs(item.opacity - value) > 1e-4 else { return }
        stack.update(activeID) { $0.opacity = value }
        previewPropertyChanged()
    }

    func previewBlendMode(_ mode: PRCore.BlendMode) {
        guard let item = activeItem, item.blendMode != mode else { return }
        stack.update(activeID) { $0.blendMode = mode }
        previewPropertyChanged()
    }

    private func previewPropertyChanged() {
        // Calque actif montré à part si la pile le permet (Normal au-dessus) : chaque cran devient un simple uniforme.
        canvas?.requestSeparateDisplay()
        if canvas?.showsActiveSeparately == true {
            // Opacité et mode du calque actif sont des uniformes du shader : rien à recomposer.
            layersVersion += 1
        } else if let canvas, canvas.usesFastPath, canvas.composesAbove {
            // Modes non Normal au-dessus : l'image finale est recomposée sur le GPU, sans rafraîchir les caches.
            canvas.activePropertiesChanged()
            layersVersion += 1
        } else {
            structureChanged()
        }
    }

    func commitOpacityEdit() {
        guard let before = structureBeforeEdit, let id = propertyEditID else { return }
        structureBeforeEdit = nil
        propertyEditID = nil
        let old = before.first { $0.id == id }
        let new = stack.item(id)
        guard let old, let new, old.opacity != new.opacity || old.blendMode != new.blendMode else { return }
        // Calque animé en opacité (ou clé automatique) : la nouvelle opacité devient une clé à l'image courante.
        if old.opacity != new.opacity { keyOpacityIfAnimated(id) }
        history.record(HistoryEntry(name: old.blendMode != new.blendMode ? "Mode de fusion" : "Opacité", layerID: id, deltas: [],
                                    structure: (before, stack.items)))
        refreshHistory()
    }

    func toggleAlphaLock() {
        recordStructure("Protéger la transparence") { stack.update(activeID) { $0.alphaLock.toggle() } }
    }

    func toggleClipping() {
        recordStructure("Limiter au calque du dessous") { stack.update(activeID) { $0.isClipped.toggle() } }
    }

    func toggleReference() {
        let value = activeItem?.isReference != true
        recordStructure("Guide du remplissage") { stack.setReference(activeID, value) }
        showToast(value ? "Le remplissage suit les contours de ce calque" : "Le remplissage ne suit plus ce calque")
    }

    func toggleMask() {
        if activeItem?.mask == nil {
            recordStructure("Ajouter un masque") { stack.addMask(activeID) }
            setPaintingMask(true)
        } else {
            recordStructure("Supprimer le masque") { stack.removeMask(activeID) }
        }
    }

    func rename(_ id: UUID, to name: String) {
        let trimmed = name.trimmingCharacters(in: .whitespaces)
        guard !trimmed.isEmpty else { return }
        recordStructure("Renommer") { stack.update(id) { $0.name = trimmed } }
    }

    // MARK: - Pixels du calque

    /// Modifie tout le calque cible (limité à la sélection s'il y en a une), en une entrée d'historique.
    private func recordLayerEdit(_ name: String, _ body: (TiledLayer) -> Void) {
        strokeCancelled()
        applyTransform()
        guard !refuseIfLocked(), let target = editTarget else { return }
        target.beginOperation()
        body(target)
        if hasSelection, let selection {
            let (across, down) = TileCoord.gridSize(at: 0, baseWidth: target.width)
            var all = Set<TileCoord>()
            for y in 0..<down { for x in 0..<across { all.insert(TileCoord(x: x, y: y)) } }
            target.constrainCurrentOperation(to: selection, tiles: all)
        }
        let deltas = target.endOperation()
        guard !deltas.isEmpty else { return }
        history.record(HistoryEntry(name: name, layerID: target.id, deltas: deltas))
        refreshHistory()
        structureChanged()
    }

    func fillLayer() {
        let c = linearColor
        rememberColor()
        recordLayerEdit("Remplir le calque") { $0.fill(SIMD4<Float>(c.x, c.y, c.z, 1)) }
    }

    func clearLayer() {
        recordLayerEdit("Effacer") { $0.fill(.zero) }
    }

    /// Copier : le calque (ou la partie sélectionnée) part dans le presse-papiers de l'app.
    func copyLayer() {
        guard let item = activeItem, let source = paintingMask ? item.mask : item.layer else { return }
        copiedLayer = source.masked(by: hasSelection ? selection : nil)
        showToast(hasSelection ? "Sélection copiée" : "Calque copié")
    }

    /// Coller : le contenu copié arrive sur un nouveau calque au-dessus du calque actif.
    func pasteLayer() {
        strokeCancelled()
        applyTransform()
        guard let copied = copiedLayer, copied.width == stack.width, copied.height == stack.height else {
            showToast("Rien à coller")
            return
        }
        guard stack.canAddLayer else {
            fileMessage = "Limite de \(LayerStack.maxLayers) calques atteinte"
            return
        }
        let before = stack.items
        guard let item = stack.addLayer(above: activeID, name: "Calque collé"), let layer = item.layer else { return }
        layer.beginOperation()
        for coord in copied.storedTiles { layer.replaceTile(coord, withPixels: copied.tileFloatPixels(coord)) }
        let deltas = layer.endOperation()
        history.record(HistoryEntry(name: "Coller", layerID: layer.id, deltas: deltas, structure: (before, stack.items)))
        refreshHistory()
        layerSelection = []
        selectLayer(item.id)
        showToast("Calque collé")
    }

    /// Partager : export du calque seul (la feuille d'export propose ensuite de le partager).
    func shareLayer(_ id: UUID) {
        if id != activeID { selectLayer(id) }
        exportActiveLayerOnly = stack.item(id)?.layer != nil
        showLayers = false
        showExport = true
    }

    // MARK: - Arrière-plan

    func toggleBackgroundVisible() {
        stack.backgroundVisible.toggle()
        structureChanged()
        scheduleAutosave()
    }

    /// Couleur d'arrière-plan choisie dans le sélecteur (composantes sRGB encodées).
    func setBackground(encoded: SIMD3<Float>) {
        let linear = ColorTransfer.toLinear(simd_clamp(encoded, .zero, .one))
        guard simd_length(linear - stack.background) > 1e-4 else { return }
        stack.background = linear
        structureChanged()
        scheduleAutosave()
    }

    // MARK: - Lignes

    /// Lignes du panneau, de haut en bas, avec la profondeur d'imbrication ; les enfants des groupes repliés sont omis.
    var layerRows: [LayerRow] {
        _ = layersVersion
        var rows: [LayerRow] = []
        for item in stack.items.reversed() {
            var depth = 0
            var hidden = false
            var parent = item.parent
            while let id = parent, let p = stack.item(id) {
                depth += 1
                if p.isCollapsed { hidden = true }
                parent = p.parent
            }
            if !hidden { rows.append(LayerRow(item: item, depth: depth)) }
        }
        return rows
    }
}

struct LayerRow: Identifiable {
    let item: StackItem
    let depth: Int
    var id: UUID { item.id }
}

/// Une entrée de la liste : une ligne de calque, ou le réglage d'opacité et de mode ouvert sous elle.
private enum PanelEntry: Identifiable {
    case row(LayerRow)
    case editor(UUID)

    var id: String {
        switch self {
        case .row(let row): row.id.uuidString
        case .editor(let id): "editor-\(id.uuidString)"
        }
    }
}

extension PRCore.BlendMode {
    /// Modes rangés par effet, pour la grille du réglage de calque.
    static let families: [(title: String, modes: [PRCore.BlendMode])] = [
        ("Assombrir", [.multiply, .darken, .colorBurn, .linearBurn, .darkerColor]),
        ("Éclaircir", [.screen, .add, .lighten, .colorDodge, .lighterColor]),
        ("Contraste", [.overlay, .softLight, .hardLight, .vividLight, .linearLight, .pinLight, .hardMix]),
        ("Comparer", [.difference, .exclusion, .subtract, .divide]),
        ("Couleur", [.hue, .saturation, .color, .luminosity]),
    ]
}

struct LayersButton: View {
    @Bindable var session: CanvasSession

    var body: some View {
        Button("Calques", systemImage: "square.3.layers.3d") { session.showLayers = true }
            .popover(isPresented: $session.showLayers) {
                LayersPanel(session: session)
                    .frame(width: 400, height: 620)
            }
    }
}

/// Panneau des calques : chaque ligne montre l'œil, la bande panoramique, le nom et, dessous, le mode et l'opacité en
/// toutes lettres. Les actions courantes sont en bas, nommées. Les gestes : glisser à gauche (verrouiller, dupliquer,
/// supprimer), à droite (choisir plusieurs calques), toucher le calque actif pour ses options, appui long pour le menu,
/// appui long puis glisser pour déplacer.
struct LayersPanel: View {
    @Bindable var session: CanvasSession
    @State private var blendEditor: UUID?
    @State private var renaming: UUID?
    @State private var newName = ""

    var body: some View {
        let _ = session.layersVersion
        let rows = session.layerRows
        let entries = makeEntries(rows)
        VStack(spacing: 0) {
            header
            List {
                ForEach(entries) { entry in
                    switch entry {
                    case .row(let row):
                        rowView(row)
                    case .editor(let id):
                        if let item = session.stack.item(id) {
                            BlendEditor(session: session, item: item)
                                .listRowInsets(EdgeInsets())
                                .listRowSeparator(.hidden)
                                .listRowBackground(Color.clear)
                                .moveDisabled(true)
                        }
                    }
                }
                .onMove { source, destination in move(entries, source, destination) }
                backgroundRow
            }
            .listStyle(.plain)
            .scrollContentBackground(.hidden)
            .environment(\.defaultMinListRowHeight, 10)
            budget
            actions
        }
        .background(DockStyle.background)
        .environment(\.colorScheme, .dark)
        .presentationCompactAdaptation(.popover)
        .onChange(of: session.activeID) { blendEditor = nil }
        .alert("Renommer", isPresented: Binding(get: { renaming != nil }, set: { if !$0 { renaming = nil } })) {
            TextField("Nom", text: $newName)
            Button("OK") {
                if let id = renaming { session.rename(id, to: newName) }
                renaming = nil
            }
            Button("Annuler", role: .cancel) { renaming = nil }
        }
        .alert("Suppression de calque verrouillé", isPresented: $session.lockedDeleteAlert) {
            Button("OK", role: .cancel) {}
        } message: {
            Text("La suppression contient des éléments verrouillés. Déverrouille-les d'abord.")
        }
    }

    private func makeEntries(_ rows: [LayerRow]) -> [PanelEntry] {
        rows.flatMap { row -> [PanelEntry] in
            row.id == blendEditor ? [.row(row), .editor(row.id)] : [.row(row)]
        }
    }

    /// Indices de la liste (avec l'éventuel réglage ouvert) ramenés aux lignes de calques.
    private func move(_ entries: [PanelEntry], _ source: IndexSet, _ destination: Int) {
        guard let from = source.first, entries.indices.contains(from), case .row = entries[from] else { return }
        func rowIndex(_ end: Int) -> Int {
            var count = 0
            for entry in entries[..<end] {
                if case .row = entry { count += 1 }
            }
            return count
        }
        let fromRow = rowIndex(from)
        let toRow = rowIndex(min(destination, entries.count))
        blendEditor = nil
        session.moveRow(from: fromRow, to: toRow)
    }

    /// Nombre de calques, ou de calques choisis avec le bouton qui oublie ce choix.
    private var header: some View {
        let chosen = session.targets(of: session.activeID).count
        let multiple = !session.layerSelection.isEmpty
        let count = multiple ? "\(chosen) " + tr("choisis") : "\(session.stack.layerCount) / \(LayerStack.maxLayers)"
        return HStack(spacing: 8) {
            Text("Calques").font(.system(size: 17, weight: .semibold))
            Text(verbatim: count).font(.system(size: 14)).monospacedDigit().foregroundStyle(.white.opacity(0.6))
            Spacer()
            if multiple {
                Button { session.layerSelection = [] } label: {
                    Text("Oublier le choix").font(.system(size: 14)).frame(height: 30).contentShape(Rectangle())
                }
                .buttonStyle(.plain)
            }
        }
        .foregroundStyle(.white.opacity(0.9))
        .frame(height: 30)
        .padding(.horizontal, 18)
        .padding(.top, 12)
        .padding(.bottom, 6)
    }

    @ViewBuilder
    private var budget: some View {
        let count = session.stack.layerCount
        let guaranteed = session.guaranteedLayers
        if count > guaranteed {
            Text("\(count) calques, \(guaranteed) garantis par la mémoire : fusionne des calques si l'app avertit d'un manque de mémoire.")
                .font(.caption2)
                .foregroundStyle(.orange)
                .padding(.horizontal, 16)
                .padding(.vertical, 6)
        }
    }

    /// Actions sur le calque actif, ou sur tous les calques choisis.
    private var actions: some View {
        let ids = session.targets(of: session.activeID)
        let multiple = ids.count > 1
        return HStack(spacing: 0) {
            action("Nouveau", symbol: "plus", enabled: session.stack.canAddLayer) { session.addLayer() }
            action("Dupliquer", symbol: "plus.square.on.square", enabled: session.stack.canAddLayer) { session.duplicate(ids) }
            action("Grouper", symbol: "folder", enabled: multiple) { session.group(ids) }
            action("Fusionner", symbol: "square.3.layers.3d.down.right", enabled: session.stack.layerCount > 1) {
                if multiple { session.merge(ids) } else { session.mergeActiveDown() }
            }
            action("Supprimer", symbol: "trash", enabled: true) { session.requestDelete(ids) }
        }
        .padding(10)
        .background(Color.white.opacity(0.06))
    }

    private func action(_ title: String, symbol: String, enabled: Bool, run: @escaping () -> Void) -> some View {
        Button(action: run) { DockItemLabel(title: tr(title), symbol: symbol) }
            .buttonStyle(.plain)
            .disabled(!enabled)
            .opacity(enabled ? 1 : 0.35)
            .frame(maxWidth: .infinity)
    }

    // MARK: - Ligne de calque

    private func rowView(_ row: LayerRow) -> some View {
        let item = row.item
        return rowContent(item, depth: row.depth)
            .listRowInsets(EdgeInsets())
            .listRowSeparator(.hidden)
            .listRowBackground(Color.clear)
            .swipeActions(edge: .trailing, allowsFullSwipe: false) {
                Button { session.requestDelete(session.targets(of: item.id)) } label: { Label("Supprimer", systemImage: "trash") }
                    .tint(.red)
                Button { session.duplicate(session.targets(of: item.id)) } label: {
                    Label("Dupliquer", systemImage: "plus.square.on.square")
                }
                .tint(Color(white: 0.35))
                Button { session.toggleLock(item.id) } label: {
                    Label(item.isLocked ? tr("Déverrouiller") : tr("Verrouiller"), systemImage: item.isLocked ? "lock.open" : "lock")
                }
                .tint(Color(white: 0.25))
            }
            .swipeActions(edge: .leading, allowsFullSwipe: true) {
                if item.id != session.activeID {
                    Button { session.toggleInSelection(item.id) } label: {
                        Image(systemName: session.layerSelection.contains(item.id) ? "minus.circle" : "plus.circle")
                    }
                    .tint(.accentColor)
                }
            }
            .contextMenu { contextMenu(item) }
    }

    private func rowContent(_ item: StackItem, depth: Int) -> some View {
        let active = item.id == session.activeID
        let secondary = session.layerSelection.contains(item.id) && !active
        let fill: Double = active ? 0.2 : (secondary ? 0.12 : 0.05)
        let stroke: Double = active ? 0.95 : (secondary ? 0.45 : 0)
        let indent: CGFloat = 10 + CGFloat(depth) * 16 + (item.isClipped ? 16 : 0)
        return HStack(spacing: 10) {
            eyeButton(isOn: item.isVisible) { session.toggleVisibility(item.id) }
            optionsMenu(item, active: active) { thumbnail(item) }
            VStack(alignment: .leading, spacing: 0) {
                optionsMenu(item, active: active) { name(item) }
                modeButton(item)
            }
            Spacer(minLength: 0)
            if item.isGroup {
                Button { session.toggleCollapsed(item.id) } label: {
                    Image(systemName: item.isCollapsed ? "chevron.right" : "chevron.down")
                        .font(.system(size: 14, weight: .semibold))
                        .frame(width: 32, height: 44)
                        .contentShape(Rectangle())
                }
                .buttonStyle(.borderless)
            }
            if active {
                optionsMenu(item, active: true) {
                    Image(systemName: "ellipsis").font(.system(size: 18)).frame(width: 36, height: 44).contentShape(Rectangle())
                }
            }
        }
        .foregroundStyle(.white)
        .padding(.leading, 4)
        .padding(.trailing, 6)
        .frame(height: 60)
        .background(RoundedRectangle(cornerRadius: 14).fill(Color.white.opacity(fill)))
        .overlay(RoundedRectangle(cornerRadius: 14).strokeBorder(Color.white.opacity(stroke), lineWidth: active ? 2 : 1))
        .padding(.leading, indent)
        .padding(.trailing, 10)
        .padding(.vertical, 2)
        .contentShape(Rectangle())
        .onTapGesture {
            session.layerSelection = []
            if !active { session.selectLayer(item.id) }
        }
    }

    private func eyeButton(isOn: Bool, action: @escaping () -> Void) -> some View {
        Button(action: action) {
            Image(systemName: isOn ? "eye" : "eye.slash")
                .font(.system(size: 17))
                .foregroundStyle(.white.opacity(isOn ? 0.95 : 0.4))
                .frame(width: 38, height: 44)
                .contentShape(Rectangle())
        }
        .buttonStyle(.borderless)
        .accessibilityLabel(Text(isOn ? tr("Masquer") : tr("Afficher")))
    }

    /// Sur le calque actif, la bande, le nom et « … » ouvrent le menu des options ; ailleurs, ils choisissent le calque.
    @ViewBuilder
    private func optionsMenu<Content: View>(_ item: StackItem, active: Bool, @ViewBuilder content: () -> Content) -> some View {
        let label = content()
        if active {
            Menu { options(item) } label: { label }
                .menuOrder(.fixed)
                .buttonStyle(.plain)
        } else {
            label
        }
    }

    private func name(_ item: StackItem) -> some View {
        HStack(spacing: 5) {
            if item.isClipped { Image(systemName: "arrow.turn.left.down").font(.system(size: 11)) }
            if item.isLocked { Image(systemName: "lock.fill").font(.system(size: 11)) }
            if item.alphaLock { Image(systemName: "checkerboard.rectangle").font(.system(size: 11)) }
            if item.isReference { Image(systemName: "scope").font(.system(size: 11)) }
            if item.mask != nil { Image(systemName: "theatermasks").font(.system(size: 11)) }
            Text(item.name).font(.system(size: 15, weight: .medium)).lineLimit(1)
        }
        .frame(height: 24)
        .contentShape(Rectangle())
    }

    /// Mode et opacité en toutes lettres : un toucher ouvre leur réglage sous la ligne.
    private func modeButton(_ item: StackItem) -> some View {
        let summary = item.blendMode.label + " · \(Int((item.opacity * 100).rounded())) %"
        return Button { toggleBlendEditor(item) } label: {
            HStack(spacing: 4) {
                Text(verbatim: summary).lineLimit(1)
                Image(systemName: blendEditor == item.id ? "chevron.up" : "chevron.down").font(.system(size: 9, weight: .bold))
            }
            .font(.system(size: 13))
            .foregroundStyle(.white.opacity(0.65))
            .frame(minWidth: 90, alignment: .leading)
            .frame(height: 30)
            .contentShape(Rectangle())
        }
        .buttonStyle(.borderless)
    }

    private func thumbnail(_ item: StackItem) -> some View {
        Group {
            if let layer = item.layer, let image = LayerThumbnails.image(layer, revision: layer.contentVersion) {
                Image(decorative: image, scale: 1).resizable()
            } else {
                Rectangle().fill(Color.white.opacity(0.1))
                    .overlay(Image(systemName: "folder").font(.system(size: 15)).foregroundStyle(.white.opacity(0.6)))
            }
        }
        .frame(width: 92, height: 46)
        .clipShape(RoundedRectangle(cornerRadius: 9))
        .contentShape(Rectangle())
    }

    private func toggleBlendEditor(_ item: StackItem) {
        if blendEditor == item.id {
            blendEditor = nil
            return
        }
        session.layerSelection = []
        if item.id != session.activeID { session.selectLayer(item.id) }
        blendEditor = item.id
    }

    /// Menu du calque actif.
    @ViewBuilder
    private func options(_ item: StackItem) -> some View {
        Button("Renommer", systemImage: "pencil") { startRenaming(item) }
        if item.isGroup {
            Button("Fusionner le groupe", systemImage: "square.3.layers.3d.down.right") { session.mergeGroup(item.id) }
            Button("Défaire le groupe", systemImage: "folder.badge.minus") { session.ungroup(item.id) }
        } else {
            contentOptions
            effectOptions(item)
            Section("Pile") {
                Button("Fusionner avec le dessous", systemImage: "square.3.layers.3d.down.right") { session.mergeActiveDown() }
                Button("Grouper avec le dessous", systemImage: "folder.badge.plus") { session.groupWithBelow(item.id) }
            }
        }
    }

    private var contentOptions: some View {
        Section("Contenu") {
            Button("Sélectionner le contenu", systemImage: "lasso") { session.selectLayerContent() }
            Button("Copier", systemImage: "doc.on.doc") { session.copyLayer() }
            if session.copiedLayer != nil {
                Button("Coller", systemImage: "doc.on.clipboard") { session.pasteLayer() }
            }
            Button("Tout peindre", systemImage: "paintbrush") { session.fillLayer() }
            Button("Vider le calque", systemImage: "xmark") { session.clearLayer() }
        }
    }

    private func effectOptions(_ item: StackItem) -> some View {
        Section("Effet") {
            Toggle("Protéger la transparence", isOn: Binding(get: { item.alphaLock }, set: { _ in session.toggleAlphaLock() }))
            Toggle("Limiter au calque du dessous", isOn: Binding(get: { item.isClipped }, set: { _ in session.toggleClipping() }))
            Toggle("Guide du remplissage", isOn: Binding(get: { item.isReference }, set: { _ in session.toggleReference() }))
            Toggle("Masque", isOn: Binding(get: { item.mask != nil }, set: { _ in session.toggleMask() }))
            if item.mask != nil {
                Toggle("Peindre le masque", isOn: Binding(get: { session.paintingMask }, set: { session.setPaintingMask($0) }))
            }
        }
    }

    /// Menu de l'appui long : actions sur les calques choisis (ou sur la ligne seule).
    @ViewBuilder
    private func contextMenu(_ item: StackItem) -> some View {
        let ids = session.targets(of: item.id)
        Button("Choisir tous les calques", systemImage: "checkmark.circle") { session.selectAllLayers() }
        if ids.count > 1 {
            Button("Grouper", systemImage: "folder") { session.group(ids) }
            Button("Fusionner", systemImage: "square.3.layers.3d.down.right") { session.merge(ids) }
        }
        Button("Exporter ce calque", systemImage: "square.and.arrow.up") { session.shareLayer(item.id) }
        Button("Dupliquer", systemImage: "plus.square.on.square") { session.duplicate(ids) }
        Divider()
        Button("Supprimer", systemImage: "trash", role: .destructive) { session.requestDelete(ids) }
    }

    private func startRenaming(_ item: StackItem) {
        newName = item.name
        renaming = item.id
    }

    // MARK: - Fond

    private var backgroundRow: some View {
        let background = ColorTransfer.toEncoded(session.stack.background)
        let color = Binding<Color>(
            get: { Color(.sRGB, red: Double(background.x), green: Double(background.y), blue: Double(background.z)) },
            set: { newValue in
                var r: CGFloat = 0, g: CGFloat = 0, b: CGFloat = 0, a: CGFloat = 0
                UIColor(newValue).getRed(&r, green: &g, blue: &b, alpha: &a)
                session.setBackground(encoded: [Float(r), Float(g), Float(b)])
            })
        return HStack(spacing: 10) {
            eyeButton(isOn: session.stack.backgroundVisible) { session.toggleBackgroundVisible() }
            Text("Fond").font(.system(size: 15, weight: .medium))
            Spacer()
            ColorPicker("Fond", selection: color, supportsOpacity: false).labelsHidden()
        }
        .foregroundStyle(.white)
        .padding(.leading, 4)
        .padding(.trailing, 14)
        .frame(height: 48)
        .background(RoundedRectangle(cornerRadius: 14).fill(Color.white.opacity(0.05)))
        .padding(.horizontal, 10)
        .padding(.vertical, 2)
        .listRowInsets(EdgeInsets())
        .listRowSeparator(.hidden)
        .listRowBackground(Color.clear)
        .moveDisabled(true)
    }
}

/// Réglage ouvert sous un calque : opacité, puis les modes rangés par effet (aperçu en direct, une entrée d'historique).
private struct BlendEditor: View {
    @Bindable var session: CanvasSession
    @State private var opacity: Double
    @State private var mode: PRCore.BlendMode

    init(session: CanvasSession, item: StackItem) {
        self.session = session
        _opacity = State(initialValue: Double(item.opacity))
        _mode = State(initialValue: item.blendMode)
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 10) {
            HStack(spacing: 10) {
                Image(systemName: "circle.lefthalf.filled").font(.system(size: 16))
                Slider(value: $opacity, in: 0...1)
                    .onChange(of: opacity) { session.previewOpacity(Float(opacity)) }
                Text("\(Int((opacity * 100).rounded())) %")
                    .font(.system(size: 14)).monospacedDigit().frame(width: 50, alignment: .trailing)
            }
            chip(.normal)
            ForEach(PRCore.BlendMode.families, id: \.title) { family in
                Text(tr(family.title)).font(.system(size: 12)).foregroundStyle(.white.opacity(0.55))
                LazyVGrid(columns: Array(repeating: GridItem(.flexible(), spacing: 6), count: 3), spacing: 6) {
                    ForEach(family.modes, id: \.self) { chip($0) }
                }
            }
        }
        .foregroundStyle(.white.opacity(0.9))
        .padding(14)
        .background(RoundedRectangle(cornerRadius: 14).fill(Color.white.opacity(0.05)))
        .padding(.horizontal, 10)
        .padding(.vertical, 2)
        .onAppear { session.beginOpacityEdit() }
        .onDisappear { session.commitOpacityEdit() }
    }

    private func chip(_ item: PRCore.BlendMode) -> some View {
        let chosen = mode == item
        return Button {
            mode = item
            session.previewBlendMode(item)
        } label: {
            Text(item.label)
                .font(.system(size: 13))
                .lineLimit(1)
                .minimumScaleFactor(0.7)
                .foregroundStyle(chosen ? DockStyle.background : Color.white.opacity(0.9))
                .padding(.horizontal, 4)
                .frame(maxWidth: .infinity)
                .frame(height: 36)
                .background(RoundedRectangle(cornerRadius: 10).fill(chosen ? Color.white : Color.white.opacity(0.09)))
                .contentShape(Rectangle())
        }
        .buttonStyle(.borderless)
        .accessibilityAddTraits(chosen ? .isSelected : [])
    }
}

/// Vignettes des calques, recalculées seulement pour un calque dont le contenu a changé.
@MainActor
enum LayerThumbnails {
    /// Une vignette par calque, refaite seulement quand ce calque change (même objet, même version de contenu).
    private static var cache: [UUID: (token: UUID, revision: Int, image: CGImage)] = [:]

    static func image(_ layer: TiledLayer, revision: Int) -> CGImage? {
        if let cached = cache[layer.id], cached.token == layer.instanceToken, cached.revision == revision { return cached.image }
        let w = 96, h = 48
        let pixels = layer.thumbnail(width: w, height: h)
        var bytes = [UInt8](repeating: 255, count: w * h * 4)
        let background: Float = 0.3
        for i in 0..<(w * h) {
            let p = pixels[i]
            let rgb = SIMD3<Float>(p.x, p.y, p.z) + SIMD3<Float>(repeating: background) * (1 - min(1, p.w))
            bytes[i * 4] = ColorTransfer.encode8(rgb.x)
            bytes[i * 4 + 1] = ColorTransfer.encode8(rgb.y)
            bytes[i * 4 + 2] = ColorTransfer.encode8(rgb.z)
        }
        guard let provider = CGDataProvider(data: Data(bytes) as CFData), let space = CGColorSpace(name: CGColorSpace.sRGB),
              let image = CGImage(width: w, height: h, bitsPerComponent: 8, bitsPerPixel: 32, bytesPerRow: w * 4, space: space,
                                  bitmapInfo: CGBitmapInfo(rawValue: CGImageAlphaInfo.noneSkipLast.rawValue),
                                  provider: provider, decode: nil, shouldInterpolate: true, intent: .defaultIntent)
        else { return nil }
        cache[layer.id] = (layer.instanceToken, revision, image)
        return image
    }
}
