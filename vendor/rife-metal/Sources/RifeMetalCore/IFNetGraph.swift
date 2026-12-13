import Foundation
import Metal
import MetalPerformanceShaders
import MetalPerformanceShadersGraph
import CoreVideo

public enum IFNetError: Error {
    case dimensionsMismatch
    case textureAllocationFailed
    case commandBufferFailed(String)
    case invalidInternalScale(String)
}

/// Encapsulates the compiled IFNet executables and the runtime warp orchestration.
/// One instance is bound to a fixed (width, height, internalScale); rebuild for new
/// resolutions or new tiers.
public final class IFNetGraph {
    /// Last successful stream inference batch, read on the owning serial queue.
    /// Span covers all timesteps and MPS internal splits, including scheduling
    /// gaps. CPU wait overlaps GPU span; these values must never be added.
    public private(set) var lastStreamTiming: (gpuSpanMS: Double, cpuWaitMS: Double)?
    /// Host wall times for successful preparation only. Compile includes graph
    /// construction and synchronous compilation. Probe -1 means not requested.
    public private(set) var preparationTiming = (poolMS: 0.0, compileMS: 0.0, probeMS: -1.0)
    private var accumulationRounding: SIMD2<UInt32>?

    package let context: InferenceContext
    private let weights: WeightStore
    private var replacesStageMask: Bool { weights.header.replacesStageMask }
    /// Full padded resolution (the output dims).
    private let width: Int
    private let height: Int
    /// Resolution at which IFNet stages run. Equal to (width, height) when internalScale == 1.
    private let internalWidth: Int
    private let internalHeight: Int
    private let internalScale: Double
    private let scaleList: [Int]
    // 仅 Balanced 融合裁剪；空阶段模型仍使用完整尺寸的转换回退。
    package var supportsCroppedOutput: Bool { internalScale == 0.5 && !scaleList.isEmpty }
    private let textureCache: CVMetalTextureCache

    /// Pre-allocated buffer/texture pool — eliminates per-call GPU heap traffic.
    private let pool: BufferPool

    /// Serial inference queue only, after synchronous inference has returned.
    /// Keep compiled executables and scratch workspace for fast seek recovery.
    public func releaseTransientCaches() {
        CVMetalTextureCacheFlush(textureCache, 0)
        pool.releaseCachedTimesteps()
    }

    private typealias CompiledStage = IFNetCompiledStage
    private let compiledProgram: IFNetCompiledProgram
    private var compilationKey: IFNetCompilationKey?
    private var compilationTicket: UInt64 = 0
    private var cacheReusable = true
    public private(set) var compilationCacheHit = false

    deinit {
        // Public inference calls finish their submitted GPU work before return.
        // Any throwing call poisons reuse, even if a later call succeeds.
        if cacheReusable, let compilationKey {
            IFNetCompiledProgram.cache.put(compiledProgram, key:compilationKey, ticket:compilationTicket)
        }
    }

    private let stageExecutables: [CompiledStage]

    /// Pre-compiled encoder Head (img → 4-ch encoder features); run once per input image.
    private let encoderExecutable: MPSGraphExecutable

    /// Pre-compiled element-wise add for two [1, internalH, internalW, 4] flow tensors (fp16).
    private let addFlowExecutable: MPSGraphExecutable
    /// Optional legacy mask-add graph; official supported models replace stage masks.
    private let addMaskExecutable: MPSGraphExecutable?


    public init(context: InferenceContext,
                weights: WeightStore,
                width: Int,
                height: Int,
                internalScale: Double = 1.0,
                checkCancellation: () throws -> Void = {}) throws {
        try checkCancellation()
        guard internalScale > 0.0 && internalScale <= 1.0 else {
            throw IFNetError.invalidInternalScale("internalScale must be in (0, 1], got \(internalScale)")
        }
        let intW = Int((Double(width) * internalScale).rounded(.toNearestOrAwayFromZero))
        let intH = Int((Double(height) * internalScale).rounded(.toNearestOrAwayFromZero))
        let alignment = max(32, (weights.header.scaleList.max() ?? 8) * 4)
        guard intW >= alignment, intH >= alignment, intW % alignment == 0, intH % alignment == 0 else {
            throw IFNetError.invalidInternalScale(
                "internalScale=\(internalScale) with padded \(width)x\(height) yields internal " +
                "\(intW)x\(intH); must align to \(alignment) internal pixels."
            )
        }

        self.context = context
        self.weights = weights
        self.width = width
        self.height = height
        self.internalWidth = intW
        self.internalHeight = intH
        self.internalScale = internalScale
        self.scaleList = weights.header.scaleList

        var cache: CVMetalTextureCache?
        let err = CVMetalTextureCacheCreate(
            kCFAllocatorDefault, nil,
            context.device, nil, &cache
        )
        guard err == kCVReturnSuccess, let cache else {
            throw IFNetError.textureAllocationFailed
        }
        self.textureCache = cache

        // Allocate the persistent buffer/texture pool before compiling executables so that
        // any out-of-memory error surfaces early (at warmup, not mid-inference).
        let poolStart = ProcessInfo.processInfo.systemUptime
        let pool = try BufferPool(
            device: context.device,
            paddedW: width,
            paddedH: height,
            internalWidth: intW,
            internalHeight: intH,
            internalScale: internalScale
        )
        self.pool = pool
        preparationTiming.poolMS = (ProcessInfo.processInfo.systemUptime - poolStart) * 1000
        if ProcessInfo.processInfo.environment["RIFE_VERBOSE"] == "1" {
            let heapStatus = pool.heap != nil ? "MTLHeap" : "per-buffer fallback"
            let heapMB = pool.heap.map { Double($0.size) / 1024 / 1024 } ?? 0
            let msg: String
            if pool.heap != nil {
                msg = "[pool] \(width)×\(height) intScale=\(internalScale) " +
                      "alloc=\(heapStatus) heapSize=\(String(format: "%.1f", heapMB)) MB\n"
            } else {
                msg = "[pool] \(width)×\(height) intScale=\(internalScale) alloc=\(heapStatus)\n"
            }
            FileHandle.standardError.write(Data(msg.utf8))
        }

        let disableAutoLayout = ProcessInfo.processInfo.environment["IIVE_RIFE_DISABLE_AUTO_LAYOUT"] == "1"
        let cacheEnabled = ProcessInfo.processInfo.environment["IIVE_RIFE_DISABLE_COMPILED_CACHE"] != "1"
        let diskCacheEnabled = cacheEnabled && ProcessInfo.processInfo.environment["IIVE_RIFE_DISABLE_DISK_CACHE"] != "1"
        // Limit idle retention to one small inference shape and a bounded model
        // artifact. MPSGraph doesn't expose complete executable memory accounting;
        // these are admission limits, not a claim of an exact byte footprint.
        let eligible = cacheEnabled && IFNetCompilationKey.accepts(width:intW, height:intH, modelBytes:weights.artifactByteCount)
        var cachedProgram: IFNetCompiledProgram?
        if eligible {
            let key = IFNetCompilationKey(device:ObjectIdentifier(context.device),
                modelDigest:weights.compilationDigest, width:width, height:height,
                scale:internalScale, disableAutoLayout:disableAutoLayout)
            let checkout = IFNetCompiledProgram.cache.take(key)
            compilationKey = key; compilationTicket = checkout.ticket
            cachedProgram = checkout.value
        }
        let diskKey = IFNetDiskCache.DiskKey(
            deviceID: context.device.registryID,
            modelDigest: weights.compilationDigest,
            width: width,
            height: height,
            scale: internalScale,
            scaleList: weights.header.scaleList,
            replacesStageMask: weights.header.replacesStageMask,
            disableAutoLayout: disableAutoLayout
        )
        if cachedProgram == nil, diskCacheEnabled {
            cachedProgram = IFNetDiskCache.load(
                key: diskKey,
                device: context.device,
                descriptor: Self.compilationDescriptor(disableAutoLayout: disableAutoLayout)
            )
        }
        let compileStart = ProcessInfo.processInfo.systemUptime
        if let cachedProgram {
            try checkCancellation()
            encoderExecutable = cachedProgram.encoder
            stageExecutables = cachedProgram.stages
            addFlowExecutable = cachedProgram.flow
            addMaskExecutable = cachedProgram.mask
            compiledProgram = cachedProgram
            compilationCacheHit = true
        } else {
            // Compile encoder Head (once per IFNetGraph instance).
            try checkCancellation()
            self.encoderExecutable = try Self.compileEncoderHead(
                context: context,
                weights: weights,
                width: intW,
                height: intH, disableAutoLayout: disableAutoLayout
            )

            var execs: [CompiledStage] = []
            for (i, scale) in weights.header.scaleList.enumerated() {
                try checkCancellation()
                let stage = try Self.compileStageExecutable(
                    context: context,
                    weights: weights,
                    stageIndex: i,
                    scale: scale,
                    width: intW,
                    height: intH, disableAutoLayout: disableAutoLayout
                )
                execs.append(stage)
            }
            self.stageExecutables = execs

            try checkCancellation()
            self.addFlowExecutable = Self.compileAddExecutable(
                context: context,
                shape: [1, NSNumber(value: intH), NSNumber(value: intW), 4],
                name: "addFlow", disableAutoLayout: disableAutoLayout
            )
            try checkCancellation()
            self.addMaskExecutable = weights.header.replacesStageMask ? nil : Self.compileAddExecutable(
                context: context,
                shape: [1, NSNumber(value: intH), NSNumber(value: intW), 1],
                name: "addMask", disableAutoLayout: disableAutoLayout
            )
            compiledProgram = IFNetCompiledProgram(device:context.device, encoder:encoderExecutable,
                stages:stageExecutables, flow:addFlowExecutable, mask:addMaskExecutable)
            if diskCacheEnabled {
                IFNetDiskCache.save(program: compiledProgram, key: diskKey)
            }
        }
        preparationTiming.compileMS = compilationCacheHit ? 0 : (ProcessInfo.processInfo.systemUptime - compileStart) * 1000
        let probeStart = ProcessInfo.processInfo.systemUptime
        // 编译后只探测一次真实后端的舍入；未知行为保留原 graph，不能按设备猜测。
        try checkCancellation()
        if internalScale <= 0.5,
           let flow = Self.probeAdditionRounding(context: context, executable: addFlowExecutable, width: intW, height: intH, channels: 4) {
            if weights.header.replacesStageMask {
                // No mask-add graph or rounding probe is needed for replacement.
                accumulationRounding = SIMD2(flow, 2)
            } else if let executable = addMaskExecutable,
                      let mask = Self.probeAdditionRounding(context: context, executable: executable, width: intW, height: intH, channels: 1) {
                accumulationRounding = SIMD2(flow, mask)
            }
        }
        if internalScale <= 0.5 {
            preparationTiming.probeMS = (ProcessInfo.processInfo.systemUptime - probeStart) * 1000
            if accumulationRounding == nil { cacheReusable = false }
        }
    }

