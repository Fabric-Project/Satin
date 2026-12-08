import Metal
import Satin
import simd
import XCTest

/// `Points`: named attributes given slots by `AttributeBindings`, strokes read from `.strokeStart` and an
/// exact repeat, and a geometry that binds whichever points and indices it is given, unbinding what the
/// previous ones had.
final class PointsTests: XCTestCase {
    func testStandardAttributesTakeTheirSlotsAndCustomOnesTakeCustomSlotsInOrder() throws {
        let context = try makeContext()
        let position = try floats3(count: 2, context)
        let points = try Points(attributes: [
            (.custom("heat"), try floats1(count: 2, context)),
            (.position, position),
            (.color, try floats4(count: 2, context)),
            (.custom("age"), try floats1(count: 2, context)),
            (.size, try floats1(count: 2, context)),
        ], bounds: nil)

        XCTAssertEqual(points.attributes.map { $0.key }, [.position, .custom("heat"), .color, .custom("age"), .size])
        XCTAssertEqual(AttributeBindings.bindings(for: points).map(\.index), [.Position, .Custom0, .Color, .Custom1, .PointSize])
        XCTAssertTrue(points.attribute(.position) === position)
        XCTAssertNil(points.attribute(.normal))
    }

    func testInvalidAttributeSetsAreRejected() throws {
        let context = try makeContext()
        let position = try floats3(count: 3, context)

        XCTAssertThrowsError(try Points(attributes: [(.color, try floats4(count: 3, context))], bounds: nil)) {
            XCTAssertEqual($0 as? PointsError, .missingPosition)
        }
        XCTAssertThrowsError(try Points(attributes: [(.position, position), (.position, position)], bounds: nil)) {
            XCTAssertEqual($0 as? AttributeNameError, .duplicate(.position))
        }
        XCTAssertThrowsError(try Points(attributes: [(.position, position), (.color, try floats4(count: 2, context))], bounds: nil)) {
            XCTAssertEqual($0 as? PointsError, .attributeTooShort(.color))
        }
        let tooMany = try (0 ... AttributeName.customIndices.count).map { (AttributeName.custom("c\($0)"), try floats1(count: 3, context)) }
        XCTAssertThrowsError(try Points(attributes: [(.position, position)] + tooMany, bounds: nil)) {
            XCTAssertEqual($0 as? AttributeNameError, .tooManyCustomNames(limit: AttributeName.customIndices.count))
        }
        XCTAssertThrowsError(try Points(attributes: [(.position, position), (.custom("age"), try floats1(count: 3, context)),
                                                     (.custom("Age"), try floats1(count: 3, context))], bounds: nil)) {
            XCTAssertEqual($0 as? AttributeNameError, .duplicate(.custom("Age")))
        }
        XCTAssertThrowsError(try Points(attributes: [(.position, position), (.custom("float"), try floats1(count: 3, context))], bounds: nil)) {
            XCTAssertEqual($0 as? AttributeNameError, .reservedWord("float"))
        }
    }

    func testDrawArgumentsMustLieInsideTheirBuffer() throws {
        let device = try XCTUnwrap(MTLCreateSystemDefaultDevice())
        let buffer = try XCTUnwrap(device.makeBuffer(length: 32, options: .storageModeShared))
        XCTAssertNoThrow(try PointsDrawArguments(buffer: buffer, offset: 0))
        XCTAssertNoThrow(try PointsDrawArguments(buffer: buffer, offset: 16))
        XCTAssertThrowsError(try PointsDrawArguments(buffer: buffer, offset: 20)) { XCTAssertEqual($0 as? PointsError, .drawArgumentsOutOfRange) }
        XCTAssertThrowsError(try PointsDrawArguments(buffer: buffer, offset: 2)) { XCTAssertEqual($0 as? PointsError, .drawArgumentsOutOfRange) }
        XCTAssertThrowsError(try PointsDrawArguments(buffer: buffer, offset: -4)) { XCTAssertEqual($0 as? PointsError, .drawArgumentsOutOfRange) }
    }

