import Foundation
import PRCore
import simd

/// Décodage des blocs compressés BC1 à BC7 (4 × 4 pixels) des fichiers DDS. Les tables (découpages des blocs, position
/// des bits de BC6H) et le déroulé suivent bcdec de Sergii Kudlai (licence MIT, voir NOTICE.md) et la spécification publique.
enum BlockDecoder {
    /// Seize couleurs, ligne par ligne. Valeurs 0…1 encodées (BC1 à BC5, BC7) ou lumière linéaire (BC6H).
    typealias Block = (SIMD4<Float>, Int) -> Void

    /// 128 bits lus du poids faible au poids fort.
    struct Bits {
        var low: UInt64
        var high: UInt64

        @inline(__always)
        mutating func read(_ count: Int) -> Int {
            guard count > 0 else { return 0 }
            let mask = (UInt64(1) << UInt64(count)) - 1
            let value = low & mask
            low = (low >> UInt64(count)) | ((high & mask) << UInt64(64 - count))
            high >>= UInt64(count)
            return Int(value)
        }
    }

    // MARK: - BC1 à BC5

    /// Bloc de couleurs : deux teintes 5:6:5 et quatre mélanges. `punchThrough` : BC1, où l'ordre des teintes réserve un transparent.
    @inline(__always)
    static func color(_ bits: UInt64, punchThrough: Bool, _ put: Block) {
        func expand(_ c: UInt64) -> SIMD4<Float> {
            SIMD4(Float((c >> 11) & 31) / 31, Float((c >> 5) & 63) / 63, Float(c & 31) / 31, 1)
        }
        let a = bits & 0xFFFF, b = (bits >> 16) & 0xFFFF
        let c0 = expand(a), c1 = expand(b)
        let opaque = a > b || !punchThrough
        let c2 = opaque ? (c0 * 2 + c1) / 3 : (c0 + c1) / 2
        let c3 = opaque ? (c0 + c1 * 2) / 3 : SIMD4<Float>.zero
        for i in 0..<16 {
            switch (bits >> UInt64(32 + i * 2)) & 3 {
            case 0: put(c0, i)
            case 1: put(c1, i)
            case 2: put(c2, i)
            default: put(c3, i)
            }
        }
    }

    /// Canal seul (BC3 alpha, BC4, BC5) : valeur 0…1 du pixel `i`.
    @inline(__always)
    static func channel(_ bits: UInt64, _ i: Int) -> Float {
        let a = Int(bits & 0xFF), b = Int((bits >> 8) & 0xFF)
        let index = Int((bits >> UInt64(16 + i * 3)) & 7)
        switch index {
        case 0: return Float(a) / 255
        case 1: return Float(b) / 255
        default:
            if a > b { return Float((8 - index) * a + (index - 1) * b) / (7 * 255) }
            if index == 6 { return 0 }
            if index == 7 { return 1 }
            return Float((6 - index) * a + (index - 1) * b) / (5 * 255)
        }
    }

    // MARK: - Tables communes à BC6H et BC7

    private static let weights2 = [0, 21, 43, 64]
    private static let weights3 = [0, 9, 18, 27, 37, 46, 55, 64]
    private static let weights4 = [0, 4, 9, 13, 17, 21, 26, 30, 34, 38, 43, 47, 51, 55, 60, 64]

    private static func weights(_ bits: Int) -> [Int] { bits == 2 ? weights2 : (bits == 3 ? weights3 : weights4) }

    @inline(__always)
    private static func mix(_ a: Int32, _ b: Int32, _ weight: Int) -> Int { (Int(a) * (64 - weight) + Int(b) * weight + 32) >> 6 }

    /// Découpages en deux et trois zones : 0, 1, 2 = zone du pixel ; a, b, c = même zone, pixel d'ancrage (un bit d'indice en moins).
    private static func partitions(_ text: String) -> [UInt8] {
        text.utf8.compactMap { c in
            switch c {
            case 48...50: c - 48
            case 97...99: (c - 97) | 0x80
            default: nil
            }
        }
    }

