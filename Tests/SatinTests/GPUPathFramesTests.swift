import Metal
import Satin
import simd
import XCTest

/// `GPUPathFrames`: parallel-transport frames along strokes, as a segmented scan of turns on the GPU.
final class GPUPathFramesTests: XCTestCase {
    private var context: Context!
    private var pipelines: GPUPathFrames.Pipelines!

    override func setUpWithError() throws {
        let device = try XCTUnwrap(MTLCreateSystemDefaultDevice())
        context = Context(device: device, sampleCount: 1, colorPixelFormat: .bgra8Unorm)
        let library = try device.makeLibrary(source: GPUPathFrames.source, options: nil)
        let compiled = try GPUPathFrames.functionNames.map { name in
            try device.makeComputePipelineState(function: try XCTUnwrap(library.makeFunction(name: name)))
        }
        pipelines = try XCTUnwrap(GPUPathFrames.Pipelines(compiled))
    }

    /// The frames the GPU transports along `tangents`, read back.
    private func frames(tangents: [simd_float3], strokeFirsts: [UInt32], activeCount: UInt32? = nil) throws -> [simd_quatf] {
        let device = context.device
        let paddedTangents = tangents.map { simd_make_float4($0, 0) }
        let tangentBuffer = try XCTUnwrap(device.makeBuffer(bytes: paddedTangents, length: paddedTangents.count * MemoryLayout<simd_float4>.stride,
                                                            options: .storageModeShared))
        let firstsBuffer = try XCTUnwrap(device.makeBuffer(bytes: strokeFirsts, length: strokeFirsts.count * MemoryLayout<UInt32>.stride,
                                                           options: .storageModeShared))
        var drawArguments: PointsDrawArguments?
        if let activeCount {
            let arguments = try XCTUnwrap(device.makeBuffer(length: PointsDrawArguments.recordLength, options: .storageModeShared))
            arguments.contents().storeBytes(of: MTLDrawPrimitivesIndirectArguments(vertexCount: activeCount, instanceCount: 1, vertexStart: 0, baseInstance: 0),
                                            as: MTLDrawPrimitivesIndirectArguments.self)
            drawArguments = try PointsDrawArguments(buffer: arguments, offset: 0)
        }

        let commandBuffer = try XCTUnwrap(device.makeCommandQueue()?.makeCommandBuffer())
        let encoder = try XCTUnwrap(commandBuffer.makeComputeCommandEncoder())
        let result = try XCTUnwrap(try GPUPathFrames.encode(tangents: tangentBuffer, strokeFirsts: firstsBuffer, pointCount: tangents.count,
                                                            activeCount: drawArguments, pipelines: pipelines, encoder: encoder,
                                                            allocator: context.gpuAllocator))
        encoder.endEncoding()
        let length = tangents.count * MemoryLayout<simd_float4>.stride
        let shared = try XCTUnwrap(device.makeBuffer(length: length, options: .storageModeShared))
        let blit = try XCTUnwrap(commandBuffer.makeBlitCommandEncoder())
        blit.copy(from: result, sourceOffset: 0, to: shared, destinationOffset: 0, size: length)
        blit.endEncoding()
        commandBuffer.commit()
        commandBuffer.waitUntilCompleted()
        let values = UnsafeBufferPointer(start: shared.contents().bindMemory(to: simd_float4.self, capacity: tangents.count), count: tangents.count)
        return values.map { simd_quatf(vector: $0) }
    }

    /// The least rotation from `from` to `to`, as the kernels choose it.
    private func rotationBetween(_ from: simd_double3, _ to: simd_double3) -> simd_quatd {
        let cosine = simd_dot(from, to)
        if cosine < -0.9999 {
            let other: simd_double3 = abs(from.x) < 0.9 ? [1, 0, 0] : [0, 1, 0]
            return simd_quatd(vector: simd_make_double4(simd_normalize(simd_cross(from, other)), 0))
        }
        return simd_normalize(simd_quatd(vector: simd_make_double4(simd_cross(from, to), 1 + cosine)))
    }

