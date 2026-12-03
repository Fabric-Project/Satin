//
//  GPUStrokeTessellation.swift
//  Satin
//

import Metal
import simd

#if SWIFT_PACKAGE
import SatinCore
#endif

/// Tessellates published points into stroke ribbons on the GPU, with no readback, as a best-effort
/// match for `StrokeGeometry`: joins, caps, dots, trim, dashes, layering, texture modes and bent normals.
///
/// Fifteen passes in one compute encoder. First, the strokes:
/// - **Stroke bounds**, one thread per point: whether a stroke starts or ends there (`.strokeStart`).
/// - **Measure blocks, sums and carries** (as below): each point's stroke's first and last point.
/// - **Stroke records**, one thread per point: its stroke's first point, count and closing, so every
///   later pass finds its stroke directly. A stroke of four or more points whose last has its first's
///   exact position is closed, and leaves that repeat out.
///
/// Then the ribbons:
/// 1. **Measure segments**, one thread per point: the length of the segment reaching it, and whether
///    a run of points at one place starts or ends there.
/// 2. **Measure blocks**, 256 points per threadgroup: running sums of those lengths, and the latest
///    run start and end, within each block.
/// 3. **Measure sums**, one thread: what the blocks before each block carry into it.
/// 4. **Measure carries**, one thread per point: its scans across every block before it.
/// 5. **Measure finish**, one thread per point: distance along its strip, and its previous and next
///    point at another place, so repeated points join the line instead of breaking it; each strip's
///    length.
/// 6. **Offset**, one thread: each strip's offset along all of them, and their total length.
/// 7. **Count**, one thread per point: exactly how many triangles the point draws.
/// 8. **Scan blocks**, 256 points per threadgroup: each point's offset within its block.
/// 9. **Scan sums**, one thread: each block's offset, and the draw's vertex count.
/// 10. **Emit**, one thread per point: its triangles at its offset, with nothing in between.
///
/// Points a GPU pass counted (`Points.drawArguments`) stroke only that many: every pass reads the
/// count and treats the points past it as in no strip.
///
/// Distances come from one running sum over every point, less the sum at the strip's start, so very
/// long lines lose float precision far along them.
///
/// A point draws the pieces of its segment to the next point that trim and dashes leave, each
/// capped where it was cut, and its join where the line runs through it unbroken. The result is
/// Points holding a triangle list (position, normal, texture coordinate, color) whose count the GPU
/// wrote (`Points.drawArguments`): draw it with `Geometry(context:points:primitiveType: .triangle)`
/// and any material. Its buffers are sized for the most the strokes could draw; a solid line pays
/// for caps per strip, not per point. The caller compiles `source` (`functionNames`) and passes the
/// pipelines to `encode`.
///
/// Differences from `StrokeGeometry`: every segment is drawn separately, overlapping on the inside
/// of a turn; a segment draws at most `dashesPerSegment` dashes; Whole Path stretching runs the
/// texture over the whole path untrimmed.
public enum GPUStrokeTessellation {
    /// The kernels `Pipelines(_:)` takes, in order.
    public static let functionNames = [
        "measureSegmentsKernel", "scanMeasureBlocksKernel", "scanMeasureSumsKernel", "measureCarriesKernel", "measureFinishKernel",
        "offsetStrokeKernel", "countStrokeKernel", "scanStrokeBlocksKernel", "scanStrokeSumsKernel", "emitStrokeKernel",
        "strokeBoundsKernel", "strokeRecordsKernel",
    ]

    /// Points per threadgroup in the block scans; the kernels' must match.
    static let scanBlockSize = 256

    public struct Pipelines {
        let measureSegments: MTLComputePipelineState
        let measureBlocks: MTLComputePipelineState
        let measureSums: MTLComputePipelineState
        let measureCarries: MTLComputePipelineState
        let measureFinish: MTLComputePipelineState
        let offset: MTLComputePipelineState
        let count: MTLComputePipelineState
        let scanBlocks: MTLComputePipelineState
        let scanSums: MTLComputePipelineState
        let emit: MTLComputePipelineState
        let strokeBounds: MTLComputePipelineState
        let strokeRecords: MTLComputePipelineState

        /// The pipelines of `functionNames`, in that order; nil for another number, or a device that
        /// can't run a block of either scan in one threadgroup.
        public init?(_ pipelines: [MTLComputePipelineState]) {
            guard pipelines.count == GPUStrokeTessellation.functionNames.count,
                  pipelines[1].maxTotalThreadsPerThreadgroup >= GPUStrokeTessellation.scanBlockSize,
                  pipelines[7].maxTotalThreadsPerThreadgroup >= GPUStrokeTessellation.scanBlockSize
            else { return nil }
            measureSegments = pipelines[0]
            measureBlocks = pipelines[1]
            measureSums = pipelines[2]
            measureCarries = pipelines[3]
            measureFinish = pipelines[4]
            offset = pipelines[5]
            count = pipelines[6]
            scanBlocks = pipelines[7]
            scanSums = pipelines[8]
            emit = pipelines[9]
            strokeBounds = pipelines[10]
            strokeRecords = pipelines[11]
        }
    }

    /// How texture u runs: over each piece trim and dashes leave, or held still on the line.
    public enum TextureMode: Equatable {
        case stretch
        case reveal
    }

    /// Whether texture u runs over each strip or once along all of them.
    public enum TextureSpan: Equatable {
        case eachPiece
        case wholePath
    }

    public struct Options: Equatable {
        /// Closes every stroke, not only those whose last point repeats their first.
        public var closesAll: Bool
        /// 0 to 1: tilts normals toward each edge so a flat ribbon lights like a tube.
        public var bend: Float
        /// How far the lines rise along `up` from their first point to the last of the last strip.
        public var layerDepth: Float
        /// Fractions of each strip's length, or of all of them when `trimInOrder`.
        public var trimStart: Float
        public var trimEnd: Float
        public var trimInOrder: Bool
        /// A length or gap of 0 draws solid lines.
        public var dashLength: Float
        public var gapLength: Float
        public var dashOffset: Float
        /// The most dashes one segment draws.
        public var dashesPerSegment: Int
        public var textureMode: TextureMode
        public var textureSpan: TextureSpan

        public init(closesAll: Bool, bend: Float, layerDepth: Float, trimStart: Float, trimEnd: Float, trimInOrder: Bool,
                    dashLength: Float, gapLength: Float, dashOffset: Float, dashesPerSegment: Int,
                    textureMode: TextureMode, textureSpan: TextureSpan) {
            self.closesAll = closesAll
            self.bend = bend
            self.layerDepth = layerDepth
            self.trimStart = trimStart
            self.trimEnd = trimEnd
            self.trimInOrder = trimInOrder
            self.dashLength = dashLength
            self.gapLength = gapLength
            self.dashOffset = dashOffset
            self.dashesPerSegment = dashesPerSegment
            self.textureMode = textureMode
            self.textureSpan = textureSpan
        }

        /// Whole, solid, flat, unlayered strips with a stretched texture.
        public static let plain = Options(closesAll: false, bend: 0, layerDepth: 0, trimStart: 0, trimEnd: 1, trimInOrder: false,
                                          dashLength: 0, gapLength: 0, dashOffset: 0, dashesPerSegment: 4,
                                          textureMode: .stretch, textureSpan: .eachPiece)

        var isDashing: Bool { dashLength > 0 && gapLength > 0 }
    }

    public enum TessellationError: Error, Equatable {
        /// Positions must be float32 with three or more components; colors float32 with four;
        /// sizes float32 with one; normals float32 with three; rotations float32 with four; each at
        /// 4-byte-aligned offsets and strides. Stroke starts must be uint8, at any offset and stride.
        case unsupportedLayout(AttributeName)
        /// The ribbons could need more than `maximumVertexCount(device:)` vertices: fewer points, round
        /// segments or dashes per segment draw them.
        case tooManyVertices(Int)
    }

    /// The bytes each vertex reserves: position, normal and color float4s and a float2 texcoord.
    private static let bytesPerVertex = 3 * MemoryLayout<simd_float4>.stride + MemoryLayout<simd_float2>.stride

    /// The most vertices one encode may reserve on `device`: each buffer within the device's largest,
    /// all of them within a quarter of its recommended working set (leaving room for frames in flight
    /// and everything else), and the count within the 32-bit counts the kernels keep.
    public static func maximumVertexCount(device: MTLDevice) -> Int {
        let byLargestBuffer = device.maxBufferLength / MemoryLayout<simd_float4>.stride
        let byWorkingSet = Int(clamping: device.recommendedMaxWorkingSetSize / 4) / bytesPerVertex
        return min(byLargestBuffer, byWorkingSet, Int(UInt32.max))
    }

    /// `style` with finite, usable values: a width that isn't positive draws nothing, a miter limit
    /// below 1 is 1, and an up vector of no length is +z.
    static func sanitized(_ style: Stroke.Style) -> Stroke.Style {
        var result = style
        result.width = style.width.isFinite ? style.width : 0
        result.miterLimit = style.miterLimit.isFinite ? max(style.miterLimit, 1) : 4
        let up = style.up
        result.up = up.x.isFinite && up.y.isFinite && up.z.isFinite && simd_length(up) > 1e-6 ? up : [0, 0, 1]
        return result
    }

    /// `options` with finite values in range. Dashes or gaps shorter than a hundredth of the width
    /// can't be seen and would only make work, so they draw a solid line.
    static func sanitized(_ options: Options, width: Float) -> Options {
        func finite(_ value: Float, _ fallback: Float) -> Float { value.isFinite ? value : fallback }
        var result = options
        result.bend = min(max(finite(options.bend, 0), 0), 1)
        result.layerDepth = max(finite(options.layerDepth, 0), 0)
        result.trimStart = min(max(finite(options.trimStart, 0), 0), 1)
        result.trimEnd = min(max(finite(options.trimEnd, 1), 0), 1)
        result.dashOffset = finite(options.dashOffset, 0)
        result.dashesPerSegment = min(max(options.dashesPerSegment, 1), 64)
        let shortest = max(width * 0.01, 1e-5)
        let dash = finite(options.dashLength, 0)
        let gap = finite(options.gapLength, 0)
        if dash >= shortest, gap >= shortest {
            result.dashLength = dash
            result.gapLength = gap
        } else {
            result.dashLength = 0
            result.gapLength = 0
        }
        return result
    }