    private static let twoZones = partitions("""
        a01100110011001b a00100010001000b a11101110111011b a00100110011011b
        a00000010001001b a01101110111111b a00100110111111b a00000010011011b
        a00000000001001b a01101111111111b a00000010111111b a00000000001011b
        a00101111111111b a00000001111111b a00011111111111b a00000000000111b
        a00010001110111b a1b1000100000000 a0000000b0001110 a1b1001100010000
        a0b1000100000000 a0001000b1001110 a0000000b0001100 a11100110011000b
        a0b1000100010000 a0001000b0001100 a1b0011001100110 a0b1011001101100
        a0010111b1101000 a0001111b1110000 a1b1000110001110 a0b1100110011100
        a10101010101010b a00011110000111b a10110b001011010 a0110011b1001100
        a0b1110000111100 a1010101b0101010 a11010010110100b a10110101010010b
        a1b1001111001110 a0010011b1001000 a0b1001001001100 a0b1101111011100
        a1b0100110010110 a01111001100001b a11001101001100b a00001b001100000
        a10011b001000000 a0b0011100100000 a00000b001110010 a0000100b1100100
        a11011001001001b a01101101100100b a1b0001110011100 a0b1100111000110
        a11011001100100b a11000110011100b a11111101000000b a00110001110011b
        a00011110011001b a0b1001111110000 a0b0001011101110 a10001000111011b
        """)

    private static let threeZones = partitions("""
        a01b00110221222c a00b0011c2112221 a0002001c211221b a22c00220011011b
        a0000000b122112c a01b00110022002c a02c00221111111b a0110011c211221b
        a0000000b111222c a0001111b111222c a00011b12222222c a01200b20012001c
        a11201b20112011c a1220b220122012c a01b01121122122c a01b2001c2002220
        a00b00110112112c a11b0011c0012200 a0001122b122112c a02c00220022111b
        a11b01110222022c a00b0001c2212221 a00000b10122012c a0001100c2b02210
        a12c0b2200110000 a0120012b122222c a11012c1b2210110 a00001b012c11221
        a0221102b102002c a1100b102002222c a011012201c2001b a0002000c211222b
        a0000002b122122c a22c00220012001b a01b00120022022c a1200b2001c00120
        a00011b122c20000 a1201201c0b20120 a1202012bc010120 a011220011c2001b
        a01111c22200001b a10b01012222222c a0000000c121212b a0221b220022112c
        a02c00110022001b a22012c10220122b a10122c22222010b a0002121c121212b
        a10b01010101222c a22c01110222011b a0021b120002111c a0002b122112211c
        a2220b110111022c a0021112b112000c a1100b100110222c a000000021b2211c
        a1100b102222222c a022001100b1002c a0221122b122002c a000000000002b1c
        a00c00010002000b a22212220222b22c a10b22222222222c a11b2011c2012220
        """)

    // MARK: - BC6H (HDR)

    private struct Field {
        let slot: Int // canal × 4 + extrémité
        let shift: Int
        let bits: Int
        let reversed: Bool
    }