    private static func probeAdditionRounding(context: InferenceContext, executable: MPSGraphExecutable,
                                              width: Int, height: Int, channels: Int) -> UInt32? {
        #if arch(arm64)
        let count = width * height * channels
        guard let a = context.device.makeBuffer(length: count * 2, options: .storageModeShared),
              let b = context.device.makeBuffer(length: count * 2, options: .storageModeShared),
              let output = context.device.makeBuffer(length: count * 2, options: .storageModeShared),
              let rawCommand = context.commandQueue.makeCommandBuffer() else { return nil }
        let ap = a.contents().bindMemory(to: UInt16.self, capacity: count)
        let bp = b.contents().bindMemory(to: UInt16.self, capacity: count)
        let pattern = AdditionRoundingPattern.forCount(count)
        let patternCount = pattern.lhs.count
        var offset = 0
        while offset < count {
            let length = min(patternCount, count - offset)
            pattern.lhs.withUnsafeBufferPointer { ap.advanced(by:offset).update(from:$0.baseAddress!, count:length) }
            pattern.rhs.withUnsafeBufferPointer { bp.advanced(by:offset).update(from:$0.baseAddress!, count:length) }
            offset += length
        }
        let shape: [NSNumber] = [1, NSNumber(value: height), NSNumber(value: width), NSNumber(value: channels)]
        let command = MPSCommandBuffer(commandBuffer: rawCommand)
        _ = executable.encode(to: command,
                              inputs: [MPSGraphTensorData(a, shape: shape, dataType: .float16), MPSGraphTensorData(b, shape: shape, dataType: .float16)],
                              results: [MPSGraphTensorData(output, shape: shape, dataType: .float16)], executionDescriptor: nil)
        command.commit()
        command.waitUntilCompleted()
        guard command.commandBuffer.status == .completed else { return nil }
        let values = output.contents().bindMemory(to: UInt16.self, capacity: count)
        func matches(_ pattern: [UInt16]) -> Bool {
            pattern.withUnsafeBufferPointer { expected in
                var offset = 0
                while offset < count {
                    let length = min(patternCount, count - offset)
                    if memcmp(values.advanced(by: offset), expected.baseAddress!, length * 2) != 0 { return false }
                    offset += length
                }
                return true
            }
        }
        return matches(pattern.nearestEven) ? 0 : matches(pattern.nearestAway) ? 1 : nil
        #else
        // Intel 的 Swift 工具链不支持这些 Float16 转换，保留原 MPSGraph 累加路径。
        return nil
        #endif
    }

    /// Compiles a tiny element-wise addition graph for a fixed shape, ready to encode onto a command buffer.
    private static func compileAddExecutable(context: InferenceContext,
                                              shape: [NSNumber],
                                              name: String, disableAutoLayout: Bool) -> MPSGraphExecutable {
        let g = MPSGraph()
        let a = g.placeholder(shape: shape, dataType: .float16, name: "\(name).a")
        let b = g.placeholder(shape: shape, dataType: .float16, name: "\(name).b")
        let sum = g.addition(a, b, name: "\(name).sum")
        let feeds: [MPSGraphTensor: MPSGraphShapedType] = [
            a: MPSGraphShapedType(shape: shape, dataType: .float16),
            b: MPSGraphShapedType(shape: shape, dataType: .float16),
        ]
        return g.compile(with: context.mpsGraphDevice,
                          feeds: feeds,
                          targetTensors: [sum],
                          targetOperations: nil,
                          compilationDescriptor: Self.compilationDescriptor(disableAutoLayout:disableAutoLayout))
    }

    /// macOS 27 enables automatic convolution layout conversion on M5 by default.
    /// Keep that optimized path. The opt-out exists only for reproducible A/B profiling.
    private static func compilationDescriptor(disableAutoLayout: Bool) -> MPSGraphCompilationDescriptor {
        let descriptor = MPSGraphCompilationDescriptor()
        descriptor.optimizationLevel = .level1
        // Compile on the model worker, with an explicit lifetime boundary.
        // Very short clips / canceled preparation can release an executable
        // before its first inference. Do not leave specialization outstanding
        // when that worker returns and its graph can be torn down.
        descriptor.waitForCompilationCompletion = true
        if #available(macOS 27.0, *),
           disableAutoLayout {
            descriptor.disableAutoLayoutConversion()
        }
        return descriptor
    }

    // MARK: - Encoder Head compilation

    /// Compiles the v4.26 encoder Head subgraph: img [1, intH, intW, 3] → feat [1, intH, intW, 4].
    /// Architecture: cnn0(stride 2) → cnn1(stride 1) → cnn2(stride 1) → cnn3(ConvTranspose stride 2).
    /// Net spatial effect: 2× down then 2× up → same spatial size as input.
    private static func compileEncoderHead(context: InferenceContext,
                                            weights: WeightStore,
                                            width: Int,
                                            height: Int, disableAutoLayout: Bool) throws -> MPSGraphExecutable {
        let g = MPSGraph()

        let img = g.placeholder(shape: [1, NSNumber(value: height), NSNumber(value: width), 3],
                                 dataType: .float16, name: "img")

        func loadConst(name: String) throws -> MPSGraphTensor {
            guard let entry = weights.header.tensors.first(where: { $0.name == name }) else {
                throw WeightStoreError.tensorNotFound(name)
            }
            let bytes = try weights.tensorBytes(named: name)
            return g.constant(bytes, shape: entry.shape.map(NSNumber.init), dataType: .float16)
        }

        // cnn0: Conv2d(3→16, k=3, s=2, p=1) + LeakyReLU(0.2)
        let w0 = try loadConst(name: "encode.cnn0.weight")
        let b0 = try loadConst(name: "encode.cnn0.bias")
        var x = g.rifeConv2D(input: img, weight: w0, bias: b0, stride: 2, padding: 1,
                              name: "encode.cnn0")
        x = g.rifeLeakyReLU(input: x, negativeSlope: 0.2, name: "encode.cnn0.act")

        // cnn1: Conv2d(16→16, k=3, s=1, p=1) + LeakyReLU(0.2)
        let w1 = try loadConst(name: "encode.cnn1.weight")
        let b1 = try loadConst(name: "encode.cnn1.bias")
        x = g.rifeConv2D(input: x, weight: w1, bias: b1, stride: 1, padding: 1,
                          name: "encode.cnn1")
        x = g.rifeLeakyReLU(input: x, negativeSlope: 0.2, name: "encode.cnn1.act")

        // cnn2: Conv2d(16→16, k=3, s=1, p=1) + LeakyReLU(0.2)
        let w2 = try loadConst(name: "encode.cnn2.weight")
        let b2 = try loadConst(name: "encode.cnn2.bias")
        x = g.rifeConv2D(input: x, weight: w2, bias: b2, stride: 1, padding: 1,
                          name: "encode.cnn2")
        x = g.rifeLeakyReLU(input: x, negativeSlope: 0.2, name: "encode.cnn2.act")

        // cnn3: ConvTranspose2d(16→4, k=4, s=2, p=1). No activation.
        let w3 = try loadConst(name: "encode.cnn3.weight")
        let b3 = try loadConst(name: "encode.cnn3.bias")
        let out = g.rifeConvTranspose2D(input: x, weight: w3, bias: b3, stride: 2, padding: 1,
                                         name: "encode.cnn3")

        let feeds: [MPSGraphTensor: MPSGraphShapedType] = [
            img: MPSGraphShapedType(shape: img.shape!, dataType: .float16),
        ]
        return g.compile(with: context.mpsGraphDevice,
                          feeds: feeds,
                          targetTensors: [out],
                          targetOperations: nil,
                          compilationDescriptor: Self.compilationDescriptor(disableAutoLayout:disableAutoLayout))
    }

    // MARK: - Stage executable compilation

