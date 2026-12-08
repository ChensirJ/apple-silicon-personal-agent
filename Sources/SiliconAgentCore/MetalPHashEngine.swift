import Foundation
import Metal
import CoreVideo
import CoreGraphics

public enum MetalPHashError: Error, LocalizedError {
    case metalUnavailable
    case shaderCompilationFailed(String)
    case textureCreationFailed
    case commandBufferFailed

    public var errorDescription: String? {
        switch self {
        case .metalUnavailable: return "当前设备不支持 Metal GPU 计算"
        case .shaderCompilationFailed(let msg): return "Metal Shader 编译失败: \(msg)"
        case .textureCreationFailed: return "无法从 CVPixelBuffer 创建零拷贝 Metal 纹理"
        case .commandBufferFailed: return "Metal 命令缓冲执行失败"
        }
    }
}

/// 利用 Apple Silicon 统一内存零拷贝 (MTLStorageModeShared + CVMetalTextureCache)
/// 在 GPU 上计算 64-bit 感知哈希 (dHash/pHash)，避免 CPU 搬运像素数据；
/// 在无 GPU 权限的受限/无头环境下自动平滑回退到等价的 CPU 降采样实现。
public final class MetalPHashEngine: @unchecked Sendable {
    private let device: MTLDevice?
    private let commandQueue: MTLCommandQueue?
    private let downsamplePipeline: MTLComputePipelineState?
    private let hashPipeline: MTLComputePipelineState?
    private var textureCache: CVMetalTextureCache?

    // 统一内存共享缓冲区 (Zero-Copy CPU/GPU)
    private let lumaBuffer: MTLBuffer?      // 9x8 = 72 floats
    private let hashOutBuffer: MTLBuffer?   // 1x UInt64
    private let pipelineSemaphore = DispatchSemaphore(value: 2)

    public var isUsingMetalGPU: Bool {
        device != nil && downsamplePipeline != nil && hashPipeline != nil
    }

    private static let shaderSource = """
    #include <metal_stdlib>
    using namespace metal;

    // 将任意分辨率的屏幕纹理在 GPU 上直接降采样为 9x8 亮度网格（用于 64-bit 差分感知哈希）
    kernel void downsample_luma_9x8(
        texture2d<float, access::read> inTex [[texture(0)]],
        device float* outLuma [[buffer(0)]],
        uint2 gid [[thread_position_in_grid]]
    ) {
        if (gid.x >= 9 || gid.y >= 8) return;

        uint w = inTex.get_width();
        uint h = inTex.get_height();
        if (w == 0 || h == 0) {
            outLuma[gid.y * 9 + gid.x] = 0.0f;
            return;
        }

        uint cellW = max(1u, w / 9u);
        uint cellH = max(1u, h / 8u);
        uint startX = min(gid.x * cellW, w - 1u);
        uint startY = min(gid.y * cellH, h - 1u);

        float sumLuma = 0.0f;
        uint samples = 0u;
        uint stepX = max(1u, cellW / 4u);
        uint stepY = max(1u, cellH / 4u);

        for (uint dy = 0u; dy < cellH && (startY + dy) < h; dy += stepY) {
            for (uint dx = 0u; dx < cellW && (startX + dx) < w; dx += stepX) {
                float4 rgba = inTex.read(uint2(startX + dx, startY + dy));
                float luma = dot(rgba.rgb, float3(0.2126f, 0.7152f, 0.0722f));
                sumLuma += luma;
                samples += 1u;
            }
        }
        outLuma[gid.y * 9 + gid.x] = samples > 0u ? (sumLuma / float(samples)) : 0.0f;
    }

    // 根据 9x8 亮度网格计算 64-bit 水平梯度感知哈希
    kernel void compute_dhash_64(
        device const float* luma [[buffer(0)]],
        device uint64_t* outHash [[buffer(1)]],
        uint tid [[thread_position_in_grid]]
    ) {
        if (tid != 0) return;
        uint64_t h = 0ul;
        uint bitIndex = 0u;
        for (uint y = 0u; y < 8u; y++) {
            for (uint x = 0u; x < 8u; x++) {
                float left = luma[y * 9u + x];
                float right = luma[y * 9u + x + 1u];
                if (left > right) {
                    h |= (1ul << bitIndex);
                }
                bitIndex++;
            }
        }
        outHash[0] = h;
    }
    """

