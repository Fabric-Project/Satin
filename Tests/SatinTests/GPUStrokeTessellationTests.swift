import Metal
import Satin
import simd
import XCTest

/// `GPUStrokeTessellation`: points stroked into triangles on the GPU, a fixed number per point.
final class GPUStrokeTessellationTests: XCTestCase {
    private var context: Context!
    private var pipelines: GPUStrokeTessellation.Pipelines!

    override func setUpWithError() throws {
        let device = try XCTUnwrap(MTLCreateSystemDefaultDevice())
        context = Context(device: device, sampleCount: 1, colorPixelFormat: .bgra8Unorm)
        let library = try device.makeLibrary(source: GPUStrokeTessellation.source, options: nil)
        let compiled = try GPUStrokeTessellation.functionNames.map { name in
            try device.makeComputePipelineState(function: try XCTUnwrap(library.makeFunction(name: name)))
        }
        pipelines = try XCTUnwrap(GPUStrokeTessellation.Pipelines(compiled))
    }

    private struct Ribbons {
        let positions: [simd_float4]
        let normals: [simd_float4]
        let texcoords: [simd_float2]
        let result: Points

        /// Triangles drawn that aren't collapsed: all of them, now the GPU counts exactly.
        var drawn: Int {
            stride(from: 0, to: positions.count, by: 3).filter { triangle in
                let a = simd_make_float3(positions[triangle]), b = simd_make_float3(positions[triangle + 1]), c = simd_make_float3(positions[triangle + 2])
                return simd_length(simd_cross(b - a, c - a)) > 1e-8
            }.count
        }

        /// The vertices of triangles that aren't collapsed.
        var drawnPositions: [simd_float3] {
            stride(from: 0, to: positions.count, by: 3).flatMap { triangle -> [simd_float3] in
                let a = simd_make_float3(positions[triangle]), b = simd_make_float3(positions[triangle + 1]), c = simd_make_float3(positions[triangle + 2])
                return simd_length(simd_cross(b - a, c - a)) > 1e-8 ? [a, b, c] : []
            }
        }
    }

    /// The ribbons `points` stroke into, read back.
    private func tessellate(_ points: Points, style: Stroke.Style, options: GPUStrokeTessellation.Options = .plain) throws -> Ribbons {
        let commandBuffer = try XCTUnwrap(context.device.makeCommandQueue()?.makeCommandBuffer())
        let result = try XCTUnwrap(try GPUStrokeTessellation.encode(points: points, style: style, options: options, pipelines: pipelines,
                                                                    commandBuffer: commandBuffer, allocator: context.gpuAllocator))
        func copy(_ attribute: PublishedAttribute, blit: MTLBlitCommandEncoder) throws -> MTLBuffer {
            let length = result.count * attribute.layout.byteStride
            let shared = try XCTUnwrap(context.device.makeBuffer(length: length, options: .storageModeShared))
            blit.copy(from: attribute.buffer, sourceOffset: 0, to: shared, destinationOffset: 0, size: length)
            return shared
        }
        let blit = try XCTUnwrap(commandBuffer.makeBlitCommandEncoder())
        let positions = try copy(result.position, blit: blit)
        let normals = try copy(try XCTUnwrap(result.attribute(.normal)), blit: blit)
        let texcoords = try copy(try XCTUnwrap(result.attribute(.texcoord)), blit: blit)
        let drawArguments = try XCTUnwrap(result.drawArguments)
        let sharedArguments = try XCTUnwrap(context.device.makeBuffer(length: MemoryLayout<MTLDrawPrimitivesIndirectArguments>.stride,
                                                                      options: .storageModeShared))
        blit.copy(from: drawArguments.buffer, sourceOffset: drawArguments.offset, to: sharedArguments, destinationOffset: 0,
                  size: MemoryLayout<MTLDrawPrimitivesIndirectArguments>.stride)
        blit.endEncoding()
        commandBuffer.commit()
        commandBuffer.waitUntilCompleted()
        // Only the vertices the GPU counted are drawn; the rest of the capacity is unwritten.
        let drawnCount = Int(sharedArguments.contents().load(as: MTLDrawPrimitivesIndirectArguments.self).vertexCount)
        XCTAssertLessThanOrEqual(drawnCount, result.count)
        func read<Element>(_ buffer: MTLBuffer, as _: Element.Type) -> [Element] {
            Array(UnsafeBufferPointer(start: buffer.contents().bindMemory(to: Element.self, capacity: result.count), count: drawnCount))
        }
        return Ribbons(positions: read(positions, as: simd_float4.self), normals: read(normals, as: simd_float4.self),
                       texcoords: read(texcoords, as: simd_float2.self), result: result)
    }

    private func line(_ positions: ContiguousArray<simd_float3>) throws -> Points {
        try Points(positions: positions, allocator: context.gpuAllocator)
    }

    private func options(_ change: (inout GPUStrokeTessellation.Options) -> Void) -> GPUStrokeTessellation.Options {
        var options = GPUStrokeTessellation.Options.plain
        change(&options)
        return options
    }

    func testOnePointWithRoundCapsIsADot() throws {
        let style = Stroke.Style(width: 0.2, join: .round, cap: .round, roundResolution: 6)
        let dot = try tessellate(try line([[1, 2, 0]]), style: style)
        XCTAssertEqual(dot.drawn, GPUStrokeTessellation.dotTriangles(style: style))
        XCTAssertTrue(dot.drawnPositions.allSatisfy { simd_distance($0, [1, 2, 0]) <= 0.1 + 1e-4 })

        let twoAtOnePlace = try tessellate(try line([[1, 2, 0], [1, 2, 0]]), style: style)
        XCTAssertEqual(twoAtOnePlace.drawn, GPUStrokeTessellation.dotTriangles(style: style))

        XCTAssertEqual(try tessellate(try line([[1, 2, 0]]), style: Stroke.Style(width: 0.2, cap: .butt)).drawn, 0)
    }

    func testBendTiltsEdgeNormalsAcrossTheRibbon() throws {
        let straight = try line([[0, 0, 0], [1, 0, 0]])
        let style = Stroke.Style(width: 0.2, join: .bevel, cap: .butt)

        let flat = try tessellate(straight, style: style)
        XCTAssertTrue(flat.normals.prefix(6).allSatisfy { simd_distance(simd_make_float3($0), [0, 0, 1]) < 1e-5 })

        // Fully bent, the edges face sideways: +y on the left (y > 0), -y on the right. The line
        // itself, where the segment splits, faces straight up.
        let bent = try tessellate(straight, style: style, options: options { $0.bend = 1 })
        for index in 0 ..< 12 {
            let position = simd_make_float3(bent.positions[index])
            let normal = simd_make_float3(bent.normals[index])
            if abs(position.y) < 1e-6 {
                XCTAssertEqual(simd_distance(normal, [0, 0, 1]), 0, accuracy: 1e-5)
                continue
            }
            XCTAssertEqual(normal.z, 0, accuracy: 1e-5)
            XCTAssertEqual(normal.y, position.y > 0 ? 1 : -1, accuracy: 1e-5)
        }
    }

    func testAnLDrawsItsSegmentsJoinAndCapsWithinItsWidth() throws {
        let style = Stroke.Style(width: 0.2, join: .round, cap: .round, roundResolution: 4)
        let corner = try tessellate(try line([[0, 0, 0], [1, 0, 0], [1, 1, 0]]), style: style)

        XCTAssertEqual(corner.result.count, GPUStrokeTessellation.maximumTriangles(pointCount: 3, stripCount: 1, style: style, options: .plain) * 3)
        // Two segments of four triangles, one round join, two round caps.
        XCTAssertEqual(corner.drawn, 2 * 4 + 4 + 2 * 4)
        for point in corner.drawnPositions {
            let nearest = min(simd_distance(point, [0, 0, 0]), simd_distance(point, [1, 0, 0]), simd_distance(point, [1, 1, 0]),
                              abs(point.y) + max(0, -point.x) + max(0, point.x - 1), abs(point.x - 1) + max(0, -point.y) + max(0, point.y - 1))
            XCTAssertLessThanOrEqual(nearest, 0.1 + 1e-4, "\(point) lies within half the width of the line")
            XCTAssertEqual(point.z, 0, accuracy: 1e-6)
        }
        XCTAssertEqual(AttributeBindings.bindings(for: corner.result).map(\.index), [.Position, .Normal, .Texcoord, .Color])
    }