    private static func compileStageExecutable(context: InferenceContext,
                                                weights: WeightStore,
                                                stageIndex: Int,
                                                scale: Int,
                                                width: Int,
                                                height: Int, disableAutoLayout: Bool) throws -> CompiledStage {
        let g = MPSGraph()
        let mpsDevice = context.mpsGraphDevice

        // v4.26 channel layout:
        //   Stage 0: cat(img0[3], img1[3], f0[4], f1[4], t[1]) = 15 ch
        //            IFBlock receives this 15-ch input; conv0 in_ch = 15.
        //   Stage i>0: cat(warped0[3], warped1[3], wf0[4], wf1[4], t[1], mask[1], feat[8]) = 24 ch
        //              IFBlock then concats downsampled prev_flow [4] inside build() → 28 ch.
        //
        // Placeholders are at IFNet *internal* resolution.

        let tTensor = g.placeholder(shape: [1, NSNumber(value: height), NSNumber(value: width), 1],
                                     dataType: .float16, name: "t")

        let blockInput: MPSGraphTensor
        let orderedInputs: [MPSGraphTensor]
        var prevFlowPlaceholder: MPSGraphTensor? = nil

        if stageIndex == 0 {
            let img0 = g.placeholder(shape: [1, NSNumber(value: height), NSNumber(value: width), 3],
                                      dataType: .float16, name: "img0")
            let img1 = g.placeholder(shape: [1, NSNumber(value: height), NSNumber(value: width), 3],
                                      dataType: .float16, name: "img1")
            let f0 = g.placeholder(shape: [1, NSNumber(value: height), NSNumber(value: width), 4],
                                    dataType: .float16, name: "f0")
            let f1 = g.placeholder(shape: [1, NSNumber(value: height), NSNumber(value: width), 4],
                                    dataType: .float16, name: "f1")
            // Concat order matches PyTorch: torch.cat((img0, img1, f0, f1, timestep), 1) in NCHW
            // which in NHWC is dim=3 concat: [img0, img1, f0, f1, t]
            blockInput = g.concatTensors([img0, img1, f0, f1, tTensor], dimension: 3,
                                          name: "stage0.concat")
            orderedInputs = [img0, img1, f0, f1, tTensor]
        } else {
            let warped0 = g.placeholder(shape: [1, NSNumber(value: height), NSNumber(value: width), 3],
                                         dataType: .float16, name: "warped0")
            let warped1 = g.placeholder(shape: [1, NSNumber(value: height), NSNumber(value: width), 3],
                                         dataType: .float16, name: "warped1")
            let wf0 = g.placeholder(shape: [1, NSNumber(value: height), NSNumber(value: width), 4],
                                     dataType: .float16, name: "wf0")
            let wf1 = g.placeholder(shape: [1, NSNumber(value: height), NSNumber(value: width), 4],
                                     dataType: .float16, name: "wf1")
            let prevMask = g.placeholder(shape: [1, NSNumber(value: height), NSNumber(value: width), 1],
                                          dataType: .float16, name: "prev_mask")
            let prevFeat = g.placeholder(shape: [1, NSNumber(value: height), NSNumber(value: width), 8],
                                          dataType: .float16, name: "prev_feat")
            let prevFlow = g.placeholder(shape: [1, NSNumber(value: height), NSNumber(value: width), 4],
                                          dataType: .float16, name: "prev_flow")
            prevFlowPlaceholder = prevFlow
            // Concat order matches PyTorch:
            //   torch.cat((warped_img0, warped_img1, wf0, wf1, timestep, mask, feat), 1)
            // (IFBlockBuilder concats prev_flow inside build(), after the spatial downsample.)
            blockInput = g.concatTensors([warped0, warped1, wf0, wf1, tTensor, prevMask, prevFeat],
                                          dimension: 3, name: "stage\(stageIndex).concat")
            // Stage i>0 only receives the 8 tensors actually consumed by the graph (no dead img0/img1).
            orderedInputs = [tTensor, warped0, warped1, wf0, wf1, prevMask, prevFeat, prevFlow]
        }

        let blockBuilder = IFBlockBuilder(graph: g, weights: weights,
                                           prefix: "block\(stageIndex).")
        let (flow, mask, feat) = try blockBuilder.build(input: blockInput,
                                                         previousFlow: prevFlowPlaceholder,
                                                         scale: scale)

        let feeds = Dictionary(uniqueKeysWithValues: orderedInputs.map { tensor -> (MPSGraphTensor, MPSGraphShapedType) in
            (tensor, MPSGraphShapedType(shape: tensor.shape!, dataType: tensor.dataType))
        })

        let exec = g.compile(with: mpsDevice,
                              feeds: feeds,
                              targetTensors: [flow, mask, feat],
                              targetOperations: nil,
                              compilationDescriptor: Self.compilationDescriptor(disableAutoLayout:disableAutoLayout))
        let feedOrder = exec.feedTensors ?? orderedInputs
        let feedIndices: [Int] = feedOrder.map { feedTensor in
            orderedInputs.firstIndex { $0 === feedTensor }!
        }
        return CompiledStage(executable: exec, feedIndices: feedIndices)
    }

    // MARK: - Inference orchestration

