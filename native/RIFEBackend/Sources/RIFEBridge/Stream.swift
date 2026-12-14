import Foundation
import CoreVideo
import CoreMedia
import RifeMetal
import EnhancerCore

private final class StreamSession {
 let processor:FrameProcessor
 var pending:[VideoFrame]=[]
 var lastError:Int32=0
 init(_ w:Int32,_ h:Int32,_ fps:Int32,_ factor:Int32,_ tier:Int32,_ fallback:Bool,checkCancellation:() throws -> Void = {})throws {
  processor=try FrameProcessor(width:Int(w),height:Int(h),fps:fps,factor:factor,tier:[.fast,.balanced,.hq][Int(tier)],autoFallback:fallback,nativeNV12Output:true,checkCancellation:checkCancellation)
 }
}
private func session(_ p:UnsafeMutableRawPointer)->StreamSession {Unmanaged<StreamSession>.fromOpaque(p).takeUnretainedValue()}
@c(iive_stream_create) public func streamCreate(_ w:Int32,_ h:Int32,_ fps:Int32,_ tier:Int32,_ fallback:Int32)->UnsafeMutableRawPointer? {
 streamCreateWithError(w,h,fps,tier,fallback,nil)
}
@c(iive_stream_create_with_error) public func streamCreateWithError(_ w:Int32,_ h:Int32,_ fps:Int32,_ tier:Int32,_ fallback:Int32,_ error:UnsafeMutablePointer<Int32>?)->UnsafeMutableRawPointer? {
 streamCreateCancellableEx(w,h,fps,0,tier,fallback,nil,nil,error)
}
@c(iive_stream_create_cancellable) public func streamCreateCancellable(_ w:Int32,_ h:Int32,_ fps:Int32,_ tier:Int32,_ fallback:Int32,_ canceled:(@convention(c) (UnsafeMutableRawPointer?)->Int32)?,_ context:UnsafeMutableRawPointer?,_ error:UnsafeMutablePointer<Int32>?)->UnsafeMutableRawPointer? {
 streamCreateCancellableEx(w,h,fps,0,tier,fallback,canceled,context,error)
}
@c(iive_stream_create_cancellable_ex) public func streamCreateCancellableEx(_ w:Int32,_ h:Int32,_ fps:Int32,_ factor:Int32,_ tier:Int32,_ fallback:Int32,_ canceled:(@convention(c) (UnsafeMutableRawPointer?)->Int32)?,_ context:UnsafeMutableRawPointer?,_ error:UnsafeMutablePointer<Int32>?)->UnsafeMutableRawPointer? {
 error?.pointee=0
 guard (0...2).contains(tier) else{error?.pointee=100;return nil}
 do{return Unmanaged.passRetained(try StreamSession(w,h,fps,factor,tier,fallback != 0) {
  if let canceled, canceled(context) != 0 {throw CancellationError()}
 }).toOpaque()}
 catch let failure {error?.pointee=StreamFailure.code(for:failure);return nil}
}
@c(iive_stream_last_error) public func streamLastError(_ p:UnsafeMutableRawPointer?)->Int32 {
 guard let p else{return 100};return session(p).lastError
}
@c(iive_stream_destroy) public func streamDestroy(_ p:UnsafeMutableRawPointer?) {if let p{Unmanaged<StreamSession>.fromOpaque(p).release()}}
// mpv seeks reuse the same dimension-bound stream; destruction/resize releases it.
@c(iive_stream_reset) public func streamReset(_ p:UnsafeMutableRawPointer?) {if let p{let s=session(p);s.pending=[];s.lastError=0;s.processor.reset(keepingInputStaging:true)}}
@c(iive_stream_set_tier) public func streamSetTier(_ p:UnsafeMutableRawPointer?,_ tier:Int32)->Int32 {
 guard let p else{return -1}
 let s=session(p);s.lastError=0
 guard (0...2).contains(tier) else{s.lastError=100;return -1}
 guard s.pending.isEmpty else{s.lastError=101;return -1}
 return autoreleasepool {
  do {try s.processor.setQualityTier([.fast,.balanced,.hq][Int(tier)]);return 0}
  catch {s.lastError=StreamFailure.code(for:error);return -1}
 }
}
@c(iive_stream_set_drba) public func streamSetDRBA(_ p:UnsafeMutableRawPointer?,_ strength:Float) {
 guard let p else{return}
 session(p).processor.drbaStrength = min(1.0, max(0.0, strength.isFinite ? strength : 0.0))
}
@c(iive_stream_push) public func streamPush(_ p:UnsafeMutableRawPointer?,_ pixels:UnsafeRawPointer?,_ pts:Double)->Int32 {
 return streamPushPreroll(p,pixels,pts,0)
}
@c(iive_stream_push_preroll) public func streamPushPreroll(_ p:UnsafeMutableRawPointer?,_ pixels:UnsafeRawPointer?,_ pts:Double,_ preroll:Int32)->Int32 {
 return streamPushPrerollSig(p,pixels,pts,preroll,nil,0)
}
@c(iive_stream_push_preroll_sig) public func streamPushPrerollSig(_ p:UnsafeMutableRawPointer?,_ pixels:UnsafeRawPointer?,_ pts:Double,_ preroll:Int32,_ sig:UnsafePointer<UInt8>?,_ sigLen:Int32)->Int32 {
 return streamPushPrerollSigSplit(p,pixels,pts,preroll,sig,sigLen,0.0)
}
@c(iive_stream_push_preroll_sig_split) public func streamPushPrerollSigSplit(_ p:UnsafeMutableRawPointer?,_ pixels:UnsafeRawPointer?,_ pts:Double,_ preroll:Int32,_ sig:UnsafePointer<UInt8>?,_ sigLen:Int32,_ split:Float)->Int32 {
 return streamPushTemporal(p,pixels,pts,preroll,sig,sigLen,split,0)
}
@c(iive_stream_push_temporal) public func streamPushTemporal(_ p:UnsafeMutableRawPointer?,_ pixels:UnsafeRawPointer?,_ pts:Double,_ preroll:Int32,_ sig:UnsafePointer<UInt8>?,_ sigLen:Int32,_ split:Float,_ decision:Int32)->Int32 {
 guard let p else{return -1}
 let s=session(p);s.lastError=0
 guard let pixels,pts.isFinite else{s.lastError=100;return -1}
 guard s.pending.isEmpty else{s.lastError=101;return -1}
 let buffer=Unmanaged<CVPixelBuffer>.fromOpaque(pixels).takeUnretainedValue()
 let preSig:[UInt8]? = (decision == 0 && sig != nil && sigLen >= 384) ? Array(UnsafeBufferPointer(start:sig,count:384)) : nil
 return autoreleasepool {
  do{s.pending=try s.processor.push(buffer,pts:CMTime(seconds:pts,preferredTimescale:1_000_000_000),preroll:preroll != 0,precomputedSignature:preSig,splitRatio:split,externalDecision:decision);return Int32(s.pending.count)}catch{s.lastError=StreamFailure.code(for:error);return -1}
 }
}
@c(iive_stream_request_tier) public func streamRequestTier(_ p:UnsafeMutableRawPointer?,_ tier:Int32)->Int32 {
 guard let p else{return -1}
 let s=session(p);s.lastError=0
 guard (0...2).contains(tier) else{s.lastError=100;return -1}
 guard s.pending.isEmpty else{s.lastError=101;return -1}
 return autoreleasepool {
  do {return try s.processor.requestQualityTier([.fast,.balanced,.hq][Int(tier)]) ? 0 : 1}
  catch {s.lastError=StreamFailure.code(for:error);return -1}
 }
}
@c(iive_stream_finish) public func streamFinish(_ p:UnsafeMutableRawPointer?,_ end:Double)->Int32 {
 guard let p else{return -1};let s=session(p);s.lastError=0
 guard end.isFinite else{s.lastError=100;return -1}
 guard s.pending.isEmpty else{s.lastError=101;return -1}
 do{s.pending=try s.processor.finish(end:CMTime(seconds:end,preferredTimescale:1_000_000_000));return Int32(s.pending.count)}catch{s.lastError=StreamFailure.code(for:error);return -1}
}
@c(iive_stream_pop) public func streamPop(_ p:UnsafeMutableRawPointer?,_ pts:UnsafeMutablePointer<Double>?,_ synthesized:UnsafeMutablePointer<Int32>?)->UnsafeMutableRawPointer? {
 guard let p,let pts,let synthesized else{return nil};let s=session(p)
 guard !s.pending.isEmpty else{return nil}
 let frame=s.pending.removeFirst();pts.pointee=CMTimeGetSeconds(frame.pts);synthesized.pointee=frame.synthesized ? 1 : 0
 return Unmanaged.passRetained(frame.pixels).toOpaque()
}
@c(iive_stream_fallback) public func streamFallback(_ p:UnsafeMutableRawPointer?)->Int32 {guard let p else{return 1};return session(p).processor.fallback ? 1 : 0}

