import Foundation
import PRCore
import simd

/// Lecteur DirectDraw Surface (`.dds`) : images et cubemaps, sans compression ou en BC1 à BC7, en 8, 10, 16 bits,
/// demi-flottant ou flottant. Seul le premier niveau (le plus grand) est lu. Les formats entiers sont lus comme du sRGB,
/// qu'ils soient étiquetés ainsi ou non (c'est ce que les outils y écrivent) ; les formats flottants et BC6H comme de la
/// lumière linéaire.
public enum DDSReader {
    public enum Failure: Error, Equatable {
        case notDDS
        case truncated
        case unsupported(String)
    }

    enum Format: Equatable, Sendable {
        case bc1, bc2, bc3, bc4, bc5, bc7
        case bc6h(signed: Bool)
        /// Pixels entiers décrits par des masques, 1 à 4 octets. `gray` : le canal rouge sert aux trois.
        case masks(bytes: Int, red: UInt32, green: UInt32, blue: UInt32, alpha: UInt32, gray: Bool)
        case unorm16(channels: Int)
        case half(channels: Int)
        case float(channels: Int)
        case r11g11b10
        case rgb9e5

        var bytesPerBlock: Int {
            switch self {
            case .bc1, .bc4: 8
            case .bc2, .bc3, .bc5, .bc7, .bc6h: 16
            case .masks(let bytes, _, _, _, _, _): bytes
            case .unorm16(let n), .half(let n): n * 2
            case .float(let n): n * 4
            case .r11g11b10, .rgb9e5: 4
            }
        }

        var isCompressed: Bool {
            switch self {
            case .bc1, .bc2, .bc3, .bc4, .bc5, .bc7, .bc6h: true
            default: false
            }
        }

        /// Octets d'une ligne de pixels (ou de blocs).
        func rowBytes(_ width: Int) -> Int { (isCompressed ? (width + 3) / 4 : width) * bytesPerBlock }
        func rows(_ height: Int) -> Int { isCompressed ? (height + 3) / 4 : height }
    }

    struct Header: Sendable {
        var width = 0
        var height = 0
        var mips = 1
        var format = Format.bc1
        var isCubemap = false
        var premultiplied = false
        var offset = 128
        /// Octets par ligne dans le fichier (quelques outils alignent les lignes).
        var pitch = 0

        /// L'alpha n'est pas une transparence : un cubemap est un environnement, donc opaque, et une image flottante (HDR)
        /// est une lumière. Unreal range dans l'alpha de ses captures l'inverse de l'opacité (0 sur tout ce qui est solide,
        /// 1 sur le ciel) : le lire comme une transparence ne laissait que le ciel.
        var ignoresAlpha: Bool {
            if isCubemap { return true }
            switch format {
            case .half, .float, .bc6h: return true
            default: return false
            }
        }
    }

    public static func isDDS(_ data: Data) -> Bool { data.prefix(4).elementsEqual([0x44, 0x44, 0x53, 0x20]) }

    /// Une image, ou les six faces d'un cubemap dans l'ordre +X −X +Y −Y +Z −Z.
    public static func read(_ data: Data) throws -> [ImportedImage] {
        let header = try parse(data)
        let faces = header.isCubemap ? 6 : 1
        guard header.width * header.height * faces <= ImageDecoder.maxPixels else {
            throw ImageDecoder.Failure.tooLarge(width: header.width, height: header.height)
        }
        // Une face suit l'autre, chacune avec tous ses niveaux réduits.
        let first = header.pitch * header.format.rows(header.height)
        var chain = first
        var level = 1
        while level < header.mips {
            chain += header.format.rowBytes(max(1, header.width >> level)) * header.format.rows(max(1, header.height >> level))
            level += 1
        }
        guard header.offset + chain * (faces - 1) + first <= data.count else { throw Failure.truncated }
        return data.withUnsafeBytes { raw in
            (0..<faces).map { decodeFace(raw, at: header.offset + $0 * chain, header) }
        }
    }