    func testRepeatedPointsJoinTheLineInsteadOfBreakingIt() throws {
        let repeated = try tessellate(try line([[0, 0, 0], [1, 0, 0], [1, 0, 0], [1, 0, 0], [2, 0, 0]]),
                                      style: Stroke.Style(width: 0.2, join: .bevel, cap: .square))
        // Two segments and a cap at each end only: no caps where the points repeat.
        XCTAssertEqual(repeated.drawn, 2 * 4 + 2 * 4)
        let xs = repeated.drawnPositions.map(\.x)
        XCTAssertEqual(try XCTUnwrap(xs.min()), -0.1, accuracy: 1e-4)
        XCTAssertEqual(try XCTUnwrap(xs.max()), 2.1, accuracy: 1e-4)
    }

    func testALongLineMeasuresAcrossScanBlocks() throws {
        // 1,000 points, four scan blocks, with a repeated point where the first block meets the
        // second: distances carry across blocks, and the repeat joins the line instead of capping it.
        let positions = ContiguousArray((0 ..< 1_000).map { index in simd_float3(Float(index <= 255 ? index : index - 1) * 0.01, 0, 0) })
        let style = Stroke.Style(width: 0.1, join: .bevel, cap: .square)
        let trimmed = try tessellate(try line(positions), style: style, options: options { $0.trimStart = 0.25; $0.trimEnd = 0.75 })
        // The line is 9.98 long, so the trim keeps 2.495 to 7.485: 500 segments, cut by a square cap at each end.
        XCTAssertEqual(trimmed.drawn, 500 * 4 + 2 * 4)
        let xs = trimmed.drawnPositions.map(\.x)
        XCTAssertEqual(try XCTUnwrap(xs.min()), 2.495 - 0.05, accuracy: 1e-3)
        XCTAssertEqual(try XCTUnwrap(xs.max()), 7.485 + 0.05, accuracy: 1e-3)
    }

    func testALongClosedLoopWrapsAcrossScanBlocks() throws {
        // A circle of 600 points, closed: every point joins, the first looking back past the last.
        let positions = ContiguousArray((0 ..< 600).map { index -> simd_float3 in
            let angle = Float(index) / 600 * 2 * .pi
            return simd_float3(cos(angle), sin(angle), 0)
        })
        let loop = try tessellate(try line(positions), style: Stroke.Style(width: 0.05, join: .bevel, cap: .butt),
                                  options: options { $0.closesAll = true })
        // A segment per point, sharing a rib with the next as the circle bends gently: no joins, and no caps.
        XCTAssertEqual(loop.drawn, 600 * 4)
    }

    func testASolidLinePaysForCapsPerStripNotPerPoint() {
        let style = Stroke.Style(width: 0.1, join: .round, cap: .round, roundResolution: 8)
        let solid = GPUStrokeTessellation.maximumTriangles(pointCount: 1_000, stripCount: 1, style: style, options: .plain)
        // Up to four twist sections a segment and a join per point, two caps and a dot's worth per strip.
        XCTAssertEqual(solid, 1_000 * (4 * 4 + 8) + (2 * 8 + 16))
        var dashed = GPUStrokeTessellation.Options.plain
        dashed.dashLength = 0.2
        dashed.gapLength = 0.2
        XCTAssertGreaterThan(GPUStrokeTessellation.maximumTriangles(pointCount: 1_000, stripCount: 1, style: style, options: dashed), solid)
    }

    func testButtCapsAndBevelsDrawLess() throws {
        let corner = try tessellate(try line([[0, 0, 0], [1, 0, 0], [1, 1, 0]]), style: Stroke.Style(width: 0.2, join: .bevel, cap: .butt, roundResolution: 4))
        XCTAssertEqual(corner.drawn, 2 * 4 + 1)
    }

    func testStrokeStartsStrokeSeparately() throws {
        let position = try PublishedAttribute.publishing(ContiguousArray<simd_float3>([[0, 0, 0], [1, 0, 0], [5, 0, 0], [6, 0, 0]]),
                                                         scalar: .float32, components: 3, allocator: context.gpuAllocator)
        let starts = try PublishedAttribute.publishing(ContiguousArray<UInt8>([1, 0, 1, 0]), scalar: .uint8, components: 1,
                                                       allocator: context.gpuAllocator)
        let points = try Points(attributes: [(.position, position), (.strokeStart, starts)], bounds: nil)
        let ribbons = try tessellate(points, style: Stroke.Style(width: 0.2, join: .bevel, cap: .butt))
        // One segment per stroke; nothing bridges x = 1 to x = 5.
        XCTAssertEqual(ribbons.drawn, 2 * 4)
        XCTAssertFalse(ribbons.drawnPositions.contains { $0.x > 1.1 && $0.x < 4.9 })
    }

    func testPointsAGPUPassCountedStrokeOnlyThatMany() throws {
        // Four positions in the buffer, two of them counted: only the first segment draws.
        let position = try PublishedAttribute.publishing(ContiguousArray<simd_float3>([[0, 0, 0], [1, 0, 0], [5, 0, 0], [6, 0, 0]]),
                                                         scalar: .float32, components: 3, allocator: context.gpuAllocator)
        let arguments = try XCTUnwrap(context.device.makeBuffer(length: PointsDrawArguments.recordLength, options: .storageModeShared))
        func counted(_ count: UInt32) throws -> Points {
            arguments.contents().storeBytes(of: MTLDrawPrimitivesIndirectArguments(vertexCount: count, instanceCount: 1, vertexStart: 0, baseInstance: 0),
                                            as: MTLDrawPrimitivesIndirectArguments.self)
            return try Points(attributes: [(.position, position)], bounds: nil,
                              drawArguments: try PointsDrawArguments(buffer: arguments, offset: 0))
        }
        let style = Stroke.Style(width: 0.2, join: .bevel, cap: .butt)
        let two = try tessellate(try counted(2), style: style)
        XCTAssertEqual(two.positions.count, 12)
        XCTAssertFalse(two.drawnPositions.contains { $0.x > 1.1 })
        XCTAssertEqual(try tessellate(try counted(0), style: style).positions.count, 0)
    }

    func testTrimKeepsTheMiddleWithCapsAtTheCuts() throws {
        let style = Stroke.Style(width: 0.2, join: .bevel, cap: .square)
        let trimmed = try tessellate(try line([[0, 0, 0], [1, 0, 0], [2, 0, 0], [3, 0, 0], [4, 0, 0]]), style: style,
                                     options: options { $0.trimStart = 0.25; $0.trimEnd = 0.75 })
        let xs = trimmed.drawnPositions.map(\.x)
        // From x = 1 to 3, with square caps reaching half the width past each cut.
        XCTAssertEqual(try XCTUnwrap(xs.min()), 0.9, accuracy: 1e-4)
        XCTAssertEqual(try XCTUnwrap(xs.max()), 3.1, accuracy: 1e-4)
    }

    func testDashesLeaveGaps() throws {
        let style = Stroke.Style(width: 0.1, join: .bevel, cap: .butt)
        let dashed = try tessellate(try line([[0, 0, 0], [4, 0, 0]]), style: style,
                                    options: options { $0.dashLength = 0.5; $0.gapLength = 0.5 })
        // Four dashes, each a quad of four triangles, from x = 0–0.5, 1–1.5, 2–2.5 and 3–3.5.
        XCTAssertEqual(dashed.drawn, 4 * 4)
        XCTAssertFalse(dashed.drawnPositions.contains { $0.x > 0.5 + 1e-4 && $0.x < 1 - 1e-4 })
        XCTAssertFalse(dashed.drawnPositions.contains { $0.x > 3.5 + 1e-4 })
    }

    func testEverySegmentDrawsAllItsDashes() throws {
        // Segments that start partway through the pattern: each dash end lands where rounding can
        // leave the cursor just short of the gap, which once ended a segment after its first dash.
        let style = Stroke.Style(width: 0.02, join: .bevel, cap: .butt)
        let positions = ContiguousArray((0 ..< 10).map { simd_float3(Float($0) * 0.37, 0, 0) })
        let dashed = try tessellate(try line(positions), style: style,
                                    options: options { $0.dashLength = 0.15; $0.gapLength = 0.1; $0.dashesPerSegment = 8 })
        let xs = dashed.drawnPositions.map(\.x)
        let lineLength: Float = 9 * 0.37
        for dash in 0 ..< Int(lineLength / 0.25)
        {
            let start = Float(dash) * 0.25
            XCTAssertTrue(xs.contains { $0 >= start - 1e-4 && $0 <= start + 0.15 + 1e-4 }, "dash \(dash) at \(start) is drawn")
        }
        XCTAssertFalse(xs.contains { $0.truncatingRemainder(dividingBy: 0.25) > 0.15 + 1e-3 && $0.truncatingRemainder(dividingBy: 0.25) < 0.25 - 1e-3 },
                       "nothing is drawn inside a gap")
    }

