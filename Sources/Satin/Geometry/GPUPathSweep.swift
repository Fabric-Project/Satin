//
//  GPUPathSweep.swift
//  Satin
//

import Metal
import simd

/// Sweeps a profile along each stroke of published points on the GPU, with no readback: tubes,
/// rails and extrusions that follow a path.
///
/// The profile is a closed polygon of 2D points in the plane across the path. Each point of a stroke
/// places one ring of it, in a frame transported along the stroke (`GPUPathFrames`), so rings never
/// flip or spin about the path. Where the path bends, the ring lies in the plane bisecting the bend,
/// stretched across it by up to 4 times so the tube keeps its width instead of pinching. Rings
/// next to each other along a stroke are joined by side quads. An open stroke is capped at each end
/// by a flat fan around its point, which fills any profile whose edges are all seen from its origin.
/// Where an open stroke ends at the place the next stroke starts, both ends lie in the plane bisecting
/// the two, as a bend's ring does, so their caps meet flush at an angle instead of overlapping.
/// A closed stroke wraps with no seam: the twist transport leaves at its end is spread along it.
///
/// Strokes are as `GPUStrokeMeasure` finds them: they start at the first point and wherever
/// `.strokeStart` is nonzero, and close where the last point repeats the first exactly, or all close
/// with `closesAll`. Branches are separate strokes: start them inside their parent and they overlap
/// it, as nothing is welded. Each point's `.size`, when present, multiplies the radius, and its
/// `.color` colors its ring. Its `.normal`, or else its `.rotation` turning +y, is the way the
/// profile's +y faces, in place of the transported frame.
///
/// Every point writes the same number of triangles, `trianglesPerPoint(profileCapacity:)`: one side
/// quad and one cap triangle per profile edge. Those it doesn't draw (past a stroke's end, profile
/// points past its count, caps of points that aren't at an open stroke's end) collapse to nothing,
/// so no pass counts them. The result is Points holding a triangle list (position, normal, texture
/// coordinate, color) whose count the GPU wrote (`Points.drawArguments`): draw it with
/// `Geometry(context:points:primitiveType: .triangle)` and any material. Texture u runs around the
/// profile, v along each stroke from 0 to 1. Point `i`'s triangles for profile edge `j` start at
/// vertex `(i * profileCapacity + j) * 9`: two side triangles, then the cap triangle.
///
/// The caller compiles `source` (`functionNames`) and passes the pipelines to `encode`.
public enum GPUPathSweep {
    /// The kernels `Pipelines(_:)` takes, in order: its own, then `GPUStrokeMeasure`'s, then
    /// `GPUPathFrames`'.
    public static let functionNames = [
        "sweepProfileKernel", "sweepTangentsKernel", "sweepFinishFramesKernel", "sweepEmitKernel", "sweepDrawKernel",
    ] + GPUStrokeMeasure.functionNames + GPUPathFrames.functionNames

    public struct Pipelines {
        let profile: MTLComputePipelineState
        let tangents: MTLComputePipelineState
        let finishFrames: MTLComputePipelineState
        let emit: MTLComputePipelineState
        let draw: MTLComputePipelineState
        let measure: GPUStrokeMeasure.Pipelines
        let frames: GPUPathFrames.Pipelines

        /// The pipelines of `functionNames`, in that order; nil for another number, or a device that
        /// can't run a block of a scan in one threadgroup.
        public init?(_ pipelines: [MTLComputePipelineState]) {
            let ownCount = 5
            let measureEnd = ownCount + GPUStrokeMeasure.functionNames.count
            guard pipelines.count == GPUPathSweep.functionNames.count,
                  let measure = GPUStrokeMeasure.Pipelines(pipelines[ownCount ..< measureEnd]),
                  let frames = GPUPathFrames.Pipelines(Array(pipelines[measureEnd...]))
            else { return nil }
            profile = pipelines[0]
            tangents = pipelines[1]
            finishFrames = pipelines[2]
            emit = pipelines[3]
            draw = pipelines[4]
            self.measure = measure
            self.frames = frames
        }
    }

    public struct Options: Equatable {
        /// The profile's scale; each point's `.size` multiplies it.
        public var radius: Float
        /// Whether open strokes are capped at their ends.
        public var caps: Bool
        /// Whether every stroke of three or more points closes.
        public var closesAll: Bool

        public init(radius: Float, caps: Bool, closesAll: Bool) {
            self.radius = radius
            self.caps = caps
            self.closesAll = closesAll
        }
    }

    /// The profile: a closed polygon of points, x and y in their first two float32 components, either
    /// way round. A last point that repeats the first, as a closed path's does, is left out. `count`
    /// is a count a GPU pass wrote, at most `capacity`; nil sweeps `capacity`.
    public struct Profile {
        public let attribute: PublishedAttribute
        public let capacity: Int
        public let count: PointsDrawArguments?

        public init(attribute: PublishedAttribute, capacity: Int, count: PointsDrawArguments?) {
            self.attribute = attribute
            self.capacity = min(capacity, attribute.count)
            self.count = count
        }
    }

