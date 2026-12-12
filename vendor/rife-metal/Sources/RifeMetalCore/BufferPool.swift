import Foundation
import Metal

// MARK: - BufferPool

/// Pre-allocates all intermediate MTLBuffers and MTLTextures needed by IFNetGraph.run() at
/// IFNetGraph construction time, then exposes them as named properties so run() can reuse them
/// without any per-call heap traffic.
///
/// Layout (all fp16):
///   fullRGBByteCount  = W × H × 3 × 2
///   intRGBByteCount   = intW × intH × 3 × 2
///   intFlowByteCount  = intW × intH × 4 × 2
///   intMaskByteCount  = intW × intH × 1 × 2
///
/// Buffers that the CPU writes into (input RGB, t constant) use .storageModeShared.
/// Pure GPU-side intermediates (warped scratch, flow/mask accumulators, output) use .private
/// when allocated from a heap, falling back to .shared when not on a heap (for debugging
/// or when heap allocation fails).
///
/// RIFE_DUMP_DIR: The debug dump path reads back MPSGraphTensorData via MPSNDArray, not
/// directly via MTLBuffer.contents(), so private-storage buffers work fine for dump too.
final class BufferPool {

    // MARK: Stored heap (optional)

    /// Owns all private-mode allocations when heap creation succeeds.
    let heap: MTLHeap?

    // MARK: Input buffers (CPU-writable → .shared)

    /// Full-res packed fp16 RGB for input image 0:  [1, H,    W,    3]
    let img0FullBuf: MTLBuffer
    /// Full-res packed fp16 RGB for input image 1:  [1, H,    W,    3]
    let img1FullBuf: MTLBuffer
    /// Internal-res packed fp16 RGB for IFNet stage 0 image 0:  [1, intH, intW, 3]
    /// When internalScale == 1.0 this is the same object as img0FullBuf.
    let img0IntBuf: MTLBuffer
    /// Internal-res packed fp16 RGB for IFNet stage 0 image 1.
    /// When internalScale == 1.0 this is the same object as img1FullBuf.
    let img1IntBuf: MTLBuffer
    // Immutable timestep tensors, keyed by the actual fp16 value. No CPU writes
    // may race a previously submitted timestep. Eviction drops only our reference;
    // callers/command buffers retain any tensor still in flight.
    private let timestepDevice: MTLDevice
    private let timestepByteCount: Int
    private var cachedTimesteps: [(bits: UInt16, buffer: MTLBuffer)] = []

    // Caller owns the serial inference queue and has drained submitted work.
    func releaseCachedTimesteps() { cachedTimesteps.removeAll(keepingCapacity: false) }

    func timestepBuffer(_ t: Float) throws -> MTLBuffer {
        let bits = HalfPrecision.floatToBits(t)
        if let hit = cachedTimesteps.first(where: { $0.bits == bits }) { return hit.buffer }
        guard let buffer = timestepDevice.makeBuffer(length: timestepByteCount, options: .storageModeShared) else {
            throw IFNetError.textureAllocationFailed
        }
        let count = timestepByteCount / MemoryLayout<UInt16>.stride
        buffer.contents().bindMemory(to: UInt16.self, capacity: count).initialize(repeating: bits, count: count)
        if cachedTimesteps.count == 24 { cachedTimesteps.removeFirst() }
        cachedTimesteps.append((bits, buffer))
        return buffer
    }

    // MARK: Source RGBA textures (GPU-write from bgraToRGB + rgbBufToRGBATex → GPU-read in warp)

    /// Internal-res RGBA16Float source texture for warp (from img0Int).
    let srcTex0Int: MTLTexture
    /// Internal-res RGBA16Float source texture for warp (from img1Int).
    let srcTex1Int: MTLTexture
    /// Full-res RGBA16Float source texture for warp (from img0Full).
    let srcTex0Full: MTLTexture
    /// Full-res RGBA16Float source texture for warp (from img1Full).
    let srcTex1Full: MTLTexture

