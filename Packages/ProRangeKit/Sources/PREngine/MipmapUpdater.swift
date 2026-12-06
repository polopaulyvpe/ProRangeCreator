import Metal
import PRCore
import PRStorage

/// Mipmaps recalculées seulement sous les tuiles modifiées, au lieu de toute la texture 8K à chaque image.
/// Chaque niveau est la moyenne 2 × 2 du niveau précédent (filtre boîte, comme `generateMipmaps`).
/// Référence CPU : `MipmapUpdater.downsample` (testée contre le GPU).
public final class MipmapUpdater {
    private let pipeline: any MTLComputePipelineState
    private let device: any MTLDevice

    public init?(device: any MTLDevice) {
        guard let library = try? device.makeLibrary(source: Self.kernels, options: nil),
              let function = library.makeFunction(name: "downsampleBlocks"),
              let pipeline = try? device.makeComputePipelineState(function: function) else { return nil }
        self.device = device
        self.pipeline = pipeline
    }

    /// Encode la mise à jour des niveaux 1… de `levels` (une vue par niveau) sous les tuiles données.
    /// `tileSide` : côté d'une tuile au niveau 0, en texels.
    func encode(levels: [any MTLTexture], tileSide: Int, tiles: Set<TileCoord>, commands: any MTLCommandBuffer) {
        guard levels.count > 1, !tiles.isEmpty else { return }
        for level in 1..<levels.count {
            let size = max(1, tileSide >> level)
            var blocks = Set<SIMD2<Int32>>()
            for coord in tiles {
                blocks.insert(SIMD2<Int32>(Int32((coord.x * tileSide) >> level), Int32((coord.y * tileSide) >> level)))
            }
            let list = blocks.map { SIMD4<Int32>($0.x, $0.y, Int32(size), 0) }
            guard let encoder = commands.makeComputeCommandEncoder() else { return }
            encoder.setComputePipelineState(pipeline)
            encoder.setTexture(levels[level - 1], index: 0)
            encoder.setTexture(levels[level], index: 1)
            let bytes = list.count * MemoryLayout<SIMD4<Int32>>.stride
            if bytes <= 4096 {
                list.withUnsafeBytes { encoder.setBytes($0.baseAddress!, length: bytes, index: 0) }
            } else if let buffer = device.makeBuffer(bytes: list, length: bytes, options: .storageModeShared) {
                encoder.setBuffer(buffer, offset: 0, index: 0)
            } else {
                encoder.endEncoding()
                return
            }
            let side = min(16, size)
            let groups = (size + side - 1) / side
            encoder.dispatchThreadgroups(MTLSize(width: groups, height: groups, depth: list.count),
                                         threadsPerThreadgroup: MTLSize(width: side, height: side, depth: 1))
            encoder.endEncoding()
        }
    }

    /// Référence CPU : niveau suivant (moyenne 2 × 2, bords répétés) d'une image RGBA de `width` × `height`.
    public static func downsample(_ pixels: [SIMD4<Float>], width: Int, height: Int) -> [SIMD4<Float>] {
        let w = max(1, width / 2), h = max(1, height / 2)
        var out = [SIMD4<Float>](repeating: .zero, count: w * h)
        for y in 0..<h {
            for x in 0..<w {
                let x0 = min(2 * x, width - 1), x1 = min(2 * x + 1, width - 1)
                let y0 = min(2 * y, height - 1), y1 = min(2 * y + 1, height - 1)
                out[y * w + x] = (pixels[y0 * width + x0] + pixels[y0 * width + x1]
                                  + pixels[y1 * width + x0] + pixels[y1 * width + x1]) * 0.25
            }
        }
        return out
    }

    static let kernels = """
    #include <metal_stdlib>
    using namespace metal;

    // Un bloc carré par plan z (x, y, côté) dans les coordonnées du niveau écrit.
    kernel void downsampleBlocks(texture2d<float, access::read> src [[texture(0)]],
                                 texture2d<float, access::write> dst [[texture(1)]],
                                 constant int4* blocks [[buffer(0)]],
                                 uint3 gid [[thread_position_in_grid]]) {
        int4 b = blocks[gid.z];
        if (int(gid.x) >= b.z || int(gid.y) >= b.z) { return; }
        uint2 p = uint2(b.x + int(gid.x), b.y + int(gid.y));
        if (p.x >= dst.get_width() || p.y >= dst.get_height()) { return; }
        uint w = src.get_width() - 1;
        uint h = src.get_height() - 1;
        uint x0 = min(p.x * 2, w), x1 = min(p.x * 2 + 1, w);
        uint y0 = min(p.y * 2, h), y1 = min(p.y * 2 + 1, h);
        float4 sum = src.read(uint2(x0, y0)) + src.read(uint2(x1, y0)) + src.read(uint2(x0, y1)) + src.read(uint2(x1, y1));
        dst.write(sum * 0.25, p);
    }
    """
}