    /// Runs IFNet on two BGRA8 input pixel buffers, writes the result at the given `timestep`
    /// to the BGRA8 output buffer. `timestep ∈ (0, 1)`; `0.5` produces the midframe.
    ///
    /// All GPU work (input conversion, encoder Head, IFNet stages with per-stage warps at
    /// internal res, final-flow upsample, full-res warp, blend, BGRA writeout) is encoded onto
    /// a single MPSCommandBuffer which is committed once at the end.
    ///
    /// Intermediate buffers and textures are reused from the pre-allocated BufferPool — no
    /// MTLBuffer or MTLTexture allocations occur per call.
    public func run(previous:     CVPixelBuffer,
                    current:      CVPixelBuffer,
                    output:       CVPixelBuffer,
                    timestep:     Float = 0.5,
                    drbaStrength: Float = 0.0) throws {
        var completed = false
        defer { if !completed { cacheReusable = false } }
        let timestepBuffer = try pool.timestepBuffer(timestep)
        let verbose = ProcessInfo.processInfo.environment["RIFE_VERBOSE"] == "1"
        let dumpDir = ProcessInfo.processInfo.environment["RIFE_DUMP_DIR"]
        let benchStart = verbose ? DispatchTime.now() : nil
        defer {
            if verbose, let start = benchStart {
                let elapsedNs = DispatchTime.now().uptimeNanoseconds &- start.uptimeNanoseconds
                let ms = Double(elapsedNs) / 1_000_000
                FileHandle.standardError.write(Data(String(format: "[bench] inference: %.2f ms\n", ms).utf8))
            }
        }
        let gpuTimingEnabled = verbose
        let queue = context.commandQueue
        let conv = context.conversionKernels
        let warp = context.warpKernel
        let p = pool  // shorthand alias

        let useInternalScale = internalScale != 1.0
        let intW = internalWidth
        let intH = internalHeight

        // 1. Pixel-buffer-backed MTLTextures for input/output (zero copy via IOSurface).
        let prevTex = try PixelBufferConvert.makeTexture(from: previous, textureCache: textureCache)
        let currTex = try PixelBufferConvert.makeTexture(from: current,  textureCache: textureCache)
        let outTex  = try PixelBufferConvert.makeTexture(from: output,   textureCache: textureCache)

        // 2. Pre-built MPSGraphTensorData wrappers around pool buffers.
        let flowShape:    [NSNumber] = [1, NSNumber(value: intH), NSNumber(value: intW), 4]
        let maskShape:    [NSNumber] = [1, NSNumber(value: intH), NSNumber(value: intW), 1]
        let intRGBShape:  [NSNumber] = [1, NSNumber(value: intH), NSNumber(value: intW), 3]
        let intFeat4Shape:[NSNumber] = [1, NSNumber(value: intH), NSNumber(value: intW), 4]
        let intFeat8Shape:[NSNumber] = [1, NSNumber(value: intH), NSNumber(value: intW), 8]

        let img0IntTD = MPSGraphTensorData(p.img0IntBuf, shape: intRGBShape,  dataType: .float16)
        let img1IntTD = MPSGraphTensorData(p.img1IntBuf, shape: intRGBShape,  dataType: .float16)
        let tTD       = MPSGraphTensorData(timestepBuffer, shape: maskShape,    dataType: .float16)

        // Encoder feature tensor-data descriptors.
        let f0TD = MPSGraphTensorData(p.f0Buf, shape: intFeat4Shape, dataType: .float16)
        let f1TD = MPSGraphTensorData(p.f1Buf, shape: intFeat4Shape, dataType: .float16)

        // Warped feature tensor-data (filled per-stage).
        let wf0TD = MPSGraphTensorData(p.stageWf0Buf, shape: intFeat4Shape, dataType: .float16)
        let wf1TD = MPSGraphTensorData(p.stageWf1Buf, shape: intFeat4Shape, dataType: .float16)

        // Flow/mask ping-pong accumulators.
        let flowAccTD_A = MPSGraphTensorData(p.flowAccBufA, shape: flowShape, dataType: .float16)
        let maskAccTD_A = MPSGraphTensorData(p.maskAccBufA, shape: maskShape, dataType: .float16)
        let flowAccTD_B = MPSGraphTensorData(p.flowAccBufB, shape: flowShape, dataType: .float16)
        let maskAccTD_B = MPSGraphTensorData(p.maskAccBufB, shape: maskShape, dataType: .float16)
        let flowRawTD   = MPSGraphTensorData(p.flowRawBuf,  shape: flowShape, dataType: .float16)
        let maskRawTD   = MPSGraphTensorData(p.maskRawBuf,  shape: maskShape, dataType: .float16)

        // Feat ping-pong accumulators.
        let featAccTD_A = MPSGraphTensorData(p.stageFeatBufA, shape: intFeat8Shape, dataType: .float16)
        let featAccTD_B = MPSGraphTensorData(p.stageFeatBufB, shape: intFeat8Shape, dataType: .float16)

        let stageWarped0TD = MPSGraphTensorData(p.stageWarped0Buf, shape: intRGBShape, dataType: .float16)
        let stageWarped1TD = MPSGraphTensorData(p.stageWarped1Buf, shape: intRGBShape, dataType: .float16)

        // 3. Single command buffer for the whole inference.
        guard let cb = queue.makeCommandBuffer() else {
            throw IFNetError.commandBufferFailed("makeCommandBuffer failed")
        }
        var mpsCB = MPSCommandBuffer(commandBuffer: cb)

        // Helper: dispatch a compute kernel grid covering the given dims.
        func dispatch2D(_ enc: MTLComputeCommandEncoder, _ pipeline: MTLComputePipelineState,
                        gridW: Int, gridH: Int) {
            let w = pipeline.threadExecutionWidth
            let h = max(1, pipeline.maxTotalThreadsPerThreadgroup / w)
            let tg = MTLSize(width: w, height: h, depth: 1)
            let groups = MTLSize(
                width:  (gridW + w - 1) / w,
                height: (gridH + h - 1) / h,
                depth: 1
            )
            enc.dispatchThreadgroups(groups, threadsPerThreadgroup: tg)
        }

        // 3a. Full-res BGRA → RGB packed buffer → expand to full-res RGBA texture (warp source).
        do {
            guard let enc = mpsCB.commandBuffer.makeComputeCommandEncoder() else {
                throw IFNetError.commandBufferFailed("input convert: makeComputeCommandEncoder failed")
            }
            enc.setComputePipelineState(conv.bgraToRGB)
            enc.setTexture(prevTex, index: 0)
            enc.setBuffer(p.img0FullBuf, offset: 0, index: 0)
            dispatch2D(enc, conv.bgraToRGB, gridW: width, gridH: height)
            enc.setTexture(currTex, index: 0)
            enc.setBuffer(p.img1FullBuf, offset: 0, index: 0)
            dispatch2D(enc, conv.bgraToRGB, gridW: width, gridH: height)

            enc.setComputePipelineState(conv.rgbBufToRGBATex)
            enc.setBuffer(p.img0FullBuf, offset: 0, index: 0)
            enc.setTexture(p.srcTex0Full, index: 0)
            dispatch2D(enc, conv.rgbBufToRGBATex, gridW: width, gridH: height)
            enc.setBuffer(p.img1FullBuf, offset: 0, index: 0)
            enc.setTexture(p.srcTex1Full, index: 0)
            dispatch2D(enc, conv.rgbBufToRGBATex, gridW: width, gridH: height)
            enc.endEncoding()
        }

        // 3b. Internal-res RGB packed buffers + RGBA textures.
        if useInternalScale {
            guard let enc = mpsCB.commandBuffer.makeComputeCommandEncoder() else {
                throw IFNetError.commandBufferFailed("downsample fused: makeComputeCommandEncoder failed")
            }
            enc.setComputePipelineState(conv.bgraDownsampleToRGB)
            var invScale: Float = Float(1.0 / internalScale)
            var outDim: SIMD2<UInt32> = SIMD2(UInt32(intW), UInt32(intH))
            enc.setBytes(&invScale, length: MemoryLayout<Float>.size, index: 1)
            enc.setBytes(&outDim, length: MemoryLayout<SIMD2<UInt32>>.size, index: 2)
            enc.setTexture(prevTex, index: 0)
            enc.setBuffer(p.img0IntBuf, offset: 0, index: 0)
            dispatch2D(enc, conv.bgraDownsampleToRGB, gridW: intW, gridH: intH)
            enc.setTexture(currTex, index: 0)
            enc.setBuffer(p.img1IntBuf, offset: 0, index: 0)
            dispatch2D(enc, conv.bgraDownsampleToRGB, gridW: intW, gridH: intH)
            enc.endEncoding()
        }
        do {
            guard let enc = mpsCB.commandBuffer.makeComputeCommandEncoder() else {
                throw IFNetError.commandBufferFailed("internal expand: makeComputeCommandEncoder failed")
            }
            enc.setComputePipelineState(conv.rgbBufToRGBATex)
            enc.setBuffer(p.img0IntBuf, offset: 0, index: 0)
            enc.setTexture(p.srcTex0Int, index: 0)
            dispatch2D(enc, conv.rgbBufToRGBATex, gridW: intW, gridH: intH)
            enc.setBuffer(p.img1IntBuf, offset: 0, index: 0)
            enc.setTexture(p.srcTex1Int, index: 0)
            dispatch2D(enc, conv.rgbBufToRGBATex, gridW: intW, gridH: intH)
            enc.endEncoding()
        }

        // 3c. Encoder Head: run img0Int → f0Buf and img1Int → f1Buf.
        //     Encoder is run twice using the same compiled executable.
        encoderExecutable.encode(to: mpsCB,
                                  inputs: [img0IntTD],
                                  results: [f0TD],
                                  executionDescriptor: nil)
        encoderExecutable.encode(to: mpsCB,
                                  inputs: [img1IntTD],
                                  results: [f1TD],
                                  executionDescriptor: nil)

        // 3d. Expand f0Buf/f1Buf (4-ch fp16 buffers) → f0Tex/f1Tex (RGBA textures) for the
        //     per-stage feature warps. This runs once; the textures are read-only after this point.
        do {
            guard let enc = mpsCB.commandBuffer.makeComputeCommandEncoder() else {
                throw IFNetError.commandBufferFailed("feat expand: makeComputeCommandEncoder failed")
            }
            enc.setComputePipelineState(conv.rgba4BufToRGBATex)
            enc.setBuffer(p.f0Buf, offset: 0, index: 0)
            enc.setTexture(p.f0Tex, index: 0)
            dispatch2D(enc, conv.rgba4BufToRGBATex, gridW: intW, gridH: intH)
            enc.setBuffer(p.f1Buf, offset: 0, index: 0)
            enc.setTexture(p.f1Tex, index: 0)
            dispatch2D(enc, conv.rgba4BufToRGBATex, gridW: intW, gridH: intH)
            enc.endEncoding()
        }

        // 4. Stages run at INTERNAL resolution.
        //
        // Ping-pong accumulator pattern for flow/mask (identical to v4.6):
        //   Stage 0: write directly into flowAccBufA / maskAccBufA (no add).
        //   Stage i>0: write raw flow/mask; add flow, replace official model masks into opposite slots.
        //
        // Ping-pong for feat:
        //   Stage 0: write into stageFeatBufA.
        //   Stage 1: read from A → write into B.
        //   Stage 2: read from B → write into A. Etc.

        var accFlowTD: MPSGraphTensorData? = nil
        var accMaskTD: MPSGraphTensorData? = nil
        var accFlowBuf: MTLBuffer? = nil
        var accMaskBuf: MTLBuffer? = nil
        var accFeatTD: MPSGraphTensorData? = nil
        var warped0IntTD: MPSGraphTensorData? = nil
        var warped1IntTD: MPSGraphTensorData? = nil
        var accIsInSlotA = true
        var featIsInSlotA = true

        // Per-stage feat raw output slot (written by stage executable, then ping-ponged).
        // We reuse stageFeatBufA for the first stage's direct write and stageFeatBufB for the
        // alternating destination; raw feat is written directly into the destination slot.
        // (Unlike flow/mask, we don't need a separate "raw" buffer for feat because the
        //  feat is carried forward, not accumulated — each stage's feat completely replaces
        //  the previous stage's feat.)

        for i in 0..<scaleList.count {
            let stage = stageExecutables[i]

            // Determine which feat buffer is the output for this stage.
            let outFeatTD: MPSGraphTensorData
            if i == 0 {
                outFeatTD = featAccTD_A
            } else {
                outFeatTD = featIsInSlotA ? featAccTD_B : featAccTD_A
            }

            // Build the ordered input table for this stage's executable (index-mapped for disk-cached executables).
            let orderedData: [MPSGraphTensorData]
            if i == 0 {
                // Stage 0 inputs: [img0, img1, f0, f1, t]
                orderedData = [img0IntTD, img1IntTD, f0TD, f1TD, tTD]
            } else {
                // Stage i>0 inputs: [t, warped0, warped1, wf0, wf1, prevMask, prevFeat, prevFlow]
                orderedData = [
                    tTD,
                    warped0IntTD!, warped1IntTD!,
                    wf0TD, wf1TD,
                    accMaskTD!, accFeatTD!, accFlowTD!,
                ]
            }
            let inputs: [MPSGraphTensorData] = stage.feedIndices.map { orderedData[$0] }

            if i == 0 {
                // Stage 0: write directly into accumulator slot A.
                _ = stage.executable.encode(to: mpsCB,
                                             inputs: inputs,
                                             results: [flowAccTD_A, maskAccTD_A, outFeatTD],
                                             executionDescriptor: nil)
                accFlowTD    = flowAccTD_A
                accMaskTD    = maskAccTD_A
                accFlowBuf   = p.flowAccBufA
                accMaskBuf   = p.maskAccBufA
                accFeatTD    = outFeatTD
                accIsInSlotA = true
                featIsInSlotA = true
            } else {
                // Stage 1+: write raw flow/mask into flowRawBuf/maskRawBuf, feat into outFeatTD.
                _ = stage.executable.encode(to: mpsCB,
                                             inputs: inputs,
                                             results: [flowRawTD, maskRawTD, outFeatTD],
                                             executionDescriptor: nil)

                guard let prevFlowTD = accFlowTD, let prevMaskTD = accMaskTD else {
                    throw IFNetError.dimensionsMismatch
                }

                let newFlowAccTD:  MPSGraphTensorData
                let newMaskAccTD:  MPSGraphTensorData
                let newFlowAccBuf: MTLBuffer
                let newMaskAccBuf: MTLBuffer
                if accIsInSlotA {
                    newFlowAccTD  = flowAccTD_B
                    newMaskAccTD  = maskAccTD_B
                    newFlowAccBuf = p.flowAccBufB
                    newMaskAccBuf = p.maskAccBufB
                } else {
                    newFlowAccTD  = flowAccTD_A
                    newMaskAccTD  = maskAccTD_A
                    newFlowAccBuf = p.flowAccBufA
                    newMaskAccBuf = p.maskAccBufA
                }

                _ = addFlowExecutable.encode(to: mpsCB,
                                              inputs: [prevFlowTD, flowRawTD],
                                              results: [newFlowAccTD],
                                              executionDescriptor: nil)
                try encodeStageMask(to: mpsCB, previous: prevMaskTD, raw: maskRawTD,
                                    rawBuffer: p.maskRawBuf,
                                    output: newMaskAccTD, outputBuffer: newMaskAccBuf)

                accFlowTD    = newFlowAccTD
                accMaskTD    = newMaskAccTD
                accFlowBuf   = newFlowAccBuf
                accMaskBuf   = newMaskAccBuf
                accFeatTD    = outFeatTD
                accIsInSlotA = !accIsInSlotA
                featIsInSlotA = !featIsInSlotA
            }

            // Per-stage debug dump (gated by RIFE_DUMP_DIR).
            if let dumpDir = dumpDir {
                let device = context.device
                let intFlowBytes = intW * intH * 4 * 2
                let intMaskBytes = intW * intH * 1 * 2
                guard let flowStage = device.makeBuffer(length: intFlowBytes, options: .storageModeShared),
                      let maskStage = device.makeBuffer(length: intMaskBytes, options: .storageModeShared) else {
                    throw IFNetError.textureAllocationFailed
                }
                if let blitEnc = mpsCB.commandBuffer.makeBlitCommandEncoder() {
                    blitEnc.copy(from: accFlowBuf!, sourceOffset: 0,
                                 to: flowStage, destinationOffset: 0, size: intFlowBytes)
                    blitEnc.copy(from: accMaskBuf!, sourceOffset: 0,
                                 to: maskStage, destinationOffset: 0, size: intMaskBytes)
                    blitEnc.endEncoding()
                }
                mpsCB.commit()
                mpsCB.waitUntilCompleted()
                let flowStageTD = MPSGraphTensorData(flowStage, shape: flowShape, dataType: .float16)
                let maskStageTD = MPSGraphTensorData(maskStage, shape: maskShape, dataType: .float16)
                Self.dumpStageActivations(stageIndex: i,
                                          flow: flowStageTD,
                                          mask: maskStageTD,
                                          dumpDir: dumpDir)
                guard let cb2 = queue.makeCommandBuffer() else {
                    throw IFNetError.commandBufferFailed("dump: makeCommandBuffer failed")
                }
                mpsCB = MPSCommandBuffer(commandBuffer: cb2)
            }

            // Per-stage warp at INTERNAL res. Skip on the LAST stage — the final warp happens
            // at FULL res after we upsample the accumulated flow/mask.
            let isLastStage = (i == scaleList.count - 1)
            if isLastStage { continue }

            guard let enc = mpsCB.commandBuffer.makeComputeCommandEncoder() else {
                throw IFNetError.commandBufferFailed("stage \(i) post-encoder failed")
            }

            // Fused intermediate-stage warp: reads accFlow directly and writes warped0/warped1 + wf0/wf1 buffers
            // in a single compute dispatch, eliminating 8 extra dispatches and 6 intermediate texture round-trips.
            warp.encodeStageDirect(into: enc,
                                   src0: p.srcTex0Int,
                                   src1: p.srcTex1Int,
                                   f0: p.f0Tex,
                                   f1: p.f1Tex,
                                   accFlow: accFlowBuf!,
                                   warped0: p.stageWarped0Buf,
                                   warped1: p.stageWarped1Buf,
                                   wf0: p.stageWf0Buf,
                                   wf1: p.stageWf1Buf,
                                   width: intW,
                                   height: intH)

            enc.endEncoding()

            warped0IntTD = stageWarped0TD
            warped1IntTD = stageWarped1TD
        }

        // 5. Promote final flow/mask to FULL res.
        guard let _ = accFlowTD,
              let _ = accMaskTD,
              let finalFlowIntBuf = accFlowBuf else {
            // No stages ran — convert img0 directly to output as a fallback.
            guard let enc = mpsCB.commandBuffer.makeComputeCommandEncoder() else {
                throw IFNetError.commandBufferFailed("fallback convert: makeComputeCommandEncoder failed")
            }
            enc.setComputePipelineState(conv.rgbToBGRA)
            enc.setBuffer(p.img0FullBuf, offset: 0, index: 0)
            enc.setTexture(outTex, index: 0)
            dispatch2D(enc, conv.rgbToBGRA, gridW: width, gridH: height)
            enc.endEncoding()
            mpsCB.commit()
            mpsCB.waitUntilCompleted()
            return
        }

        guard let resolvedMaskBuf = accMaskBuf else { throw IFNetError.dimensionsMismatch }

        // 6. Single-dispatch fused final full-res flow upsample + dual warp + blend + BGRA writeout.
        guard let finalEnc = mpsCB.commandBuffer.makeComputeCommandEncoder() else {
            throw IFNetError.commandBufferFailed("final warp encoder failed")
        }
        finalEnc.setComputePipelineState(conv.finalWarpBlendToBGRA)
        finalEnc.setTexture(p.srcTex0Full, index: 0)
        finalEnc.setTexture(p.srcTex1Full, index: 1)
        finalEnc.setTexture(outTex, index: 2)
        finalEnc.setBuffer(finalFlowIntBuf, offset: 0, index: 0)
        finalEnc.setBuffer(resolvedMaskBuf, offset: 0, index: 1)
        var fullDim = SIMD2<UInt32>(UInt32(width), UInt32(height))
        var intDim = SIMD2<UInt32>(UInt32(intW), UInt32(intH))
        var valueScale: Float = useInternalScale ? Float(1.0 / internalScale) : 1.0
        var splitX: UInt32 = 0
        var drbaParams = SIMD2<Float>(timestep, drbaStrength)
        finalEnc.setBytes(&fullDim, length: MemoryLayout<SIMD2<UInt32>>.size, index: 2)
        finalEnc.setBytes(&intDim, length: MemoryLayout<SIMD2<UInt32>>.size, index: 3)
        finalEnc.setBytes(&valueScale, length: MemoryLayout<Float>.size, index: 4)
        finalEnc.setBytes(&splitX, length: MemoryLayout<UInt32>.size, index: 5)
        finalEnc.setBytes(&drbaParams, length: MemoryLayout<SIMD2<Float>>.size, index: 6)
        dispatch2D(finalEnc, conv.finalWarpBlendToBGRA, gridW: outTex.width, gridH: outTex.height)
        finalEnc.endEncoding()

        if gpuTimingEnabled {
            let cbRef = mpsCB.commandBuffer
            cbRef.addCompletedHandler { cb in
                let gpuMs = (cb.gpuEndTime - cb.gpuStartTime) * 1000
                let kernelMs = (cb.kernelEndTime - cb.kernelStartTime) * 1000
                let line = String(format: "[bench] gpu=%.2f ms kernel=%.2f ms\n", gpuMs, kernelMs)
                FileHandle.standardError.write(Data(line.utf8))
            }
        }

        mpsCB.commit()
        mpsCB.waitUntilCompleted()
        if let error = mpsCB.commandBuffer.error { throw error }
        completed = true
    }

