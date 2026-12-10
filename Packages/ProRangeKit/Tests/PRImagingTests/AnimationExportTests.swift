import AVFoundation
import Foundation
import PRCore
import PRStorage
import XCTest
@testable import PRImaging

final class AnimationExportTests: XCTestCase {
    private var directory: URL!

    override func setUpWithError() throws {
        directory = FileManager.default.temporaryDirectory.appendingPathComponent("animexport-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
    }

    override func tearDownWithError() throws {
        try? FileManager.default.removeItem(at: directory)
    }

    // MARK: - Boîtes MP4

    private func box(_ type: String, _ payload: [UInt8]) -> [UInt8] {
        SphericalMetadata.bigEndian(UInt32(8 + payload.count)) + Array(type.utf8) + payload
    }

    /// MP4 minimal : ftyp, moov (une piste vidéo avec une table stco), puis mdat.
    private func tinyMP4(chunkOffset: UInt32) -> [UInt8] {
        let hdlr = box("hdlr", [0, 0, 0, 0] + [0, 0, 0, 0] + Array("vide".utf8) + [UInt8](repeating: 0, count: 13))
        let stco = box("stco", [0, 0, 0, 0] + SphericalMetadata.bigEndian(1) + SphericalMetadata.bigEndian(chunkOffset))
        let stbl = box("stbl", stco)
        let minf = box("minf", stbl)
        let mdia = box("mdia", hdlr + minf)
        let tkhd = box("tkhd", [UInt8](repeating: 0, count: 84))
        let trak = box("trak", tkhd + mdia)
        let moov = box("moov", box("mvhd", [UInt8](repeating: 0, count: 100)) + trak)
        let ftyp = box("ftyp", Array("isom".utf8) + [0, 0, 2, 0])
        return ftyp + moov + box("mdat", [1, 2, 3, 4])
    }

    func testSphericalBoxGoesIntoTheVideoTrackAndChunkOffsetsFollow() throws {
        // Le morceau de données commence juste après l'en-tête de mdat.
        let probe = tinyMP4(chunkOffset: 0)
        let mdatStart = try SphericalMetadata.boxes(in: probe, from: 0, to: probe.count).first { $0.type == "mdat" }!.payload
        let file = tinyMP4(chunkOffset: UInt32(mdatStart))
        XCTAssertFalse(SphericalMetadata.isSpherical(file))

        let out = try SphericalMetadata.inject(into: file)
        XCTAssertTrue(SphericalMetadata.isSpherical(out))
        XCTAssertEqual(out.count, file.count + SphericalMetadata.box.count)

        // Toutes les tailles se relisent jusqu'au bout, et la boîte est dans trak.
        let top = try SphericalMetadata.boxes(in: out, from: 0, to: out.count)
        XCTAssertEqual(top.map(\.type), ["ftyp", "moov", "mdat"])
        let moov = top[1]
        let trak = try SphericalMetadata.boxes(in: out, from: moov.payload, to: moov.end).first { $0.type == "trak" }!
        let children = try SphericalMetadata.boxes(in: out, from: trak.payload, to: trak.end).map(\.type)
        XCTAssertEqual(children, ["tkhd", "mdia", "uuid"])

        // Le décalage du morceau pointe toujours sur les données de mdat.
        let mdat = top[2]
        let mdia = try SphericalMetadata.boxes(in: out, from: trak.payload, to: trak.end).first { $0.type == "mdia" }!
        let minf = try SphericalMetadata.boxes(in: out, from: mdia.payload, to: mdia.end).first { $0.type == "minf" }!
        let stbl = try SphericalMetadata.boxes(in: out, from: minf.payload, to: minf.end).first { $0.type == "stbl" }!
        let stco = try SphericalMetadata.boxes(in: out, from: stbl.payload, to: stbl.end).first { $0.type == "stco" }!
        XCTAssertEqual(Int(SphericalMetadata.readUInt32(out, stco.payload + 8)), mdat.payload)
        XCTAssertEqual(Array(out[mdat.payload..<(mdat.payload + 4)]), [1, 2, 3, 4])
    }

    func testRejectsFilesWithoutMoov() {
        let junk = box("free", [0, 0, 0, 0])
        XCTAssertThrowsError(try SphericalMetadata.inject(into: junk))
    }

    // MARK: - Exports

    /// Pile de 1024×512 dont le calque change de couleur à chaque image (cellules).
    private func animatedStack() -> (LayerStack, Timeline) {
        let colors: [SIMD4<Float>] = [[1, 0, 0, 1], [0, 1, 0, 1], [0, 0, 1, 1]]
        let layers = colors.enumerated().map { i, c -> TiledLayer in
            let layer = TiledLayer(name: "c\(i)", width: 1024, height: 512)
            layer.fill(c)
            return layer
        }
        var item = StackItem(kind: .layer(layers[0]), name: "anim")
        var animation = ItemAnimation(base: nil)
        animation.cels = layers.enumerated().map { i, layer in Cel(start: i, duration: 1, layer: layer) }
        item.animation = animation
        return (LayerStack(width: 1024, height: 512, items: [item]), Timeline(fps: 12, frameCount: 3))
    }

    func testSequenceWritesOneNumberedFilePerFrame() throws {
        let (stack, timeline) = animatedStack()
        let base = directory.appendingPathComponent("ciel.exr")
        let urls = try AnimationExporter.exportSequence(stack, timeline: timeline, frames: 0...2,
                                                         as: .exr(.half, .zip, includeAlpha: false),
                                                         options: PanoramaExportOptions(paper: nil), to: base)
        XCTAssertEqual(urls.map(\.lastPathComponent), ["ciel_0001.exr", "ciel_0002.exr", "ciel_0003.exr"])
        for (i, url) in urls.enumerated() {
            let image = try EXRReader.read(url)
            let p = image.pixels[100 * image.width + 100]
            let expected: [SIMD3<Float>] = [[1, 0, 0], [0, 1, 0], [0, 0, 1]]
            XCTAssertEqual(SIMD3<Float>(p.x, p.y, p.z), expected[i], "image \(i + 1)")
        }
        // La pile de l'écran n'a pas bougé (l'export travaille sur des copies évaluées).
        XCTAssertEqual(stack.items[0].layer?.name, "c0")

        // Reprise : les fichiers déjà là sont gardés (date inchangée).
        let date = try FileManager.default.attributesOfItem(atPath: urls[0].path)[.modificationDate] as? Date
        _ = try AnimationExporter.exportSequence(stack, timeline: timeline, frames: 0...2,
                                                 as: .exr(.half, .zip, includeAlpha: false),
                                                 options: PanoramaExportOptions(paper: nil), to: base)
        let after = try FileManager.default.attributesOfItem(atPath: urls[0].path)[.modificationDate] as? Date
        XCTAssertEqual(date, after)
    }

    func testVideoIs360AndHasEveryFrame() async throws {
        let (stack, timeline) = animatedStack()
        let url = directory.appendingPathComponent("anim-360.mp4")
        try AnimationExporter.exportVideo(stack, timeline: timeline, frames: 0...2, width: 512, to: url)
        let bytes = try [UInt8](Data(contentsOf: url))
        XCTAssertTrue(SphericalMetadata.isSpherical(bytes))
        let asset = AVURLAsset(url: url)
        let tracks = try await asset.loadTracks(withMediaType: .video)
        XCTAssertEqual(tracks.count, 1)
        let size = try await tracks[0].load(.naturalSize)
        XCTAssertEqual(size.width, 512)
        XCTAssertEqual(size.height, 256)
        let duration = try await asset.load(.duration)
        XCTAssertEqual(duration.seconds, 3.0 / 12.0, accuracy: 0.1)
    }
}
