import AVFoundation
import CoreVideo
import Foundation
import PRCore
import PRStorage

/// Export d'une animation : séquence d'images numérotées (EXR, HDR, PNG… pour Blender, Maya : « Image Sequence »)
/// ou vidéo 360 (MP4 H.264 / HEVC avec les métadonnées sphériques reconnues par YouTube et les casques).
public enum AnimationExporter {
    /// Nom d'une image de séquence : `base_0001.ext` (numérotation à partir de 1, sur 4 chiffres au moins).
    public static func frameURL(base: URL, frame: Int, fileExtension: String) -> URL {
        let name = base.deletingPathExtension().lastPathComponent + "_" + String(format: "%04d", frame + 1)
        return base.deletingLastPathComponent().appendingPathComponent(name).appendingPathExtension(fileExtension)
    }

    /// Exporte les images `frames` une par une (mémoire bornée : une seule image composée à la fois).
    /// `resume` : les images déjà présentes (export interrompu) sont gardées et sautées.
    @discardableResult
    public static func exportSequence(_ stack: LayerStack, timeline: Timeline, frames: ClosedRange<Int>, as format: PanoramaFormat,
                                      options: PanoramaExportOptions = .init(), space: BlendSpace = .perceptual, to base: URL,
                                      resume: Bool = true, progress: @escaping ExportProgress = { _ in true }) throws -> [URL] {
        // Évaluateur propre à l'export : la pile de l'écran et ses caches ne sont pas touchés.
        let evaluator = FrameEvaluator(budgetBytes: 256 << 20)
        var urls: [URL] = []
        let total = Double(frames.count)
        for (i, frame) in frames.enumerated() {
            let url = frameURL(base: base, frame: frame, fileExtension: format.fileExtension)
            urls.append(url)
            if resume, FileManager.default.fileExists(atPath: url.path) {
                guard progress(Double(i + 1) / total) else { throw ExportError.cancelled }
                continue
            }
            let shown = evaluator.evaluatedCopy(of: stack, frame: frame, fps: timeline.fps)
            _ = try PanoramaExporter.export(shown, as: format, options: options, space: space, to: url) { p in
                progress((Double(i) + p) / total)
            }
        }
        return urls
    }

    public enum VideoCodec: String, CaseIterable, Sendable {
        case h264
        case hevc

        public var label: String { self == .h264 ? "H.264 (compatible partout)" : "HEVC (H.265, plus léger)" }
        var avCodec: AVVideoCodecType { self == .h264 ? .h264 : .hevc }
    }

    public enum Failure: Error {
        case writerFailed(String)
    }

    /// Vidéo équirectangulaire 2:1 de `width` pixels de large (puissance de 2, au plus la largeur de la toile),
    /// valeurs d'écran (exposition de `display` plus celle de la ligne de temps, courbe), métadonnées sphériques 360 ajoutées.
    public static func exportVideo(_ stack: LayerStack, timeline: Timeline, frames: ClosedRange<Int>, width requested: Int,
                                   codec: VideoCodec = .h264, display: DisplayTransform = DisplayTransform(),
                                   paper: SIMD3<Float>? = [1, 1, 1], space: BlendSpace = .perceptual, to url: URL,
                                   progress: @escaping ExportProgress = { _ in true }) throws {
        let downscale = downscaleFor(stack: stack, width: requested)
        let width = stack.width / downscale
        let height = stack.height / downscale
        let evaluator = FrameEvaluator(budgetBytes: 256 << 20)
        let frameList = Array(frames)
        try writeVideo(to: url, width: width, height: height, fps: timeline.fps, codec: codec, frameCount: frameList.count,
                       spherical: true, progress: progress) { i, pixels, rowBytes in
            let frame = frameList[i]
            var shownDisplay = display
            shownDisplay.exposure += timeline.exposureOffset(at: frame)
            let shown = evaluator.evaluatedCopy(of: stack, frame: frame, fps: timeline.fps)
            let source = LayerRowSource(stack: shown, downscale: downscale, paper: paper, space: space)
            var y = 0
            while y < height {
                let count = min(64, height - y)
                let rows = source.rows(y, count)
                for r in 0..<count {
                    writeRow(rows, offset: r * width, count: width, display: shownDisplay, into: pixels + (y + r) * rowBytes)
                }
                y += count
            }
        }
    }