    static func roundResolution(_ style: Stroke.Style) -> Int {
        min(max(style.roundResolution, 1), 64)
    }

    static func capTriangles(_ style: Stroke.Style) -> Int {
        switch style.cap {
            case .round: return roundResolution(style)
            case .square: return 4
            case .butt: return 0
        }
    }

    static func joinTriangles(_ style: Stroke.Style) -> Int {
        switch style.join {
            case .round: return roundResolution(style)
            case .miter: return 2
            case .bevel: return 1
        }
    }

    /// Triangles in a dot, a strip of points all at one place drawn with round caps.
    public static func dotTriangles(style: Stroke.Style) -> Int {
        max(2 * roundResolution(style), 8)
    }

    /// The most sections a segment twists in, one an eighth of a turn (`twistSections` in the kernel).
    static let maximumTwistSections = 4

    static func piecesPerSegment(_ options: Options) -> Int {
        options.isDashing ? min(max(options.dashesPerSegment, 1), 64) : 1
    }

    /// The most triangles `pointCount` points in `stripCount` strips could draw. A solid line has a cap
    /// at each end of each strip's visible part, so its caps cost per strip; a dashed one could cap
    /// every dash, so it pays per point.
    public static func maximumTriangles(pointCount: Int, stripCount: Int, style: Stroke.Style, options: Options) -> Int {
        let style = sanitized(style)
        let options = sanitized(options, width: style.width)
        let caps = capTriangles(style)
        // Four triangles a section, each side of the line two, and up to four sections a segment piece
        // where its points face ways up to half a turn apart.
        let sections = 4 * maximumTwistSections
        let perPoint = options.isDashing ? piecesPerSegment(options) * (sections + 2 * caps) + joinTriangles(style) : sections + joinTriangles(style)
        let perStrip = (options.isDashing ? 0 : 2 * caps) + dotTriangles(style: style)
        return pointCount * perPoint + stripCount * perStrip
    }

    private struct Uniforms {
        var pointCount: UInt32
        var stripCount: UInt32
        var capacityTriangles: UInt32
        var roundResolution: UInt32
        var join: UInt32
        var cap: UInt32
        var hasColors: UInt32
        var hasSizes: UInt32
        var positionStride: UInt32
        var positionOffset: UInt32
        var colorStride: UInt32
        var colorOffset: UInt32
        var sizeStride: UInt32
        var sizeOffset: UInt32
        var piecesPerSegment: UInt32
        var textureReveal: UInt32
        var textureWholePath: UInt32
        var trimInOrder: UInt32
        var dashing: UInt32
        var blockCount: UInt32
        var width: Float
        var miterLimit: Float
        var bendCosine: Float
        var bendSine: Float
        var layerDepth: Float
        var trimStart: Float
        var trimEnd: Float
        var dashLength: Float
        var gapLength: Float
        var dashOffset: Float
        var dotTriangles: UInt32
        var hasGPUCount: UInt32
        var closesAll: UInt32
        /// 0 faces every ribbon `up`; 1 faces each point its `.normal`; 2 its `.rotation` applied to `up`.
        var orientation: UInt32
        var orientationStride: UInt32
        var orientationOffset: UInt32
        var hasStrokeStarts: UInt32
        var strokeStartStride: UInt32
        var strokeStartOffset: UInt32
        var reserved: UInt32 = 0
        var up: simd_float4
    }

    /// Bytes in one stroke record: start, count, closed and a reserved UInt32 (`StrokeStrip`).
    private static let strokeRecordLength = 4 * MemoryLayout<UInt32>.stride

    /// Encodes the ribbons for `points` into `commandBuffer` and returns them, or nil when there is
    /// nothing to draw. Strokes start at the first point and wherever `.strokeStart` is nonzero (see
    /// `Points.strokeRanges(closesAll:)`, which the CPU path follows). Each point's
    /// `.size`, when present, multiplies the width, and its `.color` colors it, blending along each
    /// segment. Its `.normal`, or else its `.rotation` turning `style.up`, is the way its ribbon faces:
    /// each segment twists from its first point's facing to its next's, so ribbons twist and flutter
    /// with no gap where they turn, and joins and caps lie across their own point's facing. A segment
    /// is two triangles, so a twist of more than a quarter turn between neighbors wants more points.
    /// Without either, every ribbon faces `style.up`.
    public static func encode(points: Points, style requestedStyle: Stroke.Style, options requestedOptions: Options, pipelines: Pipelines,
                              commandBuffer: MTLCommandBuffer, allocator: GPUAllocator) throws -> Points?
    {
        let style = sanitized(requestedStyle)
        let options = sanitized(requestedOptions, width: style.width)
        let pointCount = points.count
        guard pointCount >= 1, style.width > 0 else { return nil }

        let position = points.position
        try check(position.layout, minimumComponents: 3, key: .position)
        let color = points.attribute(.color)
        if let color { try check(color.layout, minimumComponents: 4, key: .color) }
        let size = points.attribute(.size)
        if let size { try check(size.layout, minimumComponents: 1, key: .size) }
        // The way each point's ribbon faces: its normal, or else its rotation turning `up`.
        let normal = points.attribute(.normal)
        if let normal { try check(normal.layout, minimumComponents: 3, key: .normal) }
        let rotation = normal == nil ? points.attribute(.rotation) : nil
        if let rotation { try check(rotation.layout, minimumComponents: 4, key: .rotation) }
        let orientation = normal ?? rotation
        let strokeStart = points.attribute(.strokeStart)
        if let strokeStart, strokeStart.layout.scalar != .uint8 { throw TessellationError.unsupportedLayout(.strokeStart) }

        // Every point has a record, its stroke's, so the passes find a point's stroke without a search;
        // measures are kept at the stroke's first point. Capacity is for the strokes there could be.
        let stripCount = pointCount
        let capacityTriangles = maximumTriangles(pointCount: pointCount, stripCount: points.strokeCapacity, style: style, options: options)
        let vertexCapacity = capacityTriangles * 3
        guard vertexCapacity <= maximumVertexCount(device: allocator.device) else { throw TessellationError.tooManyVertices(vertexCapacity) }
        let blockCount = (pointCount + scanBlockSize - 1) / scanBlockSize

        let float4Stride = MemoryLayout<simd_float4>.stride
        let float2Stride = MemoryLayout<simd_float2>.stride
        let uintStride = MemoryLayout<UInt32>.stride
        let positions = try allocator.makeBuffer(length: vertexCapacity * float4Stride, memoryClass: .gpuOnly, label: "Stroke Positions")
        let normals = try allocator.makeBuffer(length: vertexCapacity * float4Stride, memoryClass: .gpuOnly, label: "Stroke Normals")
        let texcoords = try allocator.makeBuffer(length: vertexCapacity * float2Stride, memoryClass: .gpuOnly, label: "Stroke Texcoords")
        let colors = try allocator.makeBuffer(length: vertexCapacity * float4Stride, memoryClass: .gpuOnly, label: "Stroke Colors")
        let drawArguments = try allocator.makeBuffer(length: MemoryLayout<MTLDrawPrimitivesIndirectArguments>.stride, memoryClass: .gpuOnly,
                                                     label: "Stroke Draw Arguments")
        // This frame's working storage: distances and distinct neighbors per point, strip measures,
        // and the triangle counts and their offsets.
        let distances = try allocator.makeBuffer(length: pointCount * MemoryLayout<Float>.stride, memoryClass: .gpuOnly, label: "Stroke Distances")
        let stripMeasures = try allocator.makeBuffer(length: stripCount * float2Stride, memoryClass: .gpuOnly, label: "Stroke Strip Measures")
        let total = try allocator.makeBuffer(length: MemoryLayout<Float>.stride, memoryClass: .gpuOnly, label: "Stroke Total Length")
        let counts = try allocator.makeBuffer(length: pointCount * uintStride, memoryClass: .gpuOnly, label: "Stroke Triangle Counts")
        let offsets = try allocator.makeBuffer(length: pointCount * uintStride, memoryClass: .gpuOnly, label: "Stroke Triangle Offsets")
        let blockSums = try allocator.makeBuffer(length: blockCount * uintStride, memoryClass: .gpuOnly, label: "Stroke Block Sums")
        let previousDistinct = try allocator.makeBuffer(length: pointCount * uintStride, memoryClass: .gpuOnly, label: "Stroke Previous Points")
        let nextDistinct = try allocator.makeBuffer(length: pointCount * uintStride, memoryClass: .gpuOnly, label: "Stroke Next Points")
        // The measure scans' running sums and run flags, and each block's carry.
        let prefix = try allocator.makeBuffer(length: pointCount * MemoryLayout<Float>.stride, memoryClass: .gpuOnly, label: "Stroke Running Lengths")
        let runStarts = try allocator.makeBuffer(length: pointCount * uintStride, memoryClass: .gpuOnly, label: "Stroke Run Starts")
        let runEnds = try allocator.makeBuffer(length: pointCount * uintStride, memoryClass: .gpuOnly, label: "Stroke Run Ends")
        let measureBlocks = try allocator.makeBuffer(length: blockCount * 4 * uintStride, memoryClass: .gpuOnly, label: "Stroke Measure Blocks")
        let strokeRecords = try allocator.makeBuffer(length: pointCount * strokeRecordLength, memoryClass: .gpuOnly, label: "Stroke Records")

        let bendAngle = options.bend * .pi / 2
        var uniforms = Uniforms(pointCount: UInt32(pointCount),
                                stripCount: UInt32(stripCount),
                                capacityTriangles: UInt32(capacityTriangles),
                                roundResolution: UInt32(roundResolution(style)),
                                join: UInt32(style.join.rawValue),
                                cap: UInt32(style.cap.rawValue),
                                hasColors: color == nil ? 0 : 1,
                                hasSizes: size == nil ? 0 : 1,
                                positionStride: UInt32(position.layout.byteStride),
                                positionOffset: UInt32(position.layout.byteOffset),
                                colorStride: UInt32(color?.layout.byteStride ?? 0),
                                colorOffset: UInt32(color?.layout.byteOffset ?? 0),
                                sizeStride: UInt32(size?.layout.byteStride ?? 0),
                                sizeOffset: UInt32(size?.layout.byteOffset ?? 0),
                                piecesPerSegment: UInt32(piecesPerSegment(options)),
                                textureReveal: options.textureMode == .reveal ? 1 : 0,
                                textureWholePath: options.textureSpan == .wholePath ? 1 : 0,
                                trimInOrder: options.trimInOrder ? 1 : 0,
                                dashing: options.isDashing ? 1 : 0,
                                blockCount: UInt32(blockCount),
                                width: style.width,
                                miterLimit: style.miterLimit,
                                bendCosine: cos(bendAngle),
                                bendSine: sin(bendAngle),
                                layerDepth: options.layerDepth,
                                trimStart: min(options.trimStart, options.trimEnd),
                                trimEnd: max(options.trimStart, options.trimEnd),
                                dashLength: options.dashLength,
                                gapLength: options.gapLength,
                                dashOffset: options.dashOffset,
                                dotTriangles: UInt32(dotTriangles(style: style)),
                                hasGPUCount: points.drawArguments == nil ? 0 : 1,
                                closesAll: options.closesAll ? 1 : 0,
                                orientation: normal != nil ? 1 : (rotation != nil ? 2 : 0),
                                orientationStride: UInt32(orientation?.layout.byteStride ?? 0),
                                orientationOffset: UInt32(orientation?.layout.byteOffset ?? 0),
                                hasStrokeStarts: strokeStart == nil ? 0 : 1,
                                strokeStartStride: UInt32(strokeStart?.layout.byteStride ?? 0),
                                strokeStartOffset: UInt32(strokeStart?.layout.byteOffset ?? 0),
                                up: simd_make_float4(style.up, 0))

        guard let encoder = commandBuffer.makeComputeCommandEncoder() else { return nil }
        encoder.label = "Tessellate Strokes"
        encoder.setBuffer(position.buffer, offset: 0, index: 0)
        // Unused inputs are bound to the positions, which the kernels never read as them.
        encoder.setBuffer(color?.buffer ?? position.buffer, offset: 0, index: 1)
        encoder.setBuffer(size?.buffer ?? position.buffer, offset: 0, index: 2)
        encoder.setBuffer(strokeRecords, offset: 0, index: 3)
        encoder.setBytes(&uniforms, length: MemoryLayout<Uniforms>.stride, index: 4)
        encoder.setBuffer(positions, offset: 0, index: 5)
        encoder.setBuffer(normals, offset: 0, index: 6)
        encoder.setBuffer(texcoords, offset: 0, index: 7)
        encoder.setBuffer(colors, offset: 0, index: 8)
        encoder.setBuffer(distances, offset: 0, index: 9)
        encoder.setBuffer(stripMeasures, offset: 0, index: 10)
        encoder.setBuffer(total, offset: 0, index: 11)
        encoder.setBuffer(counts, offset: 0, index: 12)
        encoder.setBuffer(offsets, offset: 0, index: 13)
        encoder.setBuffer(blockSums, offset: 0, index: 14)
        encoder.setBuffer(drawArguments, offset: 0, index: 15)
        encoder.setBuffer(previousDistinct, offset: 0, index: 16)
        encoder.setBuffer(nextDistinct, offset: 0, index: 17)
        encoder.setBuffer(prefix, offset: 0, index: 18)
        encoder.setBuffer(runStarts, offset: 0, index: 19)
        encoder.setBuffer(runEnds, offset: 0, index: 20)
        encoder.setBuffer(measureBlocks, offset: 0, index: 21)
        // Points a GPU pass counted stroke only that many; the rest of their buffers may be unwritten.
        if let inputArguments = points.drawArguments {
            encoder.setBuffer(inputArguments.buffer, offset: inputArguments.offset, index: 22)
        } else {
            encoder.setBuffer(position.buffer, offset: 0, index: 22)
        }
        encoder.setBuffer(orientation?.buffer ?? position.buffer, offset: 0, index: 23)
        encoder.setBuffer(strokeStart?.buffer ?? position.buffer, offset: 0, index: 24)

        // A serial encoder runs the passes in order, each seeing the last one's writes.
        func dispatch(_ pipeline: MTLComputePipelineState, threads: Int) {
            encoder.setComputePipelineState(pipeline)
            encoder.dispatchThreads(MTLSize(width: threads, height: 1, depth: 1),
                                    threadsPerThreadgroup: MTLSize(width: min(pipeline.maxTotalThreadsPerThreadgroup, 64), height: 1, depth: 1))
        }
        func dispatchBlocks(_ pipeline: MTLComputePipelineState) {
            encoder.setComputePipelineState(pipeline)
            encoder.dispatchThreadgroups(MTLSize(width: blockCount, height: 1, depth: 1),
                                         threadsPerThreadgroup: MTLSize(width: scanBlockSize, height: 1, depth: 1))
        }
        // The strokes, through the measure scans, which the ribbons' measuring then reuses.
        dispatch(pipelines.strokeBounds, threads: pointCount)
        dispatchBlocks(pipelines.measureBlocks)
        dispatch(pipelines.measureSums, threads: 1)
        dispatch(pipelines.measureCarries, threads: pointCount)
        dispatch(pipelines.strokeRecords, threads: pointCount)
        dispatch(pipelines.measureSegments, threads: pointCount)
        dispatchBlocks(pipelines.measureBlocks)
        dispatch(pipelines.measureSums, threads: 1)
        dispatch(pipelines.measureCarries, threads: pointCount)
        dispatch(pipelines.measureFinish, threads: pointCount)
        dispatch(pipelines.offset, threads: 1)
        dispatch(pipelines.count, threads: pointCount)
        dispatchBlocks(pipelines.scanBlocks)
        dispatch(pipelines.scanSums, threads: 1)
        dispatch(pipelines.emit, threads: pointCount)
        encoder.endEncoding()

        let float3Layout = AttributeLayout(scalar: .float32, components: 3, byteOffset: 0, byteStride: float4Stride)
        let bounds: PointsBounds
        switch points.bounds {
            case let .known(known) where size == nil:
                // A ribbon reaches half its width past its points, or a miter's length at most, and
                // layering lifts it by up to the depth.
                let reach = 0.5 * style.width * max(style.miterLimit, 1) + options.layerDepth
                bounds = .known(Bounds(min: known.min - reach, max: known.max + reach))
            default:
                bounds = .unknown
        }
        return try Points(attributes: [
            (.position, PublishedAttribute(adopting: positions, layout: float3Layout, count: vertexCapacity)),
            (.normal, PublishedAttribute(adopting: normals, layout: float3Layout, count: vertexCapacity)),
            (.texcoord, PublishedAttribute(adopting: texcoords,
                                           layout: AttributeLayout(scalar: .float32, components: 2, byteOffset: 0, byteStride: float2Stride),
                                           count: vertexCapacity)),
            (.color, PublishedAttribute(adopting: colors,
                                        layout: AttributeLayout(scalar: .float32, components: 4, byteOffset: 0, byteStride: float4Stride),
                                        count: vertexCapacity)),
        ], bounds: bounds, drawArguments: try PointsDrawArguments(buffer: drawArguments, offset: 0))
    }