    /// Parallel transport along one stroke, point by point in double precision.
    private func referenceFrames(_ tangents: [simd_float3]) -> [simd_quatd] {
        let unit = tangents.map { simd_normalize(simd_double3($0)) }
        var frames = [rotationBetween([0, 0, 1], unit[0])]
        for index in unit.indices.dropFirst() {
            frames.append(simd_normalize(rotationBetween(unit[index - 1], unit[index]) * frames[index - 1]))
        }
        return frames
    }

    private func helixTangents(count: Int, step: Float, climb: Float, phase: Float = 0) -> [simd_float3] {
        (0 ..< count).map { index in
            let angle = phase + Float(index) * step
            return simd_normalize(simd_float3(-sin(angle), cos(angle), climb))
        }
    }

    private func assertMatches(_ frames: ArraySlice<simd_quatf>, _ reference: [simd_quatd], tangents: ArraySlice<simd_float3>,
                               tolerance: Float, file: StaticString = #filePath, line: UInt = #line)
    {
        for (offset, (frame, expected)) in zip(frames, reference).enumerated() {
            let tangent = simd_normalize(tangents[tangents.startIndex + offset])
            let side = simd_float3(expected.act([1, 0, 0]))
            XCTAssertLessThan(simd_distance(frame.act([0, 0, 1]), tangent), 1e-3, "local z leaves the tangent at point \(offset)", file: file, line: line)
            XCTAssertLessThan(simd_distance(frame.act([1, 0, 0]), side), tolerance, "the frame spins at point \(offset)", file: file, line: line)
        }
    }

    func testAStraightLineKeepsItsFirstFrame() throws {
        let tangents = [simd_float3](repeating: [1, 0, 0], count: 10)
        let result = try frames(tangents: tangents, strokeFirsts: [UInt32](repeating: 0, count: 10))
        assertMatches(result[...], referenceFrames(tangents), tangents: tangents[...], tolerance: 1e-5)
        XCTAssertTrue(result.allSatisfy { simd_distance($0.act([0, 1, 0]), result[0].act([0, 1, 0])) < 1e-6 })
    }

    func testAHelixTransportsWithoutFlipsOrDrift() throws {
        // Thousands of points across a dozen scan blocks, nine and a half turns.
        let tangents = helixTangents(count: 3000, step: 0.02, climb: 0.3)
        let result = try frames(tangents: tangents, strokeFirsts: [UInt32](repeating: 0, count: tangents.count))
        assertMatches(result[...], referenceFrames(tangents), tangents: tangents[...], tolerance: 5e-3)
    }

    func testStrokeFirstsRestartTheFrame() throws {
        // The second stroke starts mid-block; the block after it must not carry the first stroke in.
        let first = helixTangents(count: 300, step: 0.05, climb: 0.2)
        let second = helixTangents(count: 400, step: -0.03, climb: 1.5, phase: 1)
        let tangents = first + second
        let strokeFirsts = [UInt32](repeating: 0, count: first.count) + [UInt32](repeating: UInt32(first.count), count: second.count)
        let result = try frames(tangents: tangents, strokeFirsts: strokeFirsts)
        assertMatches(result[..<first.count], referenceFrames(first), tangents: tangents[..<first.count], tolerance: 1e-3)
        assertMatches(result[first.count...], referenceFrames(second), tangents: tangents[first.count...], tolerance: 1e-3)
    }

    func testPointsPastAGPUCountGetTheIdentity() throws {
        let tangents = helixTangents(count: 10, step: 0.3, climb: 0.5)
        let result = try frames(tangents: tangents, strokeFirsts: [UInt32](repeating: 0, count: 10), activeCount: 5)
        assertMatches(result[..<5], Array(referenceFrames(tangents).prefix(5)), tangents: tangents[..<5], tolerance: 1e-4)
        XCTAssertTrue(result[5...].allSatisfy { $0.vector == simd_float4(0, 0, 0, 1) })
    }

    func testAHairpinTurnsHalfwayRoundWithoutNaN() throws {
        let tangents: [simd_float3] = [[1, 0, 0], [1, 0, 0], [-1, 0, 0], [-1, 0, 0]]
        let result = try frames(tangents: tangents, strokeFirsts: [0, 0, 0, 0])
        XCTAssertTrue(result.allSatisfy { $0.vector == $0.vector }, "a frame came out NaN")
        assertMatches(result[...], referenceFrames(tangents), tangents: tangents[...], tolerance: 1e-4)
    }
}