    // MARK: - Stream encoding

    /// Single-frame encode: BGRA→RGB (full res) → optional downsample → encoder Head.
    /// Writes results into caller-provided buffers. No IFBlock stages run.
    /// Single MTLCommandBuffer, committed once + waitUntilCompleted.
    public func encodeFrame(frame:         CVPixelBuffer,
                            featBufOut:    MTLBuffer,
                            imgIntBufOut:  MTLBuffer,
                            imgFullBufOut: MTLBuffer) throws {
        var completed = false
        defer { if !completed { cacheReusable = false } }
        let queue = context.commandQueue
        let conv = context.conversionKernels
        let useInternalScale = internalScale != 1.0
        let intW = internalWidth
        let intH = internalHeight

        let input = try StreamInput(frame, cache: textureCache)
        defer { withExtendedLifetime(input) {} }

        guard let cb = queue.makeCommandBuffer() else {
            throw IFNetError.commandBufferFailed("makeCommandBuffer failed")
        }
        let mpsCB = MPSCommandBuffer(commandBuffer: cb)

        // Helper: dispatch a compute kernel grid covering the given dims.
        func dispatch2D(_ enc: MTLComputeCommandEncoder,
                        _ pipeline: MTLComputePipelineState,
                        gridW: Int, gridH: Int) {
            let w = pipeline.threadExecutionWidth
            let h = max(1, pipeline.maxTotalThreadsPerThreadgroup / w)
            let tg = MTLSize(width: w, height: h, depth: 1)
            let groups = MTLSize(
                width:  (gridW + w - 1) / w,
                height: (gridH + h - 1) / h,
                depth: 1)
            enc.dispatchThreadgroups(groups, threadsPerThreadgroup: tg)
        }

        guard let enc = mpsCB.commandBuffer.makeComputeCommandEncoder() else {
            throw IFNetError.commandBufferFailed("stream input encoder unavailable")
        }
        input.encode(enc, kernels: conv, output: imgFullBufOut, width: width, height: height)
        if useInternalScale {
            input.encode(enc, kernels: conv, output: imgIntBufOut, width: intW, height: intH,
                         inverseScale: Float(1 / internalScale))
        }
        enc.endEncoding()

        // 3. Encoder Head.
        let intRGBShape:   [NSNumber] = [1, NSNumber(value: intH), NSNumber(value: intW), 3]
        let intFeat4Shape: [NSNumber] = [1, NSNumber(value: intH), NSNumber(value: intW), 4]
        let imgIntTD = MPSGraphTensorData(imgIntBufOut, shape: intRGBShape,   dataType: .float16)
        let featTD   = MPSGraphTensorData(featBufOut,   shape: intFeat4Shape, dataType: .float16)
        encoderExecutable.encode(to: mpsCB,
                                  inputs: [imgIntTD],
                                  results: [featTD],
                                  executionDescriptor: nil)

        mpsCB.commit()
        mpsCB.waitUntilCompleted()
        if let error = mpsCB.commandBuffer.error { throw error }
        completed = true
    }

    // MARK: - Stream inference

