import Foundation
import PRCore
@testable import PRImaging
import PRStorage
import XCTest

/// Formats lus sans conversion préalable : DDS, Radiance dans toutes ses variantes, PFM.
final class FileFormatTests: XCTestCase {
    private func bytes(_ words: [UInt32]) -> Data {
        var data = Data()
        for word in words { withUnsafeBytes(of: word.littleEndian) { data.append(contentsOf: $0) } }
        return data
    }

    /// En-tête DDS avec l'extension DX10.
    private func header(width: Int, height: Int, dxgi: UInt32, cubemap: Bool = false) -> Data {
        var words = [UInt32](repeating: 0, count: 37)
        words[0] = 0x2053_4444 // « DDS »
        words[1] = 124
        words[3] = UInt32(height)
        words[4] = UInt32(width)
        words[7] = 1
        words[19] = 32
        words[20] = 0x4
        words[21] = 0x3031_5844 // « DX10 »
        words[28] = cubemap ? 0xFE00 : 0
        words[32] = dxgi
        words[33] = 3
        words[34] = cubemap ? 4 : 0
        words[35] = 1
        return bytes(words)
    }

    /// Bloc de 16 octets rempli bit à bit, poids faibles d'abord.
    private func block(_ fields: [(value: UInt64, bits: Int)]) -> Data {
        var out = [UInt8](repeating: 0, count: 16)
        var position = 0
        for field in fields {
            for b in 0..<field.bits {
                if (field.value >> UInt64(b)) & 1 == 1 { out[position / 8] |= UInt8(1 << (position % 8)) }
                position += 1
            }
        }
        return Data(out)
    }

    private func linear(_ byte: Int) -> Float { ColorTransfer.toLinear(Float(byte) / 255) }

    func testBC1() throws {
        // Rouge et bleu purs, quatre couleurs : indices 0, 1, 2, 3 sur la première ligne.
        let file = header(width: 4, height: 4, dxgi: 71) + Data([0x00, 0xF8, 0x1F, 0x00, 0b1110_0100, 0, 0, 0])
        let image = try DDSReader.read(file)[0]
        XCTAssertEqual(image.pixels[0].x, 1, accuracy: 1e-4)
        XCTAssertEqual(image.pixels[0].z, 0, accuracy: 1e-4)
        XCTAssertEqual(image.pixels[1].z, 1, accuracy: 1e-4)
        XCTAssertEqual(image.pixels[2].x, linear(170), accuracy: 0.01)
        XCTAssertEqual(image.pixels[3].z, linear(170), accuracy: 0.01)
        XCTAssertEqual(image.pixels[15].x, 1, accuracy: 1e-4)
        // Couleurs dans l'autre ordre : l'indice 3 est transparent.
        let holes = try DDSReader.read(header(width: 4, height: 4, dxgi: 71) + Data([0x1F, 0x00, 0x00, 0xF8, 0b0000_0011, 0, 0, 0]))[0]
        XCTAssertEqual(holes.pixels[0], .zero)
        XCTAssertEqual(holes.pixels[1].w, 1)
    }

    func testBC7SolidColor() throws {
        // Mode 6 : extrémités égales, sept bits et un bit commun.
        let data = block([(64, 7), (100, 7), (100, 7), (50, 7), (50, 7), (10, 7), (10, 7), (127, 7), (127, 7), (1, 1), (1, 1)])
        let image = try DDSReader.read(header(width: 4, height: 4, dxgi: 98) + data)[0]
        for p in image.pixels {
            XCTAssertEqual(p.x, linear(201), accuracy: 1e-3)
            XCTAssertEqual(p.y, linear(101), accuracy: 1e-3)
            XCTAssertEqual(p.z, linear(21), accuracy: 1e-3)
            XCTAssertEqual(p.w, 1, accuracy: 1e-4)
        }
    }

    func testBC6HSolidColor() throws {
        // Mode à deux extrémités de dix bits sans écart codé : valeurs dépliées selon la spécification.
        func expected(_ v: Int) -> Float {
            let unpacked = ((v << 16) + 0x8000) >> 10
            return Float(Float16(bitPattern: UInt16((unpacked * 31) >> 6)))
        }
        let data = block([(3, 5), (480, 10), (600, 10), (300, 10), (480, 10), (600, 10), (300, 10)])
        let image = try DDSReader.read(header(width: 4, height: 4, dxgi: 95) + data)[0]
        for p in image.pixels {
            XCTAssertEqual(p.x, expected(480), accuracy: 1e-3)
            XCTAssertEqual(p.y, expected(600), accuracy: 2e-2)
            XCTAssertEqual(p.z, expected(300), accuracy: 1e-3)
        }
        XCTAssertGreaterThan(expected(600), 1, "au-delà du blanc")
    }

