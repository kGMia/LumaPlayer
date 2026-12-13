// SPDX-License-Identifier: GPL-3.0-or-later
import CoreVideo
import Metal
private func model(_ handle:UnsafeMutableRawPointer)->FSRCNNXModel {Unmanaged<FSRCNNXModel>.fromOpaque(handle).takeUnretainedValue()}
@c(iive_fsr_create) public func fsrCreate(_ w:Int32,_ h:Int32,_ tier:Int32)->UnsafeMutableRawPointer? {
    guard let device=MTLCreateSystemDefaultDevice(),let tier=FSRCNNXTier(rawValue:Int(tier)) else{return nil}
    return autoreleasepool { do{return Unmanaged.passRetained(try FSRCNNXModel(device:device,width:Int(w),height:Int(h),tier:tier)).toOpaque()}catch{return nil} }
}
@c(iive_fsr_prewarm) public func fsrPrewarm(_ w:Int32,_ h:Int32,_ tier:Int32) {
    guard let tier=FSRCNNXTier(rawValue:Int(tier)) else { return }
    FSRCNNXModel.prewarmAsync(width: Int(w), height: Int(h), tier: tier)
}
@c(iive_fsr_try_acquire) public func fsrTryAcquire(_ w:Int32,_ h:Int32,_ tier:Int32,_ state:UnsafeMutablePointer<Int32>?)->UnsafeMutableRawPointer? {
    guard let tier=FSRCNNXTier(rawValue:Int(tier)) else { state?.pointee = -1; return nil }
    return autoreleasepool {
        let res = FSRCNNXModel.tryAcquire(width: Int(w), height: Int(h), tier: tier)
        state?.pointee = res.state
        guard let model = res.model else { return nil }
        return Unmanaged.passRetained(model).toOpaque()
    }
}
@c(iive_fsr_input) public func fsrInput(_ handle:UnsafeMutableRawPointer?)->UnsafeMutableRawPointer? {
    guard let handle else{return nil}
    do{return Unmanaged.passRetained(try model(handle).makeInput()).toOpaque()}catch{return nil}
}
@c(iive_fsr_input_10bit) public func fsrInput10Bit(_ handle:UnsafeMutableRawPointer?)->UnsafeMutableRawPointer? {
    guard let handle else{return nil}
    do{return Unmanaged.passRetained(try model(handle).makeInput(tenBit: true)).toOpaque()}catch{return nil}
}
@c(iive_fsr_process) public func fsrProcess(_ handle:UnsafeMutableRawPointer?,_ input:UnsafeRawPointer?)->UnsafeMutableRawPointer? {
    fsrProcessChroma(handle,input,0)
}
@c(iive_fsr_process_chroma) public func fsrProcessChroma(_ handle:UnsafeMutableRawPointer?,_ input:UnsafeRawPointer?,_ left:Int32)->UnsafeMutableRawPointer? {
    fsrProcessSplit(handle,input,left,0.0)
}
@c(iive_fsr_process_split) public func fsrProcessSplit(_ handle:UnsafeMutableRawPointer?,_ input:UnsafeRawPointer?,_ left:Int32,_ splitRatio:Float)->UnsafeMutableRawPointer? {
    fsrProcessSplitOrig(handle,input,nil,left,0,splitRatio)
}
@c(iive_fsr_process_split_orig) public func fsrProcessSplitOrig(_ handle:UnsafeMutableRawPointer?,_ input:UnsafeRawPointer?,_ origSource:UnsafeRawPointer?,_ left:Int32,_ origLeft:Int32,_ splitRatio:Float)->UnsafeMutableRawPointer? {
    guard let handle,let input else{return nil}
    return autoreleasepool { do {
        let pixels=Unmanaged<CVPixelBuffer>.fromOpaque(input).takeUnretainedValue()
        let orig=origSource.map{Unmanaged<CVPixelBuffer>.fromOpaque($0).takeUnretainedValue()}
        return Unmanaged.passRetained(try model(handle).process(pixels,chromaLeft:left != 0,splitRatio:splitRatio,originalSource:orig,originalChromaLeft:origLeft != 0)).toOpaque()
    }catch{return nil} }
}
@c(iive_fsr_process_batch) public func fsrProcessBatch(_ handle:UnsafeMutableRawPointer?,_ inputs:UnsafePointer<UnsafeRawPointer?>?,_ count:Int32,_ left:Int32,_ splitRatio:Float,_ outputs:UnsafeMutablePointer<UnsafeMutableRawPointer?>?)->Int32 {
    fsrProcessBatchOrig(handle, inputs, nil, count, left, 0, splitRatio, outputs)
}
@c(iive_fsr_process_batch_orig) public func fsrProcessBatchOrig(_ handle:UnsafeMutableRawPointer?,_ inputs:UnsafePointer<UnsafeRawPointer?>?,_ origSources:UnsafePointer<UnsafeRawPointer?>?,_ count:Int32,_ left:Int32,_ origLeft:Int32,_ splitRatio:Float,_ outputs:UnsafeMutablePointer<UnsafeMutableRawPointer?>?)->Int32 {
    guard let handle,let inputs,let outputs,count > 0 else { return 0 }
    return autoreleasepool { do {
        var batch:[CVPixelBuffer]=[]
        batch.reserveCapacity(Int(count))
        var origs:[CVPixelBuffer?]? = nil
        if let origSources {
            var arr:[CVPixelBuffer?]=[]
            arr.reserveCapacity(Int(count))
            for i in 0..<Int(count) {
                arr.append(origSources[i].map{Unmanaged<CVPixelBuffer>.fromOpaque($0).takeUnretainedValue()})
            }
            origs = arr
        }
        for i in 0..<Int(count) {
            guard let ptr=inputs[i] else { return 0 }
            batch.append(Unmanaged<CVPixelBuffer>.fromOpaque(ptr).takeUnretainedValue())
        }
        let results=try model(handle).processBatch(batch,chromaLeft:left != 0,splitRatio:splitRatio,originalChromaLeft:origLeft != 0,originalSources:origs)
        guard results.count == Int(count) else { return 0 }
        for i in 0..<results.count {
            outputs[i]=Unmanaged.passRetained(results[i]).toOpaque()
        }
        return Int32(results.count)
    } catch { return 0 } }
}
@c(iive_fsr_destroy) public func fsrDestroy(_ handle:UnsafeMutableRawPointer?) {
    if let handle {Unmanaged<FSRCNNXModel>.fromOpaque(handle).release()}
}

@c(iive_fsr_trim) public func fsrTrim(_ handle:UnsafeMutableRawPointer?) {
    if let handle { autoreleasepool { model(handle).releaseUnusedResources() } }
}

// Snapshot only; never waits for the GPU. Same serial-caller contract as process/push.
@c(iive_fsr_timing) public func iive_fsr_timing(_ handle:UnsafeMutableRawPointer?,_ gpuSpan:UnsafeMutablePointer<Double>?,_ cpuWait:UnsafeMutablePointer<Double>?)->Int32 {
    guard let gpuSpan,let cpuWait else {return 0}
    gpuSpan.pointee = -1;cpuWait.pointee = -1
    guard let handle,let timing=model(handle).lastTiming else {return 0}
    gpuSpan.pointee=timing.gpuSpanMS;cpuWait.pointee=timing.cpuWaitMS
    return 1
}