    /// Stream inference with a cached previous frame.
    /// prev*Buf are caller-provided buffers populated from a prior encodeFrame
    /// or runStream call (no encoder runs on prev). Encoder runs only on curr,
    /// writing to curr*Buf. All 5 IFBlock stages, final warp+blend, and BGRA
    /// writeout proceed normally. Ordered command buffers per timestep, with
    /// preprocessing folded into the first and one final CPU wait (except dumps).
    public func runStream(curr:           CVPixelBuffer,
                          prevFeatBuf:    MTLBuffer, currFeatBuf:    MTLBuffer,
                          prevImgIntBuf:  MTLBuffer, currImgIntBuf:  MTLBuffer,
                          prevImgFullBuf: MTLBuffer, currImgFullBuf: MTLBuffer,
                          timesteps:      [Float],
                          outputs:        [CVPixelBuffer],
                          splitRatio:     Float = 0.0,
                          drbaStrength:   Float = 0.0) throws {
        var completed = false
        defer { if !completed { cacheReusable = false } }
        lastStreamTiming = nil
        precondition(timesteps.count == outputs.count,
                     "timesteps and outputs must have matching counts")
        // 输出可以裁剪，但不得超出完整推理网格。
        guard outputs.allSatisfy({ output in
            let w = CVPixelBufferGetWidth(output), h = CVPixelBufferGetHeight(output)
            let outFmt = CVPixelBufferGetPixelFormatType(output)
            let isPlanarYUV = (outFmt == kCVPixelFormatType_420YpCbCr8BiPlanarVideoRange || outFmt == kCVPixelFormatType_420YpCbCr10BiPlanarVideoRange)
            return (w == width && h == height) || ((supportsCroppedOutput || isPlanarYUV) && w <= width && h <= height)
        }) else {
            throw IFNetError.dimensionsMismatch
        }
        for t in timesteps {
            precondition(t > 0 && t < 1,
                         "timestep \(t) out of (0, 1)")
        }

        let verbose = ProcessInfo.processInfo.environment["RIFE_VERBOSE"] == "1"
        let dumpDir = ProcessInfo.processInfo.environment["RIFE_DUMP_DIR"]
        let benchStart = verbose ? DispatchTime.now() : nil
        defer {
            if verbose, let start = benchStart {
                let elapsedNs = DispatchTime.now().uptimeNanoseconds &- start.uptimeNanoseconds
                let ms = Double(elapsedNs) / 1_000_000
                FileHandle.standardError.write(Data(String(format: "[bench] stream inference: %.2f ms\n", ms).utf8))
            }
        }
        let gpuTimingEnabled = verbose
        let queue = context.commandQueue
        let conv = context.conversionKernels
        let warp = context.warpKernel
        let p = pool

        let useInternalScale = internalScale != 1.0
        let intW = internalWidth
        let intH = internalHeight

        // 1. Pixel-buffer-backed MTLTextures for curr input only.
        //    Outputs are bound per-timestep inside the multi-output loop.
        let input = try StreamInput(curr, cache: textureCache)
        defer { withExtendedLifetime(input) {} }

        // 2. Tensor data wrappers.
        let flowShape:    [NSNumber] = [1, NSNumber(value: intH), NSNumber(value: intW), 4]
        let maskShape:    [NSNumber] = [1, NSNumber(value: intH), NSNumber(value: intW), 1]
        let intRGBShape:  [NSNumber] = [1, NSNumber(value: intH), NSNumber(value: intW), 3]
        let intFeat4Shape:[NSNumber] = [1, NSNumber(value: intH), NSNumber(value: intW), 4]
        let intFeat8Shape:[NSNumber] = [1, NSNumber(value: intH), NSNumber(value: intW), 8]

        // Bind caller-provided prev/curr buffers for the prev/curr image and feat tensors.
        let img0IntTD = MPSGraphTensorData(prevImgIntBuf, shape: intRGBShape, dataType: .float16)
        let img1IntTD = MPSGraphTensorData(currImgIntBuf, shape: intRGBShape, dataType: .float16)

        let f0TD = MPSGraphTensorData(prevFeatBuf, shape: intFeat4Shape, dataType: .float16)
        let f1TD = MPSGraphTensorData(currFeatBuf, shape: intFeat4Shape, dataType: .float16)

        // Per-slot tensor-data wrappers (2 slots when internalScale <= 0.5 for multi-timestep GPU overlap).
        struct StageSlotTD {
            let buffers: BufferPool.StageSlot
            let wf0TD: MPSGraphTensorData
            let wf1TD: MPSGraphTensorData
            let flowAccTD_A: MPSGraphTensorData
            let maskAccTD_A: MPSGraphTensorData
            let flowAccTD_B: MPSGraphTensorData
            let maskAccTD_B: MPSGraphTensorData
            let flowRawTD: MPSGraphTensorData
            let maskRawTD: MPSGraphTensorData
            let featAccTD_A: MPSGraphTensorData
            let featAccTD_B: MPSGraphTensorData
            let stageWarped0TD: MPSGraphTensorData
            let stageWarped1TD: MPSGraphTensorData
        }
        let slotTDs: [StageSlotTD] = p.stageSlots.map { s in
            StageSlotTD(
                buffers: s,
                wf0TD: MPSGraphTensorData(s.stageWf0Buf, shape: intFeat4Shape, dataType: .float16),
                wf1TD: MPSGraphTensorData(s.stageWf1Buf, shape: intFeat4Shape, dataType: .float16),
                flowAccTD_A: MPSGraphTensorData(s.flowAccBufA, shape: flowShape, dataType: .float16),
                maskAccTD_A: MPSGraphTensorData(s.maskAccBufA, shape: maskShape, dataType: .float16),
                flowAccTD_B: MPSGraphTensorData(s.flowAccBufB, shape: flowShape, dataType: .float16),
                maskAccTD_B: MPSGraphTensorData(s.maskAccBufB, shape: maskShape, dataType: .float16),
                flowRawTD: MPSGraphTensorData(s.flowRawBuf, shape: flowShape, dataType: .float16),
                maskRawTD: MPSGraphTensorData(s.maskRawBuf, shape: maskShape, dataType: .float16),
                featAccTD_A: MPSGraphTensorData(s.stageFeatBufA, shape: intFeat8Shape, dataType: .float16),
                featAccTD_B: MPSGraphTensorData(s.stageFeatBufB, shape: intFeat8Shape, dataType: .float16),
                stageWarped0TD: MPSGraphTensorData(s.stageWarped0Buf, shape: intRGBShape, dataType: .float16),
                stageWarped1TD: MPSGraphTensorData(s.stageWarped1Buf, shape: intRGBShape, dataType: .float16)
            )
        }

        // Resolve immutable timestep tensors before submitting GPU work.
        let timestepBuffers = try timesteps.map { try pool.timestepBuffer($0) }
        var submitted: [(mps: MPSCommandBuffer, gpu: MTLCommandBuffer)] = []
        var outputPlanes: [NV12Output] = []
        var batchFinished = false
        defer {
            // Also drain on partial encoding/allocation failure before the caller
            // can reset or reuse the pool and streaming prev/curr buffers.
            if !batchFinished { submitted.last?.mps.waitUntilCompleted() }
            withExtendedLifetime((timestepBuffers, outputPlanes, outputs)) {}
        }

        // 3. Preprocessing shares the first timestep's command buffer.
        guard let cb = queue.makeCommandBuffer() else {
            throw IFNetError.commandBufferFailed("makeCommandBuffer failed")
        }
        var mpsCB = MPSCommandBuffer(commandBuffer: cb)

        // Helper: dispatch a compute kernel grid covering the given dims.
        func dispatch2D(_ enc: MTLComputeCommandEncoder, _ pipeline: MTLComputePipelineState,
                        gridW: Int, gridH: Int) {
            let w = pipeline.threadExecutionWidth
            let h = max(1, pipeline.maxTotalThreadsPerThreadgroup / w)
            let tg = MTLSize(width: w, height: h, depth: 1)
            let groups = MTLSize(
                width:  (gridW + w - 1) / w,
                height: (gridH + h - 1) / h,
                depth: 1
            )
            enc.dispatchThreadgroups(groups, threadsPerThreadgroup: tg)
        }

        // 3a. Full-res BGRA → RGB packed buffer (curr only; prev was written by a prior call) +
        //     expand BOTH prev and curr full-res RGB buffers to RGBA textures (warp source).
        do {
            guard let enc = mpsCB.commandBuffer.makeComputeCommandEncoder() else {
                throw IFNetError.commandBufferFailed("input convert: makeComputeCommandEncoder failed")
            }
            input.encode(enc, kernels: conv, output: currImgFullBuf, width: width, height: height)

            // RGB-buf → RGBA texture for BOTH prev and curr (pool textures are scratch,
            // refreshed every call regardless of which side the underlying buf came from).
            enc.setComputePipelineState(conv.rgbBufToRGBATex)
            enc.setBuffer(prevImgFullBuf, offset: 0, index: 0)
            enc.setTexture(p.srcTex0Full, index: 0)
            dispatch2D(enc, conv.rgbBufToRGBATex, gridW: width, gridH: height)
            enc.setBuffer(currImgFullBuf, offset: 0, index: 0)
            enc.setTexture(p.srcTex1Full, index: 0)
            dispatch2D(enc, conv.rgbBufToRGBATex, gridW: width, gridH: height)
            enc.endEncoding()
        }

        // 3b. Internal-res RGB packed buffer (downsample on curr only) +
        //     RGBA texture expansion for BOTH prev and curr internal-res buffers.
        if useInternalScale {
            guard let enc = mpsCB.commandBuffer.makeComputeCommandEncoder() else {
                throw IFNetError.commandBufferFailed("downsample fused: makeComputeCommandEncoder failed")
            }
            input.encode(enc, kernels: conv, output: currImgIntBuf, width: intW, height: intH,
                         inverseScale: Float(1 / internalScale))
            enc.endEncoding()
        }
        do {
            guard let enc = mpsCB.commandBuffer.makeComputeCommandEncoder() else {
                throw IFNetError.commandBufferFailed("internal expand: makeComputeCommandEncoder failed")
            }
            enc.setComputePipelineState(conv.rgbBufToRGBATex)
            enc.setBuffer(prevImgIntBuf, offset: 0, index: 0)
            enc.setTexture(p.srcTex0Int, index: 0)
            dispatch2D(enc, conv.rgbBufToRGBATex, gridW: intW, gridH: intH)
            enc.setBuffer(currImgIntBuf, offset: 0, index: 0)
            enc.setTexture(p.srcTex1Int, index: 0)
            dispatch2D(enc, conv.rgbBufToRGBATex, gridW: intW, gridH: intH)
            enc.endEncoding()
        }

        // 3c. Encoder Head on CURR ONLY (prev's feat was computed on a previous call).
        encoderExecutable.encode(to: mpsCB,
                                  inputs: [img1IntTD],
                                  results: [f1TD],
                                  executionDescriptor: nil)

        // 3d. Expand prev/curr feat buffers (4-ch fp16) → f0Tex/f1Tex (RGBA textures) for
        //     per-stage feature warps. Both expansions run each call (pool textures are scratch).
        do {
            guard let enc = mpsCB.commandBuffer.makeComputeCommandEncoder() else {
                throw IFNetError.commandBufferFailed("feat expand: makeComputeCommandEncoder failed")
            }
            enc.setComputePipelineState(conv.rgba4BufToRGBATex)
            enc.setBuffer(prevFeatBuf, offset: 0, index: 0)
            enc.setTexture(p.f0Tex, index: 0)
            dispatch2D(enc, conv.rgba4BufToRGBATex, gridW: intW, gridH: intH)
            enc.setBuffer(currFeatBuf, offset: 0, index: 0)
            enc.setTexture(p.f1Tex, index: 0)
            dispatch2D(enc, conv.rgba4BufToRGBATex, gridW: intW, gridH: intH)
            enc.endEncoding()
        }

        // Phase 7: Fast-tier multi-timestep midpoint flow reuse.
        // Run full IFBlock inference once at the timestep closest to 0.5, then reproject
        // its bidirectional flow & occlusion mask to sibling timesteps (e.g. 0.25, 0.75)
        // in a single <0.1 ms Metal dispatch (~55% lower GPU cost on 4x interpolation).
        let midpointIdx: Int? = {
            guard timesteps.count >= 2, useInternalScale, internalScale <= 0.55, dumpDir == nil else {
                return nil
            }
            let best = timesteps.indices.min(by: { abs(timesteps[$0] - 0.5) < abs(timesteps[$1] - 0.5) })
            if let best, timesteps[best] > 0.15, timesteps[best] < 0.85 {
                return best
            }
            return nil
        }()
        let executionOrder: [Int] = {
            if let mid = midpointIdx {
                return [mid] + timesteps.indices.filter { $0 != mid }
            }
            return Array(timesteps.indices)
        }()

        var sharedMidFlowBuf: MTLBuffer? = nil
        var sharedMidMaskBuf: MTLBuffer? = nil
        var sharedMidTimestep: Float = 0.5

        // Alternate between independent StageSlots across timesteps (2 slots for Fast/Balanced)
        // so GPU execution of timestep N+1's stages can overlap with timestep N's final warp.
        for (stepPos, outIdx) in executionOrder.enumerated() {
            let isMidpointAnchor = (midpointIdx == outIdx)
            let canReproject = (!isMidpointAnchor && sharedMidFlowBuf != nil && sharedMidMaskBuf != nil)
            let slotIndex: Int
            if midpointIdx != nil {
                // Keep slot 0 intact for the midpoint anchor's flow/mask buffers.
                slotIndex = isMidpointAnchor ? 0 : (slotTDs.count > 1 ? 1 : 0)
            } else {
                slotIndex = stepPos % slotTDs.count
            }
            let slot = slotTDs[slotIndex]
            let sb = slot.buffers
            let tTD = MPSGraphTensorData(timestepBuffers[outIdx], shape: maskShape, dataType: .float16)
            if stepPos > 0 {
                guard let cb2 = queue.makeCommandBuffer() else {
                    throw IFNetError.commandBufferFailed("per-timestep makeCommandBuffer failed")
                }
                mpsCB = MPSCommandBuffer(commandBuffer: cb2)
            }

            var accFlowTD: MPSGraphTensorData? = nil
            var accMaskTD: MPSGraphTensorData? = nil
            var accFlowBuf: MTLBuffer? = nil
            var accMaskBuf: MTLBuffer? = nil
            var accFeatTD: MPSGraphTensorData? = nil
            var warped0IntTD: MPSGraphTensorData? = nil
            var warped1IntTD: MPSGraphTensorData? = nil
            var accIsInSlotA = true
            var featIsInSlotA = true

            if canReproject, let midFlow = sharedMidFlowBuf, let midMask = sharedMidMaskBuf {
                // Select a destination buffer that never aliases sharedMidFlowBuf/sharedMidMaskBuf.
                let dstFlowBuf = (midFlow === sb.flowAccBufA) ? sb.flowAccBufB : sb.flowAccBufA
                let dstMaskBuf = (midMask === sb.maskAccBufA) ? sb.maskAccBufB : sb.maskAccBufA
                guard let repEnc = mpsCB.commandBuffer.makeComputeCommandEncoder() else {
                    throw IFNetError.commandBufferFailed("flow reproject encoder failed")
                }
                repEnc.setComputePipelineState(conv.reprojectFlowMask)
                repEnc.setBuffer(midFlow, offset: 0, index: 0)
                repEnc.setBuffer(midMask, offset: 0, index: 1)
                repEnc.setBuffer(dstFlowBuf, offset: 0, index: 2)
                repEnc.setBuffer(dstMaskBuf, offset: 0, index: 3)
                var dim = SIMD2<UInt32>(UInt32(intW), UInt32(intH))
                var tParams = SIMD2<Float>(sharedMidTimestep, timesteps[outIdx])
                repEnc.setBytes(&dim, length: MemoryLayout<SIMD2<UInt32>>.size, index: 4)
                repEnc.setBytes(&tParams, length: MemoryLayout<SIMD2<Float>>.size, index: 5)
                dispatch2D(repEnc, conv.reprojectFlowMask, gridW: intW, gridH: intH)
                repEnc.endEncoding()
                accFlowBuf = dstFlowBuf
                accMaskBuf = dstMaskBuf
            } else {
            for i in 0..<scaleList.count {
                let stage = stageExecutables[i]

                let outFeatTD: MPSGraphTensorData
                if i == 0 {
                    outFeatTD = slot.featAccTD_A
                } else {
                    outFeatTD = featIsInSlotA ? slot.featAccTD_B : slot.featAccTD_A
                }

                let orderedData: [MPSGraphTensorData]
                if i == 0 {
                    orderedData = [img0IntTD, img1IntTD, f0TD, f1TD, tTD]
                } else {
                    orderedData = [
                        tTD,
                        warped0IntTD!, warped1IntTD!,
                        slot.wf0TD, slot.wf1TD,
                        accMaskTD!, accFeatTD!, accFlowTD!,
                    ]
                }
                let inputs: [MPSGraphTensorData] = stage.feedIndices.map { orderedData[$0] }

                if i == 0 {
                    _ = stage.executable.encode(to: mpsCB,
                                                 inputs: inputs,
                                                 results: [slot.flowAccTD_A, slot.maskAccTD_A, outFeatTD],
                                                 executionDescriptor: nil)
                    accFlowTD    = slot.flowAccTD_A
                    accMaskTD    = slot.maskAccTD_A
                    accFlowBuf   = sb.flowAccBufA
                    accMaskBuf   = sb.maskAccBufA
                    accFeatTD    = outFeatTD
                    accIsInSlotA = true
                    featIsInSlotA = true
                } else {
                    _ = stage.executable.encode(to: mpsCB,
                                                 inputs: inputs,
                                                 results: [slot.flowRawTD, slot.maskRawTD, outFeatTD],
                                                 executionDescriptor: nil)

                    guard let prevFlowTD = accFlowTD, let prevMaskTD = accMaskTD else {
                        throw IFNetError.dimensionsMismatch
                    }

                    let newFlowAccTD:  MPSGraphTensorData
                    let newMaskAccTD:  MPSGraphTensorData
                    let newFlowAccBuf: MTLBuffer
                    let newMaskAccBuf: MTLBuffer
                    if accIsInSlotA {
                        newFlowAccTD  = slot.flowAccTD_B
                        newMaskAccTD  = slot.maskAccTD_B
                        newFlowAccBuf = sb.flowAccBufB
                        newMaskAccBuf = sb.maskAccBufB
                    } else {
                        newFlowAccTD  = slot.flowAccTD_A
                        newMaskAccTD  = slot.maskAccTD_A
                        newFlowAccBuf = sb.flowAccBufA
                        newMaskAccBuf = sb.maskAccBufA
                    }

                    if var rounding = accumulationRounding {
                        if replacesStageMask { rounding.y = 2 }
                        guard let encoder = mpsCB.commandBuffer.makeComputeCommandEncoder() else {
                            throw IFNetError.commandBufferFailed("flow/mask accumulation encoder failed")
                        }
                        encoder.setComputePipelineState(conv.accumulateFlowMask)
                        encoder.setBuffer(accFlowBuf!, offset: 0, index: 0)
                        encoder.setBuffer(sb.flowRawBuf, offset: 0, index: 1)
                        encoder.setBuffer(newFlowAccBuf, offset: 0, index: 2)
                        encoder.setBuffer(accMaskBuf!, offset: 0, index: 3)
                        encoder.setBuffer(sb.maskRawBuf, offset: 0, index: 4)
                        encoder.setBuffer(newMaskAccBuf, offset: 0, index: 5)
                        var dimensions = SIMD2<UInt32>(UInt32(intW), UInt32(intH))
                        encoder.setBytes(&dimensions, length: MemoryLayout<SIMD2<UInt32>>.size, index: 6)
                        encoder.setBytes(&rounding, length: MemoryLayout<SIMD2<UInt32>>.size, index: 7)
                        dispatch2D(encoder, conv.accumulateFlowMask, gridW: intW, gridH: intH)
                        encoder.endEncoding()
                    } else {
                        _ = addFlowExecutable.encode(to: mpsCB,
                                                      inputs: [prevFlowTD, slot.flowRawTD],
                                                      results: [newFlowAccTD],
                                                      executionDescriptor: nil)
                        try encodeStageMask(to: mpsCB, previous: prevMaskTD, raw: slot.maskRawTD,
                                            rawBuffer: sb.maskRawBuf,
                                            output: newMaskAccTD, outputBuffer: newMaskAccBuf)
                    }

                    accFlowTD    = newFlowAccTD
                    accMaskTD    = newMaskAccTD
                    accFlowBuf   = newFlowAccBuf
                    accMaskBuf   = newMaskAccBuf
                    accFeatTD    = outFeatTD
                    accIsInSlotA = !accIsInSlotA
                    featIsInSlotA = !featIsInSlotA
                }

                if let dumpDir = dumpDir {
                    let device = context.device
                    let intFlowBytes = intW * intH * 4 * 2
                    let intMaskBytes = intW * intH * 1 * 2
                    guard let flowStage = device.makeBuffer(length: intFlowBytes, options: .storageModeShared),
                          let maskStage = device.makeBuffer(length: intMaskBytes, options: .storageModeShared) else {
                        throw IFNetError.textureAllocationFailed
                    }
                    if let blitEnc = mpsCB.commandBuffer.makeBlitCommandEncoder() {
                        blitEnc.copy(from: accFlowBuf!, sourceOffset: 0,
                                     to: flowStage, destinationOffset: 0, size: intFlowBytes)
                        blitEnc.copy(from: accMaskBuf!, sourceOffset: 0,
                                     to: maskStage, destinationOffset: 0, size: intMaskBytes)
                        blitEnc.endEncoding()
                    }
                    let debugCommand = mpsCB.commandBuffer
                    mpsCB.commit()
                    mpsCB.waitUntilCompleted()
                    if let error = debugCommand.error { throw error }
                    let flowStageTD = MPSGraphTensorData(flowStage, shape: flowShape, dataType: .float16)
                    let maskStageTD = MPSGraphTensorData(maskStage, shape: maskShape, dataType: .float16)
                    Self.dumpStageActivations(stageIndex: i,
                                              flow: flowStageTD,
                                              mask: maskStageTD,
                                              dumpDir: dumpDir)
                    guard let cb2 = queue.makeCommandBuffer() else {
                        throw IFNetError.commandBufferFailed("dump: makeCommandBuffer failed")
                    }
                    mpsCB = MPSCommandBuffer(commandBuffer: cb2)
                }

                let isLastStage = (i == scaleList.count - 1)
                if isLastStage { continue }

                guard let enc = mpsCB.commandBuffer.makeComputeCommandEncoder() else {
                    throw IFNetError.commandBufferFailed("stage \(i) post-encoder failed")
                }

                warp.encodeStageDirect(into: enc,
                                       src0: p.srcTex0Int,
                                       src1: p.srcTex1Int,
                                       f0: p.f0Tex,
                                       f1: p.f1Tex,
                                       accFlow: accFlowBuf!,
                                       warped0: sb.stageWarped0Buf,
                                       warped1: sb.stageWarped1Buf,
                                       wf0: sb.stageWf0Buf,
                                       wf1: sb.stageWf1Buf,
                                       width: intW,
                                       height: intH)

                enc.endEncoding()

                warped0IntTD = slot.stageWarped0TD
                warped1IntTD = slot.stageWarped1TD
            }
            if isMidpointAnchor {
                sharedMidFlowBuf = accFlowBuf
                sharedMidMaskBuf = accMaskBuf
                sharedMidTimestep = timesteps[outIdx]
            }
            } // end if canReproject / else full inference

            // 5. Final flow/mask + full-res warp + blend + writeout for THIS timestep.
            guard let finalFlowIntBuf = accFlowBuf else {
                // No stages ran — fallback. Convert prev img to this output.
                let output = outputs[outIdx]
                let fallbackFmt = CVPixelBufferGetPixelFormatType(output)
                guard fallbackFmt != kCVPixelFormatType_420YpCbCr8BiPlanarVideoRange,
                      fallbackFmt != kCVPixelFormatType_420YpCbCr10BiPlanarVideoRange else {
                    throw IFNetError.commandBufferFailed("YUV output requires inference stages")
                }
                let outTex = try PixelBufferConvert.makeTexture(from: output, textureCache: textureCache)
                guard let enc = mpsCB.commandBuffer.makeComputeCommandEncoder() else {
                    throw IFNetError.commandBufferFailed("fallback convert: makeComputeCommandEncoder failed")
                }
                enc.setComputePipelineState(conv.rgbToBGRA)
                enc.setBuffer(prevImgFullBuf, offset: 0, index: 0)
                enc.setTexture(outTex, index: 0)
                dispatch2D(enc, conv.rgbToBGRA, gridW: width, gridH: height)
                enc.endEncoding()
                submitted.append((mpsCB, mpsCB.rootCommandBuffer))
                mpsCB.commit()
                continue
            }

            guard let resolvedMaskBuf = accMaskBuf else { throw IFNetError.dimensionsMismatch }

            // 6. Full-res warp + blend + BGRA writeout.
            let output = outputs[outIdx]
            let outFmt = CVPixelBufferGetPixelFormatType(output)
            let planar = (outFmt == kCVPixelFormatType_420YpCbCr8BiPlanarVideoRange || outFmt == kCVPixelFormatType_420YpCbCr10BiPlanarVideoRange)
            let nv12 = planar ? try NV12Output(output, cache: textureCache) : nil
            let packedTexture = planar ? nil : try PixelBufferConvert.makeTexture(from: output, textureCache: textureCache)
            if let nv12 { outputPlanes.append(nv12) }

            // Single-dispatch fused final full-res flow upsample + dual warp + blend + NV12/P010/BGRA writeout.
            guard let finalEnc = mpsCB.commandBuffer.makeComputeCommandEncoder() else {
                throw IFNetError.commandBufferFailed("final warp encoder failed")
            }
            let valueScale: Float = useInternalScale ? Float(1.0 / internalScale) : 1.0
            let outW = CVPixelBufferGetWidth(output)
            let clampedSplit = min(1.0, max(0.0, splitRatio))
            var splitX: UInt32 = clampedSplit > 0.001 ? (UInt32((Float(outW) * clampedSplit).rounded()) & ~1) : 0
            var drbaParams = SIMD2<Float>(timesteps[outIdx], drbaStrength)
            if let nv12 {
                nv12.encodeFinalWarpBlend(finalEnc,
                                          pipeline: nv12.is10Bit ? conv.finalWarpBlendToP010 : conv.finalWarpBlendToNV12,
                                          src0: p.srcTex0Full, src1: p.srcTex1Full,
                                          flow: finalFlowIntBuf, mask: resolvedMaskBuf,
                                          fullWidth: width, fullHeight: height,
                                          intWidth: intW, intHeight: intH,
                                          valueScale: valueScale,
                                          splitX: splitX,
                                          timestep: timesteps[outIdx],
                                          drbaStrength: drbaStrength)
            } else if let outTex = packedTexture {
                finalEnc.setComputePipelineState(conv.finalWarpBlendToBGRA)
                finalEnc.setTexture(p.srcTex0Full, index: 0)
                finalEnc.setTexture(p.srcTex1Full, index: 1)
                finalEnc.setTexture(outTex, index: 2)
                finalEnc.setBuffer(finalFlowIntBuf, offset: 0, index: 0)
                finalEnc.setBuffer(resolvedMaskBuf, offset: 0, index: 1)
                var fullDim = SIMD2<UInt32>(UInt32(width), UInt32(height))
                var intDim = SIMD2<UInt32>(UInt32(intW), UInt32(intH))
                var scaleVal = valueScale
                finalEnc.setBytes(&fullDim, length: MemoryLayout<SIMD2<UInt32>>.size, index: 2)
                finalEnc.setBytes(&intDim, length: MemoryLayout<SIMD2<UInt32>>.size, index: 3)
                finalEnc.setBytes(&scaleVal, length: MemoryLayout<Float>.size, index: 4)
                finalEnc.setBytes(&splitX, length: MemoryLayout<UInt32>.size, index: 5)
                finalEnc.setBytes(&drbaParams, length: MemoryLayout<SIMD2<Float>>.size, index: 6)
                dispatch2D(finalEnc, conv.finalWarpBlendToBGRA, gridW: outTex.width, gridH: outTex.height)
            }
            finalEnc.endEncoding()

            if gpuTimingEnabled && outIdx == timesteps.count - 1 {
                let cbRef = mpsCB.commandBuffer
                cbRef.addCompletedHandler { cb in
                    let gpuMs = (cb.gpuEndTime - cb.gpuStartTime) * 1000
                    let kernelMs = (cb.kernelEndTime - cb.kernelStartTime) * 1000
                    let line = String(format: "[bench] stream last-command gpu=%.2f ms kernel=%.2f ms\n", gpuMs, kernelMs)
                    FileHandle.standardError.write(Data(line.utf8))
                }
            }

            submitted.append((mpsCB, mpsCB.rootCommandBuffer))
            mpsCB.commit()
        }  // end per-timestep loop
        if timesteps.isEmpty {
            submitted.append((mpsCB, mpsCB.rootCommandBuffer))
            mpsCB.commit()
        }
        let waitStart = ProcessInfo.processInfo.systemUptime
        submitted.last?.mps.waitUntilCompleted()
        let waitMS = (ProcessInfo.processInfo.systemUptime - waitStart) * 1000
        batchFinished = true
        if let error = cb.error { throw error }
        for command in submitted {
            if let error = command.gpu.error { throw error }
        }
        // Dump mode inserts synchronous readbacks; do not publish misleading
        // normal-path timings. No additional GPU waits or callbacks are added.
        if dumpDir == nil, !timesteps.isEmpty, let last = submitted.last?.gpu {
            let start = cb.gpuStartTime, end = last.gpuEndTime
            if start.isFinite, end.isFinite, start > 0, end >= start {
                lastStreamTiming = ((end - start) * 1000, waitMS)
            }
        }
        completed = true
    }

