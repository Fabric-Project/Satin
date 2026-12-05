import Metal
import Satin
import simd
import XCTest

/// `GPUPathSweep`: a profile swept along each stroke of points into tubes on the GPU.
final class GPUPathSweepTests: XCTestCase {
    private var context: Context!
    private var pipelines: GPUPathSweep.Pipelines!

    override func setUpWithError() throws {
        let device = try XCTUnwrap(MTLCreateSystemDefaultDevice())
        context = Context(device: device, sampleCount: 1, colorPixelFormat: .bgra8Unorm)
        let library = try device.makeLibrary(source: GPUPathSweep.source, options: nil)
        let compiled = try GPUPathSweep.functionNames.map { name in
            try device.makeComputePipelineState(function: try XCTUnwrap(library.makeFunction(name: name)))
        }
        pipelines = try XCTUnwrap(GPUPathSweep.Pipelines(compiled))
    }

    private let square: [simd_float2] = [[1, 0], [0, 1], [-1, 0], [0, -1]]

    private struct Swept {
        let positions: [simd_float3]
        let normals: [simd_float3]
        let profileCapacity: Int

        /// The first vertex of each triangle that isn't collapsed.
        var drawn: [Int] {
            stride(from: 0, to: positions.count, by: 3).filter { first in
                simd_length(simd_cross(positions[first + 1] - positions[first], positions[first + 2] - positions[first])) > 1e-8
            }
        }

        func faceNormal(_ first: Int) -> simd_float3 {
            simd_normalize(simd_cross(positions[first + 1] - positions[first], positions[first + 2] - positions[first]))
        }

        /// Profile point `index` of point `point`'s ring, where its side quad starts.
        func ring(_ point: Int, _ index: Int) -> simd_float3 {
            positions[(point * profileCapacity + index) * 9]
        }
    }

    /// The sweep of `profile` along `points`, read back as far as the GPU counted.
    private func sweep(_ points: Points, profile: [simd_float2], radius: Float = 1, caps: Bool = true) throws -> Swept {
        let attribute = try PublishedAttribute.publishing(ContiguousArray(profile), scalar: .float32, components: 2, allocator: context.gpuAllocator)
        let commandBuffer = try XCTUnwrap(context.device.makeCommandQueue()?.makeCommandBuffer())
        let result = try XCTUnwrap(try GPUPathSweep.encode(points: points,
                                                           profile: GPUPathSweep.Profile(attribute: attribute, capacity: profile.count, count: nil),
                                                           options: GPUPathSweep.Options(radius: radius, caps: caps, closesAll: false),
                                                           pipelines: pipelines, commandBuffer: commandBuffer, allocator: context.gpuAllocator))
        func copy(_ attribute: PublishedAttribute, blit: MTLBlitCommandEncoder) throws -> MTLBuffer {
            let length = result.count * attribute.layout.byteStride
            let shared = try XCTUnwrap(context.device.makeBuffer(length: length, options: .storageModeShared))
            blit.copy(from: attribute.buffer, sourceOffset: 0, to: shared, destinationOffset: 0, size: length)
            return shared
        }
        let blit = try XCTUnwrap(commandBuffer.makeBlitCommandEncoder())
        let positions = try copy(result.position, blit: blit)
        let normals = try copy(try XCTUnwrap(result.attribute(.normal)), blit: blit)
        let drawArguments = try XCTUnwrap(result.drawArguments)
        let sharedArguments = try XCTUnwrap(context.device.makeBuffer(length: PointsDrawArguments.recordLength, options: .storageModeShared))
        blit.copy(from: drawArguments.buffer, sourceOffset: drawArguments.offset, to: sharedArguments, destinationOffset: 0,
                  size: PointsDrawArguments.recordLength)
        blit.endEncoding()
        commandBuffer.commit()
        commandBuffer.waitUntilCompleted()
        let drawnCount = Int(sharedArguments.contents().load(as: MTLDrawPrimitivesIndirectArguments.self).vertexCount)
        XCTAssertLessThanOrEqual(drawnCount, result.count)
        func read(_ buffer: MTLBuffer) -> [simd_float3] {
            UnsafeBufferPointer(start: buffer.contents().bindMemory(to: simd_float4.self, capacity: result.count), count: drawnCount)
                .map { simd_make_float3($0) }
        }
        return Swept(positions: read(positions), normals: read(normals), profileCapacity: profile.count)
    }

    private func points(_ positions: [simd_float3], strokeStarts: [UInt8]? = nil, normals: [simd_float3]? = nil,
                        drawArguments: PointsDrawArguments? = nil) throws -> Points
    {
        let allocator = context.gpuAllocator
        var attributes: [(AttributeName, PublishedAttribute)] = [
            (.position, try PublishedAttribute.publishing(ContiguousArray(positions), scalar: .float32, components: 3, allocator: allocator)),
        ]
        if let strokeStarts {
            attributes.append((.strokeStart, try PublishedAttribute.publishing(ContiguousArray(strokeStarts), scalar: .uint8, components: 1,
                                                                                allocator: allocator)))
        }
        if let normals {
            attributes.append((.normal, try PublishedAttribute.publishing(ContiguousArray(normals), scalar: .float32, components: 3,
                                                                           allocator: allocator)))
        }
        return try Points(attributes: attributes, bounds: .unknown, drawArguments: drawArguments)
    }