// Snapshot only; never waits for the GPU. Same serial-caller contract as process/push.
@c(iive_stream_compilation_cache_hit) public func streamCompilationCacheHit(_ handle:UnsafeMutableRawPointer?)->Int32 {
 guard let handle else{return -1}
 return session(handle).processor.initialCompilationCacheHit ? 1 : 0
}

@c(iive_stream_preparation_timing) public func streamPreparationTiming(_ handle:UnsafeMutableRawPointer?,_ values:UnsafeMutablePointer<Double>?,_ capacity:Int32)->Int32 {
 guard let values,capacity>=5 else{return 0}
 for i in 0..<5 {values[i] = -1}
 guard let handle else{return 0}
 let timing=session(handle).processor.initialPreparationMilliseconds
 for i in 0..<5 {values[i]=timing[i]}
 return 1
}

@c(iive_stream_timing) public func iive_stream_timing(_ handle:UnsafeMutableRawPointer?,_ gpuSpan:UnsafeMutablePointer<Double>?,_ cpuWait:UnsafeMutablePointer<Double>?)->Int32 {
    guard let gpuSpan,let cpuWait else {return 0}
    gpuSpan.pointee = -1;cpuWait.pointee = -1
    guard let handle,let timing=session(handle).processor.lastTiming else {return 0}
    gpuSpan.pointee=timing.gpuSpanMS;cpuWait.pointee=timing.cpuWaitMS
    return 1
}

