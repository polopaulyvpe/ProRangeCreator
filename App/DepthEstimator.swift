import CoreML
import CoreVideo
import PRCore
import PRImaging

/// Estime, d'après une seule photo du scan, ce qui est devant et ce qui est derrière (Depth Anything V2 Small, converti par
/// Apple pour Core ML, licence Apache 2.0). Le modèle mesure, il n'invente aucune image ; tout se passe sur l'iPad.
/// Le fichier est téléchargé et compilé par la CI (scripts/depth-model.sh) : sans lui, le scan marche avec une distance commune.
final class DepthEstimator {
    private let model: MLModel
    private let inputName: String
    private let outputName: String
    private let width: Int
    private let height: Int

    init?() {
        guard let url = Bundle.main.url(forResource: "DepthAnythingV2SmallF16P8", withExtension: "mlmodelc") else { return nil }
        let configuration = MLModelConfiguration()
        // Le GPU reste à la caméra et au suivi.
        configuration.computeUnits = .cpuAndNeuralEngine
        guard let model = try? MLModel(contentsOf: url, configuration: configuration),
              let input = model.modelDescription.inputDescriptionsByName.first(where: { $0.value.type == .image }),
              let size = input.value.imageConstraint, size.pixelsWide > 1, size.pixelsHigh > 1,
              let output = model.modelDescription.outputDescriptionsByName.first else { return nil }
        self.model = model
        inputName = input.key
        outputName = output.key
        width = size.pixelsWide
        height = size.pixelsHigh
    }

    /// Estimation (plus grande pour ce qui est proche), à moitié de la finesse du modèle, dans le sens de la photo.
    func estimate(_ photo: ScanPhoto) -> (values: [Float], width: Int, height: Int)? {
        let upright = ScanUpright(photo.pose)
        guard let input = picture(photo.image, upright),
              let provider = try? MLDictionaryFeatureProvider(dictionary: [inputName: MLFeatureValue(pixelBuffer: input)]),
              let result = try? model.prediction(from: provider),
              let buffer = result.featureValue(for: outputName)?.imageBufferValue,
              let depth = read(buffer) else { return nil }
        let columns = width / 2, rows = height / 2
        var values = [Float](repeating: 0, count: columns * rows)
        for y in 0..<rows {
            for x in 0..<columns {
                let p = upright.upright((Double(x) + 0.5) / Double(columns), (Double(y) + 0.5) / Double(rows))
                let px = min(depth.width - 1, max(0, Int(p.x * Double(depth.width))))
                let py = min(depth.height - 1, max(0, Int(p.y * Double(depth.height))))
                values[y * columns + x] = depth.values[py * depth.width + px]
            }
        }
        return (values, columns, rows)
    }

    /// La photo remise debout, à la taille attendue par le modèle.
    private func picture(_ image: ImportedImage, _ upright: ScanUpright) -> CVPixelBuffer? {
        var made: CVPixelBuffer?
        let attributes = [kCVPixelBufferIOSurfacePropertiesKey: [:] as CFDictionary] as CFDictionary
        guard CVPixelBufferCreate(nil, width, height, kCVPixelFormatType_32BGRA, attributes, &made) == kCVReturnSuccess, let buffer = made else { return nil }
        CVPixelBufferLockBaseAddress(buffer, [])
        defer { CVPixelBufferUnlockBaseAddress(buffer, []) }
        guard let base = CVPixelBufferGetBaseAddress(buffer) else { return nil }
        let rowBytes = CVPixelBufferGetBytesPerRow(buffer)
        for y in 0..<height {
            let row = base.advanced(by: y * rowBytes).assumingMemoryBound(to: UInt8.self)
            for x in 0..<width {
                let p = upright.photo((Double(x) + 0.5) / Double(width), (Double(y) + 0.5) / Double(height))
                let px = min(image.width - 1, max(0, Int(p.x * Double(image.width))))
                let py = min(image.height - 1, max(0, Int(p.y * Double(image.height))))
                let c = image.pixels[py * image.width + px]
                row[x * 4] = ColorTransfer.encode8(c.z)
                row[x * 4 + 1] = ColorTransfer.encode8(c.y)
                row[x * 4 + 2] = ColorTransfer.encode8(c.x)
                row[x * 4 + 3] = 255
            }
        }
        return buffer
    }

    private func read(_ buffer: CVPixelBuffer) -> (values: [Float], width: Int, height: Int)? {
        CVPixelBufferLockBaseAddress(buffer, .readOnly)
        defer { CVPixelBufferUnlockBaseAddress(buffer, .readOnly) }
        guard let base = CVPixelBufferGetBaseAddress(buffer) else { return nil }
        let w = CVPixelBufferGetWidth(buffer), h = CVPixelBufferGetHeight(buffer), rowBytes = CVPixelBufferGetBytesPerRow(buffer)
        var values = [Float](repeating: 0, count: w * h)
        for y in 0..<h {
            let row = base.advanced(by: y * rowBytes)
            switch CVPixelBufferGetPixelFormatType(buffer) {
            case kCVPixelFormatType_OneComponent16Half:
                let line = row.assumingMemoryBound(to: Float16.self)
                for x in 0..<w { values[y * w + x] = Float(line[x]) }
            case kCVPixelFormatType_OneComponent32Float:
                let line = row.assumingMemoryBound(to: Float.self)
                for x in 0..<w { values[y * w + x] = line[x] }
            case kCVPixelFormatType_OneComponent8:
                let line = row.assumingMemoryBound(to: UInt8.self)
                for x in 0..<w { values[y * w + x] = Float(line[x]) / 255 }
            default:
                return nil
            }
        }
        return values.allSatisfy(\.isFinite) ? (values, w, h) : nil
    }
}
