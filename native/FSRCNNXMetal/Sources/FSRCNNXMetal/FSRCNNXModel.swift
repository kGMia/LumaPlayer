// SPDX-License-Identifier: GPL-3.0-or-later
import Foundation
import CoreVideo
import Metal
import MetalPerformanceShaders
import MetalPerformanceShadersGraph

public enum FSRCNNXTier: Int, Sendable { case fast8 = 8, quality16 = 16 }
public enum FSRError: Error { case unavailable(String) }
struct FSRLayer: Decodable {
    let name: String, input: String
    let shape: [Int], weights: [Float], bias: [Float], alpha: [Float]
    let skip: String?
}
struct FSRWeights: Decodable {
    let format: Int, tier: Int
    let layout: String, subpixelOrder: String, sha256: String
    let layers: [FSRLayer]
    private static func locateJSON(_ name: String) -> URL? {
        let fm = FileManager.default
        if let u = Bundle.main.url(forResource: name, withExtension: "json", subdirectory: "Models"), fm.fileExists(atPath: u.path) { return u }
        if let u = Bundle.main.url(forResource: name, withExtension: "json", subdirectory: "Resources"), fm.fileExists(atPath: u.path) { return u }
        if let resURL = Bundle.main.resourceURL {
            for rel in [
                "FSRCNNXMetal_FSRCNNXMetal.bundle/Contents/Resources/Resources/\(name).json",
                "FSRCNNXMetal_FSRCNNXMetal.bundle/Resources/\(name).json",
                "Models/\(name).json",
                "Resources/\(name).json"
            ] {
                let candidate = resURL.appendingPathComponent(rel)
                if fm.fileExists(atPath: candidate.path) { return candidate }
            }
        }
        let sourceRelative = URL(fileURLWithPath: #filePath)
            .deletingLastPathComponent()
            .appendingPathComponent("Resources/\(name).json")
        if fm.fileExists(atPath: sourceRelative.path) { return sourceRelative }
        return nil
    }
    private static let cacheLock = NSLock()
    nonisolated(unsafe) private static var cachedWeights: [FSRCNNXTier: FSRWeights] = [:]

    static func load(_ tier: FSRCNNXTier) throws -> FSRWeights {
        cacheLock.lock()
        if let hit = cachedWeights[tier] {
            cacheLock.unlock()
            return hit
        }
        cacheLock.unlock()
        let name = "fsrcnnx\(tier.rawValue)"
        guard let url = locateJSON(name) ?? Bundle.module.url(forResource: name, withExtension: "json", subdirectory: "Resources") else {
            throw FSRError.unavailable("Model resource missing")
        }
        let w = try JSONDecoder().decode(FSRWeights.self, from: Data(contentsOf: url))
        guard w.format == 1, w.tier == tier.rawValue, w.layout == "HWIO", w.subpixelOrder == "x*2+y", w.layers.count == 7 else {throw FSRError.unavailable("Model format mismatch")}
        cacheLock.lock()
        cachedWeights[tier] = w
        cacheLock.unlock()
        return w
    }
}

private struct BufferSlot {
    let input: MTLBuffer
    let output: MTLBuffer
    let inputData: MPSGraphTensorData
    let outputData: MPSGraphTensorData
}

/// Shader pipelines are independent of resolution/tier. Keep one device's pair,
/// never frame surfaces or graph workspaces. Every cache access is locked.
private enum FSRKernelCache {
    private static let lock = NSLock()
    nonisolated(unsafe) private static var cached: (UInt64, MTLComputePipelineState, MTLComputePipelineState)?
    static func pipelines(device: MTLDevice, source: String, fallback: URL?) throws -> (MTLComputePipelineState, MTLComputePipelineState) {
        lock.lock(); defer { lock.unlock() }
        if let cached, cached.0 == device.registryID { return (cached.1, cached.2) }
        let library: MTLLibrary
        if let compiled = try? device.makeLibrary(source: source, options: nil) { library = compiled }
        else if let fallback, let bundled = try? device.makeLibrary(URL: fallback) { library = bundled }
        else { library = try device.makeDefaultLibrary(bundle: Bundle.module) }
        guard let read = library.makeFunction(name: "fsrReadLuma"),
              let write = library.makeFunction(name: "fsrWriteNV12") else { throw FSRError.unavailable("Metal kernels missing") }
        let pair = try (device.makeComputePipelineState(function: read), device.makeComputePipelineState(function: write))
        cached = (device.registryID, pair.0, pair.1)
        return pair
    }
}

/// Bounded LRU + on-disk `.mpsgraphpackage` cache of compiled MPSGraphExecutable instances.
/// Eliminates 200-500 ms graph recompilation stalls across cold launches and episode switches.
private enum FSRExecutableCache {
    struct Key: Hashable {
        let deviceID: UInt64
        let width: Int
        let height: Int
        let tier: Int
        let weightsSHA: String
    }
    private static let lock = NSLock()
    private static let maxEntries = 3
    private static let maxDiskPackages = 12
    private static let diskQueue = DispatchQueue(label: "org.iive.fsrcnnx.diskcache", qos: .utility)
    nonisolated(unsafe) private static var entries: [Key: MPSGraphExecutable] = [:]
    nonisolated(unsafe) private static var order: [Key] = []
    private static let memoryPressureSource: DispatchSourceMemoryPressure = {
        let source = DispatchSource.makeMemoryPressureSource(eventMask: [.warning, .critical], queue: diskQueue)
        source.setEventHandler {
            lock.lock()
            entries.removeAll()
            order.removeAll()
            lock.unlock()
        }
        source.resume()
        return source
    }()