    // MARK: - En-tête

    static func parse(_ data: Data) throws -> Header {
        guard isDDS(data) else { throw Failure.notDDS }
        guard data.count >= 128 else { throw Failure.truncated }
        let words: [UInt32] = data.withUnsafeBytes { raw in
            (0..<min(37, raw.count / 4)).map { UInt32(littleEndian: raw.loadUnaligned(fromByteOffset: $0 * 4, as: UInt32.self)) }
        }
        var h = Header()
        h.height = Int(words[3])
        h.width = Int(words[4])
        guard (1...65536).contains(h.width), (1...65536).contains(h.height) else { throw Failure.truncated }
        h.mips = min(17, max(1, Int(words[7])))
        let pixelFlags = words[20]
        let code = words[21]
        let bitCount = Int(words[22])
        h.isCubemap = words[28] & 0xFC00 == 0xFC00
        if pixelFlags & 0x4 != 0 {
            switch code {
            case fourCC("DX10"):
                guard words.count >= 37 else { throw Failure.truncated }
                h.offset = 148
                h.format = try format(dxgi: Int(words[32]))
                h.isCubemap = words[34] & 0x4 != 0
                h.premultiplied = words[36] & 0x7 == 2
            case fourCC("DXT1"): h.format = .bc1
            case fourCC("DXT2"), fourCC("DXT3"):
                h.format = .bc2
                h.premultiplied = code == fourCC("DXT2")
            case fourCC("DXT4"), fourCC("DXT5"):
                h.format = .bc3
                h.premultiplied = code == fourCC("DXT4")
            case fourCC("ATI1"), fourCC("BC4U"): h.format = .bc4
            case fourCC("ATI2"), fourCC("BC5U"): h.format = .bc5
            case 36: h.format = .unorm16(channels: 4)
            case 111: h.format = .half(channels: 1)
            case 112: h.format = .half(channels: 2)
            case 113: h.format = .half(channels: 4)
            case 114: h.format = .float(channels: 1)
            case 115: h.format = .float(channels: 2)
            case 116: h.format = .float(channels: 4)
            default:
                let letters = (0..<4).map { UInt8((code >> UInt32($0 * 8)) & 0xFF) }
                throw Failure.unsupported(String(decoding: letters, as: UTF8.self))
            }
        } else {
            guard [8, 16, 24, 32].contains(bitCount) else { throw Failure.unsupported("\(bitCount) bits") }
            let alpha = pixelFlags & 0x3 != 0 ? words[26] : 0
            let gray = pixelFlags & 0x20000 != 0 || (pixelFlags & 0x40 != 0 && words[24] == 0 && words[25] == 0)
            h.format = .masks(bytes: bitCount / 8, red: words[23], green: words[24], blue: words[25], alpha: alpha, gray: gray)
        }
        h.pitch = h.format.rowBytes(h.width)
        // Lignes alignées : seulement quand l'en-tête donne un pas plausible.
        let declared = Int(words[5])
        if words[2] & 0x8 != 0, !h.format.isCompressed, h.mips == 1, declared > h.pitch, declared < h.pitch + 256,
           h.offset + declared * h.height * (h.isCubemap ? 6 : 1) <= data.count {
            h.pitch = declared
        }
        return h
    }

    private static func fourCC(_ s: String) -> UInt32 {
        s.utf8.reversed().reduce(UInt32(0)) { ($0 << 8) | UInt32($1) }
    }