    /// Vidéo plate (16:9 par exemple) qui suit le trajet de caméra de la ligne de temps dans le panorama animé.
    /// Le panorama de chaque image est composé à la définition utile (au plus 4 096 px de large), puis projeté.
    public static func exportCameraVideo(_ stack: LayerStack, timeline: Timeline, frames: ClosedRange<Int>,
                                         width: Int, height: Int, codec: VideoCodec = .h264,
                                         display: DisplayTransform = DisplayTransform(), paper: SIMD3<Float>? = [1, 1, 1],
                                         space: BlendSpace = .perceptual, to url: URL,
                                         progress: @escaping ExportProgress = { _ in true }) throws {
        // Définition du panorama : un pixel de sortie ≈ un texel pour le champ le plus étroit du trajet.
        let narrowest = timeline.camera?.keys.map(\.value.fov).min() ?? 90
        let aspect = Double(width) / Double(height)
        let horizontal: Double = 2 * atan(tan(Swift.max(5, narrowest) * .pi / 360) * aspect) * 180 / .pi
        let wanted = Int(Double(width) * 360 / Swift.max(10, horizontal))
        let downscale = downscaleFor(stack: stack, width: Swift.min(4096, wanted))
        let sourceWidth = stack.width / downscale
        let sourceHeight = stack.height / downscale
        let evaluator = FrameEvaluator(budgetBytes: 256 << 20)
        let frameList = Array(frames)
        try writeVideo(to: url, width: width, height: height, fps: timeline.fps, codec: codec, frameCount: frameList.count,
                       spherical: false, progress: progress) { i, pixels, rowBytes in
            let frame = frameList[i]
            var shownDisplay = display
            shownDisplay.exposure += timeline.exposureOffset(at: frame)
            let shown = evaluator.evaluatedCopy(of: stack, frame: frame, fps: timeline.fps)
            let source = LayerRowSource(stack: shown, downscale: downscale, paper: paper, space: space)
            var panorama: [SIMD4<Float>] = []
            panorama.reserveCapacity(sourceWidth * sourceHeight)
            var y = 0
            while y < sourceHeight {
                let count = min(64, sourceHeight - y)
                panorama.append(contentsOf: source.rows(y, count))
                y += count
            }
            let view = CameraProjection.render(panorama, sourceWidth: sourceWidth, camera: timeline.cameraKey(at: frame),
                                               width: width, height: height)
            for row in 0..<height {
                writeRow(view, offset: row * width, count: width, display: shownDisplay, into: pixels + row * rowBytes)
            }
        }
    }

    /// Réduction (puissance de 2, au plus une tuile) pour qu'un panorama fasse au moins `width` pixels de large.
    static func downscaleFor(stack: LayerStack, width requested: Int) -> Int {
        var downscale = 1
        while stack.width / (downscale * 2) >= requested, downscale * 2 <= TileSize.side { downscale *= 2 }
        return downscale
    }

    /// Une ligne de pixels linéaires prémultipliés → BGRA 8 bits d'écran, composée sur noir (vidéo opaque).
    private static func writeRow(_ values: [SIMD4<Float>], offset: Int, count: Int, display: DisplayTransform,
                                 into row: UnsafeMutablePointer<UInt8>) {
        for x in 0..<count {
            let c = display.encode(values[offset + x])
            let o = x * 4
            row[o] = encode8(c.z * c.w)
            row[o + 1] = encode8(c.y * c.w)
            row[o + 2] = encode8(c.x * c.w)
            row[o + 3] = 255
        }
    }