    private static var cacheDirectory: URL? {
        guard let caches = FileManager.default.urls(for: .cachesDirectory, in: .userDomainMask).first else { return nil }
        let bundleID = Bundle.main.bundleIdentifier ?? "com.lumaplayer.app"
        return caches.appendingPathComponent(bundleID, isDirectory: true)
            .appendingPathComponent("mpsgraph", isDirectory: true)
            .appendingPathComponent("fsrcnnx", isDirectory: true)
    }

    private static func packageURL(for key: Key) -> URL? {
        guard let dir = cacheDirectory else { return nil }
        let osVer = ProcessInfo.processInfo.operatingSystemVersion
        let osTag = "\(osVer.majorVersion)_\(osVer.minorVersion)_\(osVer.patchVersion)"
        let shaPrefix = String(key.weightsSHA.prefix(12))
        let name = "fsr_t\(key.tier)_\(key.width)x\(key.height)_dev\(key.deviceID)_os\(osTag)_\(shaPrefix).mpsgraphpackage"
        return dir.appendingPathComponent(name, isDirectory: true)
    }

    private static func pruneDiskCacheIfNeeded() {
        guard let dir = cacheDirectory else { return }
        let fm = FileManager.default
        guard let urls = try? fm.contentsOfDirectory(at: dir, includingPropertiesForKeys: [.contentModificationDateKey], options: [.skipsHiddenFiles]) else { return }
        let pkgs = urls.filter { $0.pathExtension == "mpsgraphpackage" }
        guard pkgs.count > maxDiskPackages else { return }
        let sorted = pkgs.sorted {
            let a = (try? $0.resourceValues(forKeys: [.contentModificationDateKey]).contentModificationDate) ?? .distantPast
            let b = (try? $1.resourceValues(forKeys: [.contentModificationDateKey]).contentModificationDate) ?? .distantPast
            return a < b
        }
        for old in sorted.prefix(pkgs.count - maxDiskPackages) {
            try? fm.removeItem(at: old)
        }
    }

    static func contains(_ key: Key) -> Bool {
        lock.lock(); defer { lock.unlock() }
        return entries[key] != nil
    }

    static func executable(for key: Key, build: () throws -> MPSGraphExecutable) throws -> MPSGraphExecutable {
        _ = memoryPressureSource
        lock.lock()
        if let hit = entries[key] {
            if let idx = order.firstIndex(of: key) {
                order.remove(at: idx)
                order.append(key)
            }
            lock.unlock()
            return hit
        }
        lock.unlock()

        var resolvedExecutable: MPSGraphExecutable? = nil
        if #available(macOS 14.0, *), let pkgURL = packageURL(for: key), FileManager.default.fileExists(atPath: pkgURL.path) {
            let desc = MPSGraphCompilationDescriptor()
            desc.optimizationLevel = .level1
            resolvedExecutable = MPSGraphExecutable(package: pkgURL, descriptor: desc)
        }

        let compiled: MPSGraphExecutable
        let shouldSerialize: Bool
        if let loaded = resolvedExecutable {
            compiled = loaded
            shouldSerialize = false
        } else {
            compiled = try build()
            shouldSerialize = true
        }

        if shouldSerialize, #available(macOS 14.0, *), let dir = cacheDirectory, let pkgURL = packageURL(for: key) {
            // Serialize synchronously into a temp package before returning `compiled` for inference
            // so `serialize(package:)` never races `encode(to:)` and partial writes cannot corrupt cache.
            let fm = FileManager.default
            try? fm.createDirectory(at: dir, withIntermediateDirectories: true)
            if !fm.fileExists(atPath: pkgURL.path) {
                let tmpURL = dir.appendingPathComponent(pkgURL.lastPathComponent + ".\(UUID().uuidString.prefix(8)).tmp", isDirectory: true)
                let serDesc = MPSGraphExecutableSerializationDescriptor()
                serDesc.append = false
                compiled.serialize(package: tmpURL, descriptor: serDesc)
                if !fm.fileExists(atPath: pkgURL.path) {
                    try? fm.moveItem(at: tmpURL, to: pkgURL)
                } else {
                    try? fm.removeItem(at: tmpURL)
                }
                diskQueue.async { pruneDiskCacheIfNeeded() }
            }
        }

        lock.lock()
        if entries[key] == nil {
            entries[key] = compiled
            order.append(key)
            while order.count > maxEntries {
                let evicted = order.removeFirst()
                entries.removeValue(forKey: evicted)
            }
        }
        let resolved = entries[key] ?? compiled
        lock.unlock()
        return resolved
    }
}