    func testIndicesHaveTheirOwnCountAndAnEmptyListDrawsNothing() throws {
        let context = try makeContext()
        let points = try Points(attributes: [(.position, try floats3(count: 4, context))], bounds: nil)
        let indices = try indexBuffer([0, 1, 2, 0, 2, 3], context)

        let triangles = Geometry(context: context, points: points, indices: indices, primitiveType: .triangle)
        XCTAssertTrue(triangles.elementBuffer === indices)
        XCTAssertEqual(triangles.indexCount, 6)
        XCTAssertFalse(triangles.drawsNothing)

        let unconnected = Geometry(context: context, points: points, indices: try indexBuffer([], context), primitiveType: .triangle)
        XCTAssertTrue(unconnected.drawsNothing)

        let inOrder = Geometry(context: context, points: points, primitiveType: .triangle)
        XCTAssertNil(inOrder.elementBuffer)
        XCTAssertFalse(inOrder.drawsNothing)

        // Points given next without indices draw in order again.
        triangles.setPoints(points)
        XCTAssertNil(triangles.elementBuffer)
    }

    func testAdoptedIndicesKeepTheirOffset() throws {
        let context = try makeContext()
        let buffer = try XCTUnwrap(context.device.makeBuffer(length: 32, options: .storageModeShared))
        let indices = ElementBuffer(adopting: buffer, type: .uint32, count: 3, byteOffset: 8)
        XCTAssertEqual(indices.byteOffset, 8)
        let geometry = Geometry(context: context, points: try Points(attributes: [(.position, try floats3(count: 3, context))], bounds: nil),
                                indices: indices, primitiveType: .triangle)
        geometry.update()
        XCTAssertTrue(geometry.indexBuffer === buffer)
    }

    func testStrokesStartWhereStrokeStartIsSetAndCloseOnAnExactRepeat() throws {
        let context = try makeContext()
        // A, B, C, A again, then D, E: a closed triangle, then an open line.
        let positions: ContiguousArray<simd_float3> = [[0, 0, 0], [1, 0, 0], [1, 1, 0], [0, 0, 0], [5, 0, 0], [6, 0, 0]]
        let points = try strokePoints(positions, starts: [1, 0, 0, 0, 1, 0], context)
        let ranges = try XCTUnwrap(points.strokeRanges(closesAll: false))
        XCTAssertEqual(ranges.map(\.range), [0 ..< 3, 4 ..< 6])
        XCTAssertEqual(ranges.map(\.closed), [true, false])
        XCTAssertEqual(try XCTUnwrap(points.strokeRanges(closesAll: true)).map(\.closed), [true, true])
        XCTAssertEqual(points.strokeCapacity, 2)

        // Without the start at D, one open stroke runs on through A's repeat.
        let joined = try strokePoints(positions, starts: [0, 0, 0, 0, 0, 0], context)
        XCTAssertEqual(try XCTUnwrap(joined.strokeRanges(closesAll: false)).map(\.range), [0 ..< 6])
        XCTAssertEqual(try XCTUnwrap(joined.strokeRanges(closesAll: false)).map(\.closed), [false])

        // Three points back to the first are a line out and back, not a closed shape.
        let outAndBack = try strokePoints([[0, 0, 0], [1, 0, 0], [0, 0, 0]], starts: nil, context)
        XCTAssertEqual(try XCTUnwrap(outAndBack.strokeRanges(closesAll: false)).map(\.closed), [false])
        XCTAssertEqual(outAndBack.strokeCapacity, 1)
    }

    func testStrokesNeedPointsTheCPUCanRead() throws {
        let context = try makeContext()
        let buffer = try XCTUnwrap(context.device.makeBuffer(length: 64, options: .storageModeShared))
        let written = PublishedAttribute(adopting: buffer, layout: AttributeLayout(scalar: .float32, components: 3, byteOffset: 0, byteStride: 16), count: 4)
        XCTAssertNil(try Points(attributes: [(.position, written)], bounds: nil).strokeRanges(closesAll: false))

        let flags = PublishedAttribute(adopting: buffer, layout: AttributeLayout(scalar: .uint8, components: 1, byteOffset: 0, byteStride: 1), count: 4)
        let points = try Points(attributes: [(.position, try floats3(count: 4, context)), (.strokeStart, flags)], bounds: nil)
        XCTAssertNil(points.strokeRanges(closesAll: false))
        XCTAssertEqual(points.strokeCapacity, 4, "Stroke starts a GPU pass wrote could start a stroke at every point")
    }

