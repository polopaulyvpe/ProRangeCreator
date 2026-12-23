import CoreGraphics
import Foundation
import ImageIO
import PRCore
import simd

/// Conversion à l'import (Paul, 2026-12-23 : « ProRange Creator ne gère toujours pas bien les .hdri et .dds, je veux qu'à
/// l'import tu les convertisses en .jpg ou .png »). Un fichier Radiance (.hdr, .hdri), DDS ou PFM est converti en PNG 8 bits
/// sRGB, puis lu comme n'importe quel PNG : on peint dessus comme sur une photo, sans valeurs au-delà du blanc.
/// - Image HDR (des valeurs nettement au-delà de 1) : exposition automatique (moyenne géométrique de la luminance ramenée
///   au gris moyen, 18 %), puis courbe ACES, qui garde du détail dans le ciel et les lampes au lieu de les écrêter.
/// - Image déjà dans [0, 1] (la plupart des DDS) : seulement encodée, sans changer ses couleurs.
/// Les EXR restent en HDR. Les lecteurs (`ImageDecoder`) gardent, eux, les valeurs telles quelles.
public enum ImportConversion {
    /// Images prêtes à importer, et ce qui a été fait.
    public struct Decoded: Sendable {
        public var images: [ImportedImage]
        /// Format converti en PNG (« HDR », « DDS », « PFM ») ; nil si l'image est lue telle quelle.
        public var format: String?
        /// L'image avait des valeurs au-delà du blanc (exposition automatique et courbe appliquées).
        public var wasHDR: Bool
        /// Exposition appliquée, en EV (0 sans HDR).
        public var exposure: Double
    }

    /// Fichier choisi dans Fichiers (un cubemap DDS donne six faces).
    public static func decode(_ url: URL) throws -> Decoded {
        let data = try Data(contentsOf: url, options: .mappedIfSafe)
        guard let format = convertedFormat(of: data) else {
            return Decoded(images: try ImageDecoder.decodeAll(url), format: nil, wasHDR: false, exposure: 0)
        }
        return try converted(data, format: format)
    }

    /// Données en mémoire (presse-papiers, Photos, glisser-déposer).
    public static func decode(data: Data) throws -> Decoded {
        guard let format = convertedFormat(of: data) else {
            return Decoded(images: [try ImageDecoder.decode(data: data)], format: nil, wasHDR: false, exposure: 0)
        }
        return try converted(data, format: format)
    }

    /// Format converti à l'import, reconnu à son contenu ; nil pour les autres.
    static func convertedFormat(of data: Data) -> String? {
        if DDSReader.isDDS(data) { return "DDS" }
        if RadianceReader.isRadiance(data) { return "HDR" }
        if PFMReader.isPFM(data) { return "PFM" }
        return nil
    }

    private static func converted(_ data: Data, format: String) throws -> Decoded {
        guard let raw = try ImageDecoder.decodeOwn(data), !raw.isEmpty else { throw ImageDecoder.Failure.unreadable }
        let (exposure, hdr) = autoExposure(raw)
        let transform = DisplayTransform(exposure: exposure, toneMapping: hdr ? .aces : .clip)
        var images: [ImportedImage] = []
        images.reserveCapacity(raw.count)
        for image in raw {
            images.append(try ImageDecoder.decode(data: png(image, transform: transform)))
        }
        return Decoded(images: images, format: format, wasHDR: hdr, exposure: exposure)
    }

    /// Exposition (EV) et présence de HDR, communes à toutes les faces d'un cubemap.
    /// HDR : au moins un pixel sur mille au-delà de 1,05, ou un seul au-delà de 4 (un soleil de quelques pixels).
    static func autoExposure(_ images: [ImportedImage]) -> (ev: Double, hdr: Bool) {
        var over = 0, total = 0
        var brightest: Float = 0
        var sum = 0.0, count = 0
        for image in images {
            let step = Swift.max(1, image.pixels.count / 1_000_000)
            for (i, p) in image.pixels.enumerated() where p.w > 1e-3 {
                let peak = Swift.max(p.x, Swift.max(p.y, p.z)) / p.w
                guard peak.isFinite else { continue }
                total += 1
                if peak > 1.05 { over += 1 }
                brightest = Swift.max(brightest, peak)
                if i % step == 0 {
                    let luminance = (0.2126 * p.x + 0.7152 * p.y + 0.0722 * p.z) / p.w
                    sum += log(Double(Swift.max(luminance, 1e-4)))
                    count += 1
                }
            }
        }
        let hdr = total > 0 && (over * 1000 > total || brightest > 4)
        guard hdr, count > 0 else { return (0, hdr) }
        let mean = exp(sum / Double(count))
        return (Swift.min(6, Swift.max(-6, log2(0.18 / mean))), true)
    }

    /// PNG 8 bits sRGB (alpha droit) de l'image passée par `transform`.
    static func png(_ image: ImportedImage, transform: DisplayTransform) throws -> Data {
        let width = image.width, height = image.height
        guard width > 0, height > 0 else { throw ImageDecoder.Failure.unreadable }
        var bytes = [UInt8](repeating: 0, count: width * height * 4)
        let pixels = image.pixels
        bytes.withUnsafeMutableBufferPointer { raw in
            let out = SharedBytes(base: raw)
            DispatchQueue.concurrentPerform(iterations: height) { y in
                for x in 0..<width {
                    let e = transform.encode(pixels[y * width + x])
                    let i = (y * width + x) * 4
                    for k in 0..<4 {
                        let v = e[k].isFinite ? Swift.min(1, Swift.max(0, e[k])) : 0
                        out.base[i + k] = UInt8(v * 255 + 0.5)
                    }
                }
            }
        }
        guard let provider = CGDataProvider(data: Data(bytes) as CFData),
              let space = CGColorSpace(name: CGColorSpace.sRGB),
              let picture = CGImage(width: width, height: height, bitsPerComponent: 8, bitsPerPixel: 32, bytesPerRow: width * 4,
                                    space: space, bitmapInfo: CGBitmapInfo(rawValue: CGImageAlphaInfo.last.rawValue),
                                    provider: provider, decode: nil, shouldInterpolate: false, intent: .defaultIntent)
        else { throw ImageDecoder.Failure.unreadable }
        let out = NSMutableData()
        guard let destination = CGImageDestinationCreateWithData(out as CFMutableData, "public.png" as CFString, 1, nil) else {
            throw ImageDecoder.Failure.unreadable
        }
        CGImageDestinationAddImage(destination, picture, nil)
        guard CGImageDestinationFinalize(destination) else { throw ImageDecoder.Failure.unreadable }
        return out as Data
    }
}

/// Octets partagés entre les itérations de `concurrentPerform`, chacune n'écrivant que sa propre ligne.
private struct SharedBytes: @unchecked Sendable {
    let base: UnsafeMutableBufferPointer<UInt8>
}