    private func encodeStageMask(to command: MPSCommandBuffer,
                                 previous: MPSGraphTensorData, raw: MPSGraphTensorData,
                                 rawBuffer: MTLBuffer,
                                 output: MPSGraphTensorData, outputBuffer: MTLBuffer) throws {
        if replacesStageMask {
            guard let blit = command.commandBuffer.makeBlitCommandEncoder() else {
                throw IFNetError.commandBufferFailed("mask replacement encoder")
            }
            blit.copy(from: rawBuffer, sourceOffset: 0, to: outputBuffer,
                      destinationOffset: 0, size: internalWidth * internalHeight * 2)
            blit.endEncoding()
        } else {
            guard let addMaskExecutable else { throw IFNetError.dimensionsMismatch }
            addMaskExecutable.encode(to: command, inputs: [previous, raw], results: [output], executionDescriptor: nil)
        }
    }

    // MARK: - Per-stage debug dump (gated by RIFE_DUMP_DIR env var)

    private static func tensorDataToFloat32(_ td: MPSGraphTensorData) -> [Float] {
        let shape = td.shape
        let elemCount = shape.reduce(1) { $0 * $1.intValue }
        var fp16 = [UInt16](repeating: 0, count: elemCount)
        td.mpsndarray().readBytes(&fp16, strideBytes: nil as UnsafeMutablePointer<Int>?)
        return fp16.map { HalfPrecision.bitsToFloat($0) }
    }

