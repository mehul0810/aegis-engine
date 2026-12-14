import AegisMetal
import Metal
import XCTest

final class HDRLightingLookupPassTests: XCTestCase {
    static let shader = """
        #include <metal_stdlib>
        using namespace metal;
        kernel void writeLookup(texture2d<half,access::write> lookup [[texture(0)]],
                                constant float4 &values [[buffer(0)]], uint2 id [[thread_position_in_grid]]) {
            lookup.write(half4(values + float4(float(id.x)*.125, float(id.y)*.125, 0, 0)),id);
        }
        kernel void readLookup(texture2d<half,access::read> lookup [[texture(0)]],
                               device float4 *result [[buffer(0)]],uint2 id [[thread_position_in_grid]]) {
            result[id.y*lookup.get_width()+id.x]=float4(lookup.read(id));
        }
        vertex float4 notKernel(uint id [[vertex_id]]) { return float4(0,0,0,1); }
        """

    func testValidatesExtentBudgetKernelAndSubmission() throws {
        guard let device = MTLCreateSystemDefaultDevice() else { throw XCTSkip("Requires Metal") }
        let queue = try XCTUnwrap(device.makeCommandQueue())
        let other = try XCTUnwrap(device.makeCommandQueue())
        let library = try device.makeLibrary(source: Self.shader, options: nil)
        let kernel = try XCTUnwrap(library.makeFunction(name: "writeLookup"))
        for (w,h,bytes,error): (Int,Int,Int,HDRLightingLookupPass.Failure) in [
            (0,7,4096,.invalidExtent), (Int.max,7,4096,.invalidExtent),
            (13,7,727,.budgetExceeded), (2048,2048,Int.max,.budgetExceeded),
        ] {
            XCTAssertThrowsError(try HDRLightingLookupPass(queue: queue, kernel: kernel, width: w,
                height: h, maximumTextureBytes: bytes)) { XCTAssertEqual($0 as? HDRLightingLookupPass.Failure,error) }
        }
        let vertex = try XCTUnwrap(library.makeFunction(name: "notKernel"))
        XCTAssertThrowsError(try HDRLightingLookupPass(queue: queue, kernel: vertex,
            width: 13, height: 7, maximumTextureBytes: 728)) {
            XCTAssertEqual($0 as? HDRLightingLookupPass.Failure,.invalidKernel)
        }
        let pass = try HDRLightingLookupPass(queue: queue, kernel: kernel, width: 13, height: 7,
            maximumTextureBytes: 728)
        XCTAssertEqual(pass.logicalBytes,728)
        XCTAssertNil(pass.encode(parameters: .zero, command: try XCTUnwrap(other.makeCommandBuffer())))
        XCTAssertNil(pass.encode(parameters: .zero, command: try XCTUnwrap(queue.makeCommandBufferWithUnretainedReferences())))
        let command = try XCTUnwrap(queue.makeCommandBuffer())
        XCTAssertNil(pass.encode(parameters: [0,.nan,0,0], command: command))
        command.commit()
        command.waitUntilCompleted()
        XCTAssertNil(pass.encode(parameters: .zero, command: command))
    }

    func testQueuedUpdatesAndReadsKeepEachCommandsLighting() throws {
        guard let device = MTLCreateSystemDefaultDevice() else { throw XCTSkip("Requires Metal") }
        let queue = try XCTUnwrap(device.makeCommandQueue())
        let library = try device.makeLibrary(source: Self.shader, options: nil)
        let kernel = try XCTUnwrap(library.makeFunction(name: "writeLookup"))
        let read = try device.makeComputePipelineState(function: XCTUnwrap(library.makeFunction(name: "readLookup")))
        let width = 13, height = 7
        let pass = try HDRLightingLookupPass(queue: queue, kernel: kernel, width: width, height: height,
            maximumTextureBytes: 728)
        func encode(_ values: SIMD4<Float>) throws -> (any MTLCommandBuffer, any MTLBuffer, any MTLTexture) {
            let command = try XCTUnwrap(queue.makeCommandBuffer())
            let texture = try XCTUnwrap(pass.encode(parameters: values, command: command))
            let result = try XCTUnwrap(device.makeBuffer(length: width * height * MemoryLayout<SIMD4<Float>>.stride,
                                                         options: .storageModeShared))
            let encoder = try XCTUnwrap(command.makeComputeCommandEncoder())
            encoder.setComputePipelineState(read)
            encoder.setTexture(texture,index:0)
            encoder.setBuffer(result,offset:0,index:0)
            encoder.dispatchThreads(MTLSize(width:width,height:height,depth:1),
                                    threadsPerThreadgroup:MTLSize(width:8,height:4,depth:1))
            encoder.endEncoding()
            return (command,result,texture)
        }
        let firstValues: SIMD4<Float> = [0.125,0.25,0.5,1]
        let secondValues: SIMD4<Float> = [1,2,4,1]
        let first = try encode(firstValues)
        let second = try encode(secondValues)
        XCTAssertTrue(first.2 === second.2)
        XCTAssertEqual(first.2.pixelFormat,.rgba16Float)
        first.0.commit()
        second.0.commit()
        second.0.waitUntilCompleted()
        for (command,buffer,values) in [(first.0,first.1,firstValues),(second.0,second.1,secondValues)] {
            XCTAssertEqual(command.status,.completed)
            let results = buffer.contents().assumingMemoryBound(to: SIMD4<Float>.self)
            for y in 0..<height { for x in 0..<width {
                XCTAssertEqual(results[y*width+x],values+[Float(x)*0.125,Float(y)*0.125,0,0])
            } }
        }
    }
}
