import Metal
import Satin
import simd
import XCTest

/// `Geometry.snapshot`: a geometry's attributes as published Points and its indices as int32, kept
/// apart from later changes, reused when nothing changed, and drawn again the same way.
final class GeometrySnapshotTests: XCTestCase {
    private var context: Context!

    override func setUpWithError() throws {
        let device = try XCTUnwrap(MTLCreateSystemDefaultDevice())
        context = Context(device: device, sampleCount: 1, colorPixelFormat: .bgra8Unorm)
    }

    func testABoxComesApartAsOneInterleavedCopyAndItsIndices() throws {
        let box = BoxGeometry(context: context)
        let snapshot = try box.snapshot(allocator: context.gpuAllocator)
        let points = snapshot.points

        XCTAssertEqual(points.attributes.map { $0.key }, [.position, .normal, .texcoord])
        let position = try XCTUnwrap(points.attribute(.position))
        let normal = try XCTUnwrap(points.attribute(.normal))
        let texcoord = try XCTUnwrap(points.attribute(.texcoord))
        // One copy of the interleaved vertices, at their offsets and stride.
        XCTAssertTrue(position.buffer === normal.buffer && normal.buffer === texcoord.buffer)
        XCTAssertEqual([position.layout.byteOffset, normal.layout.byteOffset, texcoord.layout.byteOffset], [0, 16, 32])
        XCTAssertEqual(Set([position.layout.byteStride, normal.layout.byteStride, texcoord.layout.byteStride]).count, 1)
        XCTAssertTrue(position.isCPUWritten)
        XCTAssertEqual(points.count, box.vertexCount)
        XCTAssertNotNil(points.bounds, "A box's bounds are known")

        let indices = try XCTUnwrap(snapshot.indices)
        XCTAssertEqual(indices.count, box.indexCount)
        XCTAssertEqual(indices.layout.scalar, .int32)
        let original = try XCTUnwrap(box.elementBuffer?.data).bindMemory(to: UInt32.self, capacity: box.indexCount)
        XCTAssertEqual(int32s(indices), (0 ..< box.indexCount).map { Int32(original[$0]) })

        // Drawn again from the snapshot, the box has the same vertices and indices.
        let redrawn = Geometry(context: context, points: points, indices: ElementBuffer(adopting: indices.buffer, type: .uint32, count: indices.count),
                               primitiveType: box.primitiveType)
        XCTAssertEqual(redrawn.vertexCount, box.vertexCount)
        XCTAssertEqual(redrawn.indexCount, box.indexCount)
    }

    func testSeparateAttributesAndShortIndicesWithARestart() throws {
        let geometry = Geometry(context: context, primitiveType: .triangleStrip)
        try geometry.addAttribute(Float3BufferAttribute(defaultValue: .zero, data: [[0, 0, 0], [1, 0, 0], [0, 1, 0], [1, 1, 0]]), named: .position)
        try geometry.addAttribute(Float4BufferAttribute(defaultValue: .one, data: Array(repeating: [1, 0, 0, 1], count: 4)), named: .color)
        let shortIndices = indexStorage([0, 1, 2, UInt16.max, 2, 1, 3])
        defer { shortIndices.deallocate() }
        geometry.setElements(ElementBuffer(type: .uint16, data: UnsafeMutableRawPointer(shortIndices.baseAddress), count: shortIndices.count, source: nil))

        let snapshot = try geometry.snapshot(allocator: context.gpuAllocator)
        let color = try XCTUnwrap(snapshot.points.attribute(.color))
        XCTAssertEqual(color.layout.scalar, .float32)
        XCTAssertEqual(color.layout.components, 4)
        XCTAssertFalse(color.buffer === snapshot.points.position.buffer, "separate attributes stay separate")
        XCTAssertEqual(int32s(try XCTUnwrap(snapshot.indices)), [0, 1, 2, -1, 2, 1, 3])
    }

    func testPointsInOrderHaveNoIndicesAndAnEmptyListComesBackEmpty() throws {
        let points = try Points(positions: [[0, 0, 0], [1, 0, 0], [0, 1, 0]], allocator: context.gpuAllocator)
        let inOrder = Geometry(context: context, points: points, primitiveType: .triangle)
        let snapshot = try inOrder.snapshot(allocator: context.gpuAllocator)
        XCTAssertNil(snapshot.indices)
        XCTAssertTrue(snapshot.points.position === points.position, "published attributes are kept, not copied")

        let emptyBuffer = try XCTUnwrap(context.device.makeBuffer(length: 4, options: .storageModeShared))
        let unconnected = Geometry(context: context, points: points, indices: ElementBuffer(adopting: emptyBuffer, type: .uint32, count: 0),
                                   primitiveType: .triangle)
        XCTAssertEqual(try unconnected.snapshot(allocator: context.gpuAllocator).indices?.count, 0)
    }

    func testASnapshotKeepsItsDataWhenTheGeometryChangesAndIsReusedWhenItDoesnt() throws {
        let positions = Float3BufferAttribute(defaultValue: .zero, data: [[0, 0, 0], [1, 0, 0], [0, 1, 0]])
        let geometry = Geometry(context: context)
        try geometry.addAttribute(positions, named: .position)

        let first = try geometry.snapshot(allocator: context.gpuAllocator)
        XCTAssertEqual(try XCTUnwrap(first.points.position.cpuFloats(components: 3))[3], 1)

        let unchanged = try geometry.snapshot(reusing: first, allocator: context.gpuAllocator)
        XCTAssertEqual(unchanged.points.version, first.points.version, "nothing changed, so nothing is published")

        positions.data[1] = [5, 0, 0]
        let second = try geometry.snapshot(reusing: first, allocator: context.gpuAllocator)
        XCTAssertNotEqual(second.points.version, first.points.version)
        XCTAssertEqual(try XCTUnwrap(second.points.position.cpuFloats(components: 3))[3], 5)
        XCTAssertEqual(try XCTUnwrap(first.points.position.cpuFloats(components: 3))[3], 1, "an earlier snapshot never changes")
    }

