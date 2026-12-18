import ImageIO
import PRCore
import PRStorage
import SwiftUI
import UIKit

extension CanvasSession {
    func listSnapshots() -> [ProjectLibrary.Snapshot] {
        guard let projectURL else { return [] }
        return Self.library.snapshots(of: projectURL)
    }

    /// Instantané nommé de l'état actuel (le projet est d'abord enregistré s'il ne l'a jamais été).
    func createSnapshot(named name: String) {
        strokeCancelled()
        if projectURL == nil { saveProject(silently: true) }
        guard let projectURL else { return }
        do {
            let snapshot = try Self.library.createSnapshot(named: name, stack: stack, of: projectURL, createdAt: projectCreatedAt)
            fileMessage = "Instantané « \(snapshot.name) » créé"
        } catch {
            fileMessage = "Instantané impossible : \(error.localizedDescription)"
        }
    }

    /// Revient à un instantané : son contenu remplace la toile (l'historique repart de zéro), le projet garde son nom.
    func restoreSnapshot(_ snapshot: ProjectLibrary.Snapshot) {
        strokeCancelled()
        do {
            let (_, loaded) = try ProjectPackage.loadStack(from: snapshot.url)
            replaceStack(loaded)
            scheduleAutosave()
            fileMessage = "Revenu à « \(snapshot.name) »"
        } catch {
            fileMessage = "Instantané illisible : \(error.localizedDescription)"
        }
    }
}

/// Galerie : vignettes des projets, ouvrir, dupliquer, renommer, supprimer.
struct GallerySheet: View {
    @Bindable var session: CanvasSession
    @Environment(\.dismiss) private var dismiss
    @State private var projects: [ProjectInfo] = []
    @State private var renaming: ProjectInfo?
    @State private var newName = ""
    @State private var deleting: ProjectInfo?

    private let columns = [GridItem(.adaptive(minimum: 260), spacing: 16)]

    var body: some View {
        NavigationStack {
            ScrollView {
                LazyVGrid(columns: columns, spacing: 16) {
                    ForEach(projects) { project in
                        ProjectCard(project: project, isCurrent: project.url == session.projectURL, revision: session.thumbnailRevision)
                            .onTapGesture {
                                session.openProject(project)
                                dismiss()
                            }
                            .contextMenu {
                                Button("Ouvrir", systemImage: "folder") {
                                    session.openProject(project)
                                    dismiss()
                                }
                                Button("Dupliquer", systemImage: "plus.square.on.square") {
                                    session.duplicateProject(project)
                                    reload()
                                }
                                Button("Renommer", systemImage: "pencil") {
                                    newName = project.name
                                    renaming = project
                                }
                                Button("Supprimer", systemImage: "trash", role: .destructive) { deleting = project }
                            }
                    }
                }
                .padding()
                if projects.isEmpty {
                    Text("Aucun projet : ils apparaissent ici dès la première sauvegarde (automatique 30 s après une modification).")
                        .foregroundStyle(.secondary)
                        .padding()
                }
                if let message = session.fileMessage {
                    Text(tr(message)).font(.caption).foregroundStyle(.secondary).padding(.bottom)
                }
            }
            .navigationTitle("Galerie")
            .toolbar {
                ToolbarItem(placement: .cancellationAction) { Button("Fermer") { dismiss() } }
                ToolbarItem(placement: .primaryAction) {
                    Button("Nouveau", systemImage: "plus") {
                        session.newProject()
                        dismiss()
                    }
                }
            }
            .onAppear(perform: reload)
            .alert("Renommer", isPresented: Binding(get: { renaming != nil }, set: { if !$0 { renaming = nil } })) {
                TextField("Nom", text: $newName)
                Button("Renommer") {
                    if let project = renaming { session.renameProject(project, to: newName) }
                    renaming = nil
                    reload()
                }
                Button("Annuler", role: .cancel) { renaming = nil }
            }
            .confirmationDialog("Supprimer ce projet et ses instantanés ?",
                                isPresented: Binding(get: { deleting != nil }, set: { if !$0 { deleting = nil } }),
                                titleVisibility: .visible) {
                Button("Supprimer définitivement", role: .destructive) {
                    if let project = deleting { session.deleteProject(project) }
                    deleting = nil
                    reload()
                }
            }
        }
    }

    private func reload() { projects = session.listProjects() }
}

/// Un projet : la bande panoramique, avec son nom et sa date posés en bas de l'image.
struct ProjectCard: View {
    let project: ProjectInfo
    let isCurrent: Bool
    /// Voir `CanvasSession.thumbnailRevision`.
    var revision = 0
    /// Image pleine largeur : la vignette est lue en entier.
    var isLarge = false
    @State private var image: CGImage?

