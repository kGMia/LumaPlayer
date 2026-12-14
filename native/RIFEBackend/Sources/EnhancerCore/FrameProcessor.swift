import Foundation
import CoreVideo
import CoreMedia
import RifeMetal

public struct VideoFrame { public let pixels:CVPixelBuffer; public let pts:CMTime; public let synthesized:Bool }
public final class FrameProcessor {
 private let modelURL:URL
 private var interpolator:RifeInterpolator
 private let width:Int, height:Int
 private var stream:RifeStream
 private var qualityTier:RifeQualityTier
 private var preparation:TierPreparation?
 public var isPreparingTier:Bool { preparation != nil }
 private var timeline:Timeline
 private var previous:(CVPixelBuffer,CMTime)?
 private var previousSignature:[UInt8]?
 private var needsPrerollRebase=false
 public private(set) var inferenceMilliseconds:[Double]=[]
 public private(set) var lastTiming:(gpuSpanMS:Double,cpuWaitMS:Double)?
 public private(set) var inferenceCount=0
 public private(set) var inferenceTotalMilliseconds=0.0
 public private(set) var sceneCuts=0
 public private(set) var duplicates=0
 public private(set) var fallback=false
 public var drbaStrength:Float=0.0
 private var bad=0
 private var pushes=0
 private let nativeNV12Output:Bool
 private let autoFallback:Bool
 private let sceneThreshold:Double
 private let fixedFactor:Int32 // 0 = fixed target FPS via Timeline; 1 = keyframe-anchored adaptive cadence; 2 or 4 = exact integer passthrough + equal-phase synthesis
 private let targetFPS:Double
 public let initialPreparationMilliseconds:[Double]
 public let initialCompilationCacheHit:Bool
 public init(width:Int,height:Int,fps:Int32,factor:Int32=0,tier:RifeQualityTier,autoFallback:Bool=true,sceneThreshold:Double=0.30,nativeNV12Output:Bool=false,modelURL:URL=RifeConfiguration.bundledModelURL,checkCancellation:() throws -> Void = {}) throws {
  try checkCancellation()
  guard width>0,height>0,width<=4096,height<=4096 else {throw BackendError.invalid("Unsupported dimensions")}
  self.modelURL=modelURL
  self.width=width;self.height=height;self.autoFallback=autoFallback;self.sceneThreshold=sceneThreshold;self.nativeNV12Output=nativeNV12Output;self.qualityTier=tier
  self.fixedFactor=(factor==1 || factor==2 || factor==4) ? factor : 0
  self.targetFPS=Double(max(16,fps))
  timeline=try Timeline(fps:fps)
  interpolator=try RifeInterpolator(configuration:RifeConfiguration(modelURL:modelURL,qualityTier:tier))
  try checkCancellation()
  stream=try interpolator.makeStream(width:width,height:height,checkCancellation:checkCancellation)
  initialPreparationMilliseconds=interpolator.preparationMilliseconds
  initialCompilationCacheHit=interpolator.compilationCacheHit
 }
 deinit { preparation?.cancel() }
 public func reset(keepingInputStaging:Bool=false){lastTiming=nil;preparation?.cancel();preparation=nil;stream.reset(releasingUnusedResources:true,keepingInputStaging:keepingInputStaging);timeline.reset();previous=nil;previousSignature=nil;needsPrerollRebase=false;bad=0;pushes=0;fallback=false}
 /// Serial caller only. Prepare and seed before replacing the old stream;
 /// retain the output clock and pending source frame across a quality change.
 public func setQualityTier(_ tier:RifeQualityTier) throws {
  preparation?.cancel();preparation=nil
  let nextInterpolator=try RifeInterpolator(configuration:RifeConfiguration(modelURL:modelURL,qualityTier:tier))
  let nextStream=try nextInterpolator.makeStream(width:width,height:height)
  if let (pixels,_)=previous { _=try nextStream.push(pixels,timesteps:[]) }
  stream=nextStream;interpolator=nextInterpolator;qualityTier=tier
  bad=0;pushes=0;fallback=false
 }
 /// Serial playback caller. Poll once per source frame until true. While false,
 /// push() returns source holds on the existing output clock, never AI claims.
 public func requestQualityTier(_ tier:RifeQualityTier) throws -> Bool {
  if tier==qualityTier {
   // A request back to the old tier must rebase its dormant encoder first.
   if preparation != nil,let (pixels,_)=previous { _=try stream.push(pixels,timesteps:[]) }
   preparation?.cancel();preparation=nil;return true
  }
  if let preparation,preparation.tier != tier { preparation.cancel();self.preparation=nil }
  if preparation == nil {
   guard let (pixels,_)=previous else {try setQualityTier(tier);return true}
   preparation=TierPreparation(tier:tier,modelURL:modelURL,source:pixels,outputNV12:nativeNV12Output && CVPixelBufferGetPixelFormatType(pixels)==kCVPixelFormatType_420YpCbCr8BiPlanarVideoRange)
   return false
  }
  guard let preparation else {return false}
  if let result=preparation.takeResult() {
   defer {self.preparation=nil}
   let (model,nextStream)=try result.get()
   if let (pixels,_)=previous { _=try nextStream.push(pixels,timesteps:[]) }
   stream=nextStream;interpolator=model;qualityTier=tier
   bad=0;pushes=0;fallback=false
   return true
  }
  if ProcessInfo.processInfo.systemUptime-preparation.started>30 {
   preparation.cancel();self.preparation=nil
   throw BackendError.invalid("RIFE tier preparation timed out")
  }
  return false
 }
 public func push(_ pixels:CVPixelBuffer,pts:CMTime,preroll:Bool=false,precomputedSignature:[UInt8]?=nil,splitRatio:Float=0.0,externalDecision:Int32=0) throws -> [VideoFrame] {
  lastTiming=nil
  guard pts.isNumeric,CVPixelBufferGetWidth(pixels)==width,CVPixelBufferGetHeight(pixels)==height,[kCVPixelFormatType_32BGRA,kCVPixelFormatType_420YpCbCr8BiPlanarVideoRange,kCVPixelFormatType_420YpCbCr10BiPlanarVideoRange].contains(CVPixelBufferGetPixelFormatType(pixels)) else {throw BackendError.invalid("Expected fixed-size BGRA8, NV12, or P010 and numeric PTS")}
  let useExternal=(externalDecision==1 || externalDecision==2)
  let validPreSig=(!useExternal && precomputedSignature?.count == 384) ? precomputedSignature : nil
  guard let (prev,prevPTS)=previous else {
   if preroll { needsPrerollRebase=true }
   else { _=try stream.push(pixels,timesteps:[]);previousSignature=useExternal ? nil : (validPreSig ?? Self.signature(pixels)) }
   previous=(pixels,pts);return []
  }
  guard CVPixelBufferGetPixelFormatType(prev)==CVPixelBufferGetPixelFormatType(pixels) else {throw BackendError.invalid("Reset stream before changing input format")}
  let span=CMTimeGetSeconds(CMTimeSubtract(pts,prevPTS))
  let schedule:[OutputTime]
  if fixedFactor>=1 {
   guard span.isFinite,span>0,span<=1.5 else {throw BackendError.invalid("PTS gap out of range; reset stream")}
   // fixedFactor == 1 (cadence): keyframe-anchored adaptive multiplier for anime decimation.
   // Keeps idx=0 at exact prevPTS (fraction=0.0, 100% lossless source keyframe passthrough)
   // even on 23.976fps/29.97fps sources, while synthesizing equal-phase in-betweens up to 12x.
   // fixedFactor == 2 or 4: cap local multiplier by both fixedFactor and targetFPS.
   let capMult=max(1,Int((span*targetFPS).rounded()))
   let mult=(fixedFactor==1) ? min(12,capMult) : min(Int(fixedFactor),capMult)
   let step=span/Double(mult)
   schedule=(0..<mult).map { idx in
    let outPTS=CMTimeAdd(prevPTS,CMTime(seconds:step*Double(idx),preferredTimescale:1_000_000_000))
    return OutputTime(pts:outPTS,fraction:Float(idx)/Float(mult))
   }
  } else {
   schedule=try timeline.between(prevPTS,pts)
  }
  // Exact backsteps decode the full GOP. Advance the same output clock, but
  // don't run inference on intervals guaranteed to be discarded by mpv.
  if preroll && !fallback && preparation == nil {
   needsPrerollRebase=true;previous=(pixels,pts);previousSignature=nil
   return schedule.map {VideoFrame(pixels:prev,pts:$0.pts,synthesized:false)}
  }
  if needsPrerollRebase {
   stream.reset();_=try stream.push(prev,timesteps:[])
   previousSignature=useExternal ? nil : Self.signature(prev);needsPrerollRebase=false
  }
  if preparation != nil {
   previous=(pixels,pts);previousSignature=useExternal ? nil : (validPreSig ?? Self.signature(pixels))
   return schedule.map {VideoFrame(pixels:prev,pts:$0.pts,synthesized:false)}
  }
  if fallback {
   previous=(pixels,pts);previousSignature=nil
   return [VideoFrame(pixels:prev,pts:prevPTS,synthesized:false)]
  }
  let signature:[UInt8]?
  let cut:Bool
  let duplicate:Bool
  if useExternal {
   // Single source of truth: upstream C iive_temporal_analyze already classified scene cuts,
   // flashes, duplicates, and anime ghost-holds on the GPU signature; skip redundant Swift analysis.
   signature=nil
   let spanGuard=span>0.35 || (fixedFactor==0 && schedule.count>16)
   cut=(externalDecision==2) || spanGuard
   duplicate=false
  } else {
   signature=validPreSig ?? Self.signature(pixels)
   let analysis=Self.analyzeInterior(previousSignature,signature)
   // Match Apple FI's 6x4 interior block-grid analysis: ignore outer watermark/ticker margins,
   // scale cut threshold in dark/night scenes (avgLuma < 55) so low-key cuts aren't missed,
   // and allow VFR/mpdecimate 4x intervals up to 0.35s without false scene-cut holds.
   let lumaScale=min(1.0, max(0.38, analysis.avgLuma / 55.0))
   cut=(analysis.mean>42.0*lumaScale && analysis.normMean>28.0*lumaScale) || span>0.35 || (fixedFactor==0 && schedule.count>16)
   if validPreSig != nil {
    duplicate=(analysis.trimmedMean<0.15) && (analysis.maxBlockMad<0.60) && (analysis.movingBlocks==0)
   } else {
    let strictDup=(analysis.trimmedMean<0.45) && (analysis.maxBlockMad<2.2) && (analysis.strongBlocks==0) && (analysis.subtlePanBlocks<5)
    let grainyStatic=(analysis.trimmedMean<0.95) && (analysis.maxBlockShift<0.75) && (analysis.movingBlocks<=1) && (analysis.strongBlocks==0) && (analysis.subtlePanBlocks<4)
    duplicate=strictDup || grainyStatic
   }
  }
  if cut {sceneCuts+=1};if duplicate {duplicates+=1}
  let times=schedule.filter{$0.fraction>0.000001}.map(\.fraction)
  let start=ProcessInfo.processInfo.systemUptime
  var outputs:[CVPixelBuffer]=[]
  let pxFmt=CVPixelBufferGetPixelFormatType(pixels)
  let useYUVOut=nativeNV12Output && (pxFmt==kCVPixelFormatType_420YpCbCr8BiPlanarVideoRange || pxFmt==kCVPixelFormatType_420YpCbCr10BiPlanarVideoRange)
  if cut || duplicate {
   stream.reset();_=try stream.push(pixels,timesteps:[])
  } else { outputs=try stream.push(pixels,timesteps:times,outputNV12:useYUVOut,splitRatio:splitRatio,drbaStrength:drbaStrength) }
  let ms=(ProcessInfo.processInfo.systemUptime-start)*1000
  if !times.isEmpty && !cut && !duplicate {
   lastTiming=stream.lastTiming
   inferenceCount+=1;inferenceTotalMilliseconds+=ms
   if inferenceMilliseconds.count==4096 {inferenceMilliseconds.removeFirst()}
   inferenceMilliseconds.append(ms)
  }
  pushes+=1
  let budget=CMTimeGetSeconds(CMTimeSubtract(pts,prevPTS))*1000
  if autoFallback && pushes>3 {bad=ms>budget*1.1 ? bad+1 : max(0,bad-1);if bad>=3 {fallback=true}}
  var i=0
  let result=schedule.map { t -> VideoFrame in
   if t.fraction<=0.000001 || cut || duplicate {return VideoFrame(pixels:prev,pts:t.pts,synthesized:false)}
   let out=outputs[i];i+=1
   // NV12Output.allocate already propagates source primaries/transfer/HDR metadata and stamps
   // RIFE's Center chroma location; avoid overwriting Center back to Left on YUV outputs.
   if !useYUVOut { CVBufferPropagateAttachments(prev,out) }
   return VideoFrame(pixels:out,pts:t.pts,synthesized:true)
  }
  previous=(pixels,pts);previousSignature=signature
  return result
 }
 /// Tail policy: hold final frame to declared end time; never infer beyond EOF.
 public func finish(end:CMTime) throws -> [VideoFrame] {
  lastTiming=nil
  guard let (prev,pts)=previous else{return []}
  defer {preparation?.cancel();preparation=nil;previous=nil;previousSignature=nil;needsPrerollRebase=false;stream.reset(releasingUnusedResources:true)}
  guard CMTimeCompare(end,pts)>0 else{return []}
  if fallback || fixedFactor>=1 {return [VideoFrame(pixels:prev,pts:pts,synthesized:false)]}
  return try timeline.between(pts,end).map{VideoFrame(pixels:prev,pts:$0.pts,synthesized:false)}
 }
 // Cache one 6x4 interior block-grid luma signature (24 blocks x 16 samples = 384 bytes)
 // per source frame, excluding outer ~12.5% horizontal / ~14% vertical watermark margins.
 static func signature(_ pixels:CVPixelBuffer)->[UInt8]? {
  guard CVPixelBufferLockBaseAddress(pixels,.readOnly)==kCVReturnSuccess else{return nil}
  defer{CVPixelBufferUnlockBaseAddress(pixels,.readOnly)}
  let planar=CVPixelBufferIsPlanar(pixels)
  let isP010=CVPixelBufferGetPixelFormatType(pixels)==kCVPixelFormatType_420YpCbCr10BiPlanarVideoRange
  guard let rawBase=(planar ? CVPixelBufferGetBaseAddressOfPlane(pixels,0) : CVPixelBufferGetBaseAddress(pixels)) else{return nil}
  let base=rawBase.assumingMemoryBound(to:UInt8.self)
  let w=CVPixelBufferGetWidth(pixels),h=CVPixelBufferGetHeight(pixels)
  let strideY=planar ? CVPixelBufferGetBytesPerRowOfPlane(pixels,0) : CVPixelBufferGetBytesPerRow(pixels)
  var x0=w/8, x1=w-x0
  var y0=h/7, y1=h-y0
  if x1-x0<24 || y1-y0<16 { x0=0; x1=w; y0=0; y1=h }
  let cols=6, rows=4
  let cellW=max(4,(x1-x0)/cols), cellH=max(4,(y1-y0)/rows)
  return Array(unsafeUninitializedCapacity:cols*rows*16) { result,count in
   var index=0
   for gy in 0..<rows {
    let by0=y0+gy*cellH
    for gx in 0..<cols {
     let bx0=x0+gx*cellW
     for sy in 0..<4 {
      let y=min(h-1, by0+(sy*cellH)/4)
      let row=base+y*strideY
      for sx in 0..<4 {
       let x=min(w-1, bx0+(sx*cellW)/4)
       if isP010 {
        let v=row.withMemoryRebound(to:UInt16.self,capacity:w) { $0[x] }
        result[index]=UInt8(truncatingIfNeeded:v>>8)
       } else if planar {
        result[index]=row[x]
       } else {
        let o=x*4
        let yVal=(77*Int(row[o+2])+150*Int(row[o+1])+29*Int(row[o]))>>8
        result[index]=UInt8(clamping:yVal)
       }
       index+=1
      }
     }
    }
   }
   count=index
  }
 }
 static func analyzeInterior(_ a:[UInt8]?,_ b:[UInt8]?)->(mean:Double, normMean:Double, trimmedMean:Double, maxBlockMad:Double, maxBlockShift:Double, movingBlocks:Int, strongBlocks:Int, subtlePanBlocks:Int, avgLuma:Double) {
  guard let a,let b,a.count==384,b.count==384 else{return (255.0, 255.0, 255.0, 255.0, 255.0, 24, 24, 24, 128.0)}
  var sumDiff=0, sumLuma=0
  for i in 0..<384 { let av=Int(a[i]), bv=Int(b[i]); sumDiff+=av-bv; sumLuma+=av+bv }
  let delta=Double(sumDiff)/384.0
  let avgLuma=Double(sumLuma)/768.0
  var totalMad=0.0, totalNorm=0.0, max1=0.0, max2=0.0, maxShift=0.0
  var movingBlocks=0, strongBlocks=0, subtlePanBlocks=0
  for blk in 0..<24 {
   let base=blk*16
   var sumAbs=0, sumSigned=0, sigPx=0
   var nsum=0.0
   for i in 0..<16 {
    let d=Int(a[base+i])-Int(b[base+i])
    let ad=abs(d)
    sumAbs+=ad
    sumSigned+=d
    if ad>=4 { sigPx+=1 }
    nsum+=abs(Double(d)-delta)
   }
   let mad=Double(sumAbs)/16.0
   let bshift=abs(Double(sumSigned))/16.0
   totalMad+=mad
   totalNorm+=nsum/16.0
   if mad>=max1 { max2=max1; max1=mad } else if mad>max2 { max2=mad }
   if bshift>maxShift { maxShift=bshift }
   if mad>=1.5 || bshift>=0.85 || sigPx>=3 { movingBlocks+=1 }
   if mad>=3.2 || sigPx>=5 { strongBlocks+=1 }
   if bshift>=0.45 { subtlePanBlocks+=1 }
  }
  return (totalMad/24.0, totalNorm/24.0, (totalMad-max1-max2)/22.0, max1, maxShift, movingBlocks, strongBlocks, subtlePanBlocks, avgLuma)
 }
}