    // MARK: Per-timestep activation ring slots (GPU-only)
    //
    // For internalScale <= 0.5 (Fast / Balanced), we allocate 2 independent StageSlots so
    // multi-timestep batches (4×, 24→60, anime decimation) can overlap GPU work across
    // adjacent timesteps without hazard-tracking serialization on shared scratch buffers.
    // For HQ (internalScale == 1.0), 1 slot is kept to stay conservative on VRAM.
    struct StageSlot {
        let flowRawBuf: MTLBuffer
        let maskRawBuf: MTLBuffer
        let flowAccBufA: MTLBuffer
        let maskAccBufA: MTLBuffer
        let flowAccBufB: MTLBuffer
        let maskAccBufB: MTLBuffer
        let stageWarped0Buf: MTLBuffer
        let stageWarped1Buf: MTLBuffer
        let stageFeatBufA: MTLBuffer
        let stageFeatBufB: MTLBuffer
        let stageWf0Buf: MTLBuffer
        let stageWf1Buf: MTLBuffer
    }

    /// 2 slots for internalScale <= 0.5, 1 slot otherwise.
    let stageSlots: [StageSlot]

    var flowRawBuf: MTLBuffer { stageSlots[0].flowRawBuf }
    var maskRawBuf: MTLBuffer { stageSlots[0].maskRawBuf }
    var flowAccBufA: MTLBuffer { stageSlots[0].flowAccBufA }
    var maskAccBufA: MTLBuffer { stageSlots[0].maskAccBufA }
    var flowAccBufB: MTLBuffer { stageSlots[0].flowAccBufB }
    var maskAccBufB: MTLBuffer { stageSlots[0].maskAccBufB }
    var stageWarped0Buf: MTLBuffer { stageSlots[0].stageWarped0Buf }
    var stageWarped1Buf: MTLBuffer { stageSlots[0].stageWarped1Buf }
    var stageFeatBufA: MTLBuffer { stageSlots[0].stageFeatBufA }
    var stageFeatBufB: MTLBuffer { stageSlots[0].stageFeatBufB }
    var stageWf0Buf: MTLBuffer { stageSlots[0].stageWf0Buf }
    var stageWf1Buf: MTLBuffer { stageSlots[0].stageWf1Buf }

    // MARK: v4.26 encoder feature buffers (GPU-only, NHWC fp16, shared read-only across timesteps)

    /// Encoder feature for img0 at internal res:  [1, intH, intW, 4]
    let f0Buf: MTLBuffer
    /// Encoder feature for img1 at internal res:  [1, intH, intW, 4]
    let f1Buf: MTLBuffer

    /// RGBA16Float texture views for warp source (read-only after encoder Head fills f0Buf/f1Buf).
    let f0Tex: MTLTexture
    let f1Tex: MTLTexture

    // Final full-res warp + blend runs in a single fused compute kernel reading
    // accFlow/accMask and srcTex{0,1}Full directly — no finalFlowTex or finalWarpedBuf needed.

    // MARK: Initialisation