    /// Écrit `frameCount` images de `width` × `height` (BGRA remplies par `fill`) dans un MP4, métadonnées 360 si `spherical`.
    private static func writeVideo(to url: URL, width: Int, height: Int, fps: Int, codec: VideoCodec, frameCount: Int,
                                   spherical: Bool, progress: ExportProgress,
                                   fill: (Int, UnsafeMutablePointer<UInt8>, Int) throws -> Void) throws {
        let fm = FileManager.default
        if fm.fileExists(atPath: url.path) { try fm.removeItem(at: url) }
        let writer = try AVAssetWriter(outputURL: url, fileType: .mp4)
        let input = AVAssetWriterInput(mediaType: .video, outputSettings: [
            AVVideoCodecKey: codec.avCodec,
            AVVideoWidthKey: width,
            AVVideoHeightKey: height,
            AVVideoCompressionPropertiesKey: [AVVideoAverageBitRateKey: max(8_000_000, width * height * fps / 6)],
        ])
        input.expectsMediaDataInRealTime = false
        let adaptor = AVAssetWriterInputPixelBufferAdaptor(assetWriterInput: input, sourcePixelBufferAttributes: [
            kCVPixelBufferPixelFormatTypeKey as String: kCVPixelFormatType_32BGRA,
            kCVPixelBufferWidthKey as String: width,
            kCVPixelBufferHeightKey as String: height,
        ])
        guard writer.canAdd(input) else { throw Failure.writerFailed("entrée vidéo refusée") }
        writer.add(input)
        guard writer.startWriting() else { throw Failure.writerFailed(writer.error.map { "\($0)" } ?? "démarrage") }
        writer.startSession(atSourceTime: .zero)
        var completed = false
        defer {
            if !completed {
                writer.cancelWriting()
                try? fm.removeItem(at: url)
            }
        }
        for i in 0..<frameCount {
            var created: CVPixelBuffer?
            if let pool = adaptor.pixelBufferPool {
                CVPixelBufferPoolCreatePixelBuffer(nil, pool, &created)
            } else {
                CVPixelBufferCreate(nil, width, height, kCVPixelFormatType_32BGRA, nil, &created)
            }
            guard let buffer = created else { throw Failure.writerFailed("tampon d'image") }
            CVPixelBufferLockBaseAddress(buffer, [])
            if let base = CVPixelBufferGetBaseAddress(buffer) {
                let rowBytes = CVPixelBufferGetBytesPerRow(buffer)
                do {
                    try fill(i, base.assumingMemoryBound(to: UInt8.self), rowBytes)
                } catch {
                    CVPixelBufferUnlockBaseAddress(buffer, [])
                    throw error
                }
            }
            CVPixelBufferUnlockBaseAddress(buffer, [])
            while !input.isReadyForMoreMediaData { Thread.sleep(forTimeInterval: 0.002) }
            guard adaptor.append(buffer, withPresentationTime: CMTime(value: Int64(i), timescale: CMTimeScale(fps))) else {
                throw Failure.writerFailed(writer.error.map { "\($0)" } ?? "ajout d'image")
            }
            guard progress(Double(i + 1) / Double(frameCount) * 0.98) else { throw ExportError.cancelled }
        }
        input.markAsFinished()
        let done = DispatchSemaphore(value: 0)
        writer.finishWriting { done.signal() }
        done.wait()
        guard writer.status == .completed else { throw Failure.writerFailed(writer.error.map { "\($0)" } ?? "finalisation") }
        if spherical { try SphericalMetadata.inject(into: url) }
        completed = true
        _ = progress(1)
    }

    private static func encode8(_ v: Float) -> UInt8 { UInt8(min(255, max(0, v * 255 + 0.5))) }
}

/// Métadonnées sphériques (Spherical Video V1, boîte `uuid` XML dans la piste vidéo) : la vidéo est lue en 360.
public enum SphericalMetadata {
    public enum Failure: Error, Equatable {
        case invalidFile
        case noVideoTrack
    }

    static let uuid: [UInt8] = [0xFF, 0xCC, 0x82, 0x63, 0xF8, 0x55, 0x4A, 0x93, 0x88, 0x14, 0x58, 0x7A, 0x02, 0x52, 0x1F, 0xDD]

    static let xml = """
    <?xml version="1.0"?><rdf:SphericalVideo xmlns:rdf="http://www.w3.org/1999/02/22-rdf-syntax-ns#" \
    xmlns:GSpherical="http://ns.google.com/videos/1.0/spherical/"><GSpherical:Spherical>true</GSpherical:Spherical>\
    <GSpherical:Stitched>true</GSpherical:Stitched><GSpherical:StitchingSoftware>ProRange Creator</GSpherical:StitchingSoftware>\
    <GSpherical:ProjectionType>equirectangular</GSpherical:ProjectionType></rdf:SphericalVideo>
    """

    /// La boîte à insérer.
    static var box: [UInt8] {
        let payload = Array(xml.utf8)
        let size = UInt32(8 + uuid.count + payload.count)
        return bigEndian(size) + Array("uuid".utf8) + uuid + payload
    }

    public static func inject(into url: URL) throws {
        let data = try Data(contentsOf: url)
        let result = try inject(into: [UInt8](data))
        try Data(result).write(to: url, options: .atomic)
    }

    /// Ajoute la boîte à la fin de la première piste vidéo ; si `moov` précède `mdat`, les décalages des morceaux
    /// (`stco`, `co64`) sont corrigés de la taille ajoutée.
    public static func inject(into file: [UInt8]) throws -> [UInt8] {
        let top = try boxes(in: file, from: 0, to: file.count)
        guard let moov = top.first(where: { $0.type == "moov" }) else { throw Failure.invalidFile }
        let mdatAfterMoov = top.contains { $0.type == "mdat" && $0.start > moov.start }
        let traks = try boxes(in: file, from: moov.payload, to: moov.end).filter { $0.type == "trak" }
        guard let trak = traks.first(where: { isVideo(file, $0) }) ?? traks.first else { throw Failure.noVideoTrack }
        let insert = box
        let delta = insert.count
        var out = file
        out.insert(contentsOf: insert, at: trak.end)
        // Tailles des boîtes englobantes (trak et moov ; tailles 32 bits).
        try grow(&out, at: trak.start, by: delta)
        try grow(&out, at: moov.start, by: delta)
        if mdatAfterMoov {
            // Les données ont glissé de `delta` : décalages des morceaux de toutes les pistes à corriger.
            let newMoovEnd = moov.end + delta
            try patchOffsets(&out, from: moov.payload, to: newMoovEnd, delta: delta)
        }
        return out
    }

