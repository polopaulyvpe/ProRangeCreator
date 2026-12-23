import Foundation
import PRCore
@testable import PRImaging
import PRStorage
import simd
import XCTest

/// Conversion en PNG à l'import des .hdr, .hdri, .dds et .pfm (Paul, 2026-12-23), et cubemaps d'Unreal Engine.
final class ImportConversionTests: XCTestCase {
    private func words(_ values: [UInt32]) -> Data {
        var data = Data()
        for value in values { withUnsafeBytes(of: value.littleEndian) { data.append(contentsOf: $0) } }
        return data
    }

    /// DDS DX10 en R8G8B8A8, sans compression.
    private func dds(width: Int, height: Int, rgba: [UInt8]) -> Data {
        header(width: width, height: height, dxgi: 28, cubemap: false) + Data(rgba)
    }

    private func header(width: Int, height: Int, dxgi: UInt32, cubemap: Bool) -> Data {
        var header = [UInt32](repeating: 0, count: 37)
        header[0] = 0x2053_4444 // « DDS »
        header[1] = 124
        header[3] = UInt32(height)
        header[4] = UInt32(width)
        header[7] = 1
        header[19] = 32
        header[20] = 0x4
        header[21] = 0x3031_5844 // « DX10 »
        header[28] = cubemap ? 0xFE00 : 0
        header[32] = dxgi
        header[33] = 3
        header[34] = cubemap ? 4 : 0
        header[35] = 1
        return words(header)
    }

    /// Scène de test, dans le repère de l'app : ciel clair en haut, sol sombre en bas, repère rouge droit devant (−Z).
    private func scene(_ d: Vec3) -> SIMD4<Float> {
        if d.z < -0.9 { return [1, 0, 0, 1] }
        return d.y > 0 ? [0.5, 0.6, 0.9, 1] : [0.02, 0.02, 0.015, 1]
    }

    /// Six faces de `size` px faites dans le repère `convention` (la consultation par Y ↔ Z et par −Z est sa propre inverse).
    private func faces(_ convention: CubemapConvention, size: Int = 16) -> [ImportedImage] {
        CubemapFace.allCases.map { face in
            var pixels: [SIMD4<Float>] = []
            for y in 0..<size {
                for x in 0..<size {
                    let a = (Double(x) + 0.5) / Double(size) * 2 - 1
                    let b = (Double(y) + 0.5) / Double(size) * 2 - 1
                    let d = convention.lookup(simd_normalize(face.direction(a: a, b: b)))
                    pixels.append(scene(d))
                }
            }
            return ImportedImage(width: size, height: size, pixels: pixels)
        }
    }

    func testUnrealCubemapIsRecognisedAndArrivesUpright() {
        XCTAssertEqual(CubemapConvention.guess(faces(.unreal), fallback: .direct3D), .unreal)
        XCTAssertEqual(CubemapConvention.guess(faces(.direct3D), fallback: .direct3D), .direct3D)
        XCTAssertEqual(CubemapConvention.guess(faces(.openGL), fallback: .openGL), .openGL)

        let layer = TiledLayer(name: "cube", width: 256, height: 128)
        PanoramaImport.cubemap(faces(.unreal), into: layer, convention: .unreal)
        XCTAssertEqual(layer.pixel(x: 128, y: 64).x, 1, accuracy: 1e-3, "repère droit devant")
        XCTAssertEqual(layer.pixel(x: 128, y: 64).y, 0, accuracy: 1e-3)
        XCTAssertEqual(layer.pixel(x: 64, y: 10).z, 0.9, accuracy: 1e-3, "ciel en haut")
        XCTAssertEqual(layer.pixel(x: 64, y: 118).x, 0.02, accuracy: 1e-3, "sol en bas")
    }

    func testUnrealCaptureDDSIsOpaqueWithItsSky() throws {
        // Capture cube d'Unreal en demi-flottants : alpha = inverse de l'opacité (1 sur le ciel, 0 sur le sol).
        let size = 8
        var file = header(width: size, height: size, dxgi: 10, cubemap: true)
        for face in faces(.unreal, size: size) {
            for p in face.pixels {
                let alpha: Float = p.z > 0.5 ? 1 : 0
                for value in [Float16(p.x), Float16(p.y), Float16(p.z), Float16(alpha)] {
                    withUnsafeBytes(of: value.bitPattern.littleEndian) { file.append(contentsOf: $0) }
                }
            }
        }
        let raw = try DDSReader.read(file)
        XCTAssertEqual(raw.count, 6)
        for face in raw { for p in face.pixels { XCTAssertEqual(p.w, 1, "un cubemap est opaque") } }
        XCTAssertTrue(raw.contains { face in face.pixels.contains { $0.x > 0.01 && $0.x < 0.03 } }, "le sol garde sa couleur")

        let decoded = try ImportConversion.decode(data: file)
        XCTAssertEqual(decoded.images.count, 6)
        XCTAssertEqual(CubemapConvention.guess(decoded.images, fallback: .direct3D), .unreal)
        for face in decoded.images { for p in face.pixels { XCTAssertEqual(p.w, 1, accuracy: 1e-4) } }
    }