    /// Ordre de lecture des extrémités pour chacun des quatorze modes : « canal extrémité . décalage . nombre de bits » ; r = bits à l'envers.
    private static let fields: [[Field]] = [
        "g2.4.1 b2.4.1 b3.4.1 r0.0.10 g0.0.10 b0.0.10 r1.0.5 g3.4.1 g2.0.4 g1.0.5 b3.0.1 g3.0.4 b1.0.5 b3.1.1 b2.0.4 r2.0.5 b3.2.1 r3.0.5 b3.3.1",
        "g2.5.1 g3.4.1 g3.5.1 r0.0.7 b3.0.1 b3.1.1 b2.4.1 g0.0.7 b2.5.1 b3.2.1 g2.4.1 b0.0.7 b3.3.1 b3.5.1 b3.4.1 r1.0.6 g2.0.4 g1.0.6 g3.0.4 b1.0.6 b2.0.4 r2.0.6 r3.0.6",
        "r0.0.10 g0.0.10 b0.0.10 r1.0.5 r0.10.1 g2.0.4 g1.0.4 g0.10.1 b3.0.1 g3.0.4 b1.0.4 b0.10.1 b3.1.1 b2.0.4 r2.0.5 b3.2.1 r3.0.5 b3.3.1",
        "r0.0.10 g0.0.10 b0.0.10 r1.0.4 r0.10.1 g3.4.1 g2.0.4 g1.0.5 g0.10.1 g3.0.4 b1.0.4 b0.10.1 b3.1.1 b2.0.4 r2.0.4 b3.0.1 b3.2.1 r3.0.4 g2.4.1 b3.3.1",
        "r0.0.10 g0.0.10 b0.0.10 r1.0.4 r0.10.1 b2.4.1 g2.0.4 g1.0.4 g0.10.1 b3.0.1 g3.0.4 b1.0.5 b0.10.1 b2.0.4 r2.0.4 b3.1.1 b3.2.1 r3.0.4 b3.4.1 b3.3.1",
        "r0.0.9 b2.4.1 g0.0.9 g2.4.1 b0.0.9 b3.4.1 r1.0.5 g3.4.1 g2.0.4 g1.0.5 b3.0.1 g3.0.4 b1.0.5 b3.1.1 b2.0.4 r2.0.5 b3.2.1 r3.0.5 b3.3.1",
        "r0.0.8 g3.4.1 b2.4.1 g0.0.8 b3.2.1 g2.4.1 b0.0.8 b3.3.1 b3.4.1 r1.0.6 g2.0.4 g1.0.5 b3.0.1 g3.0.4 b1.0.5 b3.1.1 b2.0.4 r2.0.6 r3.0.6",
        "r0.0.8 b3.0.1 b2.4.1 g0.0.8 g2.5.1 g2.4.1 b0.0.8 g3.5.1 b3.4.1 r1.0.5 g3.4.1 g2.0.4 g1.0.6 g3.0.4 b1.0.5 b3.1.1 b2.0.4 r2.0.5 b3.2.1 r3.0.5 b3.3.1",
        "r0.0.8 b3.1.1 b2.4.1 g0.0.8 b2.5.1 g2.4.1 b0.0.8 b3.5.1 b3.4.1 r1.0.5 g3.4.1 g2.0.4 g1.0.5 b3.0.1 g3.0.4 b1.0.6 b2.0.4 r2.0.5 b3.2.1 r3.0.5 b3.3.1",
        "r0.0.6 g3.4.1 b3.0.1 b3.1.1 b2.4.1 g0.0.6 g2.5.1 b2.5.1 b3.2.1 g2.4.1 b0.0.6 g3.5.1 b3.3.1 b3.5.1 b3.4.1 r1.0.6 g2.0.4 g1.0.6 g3.0.4 b1.0.6 b2.0.4 r2.0.6 r3.0.6",
        "r0.0.10 g0.0.10 b0.0.10 r1.0.10 g1.0.10 b1.0.10",
        "r0.0.10 g0.0.10 b0.0.10 r1.0.9 r0.10.1 g1.0.9 g0.10.1 b1.0.9 b0.10.1",
        "r0.0.10 g0.0.10 b0.0.10 r1.0.8 r0.10.2.r g1.0.8 g0.10.2.r b1.0.8 b0.10.2.r",
        "r0.0.10 g0.0.10 b0.0.10 r1.0.4 r0.10.6.r g1.0.4 g0.10.6.r b1.0.4 b0.10.6.r",
    ].map { line in
        line.split(separator: " ").map { item in
            let parts = item.split(separator: ".")
            let name = Array(parts[0].utf8)
            let channel = name[0] == 114 ? 0 : (name[0] == 103 ? 1 : 2) // r, g, b
            return Field(slot: channel * 4 + Int(name[1] - 48), shift: Int(parts[1])!, bits: Int(parts[2])!, reversed: parts.count > 3)
        }
    }

