import PhotosUI
import PRCore
import PRStorage
import SwiftUI

/// Écran d'accueil : les actions nommées dans une colonne à gauche, le dernier panorama en grand, puis les autres.
/// Toucher une image ouvre la toile.
struct GalleryScreen: View {
    @Bindable var session: CanvasSession
    @State private var projects: [ProjectInfo] = []
    @State private var renaming: ProjectInfo?
    @State private var newName = ""
    @State private var deleting: ProjectInfo?
    @State private var showImporter = false
    @State private var photo: PhotosPickerItem?
    @State private var showTemplates = false
    @AppStorage("welcomeShown") private var welcomeShown = false

    private let columns = [GridItem(.adaptive(minimum: 250), spacing: 18)]

    var body: some View {
        HStack(spacing: 0) {
            sidebar
            ScrollView {
                VStack(alignment: .leading, spacing: 24) {
                    if let latest = projects.first {
                        Text("Reprendre").font(.system(size: 15)).foregroundStyle(.white.opacity(0.6))
                        card(latest, isLarge: true)
                    } else {
                        empty
                    }
                    if projects.count > 1 {
                        Text("Autres panoramas").font(.system(size: 15)).foregroundStyle(.white.opacity(0.6))
                        LazyVGrid(columns: columns, spacing: 18) {
                            ForEach(projects.dropFirst()) { project in card(project) }
                        }
                    }
                    if let message = session.fileMessage {
                        Text(tr(message)).font(.caption).foregroundStyle(.white.opacity(0.6))
                    }
                }
                .padding(24)
            }
        }
        .background(Color(red: 0.04, green: 0.047, blue: 0.06).ignoresSafeArea())
        .environment(\.colorScheme, .dark)
        .onAppear(perform: reload)
        .sheet(isPresented: $showTemplates) { TemplatesSheet(session: session) }
        .sheet(isPresented: Binding(get: { !welcomeShown }, set: { if !$0 { welcomeShown = true } })) { WelcomeSheet() }
        .fileImporter(isPresented: $showImporter, allowedContentTypes: importableTypes, allowsMultipleSelection: true) { result in
            guard case .success(let urls) = result else { return }
            session.createProject(width: session.preferences.canvasWidth)
            session.loadImport(urls: urls)
        }
        .onChange(of: photo) { _, item in
            guard let item else { return }
            photo = nil
            Task {
                guard let data = try? await item.loadTransferable(type: Data.self) else { return }
                session.createProject(width: session.preferences.canvasWidth)
                session.loadImport(data: data, name: "Photo")
            }
        }
        .alert("Renommer", isPresented: Binding(get: { renaming != nil }, set: { if !$0 { renaming = nil } })) {
            TextField("Nom", text: $newName)
            Button("Renommer") {
                if let project = renaming { session.renameProject(project, to: newName) }
                renaming = nil
                reload()
            }
            Button("Annuler", role: .cancel) { renaming = nil }
        }
        .confirmationDialog("Supprimer ce panorama et ses instantanés ?",
                            isPresented: Binding(get: { deleting != nil }, set: { if !$0 { deleting = nil } }),
                            titleVisibility: .visible) {
            Button("Supprimer définitivement", role: .destructive) {
                if let project = deleting { session.deleteProject(project) }
                deleting = nil
                reload()
            }
        }
    }

    private func reload() { projects = session.listProjects().sorted { $0.modified > $1.modified } }

    // MARK: - Colonne d'actions

    /// Créer, importer, partir d'un exemple : tout est nommé, à portée du pouce.
    private var sidebar: some View {
        VStack(alignment: .leading, spacing: 10) {
            Text(verbatim: "ProRange Creator").font(.system(size: 20, weight: .semibold)).padding(.bottom, 14)
            Button { session.createProject(width: session.preferences.canvasWidth) } label: {
                SidebarLabel("Nouveau panorama", symbol: "plus", filled: true)
            }
            Menu {
                ForEach(Preferences.canvasWidths, id: \.self) { width in
                    Button(sizeLabel(width)) { session.createProject(width: width) }
                }
            } label: {
                SidebarLabel("Choisir la taille", symbol: "arrow.up.left.and.arrow.down.right")
            }
            Divider().padding(.vertical, 6)
            Button { showImporter = true } label: { SidebarLabel("Ouvrir un fichier", symbol: "folder") }
            PhotosPicker(selection: $photo, matching: .images) { SidebarLabel("Partir d'une photo", symbol: "photo") }
            Button { session.showScan = true } label: { SidebarLabel("Scanner autour de soi", symbol: "camera.viewfinder") }
            Button { showTemplates = true } label: { SidebarLabel("Voir les exemples", symbol: "sparkles") }
            Spacer(minLength: 0)
        }
        .buttonStyle(.plain)
        .foregroundStyle(.white)
        .padding(18)
        .frame(width: 236)
        .frame(maxHeight: .infinity)
        .background(DockStyle.background.ignoresSafeArea())
    }

    private func sizeLabel(_ width: Int) -> String {
        let size = "\(width / 1024)K — \(width) × \(width / 2)"
        if width == 4096 { return size + " (" + tr("recommandé") + ")" }
        if width == 8192 { return size + " (" + tr("lourd") + ")" }
        return size
    }

    private var empty: some View {
        VStack(spacing: 14) {
            Image(systemName: "globe").font(.system(size: 64)).foregroundStyle(.white.opacity(0.3))
            Text("Aucun panorama pour l'instant").font(.title3).foregroundStyle(.white.opacity(0.7))
        }
        .frame(maxWidth: .infinity)
        .padding(.top, 200)
    }

    private func card(_ project: ProjectInfo, isLarge: Bool = false) -> some View {
        ProjectCard(project: project, isCurrent: false, revision: session.thumbnailRevision, isLarge: isLarge)
            .onTapGesture { session.openFromGallery(project) }
            .contextMenu {
                Button("Renommer", systemImage: "pencil") {
                    newName = project.name
                    renaming = project
                }
                Button("Dupliquer", systemImage: "plus.square.on.square") {
                    session.duplicateProject(project)
                    reload()
                }
                Button("Supprimer", systemImage: "trash", role: .destructive) { deleting = project }
            }
    }
}

/// Entrée de la colonne de la galerie : icône et nom sur une ligne ; pleine pour l'action principale.
private struct SidebarLabel: View {
    let title: String
    let symbol: String
    let filled: Bool

    init(_ title: String, symbol: String, filled: Bool = false) {
        self.title = title
        self.symbol = symbol
        self.filled = filled
    }

    var body: some View {
        HStack(spacing: 12) {
            Image(systemName: symbol).font(.system(size: 17)).frame(width: 24)
            Text(tr(title)).font(.system(size: 16, weight: filled ? .semibold : .regular)).lineLimit(1).minimumScaleFactor(0.8)
            Spacer(minLength: 0)
        }
        .foregroundStyle(filled ? DockStyle.background : Color.white)
        .padding(.horizontal, 12)
        .frame(height: 48)
        .background(RoundedRectangle(cornerRadius: 14).fill(filled ? Color.white : Color.white.opacity(0.06)))
        .contentShape(Rectangle())
    }
}