    private struct Key: Equatable {
        let project: ProjectInfo
        let revision: Int
    }

    /// Lecture à la taille utile, hors du fil principal. La vignette peut être en train d'être réécrite (enregistrement juste
    /// avant le retour à la galerie) : quelques nouveaux essais, puis la lecture simple d'UIKit en dernier recours.
    nonisolated static func load(_ url: URL, size: Int) async -> sending CGImage? {
        let options: [CFString: Any] = [kCGImageSourceCreateThumbnailFromImageAlways: true, kCGImageSourceThumbnailMaxPixelSize: size,
                                        kCGImageSourceShouldCacheImmediately: true]
        for attempt in 0..<4 {
            if attempt > 0 { try? await Task.sleep(for: .milliseconds(350 * attempt)) }
            if Task.isCancelled { return nil }
            if let source = CGImageSourceCreateWithURL(url as CFURL, nil),
               let image = CGImageSourceCreateThumbnailAtIndex(source, 0, options as CFDictionary) { return image }
            if let image = UIImage(contentsOfFile: url.path)?.cgImage { return image }
        }
        return nil
    }

    var body: some View {
        Group {
            if let image {
                Image(decorative: image, scale: 1).resizable().interpolation(.high).aspectRatio(2, contentMode: .fit)
            } else {
                Rectangle().fill(.quaternary).aspectRatio(2, contentMode: .fit)
                    .overlay(Image(systemName: "globe").font(.largeTitle).foregroundStyle(.secondary))
            }
        }
        .overlay(alignment: .bottom) {
            HStack(alignment: .firstTextBaseline) {
                Text(project.name).font(.system(size: 16, weight: .semibold)).lineLimit(1)
                Spacer(minLength: 8)
                Text(project.modified, style: .relative).font(.system(size: 13)).foregroundStyle(.white.opacity(0.75)).lineLimit(1)
            }
            .foregroundStyle(.white)
            .padding(.horizontal, 14)
            .padding(.bottom, 10)
            .padding(.top, 30)
            .background(LinearGradient(colors: [.black.opacity(0), .black.opacity(0.75)], startPoint: .top, endPoint: .bottom))
        }
        .clipShape(RoundedRectangle(cornerRadius: 18))
        .overlay(RoundedRectangle(cornerRadius: 18).strokeBorder(Color.white.opacity(isCurrent ? 0.95 : 0.12), lineWidth: isCurrent ? 3 : 1))
        .contentShape(RoundedRectangle(cornerRadius: 18))
        .task(id: Key(project: project, revision: revision)) {
            let loaded = await Self.load(project.url.appendingPathComponent(ProjectLibrary.thumbnailName), size: isLarge ? 2048 : 900)
            // Une relecture qui échoue ne fait pas disparaître l'image déjà affichée.
            if let loaded { image = loaded }
        }
    }
}

/// Instantanés nommés du projet en cours.
struct SnapshotsSheet: View {
    @Bindable var session: CanvasSession
    @Environment(\.dismiss) private var dismiss
    @State private var snapshots: [ProjectLibrary.Snapshot] = []
    @State private var name = "Instantané"

    var body: some View {
        NavigationStack {
            List {
                Section {
                    HStack {
                        TextField("Nom", text: $name)
                        Button("Créer") {
                            session.createSnapshot(named: name)
                            snapshots = session.listSnapshots()
                        }
                    }
                } footer: {
                    Text("Un instantané garde l'état actuel de tous les calques. Revenir à un instantané remplace la toile et vide l'historique.")
                }
                Section("Instantanés de « \(session.projectName) »") {
                    if snapshots.isEmpty { Text("Aucun instantané").foregroundStyle(.secondary) }
                    ForEach(snapshots) { snapshot in
                        HStack {
                            VStack(alignment: .leading) {
                                Text(snapshot.name)
                                Text(snapshot.date, style: .date).font(.caption).foregroundStyle(.secondary)
                            }
                            Spacer()
                            Button("Revenir") {
                                session.restoreSnapshot(snapshot)
                                dismiss()
                            }
                        }
                    }
                    .onDelete { offsets in
                        for i in offsets { try? CanvasSession.library.deleteSnapshot(snapshots[i]) }
                        snapshots = session.listSnapshots()
                    }
                }
                if let message = session.fileMessage { Text(tr(message)).font(.caption).foregroundStyle(.secondary) }
            }
            .navigationTitle("Instantanés")
            .toolbar { Button("Fermer") { dismiss() } }
            .onAppear { snapshots = session.listSnapshots() }
        }
    }
}