    public init() throws {
        if let device = MTLCreateSystemDefaultDevice(),
           let queue = device.makeCommandQueue(),
           let library = try? device.makeLibrary(source: Self.shaderSource, options: nil),
           let downFn = library.makeFunction(name: "downsample_luma_9x8"),
           let hashFn = library.makeFunction(name: "compute_dhash_64"),
           let downPipe = try? device.makeComputePipelineState(function: downFn),
           let hashPipe = try? device.makeComputePipelineState(function: hashFn),
           let lumaBuf = device.makeBuffer(length: 9 * 8 * MemoryLayout<Float>.stride, options: .storageModeShared),
           let hashBuf = device.makeBuffer(length: MemoryLayout<UInt64>.stride, options: .storageModeShared) {
            self.device = device
            self.commandQueue = queue
            self.downsamplePipeline = downPipe
            self.hashPipeline = hashPipe
            self.lumaBuffer = lumaBuf
            self.hashOutBuffer = hashBuf

            var cache: CVMetalTextureCache?
            CVMetalTextureCacheCreate(kCFAllocatorDefault, nil, device, nil, &cache)
            self.textureCache = cache
        } else {
            self.device = nil
            self.commandQueue = nil
            self.downsamplePipeline = nil
            self.hashPipeline = nil
            self.lumaBuffer = nil
            self.hashOutBuffer = nil
            self.textureCache = nil
        }
    }

    /// 零拷贝计算 CVPixelBuffer (IOSurface) 的 64-bit 感知哈希
    public func computeHash(pixelBuffer: CVPixelBuffer) throws -> UInt64 {
        pipelineSemaphore.wait()
        defer { pipelineSemaphore.signal() }

        let width = CVPixelBufferGetWidth(pixelBuffer)
        let height = CVPixelBufferGetHeight(pixelBuffer)
        guard width > 0, height > 0 else {
            throw MetalPHashError.textureCreationFailed
        }

        if let device,
           let queue = commandQueue,
           let downPipe = downsamplePipeline,
           let hashPipe = hashPipeline,
           let lumaBuf = lumaBuffer,
           let hashBuf = hashOutBuffer {
            let texture: MTLTexture
            if let cache = textureCache, CVPixelBufferGetIOSurface(pixelBuffer) != nil {
                var cvTex: CVMetalTexture?
                let status = CVMetalTextureCacheCreateTextureFromImage(
                    kCFAllocatorDefault,
                    cache,
                    pixelBuffer,
                    nil,
                    .bgra8Unorm,
                    width,
                    height,
                    0,
                    &cvTex
                )
                if status == kCVReturnSuccess, let cvTex, let metalTex = CVMetalTextureGetTexture(cvTex) {
                    texture = metalTex
                } else {
                    texture = try makeFallbackTexture(device: device, from: pixelBuffer)
                }
            } else {
                texture = try makeFallbackTexture(device: device, from: pixelBuffer)
            }

            return try dispatchHash(
                queue: queue,
                downPipe: downPipe,
                hashPipe: hashPipe,
                lumaBuf: lumaBuf,
                hashBuf: hashBuf,
                texture: texture
            )
        }

        return computeHashCPUFallback(pixelBuffer: pixelBuffer)
    }

    private func makeFallbackTexture(device: MTLDevice, from pixelBuffer: CVPixelBuffer) throws -> MTLTexture {
        let width = CVPixelBufferGetWidth(pixelBuffer)
        let height = CVPixelBufferGetHeight(pixelBuffer)
        let desc = MTLTextureDescriptor.texture2DDescriptor(
            pixelFormat: .bgra8Unorm,
            width: width,
            height: height,
            mipmapped: false
        )
        desc.usage = [.shaderRead]
        desc.storageMode = .shared

        guard let tex = device.makeTexture(descriptor: desc) else {
            throw MetalPHashError.textureCreationFailed
        }

        CVPixelBufferLockBaseAddress(pixelBuffer, .readOnly)
        defer { CVPixelBufferUnlockBaseAddress(pixelBuffer, .readOnly) }

        if let baseAddress = CVPixelBufferGetBaseAddress(pixelBuffer) {
            let bytesPerRow = CVPixelBufferGetBytesPerRow(pixelBuffer)
            tex.replace(
                region: MTLRegionMake2D(0, 0, width, height),
                mipmapLevel: 0,
                withBytes: baseAddress,
                bytesPerRow: bytesPerRow
            )
        }
        return tex
    }