    func testAStraightPathGivesRingsSidesAndCaps() throws {
        let swept = try sweep(try points([[0, 0, 0], [0, 0, 2]]), profile: square)
        XCTAssertEqual(swept.positions.count, 2 * 4 * 9)
        let drawn = swept.drawn
        XCTAssertEqual(drawn.count, 8 + 4 + 4, "eight side triangles and a cap of four at each end")
        var startCaps = 0
        var endCaps = 0
        for first in drawn {
            let face = swept.faceNormal(first)
            let corners = [swept.positions[first], swept.positions[first + 1], swept.positions[first + 2]]
            for offset in 0 ..< 3 { XCTAssertGreaterThan(simd_dot(face, swept.normals[first + offset]), 0.5, "normals agree with winding") }
            if corners.allSatisfy({ $0.z == 0 }) {
                startCaps += 1
                XCTAssertLessThan(simd_distance(face, [0, 0, -1]), 1e-5)
            } else if corners.allSatisfy({ $0.z == 2 }) {
                endCaps += 1
                XCTAssertLessThan(simd_distance(face, [0, 0, 1]), 1e-5)
            } else {
                let centroid = (corners[0] + corners[1] + corners[2]) / 3
                XCTAssertGreaterThan(simd_dot(face, simd_float3(centroid.x, centroid.y, 0)), 0, "sides face out")
                for corner in corners { XCTAssertEqual(simd_length(simd_float2(corner.x, corner.y)), 1, accuracy: 1e-5) }
            }
        }
        XCTAssertEqual(startCaps, 4)
        XCTAssertEqual(endCaps, 4)
    }

    func testABendLiesInTheBisectingPlaneWithoutPinching() throws {
        let circle = (0 ..< 16).map { index -> simd_float2 in
            let angle = Float(index) / 16 * 2 * .pi
            return [cos(angle), sin(angle)]
        }
        let swept = try sweep(try points([[0, 0, 0], [1, 0, 0], [1, 1, 0]]), profile: circle, radius: 0.1, caps: false)
        let corner = simd_float3(1, 0, 0)
        let bisector = simd_normalize(simd_float3(1, 1, 0))
        let reaches = (0 ..< 16).map { index -> Float in
            let offset = swept.ring(1, index) - corner
            XCTAssertEqual(simd_dot(offset, bisector), 0, accuracy: 1e-5, "the corner's ring lies in the bisecting plane")
            return simd_length(offset)
        }
        XCTAssertGreaterThan(reaches.min() ?? 0, 0.1 - 1e-4)
        XCTAssertLessThan(reaches.max() ?? 1, 0.1 / cos(Float.pi / 4) + 1e-4)
        XCTAssertGreaterThan(reaches.max() ?? 0, 0.13, "stretched across the bend so the tube keeps its width")
    }

    func testStrokesAreSeparateTubes() throws {
        let positions: [simd_float3] = [[0, 0, 0], [0, 0, 1], [0, 0, 2], [5, 0, 0], [5, 0, 1], [5, 0, 2]]
        let swept = try sweep(try points(positions, strokeStarts: [1, 0, 0, 1, 0, 0]), profile: square, radius: 0.2)
        let drawn = swept.drawn
        XCTAssertEqual(drawn.count, 2 * (2 * 8 + 2 * 4))
        for first in drawn {
            let xs = (0 ..< 3).map { swept.positions[first + $0].x }
            XCTAssertTrue(xs.allSatisfy { $0 < 2.5 } || xs.allSatisfy { $0 > 2.5 }, "no triangle crosses between strokes")
        }
    }

    func testAGPUCountSweepsOnlyThatMany() throws {
        let arguments = try XCTUnwrap(context.device.makeBuffer(length: PointsDrawArguments.recordLength, options: .storageModeShared))
        arguments.contents().storeBytes(of: MTLDrawPrimitivesIndirectArguments(vertexCount: 2, instanceCount: 1, vertexStart: 0, baseInstance: 0),
                                        as: MTLDrawPrimitivesIndirectArguments.self)
        let counted = try points([[0, 0, 0], [0, 0, 1], [0, 0, 5], [0, 0, 6]],
                                 drawArguments: try PointsDrawArguments(buffer: arguments, offset: 0))
        let swept = try sweep(counted, profile: square, radius: 0.1)
        XCTAssertEqual(swept.positions.count, 2 * 4 * 9)
        XCTAssertFalse(swept.drawn.contains { first in (0 ..< 3).contains { swept.positions[first + $0].z > 1.5 } })
        XCTAssertEqual(swept.drawn.count, 8 + 2 * 4)
    }