    func testACurrentUploadIsTakenWithoutACopy() throws {
        let positions = Float3BufferAttribute(defaultValue: .zero, data: [[0, 0, 0], [1, 0, 0], [0, 1, 0]])
        let geometry = Geometry(context: context)
        try geometry.addAttribute(positions, named: .position)
        geometry.update()
        let uploaded = try XCTUnwrap(positions.buffer)

        let snapshot = try geometry.snapshot(allocator: context.gpuAllocator)
        XCTAssertTrue(snapshot.points.position.buffer === uploaded)
        XCTAssertTrue(snapshot.points.position.isCPUWritten)

        // A change uploads a new buffer, so the snapshot's stays as it was.
        positions.data[1] = [5, 0, 0]
        geometry.update()
        XCTAssertFalse(positions.buffer === uploaded)
        XCTAssertEqual(try XCTUnwrap(snapshot.points.position.cpuFloats(components: 3))[3], 1)
    }

    func testIndicesAGPUPassCountedKeepTheirArguments() throws {
        let points = try Points(positions: [[0, 0, 0], [1, 0, 0], [0, 1, 0]], allocator: context.gpuAllocator)
        let indexBuffer = try XCTUnwrap(context.device.makeBuffer(length: 12, options: .storageModeShared))
        let argumentBuffer = try XCTUnwrap(context.device.makeBuffer(length: IndexedDrawArguments.recordLength, options: .storageModeShared))
        let arguments = try IndexedDrawArguments(buffer: argumentBuffer, offset: 0)
        let geometry = Geometry(context: context, primitiveType: .triangle)
        geometry.setPoints(points, indices: ElementBuffer(adopting: indexBuffer, type: .uint32, count: 3), indexedDrawArguments: arguments)
        XCTAssertTrue(geometry.indexedDrawArguments?.buffer === argumentBuffer)

        let snapshot = try geometry.snapshot(allocator: context.gpuAllocator)
        XCTAssertTrue(snapshot.indexedDrawArguments?.buffer === argumentBuffer)
        XCTAssertTrue(snapshot.indices?.buffer === indexBuffer, "adopted indices are kept as they are")

        // Indices given without arguments draw all of them again.
        geometry.setPoints(points, indices: ElementBuffer(adopting: indexBuffer, type: .uint32, count: 3))
        XCTAssertNil(geometry.indexedDrawArguments)
    }

    func testUInt32IndicesPastInt32AreRejected() throws {
        let geometry = Geometry(context: context)
        try geometry.addAttribute(Float3BufferAttribute(defaultValue: .zero, data: [.zero]), named: .position)
        let indices = indexStorage([0, UInt32(Int32.max) + 1])
        defer { indices.deallocate() }
        geometry.setElements(ElementBuffer(type: .uint32, data: UnsafeMutableRawPointer(indices.baseAddress), count: indices.count, source: nil))
        XCTAssertThrowsError(try geometry.snapshot(allocator: context.gpuAllocator)) {
            XCTAssertEqual($0 as? GeometrySnapshotError, .indexOutOfRange(position: 1, value: UInt32(Int32.max) + 1))
        }
    }

    func testTessellatedAndPosedGeometryAreReportedAndPiecesJointsAreLeftOut() throws {
        let box = BoxGeometry(context: context)
        XCTAssertThrowsError(try TessellationGeometry(baseGeometry: box).snapshot(allocator: context.gpuAllocator)) {
            XCTAssertEqual($0 as? GeometrySnapshotError, .tessellated)
        }
        XCTAssertThrowsError(try PosedGeometry(source: box).snapshot(allocator: context.gpuAllocator)) {
            XCTAssertEqual($0 as? GeometrySnapshotError, .posed)
        }

        // Pieces make their joints from the pieces, so the joints come back with the pieces.
        let geometry = Geometry(context: context)
        try geometry.addAttribute(Float3BufferAttribute(defaultValue: .zero, data: [[0, 0, 0], [1, 0, 0], [0, 1, 0]]), named: .position)
        geometry.setPieces(try GeometryPieces(parentIndices: [-1], centers: [.zero], sizes: [1], sizeMeasure: .area, vertexRanges: [0 ..< 3]))
        let pieced = try geometry.snapshot(allocator: context.gpuAllocator)
        XCTAssertNil(pieced.points.attribute(.jointIndices))
        XCTAssertNil(pieced.points.attribute(.jointWeights))
        XCTAssertFalse(pieced.leftOutPose)

        // A palette's pose isn't carried, and the snapshot says so.
        geometry.jointPalette = JointPalette(jointCount: 1)
        XCTAssertTrue(try geometry.snapshot(allocator: context.gpuAllocator).leftOutPose)
    }

    /// Indices in memory that outlives the call that hands them to an element buffer.
    private func indexStorage<Index>(_ values: [Index]) -> UnsafeMutableBufferPointer<Index> {
        let storage = UnsafeMutableBufferPointer<Index>.allocate(capacity: values.count)
        _ = storage.initialize(from: values)
        return storage
    }

    private func int32s(_ attribute: PublishedAttribute) -> [Int32] {
        let contents = UnsafeRawPointer(attribute.buffer.contents())
        return (0 ..< attribute.count).map {
            contents.load(fromByteOffset: attribute.layout.byteOffset + $0 * attribute.layout.byteStride, as: Int32.self)
        }
    }
}
