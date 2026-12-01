import Foundation
@preconcurrency import AVFoundation
import CoreVideo
import CryptoKit
import PiperSR
import FSRCNNXMetal
import Metal

@main struct PiperStream {
    static func main() async {
        do { try await run() }
        catch { FileHandle.standardError.write(Data("\(error)\n".utf8));exit(1) }
    }
    static func waitReady(_ input:AVAssetWriterInput,_ writer:AVAssetWriter)throws {
        let start=ProcessInfo.processInfo.systemUptime
        while !input.isReadyForMoreMediaData {
            guard writer.status == .writing,ProcessInfo.processInfo.systemUptime-start<10 else { throw writer.error ?? PiperError("Encoder wait timed out") }
            Thread.sleep(forTimeInterval:0.002)
        }
    }
    static func run() async throws {
        let args=Array(CommandLine.arguments.dropFirst())
        guard args.count==4 || (args.count==5 && ["--fsrcnnx","--cpu-output"].contains(args[4])) else { throw PiperError("Usage: luma-piper-stream MODEL.mlpackage INPUT.mp4 NEW_OUTPUT.mov NEW_REPORT.json [--fsrcnnx|--cpu-output] (48 frames maximum, SDR BT709, no audio)") }
        let compareFSR=args.last == "--fsrcnnx"
        let cpuOutput=args.last == "--cpu-output"
        let urls=Array(args.prefix(4)).map{URL(fileURLWithPath:$0)}
        guard urls[2].standardizedFileURL != urls[1].standardizedFileURL,
              urls[2].standardizedFileURL != urls[3].standardizedFileURL,
              !FileManager.default.fileExists(atPath:urls[2].path),
              !FileManager.default.fileExists(atPath:urls[3].path) else { throw PiperError("Output paths must be new and distinct") }
        let asset=AVURLAsset(url:urls[1])
        guard let track=try await asset.loadTracks(withMediaType:.video).first,
              try await track.load(.preferredTransform) == .identity,
              let format=try await track.load(.formatDescriptions).first else { throw PiperError("Need unrotated video") }
        let tags=(CMFormatDescriptionGetExtensions(format) as NSDictionary?) ?? [:]
        guard tags[kCMFormatDescriptionExtension_ColorPrimaries] as? String == kCVImageBufferColorPrimaries_ITU_R_709_2 as String,
              tags[kCMFormatDescriptionExtension_TransferFunction] as? String == kCVImageBufferTransferFunction_ITU_R_709_2 as String,
              tags[kCMFormatDescriptionExtension_YCbCrMatrix] as? String == kCVImageBufferYCbCrMatrix_ITU_R_709_2 as String else { throw PiperError("Requires explicitly tagged BT709 SDR; HDR/unknown color rejected") }
        let size=CMVideoFormatDescriptionGetDimensions(format),w=Int(size.width),h=Int(size.height)
        let fps=try await track.load(.nominalFrameRate)
        guard fps.isFinite,fps>0 else { throw PiperError("Unknown source FPS") }
        let setup=ProcessInfo.processInfo.systemUptime
        guard let device=MTLCreateSystemDefaultDevice() else { throw PiperError("GPU unavailable") }
        let model=compareFSR ? nil : try PiperModel(url:urls[0],width:w,height:h,cpuOutput:cpuOutput)
        let fsr=compareFSR ? try FSRCNNXModel(device:device,width:w,height:h,tier:.fast8) : nil
        let setupMS=(ProcessInfo.processInfo.systemUptime-setup)*1000
        let reader=try AVAssetReader(asset:asset)
        let video=AVAssetReaderTrackOutput(track:track,outputSettings:[kCVPixelBufferPixelFormatTypeKey as String:(compareFSR ? kCVPixelFormatType_420YpCbCr8BiPlanarVideoRange:kCVPixelFormatType_32BGRA),kCVPixelBufferIOSurfacePropertiesKey as String:[:],kCVPixelBufferMetalCompatibilityKey as String:true])
        video.alwaysCopiesSampleData=false
        guard reader.canAdd(video) else { throw PiperError("Decoder unavailable") };reader.add(video)
        let writer=try AVAssetWriter(outputURL:urls[2],fileType:.mov)
        let sink=AVAssetWriterInput(mediaType:.video,outputSettings:[AVVideoCodecKey:AVVideoCodecType.h264,AVVideoWidthKey:w*2,AVVideoHeightKey:h*2,AVVideoColorPropertiesKey:[AVVideoColorPrimariesKey:AVVideoColorPrimaries_ITU_R_709_2,AVVideoTransferFunctionKey:AVVideoTransferFunction_ITU_R_709_2,AVVideoYCbCrMatrixKey:AVVideoYCbCrMatrix_ITU_R_709_2],AVVideoCompressionPropertiesKey:[AVVideoAverageBitRateKey:16_000_000,AVVideoAllowFrameReorderingKey:false]])
        sink.expectsMediaDataInRealTime=true;sink.mediaTimeScale=60000
        let adapter=AVAssetWriterInputPixelBufferAdaptor(assetWriterInput:sink,sourcePixelBufferAttributes:nil)
        guard writer.canAdd(sink) else { throw PiperError("Encoder unavailable") };writer.add(sink)
        var succeeded=false
        defer {
            reader.cancelReading()
            if !succeeded { writer.cancelWriting();try? FileManager.default.removeItem(at:urls[2]) }
        }
        guard writer.startWriting(),reader.startReading() else { throw writer.error ?? reader.error ?? PiperError("Start failed") }
        let begin=ProcessInfo.processInfo.systemUptime
        var records:[[String:Double]]=[]
        var fsrCacheRetries=0
        var previous:CMTime?,endTime=CMTime.zero
        for _ in 0..<48 {
            let decodeStart=ProcessInfo.processInfo.systemUptime
            guard let sample=video.copyNextSampleBuffer() else { break }
            let decodeMS=(ProcessInfo.processInfo.systemUptime-decodeStart)*1000
            try autoreleasepool {
                let pts=CMSampleBufferGetPresentationTimeStamp(sample)
                guard pts.isNumeric,previous.map({CMTimeCompare(pts,$0)>0}) ?? true,
                      let pixels=CMSampleBufferGetImageBuffer(sample) else { throw PiperError("Invalid frame or non-monotonic PTS") }
                if previous == nil { writer.startSession(atSourceTime:pts) }
                let waitStart=ProcessInfo.processInfo.systemUptime
                try waitReady(sink,writer)
                let waitMS=(ProcessInfo.processInfo.systemUptime-waitStart)*1000
                let processStart=ProcessInfo.processInfo.systemUptime
                let result:CVPixelBuffer
                if let fsr {
                    var completed:CVPixelBuffer?
                    let deadline=ProcessInfo.processInfo.systemUptime+10
                    while completed == nil {
                        do { completed=try fsr.process(pixels) }
                        catch FSRError.unavailable(let message) where message == "Pixel pool capacity" {
                            guard writer.status == .writing, ProcessInfo.processInfo.systemUptime<deadline else { throw PiperError("Output backpressure timed out") }
                            fsr.releaseUnusedResources();fsrCacheRetries+=1
                            Thread.sleep(forTimeInterval:0.002)
                        }
                    }
                    result=completed!
                }
                else if let model { result=try model.process(pixels) }
                else { throw PiperError("Missing processor") }
                let processMS=(ProcessInfo.processInfo.systemUptime-processStart)*1000
                let appendStart=ProcessInfo.processInfo.systemUptime
                guard adapter.append(result,withPresentationTime:pts) else { throw writer.error ?? PiperError("Append failed") }
                var row=model?.timings ?? ["processing_ms":processMS]
                row["pts"]=CMTimeGetSeconds(pts);row["decode_ms"]=decodeMS;row["encoder_wait_ms"]=waitMS
                row["append_ms"]=(ProcessInfo.processInfo.systemUptime-appendStart)*1000
                records.append(row);previous=pts
                let duration=CMSampleBufferGetDuration(sample)
                endTime=CMTimeAdd(pts,duration.isNumeric && CMTimeGetSeconds(duration)>0 ? duration:CMTime(seconds:1/Double(fps),preferredTimescale:60000))
            }
        }
        guard !records.isEmpty,reader.status != .failed else { throw reader.error ?? PiperError("No decoded frames") }
        sink.markAsFinished();writer.endSession(atSourceTime:endTime)
        await writer.finishWriting()
        guard writer.status == .completed else { throw writer.error ?? PiperError("Finish failed") }
        let elapsed=ProcessInfo.processInfo.systemUptime-begin
        let steady=Array(records.dropFirst(3))
        var stats:[String:[String:Double]]=[:]
        for key in ["processing_ms","pack_color_ms","inference_ms","unpack_color_ms","decode_ms","encoder_wait_ms","append_ms"] {
            let values=steady.compactMap{$0[key]}.sorted()
            if !values.isEmpty { stats[key]=["mean":values.reduce(0,+)/Double(values.count),"p50":values[(values.count-1)/2],"p95":values[min(values.count-1,Int(ceil(Double(values.count)*0.95))-1)]] }
        }
        let report:[String:Any]=["output_conversion":compareFSR ? "native-nv12":cpuOutput ? "cpu-vimage":"metal-upload", "backend":compareFSR ? "fsrcnnx8-nv12-mpsgraph":"pipersr-rgb-coreml-gpu", "scope":"Sequential AVFoundation decode; FSRCNNX uses native NV12, PiperSR uses BGRA/BT709 to sRGB -> CPU RGB tensor packing -> Core ML GPU -> selected output conversion -> BT709 output pool -> H264 MOV. Video only, no display/audio/seek; not player realtime verification.","frames":records.count,"source_fps":fps,"width":w,"height":h,"output_width":w*2,"output_height":h*2,"setup_ms":setupMS,"wall_seconds_including_encoder_drain":elapsed,"throughput_including_warmup_encode_fps":Double(records.count)/elapsed,"warmup_frames_excluded_from_stage_stats":3,"stage_stats":stats,"frames_detail":records,"output_end_pts":CMTimeGetSeconds(endTime),"player_realtime":NSNull(),"audio_included":false,"bounded_output_pool":compareFSR ? 12:6,"fsrcnnx_cache_retries":fsrCacheRetries]
        try JSONSerialization.data(withJSONObject:report,options:[.prettyPrinted,.sortedKeys]).write(to:urls[3],options:.withoutOverwriting)
        succeeded=true
        print(urls[3].path)
    }
}