    func testFloatDDSAlphaIsNotTransparency() throws {
        var file = header(width: 1, height: 1, dxgi: 10, cubemap: false)
        for value in [Float16(0.5), 0.25, 0.125, 0] { withUnsafeBytes(of: value.bitPattern.littleEndian) { file.append(contentsOf: $0) } }
        let pixel = try DDSReader.read(file)[0].pixels[0]
        XCTAssertEqual(pixel, [0.5, 0.25, 0.125, 1])
    }

    private func linear(_ byte: UInt8) -> Float { ColorTransfer.toLinear(Float(byte) / 255) }

    func testOrdinaryDDSKeepsItsColours() throws {
        let rgba: [UInt8] = [200, 100, 50, 255, 0, 0, 0, 255, 255, 255, 255, 255, 10, 128, 240, 255]
        let decoded = try ImportConversion.decode(data: dds(width: 2, height: 2, rgba: rgba))
        XCTAssertEqual(decoded.format, "DDS")
        XCTAssertFalse(decoded.wasHDR)
        XCTAssertEqual(decoded.exposure, 0)
        let image = try XCTUnwrap(decoded.images.first)
        XCTAssertEqual(image.width, 2)
        for i in 0..<4 {
            let p = image.pixels[i]
            XCTAssertEqual(p.x, linear(rgba[i * 4]), accuracy: 0.004, "pixel \(i)")
            XCTAssertEqual(p.y, linear(rgba[i * 4 + 1]), accuracy: 0.004)
            XCTAssertEqual(p.z, linear(rgba[i * 4 + 2]), accuracy: 0.004)
            XCTAssertEqual(p.w, 1, accuracy: 1e-4)
        }
    }

    func testRadianceHDRIsBroughtUnderWhiteKeepingTheOrderOfLights() throws {
        // Quatre gris : 32 (une lampe), 1, 0,25 et 0,03 (valeur RGBE : mantisse 128, exposant).
        let pixels: [UInt8] = [128, 128, 128, 134, 128, 128, 128, 129, 128, 128, 128, 127, 128, 128, 128, 124]
        let data = Data("#?RADIANCE\nFORMAT=32-bit_rle_rgbe\n\n-Y 1 +X 4\n".utf8) + Data(pixels)
        let raw = try ImageDecoder.decode(data: data)
        XCTAssertGreaterThan(raw.pixels[0].x, 30, "le lecteur garde le HDR")

        let decoded = try ImportConversion.decode(data: data)
        XCTAssertEqual(decoded.format, "HDR")
        XCTAssertTrue(decoded.wasHDR)
        XCTAssertTrue(decoded.exposure >= -6 && decoded.exposure <= 6)
        let values = try XCTUnwrap(decoded.images.first).pixels.map(\.x)
        for v in values { XCTAssertTrue(v >= 0 && v <= 1.0001, "sous le blanc : \(v)") }
        XCTAssertGreaterThan(values[0], values[1])
        XCTAssertGreaterThan(values[1], values[2])
        XCTAssertGreaterThan(values[2], values[3])
        XCTAssertGreaterThan(values[3], 0, "les ombres ne sont pas bouchées")
    }

    func testPortableFloatMapIsConvertedAndPNGIsLeftAlone() throws {
        var pfm = Data("PF\n2 1\n-1.0\n".utf8)
        for value in [Float(0.2), 0.2, 0.2, 12, 10, 8] { withUnsafeBytes(of: value.bitPattern.littleEndian) { pfm.append(contentsOf: $0) } }
        let converted = try ImportConversion.decode(data: pfm)
        XCTAssertEqual(converted.format, "PFM")
        XCTAssertTrue(converted.wasHDR)

        let flat = ImportedImage(width: 2, height: 1, pixels: [[0.5, 0.25, 0.1, 1], [0, 0, 0, 1]])
        let png = try ImportConversion.png(flat, transform: DisplayTransform())
        let kept = try ImportConversion.decode(data: png)
        XCTAssertNil(kept.format, "un PNG est lu tel quel")
        XCTAssertEqual(kept.images[0].pixels[0].x, 0.5, accuracy: 0.004)
    }
}