    private static func dumpStageActivations(stageIndex: Int,
                                              flow: MPSGraphTensorData,
                                              mask: MPSGraphTensorData,
                                              dumpDir: String) {
        let dir = URL(fileURLWithPath: dumpDir)
        let flowValues = tensorDataToFloat32(flow)
        let maskValues = tensorDataToFloat32(mask)

        let flowShape = flow.shape.map { $0.intValue }
        let maskShape = mask.shape.map { $0.intValue }

        let flowURL = dir.appendingPathComponent("stage\(stageIndex)_flow.npy")
        let maskURL = dir.appendingPathComponent("stage\(stageIndex)_mask.npy")

        try? writeNumpyFloat32(flowValues, shape: flowShape, to: flowURL)
        try? writeNumpyFloat32(maskValues, shape: maskShape, to: maskURL)
    }

    private static func writeNumpyFloat32(_ values: [Float], shape: [Int], to url: URL) throws {
        let header = "{'descr': '<f4', 'fortran_order': False, 'shape': (\(shape.map(String.init).joined(separator: ", ")))}"
        var headerStr = header
        let baseLen = 10 + headerStr.utf8.count + 1
        let padding = (64 - (baseLen % 64)) % 64
        headerStr.append(String(repeating: " ", count: padding))
        headerStr.append("\n")

        var data = Data()
        data.append(0x93)
        data.append(contentsOf: "NUMPY".utf8)
        data.append(0x01)
        data.append(0x00)
        let headerLenLE = UInt16(headerStr.utf8.count).littleEndian
        withUnsafeBytes(of: headerLenLE) { data.append(contentsOf: $0) }
        data.append(contentsOf: headerStr.utf8)
        values.withUnsafeBytes { rawBuf in
            data.append(contentsOf: rawBuf)
        }
        try data.write(to: url)
    }
}
