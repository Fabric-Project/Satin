import Metal
import Satin
import XCTest

/// `GPUIndexPreparation`: indices a GPU pass wrote, packed, checked and counted on the GPU, so bad
/// ones draw nothing instead of reading past the points.
final class GPUIndexPreparationTests: XCTestCase {
    private var context: Context!
    private var pipelines: GPUIndexPreparation.Pipelines!

    override func setUpWithError() throws {
        let device = try XCTUnwrap(MTLCreateSystemDefaultDevice())
        context = Context(device: device, sampleCount: 1, colorPixelFormat: .bgra8Unorm)
        let library = try device.makeLibrary(source: GPUIndexPreparation.source, options: nil)
        let compiled = try GPUIndexPreparation.functionNames.map { name in
            try device.makeComputePipelineState(function: try XCTUnwrap(library.makeFunction(name: name)))
        }
        pipelines = try XCTUnwrap(GPUIndexPreparation.Pipelines(compiled))
    }

    func testFourPointsAndSixIndicesDrawTwoTriangles() throws {
        let prepared = try prepare(indices([0, 1, 2, 0, 2, 3]), pointCount: 4)
        XCTAssertEqual(prepared.count, 6)
        XCTAssertEqual(prepared.indices, [0, 1, 2, 0, 2, 3])
    }

    func testStridedIndicesArePacked() throws {
        // Every other int32 is an index; the ones between are some other attribute's.
        let prepared = try prepare(indices([2, 99, 0, 99, 1, 99], stride: 8, count: 3), pointCount: 3)
        XCTAssertEqual(prepared.count, 3)
        XCTAssertEqual(prepared.indices, [2, 0, 1])
    }

    func testAGPUCountDrawsOnlyThatMany() throws {
        let prepared = try prepare(indices([0, 1, 2, 0, 2, 3]), pointCount: 4, indexCount: 3)
        XCTAssertEqual(prepared.count, 3)
        XCTAssertEqual(try prepare(indices([0, 1, 2]), pointCount: 3, indexCount: 0).count, 0)
        XCTAssertEqual(try prepare(indices([0, 1, 2]), pointCount: 3, indexCount: 100).count, 3, "never more than the capacity")
    }

    func testAnIndexPastThePointsDrawsNothing() throws {
        XCTAssertEqual(try prepare(indices([0, 1, 9]), pointCount: 4).count, 0)
        XCTAssertEqual(try prepare(indices([0, -2, 1]), pointCount: 4).count, 0)
        // Past the points a GPU pass counted, though within their capacity.
        XCTAssertEqual(try prepare(indices([0, 1, 2]), pointCount: 4, livePointCount: 2).count, 0)
        // A bad index past the GPU's index count isn't drawn, so it isn't checked.
        XCTAssertEqual(try prepare(indices([0, 1, 2, 9]), pointCount: 4, indexCount: 3).count, 3)
    }

    func testRestartsOnlyWhereAllowed() throws {
        XCTAssertEqual(try prepare(indices([0, 1, -1, 2, 3]), pointCount: 4, allowsRestart: false).count, 0)
        let strip = try prepare(indices([0, 1, -1, 2, 3]), pointCount: 4, allowsRestart: true)
        XCTAssertEqual(strip.count, 5)
        XCTAssertEqual(strip.indices[2], UInt32.max)
    }

    func testIndicesThatArentInt32sAreRejected() throws {
        let buffer = try XCTUnwrap(context.device.makeBuffer(length: 16, options: .storageModeShared))
        let floats = PublishedAttribute(adopting: buffer, layout: AttributeLayout(scalar: .float32, components: 1, byteOffset: 0, byteStride: 4), count: 4)
        let commandBuffer = try XCTUnwrap(context.device.makeCommandQueue()?.makeCommandBuffer())
        XCTAssertThrowsError(try GPUIndexPreparation.encode(indices: floats, capacity: 4, indexCount: nil, pointCount: 4, pointDrawArguments: nil,
                                                            allowsRestart: false, pipelines: pipelines, commandBuffer: commandBuffer,
                                                            allocator: context.gpuAllocator)) {
            XCTAssertEqual($0 as? GPUIndexPreparation.PreparationError, .unsupportedLayout)
        }
    }

    // MARK: - Helpers

    /// `values` as int32s a GPU pass wrote (adopted, so not CPU-written), `count` of them `stride` apart.
    private func indices(_ values: [Int32], stride: Int = 4, count: Int? = nil) throws -> PublishedAttribute {
        let buffer = try XCTUnwrap(context.device.makeBuffer(length: values.count * 4, options: .storageModeShared))
        buffer.contents().copyMemory(from: values, byteCount: values.count * 4)
        return PublishedAttribute(adopting: buffer, layout: AttributeLayout(scalar: .int32, components: 1, byteOffset: 0, byteStride: stride),
                                  count: count ?? values.count)
    }

    /// A GPU count of `count`, as a whole draw-arguments record.
    private func gpuCount(_ count: UInt32) throws -> PointsDrawArguments {
        let buffer = try XCTUnwrap(context.device.makeBuffer(length: PointsDrawArguments.recordLength, options: .storageModeShared))
        buffer.contents().storeBytes(of: MTLDrawPrimitivesIndirectArguments(vertexCount: count, instanceCount: 1, vertexStart: 0, baseInstance: 0),
                                     as: MTLDrawPrimitivesIndirectArguments.self)
        return try PointsDrawArguments(buffer: buffer, offset: 0)
    }

    /// Prepares `indices` for `pointCount` points, runs it, and reads back the count drawn and the packed indices up to it.
    private func prepare(_ indices: PublishedAttribute, pointCount: Int, indexCount: UInt32? = nil, livePointCount: UInt32? = nil,
                         allowsRestart: Bool = false) throws -> (count: Int, indices: [UInt32])
    {
        let commandBuffer = try XCTUnwrap(context.device.makeCommandQueue()?.makeCommandBuffer())
        let prepared = try GPUIndexPreparation.encode(indices: indices, capacity: indices.count, indexCount: try indexCount.map(gpuCount),
                                                      pointCount: pointCount, pointDrawArguments: try livePointCount.map(gpuCount),
                                                      allowsRestart: allowsRestart, pipelines: pipelines, commandBuffer: commandBuffer,
                                                      allocator: context.gpuAllocator)
        let packed = try XCTUnwrap(prepared.indices.buffer)
        let sharedIndices = try XCTUnwrap(context.device.makeBuffer(length: max(indices.count, 1) * 4, options: .storageModeShared))
        let sharedArguments = try XCTUnwrap(context.device.makeBuffer(length: IndexedDrawArguments.recordLength, options: .storageModeShared))
        let blit = try XCTUnwrap(commandBuffer.makeBlitCommandEncoder())
        blit.copy(from: packed, sourceOffset: 0, to: sharedIndices, destinationOffset: 0, size: max(indices.count, 1) * 4)
        blit.copy(from: prepared.drawArguments.buffer, sourceOffset: prepared.drawArguments.offset, to: sharedArguments, destinationOffset: 0,
                  size: IndexedDrawArguments.recordLength)
        blit.endEncoding()
        commandBuffer.commit()
        commandBuffer.waitUntilCompleted()

        let arguments = sharedArguments.contents().load(as: MTLDrawIndexedPrimitivesIndirectArguments.self)
        XCTAssertEqual(arguments.instanceCount, 1)
        let count = Int(arguments.indexCount)
        let values = sharedIndices.contents().bindMemory(to: UInt32.self, capacity: max(indices.count, 1))
        return (count, (0 ..< count).map { values[$0] })
    }
}