    public enum SweepError: Error, Equatable {
        /// An attribute isn't float32 with enough components, aligned to 4 bytes; stroke starts must
        /// be uint8.
        case unsupportedLayout(AttributeName)
        /// The profile isn't float32 with at least two components, aligned to 4 bytes.
        case unsupportedProfileLayout
        /// The sweep would need more vertices than `GPUStrokeTessellation.maximumVertexCount(device:)`.
        case tooManyVertices(Int)
    }

    /// The triangles every point writes for a profile of up to `profileCapacity` points.
    public static func trianglesPerPoint(profileCapacity: Int) -> Int {
        3 * profileCapacity
    }

    private struct Uniforms {
        var pointCount: UInt32
        var profileCapacity: UInt32
        var hasGPUCount: UInt32
        var hasProfileCount: UInt32
        var caps: UInt32
        var closesAll: UInt32
        var hasColors: UInt32
        var hasSizes: UInt32
        /// 0 transports frames; 1 faces each profile's +y its point's `.normal`; 2 its `.rotation` turning +y.
        var orientation: UInt32
        var positionStride: UInt32
        var positionOffset: UInt32
        var colorStride: UInt32
        var colorOffset: UInt32
        var sizeStride: UInt32
        var sizeOffset: UInt32
        var orientationStride: UInt32
        var orientationOffset: UInt32
        var profileStride: UInt32
        var profileOffset: UInt32
        var reserved0: UInt32 = 0
        var radius: Float
        var reserved1: UInt32 = 0
        var reserved2: UInt32 = 0
        var reserved3: UInt32 = 0
    }