    /// Numéros de `DXGI_FORMAT`, variantes sans type comprises.
    private static func format(dxgi: Int) throws -> Format {
        switch dxgi {
        case 1, 2: return .float(channels: 4)
        case 5, 6: return .float(channels: 3)
        case 9, 10: return .half(channels: 4)
        case 11: return .unorm16(channels: 4)
        case 15, 16: return .float(channels: 2)
        case 23, 24: return .masks(bytes: 4, red: 0x3FF, green: 0xFFC00, blue: 0x3FF0_0000, alpha: 0xC000_0000, gray: false)
        case 26: return .r11g11b10
        case 27, 28, 29: return .masks(bytes: 4, red: 0xFF, green: 0xFF00, blue: 0xFF0000, alpha: 0xFF00_0000, gray: false)
        case 33, 34: return .half(channels: 2)
        case 35: return .unorm16(channels: 2)
        case 39, 41: return .float(channels: 1)
        case 48, 49: return .masks(bytes: 2, red: 0xFF, green: 0xFF00, blue: 0, alpha: 0, gray: false)
        case 53, 54: return .half(channels: 1)
        case 56: return .unorm16(channels: 1)
        case 60, 61: return .masks(bytes: 1, red: 0xFF, green: 0, blue: 0, alpha: 0, gray: true)
        case 67: return .rgb9e5
        case 70, 71, 72: return .bc1
        case 73, 74, 75: return .bc2
        case 76, 77, 78: return .bc3
        case 79, 80: return .bc4
        case 82, 83: return .bc5
        case 85: return .masks(bytes: 2, red: 0xF800, green: 0x7E0, blue: 0x1F, alpha: 0, gray: false)
        case 86: return .masks(bytes: 2, red: 0x7C00, green: 0x3E0, blue: 0x1F, alpha: 0x8000, gray: false)
        case 87, 90, 91: return .masks(bytes: 4, red: 0xFF0000, green: 0xFF00, blue: 0xFF, alpha: 0xFF00_0000, gray: false)
        case 88, 92, 93: return .masks(bytes: 4, red: 0xFF0000, green: 0xFF00, blue: 0xFF, alpha: 0, gray: false)
        case 94, 95: return .bc6h(signed: false)
        case 96: return .bc6h(signed: true)
        case 97, 98, 99: return .bc7
        default: throw Failure.unsupported("DXGI \(dxgi)")
        }
    }

    // MARK: - Pixels

    /// Entrée en lecture seule et sortie partagées entre les lignes décodées en parallèle (chacune n'écrit que ses pixels).
    private struct Work: @unchecked Sendable {
        let input: UnsafeRawBufferPointer
        let output: UnsafeMutableBufferPointer<SIMD4<Float>>

        @inline(__always)
        func u16(_ offset: Int) -> UInt16 { UInt16(littleEndian: input.loadUnaligned(fromByteOffset: offset, as: UInt16.self)) }
        @inline(__always)
        func u32(_ offset: Int) -> UInt32 { UInt32(littleEndian: input.loadUnaligned(fromByteOffset: offset, as: UInt32.self)) }
        @inline(__always)
        func u64(_ offset: Int) -> UInt64 { UInt64(littleEndian: input.loadUnaligned(fromByteOffset: offset, as: UInt64.self)) }
    }

    private static func decodeFace(_ raw: UnsafeRawBufferPointer, at offset: Int, _ h: Header) -> ImportedImage {
        var pixels = [SIMD4<Float>](repeating: .zero, count: h.width * h.height)
        let table: [Float] = (0..<256).map { ColorTransfer.toLinear(Float($0) / 255) }
        pixels.withUnsafeMutableBufferPointer { buffer in
            let work = Work(input: raw, output: buffer)
            DispatchQueue.concurrentPerform(iterations: h.format.rows(h.height)) { row in
                if h.format.isCompressed {
                    decodeBlocks(work, at: offset + row * h.pitch, row: row, h)
                } else {
                    decodeLine(work, at: offset + row * h.pitch, row: row, h, table)
                }
            }
        }
        // Certains outils laissent l'alpha à zéro partout : l'image serait invisible, on la prend opaque.
        let transparent = h.ignoresAlpha || !pixels.contains { $0.w > 0 }
        for i in pixels.indices {
            let p = pixels[i]
            if transparent {
                pixels[i].w = 1
            } else if !h.premultiplied, p.w < 1 {
                pixels[i] = SIMD4(p.x * p.w, p.y * p.w, p.z * p.w, p.w)
            }
        }
        return ImportedImage(width: h.width, height: h.height, pixels: pixels)
    }