    func testLayerDepthRaisesLaterPoints() throws {
        let layered = try tessellate(try line([[0, 0, 0], [1, 0, 0], [2, 0, 0]]), style: Stroke.Style(width: 0.2, join: .bevel, cap: .butt),
                                     options: options { $0.layerDepth = 0.5 })
        for point in layered.drawnPositions {
            XCTAssertEqual(point.z, point.x / 2 * 0.5, accuracy: 1e-4)
        }
    }

    func testRevealHoldsTheTextureOnTheLineWhileStretchFitsTheTrim() throws {
        let points = try line([[0, 0, 0], [1, 0, 0], [2, 0, 0], [3, 0, 0], [4, 0, 0]])
        let style = Stroke.Style(width: 0.2, join: .bevel, cap: .butt)
        func uRange(_ mode: GPUStrokeTessellation.TextureMode) throws -> ClosedRange<Float> {
            let ribbons = try tessellate(points, style: style, options: options { $0.trimStart = 0.25; $0.trimEnd = 0.75; $0.textureMode = mode })
            let us = stride(from: 0, to: ribbons.positions.count, by: 3).flatMap { triangle -> [Float] in
                let a = simd_make_float3(ribbons.positions[triangle]), b = simd_make_float3(ribbons.positions[triangle + 1]), c = simd_make_float3(ribbons.positions[triangle + 2])
                return simd_length(simd_cross(b - a, c - a)) > 1e-8 ? (0 ..< 3).map { ribbons.texcoords[triangle + $0].x } : []
            }
            return try XCTUnwrap(us.min()) ... XCTUnwrap(us.max())
        }
        let stretched = try uRange(.stretch)
        XCTAssertEqual(stretched.lowerBound, 0, accuracy: 1e-4)
        XCTAssertEqual(stretched.upperBound, 1, accuracy: 1e-4)
        let revealed = try uRange(.reveal)
        XCTAssertEqual(revealed.lowerBound, 0.25, accuracy: 1e-4)
        XCTAssertEqual(revealed.upperBound, 0.75, accuracy: 1e-4)
    }

    func testTextureStretchesOverTheCapsTipToTip() throws {
        // As Stroke Geometry's: 0 at one cap's tip and 1 at the other's, the line's ends half a width in.
        let style = Stroke.Style(width: 0.2, join: .bevel, cap: .round, roundResolution: 8)
        let ribbons = try tessellate(try line([[0, 0, 0], [1, 0, 0], [2, 0, 0]]), style: style)
        var startTip: Float?, endTip: Float?, lineStart: [Float] = []
        let drawnIndices = stride(from: 0, to: ribbons.positions.count, by: 3).flatMap { triangle -> [Int] in
            let a = simd_make_float3(ribbons.positions[triangle]), b = simd_make_float3(ribbons.positions[triangle + 1]), c = simd_make_float3(ribbons.positions[triangle + 2])
            return simd_length(simd_cross(b - a, c - a)) > 1e-8 ? [triangle, triangle + 1, triangle + 2] : []
        }
        for index in drawnIndices {
            let x = ribbons.positions[index].x, u = ribbons.texcoords[index].x
            if abs(x + 0.1) < 1e-4 { startTip = u }
            if abs(x - 2.1) < 1e-4 { endTip = u }
            if abs(x) < 1e-6 { lineStart.append(u) }
        }
        XCTAssertEqual(try XCTUnwrap(startTip), 0, accuracy: 1e-4)
        XCTAssertEqual(try XCTUnwrap(endTip), 1, accuracy: 1e-4)
        XCTAssertFalse(lineStart.isEmpty)
        // At the line's start every cap and segment vertex carries the same u, a cap's reach in.
        XCTAssertTrue(lineStart.allSatisfy { abs($0 - 0.1 / 2.2) < 1e-4 }, "\(lineStart)")
    }

    func testRoundCapTextureMatchesStrokeGeometry() throws {
        // A stroke wider in the middle than at its ends, as Sigil's are: the texture's u on the line
        // and at the caps' tips must be what Stroke Geometry gives.
        let positions: ContiguousArray<simd_float3> = [[0, 0, 0], [1, 0, 0], [2, 0, 0], [3, 0, 0]]
        let sizes: ContiguousArray<Float> = [0.4, 1, 1, 0.6]
        let position = try PublishedAttribute.publishing(positions, scalar: .float32, components: 3, allocator: context.gpuAllocator)
        let size = try PublishedAttribute.publishing(sizes, scalar: .float32, components: 1, allocator: context.gpuAllocator)
        let points = try Points(attributes: [(.position, position), (.size, size)], bounds: Bounds(containing: positions))
        let style = Stroke.Style(width: 0.5, join: .round, cap: .round, roundResolution: 8)

        let gpu = try tessellate(points, style: style)
        var gpuU: [(simd_float3, Float)] = []
        for triangle in stride(from: 0, to: gpu.positions.count, by: 3) {
            let a = simd_make_float3(gpu.positions[triangle]), b = simd_make_float3(gpu.positions[triangle + 1]), c = simd_make_float3(gpu.positions[triangle + 2])
            guard simd_length(simd_cross(b - a, c - a)) > 1e-8 else { continue }
            for vertex in 0 ..< 3 { gpuU.append((simd_make_float3(gpu.positions[triangle + vertex]), gpu.texcoords[triangle + vertex].x)) }
        }

        let geometry = StrokeGeometry(context: context)
        geometry.update(strokes: try XCTUnwrap(Stroke.strokes(from: points, style: style, closesAll: false)))
        let positionAttribute = try XCTUnwrap(geometry.getAttribute(named: .position) as? InterleavedBufferAttribute)
        let texcoordAttribute = try XCTUnwrap(geometry.getAttribute(named: .texcoord) as? InterleavedBufferAttribute)
        let buffer = positionAttribute.parent
        let data = try XCTUnwrap(buffer.data)
        let cpuU: [(simd_float3, Float)] = (0 ..< buffer.count).map { index in
            let vertex = data.advanced(by: index * buffer.stride)
            return (vertex.load(fromByteOffset: positionAttribute.offset, as: simd_float3.self),
                    vertex.load(fromByteOffset: texcoordAttribute.offset, as: simd_float2.self).x)
        }

        // The cap tips (half the end's width past it) and every point on the line itself.
        let probes: [simd_float3] = [[-0.1, 0, 0], [0, 0, 0], [1, 0, 0], [2, 0, 0], [3, 0, 0], [3.15, 0, 0]]
        for probe in probes {
            let cpu = cpuU.filter { simd_distance($0.0, probe) < 1e-4 }.map(\.1)
            let gpuValues = gpuU.filter { simd_distance($0.0, probe) < 1e-4 }.map(\.1)
            XCTAssertFalse(cpu.isEmpty, "Stroke Geometry has a vertex at \(probe)")
            XCTAssertFalse(gpuValues.isEmpty, "the GPU has a vertex at \(probe)")
            guard let expected = cpu.first else { continue }
            XCTAssertTrue(gpuValues.allSatisfy { abs($0 - expected) < 1e-3 }, "u at \(probe): GPU \(gpuValues), Stroke Geometry \(cpu)")
        }
    }

    // MARK: - Agreement with Stroke Geometry

    /// Every drawn vertex's position and texture coordinate.
    private func drawnTexcoords(_ ribbons: Ribbons) -> [(position: simd_float3, texcoord: simd_float2)] {
        stride(from: 0, to: ribbons.positions.count, by: 3).flatMap { triangle -> [(position: simd_float3, texcoord: simd_float2)] in
            let a = simd_make_float3(ribbons.positions[triangle]), b = simd_make_float3(ribbons.positions[triangle + 1]), c = simd_make_float3(ribbons.positions[triangle + 2])
            guard simd_length(simd_cross(b - a, c - a)) > 1e-8 else { return [] }
            return (0 ..< 3).map { (simd_make_float3(ribbons.positions[triangle + $0]), ribbons.texcoords[triangle + $0]) }
        }
    }

