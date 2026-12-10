import PRCore
import PREngine
import SceneKit
import SwiftUI
import UIKit
import UniformTypeIdentifiers

/// Aperçu sur un modèle 3D : le panorama en cours éclaire (et entoure) un modèle d'essai ou un modèle importé
/// (USDZ, OBJ, SCN, DAE), rendu par SceneKit en PBR. Le panorama est passé en flottant : le soleil garde sa force.
@MainActor
final class ModelPreviewStore {
    let scene = SCNScene()
    let pivot = SCNNode()
    let cameraNode = SCNNode()
    private(set) var modelName = "Modèle d'essai"

    init() {
        scene.rootNode.addChildNode(pivot)
        let camera = SCNCamera()
        camera.wantsHDR = true
        camera.wantsExposureAdaptation = false
        camera.fieldOfView = 40
        camera.zNear = 0.01
        cameraNode.camera = camera
        cameraNode.position = SCNVector3(0, 0.25, 3.2)
        cameraNode.look(at: SCNVector3(0, 0, 0))
        scene.rootNode.addChildNode(cameraNode)
        showSampleModel()
    }

    /// Modèle d'essai : chrome, plastique gris, métal doré rugueux et céramique blanche.
    func showSampleModel() {
        pivot.childNodes.forEach { $0.removeFromParentNode() }
        func material(_ color: UIColor, metalness: CGFloat, roughness: CGFloat) -> SCNMaterial {
            let m = SCNMaterial()
            m.lightingModel = .physicallyBased
            m.diffuse.contents = color
            m.metalness.contents = metalness
            m.roughness.contents = roughness
            return m
        }
        let chrome = SCNNode(geometry: SCNSphere(radius: 0.38))
        chrome.geometry?.firstMaterial = material(.white, metalness: 1, roughness: 0.04)
        chrome.position = SCNVector3(-0.85, 0.45, 0)
        let plastic = SCNNode(geometry: SCNSphere(radius: 0.38))
        plastic.geometry?.firstMaterial = material(UIColor(white: 0.46, alpha: 1), metalness: 0, roughness: 0.45)
        plastic.position = SCNVector3(0, 0.45, 0)
        let gold = SCNNode(geometry: SCNTorus(ringRadius: 0.3, pipeRadius: 0.11))
        gold.geometry?.firstMaterial = material(UIColor(red: 1, green: 0.78, blue: 0.34, alpha: 1), metalness: 1, roughness: 0.3)
        gold.position = SCNVector3(0.85, 0.45, 0)
        gold.eulerAngles = SCNVector3(Float.pi / 2.6, 0, 0)
        let clay = SCNNode(geometry: SCNBox(width: 2.6, height: 0.5, length: 0.9, chamferRadius: 0.08))
        clay.geometry?.firstMaterial = material(UIColor(white: 0.8, alpha: 1), metalness: 0, roughness: 0.9)
        clay.position = SCNVector3(0, -0.25, 0)
        for node in [chrome, plastic, gold, clay] { pivot.addChildNode(node) }
        modelName = "Modèle d'essai"
    }

    /// Charge un modèle et le met à l'échelle (2 unités de large) au centre. Lance une erreur si le fichier est illisible.
    func load(_ url: URL) throws {
        let loaded = try SCNScene(url: url, options: [.checkConsistency: true])
        let holder = SCNNode()
        for child in loaded.rootNode.childNodes { holder.addChildNode(child) }
        let (low, high) = holder.boundingBox
        let size = Swift.max(high.x - low.x, Swift.max(high.y - low.y, high.z - low.z))
        guard size > 0 else { throw CocoaError(.fileReadCorruptFile) }
        let scale = 2 / size
        holder.scale = SCNVector3(scale, scale, scale)
        holder.position = SCNVector3(-(low.x + high.x) / 2 * scale, -(low.y + high.y) / 2 * scale, -(low.z + high.z) / 2 * scale)
        // Les matériaux non PBR passent en PBR pour réagir à l'environnement comme dans Blender.
        holder.enumerateHierarchy { node, _ in
            for m in node.geometry?.materials ?? [] where m.lightingModel != .physicallyBased {
                m.lightingModel = .physicallyBased
                if m.roughness.contents == nil { m.roughness.contents = 0.5 }
            }
        }
        pivot.childNodes.forEach { $0.removeFromParentNode() }
        pivot.addChildNode(holder)
        modelName = url.deletingPathExtension().lastPathComponent
    }

    /// Image flottante (RGBA 32 bits, linéaire) du panorama, pour l'éclairage et le fond de SceneKit.
    static func environmentImage(_ pixels: [SIMD3<Float>], width: Int, height: Int) -> CGImage? {
        guard pixels.count == width * height,
              let space = CGColorSpace(name: CGColorSpace.extendedLinearSRGB) else { return nil }
        var floats = [Float](repeating: 1, count: width * height * 4)
        for i in 0..<pixels.count {
            floats[i * 4] = pixels[i].x
            floats[i * 4 + 1] = pixels[i].y
            floats[i * 4 + 2] = pixels[i].z
        }
        let data = floats.withUnsafeBufferPointer { Data(buffer: $0) }
        guard let provider = CGDataProvider(data: data as CFData) else { return nil }
        let info = CGBitmapInfo(rawValue: CGImageAlphaInfo.noneSkipLast.rawValue | CGBitmapInfo.floatComponents.rawValue
            | CGBitmapInfo.byteOrder32Little.rawValue)
        return CGImage(width: width, height: height, bitsPerComponent: 32, bitsPerPixel: 128, bytesPerRow: width * 16,
                       space: space, bitmapInfo: info, provider: provider, decode: nil, shouldInterpolate: true,
                       intent: .defaultIntent)
    }
}