private let rifePrewarmQueue = DispatchQueue(label: "com.lumaplayer.rife.prewarm", qos: .background)
private let rifePrewarmLock = NSLock()
nonisolated(unsafe) private var rifePrewarmInFlight = Set<String>()

/// Background MPSGraph prewarm for cross-resolution playlist transitions.
/// Populates IdleCompilationCache + IFNetDiskCache (.mpsgraphpackage) without blocking playback.
@c(iive_rife_prewarm) public func iive_rife_prewarm(_ width: Int32, _ height: Int32, _ tier: Int32) {
    guard width >= 64, height >= 64, width <= 3840, height <= 2160,
          (width & 1) == 0, (height & 1) == 0, (0...2).contains(tier) else { return }
    let key = "\(width)x\(height)|\(tier)"
    rifePrewarmLock.lock()
    let inserted = rifePrewarmInFlight.insert(key).inserted
    rifePrewarmLock.unlock()
    guard inserted else { return }
    let qualityTier: RifeQualityTier = [.fast, .balanced, .hq][Int(tier)]
    let w = Int(width), h = Int(height)
    rifePrewarmQueue.async {
        defer {
            rifePrewarmLock.lock()
            rifePrewarmInFlight.remove(key)
            rifePrewarmLock.unlock()
        }
        autoreleasepool {
            if let interpolator = try? RifeInterpolator(configuration: .bundled(qualityTier: qualityTier)) {
                _ = try? interpolator.makeStream(width: w, height: h)
            }
        }
    }
}