    /// Stroke Geometry's vertices, positions and texture coordinates, for `points`.
    private func strokeGeometryTexcoords(_ points: Points, style: Stroke.Style) throws -> [(position: simd_float3, texcoord: simd_float2)] {
        let geometry = StrokeGeometry(context: context)
        geometry.update(strokes: try XCTUnwrap(Stroke.strokes(from: points, style: style, closesAll: false)))
        let positionAttribute = try XCTUnwrap(geometry.getAttribute(named: .position) as? InterleavedBufferAttribute)
        let texcoordAttribute = try XCTUnwrap(geometry.getAttribute(named: .texcoord) as? InterleavedBufferAttribute)
        let buffer = positionAttribute.parent
        let data = try XCTUnwrap(buffer.data)
        return (0 ..< buffer.count).map { index in
            let vertex = data.advanced(by: index * buffer.stride)
            return (vertex.load(fromByteOffset: positionAttribute.offset, as: simd_float3.self),
                    vertex.load(fromByteOffset: texcoordAttribute.offset, as: simd_float2.self))
        }
    }

    /// Where the GPU and Stroke Geometry disagree for `points`: texture coordinates at every place
    /// both put a vertex, and how far the drawing reaches. Places only one has a vertex, such as
    /// Stroke Geometry's ribs along a gentle curve's bisector, are the tessellators' own choices.
    private func disagreements(_ points: Points, style: Stroke.Style, extentTolerance: Float) throws -> [String] {
        let gpu = drawnTexcoords(try tessellate(points, style: style))
        let cpu = try strokeGeometryTexcoords(points, style: style)
        var found: [String] = []
        if gpu.isEmpty || cpu.isEmpty { return ["GPU drew \(gpu.count) vertices, Stroke Geometry \(cpu.count)"] }

        func extent(_ vertices: [(position: simd_float3, texcoord: simd_float2)]) -> (simd_float3, simd_float3) {
            vertices.reduce((simd_float3(repeating: .infinity), simd_float3(repeating: -.infinity))) { (simd_min($0.0, $1.position), simd_max($0.1, $1.position)) }
        }
        let (gpuLow, gpuHigh) = extent(gpu)
        let (cpuLow, cpuHigh) = extent(cpu)
        if simd_reduce_max(simd_abs(gpuLow - cpuLow)) > extentTolerance || simd_reduce_max(simd_abs(gpuHigh - cpuHigh)) > extentTolerance {
            found.append("reach: GPU \(gpuLow)…\(gpuHigh), Stroke Geometry \(cpuLow)…\(cpuHigh)")
        }

        // Each place either has a vertex, with the texture coordinates it has there.
        var places: [(position: simd_float3, gpu: [simd_float2], cpu: [simd_float2])] = []
        func add(_ position: simd_float3, _ texcoord: simd_float2, gpu isGPU: Bool) {
            if let index = places.firstIndex(where: { simd_distance($0.position, position) < 1e-4 }) {
                if isGPU { places[index].gpu.append(texcoord) } else { places[index].cpu.append(texcoord) }
            } else {
                places.append((position, isGPU ? [texcoord] : [], isGPU ? [] : [texcoord]))
            }
        }
        for vertex in gpu { add(vertex.position, vertex.texcoord, gpu: true) }
        for vertex in cpu { add(vertex.position, vertex.texcoord, gpu: false) }
        func near(_ texcoord: simd_float2, _ others: [simd_float2]) -> Bool {
            others.contains { simd_reduce_max(simd_abs($0 - texcoord)) < 1e-3 }
        }
        for place in places where !place.gpu.isEmpty && !place.cpu.isEmpty {
            let gpuOnly = place.gpu.filter { !near($0, place.cpu) }
            let cpuOnly = place.cpu.filter { !near($0, place.gpu) }
            if !gpuOnly.isEmpty || !cpuOnly.isEmpty {
                let unique = { (values: [simd_float2]) in values.reduce(into: [simd_float2]()) { if !near($1, $0) { $0.append($1) } } }
                found.append("uv at \(place.position): GPU \(unique(place.gpu)), Stroke Geometry \(unique(place.cpu))")
            }
        }
        return found
    }

    /// Points with sizes, stroke by stroke, from `strokes`: each a list of (position, size) and whether
    /// it closes. Each stroke's first point starts it, and a closed one of three or more points repeats
    /// its first point last, which is what closes it.
    private func sizedStrips(_ strokes: [(points: [(simd_float3, Float)], closed: Bool)]) throws -> Points {
        var positions = ContiguousArray<simd_float3>()
        var sizes = ContiguousArray<Float>()
        var starts = ContiguousArray<UInt8>()
        for stroke in strokes {
            var strokePoints = stroke.points
            if stroke.closed, strokePoints.count >= 3, let first = strokePoints.first { strokePoints.append(first) }
            for (index, (position, size)) in strokePoints.enumerated() {
                positions.append(position)
                sizes.append(size)
                starts.append(index == 0 ? 1 : 0)
            }
        }
        let position = try PublishedAttribute.publishing(positions, scalar: .float32, components: 3, allocator: context.gpuAllocator)
        let size = try PublishedAttribute.publishing(sizes, scalar: .float32, components: 1, allocator: context.gpuAllocator)
        let strokeStart = try PublishedAttribute.publishing(starts, scalar: .uint8, components: 1, allocator: context.gpuAllocator)
        return try Points(attributes: [(.position, position), (.size, size), (.strokeStart, strokeStart)], bounds: Bounds(containing: positions))
    }

    /// A stroke tapered toward both ends, as Sigil's are, subdivided into `count` points along an arc
    /// turning `turn` radians (0 for straight).
    private func taperedStroke(count: Int, length: Float, turn: Float, origin: simd_float3 = .zero) -> [(simd_float3, Float)] {
        (0 ..< count).map { index in
            let along = Float(index) / Float(count - 1)
            let position: simd_float3
            if turn == 0 {
                position = origin + [along * length, 0, 0]
            } else {
                let radius = length / turn
                let angle = along * turn
                position = origin + [radius * sin(angle), radius * (1 - cos(angle)), 0]
            }
            return (position, 0.05 + 0.95 * sin(.pi * along))
        }
    }