extension CanvasSession {
    /// Recalcule l'environnement du modèle 3D d'après le panorama affiché (1 024 × 512, en flottant).
    func refreshModelEnvironment() {
        guard showModelPreview, let canvas, let renderer,
              let pixels = try? canvas.environment(renderer: renderer, width: 1024) else { return }
        guard let image = ModelPreviewStore.environmentImage(pixels, width: 1024, height: 512) else { return }
        let scene = modelPreview.scene
        scene.lightingEnvironment.contents = image
        scene.lightingEnvironment.intensity = 1
        scene.background.contents = modelBackground ? image : UIColor(white: 0.08, alpha: 1)
        modelPreviewRevision += 1
    }

    /// Recalcule l'environnement un peu après la dernière opération (une seule fois pour une rafale).
    func scheduleModelRefresh() {
        guard showModelPreview else { return }
        modelTask?.cancel()
        modelTask = Task { [weak self] in
            try? await Task.sleep(for: .milliseconds(400))
            guard !Task.isCancelled, let self else { return }
            self.refreshModelEnvironment()
        }
    }

    func importModel(_ url: URL) {
        let access = url.startAccessingSecurityScopedResource()
        defer { if access { url.stopAccessingSecurityScopedResource() } }
        do {
            try modelPreview.load(url)
            modelPreviewRevision += 1
        } catch {
            showToast("Modèle illisible : formats acceptés USDZ, OBJ, SCN, DAE")
        }
    }
}

/// Vue SceneKit de l'aperçu (HDR, exposition de l'app, caméra libre).
struct ModelSceneView: UIViewRepresentable {
    let store: ModelPreviewStore
    var exposure: Double
    var revision: Int

    func makeUIView(context: Context) -> SCNView {
        let view = SCNView()
        view.scene = store.scene
        view.pointOfView = store.cameraNode
        view.allowsCameraControl = true
        view.antialiasingMode = .multisampling4X
        view.backgroundColor = .black
        view.rendersContinuously = false
        return view
    }

    func updateUIView(_ view: SCNView, context: Context) {
        store.cameraNode.camera?.exposureOffset = CGFloat(exposure)
        _ = revision
        view.setNeedsDisplay()
    }
}

/// Fenêtre flottante « Aperçu 3D ».
struct ModelPreviewPanel: View {
    @Bindable var session: CanvasSession
    @State private var offset = CGSize.zero
    @State private var dragStart: CGSize?
    @State private var importing = false
    @State private var turn = 0.0

    private static var modelTypes: [UTType] {
        var types: [UTType] = [.usdz, .usd, .sceneKitScene]
        for ext in ["obj", "dae", "usda", "usdc"] {
            if let type = UTType(filenameExtension: ext) { types.append(type) }
        }
        return types
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            FloatingHeader(title: "Aperçu 3D", offset: $offset, dragStart: $dragStart,
                           trailing: AnyView(Button { session.refreshModelEnvironment() } label: { Image(systemName: "arrow.clockwise") })) {
                session.showModelPreview = false
            }
            ModelSceneView(store: session.modelPreview, exposure: session.exposure, revision: session.modelPreviewRevision)
                .frame(width: 420, height: 300)
            VStack(alignment: .leading, spacing: 8) {
                HStack {
                    Text("Tourner").frame(width: 70, alignment: .leading)
                    Slider(value: $turn, in: -180...180)
                        .onChange(of: turn) { _, value in
                            session.modelPreview.pivot.eulerAngles.y = Float(value * .pi / 180)
                            session.modelPreviewRevision += 1
                        }
                }
                Toggle("Panorama en fond", isOn: Binding(get: { session.modelBackground }, set: {
                    session.modelBackground = $0
                    session.refreshModelEnvironment()
                }))
                HStack {
                    Button("Importer un modèle…", systemImage: "cube") { importing = true }
                    Spacer()
                    Button("Modèle d'essai") {
                        session.modelPreview.showSampleModel()
                        session.modelPreviewRevision += 1
                    }
                }
                Text("Glisse pour tourner autour, pince pour zoomer. Éclairage PBR par le panorama en flottant (comme Cycles ou Eevee).")
                    .font(.caption).foregroundStyle(.white.opacity(0.6))
            }
            .font(.system(size: 14))
            .foregroundStyle(.white.opacity(0.9))
            .padding(12)
        }
        .frame(width: 420)
        .background(RoundedRectangle(cornerRadius: 12).fill(Color(white: 0.12)))
        .clipShape(RoundedRectangle(cornerRadius: 12))
        .overlay(RoundedRectangle(cornerRadius: 12).stroke(Color.white.opacity(0.25)))
        .shadow(radius: 8)
        .offset(offset)
        .onAppear { session.refreshModelEnvironment() }
        .onChange(of: session.layersVersion) { _, _ in session.scheduleModelRefresh() }
        .fileImporter(isPresented: $importing, allowedContentTypes: Self.modelTypes) { result in
            if case let .success(url) = result { session.importModel(url) }
        }
    }
}