    func testAClosedLoopWrapsWithNoCapsAndSpreadsItsTwist() throws {
        // A trefoil knot: transport around it comes back twisted, which must not gather at the seam.
        let count = 192
        var positions = (0 ..< count).map { index -> simd_float3 in
            let angle = Float(index) / Float(count) * 2 * .pi
            let reach = 2 + cos(3 * angle)
            return simd_float3(reach * cos(2 * angle), reach * sin(2 * angle), sin(3 * angle)) * 0.5
        }
        positions.append(positions[0])
        let swept = try sweep(try points(positions), profile: square, radius: 0.1)
        XCTAssertEqual(swept.drawn.count, count * 8, "every point draws its side quad, the last one round to the first, and no caps")

        // Each ring's side and the way it faces, read from its square's diagonals.
        func side(_ point: Int) -> simd_float3 { simd_normalize(swept.ring(point, 0) - swept.ring(point, 2)) }
        func facing(_ point: Int) -> simd_float3 {
            simd_normalize(simd_cross(swept.ring(point, 0) - swept.ring(point, 2), swept.ring(point, 1) - swept.ring(point, 3)))
        }
        // How far each ring rolls from the one before, per unit of path, beyond the least rotation.
        var rates: [Float] = []
        var total: Float = 0
        for point in 0 ..< count {
            let next = (point + 1) % count
            let carried = simd_quatf(from: facing(point), to: facing(next)).act(side(point))
            let roll = atan2(simd_dot(simd_cross(carried, side(next)), facing(next)), simd_dot(carried, side(next)))
            total += roll
            rates.append(roll / simd_distance(positions[point], positions[next]))
        }
        XCTAssertGreaterThan(abs(total), 0.05, "the knot has a twist to spread")
        let mean = rates.reduce(0, +) / Float(rates.count)
        XCTAssertLessThan(rates.map { abs($0 - mean) }.max() ?? 1, 0.02, "the twist is spread evenly, the seam included")
    }

    func testStrokesMeetingAtAnAngleCapFlushInTheBisectingPlane() throws {
        // One stroke ends where the next starts, at a right angle: both caps lie in the plane bisecting
        // the two, facing along the bisector, rather than square to their own stroke.
        let positions: [simd_float3] = [[0, 0, 0], [1, 0, 0], [1, 0, 0], [1, 1, 0]]
        let swept = try sweep(try points(positions, strokeStarts: [1, 0, 1, 0]), profile: square, radius: 0.1)
        let corner = simd_float3(1, 0, 0)
        let bisector = simd_normalize(simd_float3(1, 1, 0))
        for point in [1, 2] {
            for edge in 0 ..< 4 {
                let cap = (point * 4 + edge) * 9 + 6
                XCTAssertGreaterThan(simd_length(simd_cross(swept.positions[cap + 1] - swept.positions[cap], swept.positions[cap + 2] - swept.positions[cap])), 1e-8,
                                     "point \(point) draws its cap")
                for offset in 0 ..< 3 {
                    XCTAssertEqual(simd_dot(swept.positions[cap + offset] - corner, bisector), 0, accuracy: 1e-5, "the cap lies in the bisecting plane")
                }
                XCTAssertLessThan(simd_distance(simd_abs(swept.faceNormal(cap)), simd_abs(bisector)), 1e-4, "the cap faces along the bisector")
            }
        }
        // Strokes that don't meet keep caps square to themselves.
        let apart = try sweep(try points([[0, 0, 0], [1, 0, 0], [3, 0, 0], [3, 1, 0]], strokeStarts: [1, 0, 1, 0]), profile: square, radius: 0.1)
        XCTAssertLessThan(simd_distance(simd_abs(apart.faceNormal((1 * 4) * 9 + 6)), [1, 0, 0]), 1e-4)
    }

    func testAClockwiseProfileStillFacesOut() throws {
        let swept = try sweep(try points([[0, 0, 0], [0, 0, 2]]), profile: Array(square.reversed()), caps: false)
        XCTAssertEqual(swept.drawn.count, 8)
        for first in swept.drawn {
            let centroid = (swept.positions[first] + swept.positions[first + 1] + swept.positions[first + 2]) / 3
            let outward = simd_float3(centroid.x, centroid.y, 0)
            XCTAssertGreaterThan(simd_dot(swept.faceNormal(first), outward), 0)
            XCTAssertGreaterThan(simd_dot(swept.normals[first], outward), 0)
        }
    }

    func testEachPointsNormalIsTheWayTheProfileFaces() throws {
        let path: [simd_float3] = [[0, 0, 0], [1, 0, 0], [2, 0, 0]]
        let swept = try sweep(try points(path, normals: Array(repeating: [0, 0, 1], count: 3)), profile: square, caps: false)
        for point in 0 ..< 2 {
            XCTAssertLessThan(simd_distance(swept.ring(point, 1) - path[point], [0, 0, 1]), 1e-5, "the profile's +y faces the normal")
        }
    }
}