    func testCurvesCoverTheirWholeWidthTrimmedOrNot() throws {
        // A wavy line turning gently and sharply, and a closed circle, in the xy plane: across the
        // width at every point and between points, inside the visible part, some triangle covers it.
        let wave = ContiguousArray<simd_float3>((0 ..< 60).map { index in
            let x = Float(index) * 0.08
            return [x, 0.6 * sin(x * 2.3) + 0.25 * sin(x * 7.1), 0]
        })
        let circle = ContiguousArray<simd_float3>((0 ..< 40).map { index in
            let angle = Float(index) / 40 * 2 * .pi
            return [cos(angle), sin(angle), 0]
        })
        let halfWidth: Float = 0.1
        var report: [String] = []
        for (shapeName, positions, closed) in [("wave", wave, false), ("circle", circle, true)] {
            for (trimName, trimStart, trimEnd) in [("untrimmed", Float(0), Float(1)), ("trimmed", Float(0.1), Float(0.9))] {
                for join in [Stroke.Join.round, .miter, .bevel] {
                    let label = "\(shapeName), \(trimName), \(join) join"
                    let ribbons = try tessellate(try line(positions), style: Stroke.Style(width: 2 * halfWidth, join: join, cap: .butt),
                                                 options: options { $0.closesAll = closed; $0.trimStart = trimStart; $0.trimEnd = trimEnd })
                    let triangles = stride(from: 0, to: ribbons.positions.count, by: 3).map { triangle in
                        (0 ..< 3).map { simd_float2(ribbons.positions[triangle + $0].x, ribbons.positions[triangle + $0].y) }
                    }
                    func covered(_ point: simd_float2) -> Bool {
                        triangles.contains { corners in
                            let (a, b, c) = (corners[0], corners[1], corners[2])
                            let area = (b.x - a.x) * (c.y - a.y) - (c.x - a.x) * (b.y - a.y)
                            guard abs(area) > 1e-10 else { return false }
                            let u = ((b.x - point.x) * (c.y - point.y) - (c.x - point.x) * (b.y - point.y)) / area
                            let v = ((c.x - point.x) * (a.y - point.y) - (a.x - point.x) * (c.y - point.y)) / area
                            return u >= -1e-4 && v >= -1e-4 && 1 - u - v >= -1e-4
                        }
                    }
                    // Distances along the line, and its visible part, kept clear of the cut ends.
                    let count = positions.count
                    let segmentCount = closed ? count : count - 1
                    var along = [Float](repeating: 0, count: count + 1)
                    for index in 0 ..< segmentCount {
                        along[index + 1] = along[index] + simd_distance(positions[index], positions[(index + 1) % count])
                    }
                    let length = along[segmentCount]
                    let visible = (trimStart * length + 3 * halfWidth) ... (trimEnd * length - 3 * halfWidth)
                    var missing: [String] = []
                    for index in 0 ..< segmentCount {
                        let a = simd_make_float2(positions[index]), b = simd_make_float2(positions[(index + 1) % count])
                        let direction = simd_normalize(b - a)
                        let side = simd_float2(-direction.y, direction.x)
                        // Between points, across the segment.
                        if visible.contains((along[index] + along[index + 1]) / 2) {
                            for fraction in [Float(-0.85), -0.5, 0.5, 0.85] where !covered((a + b) / 2 + side * halfWidth * fraction) {
                                missing.append("between points \(index) and \(index + 1), \(fraction) across")
                            }
                        }
                        // At the point, across the bisector of the segments meeting there.
                        guard closed || index > 0, visible.contains(along[index]) else { continue }
                        let previous = simd_make_float2(positions[(index + count - 1) % count])
                        let directionIn = simd_normalize(a - previous)
                        let bisector = simd_normalize(simd_float2(-directionIn.y, directionIn.x) + side)
                        for fraction in [Float(-0.85), -0.5, 0.5, 0.85] where !covered(a + bisector * halfWidth * fraction) {
                            missing.append("at point \(index), \(fraction) across")
                        }
                    }
                    report += missing.prefix(6).map { "\(label): uncovered \($0)" }
                    if missing.count > 6 { report.append("\(label): …and \(missing.count - 6) more") }
                }
            }
        }
        XCTAssertTrue(report.isEmpty, "\n" + report.joined(separator: "\n"))
    }

    func testAGentleCurveSharesRibsAsStrokeGeometryDoes() throws {
        // An arc turning 6° a point: under Stroke Geometry's 15°, so segments share a rib along each
        // bisector and no join is drawn, and the texture runs on unbroken. A sharp corner still joins.
        let count = 16
        let arc = ContiguousArray<simd_float3>((0 ..< count).map { index in
            let angle = Float(index) * 6 * .pi / 180
            return [2 * sin(angle), 2 * (1 - cos(angle)), 0]
        })
        let style = Stroke.Style(width: 0.3, join: .round, cap: .butt, roundResolution: 10)
        let ribbons = try tessellate(try line(arc), style: style)
        XCTAssertEqual(ribbons.drawn, (count - 1) * 4, "segments only: no joins on a gentle curve")

        // Every rib Stroke Geometry makes at an inner point is one the GPU makes too, with the same u and v.
        let gpu = drawnTexcoords(ribbons)
        let cpu = try strokeGeometryTexcoords(try line(arc), style: style)
        for index in 1 ..< count - 1 {
            for vertex in cpu where simd_distance(vertex.position, arc[index]) > 0.1 && simd_distance(vertex.position, arc[index]) < 0.2 {
                let match = gpu.first { simd_distance($0.position, vertex.position) < 1e-4 }
                XCTAssertNotNil(match, "point \(index): the rib at \(vertex.position)")
                if let match { XCTAssertLessThan(simd_reduce_max(simd_abs(match.texcoord - vertex.texcoord)), 1e-3, "point \(index)") }
            }
        }

        let corner = try tessellate(try line([[0, 0, 0], [1, 0, 0], [1, 1, 0]]), style: style)
        XCTAssertEqual(corner.drawn, 2 * 4 + 10, "a right angle still draws its round join")
    }

    func testEveryTextureModeAgreesWithStrokeGeometry() throws {
        // Two tapered strokes with round caps, textured as Points to Line Geometry's CPU path does:
        // revealing with nothing cut is stretching, and the whole path gives each stroke its share
        // by length (StrokeGeometryNode.spanningTexture), caps included in each share.
        let first = taperedStroke(count: 12, length: 3, turn: 0)
        let second = taperedStroke(count: 16, length: 2, turn: 1.2, origin: [0, 2, 0])
        let points = try sizedStrips([(first, false), (second, false)])
        let style = Stroke.Style(width: 0.5, join: .round, cap: .round, roundResolution: 8)
        var report: [String] = []
        for mode in [GPUStrokeTessellation.TextureMode.stretch, .reveal] {
            for span in [GPUStrokeTessellation.TextureSpan.eachPiece, .wholePath] {
                let label = "\(mode), \(span)"
                let gpu = drawnTexcoords(try tessellate(points, style: style, options: options { $0.textureMode = mode; $0.textureSpan = span }))

                var strokes = try XCTUnwrap(Stroke.strokes(from: points, style: style, closesAll: false))
                if span == .wholePath {
                    let all = strokes.reduce(Float(0)) { $0 + $1.totalLength }
                    var walked: Float = 0
                    for index in strokes.indices {
                        let start = walked
                        walked += strokes[index].totalLength
                        strokes[index].textureRange = [start / all, walked / all]
                    }
                }
                let geometry = StrokeGeometry(context: context)
                geometry.update(strokes: strokes)
                let positionAttribute = try XCTUnwrap(geometry.getAttribute(named: .position) as? InterleavedBufferAttribute)
                let texcoordAttribute = try XCTUnwrap(geometry.getAttribute(named: .texcoord) as? InterleavedBufferAttribute)
                let data = try XCTUnwrap(positionAttribute.parent.data)
                let cpu: [(position: simd_float3, texcoord: simd_float2)] = (0 ..< positionAttribute.parent.count).map { index in
                    let vertex = data.advanced(by: index * positionAttribute.parent.stride)
                    return (vertex.load(fromByteOffset: positionAttribute.offset, as: simd_float3.self),
                            vertex.load(fromByteOffset: texcoordAttribute.offset, as: simd_float2.self))
                }

                // u on the line at every point, and at each stroke's cap tips, half the end's width out.
                var probes = (first + second).map(\.0)
                for stroke in [first, second] {
                    let start = stroke[0], next = stroke[1], end = stroke[stroke.count - 1], before = stroke[stroke.count - 2]
                    probes.append(start.0 + simd_normalize(start.0 - next.0) * 0.25 * start.1)
                    probes.append(end.0 + simd_normalize(end.0 - before.0) * 0.25 * end.1)
                }
                for probe in probes {
                    let gpuU = gpu.filter { abs($0.texcoord.y - 0.5) < 1e-3 && simd_distance($0.position, probe) < 1e-4 }.map(\.texcoord.x)
                    let cpuU = cpu.filter { abs($0.texcoord.y - 0.5) < 1e-3 && simd_distance($0.position, probe) < 1e-4 }.map(\.texcoord.x)
                    guard let expected = cpuU.first, !gpuU.isEmpty else { continue }
                    if !gpuU.allSatisfy({ abs($0 - expected) < 1e-3 }) {
                        report.append("\(label): u at \(probe): GPU \(gpuU.prefix(4)), Stroke Geometry \(cpuU.prefix(4))")
                    }
                }
            }
        }
        XCTAssertTrue(report.isEmpty, "\n" + report.joined(separator: "\n"))
    }