    func testAGeometryBindsEveryAttributeAndUnbindsWhatTheNextPointsLack() throws {
        let context = try makeContext()
        let colored = try Points(attributes: [(.position, try floats3(count: 2, context)),
                                              (.color, try floats4(count: 2, context)),
                                              (.size, try floats1(count: 2, context))],
                                 bounds: nil)
        let geometry = Geometry(context: context, points: colored, primitiveType: .point)
        geometry.update()
        XCTAssertTrue(geometry.hasAttribute(named: .color))
        XCTAssertTrue(geometry.hasAttribute(named: .size))
        XCTAssertEqual(geometry.vertexDescriptor.attributes[VertexAttributeIndex.PointSize.rawValue].format, .float)

        geometry.setPoints(try Points(positions: [[0, 0, 0], [1, 1, 1]], allocator: context.gpuAllocator))
        geometry.update()
        XCTAssertFalse(geometry.hasAttribute(named: .color))
        XCTAssertFalse(geometry.hasAttribute(named: .size))
        XCTAssertNil(geometry.vertexBuffers[VertexAttributeIndex.Color.bufferIndex])
        XCTAssertEqual(geometry.vertexDescriptor.attributes[VertexAttributeIndex.Color.rawValue].format, .invalid)
    }

    func testRepublishingTheSameLayoutKeepsTheVertexDescriptor() throws {
        let context = try makeContext()
        let geometry = Geometry(context: context, points: try Points(positions: [[0, 0, 0]], allocator: context.gpuAllocator), primitiveType: .point)
        let descriptor = geometry.vertexDescriptor
        geometry.setPoints(try Points(positions: [[1, 1, 1]], allocator: context.gpuAllocator))
        XCTAssertTrue(geometry.vertexDescriptor === descriptor)

        geometry.setPoints(try Points(attributes: [(.position, try floats3(count: 1, context)), (.color, try floats4(count: 1, context))],
                                      bounds: nil))
        XCTAssertFalse(geometry.vertexDescriptor === descriptor)
    }

    private func makeContext() throws -> Context {
        let device = try XCTUnwrap(MTLCreateSystemDefaultDevice())
        return Context(device: device, sampleCount: 1, colorPixelFormat: .bgra8Unorm)
    }

    private func indexBuffer(_ indices: [UInt32], _ context: Context) throws -> ElementBuffer {
        let buffer = try XCTUnwrap(context.device.makeBuffer(length: max(indices.count, 1) * 4, options: .storageModeShared))
        if !indices.isEmpty { buffer.contents().copyMemory(from: indices, byteCount: indices.count * 4) }
        return ElementBuffer(adopting: buffer, type: .uint32, count: indices.count)
    }

    private func strokePoints(_ positions: ContiguousArray<simd_float3>, starts: ContiguousArray<UInt8>?, _ context: Context) throws -> Points {
        var attributes: [(AttributeName, PublishedAttribute)] = [
            (.position, try PublishedAttribute.publishing(positions, scalar: .float32, components: 3, allocator: context.gpuAllocator)),
        ]
        if let starts {
            attributes.append((.strokeStart, try PublishedAttribute.publishing(starts, scalar: .uint8, components: 1, allocator: context.gpuAllocator)))
        }
        return try Points(attributes: attributes, bounds: nil)
    }

    private func floats1(count: Int, _ context: Context) throws -> PublishedAttribute {
        try PublishedAttribute.publishing(ContiguousArray(repeating: Float(1), count: count), scalar: .float32, components: 1, allocator: context.gpuAllocator)
    }

    private func floats3(count: Int, _ context: Context) throws -> PublishedAttribute {
        try PublishedAttribute.publishing(ContiguousArray(repeating: simd_float3.zero, count: count), scalar: .float32, components: 3, allocator: context.gpuAllocator)
    }

    private func floats4(count: Int, _ context: Context) throws -> PublishedAttribute {
        try PublishedAttribute.publishing(ContiguousArray(repeating: simd_float4.one, count: count), scalar: .float32, components: 4, allocator: context.gpuAllocator)
    }
}