    /// Précision de la première extrémité, puis des écarts rouge, vert et bleu, par mode.
    private static let precision = [10, 7, 11, 11, 11, 9, 8, 8, 8, 6, 10, 11, 12, 16]
    private static let deltas = [[5, 6, 5, 4, 4, 5, 6, 5, 5, 6, 10, 9, 8, 4],
                                 [5, 6, 4, 5, 4, 5, 5, 6, 5, 6, 10, 9, 8, 4],
                                 [5, 6, 4, 4, 5, 5, 5, 5, 6, 6, 10, 9, 8, 4]]

    private static func signExtend(_ value: Int, _ bits: Int) -> Int { (value << (64 - bits)) >> (64 - bits) }

    private static func unquantize(_ value: Int, _ bits: Int, _ signed: Bool) -> Int {
        if !signed {
            if bits >= 15 { return value }
            if value == 0 { return 0 }
            return value == (1 << bits) - 1 ? 0xFFFF : ((value << 16) + 0x8000) >> bits
        }
        if bits >= 16 { return value }
        let m = abs(value)
        let q = m == 0 ? 0 : (m >= (1 << (bits - 1)) - 1 ? 0x7FFF : ((m << 15) + 0x4000) >> (bits - 1))
        return value < 0 ? -q : q
    }

    private static func halfFloat(_ value: Int, _ signed: Bool) -> Float {
        let bits: Int
        if signed {
            let m = (abs(value) * 31) >> 5
            bits = value < 0 ? (0x8000 | m) : m
        } else {
            bits = (value * 31) >> 6
        }
        return Float(Float16(bitPattern: UInt16(truncatingIfNeeded: bits)))
    }

    static func bc6h(low: UInt64, high: UInt64, signed: Bool, _ put: Block) {
        var bits = Bits(low: low, high: high)
        var code = bits.read(2)
        if code > 1 { code |= bits.read(3) << 2 }
        let mode: Int
        switch code {
        case 0, 1: mode = code
        case let c where c & 3 == 2: mode = 2 + (c >> 2)
        case let c where c >> 2 < 4: mode = 10 + (c >> 2)
        default:
            // Modes réservés : noir.
            for i in 0..<16 { put(SIMD4(0, 0, 0, 1), i) }
            return
        }
        var ends = SIMD16<Int32>.zero
        for field in fields[mode] {
            var value = bits.read(field.bits)
            if field.reversed {
                var flipped = 0
                for _ in 0..<field.bits {
                    flipped = (flipped << 1) | (value & 1)
                    value >>= 1
                }
                value = flipped
            }
            ends[field.slot] |= Int32(value << field.shift)
        }
        let single = mode >= 10
        let partition = single ? 0 : bits.read(5)
        let count = single ? 2 : 4
        let p = precision[mode]
        let absolute = mode == 9 || mode == 10 // extrémités complètes, pas d'écarts
        for channel in 0..<3 {
            let base = channel * 4
            var first = Int(ends[base])
            if signed { first = signExtend(first, p) }
            ends[base] = Int32(unquantize(first, p, signed))
            for k in 1..<count {
                var value = Int(ends[base + k])
                if !absolute || signed { value = signExtend(value, deltas[channel][mode]) }
                if !absolute {
                    value = (value + first) & ((1 << p) - 1)
                    if signed { value = signExtend(value, p) }
                }
                ends[base + k] = Int32(unquantize(value, p, signed))
            }
        }
        let table = single ? weights4 : weights3
        for i in 0..<16 {
            let zone = single ? (i == 0 ? 0x80 : 0) : twoZones[partition * 16 + i]
            let weight = table[bits.read((single ? 4 : 3) - (zone & 0x80 != 0 ? 1 : 0))]
            let e = Int(zone & 1) * 2
            put(SIMD4(halfFloat(mix(ends[e], ends[e + 1], weight), signed),
                      halfFloat(mix(ends[4 + e], ends[5 + e], weight), signed),
                      halfFloat(mix(ends[8 + e], ends[9 + e], weight), signed), 1), i)
        }
    }

    // MARK: - BC7