    func testEveryStrokeAgreesWithStrokeGeometry() throws {
        let straight = taperedStroke(count: 12, length: 3, turn: 0)
        let curve = taperedStroke(count: 40, length: 4, turn: 2.2)
        var repeatedStart = straight
        repeatedStart.insert((straight[0].0, 0.6), at: 1)
        repeatedStart.insert((straight[0].0, 0.9), at: 2)
        var repeatedEnd = straight
        repeatedEnd.append((straight[straight.count - 1].0, 0.7))
        var repeatedMiddle = straight
        repeatedMiddle.insert((straight[5].0, 0.3), at: 6)
        // Wandering within half a width of each end, as a hand does where a drawn line starts and stops.
        // Full width there, so the wandering falls within the ends' reach.
        var jitteryEnds = straight.map { ($0.0, Float(1)) }
        jitteryEnds.insert((straight[0].0 + [0.02, 0.06, 0], 1), at: 1)
        jitteryEnds.insert((straight[0].0 + [-0.03, 0.03, 0], 1), at: 2)
        jitteryEnds.append((straight[straight.count - 1].0 + [0.03, -0.05, 0], 1))
        let circle: [(simd_float3, Float)] = (0 ..< 32).map { index in
            let angle = Float(index) / 32 * 2 * .pi
            return (simd_float3(cos(angle), sin(angle), 0) * 1.5 + [6, 0, 0], 0.8)
        }
        let scenarios: [(name: String, strokes: [(points: [(simd_float3, Float)], closed: Bool)], curved: Bool)] = [
            ("straight, tapered", [(straight, false)], false),
            ("curved, tapered", [(curve, false)], true),
            ("repeated points at the start", [(repeatedStart, false)], false),
            ("repeated point at the end", [(repeatedEnd, false)], false),
            ("repeated point in the middle", [(repeatedMiddle, false)], false),
            ("jitter at both ends", [(jitteryEnds, false)], true),
            ("closed circle", [(circle, true)], true),
            ("several strips", [(straight, false), (taperedStroke(count: 20, length: 3, turn: 1.4, origin: [0, 2, 0]), false), (circle, true)], true),
        ]
        var report: [String] = []
        for scenario in scenarios {
            let points = try sizedStrips(scenario.strokes)
            for cap in [Stroke.Cap.butt, .square, .round] {
                for join in [Stroke.Join.round, .bevel] {
                    let style = Stroke.Style(width: 0.5, join: join, cap: cap, roundResolution: 8)
                    // Curves let a tessellator reach past a join differently by design; straight lines must agree exactly.
                    let found = try disagreements(points, style: style, extentTolerance: scenario.curved ? 0.02 : 1e-4)
                    report += found.prefix(6).map { "\(scenario.name), \(cap) cap, \(join) join: \($0)" }
                    if found.count > 6 { report.append("\(scenario.name), \(cap) cap, \(join) join: …and \(found.count - 6) more") }
                }
            }
        }
        XCTAssertTrue(report.isEmpty, "\n" + report.joined(separator: "\n"))
    }

    /// A drawn line's first and last few points wander where the hand starts and stops. Points
    /// within an end's half width along the line fold into that end, so its cap faces the way the
    /// line runs rather than back on itself, on both tessellators.
    func testJitterAtTheEndsFoldsIntoTheCaps() throws {
        let jittery = try line([[0, 0, 0], [0, 0.1, 0], [-0.05, 0.05, 0], [0.5, 0, 0], [1.5, 0, 0], [2.5, 0, 0],
                                [3, 0, 0], [3.04, 0.08, 0], [3, -0.06, 0]])
        let style = Stroke.Style(width: 0.5, join: .round, cap: .round, roundResolution: 8)
        let gpu = try tessellate(jittery, style: style).drawnPositions
        let cpu = try cpuRibbon(jittery, style: style).positions
        // The ends never fold, so the line runs from its first point to its last, (3, -0.06), coming
        // from the last unfolded point, (2.5, 0): its end cap points that way, not back on itself.
        let end = simd_float3(3, -0.06, 0)
        let endDirection = simd_normalize(end - simd_float3(2.5, 0, 0))
        for (name, positions) in [("GPU", gpu), ("Stroke Geometry", cpu)] {
            XCTAssertFalse(positions.isEmpty, name)
            let low = positions.reduce(simd_float3(repeating: .infinity)) { simd_min($0, $1) }
            let high = positions.reduce(simd_float3(repeating: -.infinity)) { simd_max($0, $1) }
            // The start cap faces back along +x from (0, 0); the folded points draw nothing.
            XCTAssertEqual(low.x, -0.25, accuracy: 1e-4, name)
            XCTAssertLessThanOrEqual(high.y, 0.25 + 1e-4, name)
            // The end cap's tip is half a width on along the line's last direction.
            XCTAssertEqual(high.x, end.x + 0.25 * endDirection.x, accuracy: 1e-4, name)
            XCTAssertGreaterThanOrEqual(low.y, end.y - 0.25 - 1e-4, name)
        }
    }

    func testARoundJoinThatDoublesBackTurnsAHalfCircle() throws {
        let style = Stroke.Style(width: 0.2, join: .round, cap: .butt, roundResolution: 8)
        let reversal = try tessellate(try line([[0, 0, 0], [1, 0, 0], [0, 0, 0]]), style: style)
        // Two segments, and a round join of 8 that bulges forward past x = 1.
        XCTAssertEqual(reversal.drawn, 2 * 4 + 8)
        XCTAssertEqual(try XCTUnwrap(reversal.drawnPositions.map(\.x).max()), 1.1, accuracy: 1e-4)
    }

    func testDashesTooShortToSeeDrawASolidLine() throws {
        let style = Stroke.Style(width: 0.1, join: .bevel, cap: .butt)
        let tiny = try tessellate(try line([[0, 0, 0], [4, 0, 0]]), style: style,
                                  options: options { $0.dashLength = 1e-7; $0.gapLength = 1e-7; $0.dashesPerSegment = 64 })
        XCTAssertEqual(tiny.drawn, 4)
        let xs = tiny.drawnPositions.map(\.x)
        XCTAssertEqual(try XCTUnwrap(xs.min()), 0, accuracy: 1e-4)
        XCTAssertEqual(try XCTUnwrap(xs.max()), 4, accuracy: 1e-4)
    }

    func testDashesFarAlongALongLineStillFinish() throws {
        // Far from the origin a float can't step by a dash this short: the kernel must still end.
        let style = Stroke.Style(width: 0.1, join: .bevel, cap: .butt)
        let far = try tessellate(try line([[0, 0, 0], [100_000, 0, 0], [100_001, 0, 0]]), style: style,
                                 options: options { $0.dashLength = 0.001; $0.gapLength = 0.001 })
        XCTAssertGreaterThan(far.drawn, 0)
    }

    func testValuesThatArentFiniteAreSanitized() throws {
        let points = try line([[0, 0, 0], [1, 0, 0]])
        let commandBuffer = try XCTUnwrap(context.device.makeCommandQueue()?.makeCommandBuffer())
        XCTAssertNil(try GPUStrokeTessellation.encode(points: points, style: Stroke.Style(width: .nan), options: .plain, pipelines: pipelines,
                                                      commandBuffer: commandBuffer, allocator: context.gpuAllocator))
        let wild = try tessellate(points, style: Stroke.Style(width: 0.2, join: .bevel, cap: .butt, miterLimit: .infinity, up: [0, 0, 0]),
                                  options: options { $0.bend = .nan; $0.trimStart = -.infinity; $0.trimEnd = .nan; $0.dashOffset = .infinity })
        XCTAssertEqual(wild.drawn, 4)
    }

    func testTooManyVerticesIsAnError() throws {
        // Past the 32-bit vertex count on any device, so it throws whatever the device's memory.
        let points = try line(ContiguousArray((0 ..< 200_000).map { simd_float3(Float($0), 0, 0) }))
        let commandBuffer = try XCTUnwrap(context.device.makeCommandQueue()?.makeCommandBuffer())
        let style = Stroke.Style(width: 0.1, cap: .round, roundResolution: 64)
        let dashed = options { $0.dashLength = 0.1; $0.gapLength = 0.1; $0.dashesPerSegment = 64 }
        XCTAssertGreaterThan(GPUStrokeTessellation.maximumTriangles(pointCount: points.count, stripCount: 1, style: style, options: dashed) * 3,
                             GPUStrokeTessellation.maximumVertexCount(device: context.device))
        XCTAssertThrowsError(try GPUStrokeTessellation.encode(points: points, style: style,
                                                              options: dashed,
                                                              pipelines: pipelines, commandBuffer: commandBuffer, allocator: context.gpuAllocator)) {
            guard case .tooManyVertices = $0 as? GPUStrokeTessellation.TessellationError else {
                return XCTFail("\($0) is too many vertices")
            }
        }
    }

    // MARK: - Facing

    /// A straight line along x, its points facing `name`'s values.
    private func line(facing name: AttributeName, _ attribute: PublishedAttribute) throws -> Points {
        let positions: ContiguousArray<simd_float3> = [[0, 0, 0], [1, 0, 0], [2, 0, 0]]
        let position = try PublishedAttribute.publishing(positions, scalar: .float32, components: 3, allocator: context.gpuAllocator)
        return try Points(attributes: [(.position, position), (name, attribute)], bounds: Bounds(containing: positions))
    }