    private static func linear(_ c: SIMD4<Float>) -> SIMD4<Float> {
        SIMD4(ColorTransfer.toLinear(c.x), ColorTransfer.toLinear(c.y), ColorTransfer.toLinear(c.z), c.w)
    }

    /// Valeurs aberrantes (infini, non-nombre, négatif) ramenées à des lumières possibles.
    private static func finite(_ v: Float) -> Float { v.isNaN ? 0 : min(65504, max(0, v)) }

    private static func decodeBlocks(_ work: Work, at start: Int, row: Int, _ h: Header) {
        let size = h.format.bytesPerBlock
        for column in 0..<((h.width + 3) / 4) {
            let o = start + column * size
            let first = work.u64(o)
            let second: UInt64 = size == 16 ? work.u64(o + 8) : 0
            func put(_ value: SIMD4<Float>, _ i: Int) {
                let x = column * 4 + i % 4
                let y = row * 4 + i / 4
                if x < h.width && y < h.height { work.output[y * h.width + x] = value }
            }
            switch h.format {
            case .bc1:
                BlockDecoder.color(first, punchThrough: true) { c, i in put(linear(c), i) }
            case .bc2:
                BlockDecoder.color(second, punchThrough: false) { c, i in
                    let alpha = Float((first >> UInt64(i * 4)) & 15) / 15
                    put(linear(SIMD4(c.x, c.y, c.z, alpha)), i)
                }
            case .bc3:
                BlockDecoder.color(second, punchThrough: false) { c, i in
                    put(linear(SIMD4(c.x, c.y, c.z, BlockDecoder.channel(first, i))), i)
                }
            case .bc4:
                for i in 0..<16 {
                    let v = ColorTransfer.toLinear(BlockDecoder.channel(first, i))
                    put(SIMD4(v, v, v, 1), i)
                }
            case .bc5:
                for i in 0..<16 {
                    put(linear(SIMD4(BlockDecoder.channel(first, i), BlockDecoder.channel(second, i), 0, 1)), i)
                }
            case .bc6h(let signed):
                BlockDecoder.bc6h(low: first, high: second, signed: signed) { c, i in
                    put(SIMD4(finite(c.x), finite(c.y), finite(c.z), 1), i)
                }
            case .bc7:
                BlockDecoder.bc7(low: first, high: second) { c, i in put(linear(c), i) }
            default:
                return
            }
        }
    }

    /// Un canal entier décrit par son masque, en lumière linéaire (table pour huit bits).
    private static func channel(_ value: UInt32, _ mask: UInt32, _ table: [Float]) -> Float {
        guard mask != 0 else { return 0 }
        let shift = UInt32(mask.trailingZeroBitCount)
        let top = mask >> shift
        let v = (value & mask) >> shift
        return top == 255 ? table[Int(v)] : ColorTransfer.toLinear(Float(v) / Float(top))
    }

    /// Petits flottants sans signe de R11G11B10 : l'exposant d'un demi-flottant, une mantisse plus courte.
    private static func smallFloat(_ bits: UInt32, mantissa: UInt32) -> Float {
        finite(Float(Float16(bitPattern: UInt16(bits << (10 - mantissa)))))
    }