    private static let colorBits = [4, 6, 5, 7, 5, 7, 7, 5]
    private static let alphaBits = [0, 0, 0, 0, 6, 8, 7, 5]

    static func bc7(low: UInt64, high: UInt64, _ put: Block) {
        guard low & 0xFF != 0 else {
            for i in 0..<16 { put(.zero, i) }
            return
        }
        var bits = Bits(low: low, high: high)
        let mode = low.trailingZeroBitCount
        _ = bits.read(mode + 1)
        let zones = mode == 0 || mode == 2 ? 3 : (mode == 1 || mode == 3 || mode == 7 ? 2 : 1)
        let partition = zones == 1 ? 0 : bits.read(mode == 0 ? 4 : 6)
        let rotation = mode == 4 || mode == 5 ? bits.read(2) : 0
        let swapIndices = mode == 4 && bits.read(1) == 1
        let count = zones * 2
        // Extrémité e, canal c : indice e × 4 + c.
        var ends = SIMD32<Int32>.zero
        for c in 0..<3 { for e in 0..<count { ends[e * 4 + c] = Int32(bits.read(colorBits[mode])) } }
        if alphaBits[mode] > 0 { for e in 0..<count { ends[e * 4 + 3] = Int32(bits.read(alphaBits[mode])) } }
        // Bit de poids faible partagé par zone (mode 1) ou par extrémité (modes 0, 3, 6, 7).
        let hasP = mode == 0 || mode == 1 || mode == 3 || mode == 6 || mode == 7
        if hasP {
            if mode == 1 {
                let p = [Int32(bits.read(1)), Int32(bits.read(1))]
                for e in 0..<count { for c in 0..<3 { ends[e * 4 + c] = ends[e * 4 + c] << 1 | p[e / 2] } }
            } else {
                for e in 0..<count {
                    let p = Int32(bits.read(1))
                    for c in 0..<4 { ends[e * 4 + c] = ends[e * 4 + c] << 1 | p }
                }
            }
        }
        for e in 0..<count {
            for c in 0..<4 {
                let precision = Int32((c == 3 ? alphaBits[mode] : colorBits[mode]) + (hasP ? 1 : 0))
                if c == 3 && alphaBits[mode] == 0 {
                    ends[e * 4 + 3] = 255
                } else {
                    let v = ends[e * 4 + c] << (8 - precision)
                    ends[e * 4 + c] = v | (v >> precision)
                }
            }
        }
        let indexBits = mode == 0 || mode == 1 ? 3 : (mode == 6 ? 4 : 2)
        let secondBits = mode == 4 ? 3 : (mode == 5 ? 2 : 0)
        func zone(_ i: Int) -> UInt8 {
            switch zones {
            case 1: i == 0 ? 0x80 : 0
            case 2: twoZones[partition * 16 + i]
            default: threeZones[partition * 16 + i]
            }
        }
        var indices = SIMD16<UInt8>.zero
        for i in 0..<16 { indices[i] = UInt8(bits.read(indexBits - (zone(i) & 0x80 != 0 ? 1 : 0))) }
        let first = weights(indexBits), second = weights(secondBits)
        for i in 0..<16 {
            let e = Int(zone(i) & 3) * 8
            var colorWeight = first[Int(indices[i])]
            var alphaWeight = colorWeight
            if secondBits > 0 {
                alphaWeight = second[bits.read(secondBits - (i == 0 ? 1 : 0))]
                if swapIndices { swap(&colorWeight, &alphaWeight) }
            }
            var c = SIMD4<Float>(Float(mix(ends[e], ends[e + 4], colorWeight)), Float(mix(ends[e + 1], ends[e + 5], colorWeight)),
                                 Float(mix(ends[e + 2], ends[e + 6], colorWeight)), Float(mix(ends[e + 3], ends[e + 7], alphaWeight)))
            if rotation > 0 {
                let alpha = c.w
                c.w = c[rotation - 1]
                c[rotation - 1] = alpha
            }
            put(c / 255, i)
        }
    }
}
