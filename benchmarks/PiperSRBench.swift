// SPDX-License-Identifier: GPL-3.0-or-later
// Independent model-call benchmark. No dependency on PiperSR's AGPL Python code.
import Foundation
import CoreML
import Metal
import CryptoKit

@main struct PiperSRBench {
    static func main() async throws {
        let a = Array(CommandLine.arguments.dropFirst())
        guard a.count == 6, let w = Int(a[2]), let h = Int(a[3]),
              [(640,360),(1280,720)].contains(where: { $0 == (w,h) }),
              ["cpu-ne","cpu-gpu"].contains(a[1]) else {
            throw NSError(domain: "Usage: MODEL cpu-ne|cpu-gpu WIDTH HEIGHT INPUT_RGB_NCHW_F32 NEW_REPORT.json", code: 1)
        }
        let reportURL = URL(fileURLWithPath:a[5])
        guard !FileManager.default.fileExists(atPath:reportURL.path) else { throw NSError(domain:"Output exists",code:2) }
        let bytes = try Data(contentsOf:URL(fileURLWithPath:a[4]))
        guard bytes.count == 3*w*h*4 else { throw NSError(domain:"Wrong input byte count",code:3) }
        let input = try MLMultiArray(shape:[1,3,NSNumber(value:h),NSNumber(value:w)],dataType:.float32)
        guard input.strides.map(\.intValue) == [3*w*h,w*h,w,1] else { throw NSError(domain:"Noncontiguous allocation",code:4) }
        bytes.withUnsafeBytes { input.dataPointer.copyMemory(from:$0.baseAddress!,byteCount:bytes.count) }
        let config = MLModelConfiguration()
        config.computeUnits = a[1] == "cpu-ne" ? .cpuAndNeuralEngine : .cpuAndGPU
        let compiled = try await MLModel.compileModel(at:URL(fileURLWithPath:a[0]))
        defer { try? FileManager.default.removeItem(at:compiled) }
        let model = try MLModel(contentsOf:compiled,configuration:config)
        guard model.modelDescription.inputDescriptionsByName["input"]?.multiArrayConstraint?.dataType == .float32 else {
            throw NSError(domain:"Unexpected model contract",code:5)
        }
        let plan = try await MLComputePlan.load(contentsOf:compiled,configuration:config)
        var placement:[String:Int]=[:]
        func visit(_ block:MLModelStructure.Program.Block) {
            for op in block.operations {
                if op.operatorName != "const" {
                    var device="unknown"
                    if let usage=plan.deviceUsage(for:op) {
                        switch usage.preferred {
                        case .cpu: device="cpu"
                        case .gpu: device="gpu"
                        case .neuralEngine: device="neural_engine"
                        @unknown default: break
                        }
                    }
                    placement[device,default:0]+=1
                }
                for nested in op.blocks { visit(nested) }
            }
        }
        if case .program(let program)=plan.modelStructure { for f in program.functions.values { visit(f.block) } }
        let provider = try MLDictionaryFeatureProvider(dictionary:["input":MLFeatureValue(multiArray:input)])
        for _ in 0..<3 { try autoreleasepool { _ = try model.prediction(from:provider) } }
        var times:[Double]=[]
        var last:MLMultiArray?
        for _ in 0..<24 {
            try autoreleasepool {
                let start=ProcessInfo.processInfo.systemUptime
                let output=try model.prediction(from:provider)
                times.append((ProcessInfo.processInfo.systemUptime-start)*1000)
                last=output.featureValue(for:"clip_0")?.multiArrayValue
            }
        }
        guard let last, last.shape.map(\.intValue)==[1,3,h*2,w*2] else { throw NSError(domain:"Wrong output shape",code:6) }
        var minimum=Double.infinity,maximum = -Double.infinity
        for i in 0..<last.count {
            let value=last[i].doubleValue
            guard value.isFinite else { throw NSError(domain:"Nonfinite output",code:7) }
            minimum=min(minimum,value);maximum=max(maximum,value)
        }
        guard minimum >= -0.001, maximum <= 1.001 else { throw NSError(domain:"Output outside RGB range",code:8) }
        let sorted=times.sorted()
        let result:[String:Any]=[
            "scope":"Repeated real-image tensor inference, includes Core ML prediction API; excludes decode, RGB/NCHW packing, presentation, audio and output checks. No temporal/ground-truth quality validation.",
            "device":MTLCreateSystemDefaultDevice()?.name ?? "unknown", "compute":a[1],
            "width":w,"height":h,"warmup":3,"iterations":24,"samples_ms":times,
            "mean_ms":times.reduce(0,+)/Double(times.count),"p50_ms":sorted[11],"p95_ms":sorted[22],
            "planned_operations":placement,"output_min":minimum,"output_max":maximum,
            "input_sha256":SHA256.hash(data:bytes).map{String(format:"%02x",$0)}.joined(),
            "player_realtime":NSNull(),"ane_utilization":NSNull()]
        try JSONSerialization.data(withJSONObject:result,options:[.prettyPrinted,.sortedKeys]).write(to:reportURL,options:.withoutOverwriting)
        print(reportURL.path)
    }
}
