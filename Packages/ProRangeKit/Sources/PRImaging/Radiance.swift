import Foundation

/// Écrivain Radiance `.hdr` (RGBE, compression RLE par ligne), en flux. Pas d'alpha : les pixels sont pris tels quels
/// (le papier doit déjà être composé par la source si on le veut).
public enum RadianceWriter {
    public static func write(to url: URL, width: Int, height: Int, bandHeight: Int = 256, rows: RowProvider,
                             progress: ExportProgress = { _ in true }) throws {
        guard width > 0, height > 0, bandHeight > 0 else { throw ExportError.invalidDimensions }
        FileManager.default.createFile(atPath: url.path, contents: nil)
        let handle = try FileHandle(forWritingTo: url)
        var completed = false
        defer {
            try? handle.close()
            if !completed { try? FileManager.default.removeItem(at: url) }
        }
        let header = "#?RADIANCE\n# ProRange Creator\nFORMAT=32-bit_rle_rgbe\n\n-Y \(height) +X \(width)\n"
        try handle.write(contentsOf: Data(header.utf8))

        var y = 0
        while y < height {
            let count = min(bandHeight, height - y)
            let band = try rows(y, count)
            precondition(band.count == count * width, "bande de taille incorrecte")
            var out: [UInt8] = []
            out.reserveCapacity(count * width * 4)
            for line in 0..<count {
                let rgbe = band[(line * width)..<((line + 1) * width)].map(encode)
                out.append(contentsOf: encodeScanline(rgbe, width: width))
            }
            try handle.write(contentsOf: Data(out))
            y += count
            guard progress(Double(y) / Double(height)) else { throw ExportError.cancelled }
        }
        completed = true
    }

    /// RGBE : mantisse commune sur 8 bits, exposant partagé.
    static func encode(_ p: SIMD4<Float>) -> SIMD4<UInt8> {
        let r = max(0, p.x), g = max(0, p.y), b = max(0, p.z)
        let v = max(r, g, b)
        guard v >= 1e-32 else { return .zero }
        let e = Int(Foundation.floor(Foundation.log2(v))) + 1
        let scale = Float(256) / Float(sign: .plus, exponent: e, significand: 1)
        func byte(_ c: Float) -> UInt8 { UInt8(min(255, c * scale)) }
        return SIMD4<UInt8>(byte(r), byte(g), byte(b), UInt8(clamping: e + 128))
    }

    static func decode(_ p: SIMD4<UInt8>) -> SIMD3<Float> {
        guard p.w > 0 else { return .zero }
        let f = Float(sign: .plus, exponent: Int(p.w) - 136, significand: 1)
        return SIMD3<Float>(Float(p.x) + 0.5, Float(p.y) + 0.5, Float(p.z) + 0.5) * f
    }

    /// Ligne au format RLE « nouveau style » (largeurs 8 à 32 767), sinon pixels bruts.
    static func encodeScanline(_ pixels: [SIMD4<UInt8>], width: Int) -> [UInt8] {
        guard (8..<32768).contains(width) else {
            return pixels.flatMap { [$0.x, $0.y, $0.z, $0.w] }
        }
        var out: [UInt8] = [2, 2, UInt8(width >> 8), UInt8(width & 0xFF)]
        for k in 0..<4 { out.append(contentsOf: rle(pixels.map { $0[k] })) }
        return out
    }

    /// Codage par plages de Greg Ward : plages ≥ 4 octets identiques (128 + n, octet), sinon littéraux (n ≤ 128, octets).
    static func rle(_ data: [UInt8]) -> [UInt8] {
        let minRun = 4
        let n = data.count
        var out: [UInt8] = []
        var cur = 0
        while cur < n {
            var begRun = cur
            var runCount = 0
            var oldRunCount = 0
            while runCount < minRun && begRun < n {
                begRun += runCount
                oldRunCount = runCount
                runCount = 1
                while begRun + runCount < n && runCount < 127 && data[begRun] == data[begRun + runCount] { runCount += 1 }
            }
            if oldRunCount > 1 && oldRunCount == begRun - cur {
                out.append(UInt8(128 + oldRunCount))
                out.append(data[cur])
                cur = begRun
            }
            while cur < begRun {
                let literal = min(128, begRun - cur)
                out.append(UInt8(literal))
                out.append(contentsOf: data[cur..<(cur + literal)])
                cur += literal
            }
            if runCount >= minRun && begRun < n {
                out.append(UInt8(128 + runCount))
                out.append(data[begRun])
                cur += runCount
            }
        }
        return out
    }
}

/// Lecteur Radiance (`.hdr`, `.hdri`, `.pic`, `.rgbe`) : compression par canal, ancienne compression par pixel ou pixels
/// bruts, RGBE ou XYZE, dans les huit orientations.
public enum RadianceReader {
    public enum Failure: Error {
        case notRadiance
        case unsupported(String)
        case corrupt
    }

    public struct Image {
        public let width: Int
        public let height: Int
        public let pixels: [SIMD3<Float>]
    }

    public static func read(_ url: URL) throws -> Image { try read(Data(contentsOf: url, options: .mappedIfSafe)) }

    static func isRadiance(_ data: Data) -> Bool { data.prefix(2).elementsEqual([0x23, 0x3F]) }