    /// The ribbon Stroke Geometry's tessellator makes of `points`.
    private func cpuRibbon(_ points: Points, style: Stroke.Style) throws -> (positions: [simd_float3], normals: [simd_float3]) {
        let geometry = StrokeGeometry(context: context)
        geometry.update(strokes: try XCTUnwrap(Stroke.strokes(from: points, style: style, closesAll: false)))
        func read(_ name: AttributeName) throws -> [simd_float3] {
            let attribute = try XCTUnwrap(geometry.getAttribute(named: name) as? InterleavedBufferAttribute)
            let buffer = attribute.parent
            let data = try XCTUnwrap(buffer.data)
            return (0 ..< buffer.count).map { data.advanced(by: $0 * buffer.stride).load(fromByteOffset: attribute.offset, as: simd_float3.self) }
        }
        return (try read(.position), try read(.normal))
    }

    /// Both tessellators lay the ribbon across z, facing +y, for a line along x.
    private func assertFacesY(_ points: Points, file: StaticString = #filePath, line: UInt = #line) throws {
        let style = Stroke.Style(width: 0.2, join: .bevel, cap: .butt)
        let gpu = try tessellate(points, style: style)
        XCTAssertGreaterThan(gpu.drawn, 0, file: file, line: line)
        XCTAssertTrue(gpu.drawnPositions.allSatisfy { abs($0.y) < 1e-5 }, "GPU ribbon lies flat in xz", file: file, line: line)
        XCTAssertTrue(gpu.drawnPositions.contains { abs($0.z) > 0.09 }, "GPU ribbon spreads across z", file: file, line: line)
        XCTAssertTrue(gpu.normals.allSatisfy { simd_distance(simd_make_float3($0), [0, 1, 0]) < 1e-4 }, "GPU faces +y", file: file, line: line)

        let cpu = try cpuRibbon(points, style: style)
        XCTAssertFalse(cpu.positions.isEmpty, file: file, line: line)
        XCTAssertTrue(cpu.positions.allSatisfy { abs($0.y) < 1e-5 }, "CPU ribbon lies flat in xz", file: file, line: line)
        XCTAssertTrue(cpu.positions.contains { abs($0.z) > 0.09 }, "CPU ribbon spreads across z", file: file, line: line)
        XCTAssertTrue(cpu.normals.allSatisfy { simd_distance($0, [0, 1, 0]) < 1e-4 }, "CPU faces +y", file: file, line: line)
    }

    func testEachPointsNormalIsTheWayItsRibbonFaces() throws {
        let normals = ContiguousArray<simd_float3>(repeating: [0, 1, 0], count: 3)
        try assertFacesY(try line(facing: .normal, try PublishedAttribute.publishing(normals, scalar: .float32, components: 3,
                                                                                       allocator: context.gpuAllocator)))
    }

    func testEachPointsRotationTurnsUpToTheWayItsRibbonFaces() throws {
        // A quarter turn about x takes the default up, +z, to +y.
        let quarterTurn = simd_quatf(angle: -.pi / 2, axis: [1, 0, 0]).vector
        let rotations = ContiguousArray<simd_float4>(repeating: quarterTurn, count: 3)
        try assertFacesY(try line(facing: .rotation, try PublishedAttribute.publishing(rotations, scalar: .float32, components: 4,
                                                                                         allocator: context.gpuAllocator)))
    }

    func testNormalsThatTurnAlongTheLineTwistTheRibbon() throws {
        let normals: ContiguousArray<simd_float3> = [[0, 0, 1], simd_normalize([0, 1, 1]), [0, 1, 0]]
        let points = try line(facing: .normal, try PublishedAttribute.publishing(normals, scalar: .float32, components: 3,
                                                                                  allocator: context.gpuAllocator))
        let style = Stroke.Style(width: 0.2, join: .bevel, cap: .butt)
        let gpu = try tessellate(points, style: style).drawnPositions
        let cpu = try cpuRibbon(points, style: style).positions
        for (label, positions) in [("GPU", gpu), ("CPU", cpu)] {
            // Facing +z at the start, the ribbon spreads across y there; facing +y at the end, across z.
            XCTAssertTrue(positions.contains { $0.x < 0.5 && abs($0.y) > 0.05 }, label)
            XCTAssertTrue(positions.contains { $0.x > 1.5 && abs($0.z) > 0.05 }, label)
        }
    }

    /// Points at `positions`, each facing its normal.
    private func points(_ positions: ContiguousArray<simd_float3>, facing normals: ContiguousArray<simd_float3>) throws -> Points {
        let position = try PublishedAttribute.publishing(positions, scalar: .float32, components: 3, allocator: context.gpuAllocator)
        let normal = try PublishedAttribute.publishing(normals, scalar: .float32, components: 3, allocator: context.gpuAllocator)
        return try Points(attributes: [(.position, position), (.normal, normal)], bounds: Bounds(containing: positions))
    }

    func testPiecesThatShareAnEdgeShareItsVerticesExactly() throws {
        // A twisting, widening arc with every join and cap: segments, joins and caps all meet.
        let count = 24
        let positions = ContiguousArray<simd_float3>((0 ..< count).map { index in
            let angle = Float(index) / Float(count - 1) * .pi * 1.3
            return [cos(angle) * 3.7, sin(angle) * 3.7, Float(index) * 0.013]
        })
        let normals = ContiguousArray<simd_float3>((0 ..< count).map { index in
            let twist = Float(index) / Float(count - 1) * .pi * 0.4
            return simd_normalize([0, sin(twist), cos(twist)])
        })
        let sizes = ContiguousArray<Float>((0 ..< count).map { 1 + Float($0) * 0.037 })
        let base = try points(positions, facing: normals)
        let size = try PublishedAttribute.publishing(sizes, scalar: .float32, components: 1, allocator: context.gpuAllocator)
        let arc = try Points(attributes: base.attributes.map { ($0.key, $0.attribute) } + [(.size, size)], bounds: Bounds(containing: positions))
        for join in [Stroke.Join.round, .miter, .bevel] {
            for cap in [Stroke.Cap.round, .square] {
                let label = "\(join) join, \(cap) cap"
                let drawn = try tessellate(arc, style: Stroke.Style(width: 0.31, join: join, cap: cap)).drawnPositions
                XCTAssertFalse(drawn.isEmpty, label)
                // Vertices that nearly meet must meet exactly, or a crack opens between their triangles.
                var nearMisses = 0
                for first in drawn.indices {
                    for second in drawn.indices where second > first {
                        let distance = simd_distance(drawn[first], drawn[second])
                        if distance > 0, distance < 1e-5 { nearMisses += 1 }
                    }
                }
                XCTAssertEqual(nearMisses, 0, label)
                // No vertex sits partway along another triangle's edge (a T-junction): the
                // rasterizer's no-gaps rule covers only edges whose ends both triangles share.
                var vertices: [simd_float3] = []
                for vertex in drawn where !vertices.contains(vertex) { vertices.append(vertex) }
                var tJunctions = 0
                for triangle in stride(from: 0, to: drawn.count, by: 3) {
                    for (a, b) in [(drawn[triangle], drawn[triangle + 1]), (drawn[triangle + 1], drawn[triangle + 2]), (drawn[triangle + 2], drawn[triangle])] {
                        let edge = b - a
                        let lengthSquared = simd_length_squared(edge)
                        guard lengthSquared > 1e-12 else { continue }
                        for vertex in vertices where vertex != a && vertex != b {
                            let along = simd_dot(vertex - a, edge) / lengthSquared
                            guard along > 1e-4, along < 1 - 1e-4 else { continue }
                            if simd_distance(vertex, a + edge * along) < 1e-5 { tJunctions += 1 }
                        }
                    }
                }
                XCTAssertEqual(tJunctions, 0, label)
            }
        }
    }