/// Double-buffered per-worker GPU workspace with pre-bound tensor descriptors.
/// Two ring slots allow CPU command encoding for Frame N+1 to overlap GPU execution of Frame N.
public final class FSRCNNXModel {
    public let width: Int, height: Int
    let weights: FSRWeights
    private let device: MTLDevice, queue: MTLCommandQueue
    private let executable: MPSGraphExecutable
    private let slots: [BufferSlot]
    private var slotIndex = 0
    private let inflightSemaphore = DispatchSemaphore(value: 2)
    private var frameCount: UInt64 = 0
    // Serial caller. GPU span includes scheduling gaps between graph submissions;
    // it is not shader-only time and overlaps the CPU wait below.
    public private(set) var lastTiming: (gpuSpanMS: Double, cpuWaitMS: Double)?
    private let readLuma: MTLComputePipelineState, writeNV12: MTLComputePipelineState
    private let cache: CVMetalTextureCache
    private var inputs8Bit: CVPixelBufferPool?
    private var outputs8Bit: CVPixelBufferPool?
    private var inputs10Bit: CVPixelBufferPool?
    private var outputs10Bit: CVPixelBufferPool?
    public init(device: MTLDevice, width: Int, height: Int, tier: FSRCNNXTier = .fast8) throws {
        guard width > 0, height > 0, width <= 4096, height <= 4096, width % 2 == 0, height % 2 == 0,
              let queue = device.makeCommandQueue() else {throw FSRError.unavailable("Invalid dimensions or GPU queue")}
        let inShape: [NSNumber] = [1, NSNumber(value: height), NSNumber(value: width), 1]
        let outShape: [NSNumber] = [1, NSNumber(value: height), NSNumber(value: width), 4]
        var builtSlots: [BufferSlot] = []
        builtSlots.reserveCapacity(2)
        for _ in 0..<2 {
            guard let input = device.makeBuffer(length: width * height * 2, options: .storageModePrivate),
                  let output = device.makeBuffer(length: width * height * 4 * 2, options: .storageModePrivate) else {
                throw FSRError.unavailable("Invalid dimensions or GPU memory")
            }
            builtSlots.append(BufferSlot(input: input, output: output,
                inputData: MPSGraphTensorData(input, shape: inShape, dataType: .float16),
                outputData: MPSGraphTensorData(output, shape: outShape, dataType: .float16)))
        }
        slots = builtSlots
        self.device=device;self.queue=queue;self.width=width;self.height=height
        weights=try FSRWeights.load(tier)
        let shaderSource = """
        #include <metal_stdlib>
        using namespace metal;
        kernel void fsrReadLuma(texture2d<half,access::read> y [[texture(0)]],
                                device half *out [[buffer(0)]],
                                constant float &lumaScale [[buffer(1)]],
                                uint2 gid [[thread_position_in_grid]]) {
            if(gid.x>=y.get_width() || gid.y>=y.get_height()) return;
            float sampleY = clamp(float(y.read(gid).r) * lumaScale, 0.0f, 1.0f);
            out[gid.y*y.get_width()+gid.x]=half(sampleY);
        }
        // Fused 2x2-block output kernel: 1 thread per input pixel writes 4 luma + 1 chroma.
        // chromaParams: .x = input UV shift, .y = input scale (1.0 for 8-bit, 257/256 for P010),
        // .z = splitRatio in [0, 1], .w = origUV shift.
        static inline float fsrEncodeOut(float v, bool is10Bit) {
            if (is10Bit) {
                return clamp(rint(v * 1020.0f), 0.0f, 1023.0f) * (64.0f / 65535.0f);
            }
            return clamp(v, 0.0f, 1.0f);
        }
        kernel void fsrWriteNV12(device const half4 *subpixel [[buffer(0)]],
                                 texture2d<half,access::sample> sourceUV [[texture(0)]],
                                 texture2d<float,access::write> y [[texture(1)]],
                                 texture2d<float,access::write> uv [[texture(2)]],
                                 texture2d<half,access::sample> origY [[texture(3)]],
                                 texture2d<half,access::sample> origUV [[texture(4)]],
                                 texture2d<half,access::sample> sourceY [[texture(5)]],
                                 constant float4 &chromaParams [[buffer(1)]],
                                 uint2 gid [[thread_position_in_grid]]) {
            uint uvW = uv.get_width();
            uint uvH = uv.get_height();
            if (gid.x >= uvW || gid.y >= uvH) return;
            constexpr sampler s(coord::normalized,address::clamp_to_edge,filter::linear);
            uint2 base = gid << 1;
            float invW = 1.0f / float(y.get_width());
            float invH = 1.0f / float(y.get_height());
            float2 invSrcY = float2(1.0f / float(sourceY.get_width()), 1.0f / float(sourceY.get_height()));
            float2 blockCenter = (float2(gid) + 0.5f) / float2(uvW, uvH);

            float yC = clamp(float(sourceY.sample(s, blockCenter).r) * chromaParams.y, 0.0f, 1.0f);
            float yL = clamp(float(sourceY.sample(s, blockCenter + float2(-invSrcY.x, 0.0f)).r) * chromaParams.y, 0.0f, 1.0f);
            float yR = clamp(float(sourceY.sample(s, blockCenter + float2( invSrcY.x, 0.0f)).r) * chromaParams.y, 0.0f, 1.0f);
            float yT = clamp(float(sourceY.sample(s, blockCenter + float2(0.0f, -invSrcY.y)).r) * chromaParams.y, 0.0f, 1.0f);
            float yB = clamp(float(sourceY.sample(s, blockCenter + float2(0.0f,  invSrcY.y)).r) * chromaParams.y, 0.0f, 1.0f);
            float minY = min(yC, min(min(yL, yR), min(yT, yB)));
            float maxY = max(yC, max(max(yL, yR), max(yT, yB)));
            float arMargin = 0.018f;
            float loY = max(0.0f, minY - arMargin);
            float hiY = min(1.0f, maxY + arMargin);

            half4 sp = subpixel[gid.y * uvW + gid.x];
            float splitRatio = chromaParams.z;
            float fy00 = clamp(float(sp[0]), 0.0f, 1.0f);
            float fy01 = clamp(float(sp[1]), 0.0f, 1.0f);
            float fy10 = clamp(float(sp[2]), 0.0f, 1.0f);
            float fy11 = clamp(float(sp[3]), 0.0f, 1.0f);
            half y00 = half(mix(fy00, clamp(fy00, loY, hiY), 0.75f));
            half y01 = half(mix(fy01, clamp(fy01, loY, hiY), 0.75f));
            half y10 = half(mix(fy10, clamp(fy10, loY, hiY), 0.75f));
            half y11 = half(mix(fy11, clamp(fy11, loY, hiY), 0.75f));
            if (splitRatio > 0.0f) {
                float u0 = (float(base.x) + 0.5f) * invW;
                float u1 = (float(base.x + 1) + 0.5f) * invW;
                float v0 = (float(base.y) + 0.5f) * invH;
                float v1 = (float(base.y + 1) + 0.5f) * invH;
                if (u0 < splitRatio) {
                    y00 = half(clamp(float(origY.sample(s, float2(u0, v0)).r) * chromaParams.y, 0.0f, 1.0f));
                    y01 = half(clamp(float(origY.sample(s, float2(u0, v1)).r) * chromaParams.y, 0.0f, 1.0f));
                }
                if (u1 < splitRatio) {
                    y10 = half(clamp(float(origY.sample(s, float2(u1, v0)).r) * chromaParams.y, 0.0f, 1.0f));
                    y11 = half(clamp(float(origY.sample(s, float2(u1, v1)).r) * chromaParams.y, 0.0f, 1.0f));
                }
            }
            bool is10Bit = (chromaParams.y > 1.001f);
            y.write(float4(fsrEncodeOut(float(y00), is10Bit), 0.0f, 0.0f, 1.0f), uint2(base.x,     base.y));
            y.write(float4(fsrEncodeOut(float(y01), is10Bit), 0.0f, 0.0f, 1.0f), uint2(base.x,     base.y + 1));
            y.write(float4(fsrEncodeOut(float(y10), is10Bit), 0.0f, 0.0f, 1.0f), uint2(base.x + 1, base.y));
            y.write(float4(fsrEncodeOut(float(y11), is10Bit), 0.0f, 0.0f, 1.0f), uint2(base.x + 1, base.y + 1));
            float2 pos = blockCenter;
            bool useOrigUV = (splitRatio > 0.0f && pos.x < splitRatio);
            float2 chroma;
            if (useOrigUV) {
                float2 opos = pos;
                opos.x += chromaParams.w / float(origUV.get_width());
                chroma = clamp(float2(origUV.sample(s, opos).rg) * chromaParams.y, 0.0f, 1.0f);
            } else {
                float2 invSrcUV = float2(1.0f / float(sourceUV.get_width()), 1.0f / float(sourceUV.get_height()));
                float2 uvPos = pos;
                uvPos.x += chromaParams.x * invSrcUV.x;
                float2 cC = clamp(float2(sourceUV.sample(s, uvPos).rg) * chromaParams.y, 0.0f, 1.0f);

                float2 cL = clamp(float2(sourceUV.sample(s, uvPos + float2(-invSrcUV.x, 0.0f)).rg) * chromaParams.y, 0.0f, 1.0f);
                float2 cR = clamp(float2(sourceUV.sample(s, uvPos + float2( invSrcUV.x, 0.0f)).rg) * chromaParams.y, 0.0f, 1.0f);
                float2 cT = clamp(float2(sourceUV.sample(s, uvPos + float2(0.0f, -invSrcUV.y)).rg) * chromaParams.y, 0.0f, 1.0f);
                float2 cB = clamp(float2(sourceUV.sample(s, uvPos + float2(0.0f,  invSrcUV.y)).rg) * chromaParams.y, 0.0f, 1.0f);

                float yCL = clamp(float(sourceY.sample(s, pos + float2(-invSrcUV.x, 0.0f)).r) * chromaParams.y, 0.0f, 1.0f);
                float yCR = clamp(float(sourceY.sample(s, pos + float2( invSrcUV.x, 0.0f)).r) * chromaParams.y, 0.0f, 1.0f);
                float yCT = clamp(float(sourceY.sample(s, pos + float2(0.0f, -invSrcUV.y)).r) * chromaParams.y, 0.0f, 1.0f);
                float yCB = clamp(float(sourceY.sample(s, pos + float2(0.0f,  invSrcUV.y)).r) * chromaParams.y, 0.0f, 1.0f);

                float meanY = 0.2f * (yC + yCL + yCR + yCT + yCB);
                float2 meanC = 0.2f * (cC + cL + cR + cT + cB);
                float dYC = yC - meanY, dYL = yCL - meanY, dYR = yCR - meanY, dYT = yCT - meanY, dYB = yCB - meanY;
                float varY = dYC * dYC + dYL * dYL + dYR * dYR + dYT * dYT + dYB * dYB;
                float2 covYC = dYC * (cC - meanC) + dYL * (cL - meanC) + dYR * (cR - meanC) + dYT * (cT - meanC) + dYB * (cB - meanC);

                float2 beta = (varY > 1e-4f) ? clamp(covYC / (varY + 2e-3f), float2(-1.15f), float2(1.15f)) : float2(0.0f);
                float yHR = 0.25f * (float(y00) + float(y01) + float(y10) + float(y11));
                float2 cPred = cC + beta * (yHR - yC);
                float2 minC = min(cC, min(min(cL, cR), min(cT, cB)));
                float2 maxC = max(cC, max(max(cL, cR), max(cT, cB)));
                chroma = clamp(cPred, minC, maxC);
            }
            uv.write(float4(fsrEncodeOut(chroma.x, is10Bit), fsrEncodeOut(chroma.y, is10Bit), 0.0f, 1.0f), gid);
        }
        """
        (readLuma, writeNV12) = try FSRKernelCache.pipelines(device: device, source: shaderSource, fallback: Self.locateMetallib())
        var textureCache:CVMetalTextureCache?
        guard CVMetalTextureCacheCreate(nil,nil,device,nil,&textureCache)==kCVReturnSuccess,let textureCache else {throw FSRError.unavailable("Texture cache")}
        cache=textureCache
        let cacheKey = FSRExecutableCache.Key(deviceID: device.registryID, width: width, height: height, tier: tier.rawValue, weightsSHA: weights.sha256)
        let loadedWeights = weights
        executable = try FSRExecutableCache.executable(for: cacheKey) {
            let graph=MPSGraph(), shape:[NSNumber]=inShape
            let tensor=graph.placeholder(shape:shape,dataType:.float16,name:"luma")
            var tensors=["input":tensor]
            func constant(_ values:[Float],_ shape:[Int])->MPSGraphTensor {
                let halves=values.map{Float16($0)}
                let bytes=halves.withUnsafeBytes{Data($0)}
                return graph.constant(bytes,shape:shape.map{NSNumber(value:$0)},dataType:.float16)
            }
            for layer in loadedWeights.layers {
                guard layer.shape.count==4,layer.weights.count==layer.shape.reduce(1,*),
                      layer.bias.count==layer.shape[3], let source=tensors[layer.input] else {throw FSRError.unavailable("Invalid layer \(layer.name)")}
                let radius=layer.shape[0]/2
                let padded=radius==0 ? source : graph.padTensor(source,with:.clampToEdge,
                    leftPadding:[0,NSNumber(value:radius),NSNumber(value:radius),0],
                    rightPadding:[0,NSNumber(value:radius),NSNumber(value:radius),0],constantValue:0,name:nil)
                let descriptor=MPSGraphConvolution2DOpDescriptor(strideInX:1,strideInY:1,dilationRateInX:1,dilationRateInY:1,groups:1,paddingLeft:0,paddingRight:0,paddingTop:0,paddingBottom:0,paddingStyle:.explicit,dataLayout:.NHWC,weightsLayout:.HWIO)!
                var value=graph.convolution2D(padded,weights:constant(layer.weights,layer.shape),descriptor:descriptor,name:layer.name)
                value=graph.addition(value,constant(layer.bias,[1,1,1,layer.bias.count]),name:nil)
                if let skip=layer.skip {
                    guard let residual=tensors[skip] else {throw FSRError.unavailable("Missing residual")}
                    value=graph.addition(value,residual,name:nil)
                }
                if !layer.alpha.isEmpty {
                    guard layer.alpha.count==layer.bias.count else {throw FSRError.unavailable("Invalid PReLU")}
                    let zero=graph.constant(0,dataType:.float16)
                    value=graph.addition(graph.maximum(value,zero,name:nil),
                        graph.multiplication(constant(layer.alpha,[1,1,1,layer.alpha.count]),graph.minimum(value,zero,name:nil),name:nil),name:nil)
                }
                tensors[layer.name]=value
            }
            guard let result=tensors["stage6"] else {throw FSRError.unavailable("Missing output")}
            let compilation=MPSGraphCompilationDescriptor();compilation.optimizationLevel = .level1
            return graph.compile(with:MPSGraphDevice(mtlDevice:device),
                feeds:[tensor:MPSGraphShapedType(shape:shape,dataType:.float16)],targetTensors:[result],targetOperations:nil,compilationDescriptor:compilation)
        }
    }