    private static func decodeLine(_ work: Work, at start: Int, row: Int, _ h: Header, _ table: [Float]) {
        let size = h.format.bytesPerBlock
        /// Un, deux, trois ou quatre canaux lus par `value` : gris, rouge-vert, couleur, couleur et alpha.
        func color(_ n: Int, _ value: (Int) -> Float) -> SIMD4<Float> {
            let r = value(0)
            if n == 1 { return SIMD4(r, r, r, 1) }
            let b: Float = n > 2 ? value(2) : 0
            let a: Float = n > 3 ? min(1, value(3)) : 1
            return SIMD4(r, value(1), b, a)
        }
        for x in 0..<h.width {
            let o = start + x * size
            let p: SIMD4<Float>
            switch h.format {
            case .masks(let bytes, let red, let green, let blue, let alpha, let gray):
                var v: UInt32 = 0
                for k in 0..<bytes { v |= UInt32(work.input[o + k]) << UInt32(8 * k) }
                var a: Float = 1
                if alpha != 0 {
                    let shift = UInt32(alpha.trailingZeroBitCount)
                    a = Float((v & alpha) >> shift) / Float(alpha >> shift)
                }
                let r = channel(v, red, table)
                p = gray ? SIMD4(r, r, r, a) : SIMD4(r, channel(v, green, table), channel(v, blue, table), a)
            case .unorm16(let n):
                p = linear(color(n) { Float(work.u16(o + $0 * 2)) / 65535 })
            case .half(let n):
                p = color(n) { finite(Float(Float16(bitPattern: work.u16(o + $0 * 2)))) }
            case .float(let n):
                p = color(n) { finite(Float(bitPattern: work.u32(o + $0 * 4))) }
            case .r11g11b10:
                let v = work.u32(o)
                p = SIMD4(smallFloat(v & 0x7FF, mantissa: 6), smallFloat((v >> 11) & 0x7FF, mantissa: 6),
                          smallFloat(v >> 22, mantissa: 5), 1)
            case .rgb9e5:
                let v = work.u32(o)
                let scale = Float(sign: .plus, exponent: Int(v >> 27) - 24, significand: 1)
                p = SIMD4(Float(v & 0x1FF) * scale, Float((v >> 9) & 0x1FF) * scale, Float((v >> 18) & 0x1FF) * scale, 1)
            default:
                return
            }
            work.output[row * h.width + x] = p
        }
    }
}

/// Lecteur Portable Float Map (`.pfm`) : flottants bruts, une ou trois valeurs par pixel, de bas en haut.
enum PFMReader {
    static func isPFM(_ data: Data) -> Bool {
        let head = [UInt8](data.prefix(3))
        return head.count == 3 && head[0] == 0x50 && (head[1] == 0x46 || head[1] == 0x66) && head[2] <= 0x20
    }

    static func read(_ data: Data) -> ImportedImage? {
        let head = [UInt8](data.prefix(256))
        var words: [String] = []
        var offset = 0
        while words.count < 4 {
            while offset < head.count, head[offset] <= 0x20 { offset += 1 }
            let start = offset
            while offset < head.count, head[offset] > 0x20 { offset += 1 }
            guard offset > start, offset < head.count else { return nil }
            words.append(String(decoding: head[start..<offset], as: UTF8.self))
        }
        let body = offset + 1 // un seul séparateur avant les pixels
        guard let width = Int(words[1]), let height = Int(words[2]), let scale = Double(words[3]),
              (1...65536).contains(width), (1...65536).contains(height), width * height <= ImageDecoder.maxPixels else { return nil }
        let channels = words[0] == "PF" ? 3 : 1
        guard data.count >= body + width * height * channels * 4 else { return nil }
        var pixels = [SIMD4<Float>](repeating: .zero, count: width * height)
        data.withUnsafeBytes { raw in
            func value(_ i: Int) -> Float {
                let bits = raw.loadUnaligned(fromByteOffset: body + i * 4, as: UInt32.self)
                let v = Float(bitPattern: scale < 0 ? UInt32(littleEndian: bits) : UInt32(bigEndian: bits))
                return v.isFinite ? max(0, v) : 0
            }
            for y in 0..<height {
                for x in 0..<width {
                    let i = (y * width + x) * channels
                    let r = value(i)
                    let target = (height - 1 - y) * width + x
                    pixels[target] = channels == 3 ? SIMD4(r, value(i + 1), value(i + 2), 1) : SIMD4(r, r, r, 1)
                }
            }
        }
        return ImportedImage(width: width, height: height, pixels: pixels)
    }
}