    public static func read(_ data: Data) throws -> Image {
        let bytes = [UInt8](data)
        var offset = 0
        func readLine() throws -> String {
            guard let end = bytes[offset...].firstIndex(of: 0x0A) else { throw Failure.corrupt }
            let stop = end > offset && bytes[end - 1] == 0x0D ? end - 1 : end
            let line = String(decoding: bytes[offset..<stop], as: UTF8.self)
            offset = end + 1
            return line
        }
        guard isRadiance(data) else { throw Failure.notRadiance }
        var isXYZ = false
        while true {
            let line = try readLine()
            if line.isEmpty { break }
            if line.hasPrefix("FORMAT="), line.contains("xyze") { isXYZ = true }
        }
        // « -Y hauteur +X largeur » en général ; le premier axe est celui qui passe d'une ligne de données à la suivante.
        let parts = try readLine().split(separator: " ").map(String.init)
        let axes = ["-Y", "+Y", "-X", "+X"]
        guard parts.count == 4, let lines = Int(parts[1]), let length = Int(parts[3]),
              (1...65536).contains(lines), (1...65536).contains(length),
              axes.contains(parts[0]), axes.contains(parts[2]), parts[0].last != parts[2].last else {
            throw Failure.unsupported("orientation")
        }
        let rowsFirst = parts[0].hasSuffix("Y")
        let width = rowsFirst ? length : lines
        let height = rowsFirst ? lines : length
        guard width * height <= ImageDecoder.maxPixels else { throw ImageDecoder.Failure.tooLarge(width: width, height: height) }
        // Y monte dans ces fichiers : « -Y » va de haut en bas.
        let majorForward = rowsFirst ? parts[0] == "-Y" : parts[0] == "+X"
        let minorForward = rowsFirst ? parts[2] == "+X" : parts[2] == "-Y"

        var pixels = [SIMD3<Float>](repeating: .zero, count: width * height)
        var line = [UInt8](repeating: 0, count: length * 4) // canaux entrelacés
        for n in 0..<lines {
            guard offset + 4 <= bytes.count else { throw Failure.corrupt }
            let marked = bytes[offset] == 2 && bytes[offset + 1] == 2
                && Int(bytes[offset + 2]) << 8 | Int(bytes[offset + 3]) == length
            if marked, (8..<32768).contains(length) {
                offset += 4
                for k in 0..<4 { try readChannel(bytes, &offset, into: &line, channel: k, length: length) }
            } else {
                try readPixels(bytes, &offset, into: &line, length: length)
            }
            let major = majorForward ? n : lines - 1 - n
            for x in 0..<length {
                var c = RadianceWriter.decode([line[x * 4], line[x * 4 + 1], line[x * 4 + 2], line[x * 4 + 3]])
                if isXYZ { c = rgb(fromXYZ: c) }
                let minor = minorForward ? x : length - 1 - x
                pixels[rowsFirst ? major * width + minor : minor * width + major] = c
            }
        }
        return Image(width: width, height: height, pixels: pixels)
    }

    private static func rgb(fromXYZ c: SIMD3<Float>) -> SIMD3<Float> {
        let r: Float = 3.2406 * c.x - 1.5372 * c.y - 0.4986 * c.z
        let g: Float = -0.9689 * c.x + 1.8758 * c.y + 0.0415 * c.z
        let b: Float = 0.0557 * c.x - 0.2040 * c.y + 1.0570 * c.z
        return SIMD3(max(0, r), max(0, g), max(0, b))
    }

    /// Un canal d'une ligne : plages (128 + n, octet) ou littéraux (n, octets).
    private static func readChannel(_ bytes: [UInt8], _ offset: inout Int, into line: inout [UInt8], channel: Int, length: Int) throws {
        var x = 0
        while x < length {
            guard offset + 1 < bytes.count else { throw Failure.corrupt }
            let code = Int(bytes[offset])
            offset += 1
            if code > 128 {
                guard x + code - 128 <= length else { throw Failure.corrupt }
                let value = bytes[offset]
                offset += 1
                for _ in 0..<(code - 128) {
                    line[x * 4 + channel] = value
                    x += 1
                }
            } else {
                guard code > 0, x + code <= length, offset + code <= bytes.count else { throw Failure.corrupt }
                for _ in 0..<code {
                    line[x * 4 + channel] = bytes[offset]
                    offset += 1
                    x += 1
                }
            }
        }
    }

    /// Pixels bruts ; (1, 1, 1, n) répète le précédent n fois, n étant décalé de 8 bits par répétition enchaînée.
    private static func readPixels(_ bytes: [UInt8], _ offset: inout Int, into line: inout [UInt8], length: Int) throws {
        var x = 0
        var shift = 0
        while x < length {
            guard offset + 4 <= bytes.count else { throw Failure.corrupt }
            if x > 0, bytes[offset] == 1, bytes[offset + 1] == 1, bytes[offset + 2] == 1 {
                let count = Int(bytes[offset + 3]) << shift
                guard x + count <= length else { throw Failure.corrupt }
                for _ in 0..<count {
                    for k in 0..<4 { line[x * 4 + k] = line[x * 4 - 4 + k] }
                    x += 1
                }
                shift = min(shift + 8, 24)
            } else {
                for k in 0..<4 { line[x * 4 + k] = bytes[offset + k] }
                x += 1
                shift = 0
            }
            offset += 4
        }
    }
}