    struct Box {
        var type: String
        var start: Int
        var payload: Int
        var end: Int
    }

    static func boxes(in file: [UInt8], from start: Int, to end: Int) throws -> [Box] {
        var result: [Box] = []
        var p = start
        while p + 8 <= end {
            var size = Int(readUInt32(file, p))
            let type = String(decoding: file[(p + 4)..<(p + 8)], as: UTF8.self)
            var header = 8
            if size == 1 {
                guard p + 16 <= end else { throw Failure.invalidFile }
                size = Int(readUInt64(file, p + 8))
                header = 16
            } else if size == 0 {
                size = end - p
            }
            guard size >= header, p + size <= end else { throw Failure.invalidFile }
            result.append(Box(type: type, start: p, payload: p + header, end: p + size))
            p += size
        }
        return result
    }

    private static func isVideo(_ file: [UInt8], _ trak: Box) -> Bool {
        guard let mdia = try? boxes(in: file, from: trak.payload, to: trak.end).first(where: { $0.type == "mdia" }),
              let hdlr = try? boxes(in: file, from: mdia.payload, to: mdia.end).first(where: { $0.type == "hdlr" }),
              hdlr.payload + 12 <= hdlr.end else { return false }
        // hdlr : version/drapeaux (4), pre_defined (4), handler_type (4).
        return String(decoding: file[(hdlr.payload + 8)..<(hdlr.payload + 12)], as: UTF8.self) == "vide"
    }

    private static func grow(_ file: inout [UInt8], at start: Int, by delta: Int) throws {
        let size = Int(readUInt32(file, start))
        if size == 1 {
            let large = readUInt64(file, start + 8) + UInt64(delta)
            file.replaceSubrange((start + 8)..<(start + 16), with: bigEndian64(large))
        } else {
            guard size + delta <= Int(UInt32.max) else { throw Failure.invalidFile }
            file.replaceSubrange(start..<(start + 4), with: bigEndian(UInt32(size + delta)))
        }
    }

    private static let containers: Set<String> = ["moov", "trak", "mdia", "minf", "stbl", "edts"]

    private static func patchOffsets(_ file: inout [UInt8], from start: Int, to end: Int, delta: Int) throws {
        for child in try boxes(in: file, from: start, to: end) {
            if containers.contains(child.type) {
                try patchOffsets(&file, from: child.payload, to: child.end, delta: delta)
            } else if child.type == "stco" {
                let count = Int(readUInt32(file, child.payload + 4))
                for i in 0..<count {
                    let o = child.payload + 8 + i * 4
                    file.replaceSubrange(o..<(o + 4), with: bigEndian(readUInt32(file, o) &+ UInt32(delta)))
                }
            } else if child.type == "co64" {
                let count = Int(readUInt32(file, child.payload + 4))
                for i in 0..<count {
                    let o = child.payload + 8 + i * 8
                    file.replaceSubrange(o..<(o + 8), with: bigEndian64(readUInt64(file, o) &+ UInt64(delta)))
                }
            }
        }
    }

    static func readUInt32(_ b: [UInt8], _ o: Int) -> UInt32 {
        (UInt32(b[o]) << 24) | (UInt32(b[o + 1]) << 16) | (UInt32(b[o + 2]) << 8) | UInt32(b[o + 3])
    }

    static func readUInt64(_ b: [UInt8], _ o: Int) -> UInt64 {
        (UInt64(readUInt32(b, o)) << 32) | UInt64(readUInt32(b, o + 4))
    }

    static func bigEndian(_ v: UInt32) -> [UInt8] {
        [UInt8(v >> 24), UInt8((v >> 16) & 0xFF), UInt8((v >> 8) & 0xFF), UInt8(v & 0xFF)]
    }

    static func bigEndian64(_ v: UInt64) -> [UInt8] {
        bigEndian(UInt32(v >> 32)) + bigEndian(UInt32(v & 0xFFFF_FFFF))
    }

    /// Vrai si le fichier porte déjà la boîte sphérique (vérification, tests).
    public static func isSpherical(_ file: [UInt8]) -> Bool {
        let marker = Array("uuid".utf8) + uuid
        guard file.count >= marker.count else { return false }
        for i in 0...(file.count - marker.count) where file[i] == marker[0] {
            if Array(file[i..<(i + marker.count)]) == marker { return true }
        }
        return false
    }
}
