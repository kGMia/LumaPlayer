import XCTest
import CoreML
import CoreVideo
@testable import PiperSR

final class MetalTensorOutputTests:XCTestCase {
    private func buffer(_ w:Int,_ h:Int)throws->CVPixelBuffer {
        var result:CVPixelBuffer?
        let attrs=[kCVPixelBufferIOSurfacePropertiesKey as String:[:],kCVPixelBufferMetalCompatibilityKey as String:true] as [String:Any]
        guard CVPixelBufferCreate(nil,w,h,kCVPixelFormatType_32BGRA,attrs as CFDictionary,&result)==kCVReturnSuccess,let result else { throw PiperError("Test allocation failed") }
        return result
    }
    func testChannelOrderClampingRoundingAndReuse()throws {
        let converter=try MetalTensorOutput(),pixels=try buffer(17,9)
        let a=try MLMultiArray(shape:[1,3,9,17],dataType:.float32)
        let values:[Float]=[-0.2,0,0.001,0.1,0.5,0.501,0.9,1,1.3]
        for offset in [0,3] {
            for i in 0..<a.count { a[i]=NSNumber(value:values[(i+offset)%values.count]) }
            try converter.convert(a,to:pixels)
            XCTAssertEqual(CVPixelBufferLockBaseAddress(pixels,.readOnly),kCVReturnSuccess)
            let bytes=CVPixelBufferGetBaseAddress(pixels)!.assumingMemoryBound(to:UInt8.self),row=CVPixelBufferGetBytesPerRow(pixels)
            for y in 0..<9 { for x in 0..<17 { for c in 0..<3 {
                let value=values[(c*9*17+y*17+x+offset)%values.count]
                let expected=Int((min(1,max(0,value))*255).rounded())
                XCTAssertLessThanOrEqual(abs(Int(bytes[y*row+x*4+2-c])-expected),1)
            };XCTAssertEqual(bytes[y*row+x*4+3],255) }}
            CVPixelBufferUnlockBaseAddress(pixels,.readOnly)
        }
    }
    func testRejectNonfiniteAndClearErrorOnNextFrame()throws {
        let converter=try MetalTensorOutput(),pixels=try buffer(8,8)
        let a=try MLMultiArray(shape:[1,3,8,8],dataType:.float32)
        for i in 0..<a.count { a[i]=0.5 }
        a[5]=NSNumber(value:Float.nan)
        XCTAssertThrowsError(try converter.convert(a,to:pixels))
        a[5]=0.5
        XCTAssertNoThrow(try converter.convert(a,to:pixels))
    }
    func testPaddedTensorIgnoresPadding()throws {
        let w=7,h=5,row=16,plane=88
        let pointer=UnsafeMutablePointer<Float>.allocate(capacity:plane*3)
        pointer.initialize(repeating:Float.nan,count:plane*3)
        defer { pointer.deinitialize(count:plane*3);pointer.deallocate() }
        for c in 0..<3 { for y in 0..<h { for x in 0..<w { pointer[c*plane+y*row+x*2]=Float(c)/2 }}}
        let a=try MLMultiArray(dataPointer:pointer,shape:[1,3,NSNumber(value:h),NSNumber(value:w)],dataType:.float32,strides:[NSNumber(value:plane*3),NSNumber(value:plane),NSNumber(value:row),2],deallocator:nil)
        let pixels=try buffer(w,h)
        try MetalTensorOutput().convert(a,to:pixels)
        CVPixelBufferLockBaseAddress(pixels,.readOnly);defer{CVPixelBufferUnlockBaseAddress(pixels,.readOnly)}
        let bytes=CVPixelBufferGetBaseAddress(pixels)!.assumingMemoryBound(to:UInt8.self)
        XCTAssertEqual(bytes[0],255);XCTAssertEqual(bytes[1],128);XCTAssertEqual(bytes[2],0);XCTAssertEqual(bytes[3],255)
    }
}