    func testPlainPixelsAndCubemap() throws {
        // Octets bleu, vert, rouge, alpha.
        let image = try DDSReader.read(header(width: 2, height: 1, dxgi: 87) + Data([10, 20, 200, 255, 0, 0, 255, 255]))[0]
        XCTAssertEqual(image.pixels[0].x, linear(200), accuracy: 1e-4)
        XCTAssertEqual(image.pixels[0].z, linear(10), accuracy: 1e-4)
        // Cubemap en demi-flottants : chaque face a sa valeur, HDR comprise.
        var file = header(width: 2, height: 2, dxgi: 10, cubemap: true)
        for face in 0..<6 {
            for _ in 0..<4 {
                for value in [Float16(face) * 2, 0.5, 0.25, 1] {
                    withUnsafeBytes(of: value.bitPattern.littleEndian) { file.append(contentsOf: $0) }
                }
            }
        }
        let faces = try DDSReader.read(file)
        XCTAssertEqual(faces.count, 6)
        for (i, face) in faces.enumerated() { XCTAssertEqual(face.pixels[3], [Float(i) * 2, 0.5, 0.25, 1]) }
        XCTAssertThrowsError(try DDSReader.read(Data(file.dropLast(8))))
        XCTAssertThrowsError(try DDSReader.read(header(width: 4, height: 4, dxgi: 200)))
    }

    func testMirroredCubemapSwapsFrontAndBack() {
        let faces = (0..<6).map { i in
            ImportedImage(width: 4, height: 4, pixels: [SIMD4<Float>](repeating: [Float(i + 1), 0, 0, 1], count: 16))
        }
        func center(mirrored: Bool) -> Float {
            let layer = TiledLayer(name: "cube", width: 256, height: 128)
            PanoramaImport.cubemap(faces, into: layer, mirrored: mirrored)
            return layer.pixel(x: 128, y: 64).x
        }
        // Devant : −Z pour l'app, +Z pour un moteur de jeu.
        XCTAssertEqual(center(mirrored: false), 6)
        XCTAssertEqual(center(mirrored: true), 5)
    }

    private func radiance(_ size: String, _ pixels: [UInt8]) throws -> ImportedImage {
        try ImageDecoder.decode(data: Data("#?RADIANCE\nFORMAT=32-bit_rle_rgbe\n\n\(size)\n".utf8) + Data(pixels))
    }

    func testRadianceOrientationsAndOldCompression() throws {
        let red: [UInt8] = [128, 0, 0, 129], green: [UInt8] = [0, 128, 0, 129]
        let normal = try radiance("-Y 2 +X 1", red + green)
        XCTAssertGreaterThan(normal.pixels[0].x, 0.9)
        let flipped = try radiance("+Y 2 +X 1", red + green)
        XCTAssertGreaterThan(flipped.pixels[0].y, 0.9)
        XCTAssertGreaterThan(flipped.pixels[1].x, 0.9)
        let turned = try radiance("+X 2 -Y 1", red + green)
        XCTAssertEqual(turned.width, 2)
        XCTAssertGreaterThan(turned.pixels[0].x, 0.9)
        XCTAssertGreaterThan(turned.pixels[1].y, 0.9)
        // Ancienne compression : « répète le pixel précédent trois fois ».
        let old = try radiance("-Y 1 +X 5", red + [1, 1, 1, 3] + green)
        XCTAssertEqual(old.pixels[3], old.pixels[0])
        XCTAssertGreaterThan(old.pixels[4].y, 0.9)
    }

    func testPortableFloatMap() throws {
        var data = Data("PF\n1 2\n-1.0\n".utf8)
        for value in [Float(1), 2, 3, 40, 50, 60] { withUnsafeBytes(of: value.bitPattern.littleEndian) { data.append(contentsOf: $0) } }
        let image = try ImageDecoder.decode(data: data)
        // Le fichier commence par la ligne du bas.
        XCTAssertEqual(image.pixels[0], [40, 50, 60, 1])
        XCTAssertEqual(image.pixels[1], [1, 2, 3, 1])
    }

    func testWatercolorSettingsSurviveTheBrushFile() throws {
        let brush = try XCTUnwrap(BuiltInBrushes.all.first { $0.name == "Pinceau sec" }).settings
        let copy = try NativeBrushFile.preset(from: NativeBrushFile.data(BrushPreset(name: "Essai", settings: brush))).settings
        XCTAssertTrue(copy.isWatercolor)
        XCTAssertEqual(copy.waterDryness, brush.waterDryness)
        XCTAssertEqual(copy.waterStrength, brush.waterStrength)
    }

    func testPaintMediumSettingsSurviveTheBrushFile() throws {
        for name in ["Brosse ronde", "Crayon 8B", "Coulures"] {
            let brush = try XCTUnwrap(BuiltInBrushes.all.first { $0.name == name }, name).settings
            let copy = try NativeBrushFile.preset(from: NativeBrushFile.data(BrushPreset(name: "Essai", settings: brush))).settings
            XCTAssertEqual(copy.medium, brush.medium, name)
            XCTAssertEqual(copy.paintFlatBrush, brush.paintFlatBrush, name)
            XCTAssertEqual(copy.paintBristles, brush.paintBristles, name)
            XCTAssertEqual(copy.graphiteGrade, brush.graphiteGrade, name)
            XCTAssertEqual(copy.drips, brush.drips, name)
            XCTAssertEqual(copy.paintDryTime, brush.paintDryTime, name)
        }
    }
}