    private static let prewarmQueue = DispatchQueue(label: "org.iive.fsrcnnx.prewarm", qos: .utility)
    private static let prewarmLock = NSLock()
    nonisolated(unsafe) private static var prewarmInFlight: Set<FSRExecutableCache.Key> = []

    /// Single-flight background prewarm: compiles MPSGraphExecutable & caches weights/kernels
    /// off the playback thread so enabling SR or switching episodes avoids first-frame stalls.
    public static func prewarmAsync(width: Int, height: Int, tier: FSRCNNXTier) {
        guard width > 0, height > 0, width <= 4096, height <= 4096, width % 2 == 0, height % 2 == 0,
              let device = MTLCreateSystemDefaultDevice() else { return }
        let sha = (try? FSRWeights.load(tier).sha256) ?? "v1"
        let key = FSRExecutableCache.Key(deviceID: device.registryID, width: width, height: height, tier: tier.rawValue, weightsSHA: sha)
        if FSRExecutableCache.contains(key) { return }
        prewarmLock.lock()
        let inserted = prewarmInFlight.insert(key).inserted
        prewarmLock.unlock()
        guard inserted else { return }
        prewarmQueue.async {
            defer {
                prewarmLock.lock()
                prewarmInFlight.remove(key)
                prewarmLock.unlock()
            }
            autoreleasepool {
                _ = try? FSRCNNXModel(device: device, width: width, height: height, tier: tier)
            }
        }
    }