    private func dispatchHash(
        queue: MTLCommandQueue,
        downPipe: MTLComputePipelineState,
        hashPipe: MTLComputePipelineState,
        lumaBuf: MTLBuffer,
        hashBuf: MTLBuffer,
        texture: MTLTexture
    ) throws -> UInt64 {
        guard let cmdBuffer = queue.makeCommandBuffer(),
              let encoder = cmdBuffer.makeComputeCommandEncoder() else {
            throw MetalPHashError.commandBufferFailed
        }

        encoder.setComputePipelineState(downPipe)
        encoder.setTexture(texture, index: 0)
        encoder.setBuffer(lumaBuf, offset: 0, index: 0)
        encoder.dispatchThreads(MTLSize(width: 9, height: 8, depth: 1),
                                threadsPerThreadgroup: MTLSize(width: 9, height: 8, depth: 1))

        encoder.setComputePipelineState(hashPipe)
        encoder.setBuffer(lumaBuf, offset: 0, index: 0)
        encoder.setBuffer(hashBuf, offset: 0, index: 1)
        encoder.dispatchThreads(MTLSize(width: 1, height: 1, depth: 1),
                                threadsPerThreadgroup: MTLSize(width: 1, height: 1, depth: 1))

        encoder.endEncoding()
        cmdBuffer.commit()
        cmdBuffer.waitUntilCompleted()

        if let error = cmdBuffer.error {
            throw error
        }

        return hashBuf.contents().load(as: UInt64.self)
    }

    /// 无 GPU 权限的沙箱/无头环境回退（与 Metal Kernel 完全一致的 9x8 亮度 dHash 算法）
    private func computeHashCPUFallback(pixelBuffer: CVPixelBuffer) -> UInt64 {
        let w = CVPixelBufferGetWidth(pixelBuffer)
        let h = CVPixelBufferGetHeight(pixelBuffer)
        CVPixelBufferLockBaseAddress(pixelBuffer, .readOnly)
        defer { CVPixelBufferUnlockBaseAddress(pixelBuffer, .readOnly) }

        guard let rawBase = CVPixelBufferGetBaseAddress(pixelBuffer) else { return 0 }
        let base = rawBase.assumingMemoryBound(to: UInt8.self)
        let bpr = CVPixelBufferGetBytesPerRow(pixelBuffer)

        var luma = [Float](repeating: 0, count: 9 * 8)
        let cellW = max(1, w / 9)
        let cellH = max(1, h / 8)
        let stepX = max(1, cellW / 4)
        let stepY = max(1, cellH / 4)

        for gy in 0..<8 {
            for gx in 0..<9 {
                let startX = min(gx * cellW, w - 1)
                let startY = min(gy * cellH, h - 1)
                var sum: Float = 0
                var samples = 0
                var dy = 0
                while dy < cellH && (startY + dy) < h {
                    var dx = 0
                    while dx < cellW && (startX + dx) < w {
                        let offset = (startY + dy) * bpr + (startX + dx) * 4
                        let b = Float(base[offset + 0]) / 255.0
                        let g = Float(base[offset + 1]) / 255.0
                        let r = Float(base[offset + 2]) / 255.0
                        sum += 0.2126 * r + 0.7152 * g + 0.0722 * b
                        samples += 1
                        dx += stepX
                    }
                    dy += stepY
                }
                luma[gy * 9 + gx] = samples > 0 ? (sum / Float(samples)) : 0
            }
        }

        var result: UInt64 = 0
        var bitIndex: UInt64 = 0
        for y in 0..<8 {
            for x in 0..<8 {
                if luma[y * 9 + x] > luma[y * 9 + x + 1] {
                    result |= (1 << bitIndex)
                }
                bitIndex += 1
            }
        }
        return result
    }

    /// 计算两个 64-bit 感知哈希的汉明距离 (0 = 完全相同, 64 = 完全不同)
    public static func hammingDistance(_ a: UInt64, _ b: UInt64) -> Int {
        (a ^ b).nonzeroBitCount
    }
}