    /// Encodes the sweep of `profile` along `points` into `commandBuffer` and returns it, or nil when
    /// there is nothing to draw: no points, a profile of fewer than three points, or no radius.
    public static func encode(points: Points, profile: Profile, options: Options, pipelines: Pipelines,
                              commandBuffer: MTLCommandBuffer, allocator: GPUAllocator) throws -> Points?
    {
        let pointCount = points.count
        let profileCapacity = profile.capacity
        let radius = options.radius.isFinite ? options.radius : 0
        guard pointCount >= 1, profileCapacity >= 3, radius > 0 else { return nil }

        let position = points.position
        try check(position.layout, minimumComponents: 3, key: .position)
        let color = points.attribute(.color)
        if let color { try check(color.layout, minimumComponents: 4, key: .color) }
        let size = points.attribute(.size)
        if let size { try check(size.layout, minimumComponents: 1, key: .size) }
        let normal = points.attribute(.normal)
        if let normal { try check(normal.layout, minimumComponents: 3, key: .normal) }
        let rotation = normal == nil ? points.attribute(.rotation) : nil
        if let rotation { try check(rotation.layout, minimumComponents: 4, key: .rotation) }
        let orientation = normal ?? rotation
        if let strokeStart = points.attribute(.strokeStart), strokeStart.layout.scalar != .uint8 {
            throw SweepError.unsupportedLayout(.strokeStart)
        }
        let profileLayout = profile.attribute.layout
        guard profileLayout.scalar == .float32, profileLayout.components >= 2,
              profileLayout.byteStride % 4 == 0, profileLayout.byteOffset % 4 == 0
        else { throw SweepError.unsupportedProfileLayout }

        let vertexCapacity = pointCount * trianglesPerPoint(profileCapacity: profileCapacity) * 3
        guard vertexCapacity <= GPUStrokeTessellation.maximumVertexCount(device: allocator.device) else {
            throw SweepError.tooManyVertices(vertexCapacity)
        }

        let float4Stride = MemoryLayout<simd_float4>.stride
        let float2Stride = MemoryLayout<simd_float2>.stride
        let positions = try allocator.makeBuffer(length: vertexCapacity * float4Stride, memoryClass: .gpuOnly, label: "Sweep Positions")
        let normals = try allocator.makeBuffer(length: vertexCapacity * float4Stride, memoryClass: .gpuOnly, label: "Sweep Normals")
        let texcoords = try allocator.makeBuffer(length: vertexCapacity * float2Stride, memoryClass: .gpuOnly, label: "Sweep Texcoords")
        let colors = try allocator.makeBuffer(length: vertexCapacity * float4Stride, memoryClass: .gpuOnly, label: "Sweep Colors")
        let drawArguments = try allocator.makeBuffer(length: MemoryLayout<MTLDrawPrimitivesIndirectArguments>.stride, memoryClass: .gpuOnly,
                                                     label: "Sweep Draw Arguments")
        // This frame's working storage: the profile turned counterclockwise with its normals, its
        // count, and per point its tangent and miter, the way its bend turns, its stroke's first
        // point, and its final frame.
        let profileVertices = try allocator.makeBuffer(length: profileCapacity * float4Stride, memoryClass: .gpuOnly, label: "Sweep Profile")
        let profileInfo = try allocator.makeBuffer(length: MemoryLayout<simd_uint4>.stride, memoryClass: .gpuOnly, label: "Sweep Profile Count")
        let tangents = try allocator.makeBuffer(length: pointCount * float4Stride, memoryClass: .gpuOnly, label: "Sweep Tangents")
        let bendAxes = try allocator.makeBuffer(length: pointCount * float4Stride, memoryClass: .gpuOnly, label: "Sweep Bend Axes")
        let strokeFirsts = try allocator.makeBuffer(length: pointCount * MemoryLayout<UInt32>.stride, memoryClass: .gpuOnly,
                                                    label: "Sweep Stroke Firsts")
        let finalFrames = try allocator.makeBuffer(length: pointCount * float4Stride, memoryClass: .gpuOnly, label: "Sweep Frames")

        var uniforms = Uniforms(pointCount: UInt32(pointCount),
                                profileCapacity: UInt32(profileCapacity),
                                hasGPUCount: points.drawArguments == nil ? 0 : 1,
                                hasProfileCount: profile.count == nil ? 0 : 1,
                                caps: options.caps ? 1 : 0,
                                closesAll: options.closesAll ? 1 : 0,
                                hasColors: color == nil ? 0 : 1,
                                hasSizes: size == nil ? 0 : 1,
                                orientation: normal != nil ? 1 : (rotation != nil ? 2 : 0),
                                positionStride: UInt32(position.layout.byteStride),
                                positionOffset: UInt32(position.layout.byteOffset),
                                colorStride: UInt32(color?.layout.byteStride ?? 0),
                                colorOffset: UInt32(color?.layout.byteOffset ?? 0),
                                sizeStride: UInt32(size?.layout.byteStride ?? 0),
                                sizeOffset: UInt32(size?.layout.byteOffset ?? 0),
                                orientationStride: UInt32(orientation?.layout.byteStride ?? 0),
                                orientationOffset: UInt32(orientation?.layout.byteOffset ?? 0),
                                profileStride: UInt32(profileLayout.byteStride),
                                profileOffset: UInt32(profileLayout.byteOffset),
                                radius: radius)

        guard let encoder = commandBuffer.makeComputeCommandEncoder() else { return nil }
        encoder.label = "Sweep Paths"
        guard let measures = try GPUStrokeMeasure.encode(points: points, closesAll: options.closesAll, pipelines: pipelines.measure,
                                                         encoder: encoder, allocator: allocator)
        else {
            encoder.endEncoding()
            return nil
        }

        // The measure and frame passes bind their own buffers, so the sweep's are bound after each.
        func bindSweep(frames: MTLBuffer?) {
            encoder.setBuffer(position.buffer, offset: 0, index: 0)
            // Unused inputs are bound to the positions, which the kernels never read as them.
            encoder.setBuffer(color?.buffer ?? position.buffer, offset: 0, index: 1)
            encoder.setBuffer(size?.buffer ?? position.buffer, offset: 0, index: 2)
            encoder.setBuffer(measures.records, offset: 0, index: 3)
            encoder.setBytes(&uniforms, length: MemoryLayout<Uniforms>.stride, index: 4)
            encoder.setBuffer(positions, offset: 0, index: 5)
            encoder.setBuffer(normals, offset: 0, index: 6)
            encoder.setBuffer(texcoords, offset: 0, index: 7)
            encoder.setBuffer(colors, offset: 0, index: 8)
            encoder.setBuffer(measures.distances, offset: 0, index: 9)
            encoder.setBuffer(measures.strokeMeasures, offset: 0, index: 10)
            encoder.setBuffer(measures.previousDistinct, offset: 0, index: 11)
            encoder.setBuffer(measures.nextDistinct, offset: 0, index: 12)
            encoder.setBuffer(tangents, offset: 0, index: 13)
            encoder.setBuffer(bendAxes, offset: 0, index: 14)
            encoder.setBuffer(strokeFirsts, offset: 0, index: 15)
            encoder.setBuffer(frames ?? finalFrames, offset: 0, index: 16)
            encoder.setBuffer(finalFrames, offset: 0, index: 17)
            encoder.setBuffer(profile.attribute.buffer, offset: 0, index: 18)
            encoder.setBuffer(profileVertices, offset: 0, index: 19)
            encoder.setBuffer(profileInfo, offset: 0, index: 20)
            encoder.setBuffer(drawArguments, offset: 0, index: 21)
            if let inputArguments = points.drawArguments {
                encoder.setBuffer(inputArguments.buffer, offset: inputArguments.offset, index: 22)
            } else {
                encoder.setBuffer(position.buffer, offset: 0, index: 22)
            }
            encoder.setBuffer(orientation?.buffer ?? position.buffer, offset: 0, index: 23)
            if let profileCount = profile.count {
                encoder.setBuffer(profileCount.buffer, offset: profileCount.offset, index: 24)
            } else {
                encoder.setBuffer(position.buffer, offset: 0, index: 24)
            }
        }
        // A serial encoder runs the passes in order, each seeing the last one's writes.
        func dispatch(_ pipeline: MTLComputePipelineState, threads: Int) {
            encoder.setComputePipelineState(pipeline)
            encoder.dispatchThreads(MTLSize(width: threads, height: 1, depth: 1),
                                    threadsPerThreadgroup: MTLSize(width: min(pipeline.maxTotalThreadsPerThreadgroup, 64), height: 1, depth: 1))
        }

        bindSweep(frames: nil)
        dispatch(pipelines.profile, threads: 1)
        dispatch(pipelines.tangents, threads: pointCount)
        guard let frames = try GPUPathFrames.encode(tangents: tangents, strokeFirsts: strokeFirsts, pointCount: pointCount,
                                                    activeCount: points.drawArguments, pipelines: pipelines.frames, encoder: encoder,
                                                    allocator: allocator)
        else {
            encoder.endEncoding()
            return nil
        }
        bindSweep(frames: frames)
        dispatch(pipelines.finishFrames, threads: pointCount)
        // One thread per point and profile edge.
        encoder.setComputePipelineState(pipelines.emit)
        let width = min(profileCapacity, 32)
        encoder.dispatchThreads(MTLSize(width: profileCapacity, height: pointCount, depth: 1),
                                threadsPerThreadgroup: MTLSize(width: width, height: max(min(pipelines.emit.maxTotalThreadsPerThreadgroup, 64) / width, 1),
                                                               depth: 1))
        dispatch(pipelines.draw, threads: 1)
        encoder.endEncoding()

        let float3Layout = AttributeLayout(scalar: .float32, components: 3, byteOffset: 0, byteStride: float4Stride)
        return try Points(attributes: [
            (.position, PublishedAttribute(adopting: positions, layout: float3Layout, count: vertexCapacity)),
            (.normal, PublishedAttribute(adopting: normals, layout: float3Layout, count: vertexCapacity)),
            (.texcoord, PublishedAttribute(adopting: texcoords,
                                           layout: AttributeLayout(scalar: .float32, components: 2, byteOffset: 0, byteStride: float2Stride),
                                           count: vertexCapacity)),
            (.color, PublishedAttribute(adopting: colors,
                                        layout: AttributeLayout(scalar: .float32, components: 4, byteOffset: 0, byteStride: float4Stride),
                                        count: vertexCapacity)),
        ], bounds: .unknown, drawArguments: try PointsDrawArguments(buffer: drawArguments, offset: 0))
    }