    /// Non-blocking acquire: returns an instantiated model immediately when the compiled
    /// MPSGraphExecutable is already warm in memory (state = 1); otherwise triggers single-flight
    /// background prewarm and returns (nil, 0) so video frames pass through without stalling.
    public static func tryAcquire(width: Int, height: Int, tier: FSRCNNXTier) -> (model: FSRCNNXModel?, state: Int32) {
        guard width > 0, height > 0, width <= 4096, height <= 4096, width % 2 == 0, height % 2 == 0,
              let device = MTLCreateSystemDefaultDevice() else {
            return (nil, -1)
        }
        guard let weights = try? FSRWeights.load(tier) else {
            return (nil, -1)
        }
        let key = FSRExecutableCache.Key(deviceID: device.registryID, width: width, height: height, tier: tier.rawValue, weightsSHA: weights.sha256)
        if FSRExecutableCache.contains(key) {
            if let model = try? FSRCNNXModel(device: device, width: width, height: height, tier: tier) {
                return (model, 1)
            }
            return (nil, -1)
        }
        prewarmAsync(width: width, height: height, tier: tier)
        return (nil, 0)
    }
    private static func locateMetallib() -> URL? {
        let fm = FileManager.default
        if let resURL = Bundle.main.resourceURL {
            for rel in [
                "FSRCNNXMetal_FSRCNNXMetal.bundle/Contents/Resources/default.metallib",
                "FSRCNNXMetal_FSRCNNXMetal.bundle/default.metallib",
                "default.metallib"
            ] {
                let candidate = resURL.appendingPathComponent(rel)
                if fm.fileExists(atPath: candidate.path) { return candidate }
            }
        }
        let pkgRoot = URL(fileURLWithPath: #filePath)
            .deletingLastPathComponent()
            .deletingLastPathComponent()
            .deletingLastPathComponent()
        for rel in [
            ".build/release/FSRCNNXMetal_FSRCNNXMetal.bundle/Contents/Resources/default.metallib",
            ".build/arm64-apple-macosx/release/FSRCNNXMetal_FSRCNNXMetal.bundle/default.metallib"
        ] {
            let candidate = pkgRoot.appendingPathComponent(rel)
            if fm.fileExists(atPath: candidate.path) { return candidate }
        }
        return nil
    }
    private static func pool(_ w:Int,_ h:Int,minimum:Int=0,tenBit:Bool=false)throws->CVPixelBufferPool {
        var pool:CVPixelBufferPool?
        let pixelFormat = tenBit ? kCVPixelFormatType_420YpCbCr10BiPlanarVideoRange : kCVPixelFormatType_420YpCbCr8BiPlanarVideoRange
        let attrs:[CFString:Any]=[kCVPixelBufferWidthKey:w,kCVPixelBufferHeightKey:h,
            kCVPixelBufferPixelFormatTypeKey:pixelFormat,
            kCVPixelBufferIOSurfacePropertiesKey:[:],kCVPixelBufferMetalCompatibilityKey:true]
        let isLarge = (UInt64(w) * UInt64(h) >= 3840 * 2160) || tenBit
        let policy:[CFString:Any]=[
            kCVPixelBufferPoolMinimumBufferCountKey:minimum,
            kCVPixelBufferPoolMaximumBufferAgeKey:(isLarge ? 0.20 : 0.30)
        ]
        guard CVPixelBufferPoolCreate(nil,policy as CFDictionary,attrs as CFDictionary,&pool)==kCVReturnSuccess,let pool else {throw FSRError.unavailable("Pixel pool")}
        return pool
    }
    private func allocate(_ pool:CVPixelBufferPool)throws->CVPixelBuffer {
        var out:CVPixelBuffer?
        let limits=[kCVPixelBufferPoolAllocationThresholdKey:10] as CFDictionary
        guard CVPixelBufferPoolCreatePixelBufferWithAuxAttributes(nil,pool,limits,&out)==kCVReturnSuccess,let out else {throw FSRError.unavailable("Pixel pool capacity")}
        return out
    }
    private func inputPool(tenBit: Bool) throws -> CVPixelBufferPool {
        if tenBit {
            if let existing = inputs10Bit { return existing }
            let created = try Self.pool(width, height, minimum: 0, tenBit: true)
            inputs10Bit = created
            return created
        }
        if let existing = inputs8Bit { return existing }
        let created = try Self.pool(width, height, minimum: 0, tenBit: false)
        inputs8Bit = created
        return created
    }
    private func outputPool(tenBit: Bool) throws -> CVPixelBufferPool {
        if tenBit {
            if let existing = outputs10Bit { return existing }
            let created = try Self.pool(width * 2, height * 2, minimum: 0, tenBit: true)
            outputs10Bit = created
            return created
        }
        if let existing = outputs8Bit { return existing }
        let keepOutputs = UInt64(width * 2) * UInt64(height * 2) <= 1920 * 1080 ? 2 : 0
        let created = try Self.pool(width * 2, height * 2, minimum: keepOutputs, tenBit: false)
        outputs8Bit = created
        return created
    }
    /// Worker boundary only; outstanding output frames retain their own surfaces.
    public func releaseUnusedResources() {
        for _ in 0..<slots.count { inflightSemaphore.wait() }
        defer { for _ in 0..<slots.count { inflightSemaphore.signal() } }
        CVMetalTextureCacheFlush(cache, 0)
        if let inputs8Bit { CVPixelBufferPoolFlush(inputs8Bit, .excessBuffers) }
        if let outputs8Bit { CVPixelBufferPoolFlush(outputs8Bit, .excessBuffers) }
        if let inputs10Bit { CVPixelBufferPoolFlush(inputs10Bit, .excessBuffers) }
        if let outputs10Bit { CVPixelBufferPoolFlush(outputs10Bit, .excessBuffers) }
    }
    public func makeInput(tenBit: Bool = false)throws->CVPixelBuffer {try allocate(try inputPool(tenBit: tenBit))}
    private func plane(_ pixels:CVPixelBuffer,_ index:Int,tenBit:Bool=false,writable:Bool=false)throws->(CVMetalTexture,MTLTexture) {
        var ref:CVMetalTexture?
        let attrs=[kCVMetalTextureUsage:(writable ? MTLTextureUsage.shaderWrite : .shaderRead).rawValue] as CFDictionary
        let format:MTLPixelFormat = tenBit ? (index==0 ? .r16Unorm : .rg16Unorm) : (index==0 ? .r8Unorm : .rg8Unorm)
        let status=CVMetalTextureCacheCreateTextureFromImage(nil,cache,pixels,attrs,format,
            CVPixelBufferGetWidthOfPlane(pixels,index),CVPixelBufferGetHeightOfPlane(pixels,index),index,&ref)
        guard status==kCVReturnSuccess,let ref,let tex=CVMetalTextureGetTexture(ref) else {throw FSRError.unavailable("Metal plane \(status)")}
        return(ref,tex)
    }
    private func dispatch(_ encoder:MTLComputeCommandEncoder,_ pipeline:MTLComputePipelineState,_ w:Int,_ h:Int) {
        encoder.setComputePipelineState(pipeline)
        let x=pipeline.threadExecutionWidth,y=max(1,pipeline.maxTotalThreadsPerThreadgroup/x)
        encoder.dispatchThreads(MTLSize(width:w,height:h,depth:1),threadsPerThreadgroup:MTLSize(width:x,height:y,depth:1))
    }
    public func process(_ pixels:CVPixelBuffer, chromaLeft:Bool=false, splitRatio:Float=0.0, originalSource:CVPixelBuffer?=nil, originalChromaLeft:Bool=false)throws->CVPixelBuffer {
        guard let out = try processBatch([pixels], chromaLeft: chromaLeft, splitRatio: splitRatio, originalSource: originalSource, originalChromaLeft: originalChromaLeft).first else {
            throw FSRError.unavailable("Empty FSR output")
        }
        return out
    }
    /// Double-buffered asynchronous batch submission: overlaps CPU command encoding of frame N+1
    /// with GPU execution of frame N across the 2 ring slots, waiting once at the batch tail.
    public func processBatch(_ batch:[CVPixelBuffer], chromaLeft:Bool=false, splitRatio:Float=0.0, originalSource:CVPixelBuffer?=nil, originalChromaLeft:Bool=false, originalSources:[CVPixelBuffer?]?=nil)throws->[CVPixelBuffer] {
        lastTiming = nil
        guard !batch.isEmpty else { return [] }
        let clampedSplit = max(0.0, min(1.0, splitRatio))
        let splitX = clampedSplit > 0.001 ? (Int((Float(width * 2) * clampedSplit).rounded()) & ~1) : 0
        let alignedSplit: Float = Float(splitX) / Float(width * 2)
        var pending: [(cb: MTLCommandBuffer, final: MTLCommandBuffer, src: CVPixelBuffer, dst: CVPixelBuffer,
                       textures: (CVMetalTexture, CVMetalTexture, CVMetalTexture, CVMetalTexture, CVMetalTexture?, CVMetalTexture?))] = []
        pending.reserveCapacity(batch.count)
        var firstError: Error? = nil
        for (idx, pixels) in batch.enumerated() {
            let fmt = CVPixelBufferGetPixelFormatType(pixels)
            let isTenBit = (fmt == kCVPixelFormatType_420YpCbCr10BiPlanarVideoRange)
            guard CVPixelBufferGetWidth(pixels) == width, CVPixelBufferGetHeight(pixels) == height,
                  (fmt == kCVPixelFormatType_420YpCbCr8BiPlanarVideoRange || isTenBit) else {
                firstError = FSRError.unavailable("Expected fixed-size 420v or x420")
                break
            }
            inflightSemaphore.wait()
            let slot = slots[slotIndex]
            slotIndex = (slotIndex + 1) % slots.count
            frameCount &+= 1
            if (frameCount & 31) == 0 { CVMetalTextureCacheFlush(cache, 0) }
            do {
                let output = try allocate(try outputPool(tenBit: isTenBit))
                let y = try plane(pixels, 0, tenBit: isTenBit), uv = try plane(pixels, 1, tenBit: isTenBit)
                let oy = try plane(output, 0, tenBit: isTenBit, writable: true), ouv = try plane(output, 1, tenBit: isTenBit, writable: true)
                let origForFrame: CVPixelBuffer? = (originalSources != nil && idx < originalSources!.count) ? originalSources![idx] : originalSource
                var origYPair: (CVMetalTexture, MTLTexture)? = nil
                var origUVPair: (CVMetalTexture, MTLTexture)? = nil
                if splitX > 0, let orig = origForFrame, CVPixelBufferGetPixelFormatType(orig) == fmt {
                    origYPair = try plane(orig, 0, tenBit: isTenBit)
                    origUVPair = try plane(orig, 1, tenBit: isTenBit)
                }
                guard let cb = queue.makeCommandBuffer() else { throw FSRError.unavailable("Command buffer") }
                let command = MPSCommandBuffer(commandBuffer: cb)
                var inputScale: Float = isTenBit ? (257.0 / 256.0) : 1.0
                guard let read = command.commandBuffer.makeComputeCommandEncoder() else { throw FSRError.unavailable("Input encoder") }
                read.setTexture(y.1, index: 0); read.setBuffer(slot.input, offset: 0, index: 0)
                read.setBytes(&inputScale, length: MemoryLayout<Float>.size, index: 1)
                dispatch(read, readLuma, width, height); read.endEncoding()
                executable.encode(to: command, inputs: [slot.inputData], results: [slot.outputData], executionDescriptor: nil)
                guard let write = command.commandBuffer.makeComputeCommandEncoder() else { throw FSRError.unavailable("Output encoder") }
                write.setBuffer(slot.output, offset: 0, index: 0)
                write.setTexture(uv.1, index: 0)
                write.setTexture(oy.1, index: 1)
                write.setTexture(ouv.1, index: 2)
                write.setTexture(origYPair?.1 ?? y.1, index: 3)
                write.setTexture(origUVPair?.1 ?? uv.1, index: 4)
                write.setTexture(y.1, index: 5)
                let frameLeft: Bool = chromaLeft || {
                    guard let loc = CVBufferCopyAttachment(pixels, kCVImageBufferChromaLocationTopFieldKey, nil) else { return isTenBit }
                    return CFEqual(loc, kCVImageBufferChromaLocation_Left)
                }()
                let origFrameLeft: Bool = if let orig = origForFrame, origYPair != nil {
                    originalChromaLeft || {
                        guard let loc = CVBufferCopyAttachment(orig, kCVImageBufferChromaLocationTopFieldKey, nil) else { return isTenBit }
                        return CFEqual(loc, kCVImageBufferChromaLocation_Left)
                    }()
                } else {
                    frameLeft
                }
                var chromaParams = SIMD4<Float>(frameLeft ? 0.25 : 0.0, inputScale, alignedSplit, origFrameLeft ? 0.25 : 0.0)
                write.setBytes(&chromaParams, length: MemoryLayout<SIMD4<Float>>.size, index: 1)
                dispatch(write, writeNV12, width, height); write.endEncoding()
                let final = command.rootCommandBuffer
                let sem = inflightSemaphore
                final.addCompletedHandler { _ in sem.signal() }
                command.commit()
                pending.append((cb, final, pixels, output, (y.0, uv.0, oy.0, ouv.0, origYPair?.0, origUVPair?.0)))
            } catch {
                inflightSemaphore.signal()
                firstError = error
                break
            }
        }
        let waitStart = ProcessInfo.processInfo.systemUptime
        if let last = pending.last {
            last.final.waitUntilCompleted()
        }
        let waitMS = (ProcessInfo.processInfo.systemUptime - waitStart) * 1000
        if let firstError { throw firstError }
        for item in pending {
            if let err = item.final.error ?? item.cb.error { throw err }
        }
        if let first = pending.first, let last = pending.last {
            let start = first.cb.gpuStartTime, end = last.final.gpuEndTime
            if start.isFinite, end.isFinite, start > 0, end >= start {
                lastTiming = ((end - start) * 1000, waitMS)
            }
        }
        var results: [CVPixelBuffer] = []
        results.reserveCapacity(pending.count)
        for item in pending {
            CVBufferRemoveAllAttachments(item.dst)
            CVBufferPropagateAttachments(item.src, item.dst)
            if CVPixelBufferGetPixelFormatType(item.dst) == kCVPixelFormatType_420YpCbCr10BiPlanarVideoRange,
               !CVBufferHasAttachment(item.dst, kCVImageBufferYCbCrMatrixKey) {
                let trc = CVBufferCopyAttachment(item.dst, kCVImageBufferTransferFunctionKey, nil) as? String
                let prim = CVBufferCopyAttachment(item.dst, kCVImageBufferColorPrimariesKey, nil) as? String
                let isHDR = (trc == kCVImageBufferTransferFunction_SMPTE_ST_2084_PQ as String)
                         || (trc == kCVImageBufferTransferFunction_ITU_R_2100_HLG as String)
                         || (prim == kCVImageBufferColorPrimaries_ITU_R_2020 as String)
                CVBufferSetAttachment(item.dst, kCVImageBufferYCbCrMatrixKey,
                                      isHDR ? kCVImageBufferYCbCrMatrix_ITU_R_2020 : kCVImageBufferYCbCrMatrix_ITU_R_709_2,
                                      .shouldPropagate)
            }
            CVBufferSetAttachment(item.dst, kCVImageBufferChromaLocationTopFieldKey, kCVImageBufferChromaLocation_Center, .shouldPropagate)
            CVBufferSetAttachment(item.dst, kCVImageBufferChromaLocationBottomFieldKey, kCVImageBufferChromaLocation_Center, .shouldPropagate)
            results.append(item.dst)
        }
        return results
    }
}