    private static func check(_ layout: AttributeLayout, minimumComponents: Int, key: AttributeName) throws {
        guard layout.scalar == .float32, layout.components >= minimumComponents,
              layout.byteStride % 4 == 0, layout.byteOffset % 4 == 0
        else { throw TessellationError.unsupportedLayout(key) }
    }

    /// Joins: 0 miter, 1 bevel, 2 round (`Stroke.Join`). Caps: 0 butt, 1 square, 2 round (`Stroke.Cap`).
    public static let source = """
    #include <metal_stdlib>
    using namespace metal;

    #define STROKE_NONE 0xFFFFFFFFu
    #define STROKE_SCAN_BLOCK 256u

    struct StrokeUniforms {
        uint pointCount;
        uint stripCount;
        uint capacityTriangles;
        uint roundResolution;
        uint join;
        uint cap;
        uint hasColors;
        uint hasSizes;
        uint positionStride;
        uint positionOffset;
        uint colorStride;
        uint colorOffset;
        uint sizeStride;
        uint sizeOffset;
        uint piecesPerSegment;
        uint textureReveal;
        uint textureWholePath;
        uint trimInOrder;
        uint dashing;
        uint blockCount;
        float width;
        float miterLimit;
        float bendCosine;
        float bendSine;
        float layerDepth;
        float trimStart;
        float trimEnd;
        float dashLength;
        float gapLength;
        float dashOffset;
        uint dotTriangles;
        uint hasGPUCount;
        uint closesAll;
        uint orientation;
        uint orientationStride;
        uint orientationOffset;
        uint hasStrokeStarts;
        uint strokeStartStride;
        uint strokeStartOffset;
        uint reserved;
        float4 up;
    };

    struct StrokeStrip {
        uint start;
        uint count;
        uint closed;
        uint reserved;
    };

    struct StrokeOutput {
        device float4 *positions;
        device float4 *normals;
        device float2 *texcoords;
        device float4 *colors;
        // Counting writes nothing; emitting writes below the capacity only.
        bool counting;
        uint capacity;
        float3 up;
        // The point the triangles being written are around, and the line through it (zero for
        // joins, caps and dots), for bent normals.
        float3 center;
        float3 axis;
        float bendCosine;
        float bendSine;
        // Along a twisting segment piece, each vertex's normal turns from `normalStart` at `center` to
        // `normalEnd` `span` along `axis`; with no span, every normal is `up`.
        float3 normalStart;
        float3 normalEnd;
        float span;
    };

    // One strip as the thread sees it: its measures and its trim, in distance along it.
    struct StrokeStripInfo {
        uint start;
        uint count;
        bool closed;
        float length;
        float offset;
        float total;
        float trimFrom;
        float trimTo;
        // How far a cap reaches past each end of the strip, and past a trim or dash cut: half the
        // width there, or nothing without caps. Texture stretches over the caps too, as Stroke
        // Geometry's does, tip to tip.
        float2 endReach;
        float cutReach;
    };

    static float3 rawPosition(device const uchar *data, constant StrokeUniforms &u, uint index) {
        device const float *value = (device const float *)(data + u.positionOffset + index * u.positionStride);
        return float3(value[0], value[1], value[2]);
    }

    static float4 readColor(device const uchar *data, constant StrokeUniforms &u, uint index) {
        if (u.hasColors == 0) { return float4(1.0); }
        device const float *value = (device const float *)(data + u.colorOffset + index * u.colorStride);
        return float4(value[0], value[1], value[2], value[3]);
    }

    // The way point `index`'s ribbon faces: its normal, its rotation turning `up`, or `up`.
    static float3 readUp(device const uchar *data, constant StrokeUniforms &u, uint index) {
        const float3 fallback = normalize(u.up.xyz);
        if (u.orientation == 0) { return fallback; }
        device const float *value = (device const float *)(data + u.orientationOffset + index * u.orientationStride);
        float3 up = float3(value[0], value[1], value[2]);
        if (u.orientation == 2) {
            const float4 raw = float4(value[0], value[1], value[2], value[3]);
            if (length(raw) <= 1e-6) { return fallback; }
            const float4 q = normalize(raw);
            up = fallback + 2.0 * cross(q.xyz, cross(q.xyz, fallback) + q.w * fallback);
        }
        return length(up) > 1e-6 ? normalize(up) : fallback;
    }

    // Between two unit directions, or the first where they oppose.
    static float3 segmentUp(float3 from, float3 to) {
        const float3 sum = from + to;
        return length(sum) > 1e-6 ? normalize(sum) : from;
    }

    // Across a twisting segment `fraction` of the way along, turning from `from` at its start to `to`
    // at its end; exactly each at its end, so pieces meet the joins there.
    // Turned rather than blended, so a twist of any angle up to half a turn is smooth: a blend of
    // nearly opposite sides passes near zero and would snap. Its length blends, for shared ribs.
    // `axis` (the segment's direction) is the way to turn where the sides are exactly opposite.
    static float3 sideAlong(float3 from, float3 to, float fraction, float3 axis) {
        if (fraction <= 0.0) { return from; }
        if (fraction >= 1.0) { return to; }
        const float fromLength = length(from);
        const float toLength = length(to);
        const float3 a = from / fromLength;
        const float3 b = to / toLength;
        const float angle = acos(clamp(dot(a, b), -1.0, 1.0)) * fraction;
        float3 turnAxis = cross(a, b);
        turnAxis = length(turnAxis) > 1e-6 ? normalize(turnAxis) : axis;
        const float3 turned = a * cos(angle) + cross(turnAxis, a) * sin(angle) + turnAxis * dot(turnAxis, a) * (1.0 - cos(angle));
        return turned * mix(fromLength, toLength, fraction);
    }

    // How many sections a segment twisting from `sideStart` to `sideEnd` is drawn in: one for each
    // eighth of a turn, so none twists far enough to fold over, or to face away from the sections
    // beside it. Sides turn by at most half a turn, so four is the most.
    static uint twistSections(float3 sideStart, float3 sideEnd) {
        const float angle = acos(clamp(dot(normalize(sideStart), normalize(sideEnd)), -1.0, 1.0));
        return clamp(uint(ceil(angle / (M_PI_F * 0.25) - 1e-4)), 1u, 4u);
    }

    // Where a line bends gently, as along a sampled curve, both segments share one rib, as Stroke
    // Geometry's do: along the bisector of their sides, long enough to keep each segment's width, so
    // the strip and its texture run on through the point with no join. Zero where the bend is sharper
    // (a turn over about 15°), where each segment keeps its own side and a join fills the turn.
    static float3 sharedRib(float3 sideIn, float3 sideOut) {
        if (!(length(sideOut - sideIn) < 0.26)) { return float3(0.0); }
        const float3 bisector = normalize(sideIn + sideOut);
        return bisector / dot(bisector, sideOut);
    }

    // `fraction` of the way from `a` to `b`: exactly each at its end, where `mix` can round off it, so
    // a segment's end is bit for bit the next point and its edges meet the next piece's.
    static float3 alongSegment(float3 a, float3 b, float fraction) {
        return fraction <= 0.0 ? a : (fraction >= 1.0 ? b : mix(a, b, fraction));
    }

    static float alongSegment(float a, float b, float fraction) {
        return fraction <= 0.0 ? a : (fraction >= 1.0 ? b : mix(a, b, fraction));
    }

    static float4 alongSegment(float4 a, float4 b, float fraction) {
        return fraction <= 0.0 ? a : (fraction >= 1.0 ? b : mix(a, b, fraction));
    }

    // The ribbon's edge `halfWidth` along `side` from `center`. Every piece that shares an edge
    // makes its vertices here, with one fused multiply-add, so they come out bit for bit the same
    // and the triangles leave no crack between them, which a shadow map's coarse texels would find.
    static float3 ribPoint(float3 center, float3 side, float halfWidth) {
        return fma(side, float3(halfWidth), center);
    }

    // Across the ribbon at a segment running along `direction`, facing `up`. A segment running along
    // `up` uses another axis, as Stroke Geometry's does, so it never comes out NaN.
    static float3 sideVector(float3 direction, float3 up) {
        float3 reference = up;
        if (abs(dot(direction, up)) > 0.999) {
            reference = abs(direction.x) < 0.9 ? float3(1.0, 0.0, 0.0) : float3(0.0, 1.0, 0.0);
        }
        return normalize(cross(reference, direction));
    }

    // Whether point `index` of an open strip lies within its reach of either end, along the line:
    // `reach` is half the width there, start and end. Such points, the jitter a cursor or pen makes
    // starting and stopping, are folded into the end point, under its cap, so they can't turn the cap
    // or the end's edge; the line runs straight from the end to the first point beyond them, as Stroke
    // Geometry's does. The ends themselves, and points at one place with them, are never folded.
    static bool foldedIntoEnd(uint index, thread const StrokeStripInfo &info, float2 reach, device const float *distances,
                              device const uint *previousDistinct, device const uint *nextDistinct) {
        if (info.closed || previousDistinct[index] == STROKE_NONE || nextDistinct[index] == STROKE_NONE) { return false; }
        const float along = distances[index];
        return along < reach.x || info.length - along < reach.y;
    }

    // The next point after `index` that isn't folded into an end, and the previous one.
    static uint unfoldedNext(uint index, thread const StrokeStripInfo &info, float2 reach, device const float *distances,
                             device const uint *previousDistinct, device const uint *nextDistinct) {
        uint next = nextDistinct[index];
        while (next != STROKE_NONE && foldedIntoEnd(next, info, reach, distances, previousDistinct, nextDistinct)) { next = nextDistinct[next]; }
        return next;
    }

    static uint unfoldedPrevious(uint index, thread const StrokeStripInfo &info, float2 reach, device const float *distances,
                                 device const uint *previousDistinct, device const uint *nextDistinct) {
        uint previous = previousDistinct[index];
        while (previous != STROKE_NONE && foldedIntoEnd(previous, info, reach, distances, previousDistinct, nextDistinct)) { previous = previousDistinct[previous]; }
        return previous;
    }

    // The first of the points at one place with point `index`, which Stroke Geometry keeps when it
    // drops repeats: its width, color and facing are the place's. A point with nothing before it
    // in its strip, or a closed strip's first, which looks back past the end, is first at its place.
    static uint firstAtPlace(uint index, uint stripStart, device const uint *previousDistinct) {
        const uint previous = previousDistinct[index];
        return previous != STROKE_NONE && previous < index ? previous + 1 : stripStart;
    }

    static float readHalfWidth(device const uchar *data, constant StrokeUniforms &u, uint index) {
        float scale = 1.0;
        if (u.hasSizes != 0) { scale = *(device const float *)(data + u.sizeOffset + index * u.sizeStride); }
        return 0.5 * u.width * scale;
    }

    static bool samePlace(float3 a, float3 b) {
        return distance(a, b) <= 1e-6;
    }

    // How many points are valid: all of them, or the count a GPU pass wrote, at most all of them.
    static uint activePointCount(constant StrokeUniforms &u, device const uint *gpuCount) {
        return u.hasGPUCount != 0 ? min(gpuCount[0], u.pointCount) : u.pointCount;
    }

    // The stroke holding point `id`, cut short at the last valid point, in `strip`; returns the index
    // its measures are kept at, its first point's, or u.stripCount when none holds it. Every point's
    // record is its stroke's (`strokeRecordsKernel`).
    static uint stripOf(uint id, constant StrokeStrip *strips, constant StrokeUniforms &u, uint active, thread StrokeStrip &strip) {
        strip = strips[id];
        strip.closed = strip.closed != 0 || u.closesAll != 0;
        const uint end = min(strip.start + strip.count, active);
        strip.count = end > strip.start ? end - strip.start : 0;
        return id >= strip.start && id < strip.start + strip.count ? strip.start : u.stripCount;
    }

    // Whether a stroke starts at point `id`: the first point, a point past the valid ones (each its
    // own empty stroke), or one whose stroke start is nonzero.
    static bool startsStroke(uint id, device const uchar *strokeStartData, constant StrokeUniforms &u, uint active) {
        if (id == 0 || id >= active) { return true; }
        return u.hasStrokeStarts != 0 && strokeStartData[u.strokeStartOffset + id * u.strokeStartStride] != 0;
    }

    // Strokes are found as the measure scans find runs: per point, its index where a stroke starts and,
    // indexed back to front, its reversed index where one ends, with no lengths. The measure scans then
    // carry the latest of each to every point.
    kernel void strokeBoundsKernel(constant StrokeUniforms &u [[buffer(4)]],
                                   device float *prefix [[buffer(18)]],
                                   device uint *runStarts [[buffer(19)]],
                                   device uint *runEnds [[buffer(20)]],
                                   device const uint *gpuCount [[buffer(22)]],
                                   device const uchar *strokeStartData [[buffer(24)]],
                                   uint id [[thread_position_in_grid]]) {
        if (id >= u.pointCount) { return; }
        const uint active = activePointCount(u, gpuCount);
        const uint reversed = u.pointCount - 1 - id;
        prefix[id] = 0.0;
        runStarts[id] = startsStroke(id, strokeStartData, u, active) ? id : 0;
        const bool ends = id + 1 == u.pointCount || startsStroke(id + 1, strokeStartData, u, active);
        runEnds[reversed] = ends ? reversed : 0;
    }

    // Each point's record: its stroke's first point and count, and whether it closes. A stroke of four
    // or more points whose last has its first's exact position closes, and leaves that repeat out;
    // the repeat is then in no stroke.
    kernel void strokeRecordsKernel(device const uchar *positionData [[buffer(0)]],
                                    device StrokeStrip *records [[buffer(3)]],
                                    constant StrokeUniforms &u [[buffer(4)]],
                                    device const uint *runStarts [[buffer(19)]],
                                    device const uint *runEnds [[buffer(20)]],
                                    device const uint *gpuCount [[buffer(22)]],
                                    uint id [[thread_position_in_grid]]) {
        if (id >= u.pointCount) { return; }
        if (id >= activePointCount(u, gpuCount)) {
            records[id] = StrokeStrip { id, 0, 0, 0 };
            return;
        }
        const uint lastReversed = u.pointCount - 1;
        const uint start = runStarts[id];
        const uint last = lastReversed - runEnds[lastReversed - id];
        uint count = last - start + 1;
        uint closed = 0;
        if (count >= 4 && all(as_type<uint3>(rawPosition(positionData, u, start)) == as_type<uint3>(rawPosition(positionData, u, last)))) {
            count -= 1;
            closed = 1;
        }
        records[id] = StrokeStrip { start, count, closed, 0 };
    }

    // One block of the measure scans: its segment lengths summed, and the latest run start and run
    // end flagged in it.
    struct StrokeMeasureBlock {
        float length;
        uint runStart;
        uint runEnd;
        uint reserved;
    };

    // Measuring runs as three scans over every point at once. Per point: the length of the segment
    // that reaches it (0 at a strip's start), its index where a run of points at one place starts,
    // and, indexed back to front, its reversed index where such a run ends. A strip's first point
    // always starts a run and its last always ends one, so the max scans never cross a strip.
    kernel void measureSegmentsKernel(device const uchar *positionData [[buffer(0)]],
                                      constant StrokeStrip *strips [[buffer(3)]],
                                      constant StrokeUniforms &u [[buffer(4)]],
                                      device float *prefix [[buffer(18)]],
                                      device uint *runStarts [[buffer(19)]],
                                      device uint *runEnds [[buffer(20)]],
                                      device const uint *gpuCount [[buffer(22)]],
                                      uint id [[thread_position_in_grid]]) {
        if (id >= u.pointCount) { return; }
        const uint reversed = u.pointCount - 1 - id;
        StrokeStrip strip;
        const uint stripIndex = stripOf(id, strips, u, activePointCount(u, gpuCount), strip);
        if (stripIndex >= u.stripCount) {
            prefix[id] = 0.0;
            runStarts[id] = id;
            runEnds[reversed] = reversed;
            return;
        }
        const uint last = strip.start + strip.count - 1;
        const float3 here = rawPosition(positionData, u, id);
        if (id == strip.start) {
            prefix[id] = 0.0;
            runStarts[id] = id;
        } else {
            const float3 before = rawPosition(positionData, u, id - 1);
            prefix[id] = distance(before, here);
            runStarts[id] = samePlace(before, here) ? 0 : id;
        }
        runEnds[reversed] = id == last || !samePlace(here, rawPosition(positionData, u, id + 1)) ? reversed : 0;
    }

    // Within each block of STROKE_SCAN_BLOCK: running sums of the lengths and running maxima of the
    // run flags, in place, and each block's totals.
    kernel void scanMeasureBlocksKernel(constant StrokeUniforms &u [[buffer(4)]],
                                        device float *prefix [[buffer(18)]],
                                        device uint *runStarts [[buffer(19)]],
                                        device uint *runEnds [[buffer(20)]],
                                        device StrokeMeasureBlock *blocks [[buffer(21)]],
                                        uint id [[thread_position_in_grid]],
                                        uint local [[thread_position_in_threadgroup]],
                                        uint block [[threadgroup_position_in_grid]]) {
        threadgroup float lengths[STROKE_SCAN_BLOCK];
        threadgroup uint starts[STROKE_SCAN_BLOCK];
        threadgroup uint ends[STROKE_SCAN_BLOCK];
        const bool inside = id < u.pointCount;
        lengths[local] = inside ? prefix[id] : 0.0;
        starts[local] = inside ? runStarts[id] : 0;
        ends[local] = inside ? runEnds[id] : 0;
        threadgroup_barrier(mem_flags::mem_threadgroup);
        for (uint stride = 1; stride < STROKE_SCAN_BLOCK; stride *= 2) {
            const bool reaches = local >= stride;
            const float length = reaches ? lengths[local - stride] : 0.0;
            const uint start = reaches ? starts[local - stride] : 0;
            const uint end = reaches ? ends[local - stride] : 0;
            threadgroup_barrier(mem_flags::mem_threadgroup);
            lengths[local] += length;
            starts[local] = max(starts[local], start);
            ends[local] = max(ends[local], end);
            threadgroup_barrier(mem_flags::mem_threadgroup);
        }
        if (inside) {
            prefix[id] = lengths[local];
            runStarts[id] = starts[local];
            runEnds[id] = ends[local];
        }
        if (local == STROKE_SCAN_BLOCK - 1) { blocks[block] = StrokeMeasureBlock { lengths[local], starts[local], ends[local], 0 }; }
    }

    // What the blocks before each block carry into it; one thread.
    kernel void scanMeasureSumsKernel(constant StrokeUniforms &u [[buffer(4)]],
                                      device StrokeMeasureBlock *blocks [[buffer(21)]],
                                      uint id [[thread_position_in_grid]]) {
        if (id != 0) { return; }
        StrokeMeasureBlock carried = { 0.0, 0, 0, 0 };
        for (uint block = 0; block < u.blockCount; block++) {
            const StrokeMeasureBlock totals = blocks[block];
            blocks[block] = carried;
            carried.length += totals.length;
            carried.runStart = max(carried.runStart, totals.runStart);
            carried.runEnd = max(carried.runEnd, totals.runEnd);
        }
    }

    // Each point's scans across all the blocks before it.
    kernel void measureCarriesKernel(constant StrokeUniforms &u [[buffer(4)]],
                                     device float *prefix [[buffer(18)]],
                                     device uint *runStarts [[buffer(19)]],
                                     device uint *runEnds [[buffer(20)]],
                                     device const StrokeMeasureBlock *blocks [[buffer(21)]],
                                     uint id [[thread_position_in_grid]]) {
        if (id >= u.pointCount) { return; }
        const StrokeMeasureBlock carried = blocks[id / STROKE_SCAN_BLOCK];
        prefix[id] += carried.length;
        runStarts[id] = max(runStarts[id], carried.runStart);
        runEnds[id] = max(runEnds[id], carried.runEnd);
    }

    // Per point: distance along its strip (a closed strip's length includes its closing side), and
    // its nearest previous and next point at another place, wrapping around a closed strip. The last
    // point of each strip writes the strip's length.
    kernel void measureFinishKernel(device const uchar *positionData [[buffer(0)]],
                                    constant StrokeStrip *strips [[buffer(3)]],
                                    constant StrokeUniforms &u [[buffer(4)]],
                                    device float *distances [[buffer(9)]],
                                    device float2 *stripMeasures [[buffer(10)]],
                                    device uint *previousDistinct [[buffer(16)]],
                                    device uint *nextDistinct [[buffer(17)]],
                                    device const float *prefix [[buffer(18)]],
                                    device const uint *runStarts [[buffer(19)]],
                                    device const uint *runEnds [[buffer(20)]],
                                    device const uint *gpuCount [[buffer(22)]],
                                    uint id [[thread_position_in_grid]]) {
        if (id >= u.pointCount) { return; }
        StrokeStrip strip;
        const uint stripIndex = stripOf(id, strips, u, activePointCount(u, gpuCount), strip);
        if (stripIndex >= u.stripCount) {
            distances[id] = 0.0;
            previousDistinct[id] = STROKE_NONE;
            nextDistinct[id] = STROKE_NONE;
            return;
        }
        const uint start = strip.start;
        const uint last = start + strip.count - 1;
        const bool closed = strip.closed != 0 && strip.count > 2;
        const uint lastReversed = u.pointCount - 1;

        distances[id] = prefix[id] - prefix[start];
        const uint runStart = runStarts[id];
        uint previous = runStart > start ? runStart - 1 : STROKE_NONE;
        const uint runEnd = lastReversed - runEnds[lastReversed - id];
        uint next = runEnd < last ? runEnd + 1 : STROKE_NONE;

        const float3 first = rawPosition(positionData, u, start);
        const float3 lastPoint = rawPosition(positionData, u, last);
        if (closed) {
            // Points with nothing before them look back past the end; points with nothing after
            // them look on past the start.
            if (previous == STROKE_NONE) {
                const uint lastRunStart = runStarts[last];
                previous = !samePlace(lastPoint, first) ? last : (lastRunStart > start ? lastRunStart - 1 : STROKE_NONE);
            }
            if (next == STROKE_NONE) {
                const uint firstRunEnd = lastReversed - runEnds[lastReversed - start];
                next = !samePlace(first, lastPoint) ? start : (firstRunEnd < last ? firstRunEnd + 1 : STROKE_NONE);
            }
        }
        previousDistinct[id] = previous;
        nextDistinct[id] = next;

        if (id == last) {
            const float length = prefix[last] - prefix[start] + (closed ? distance(lastPoint, first) : 0.0);
            stripMeasures[stripIndex] = float2(length, 0.0);
        }
    }

    // Each strip's offset along all of them, and their total length; one thread.
    kernel void offsetStrokeKernel(constant StrokeStrip *strips [[buffer(3)]],
                                   constant StrokeUniforms &u [[buffer(4)]],
                                   device float2 *stripMeasures [[buffer(10)]],
                                   device float *total [[buffer(11)]],
                                   device const uint *gpuCount [[buffer(22)]],
                                   uint id [[thread_position_in_grid]]) {
        if (id != 0) { return; }
        float walked = 0.0;
        for (uint stripIndex = 0; stripIndex < u.stripCount; stripIndex++) {
            // Every point has its stroke's record; a stroke's measures are kept at its first point.
            if (strips[stripIndex].start != stripIndex) { continue; }
            // Empty strokes, past the valid points, have no last point to write their measure.
            if (strips[stripIndex].count == 0 || strips[stripIndex].start >= activePointCount(u, gpuCount)) {
                stripMeasures[stripIndex].x = 0.0;
            }
            stripMeasures[stripIndex].y = walked;
            walked += stripMeasures[stripIndex].x;
        }
        total[0] = walked;
    }

    // Facing `up` at the line, tilting toward the edge by the bend there, so a flat ribbon lights like a tube.
    static float3 strokeNormal(thread const StrokeOutput &out, float3 point) {
        float3 facing = out.up;
        if (out.span > 0.0) {
            const float along = clamp(dot(point - out.center, out.axis) / out.span, 0.0, 1.0);
            const float3 turned = mix(out.normalStart, out.normalEnd, along);
            facing = length(turned) > 1e-6 ? normalize(turned) : out.up;
        }
        if (out.bendSine == 0.0) { return facing; }
        float3 radial = point - out.center;
        radial -= dot(radial, out.axis) * out.axis;
        radial -= dot(radial, facing) * facing;
        const float len = length(radial);
        return len > 1e-6 ? normalize(facing * out.bendCosine + radial / len * out.bendSine) : facing;
    }

    // Writes triangle `index`, wound counterclockwise seen from `up`.
    static void emitTriangle(thread const StrokeOutput &out, uint index,
                             float3 a, float3 b, float3 c,
                             float2 ta, float2 tb, float2 tc,
                             float4 ca, float4 cb, float4 cc) {
        if (out.counting || index >= out.capacity) { return; }
        if (dot(cross(b - a, c - a), out.up) < 0.0) {
            const float3 p = b; b = c; c = p;
            const float2 t = tb; tb = tc; tc = t;
            const float4 k = cb; cb = cc; cc = k;
        }
        const uint v = index * 3;
        out.positions[v] = float4(a, 1.0);
        out.positions[v + 1] = float4(b, 1.0);
        out.positions[v + 2] = float4(c, 1.0);
        out.normals[v] = float4(strokeNormal(out, a), 0.0);
        out.normals[v + 1] = float4(strokeNormal(out, b), 0.0);
        out.normals[v + 2] = float4(strokeNormal(out, c), 0.0);
        out.texcoords[v] = ta;
        out.texcoords[v + 1] = tb;
        out.texcoords[v + 2] = tc;
        out.colors[v] = ca;
        out.colors[v + 1] = cb;
        out.colors[v + 2] = cc;
    }

    // `v` turned by `angle` around the unit `axis`.
    static float3 rotateAround(float3 v, float3 axis, float angle) {
        const float c = cos(angle);
        const float s = sin(angle);
        return v * c + cross(axis, v) * s + axis * dot(axis, v) * (1.0 - c);
    }

    // Where `x` (distance along the strip) falls in the dash pattern, anchored at the strip's start.
    static float dashPosition(constant StrokeUniforms &u, float x) {
        const float period = u.dashLength + u.gapLength;
        const float position = fmod(x - u.dashOffset, period);
        return position < 0.0 ? position + period : position;
    }

    static bool isVisible(constant StrokeUniforms &u, thread const StrokeStripInfo &info, float x) {
        if (x < info.trimFrom || x > info.trimTo) { return false; }
        return u.dashing == 0 || dashPosition(u, x) < u.dashLength;
    }

    // The piece of line around `x` that texture stretches over: its dash, or the trimmed strip,
    // with the caps at its ends.
    static float2 pieceAround(constant StrokeUniforms &u, thread const StrokeStripInfo &info, float x) {
        float2 piece = float2(max(info.trimFrom, 0.0), min(info.trimTo, info.length));
        float2 reach = float2(info.trimFrom > 0.0 ? info.cutReach : info.endReach.x,
                              info.trimTo < info.length ? info.cutReach : info.endReach.y);
        if (u.dashing != 0) {
            const float dashStart = x - dashPosition(u, x);
            if (dashStart > piece.x) { piece.x = dashStart; reach.x = info.cutReach; }
            if (dashStart + u.dashLength < piece.y) { piece.y = dashStart + u.dashLength; reach.y = info.cutReach; }
        }
        return float2(piece.x - reach.x, piece.y + reach.y);
    }

    // The stretch of line the texture runs across, caps included, as Stroke Geometry's does: the
    // piece around a point (`piece`, from `pieceAround`) when stretching, or the whole strip from cap
    // tip to cap tip when revealing, so cuts uncover a texture that stays put.
    static float2 textureSpan(constant StrokeUniforms &u, thread const StrokeStripInfo &info, float2 piece) {
        return u.textureReveal != 0 ? float2(-info.endReach.x, info.length + info.endReach.y) : piece;
    }

    // Texture u at `x` along the strip: 0 to 1 across its span, or, along the whole path, across the
    // strip's share of it by length.
    static float textureU(constant StrokeUniforms &u, thread const StrokeStripInfo &info, float x, float2 piece) {
        const float2 span = textureSpan(u, info, piece);
        const float along = span.y > span.x ? (x - span.x) / (span.y - span.x) : 0.0;
        if (u.textureWholePath == 0) { return along; }
        if (!(info.total > 0.0)) { return 0.0; }
        return mix(info.offset / info.total, (info.offset + info.length) / info.total, along);
    }

    // How much texture u changes for each unit of distance along the line, so a cap's vertices
    // take their own u across it instead of all repeating its base's.
    static float textureStep(constant StrokeUniforms &u, thread const StrokeStripInfo &info, float2 piece) {
        const float2 span = textureSpan(u, info, piece);
        float step = span.y > span.x ? 1.0 / (span.y - span.x) : 0.0;
        if (u.textureWholePath != 0) { step *= info.total > 0.0 ? info.length / info.total : 0.0; }
        return step;
    }

    // The point at `index`, raised along `up` by how far along every strip it is, so a later part
    // draws over an earlier one; a closed strip stays level, at the height it starts.
    static float3 layeredPosition(device const uchar *positionData, constant StrokeUniforms &u, device const float *distances,
                                  thread const StrokeStripInfo &info, float3 up, uint index) {
        float3 position = rawPosition(positionData, u, index);
        if (u.layerDepth > 0.0 && info.total > 0.0) {
            const float along = info.closed ? info.offset : info.offset + distances[index];
            position += up * u.layerDepth * along / info.total;
        }
        return position;
    }

    // A cap at `center`, reaching along `outward`. Texture u runs on from `capU` at its base by
    // `uOutward` a unit of distance outward, kept within 0 to 1, as Stroke Geometry's caps do.
    static void emitCap(thread const StrokeOutput &out, constant StrokeUniforms &u, uint first, thread uint &written,
                        float3 center, float3 left, float3 outward, float halfWidth, float4 color, float capU, float uOutward) {
        if (u.cap == 1) {
            // Split at the line, as the segment it ends is, so the line's point is a vertex of both.
            const float3 reach = outward * halfWidth;
            const float3 a = ribPoint(center, left, halfWidth);
            const float3 b = ribPoint(center, -left, halfWidth);
            const float3 tip = center + reach;
            const float tipU = saturate(capU + uOutward * halfWidth);
            emitTriangle(out, first + written, a, center, tip, float2(capU, 1.0), float2(capU, 0.5), float2(tipU, 0.5), color, color, color);
            written += 1;
            emitTriangle(out, first + written, a, tip, a + reach, float2(capU, 1.0), float2(tipU, 0.5), float2(tipU, 1.0), color, color, color);
            written += 1;
            emitTriangle(out, first + written, center, b, b + reach, float2(capU, 0.5), float2(capU, 0.0), float2(tipU, 0.0), color, color, color);
            written += 1;
            emitTriangle(out, first + written, center, b + reach, tip, float2(capU, 0.5), float2(tipU, 0.0), float2(tipU, 0.5), color, color, color);
            written += 1;
        } else if (u.cap == 2) {
            for (uint step = 0; step < u.roundResolution; step++) {
                const float a0 = M_PI_F * float(step) / float(u.roundResolution);
                const float a1 = M_PI_F * float(step + 1) / float(u.roundResolution);
                // The arc starts and ends on the segment's own edge points, not near them.
                const float3 a = step == 0 ? ribPoint(center, left, halfWidth)
                                           : center + (left * cos(a0) + outward * sin(a0)) * halfWidth;
                const float3 b = step + 1 == u.roundResolution ? ribPoint(center, -left, halfWidth)
                                                               : center + (left * cos(a1) + outward * sin(a1)) * halfWidth;
                const float rimU0 = saturate(capU + uOutward * sin(a0) * halfWidth);
                const float rimU1 = saturate(capU + uOutward * sin(a1) * halfWidth);
                emitTriangle(out, first + written, center, a, b, float2(capU, 0.5),
                             float2(rimU0, 0.5 + 0.5 * cos(a0)), float2(rimU1, 0.5 + 0.5 * cos(a1)), color, color, color);
                written += 1;
            }
        }
    }

    // Everything point `id` draws, written from triangle `first` on; returns how many triangles.
    // Counting and emitting run this same function, so their numbers always agree.
    static uint strokePoint(uint id, uint first, thread StrokeOutput &out, constant StrokeUniforms &u,
                            device const uchar *positionData, device const uchar *colorData, device const uchar *sizeData,
                            device const uchar *orientationData, constant StrokeStrip *strips, device const float *distances, device const float2 *stripMeasures,
                            device const float *total, device const uint *previousDistinct, device const uint *nextDistinct,
                            uint active) {
        uint written = 0;
        // Layering lifts along the style's up; each part of the ribbon faces its own.
        const float3 up = normalize(u.up.xyz);

        StrokeStrip strip;
        const uint stripIndex = stripOf(id, strips, u, active, strip);
        if (stripIndex >= u.stripCount) { return 0; }

        StrokeStripInfo info;
        info.start = strip.start;
        info.count = strip.count;
        info.closed = strip.closed != 0 && strip.count > 2;
        info.length = stripMeasures[stripIndex].x;
        info.offset = stripMeasures[stripIndex].y;
        info.total = total[0];
        if (u.trimInOrder != 0) {
            info.trimFrom = u.trimStart * info.total - info.offset;
            info.trimTo = u.trimEnd * info.total - info.offset;
        } else {
            info.trimFrom = u.trimStart * info.length;
            info.trimTo = u.trimEnd * info.length;
        }
        // A trimmed or dashed loop is open where it was cut.
        const bool seamOpens = info.trimFrom > 0.0 || info.trimTo < info.length || u.dashing != 0;
        // A strip's own ends reach as far as its end points are wide; a cut, or a loop's opened
        // seam, as far as the style is, its width there being unknown to every other point.
        info.cutReach = u.cap != 0 ? 0.5 * u.width : 0.0;
        info.endReach = info.closed ? float2(seamOpens ? info.cutReach : 0.0)
            : (u.cap != 0 ? float2(readHalfWidth(sizeData, u, strip.start),
                                   readHalfWidth(sizeData, u, firstAtPlace(strip.start + strip.count - 1, strip.start, previousDistinct)))
                          : float2(0.0));

        const uint rawPrevious = previousDistinct[id];
        const uint rawNext = nextDistinct[id];
        const uint last = strip.start + strip.count - 1;
        const float2 endWidths = float2(readHalfWidth(sizeData, u, strip.start),
                                        readHalfWidth(sizeData, u, firstAtPlace(last, strip.start, previousDistinct)));
        // A point folded into an end draws nothing; its neighbours look past it.
        if (foldedIntoEnd(id, info, endWidths, distances, previousDistinct, nextDistinct)) { return written; }
        const uint previousIndex = rawPrevious == STROKE_NONE ? STROKE_NONE
            : unfoldedPrevious(id, info, endWidths, distances, previousDistinct, nextDistinct);
        const uint nextIndex = rawNext == STROKE_NONE ? STROKE_NONE
            : unfoldedNext(id, info, endWidths, distances, previousDistinct, nextDistinct);
        const float3 p = layeredPosition(positionData, u, distances, info, up, id);
        out.center = p;
        out.axis = float3(0.0);
        // Of points at one place the last draws, with the first's values, as Stroke Geometry keeps
        // it; the segment arriving here ends with them too, as it ends on the first.
        const uint here = firstAtPlace(id, strip.start, previousDistinct);
        const float halfWidth = readHalfWidth(sizeData, u, here);
        const float4 color = readColor(colorData, u, here);
        const float3 upHere = readUp(orientationData, u, here);

        // A strip whose points are all at one place is a dot when caps are round, drawn by its first point.
        if (previousIndex == STROKE_NONE && nextIndex == STROKE_NONE) {
            if (id == strip.start && u.cap == 2 && isVisible(u, info, 0.0)) {
                out.up = upHere;
                const float3 seed = abs(upHere.z) < 0.9 ? float3(0.0, 0.0, 1.0) : float3(1.0, 0.0, 0.0);
                const float3 across = normalize(cross(upHere, seed));
                const float3 along = cross(upHere, across);
                for (uint slice = 0; slice < u.dotTriangles; slice++) {
                    const float a0 = 2.0 * M_PI_F * float(slice) / float(u.dotTriangles);
                    const float a1 = 2.0 * M_PI_F * float(slice + 1) / float(u.dotTriangles);
                    const float2 r0 = float2(cos(a0), sin(a0));
                    const float2 r1 = float2(cos(a1), sin(a1));
                    emitTriangle(out, first + written, p,
                                 p + (across * r0.x + along * r0.y) * halfWidth,
                                 p + (across * r1.x + along * r1.y) * halfWidth,
                                 // As Stroke Geometry's dot: u along, v across, so the texture isn't turned.
                                 float2(0.5), 0.5 + 0.5 * r0.yx, 0.5 + 0.5 * r1.yx, color, color, color);
                    written += 1;
                }
            }
            return written;
        }

        // Of points at one place, the last draws the segment on and the join; the rest draw nothing.
        const bool wraps = info.closed && id == last && nextIndex == strip.start;
        if (nextIndex == STROKE_NONE || (rawNext != id + 1 && !wraps)) { return written; }

        const bool hasPrevious = previousIndex != STROKE_NONE;
        const float3 next = layeredPosition(positionData, u, distances, info, up, nextIndex);
        const float3 previous = hasPrevious ? layeredPosition(positionData, u, distances, info, up, previousIndex) : p;
        const float3 directionOut = normalize(next - p);
        const float3 directionIn = hasPrevious ? normalize(p - previous) : directionOut;
        // Each point faces its own up, so a segment twists from its first point's facing to its next's,
        // and both segments meeting at a point lie across the same up there: a twist alone leaves no
        // gap, and the join at a turn lies flat across that up.
        const float3 leftOut = sideVector(directionOut, upHere);
        const float3 leftOutEnd = sideVector(directionOut, readUp(orientationData, u, nextIndex));
        const float3 leftIn = sideVector(directionIn, upHere);
        // Gentle bends share a rib at each end of the segment, here and at the next point, computed
        // from the same values the next point's own thread uses, so both make it bit for bit alike.
        // Only where nothing cuts the strip: a trim or dash end is a cap, square to its segment.
        const bool uncut = info.trimFrom <= 0.0 && info.trimTo >= info.length && u.dashing == 0;
        const float3 ribHere = uncut && hasPrevious ? sharedRib(leftIn, leftOut) : float3(0.0);
        float3 ribNext = float3(0.0);
        const uint afterNext = unfoldedNext(nextIndex, info, endWidths, distances, previousDistinct, nextDistinct);
        if (uncut && afterNext != STROKE_NONE) {
            const float3 directionAfter = normalize(layeredPosition(positionData, u, distances, info, up, afterNext) - next);
            ribNext = sharedRib(leftOutEnd, sideVector(directionAfter, readUp(orientationData, u, nextIndex)));
        }
        const bool sharesRibHere = any(ribHere != float3(0.0));
        const float3 sideStart = sharesRibHere ? ribHere : leftOut;
        const float3 sideEnd = any(ribNext != float3(0.0)) ? ribNext : leftOutEnd;
        const float3 normalOut = cross(directionOut, leftOut);
        const float3 normalIn = cross(directionIn, leftIn);
        const float3 hubNormal = segmentUp(normalIn, normalOut);

        const float epsilon = 1e-5 * max(info.length, 1.0);
        const float segmentStart = distances[id];
        const float segmentEnd = wraps ? info.length : distances[nextIndex];
        const float segmentLength = max(segmentEnd - segmentStart, 1e-12);
        const float nextHalfWidth = readHalfWidth(sizeData, u, nextIndex);
        const float4 nextColor = readColor(colorData, u, nextIndex);

        // Whether the line runs on past each end of the segment, so the joins there cover it. At a
        // closed strip's start and end, it does unless a trim or dashes cut the loop open.
        const bool seamAtStart = info.closed && segmentStart <= epsilon;
        const bool seamAtEnd = info.closed && segmentEnd >= info.length - epsilon;
        const bool runsOnBefore = hasPrevious && (seamAtStart ? !seamOpens : isVisible(u, info, segmentStart - epsilon));
        const bool runsOnAfter = unfoldedNext(nextIndex, info, endWidths, distances, previousDistinct, nextDistinct) != STROKE_NONE
            && (seamAtEnd ? !seamOpens : isVisible(u, info, segmentEnd + epsilon));

        // The visible pieces of the segment, each capped where it was cut. Each piece follows at most
        // one gap, so the step bound always suffices; with the progress check, a cursor too large for
        // float precision can't loop forever.
        float cursor = max(segmentStart, info.trimFrom);
        const float limit = min(segmentEnd, info.trimTo);
        uint pieces = 0;
        const uint stepLimit = 2 * u.piecesPerSegment + 2;
        // At a dash's end the cursor can round to a hair short of its gap; that's the gap, not a
        // dash of no length, which would end the segment's dashes early.
        const float dashEndTolerance = min(epsilon, 0.5 * u.dashLength);
        for (uint step = 0; step < stepLimit && cursor < limit && pieces < u.piecesPerSegment; step++) {
            float pieceEnd = limit;
            if (u.dashing != 0) {
                const float position = dashPosition(u, cursor);
                if (position >= u.dashLength - dashEndTolerance) {
                    const float dashStart = cursor + (u.dashLength + u.gapLength - position);
                    if (!(dashStart > cursor)) { break; }
                    cursor = dashStart;
                    continue;
                }
                pieceEnd = min(limit, cursor + u.dashLength - position);
            }
            if (!(pieceEnd > cursor)) { break; }

            const float f0 = (cursor - segmentStart) / segmentLength;
            const float f1 = (pieceEnd - segmentStart) / segmentLength;
            const float3 c0 = alongSegment(p, next, f0);
            const float3 c1 = alongSegment(p, next, f1);
            const float h0 = alongSegment(halfWidth, nextHalfWidth, f0);
            const float h1 = alongSegment(halfWidth, nextHalfWidth, f1);
            const float4 k0 = alongSegment(color, nextColor, f0);
            const float4 k1 = alongSegment(color, nextColor, f1);
            const float2 piece = pieceAround(u, info, cursor);
            const float u0 = textureU(u, info, cursor, piece);
            const float u1 = textureU(u, info, pieceEnd, piece);
            const float3 l0 = sideAlong(sideStart, sideEnd, f0, directionOut);
            const float3 l1 = sideAlong(sideStart, sideEnd, f1, directionOut);
            const float3 n0 = cross(directionOut, l0);
            const float3 n1 = cross(directionOut, l1);

            // In sections, each twisting at most an eighth of a turn and wound by its own facing, so
            // a twist of any angle stays one continuous ribbon: a single section twisting further
            // folds over, and its triangles would face different ways. Each section's ends are
            // computed alike by the sections either side, so they share their vertices exactly.
            const uint sections = twistSections(sideStart, sideEnd);
            for (uint section = 0; section < sections; section++) {
                const float t0 = float(section) / float(sections);
                const float t1 = float(section + 1) / float(sections);
                const float fa = section == 0 ? f0 : mix(f0, f1, t0);
                const float fb = section + 1 == sections ? f1 : mix(f0, f1, t1);
                const float3 ca = section == 0 ? c0 : alongSegment(p, next, fa);
                const float3 cb = section + 1 == sections ? c1 : alongSegment(p, next, fb);
                const float ha = section == 0 ? h0 : alongSegment(halfWidth, nextHalfWidth, fa);
                const float hb = section + 1 == sections ? h1 : alongSegment(halfWidth, nextHalfWidth, fb);
                const float4 ka = section == 0 ? k0 : alongSegment(color, nextColor, fa);
                const float4 kb = section + 1 == sections ? k1 : alongSegment(color, nextColor, fb);
                const float ua = section == 0 ? u0 : mix(u0, u1, t0);
                const float ub = section + 1 == sections ? u1 : mix(u0, u1, t1);
                const float3 la = section == 0 ? l0 : sideAlong(sideStart, sideEnd, fa, directionOut);
                const float3 lb = section + 1 == sections ? l1 : sideAlong(sideStart, sideEnd, fb, directionOut);
                const float3 na = cross(directionOut, la);
                const float3 nb = cross(directionOut, lb);

                // Each vertex's normal turns with the twist.
                out.up = segmentUp(normalize(na), normalize(nb));
                out.center = ca;
                out.axis = directionOut;
                out.normalStart = na;
                out.normalEnd = nb;
                out.span = distance(ca, cb);
                const float3 leftA = ribPoint(ca, la, ha);
                const float3 rightA = ribPoint(ca, -la, ha);
                const float3 leftB = ribPoint(cb, lb, hb);
                const float3 rightB = ribPoint(cb, -lb, hb);
                // Split at the line itself, as Stroke Geometry's are: the joins and caps fan from the
                // point, so it must be a vertex of the segment too. A point in the middle of another
                // triangle's edge (a T-junction) is outside the rasterizer's no-gaps rule, and lets
                // single texels of a shadow map through.
                const float2 middleA = float2(ua, 0.5);
                const float2 middleB = float2(ub, 0.5);
                emitTriangle(out, first + written, leftA, ca, cb, float2(ua, 1.0), middleA, middleB, ka, ka, kb);
                written += 1;
                emitTriangle(out, first + written, leftA, cb, leftB, float2(ua, 1.0), middleB, float2(ub, 1.0), ka, kb, kb);
                written += 1;
                emitTriangle(out, first + written, ca, rightA, rightB, middleA, float2(ua, 0.0), float2(ub, 0.0), ka, ka, kb);
                written += 1;
                emitTriangle(out, first + written, ca, rightB, cb, middleA, float2(ub, 0.0), middleB, ka, kb, kb);
                written += 1;
            }

            // Each cap faces the way the ribbon does where it was cut.
            out.axis = float3(0.0);
            out.span = 0.0;
            if (cursor > segmentStart + epsilon || !runsOnBefore) {
                out.up = n0;
                out.center = c0;
                emitCap(out, u, first, written, c0, l0, -directionOut, h0, k0, u0, -textureStep(u, info, piece));
            }
            if (pieceEnd < segmentEnd - epsilon || !runsOnAfter) {
                out.up = n1;
                out.center = c1;
                emitCap(out, u, first, written, c1, l1, directionOut, h1, k1, u1, textureStep(u, info, piece));
            }
            pieces += 1;
            cursor = pieceEnd;
        }

        // The join fills the outer side of the turn where the line runs through this point.
        out.up = hubNormal;
        out.center = p;
        out.axis = float3(0.0);
        const bool runsThrough = seamAtStart ? !seamOpens : (isVisible(u, info, segmentStart - epsilon) && isVisible(u, info, segmentStart + epsilon));
        if (hasPrevious && runsThrough && !sharesRibHere) {
            const float turn = dot(cross(directionIn, directionOut), hubNormal);
            if (abs(turn) > 1e-5 || dot(directionIn, directionOut) < 0.0) {
                const float side = turn > 0.0 ? -1.0 : 1.0;
                const float3 offsetIn = leftIn * side * halfWidth;
                const float3 offsetOut = leftOut * side * halfWidth;
                // The two segments' own edge points here, made as they make them.
                const float3 edgeIn = ribPoint(p, leftIn * side, halfWidth);
                const float3 edgeOut = ribPoint(p, leftOut * side, halfWidth);
                const float uHere = textureU(u, info, segmentStart, pieceAround(u, info, segmentStart));
                const float2 center = float2(uHere, 0.5);
                const float2 outer = float2(uHere, side > 0.0 ? 1.0 : 0.0);
                bool bevel = u.join == 1;
                if (u.join == 0) {
                    const float3 bisector = offsetIn + offsetOut;
                    const float cosine = length(bisector) > 1e-6 ? dot(normalize(bisector), normalize(offsetIn)) : 0.0;
                    const float miterLength = cosine > 1e-4 ? halfWidth / cosine : INFINITY;
                    if (miterLength <= halfWidth * u.miterLimit) {
                        const float3 tip = p + normalize(bisector) * miterLength;
                        emitTriangle(out, first + written, p, edgeIn, tip, center, outer, outer, color, color, color);
                        written += 1;
                        emitTriangle(out, first + written, p, tip, edgeOut, center, outer, outer, color, color, color);
                        written += 1;
                    } else {
                        bevel = true;
                    }
                }
                if (bevel) {
                    emitTriangle(out, first + written, p, edgeIn, edgeOut, center, outer, outer, color, color, color);
                    written += 1;
                } else if (u.join == 2) {
                    // Turn from the incoming offset to the outgoing one, around the axis that carries
                    // one onto the other, so the arc ends on the outgoing edge. An exact reversal has
                    // no shorter way round, so it bulges forward, the way the line was going.
                    const float3 from = normalize(offsetIn);
                    const float3 to = normalize(offsetOut);
                    const float angle = acos(clamp(dot(from, to), -1.0, 1.0));
                    float3 turnAxis = cross(from, to);
                    if (length(turnAxis) < 1e-5) { turnAxis = cross(from, directionIn); }
                    turnAxis = length(turnAxis) > 1e-6 ? normalize(turnAxis) : hubNormal;
                    for (uint slice = 0; slice < u.roundResolution; slice++) {
                        // The arc starts and ends on the segments' own edge points, not near them.
                        const float3 a = slice == 0 ? edgeIn
                            : p + rotateAround(offsetIn, turnAxis, angle * float(slice) / float(u.roundResolution));
                        const float3 b = slice + 1 == u.roundResolution ? edgeOut
                            : p + rotateAround(offsetIn, turnAxis, angle * float(slice + 1) / float(u.roundResolution));
                        emitTriangle(out, first + written, p, a, b, center, outer, outer, color, color, color);
                        written += 1;
                    }
                }
            }
        }
        return written;
    }

    kernel void countStrokeKernel(device const uchar *positionData [[buffer(0)]],
                                  device const uchar *colorData [[buffer(1)]],
                                  device const uchar *sizeData [[buffer(2)]],
                                  constant StrokeStrip *strips [[buffer(3)]],
                                  constant StrokeUniforms &u [[buffer(4)]],
                                  device const float *distances [[buffer(9)]],
                                  device const float2 *stripMeasures [[buffer(10)]],
                                  device const float *total [[buffer(11)]],
                                  device uint *counts [[buffer(12)]],
                                  device const uint *previousDistinct [[buffer(16)]],
                                  device const uint *nextDistinct [[buffer(17)]],
                                  device const uint *gpuCount [[buffer(22)]],
                                  device const uchar *orientationData [[buffer(23)]],
                                  uint id [[thread_position_in_grid]]) {
        if (id >= u.pointCount) { return; }
        StrokeOutput out = { nullptr, nullptr, nullptr, nullptr, true, 0, normalize(u.up.xyz),
                             float3(0.0), float3(0.0), u.bendCosine, u.bendSine, float3(0.0), float3(0.0), 0.0 };
        counts[id] = strokePoint(id, 0, out, u, positionData, colorData, sizeData, orientationData, strips, distances, stripMeasures, total,
                                 previousDistinct, nextDistinct, activePointCount(u, gpuCount));
    }

    // Each point's offset within its block of STROKE_SCAN_BLOCK, and each block's sum.
    kernel void scanStrokeBlocksKernel(constant StrokeUniforms &u [[buffer(4)]],
                                       device const uint *counts [[buffer(12)]],
                                       device uint *offsets [[buffer(13)]],
                                       device uint *blockSums [[buffer(14)]],
                                       uint id [[thread_position_in_grid]],
                                       uint local [[thread_position_in_threadgroup]],
                                       uint block [[threadgroup_position_in_grid]]) {
        threadgroup uint sums[STROKE_SCAN_BLOCK];
        const uint value = id < u.pointCount ? counts[id] : 0;
        sums[local] = value;
        threadgroup_barrier(mem_flags::mem_threadgroup);
        for (uint stride = 1; stride < STROKE_SCAN_BLOCK; stride *= 2) {
            const uint add = local >= stride ? sums[local - stride] : 0;
            threadgroup_barrier(mem_flags::mem_threadgroup);
            sums[local] += add;
            threadgroup_barrier(mem_flags::mem_threadgroup);
        }
        if (id < u.pointCount) { offsets[id] = sums[local] - value; }
        if (local == STROKE_SCAN_BLOCK - 1) { blockSums[block] = sums[local]; }
    }

    // Each block's offset, and the draw's vertex count, kept within the capacity; one thread.
    kernel void scanStrokeSumsKernel(constant StrokeUniforms &u [[buffer(4)]],
                                     device uint *blockSums [[buffer(14)]],
                                     device uint4 *drawArguments [[buffer(15)]],
                                     uint id [[thread_position_in_grid]]) {
        if (id != 0) { return; }
        uint running = 0;
        for (uint block = 0; block < u.blockCount; block++) {
            const uint sum = blockSums[block];
            blockSums[block] = running;
            running += sum;
        }
        // Vertex count, instance count, first vertex, first instance.
        drawArguments[0] = uint4(min(running, u.capacityTriangles) * 3, 1, 0, 0);
    }

    kernel void emitStrokeKernel(device const uchar *positionData [[buffer(0)]],
                                 device const uchar *colorData [[buffer(1)]],
                                 device const uchar *sizeData [[buffer(2)]],
                                 constant StrokeStrip *strips [[buffer(3)]],
                                 constant StrokeUniforms &u [[buffer(4)]],
                                 device float4 *outPositions [[buffer(5)]],
                                 device float4 *outNormals [[buffer(6)]],
                                 device float2 *outTexcoords [[buffer(7)]],
                                 device float4 *outColors [[buffer(8)]],
                                 device const float *distances [[buffer(9)]],
                                 device const float2 *stripMeasures [[buffer(10)]],
                                 device const float *total [[buffer(11)]],
                                 device const uint *offsets [[buffer(13)]],
                                 device const uint *blockSums [[buffer(14)]],
                                 device const uint *previousDistinct [[buffer(16)]],
                                 device const uint *nextDistinct [[buffer(17)]],
                                 device const uint *gpuCount [[buffer(22)]],
                                 device const uchar *orientationData [[buffer(23)]],
                                 uint id [[thread_position_in_grid]]) {
        if (id >= u.pointCount) { return; }
        StrokeOutput out = { outPositions, outNormals, outTexcoords, outColors, false, u.capacityTriangles, normalize(u.up.xyz),
                             float3(0.0), float3(0.0), u.bendCosine, u.bendSine, float3(0.0), float3(0.0), 0.0 };
        const uint first = blockSums[id / STROKE_SCAN_BLOCK] + offsets[id];
        strokePoint(id, first, out, u, positionData, colorData, sizeData, orientationData, strips, distances, stripMeasures, total,
                    previousDistinct, nextDistinct, activePointCount(u, gpuCount));
    }
    """
}