    func testAFarTwistStaysOneRibbonFacingItsWay() throws {
        // One segment whose ends face 170° apart: drawn in four sections, each wound the way it
        // faces, so none folds over or faces away from the rest.
        let far = simd_quatf(angle: 170 * .pi / 180, axis: [1, 0, 0]).act([0, 0, 1])
        let twisted = try points([[0, 0, 0], [1, 0, 0]], facing: [[0, 0, 1], far])
        let ribbons = try tessellate(twisted, style: Stroke.Style(width: 0.2, join: .round, cap: .butt))
        XCTAssertEqual(ribbons.drawn, 4 * 4)
        for triangle in stride(from: 0, to: ribbons.positions.count, by: 3) {
            let a = simd_make_float3(ribbons.positions[triangle]), b = simd_make_float3(ribbons.positions[triangle + 1]), c = simd_make_float3(ribbons.positions[triangle + 2])
            let facing = simd_cross(b - a, c - a)
            guard simd_length(facing) > 1e-8 else { continue }
            let normals = (0 ..< 3).map { simd_make_float3(ribbons.normals[triangle + $0]) }
            XCTAssertGreaterThan(simd_dot(facing, normals[0] + normals[1] + normals[2]), 0, "triangle \(triangle / 3) faces the way the ribbon does there")
        }
        // The edge turns smoothly: across the segment it reaches every side between its ends.
        let edgeAngles = ribbons.drawnPositions.filter { simd_length(simd_make_float2($0.y, $0.z)) > 0.09 }
            .map { atan2($0.z, $0.y) }
        XCTAssertGreaterThanOrEqual(Set(edgeAngles.map { Int(($0 * 180 / .pi).rounded()) }).count, 8, "edges at several angles, not two")
    }

    func testATwistAloneLeavesNoGapAtThePointItTurnsAt() throws {
        // Straight along x, turning from facing +z to facing +y; the middle point faces between.
        let middle = simd_normalize(simd_float3(0, 1, 1))
        let twisted = try points([[0, 0, 0], [1, 0, 0], [2, 0, 0]], facing: [[0, 0, 1], middle, [0, 1, 0]])
        let style = Stroke.Style(width: 0.2, join: .round, cap: .butt)
        let gpu = try tessellate(twisted, style: style)
        let cpu = try cpuRibbon(twisted, style: style)
        let gpuMiddle = zip(gpu.positions, gpu.normals).filter { abs($0.0.x - 1) < 1e-5 }.map { (simd_make_float3($0.0), simd_make_float3($0.1)) }
        let cpuMiddle = zip(cpu.positions, cpu.normals).filter { abs($0.0.x - 1) < 1e-5 }
        for (label, vertices) in [("GPU", gpuMiddle), ("CPU", cpuMiddle)] {
            XCTAssertFalse(vertices.isEmpty, label)
            // Both segments end on one rib, across the middle point's own facing, so nothing opens between them.
            XCTAssertTrue(vertices.allSatisfy { abs(simd_dot($0.0, middle)) < 1e-4 }, "\(label) segments meet on one rib")
            XCTAssertTrue(vertices.allSatisfy { simd_distance($0.1, middle) < 1e-3 }, "\(label) faces the middle point's way there")
        }
    }

    func testARoundJoinLiesFlatAcrossItsPointsFacing() throws {
        // A turn in xy whose corner faces a tilt neither segment runs across, between ends facing +z.
        let corner = simd_float3(1, 0, 0)
        let cornerUp = simd_normalize(simd_float3(1, 1, 2))
        let turning = try points([[0, 0, 0], corner, [1, 1, 0]], facing: [[0, 0, 1], cornerUp, [0, 0, 1]])
        let style = Stroke.Style(width: 0.2, join: .round, cap: .butt)
        let gpu = try tessellate(turning, style: style).drawnPositions
        let cpu = try cpuRibbon(turning, style: style).positions
        for (label, positions) in [("GPU", gpu), ("CPU", cpu)] {
            let nearCorner = positions.filter { simd_distance($0, corner) < 0.15 }
            XCTAssertGreaterThan(nearCorner.count, 3, label)
            // The arc turns from one segment's edge to the other's in one plane, so it ends on the outgoing edge.
            XCTAssertTrue(nearCorner.allSatisfy { abs(simd_dot($0 - corner, cornerUp)) < 1e-4 }, "\(label) join is flat across the corner's facing")
            XCTAssertTrue(nearCorner.allSatisfy { simd_distance($0, corner) < 0.1 + 1e-4 }, "\(label) join stays within half the width")
        }
    }

    func testEachCapFacesItsOwnPoint() throws {
        // Facing +z at the start and +y at the end, so the last segment twists into the end cap.
        let twisted = try points([[0, 0, 0], [1, 0, 0], [2, 0, 0]], facing: [[0, 0, 1], [0, 0, 1], [0, 1, 0]])
        let style = Stroke.Style(width: 0.2, join: .bevel, cap: .round)
        let gpu = try tessellate(twisted, style: style).drawnPositions
        let cpu = try cpuRibbon(twisted, style: style).positions
        for (label, positions) in [("GPU", gpu), ("CPU", cpu)] {
            let startCap = positions.filter { $0.x < -1e-4 }
            let endCap = positions.filter { $0.x > 2 + 1e-4 }
            XCTAssertFalse(startCap.isEmpty, label)
            XCTAssertFalse(endCap.isEmpty, label)
            XCTAssertTrue(startCap.allSatisfy { abs($0.z) < 1e-4 }, "\(label) start cap faces +z")
            XCTAssertTrue(endCap.allSatisfy { abs($0.y) < 1e-4 }, "\(label) end cap faces +y")
        }
    }

    func testAnExactRepeatClosesAStrokeAsCloseAllDoes() throws {
        let square: ContiguousArray<simd_float3> = [[0, 0, 0], [1, 0, 0], [1, 1, 0], [0, 1, 0]]
        let style = Stroke.Style(width: 0.2, join: .bevel, cap: .butt)
        let repeated = try line(square + [square[0]])
        let closedByRepeat = try tessellate(repeated, style: style)
        var closesAll = GPUStrokeTessellation.Options.plain
        closesAll.closesAll = true
        let closedByOption = try tessellate(try line(square), style: style, options: closesAll)
        XCTAssertEqual(closedByRepeat.drawn, closedByOption.drawn)
        XCTAssertEqual(try XCTUnwrap(Stroke.strokes(from: repeated, style: style, closesAll: false)).map(\.closed), [true])

        // A repeat that isn't exact leaves the stroke open, with its caps.
        let nearly = try tessellate(try line(square + [[0, 1e-3, 0]]), style: Stroke.Style(width: 0.2, join: .bevel, cap: .square))
        XCTAssertNotEqual(nearly.drawn, try tessellate(repeated, style: Stroke.Style(width: 0.2, join: .bevel, cap: .square)).drawn)
    }

    func testStrokeStartsThatArentBytesAreRejected() throws {
        let positions: ContiguousArray<simd_float3> = [[0, 0, 0], [1, 0, 0], [2, 0, 0]]
        let position = try PublishedAttribute.publishing(positions, scalar: .float32, components: 3, allocator: context.gpuAllocator)
        let starts = try PublishedAttribute.publishing(ContiguousArray<Float>([1, 0, 0]), scalar: .float32, components: 1, allocator: context.gpuAllocator)
        let points = try Points(attributes: [(.position, position), (.strokeStart, starts)], bounds: Bounds(containing: positions))

        let commandBuffer = try XCTUnwrap(context.device.makeCommandQueue()?.makeCommandBuffer())
        XCTAssertThrowsError(try GPUStrokeTessellation.encode(points: points, style: Stroke.Style(), options: .plain, pipelines: pipelines,
                                                              commandBuffer: commandBuffer, allocator: context.gpuAllocator)) {
            XCTAssertEqual($0 as? GPUStrokeTessellation.TessellationError, .unsupportedLayout(.strokeStart))
        }
    }

    func testPointsThatArentFloatsAreRejected() throws {
        let position = PublishedAttribute(adopting: try XCTUnwrap(context.device.makeBuffer(length: 64, options: .storageModeShared)),
                                          layout: AttributeLayout(scalar: .float16, components: 4, byteOffset: 0, byteStride: 8), count: 2)
        let commandBuffer = try XCTUnwrap(context.device.makeCommandQueue()?.makeCommandBuffer())
        XCTAssertThrowsError(try GPUStrokeTessellation.encode(points: Points(position: position, bounds: nil), style: Stroke.Style(),
                                                              options: .plain, pipelines: pipelines, commandBuffer: commandBuffer,
                                                              allocator: context.gpuAllocator)) {
            XCTAssertEqual($0 as? GPUStrokeTessellation.TessellationError, .unsupportedLayout(.position))
        }
    }
}