    private static func check(_ layout: AttributeLayout, minimumComponents: Int, key: AttributeName) throws {
        guard layout.scalar == .float32, layout.components >= minimumComponents,
              layout.byteStride % 4 == 0, layout.byteOffset % 4 == 0
        else { throw SweepError.unsupportedLayout(key) }
    }

    public static let source = GPUStrokeMeasure.source + "\n" + GPUPathFrames.source + "\n" + """
    #include <metal_stdlib>
    using namespace metal;

    // Rings stretch across a bend by at most this, so a hairpin can't blow up.
    #define SWEEP_MAXIMUM_MITER 4.0

    struct SweepUniforms {
        uint pointCount;
        uint profileCapacity;
        uint hasGPUCount;
        uint hasProfileCount;
        uint caps;
        uint closesAll;
        uint hasColors;
        uint hasSizes;
        uint orientation;
        uint positionStride;
        uint positionOffset;
        uint colorStride;
        uint colorOffset;
        uint sizeStride;
        uint sizeOffset;
        uint orientationStride;
        uint orientationOffset;
        uint profileStride;
        uint profileOffset;
        uint reserved0;
        float radius;
        uint reserved1;
        uint reserved2;
        uint reserved3;
    };

    static float3 sweepPosition(device const uchar *data, constant SweepUniforms &u, uint index) {
        return strokePosition(data, u.positionOffset, u.positionStride, index);
    }

    static float4 sweepColor(device const uchar *data, constant SweepUniforms &u, uint index) {
        if (u.hasColors == 0) { return float4(1.0); }
        device const float *value = (device const float *)(data + u.colorOffset + index * u.colorStride);
        return float4(value[0], value[1], value[2], value[3]);
    }

    static float sweepScale(device const uchar *data, constant SweepUniforms &u, uint index) {
        if (u.hasSizes == 0) { return u.radius; }
        return u.radius * *(device const float *)(data + u.sizeOffset + index * u.sizeStride);
    }

    static float2 sweepProfilePoint(device const uchar *data, constant SweepUniforms &u, uint index) {
        device const float *value = (device const float *)(data + u.profileOffset + index * u.profileStride);
        return float2(value[0], value[1]);
    }

    static float3 sweepRotate(float4 q, float3 v) {
        return v + 2.0 * cross(q.xyz, cross(q.xyz, v) + q.w * v);
    }

    static float3 sweepNormalized(float3 v) {
        const float lengthSquared = dot(v, v);
        return lengthSquared > 1e-20 ? v * rsqrt(lengthSquared) : float3(0.0);
    }

    static float2 sweepNormalized(float2 v) {
        const float lengthSquared = dot(v, v);
        return lengthSquared > 1e-20 ? v * rsqrt(lengthSquared) : float2(0.0);
    }

    // The rotation taking local x, y and z to the unit, perpendicular `x`, `y` and `z`.
    static float4 sweepQuaternionFromBasis(float3 x, float3 y, float3 z) {
        const float trace = x.x + y.y + z.z;
        float4 q;
        if (trace > 0.0) {
            const float s = sqrt(trace + 1.0) * 2.0;
            q = float4((y.z - z.y) / s, (z.x - x.z) / s, (x.y - y.x) / s, 0.25 * s);
        } else if (x.x > y.y && x.x > z.z) {
            const float s = sqrt(1.0 + x.x - y.y - z.z) * 2.0;
            q = float4(0.25 * s, (y.x + x.y) / s, (z.x + x.z) / s, (y.z - z.y) / s);
        } else if (y.y > z.z) {
            const float s = sqrt(1.0 + y.y - x.x - z.z) * 2.0;
            q = float4((y.x + x.y) / s, 0.25 * s, (z.y + y.z) / s, (z.x - x.z) / s);
        } else {
            const float s = sqrt(1.0 + z.z - x.x - y.y) * 2.0;
            q = float4((z.x + x.z) / s, (z.y + y.z) / s, 0.25 * s, (x.y - y.x) / s);
        }
        return normalize(q);
    }

    // The profile's count, and its points turned counterclockwise with their outward normals, each
    // the average of its two edges'; one thread. A last point that repeats the first, as a closed
    // path's does, is left out. A profile of fewer than three points counts none.
    kernel void sweepProfileKernel(constant SweepUniforms &u [[buffer(4)]],
                                   device const uchar *profileData [[buffer(18)]],
                                   device float4 *profileVertices [[buffer(19)]],
                                   device uint4 *profileInfo [[buffer(20)]],
                                   device const uint *profileCount [[buffer(24)]],
                                   uint id [[thread_position_in_grid]]) {
        if (id != 0) { return; }
        uint live = u.hasProfileCount != 0 ? min(profileCount[0], u.profileCapacity) : u.profileCapacity;
        if (live > 3 && all(sweepProfilePoint(profileData, u, live - 1) == sweepProfilePoint(profileData, u, 0))) {
            live -= 1;
        }
        if (live < 3) {
            profileInfo[0] = uint4(0);
            return;
        }
        float twiceArea = 0.0;
        for (uint index = 0; index < live; index++) {
            const float2 a = sweepProfilePoint(profileData, u, index);
            const float2 b = sweepProfilePoint(profileData, u, index + 1 == live ? 0 : index + 1);
            twiceArea += a.x * b.y - b.x * a.y;
        }
        const bool clockwise = twiceArea < 0.0;
        for (uint index = 0; index < live; index++) {
            profileVertices[index] = float4(sweepProfilePoint(profileData, u, clockwise ? live - 1 - index : index), 0.0, 0.0);
        }
        for (uint index = 0; index < live; index++) {
            const float2 here = profileVertices[index].xy;
            const float2 before = profileVertices[index == 0 ? live - 1 : index - 1].xy;
            const float2 after = profileVertices[index + 1 == live ? 0 : index + 1].xy;
            const float2 incoming = here - before;
            const float2 outgoing = after - here;
            const float2 normalIn = sweepNormalized(float2(incoming.y, -incoming.x));
            const float2 normalOut = sweepNormalized(float2(outgoing.y, -outgoing.x));
            const float2 averaged = sweepNormalized(normalIn + normalOut);
            profileVertices[index].zw = all(averaged == 0.0) ? normalOut : averaged;
        }
        profileInfo[0] = uint4(live, 0, 0, 0);
    }

    // The way an open stroke runs on from, or into, point `neighbor`: from the next stroke's start, or
    // the previous stroke's end, when that stroke is open and at `here`; zero otherwise.
    static float3 sweepJoinedDirection(uint neighbor, float3 here, bool following, device const uchar *positionData,
                                       constant StrokeStrip *strips, constant SweepUniforms &u, uint active,
                                       device const uint *previousDistinct, device const uint *nextDistinct) {
        if (neighbor >= active) { return float3(0.0); }
        StrokeStrip other;
        if (strokeOf(neighbor, strips, u.closesAll, u.pointCount, active, other) >= u.pointCount) { return float3(0.0); }
        const bool endsThere = following ? other.start == neighbor : other.start + other.count - 1 == neighbor;
        const bool otherClosed = other.closed != 0 && other.count > 2;
        if (!endsThere || otherClosed || other.count < 2 || !samePlace(here, sweepPosition(positionData, u, neighbor))) { return float3(0.0); }
        const uint beyond = following ? nextDistinct[neighbor] : previousDistinct[neighbor];
        if (beyond == STROKE_NONE) { return float3(0.0); }
        const float3 away = sweepPosition(positionData, u, beyond);
        return sweepNormalized(following ? away - here : here - away);
    }

    // Per point: its tangent, bisecting the directions to its previous and next point at another
    // place, with in w how far its ring stretches across the bend; the way the bend turns, across
    // the tangent; and its stroke's first point. A point with no neighbor at another place has no
    // tangent.
    kernel void sweepTangentsKernel(device const uchar *positionData [[buffer(0)]],
                                    constant StrokeStrip *strips [[buffer(3)]],
                                    constant SweepUniforms &u [[buffer(4)]],
                                    device const uint *previousDistinct [[buffer(11)]],
                                    device const uint *nextDistinct [[buffer(12)]],
                                    device float4 *tangents [[buffer(13)]],
                                    device float4 *bendAxes [[buffer(14)]],
                                    device uint *strokeFirsts [[buffer(15)]],
                                    device const uint *gpuCount [[buffer(22)]],
                                    uint id [[thread_position_in_grid]]) {
        if (id >= u.pointCount) { return; }
        StrokeStrip strip;
        const uint active = strokeActiveCount(u.hasGPUCount, u.pointCount, gpuCount);
        const uint stripIndex = strokeOf(id, strips, u.closesAll, u.pointCount, active, strip);
        tangents[id] = float4(0.0, 0.0, 0.0, 1.0);
        bendAxes[id] = float4(0.0);
        strokeFirsts[id] = stripIndex < u.pointCount ? strip.start : id;
        if (stripIndex >= u.pointCount) { return; }

        const float3 here = sweepPosition(positionData, u, id);
        const uint previous = previousDistinct[id];
        const uint next = nextDistinct[id];
        float3 incoming = previous != STROKE_NONE ? sweepNormalized(here - sweepPosition(positionData, u, previous)) : float3(0.0);
        float3 outgoing = next != STROKE_NONE ? sweepNormalized(sweepPosition(positionData, u, next) - here) : float3(0.0);
        // An open stroke's end that meets the next stroke's start at one place turns as a bend between
        // them does, so both rings, and their caps, lie in the plane bisecting the two, meeting flush.
        const bool closed = strip.closed != 0 && strip.count > 2;
        if (!closed && next == STROKE_NONE) {
            outgoing = sweepJoinedDirection(strip.start + strip.count, here, true, positionData, strips, u, active, previousDistinct, nextDistinct);
        }
        if (!closed && previous == STROKE_NONE && strip.start > 0) {
            incoming = sweepJoinedDirection(strip.start - 1, here, false, positionData, strips, u, active, previousDistinct, nextDistinct);
        }
        if (all(incoming == 0.0) || all(outgoing == 0.0)) {
            tangents[id] = float4(all(incoming == 0.0) ? outgoing : incoming, 1.0);
            return;
        }
        float3 tangent = sweepNormalized(incoming + outgoing);
        if (all(tangent == 0.0)) { tangent = incoming; }
        const float3 bend = sweepNormalized(outgoing - incoming);
        const float cosine = dot(tangent, outgoing);
        const float miter = cosine > 1.0 / SWEEP_MAXIMUM_MITER ? 1.0 / cosine : SWEEP_MAXIMUM_MITER;
        tangents[id] = float4(tangent, all(bend == 0.0) ? 1.0 : miter);
        bendAxes[id] = float4(bend, 0.0);
    }

    // Per point, its final frame: facing its normal or rotation where points give them; otherwise
    // the transported frame, which around a closed stroke turns by the twist transport left at its
    // end, spread by distance, so it meets itself.
    kernel void sweepFinishFramesKernel(device const uchar *positionData [[buffer(0)]],
                                        constant StrokeStrip *strips [[buffer(3)]],
                                        constant SweepUniforms &u [[buffer(4)]],
                                        device const float *distances [[buffer(9)]],
                                        device const float2 *strokeMeasures [[buffer(10)]],
                                        device const float4 *tangents [[buffer(13)]],
                                        device const float4 *frames [[buffer(16)]],
                                        device float4 *finalFrames [[buffer(17)]],
                                        device const uint *gpuCount [[buffer(22)]],
                                        device const uchar *orientationData [[buffer(23)]],
                                        uint id [[thread_position_in_grid]]) {
        if (id >= u.pointCount) { return; }
        float4 frame = frames[id];
        StrokeStrip strip;
        const uint active = strokeActiveCount(u.hasGPUCount, u.pointCount, gpuCount);
        const uint stripIndex = strokeOf(id, strips, u.closesAll, u.pointCount, active, strip);
        const float3 tangent = tangents[id].xyz;
        if (stripIndex >= u.pointCount || all(tangent == 0.0)) {
            finalFrames[id] = frame;
            return;
        }
        if (u.orientation != 0) {
            device const float *value = (device const float *)(orientationData + u.orientationOffset + id * u.orientationStride);
            float3 facing = float3(value[0], value[1], value[2]);
            if (u.orientation == 2) {
                const float4 raw = float4(value[0], value[1], value[2], value[3]);
                facing = length(raw) > 1e-6 ? sweepRotate(normalize(raw), float3(0.0, 1.0, 0.0)) : float3(0.0);
            }
            const float3 up = sweepNormalized(facing - tangent * dot(facing, tangent));
            if (!all(up == 0.0)) {
                finalFrames[id] = sweepQuaternionFromBasis(cross(up, tangent), up, tangent);
                return;
            }
        }
        const bool closed = strip.closed != 0 && strip.count > 2;
        const float strokeLength = strokeMeasures[strip.start].x;
        if (closed && strokeLength > 0.0) {
            const uint last = strip.start + strip.count - 1;
            const float3 firstTangent = tangents[strip.start].xyz;
            const float3 carried = sweepRotate(pathFrameRotationBetween(tangents[last].xyz, firstTangent),
                                               sweepRotate(frames[last], float3(1.0, 0.0, 0.0)));
            const float3 firstSide = sweepRotate(frames[strip.start], float3(1.0, 0.0, 0.0));
            const float twist = atan2(dot(cross(carried, firstSide), firstTangent), dot(carried, firstSide));
            const float roll = 0.5 * twist * distances[id] / strokeLength;
            frame = normalize(pathFrameMultiply(frame, float4(0.0, 0.0, sin(roll), cos(roll))));
        }
        finalFrames[id] = frame;
    }

    struct SweepVertex {
        float3 position;
        float3 normal;
    };

    // Profile point `index` in point `point`'s ring: placed in its frame, scaled, and stretched across
    // its bend; its normal turned with it.
    static SweepVertex sweepRing(uint point, uint index, device const uchar *positionData, device const uchar *sizeData,
                                 constant SweepUniforms &u, device const float4 *profileVertices, device const float4 *tangents,
                                 device const float4 *bendAxes, device const float4 *frames) {
        const float4 profilePoint = profileVertices[index];
        const float4 frame = frames[point];
        const float miter = tangents[point].w;
        const float3 bend = bendAxes[point].xyz;
        float3 offset = sweepRotate(frame, float3(profilePoint.xy * sweepScale(sizeData, u, point), 0.0));
        offset += bend * dot(offset, bend) * (miter - 1.0);
        float3 normal = sweepRotate(frame, float3(profilePoint.zw, 0.0));
        normal += bend * dot(normal, bend) * (1.0 / miter - 1.0);
        return SweepVertex { sweepPosition(positionData, u, point) + offset, sweepNormalized(normal) };
    }

    static void sweepWrite(uint vertexIndex, float3 position, float3 normal, float2 texcoord, float4 color,
                           device float4 *outPositions, device float4 *outNormals, device float2 *outTexcoords, device float4 *outColors) {
        outPositions[vertexIndex] = float4(position, 1.0);
        outNormals[vertexIndex] = float4(normal, 0.0);
        outTexcoords[vertexIndex] = texcoord;
        outColors[vertexIndex] = color;
    }

    static void sweepCollapse(uint first, uint count, device float4 *outPositions, device float4 *outNormals,
                              device float2 *outTexcoords, device float4 *outColors) {
        for (uint vertexIndex = first; vertexIndex < first + count; vertexIndex++) {
            sweepWrite(vertexIndex, float3(0.0), float3(0.0), float2(0.0), float4(0.0), outPositions, outNormals, outTexcoords, outColors);
        }
    }

    // One thread per point and profile edge: the side quad to the next point's ring, as two
    // triangles, then a cap triangle around the point at an open stroke's ends. Nine vertices,
    // collapsed where nothing is drawn.
    kernel void sweepEmitKernel(device const uchar *positionData [[buffer(0)]],
                                device const uchar *colorData [[buffer(1)]],
                                device const uchar *sizeData [[buffer(2)]],
                                constant StrokeStrip *strips [[buffer(3)]],
                                constant SweepUniforms &u [[buffer(4)]],
                                device float4 *outPositions [[buffer(5)]],
                                device float4 *outNormals [[buffer(6)]],
                                device float2 *outTexcoords [[buffer(7)]],
                                device float4 *outColors [[buffer(8)]],
                                device const float *distances [[buffer(9)]],
                                device const float2 *strokeMeasures [[buffer(10)]],
                                device const float4 *tangents [[buffer(13)]],
                                device const float4 *bendAxes [[buffer(14)]],
                                device const float4 *frames [[buffer(17)]],
                                device const float4 *profileVertices [[buffer(19)]],
                                device const uint4 *profileInfo [[buffer(20)]],
                                device const uint *gpuCount [[buffer(22)]],
                                uint2 grid [[thread_position_in_grid]]) {
        const uint edge = grid.x;
        const uint point = grid.y;
        if (edge >= u.profileCapacity || point >= u.pointCount) { return; }
        const uint active = strokeActiveCount(u.hasGPUCount, u.pointCount, gpuCount);
        // Past the count nothing is drawn, so nothing need be written.
        if (point >= active) { return; }
        const uint first = (point * u.profileCapacity + edge) * 9;
        const uint live = profileInfo[0].x;
        StrokeStrip strip;
        const uint stripIndex = strokeOf(point, strips, u.closesAll, u.pointCount, active, strip);
        if (edge >= live || stripIndex >= u.pointCount || strip.count < 2 || all(tangents[point].xyz == 0.0)) {
            sweepCollapse(first, 9, outPositions, outNormals, outTexcoords, outColors);
            return;
        }
        const uint last = strip.start + strip.count - 1;
        const bool closed = strip.closed != 0 && strip.count > 2;
        const uint nextEdge = edge + 1 == live ? 0 : edge + 1;
        const float u0 = float(edge) / float(live);
        const float u1 = float(edge + 1) / float(live);
        const float strokeLength = strokeMeasures[strip.start].x;
        const float along = strokeLength > 0.0 ? distances[point] / strokeLength : 0.0;
        const float4 color = sweepColor(colorData, u, point);

        const SweepVertex a = sweepRing(point, edge, positionData, sizeData, u, profileVertices, tangents, bendAxes, frames);
        const SweepVertex b = sweepRing(point, nextEdge, positionData, sizeData, u, profileVertices, tangents, bendAxes, frames);

        // The side quad, to the next point, or round to the first on a closed stroke's last.
        const bool wraps = closed && point == last;
        if (point < last || wraps) {
            const uint next = wraps ? strip.start : point + 1;
            const float nextAlong = wraps ? 1.0 : (strokeLength > 0.0 ? distances[next] / strokeLength : 0.0);
            const float4 nextColor = sweepColor(colorData, u, next);
            const SweepVertex c = sweepRing(next, edge, positionData, sizeData, u, profileVertices, tangents, bendAxes, frames);
            const SweepVertex d = sweepRing(next, nextEdge, positionData, sizeData, u, profileVertices, tangents, bendAxes, frames);
            sweepWrite(first, a.position, a.normal, float2(u0, along), color, outPositions, outNormals, outTexcoords, outColors);
            sweepWrite(first + 1, b.position, b.normal, float2(u1, along), color, outPositions, outNormals, outTexcoords, outColors);
            sweepWrite(first + 2, c.position, c.normal, float2(u0, nextAlong), nextColor, outPositions, outNormals, outTexcoords, outColors);
            sweepWrite(first + 3, b.position, b.normal, float2(u1, along), color, outPositions, outNormals, outTexcoords, outColors);
            sweepWrite(first + 4, d.position, d.normal, float2(u1, nextAlong), nextColor, outPositions, outNormals, outTexcoords, outColors);
            sweepWrite(first + 5, c.position, c.normal, float2(u0, nextAlong), nextColor, outPositions, outNormals, outTexcoords, outColors);
        } else {
            sweepCollapse(first, 6, outPositions, outNormals, outTexcoords, outColors);
        }

        // A cap triangle around the point, at an open stroke's first and last points.
        const bool capsStart = point == strip.start;
        if (u.caps == 0 || closed || !(capsStart || point == last)) {
            sweepCollapse(first + 6, 3, outPositions, outNormals, outTexcoords, outColors);
            return;
        }
        const float3 center = sweepPosition(positionData, u, point);
        const float3 capNormal = capsStart ? -tangents[point].xyz : tangents[point].xyz;
        const float2 capA = 0.5 + 0.5 * profileVertices[edge].xy;
        const float2 capB = 0.5 + 0.5 * profileVertices[nextEdge].xy;
        sweepWrite(first + 6, center, capNormal, float2(0.5), color, outPositions, outNormals, outTexcoords, outColors);
        // Wound to face out of the tube: back along the path at its start, on along it at its end.
        if (capsStart) {
            sweepWrite(first + 7, b.position, capNormal, capB, color, outPositions, outNormals, outTexcoords, outColors);
            sweepWrite(first + 8, a.position, capNormal, capA, color, outPositions, outNormals, outTexcoords, outColors);
        } else {
            sweepWrite(first + 7, a.position, capNormal, capA, color, outPositions, outNormals, outTexcoords, outColors);
            sweepWrite(first + 8, b.position, capNormal, capB, color, outPositions, outNormals, outTexcoords, outColors);
        }
    }

    // The draw's vertex count: every valid point's triangles; one thread.
    kernel void sweepDrawKernel(constant SweepUniforms &u [[buffer(4)]],
                                device uint4 *drawArguments [[buffer(21)]],
                                device const uint *gpuCount [[buffer(22)]],
                                uint id [[thread_position_in_grid]]) {
        if (id != 0) { return; }
        const uint active = strokeActiveCount(u.hasGPUCount, u.pointCount, gpuCount);
        // Vertex count, instance count, first vertex, first instance.
        drawArguments[0] = uint4(active * u.profileCapacity * 9, 1, 0, 0);
    }
    """
}