    init(device: MTLDevice,
         paddedW: Int,
         paddedH: Int,
         internalWidth intW: Int,
         internalHeight intH: Int,
         internalScale: Double) throws {

        let fullRGBBytes  = paddedW * paddedH * 3 * 2
        let intRGBBytes   = intW   * intH   * 3 * 2
        let intFlowBytes  = intW   * intH   * 4 * 2
        let intMaskBytes  = intW   * intH   * 1 * 2
        let intFeat4Bytes = intW   * intH   * 4 * 2  // 4-ch fp16 encoder/warped feat
        let intFeatBytes  = intW   * intH   * 8 * 2  // 8-ch fp16 per-stage feat ping-pong

        let useInternalScale = internalScale != 1.0
        let slotCount = internalScale <= 0.5 ? 2 : 1

        // Helper: size (bytes) an MTLTextureDescriptor would occupy on this device.
        func heapTexBytes(_ desc: MTLTextureDescriptor) -> Int {
            return device.heapTextureSizeAndAlign(descriptor: desc).size
        }
        func heapBufBytes(_ length: Int) -> Int {
            return device.heapBufferSizeAndAlign(length: length, options: .storageModePrivate).size
        }

        // Build descriptors for all private textures upfront so we can sum their heap sizes.
        func rgbaDesc(w: Int, h: Int) -> MTLTextureDescriptor {
            let d = MTLTextureDescriptor.texture2DDescriptor(
                pixelFormat: .rgba16Float, width: w, height: h, mipmapped: false)
            d.usage = [.shaderRead, .shaderWrite]
            d.storageMode = .private
            return d
        }
        let srcTex0IntDesc   = rgbaDesc(w: intW,    h: intH)
        let srcTex1IntDesc   = rgbaDesc(w: intW,    h: intH)
        let srcTex0FullDesc  = rgbaDesc(w: paddedW, h: paddedH)
        let srcTex1FullDesc  = rgbaDesc(w: paddedW, h: paddedH)
        // v4.26: 4-ch feature texture descriptor (shared shape for f0/f1).
        let feat4Desc        = rgbaDesc(w: intW,    h: intH)

        // Compute total heap bytes needed (buffers + textures, all private).
        var perSlotBytes = 0
        perSlotBytes += heapBufBytes(intFlowBytes) * 3   // flowRawBuf, flowAccBufA, flowAccBufB
        perSlotBytes += heapBufBytes(intMaskBytes) * 3   // maskRawBuf, maskAccBufA, maskAccBufB
        perSlotBytes += heapBufBytes(intRGBBytes)  * 2   // stageWarped0Buf, stageWarped1Buf
        perSlotBytes += heapBufBytes(intFeatBytes) * 2   // stageFeatBufA, stageFeatBufB
        perSlotBytes += heapBufBytes(intFeat4Bytes) * 2  // stageWf0Buf, stageWf1Buf

        var heapBytes = perSlotBytes * slotCount
        // Shared read-only textures
        heapBytes += heapTexBytes(srcTex0IntDesc)
        heapBytes += heapTexBytes(srcTex1IntDesc)
        heapBytes += heapTexBytes(srcTex0FullDesc)
        heapBytes += heapTexBytes(srcTex1FullDesc)
        // v4.26 encoder feature buffers & textures (shared across timesteps)
        heapBytes += heapBufBytes(intFeat4Bytes) * 2     // f0Buf, f1Buf
        heapBytes += heapTexBytes(feat4Desc)     * 2     // f0Tex, f1Tex

        // Add 25% slack so Metal's internal alignment bookkeeping doesn't push us over.
        let heapSize = (heapBytes * 5) / 4

        // Try to create the heap; fall back gracefully if creation or any sub-alloc fails.
        var attemptedHeap: MTLHeap? = nil
        do {
            let heapDesc = MTLHeapDescriptor()
            heapDesc.size = heapSize
            heapDesc.storageMode = .private
            heapDesc.hazardTrackingMode = .tracked
            attemptedHeap = device.makeHeap(descriptor: heapDesc)
        }

        // Helper: allocate a private buffer from heap, fall back to device if heap is nil or full.
        func makePrivateBuf(_ length: Int) -> MTLBuffer? {
            if let h = attemptedHeap,
               let b = h.makeBuffer(length: length, options: .storageModePrivate) {
                return b
            }
            return device.makeBuffer(length: length, options: .storageModePrivate)
        }

        // Helper: allocate a private texture from heap, fall back to device.
        func makePrivateTex(_ desc: MTLTextureDescriptor) -> MTLTexture? {
            if let h = attemptedHeap,
               let t = h.makeTexture(descriptor: desc) {
                return t
            }
            let fallbackDesc = desc.copy() as! MTLTextureDescriptor
            fallbackDesc.storageMode = .private
            return device.makeTexture(descriptor: fallbackDesc)
        }

        // ------------------------------------------------------------------ //
        // CPU-visible (shared) buffers — NOT on the private heap.             //
        // ------------------------------------------------------------------ //
        guard let _img0FullBuf = device.makeBuffer(length: fullRGBBytes, options: .storageModeShared),
              let _img1FullBuf = device.makeBuffer(length: fullRGBBytes, options: .storageModeShared),
              let _tBuf        = device.makeBuffer(length: intMaskBytes, options: .storageModeShared)
        else { throw IFNetError.textureAllocationFailed }
        self.img0FullBuf = _img0FullBuf
        self.img1FullBuf = _img1FullBuf
        self.timestepDevice = device
        self.timestepByteCount = intMaskBytes

        // Initialize tBuf with t=0.5 so a default IFNetGraph.run() with the timestep arg omitted
        // yields the historical midframe; all cached tensors remain immutable.
        let tPtr = _tBuf.contents().bindMemory(to: UInt16.self, capacity: intW * intH)
        let defaultTimestep = HalfPrecision.floatToBits(0.5)
        tPtr.initialize(repeating: defaultTimestep, count: intW * intH)
        self.cachedTimesteps = [(defaultTimestep, _tBuf)]

        if useInternalScale {
            guard let b0 = device.makeBuffer(length: intRGBBytes, options: .storageModeShared),
                  let b1 = device.makeBuffer(length: intRGBBytes, options: .storageModeShared) else {
                throw IFNetError.textureAllocationFailed
            }
            self.img0IntBuf = b0
            self.img1IntBuf = b1
        } else {
            self.img0IntBuf = _img0FullBuf
            self.img1IntBuf = _img1FullBuf
        }

        // ------------------------------------------------------------------ //
        // Private allocations (heap-backed or device-direct on fallback).     //
        // ------------------------------------------------------------------ //
        guard let _srcTex0Int  = makePrivateTex(srcTex0IntDesc),
              let _srcTex1Int  = makePrivateTex(srcTex1IntDesc),
              let _srcTex0Full = makePrivateTex(srcTex0FullDesc),
              let _srcTex1Full = makePrivateTex(srcTex1FullDesc) else {
            throw IFNetError.textureAllocationFailed
        }
        self.srcTex0Int  = _srcTex0Int
        self.srcTex1Int  = _srcTex1Int
        self.srcTex0Full = _srcTex0Full
        self.srcTex1Full = _srcTex1Full

        var slots: [StageSlot] = []
        slots.reserveCapacity(slotCount)
        for _ in 0..<slotCount {
            guard let flowRawBuf      = makePrivateBuf(intFlowBytes),
                  let maskRawBuf      = makePrivateBuf(intMaskBytes),
                  let flowAccBufA     = makePrivateBuf(intFlowBytes),
                  let maskAccBufA     = makePrivateBuf(intMaskBytes),
                  let flowAccBufB     = makePrivateBuf(intFlowBytes),
                  let maskAccBufB     = makePrivateBuf(intMaskBytes),
                  let stageWarped0Buf = makePrivateBuf(intRGBBytes),
                  let stageWarped1Buf = makePrivateBuf(intRGBBytes),
                  let stageFeatBufA   = makePrivateBuf(intFeatBytes),
                  let stageFeatBufB   = makePrivateBuf(intFeatBytes),
                  let stageWf0Buf     = makePrivateBuf(intFeat4Bytes),
                  let stageWf1Buf     = makePrivateBuf(intFeat4Bytes) else {
                throw IFNetError.textureAllocationFailed
            }
            slots.append(StageSlot(
                flowRawBuf: flowRawBuf,
                maskRawBuf: maskRawBuf,
                flowAccBufA: flowAccBufA,
                maskAccBufA: maskAccBufA,
                flowAccBufB: flowAccBufB,
                maskAccBufB: maskAccBufB,
                stageWarped0Buf: stageWarped0Buf,
                stageWarped1Buf: stageWarped1Buf,
                stageFeatBufA: stageFeatBufA,
                stageFeatBufB: stageFeatBufB,
                stageWf0Buf: stageWf0Buf,
                stageWf1Buf: stageWf1Buf
            ))
        }
        self.stageSlots = slots

        // v4.26 encoder feature buffers — sized at internal resolution.
        guard let _f0Buf = makePrivateBuf(intFeat4Bytes),
              let _f1Buf = makePrivateBuf(intFeat4Bytes)
        else { throw IFNetError.textureAllocationFailed }
        self.f0Buf = _f0Buf
        self.f1Buf = _f1Buf

        // RGBA16Float texture views over the 4-ch feature buffers.
        guard let _f0Tex = makePrivateTex(feat4Desc),
              let _f1Tex = makePrivateTex(feat4Desc)
        else { throw IFNetError.textureAllocationFailed }
        self.f0Tex = _f0Tex
        self.f1Tex = _f1Tex

        // Final warp + blend fuses directly into the output texture without full-res scratch buffers.

        // Commit the heap only if every sub-allocation succeeded.
        // (If any guard above threw, heap is deallocated by ARC.)
        self.heap = attemptedHeap
    }
}
