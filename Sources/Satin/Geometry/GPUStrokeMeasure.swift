//
//  GPUStrokeMeasure.swift
//  Satin
//

import Metal
import simd

/// Finds and measures the strokes of published points on the GPU, with no readback, for passes
/// that draw along them: `GPUStrokeTessellation`, and sweeps.
///
/// Strokes start at the first point and wherever `.strokeStart` is nonzero (see
/// `Points.strokeRanges(closesAll:)`). Seven kernels, recorded into the caller's compute encoder:
/// - **Stroke bounds**, one thread per point: whether a stroke starts or ends there.
/// - **Measure blocks, sums and carries** (as below): each point's stroke's first and last point.
/// - **Stroke records**, one thread per point: its stroke's first point, count and closing, so every
///   later pass finds its stroke directly. A stroke of four or more points whose last has its first's
///   exact position is closed, and leaves that repeat out.
/// - **Measure segments**, one thread per point: the length of the segment reaching it, and whether
///   a run of points at one place starts or ends there.
/// - **Measure blocks**, 256 points per threadgroup: running sums of those lengths, and the latest
///   run start and end, within each block.
/// - **Measure sums**, one thread: what the blocks before each block carry into it.
/// - **Measure carries**, one thread per point: its scans across every block before it.
/// - **Measure finish**, one thread per point: distance along its stroke, and its previous and next
///   point at another place, so repeated points join the line instead of breaking it; each stroke's
///   length.
///
/// Points a GPU pass counted (`Points.drawArguments`) are measured only that many: every pass reads
/// the count and treats the points past it as in no stroke.
///
/// Distances come from one running sum over every point, less the sum at the stroke's start, so very
/// long lines lose float precision far along them.
///
/// `source` defines, for the kernels compiled with it, the records (`StrokeStrip`), `STROKE_NONE`,
/// `STROKE_SCAN_BLOCK` and the helpers `strokePosition`, `strokeActiveCount` and `strokeOf`.
public enum GPUStrokeMeasure {
    /// The kernels `Pipelines(_:)` takes, in order.
    public static let functionNames = [
        "strokeBoundsKernel", "strokeRecordsKernel", "measureSegmentsKernel", "scanMeasureBlocksKernel", "scanMeasureSumsKernel",
        "measureCarriesKernel", "measureFinishKernel",
    ]

    /// Points per threadgroup in the block scans; the kernels' `STROKE_SCAN_BLOCK` must match.
    static let scanBlockSize = 256

    /// The index `previousDistinct` and `nextDistinct` hold where a point has no such neighbor.
    public static let none = UInt32.max

    /// Bytes in one stroke record: start, count, closed and a reserved UInt32 (`StrokeStrip`).
    public static let recordLength = 4 * MemoryLayout<UInt32>.stride

    public struct Pipelines {
        let strokeBounds: MTLComputePipelineState
        let strokeRecords: MTLComputePipelineState
        let measureSegments: MTLComputePipelineState
        let measureBlocks: MTLComputePipelineState
        let measureSums: MTLComputePipelineState
        let measureCarries: MTLComputePipelineState
        let measureFinish: MTLComputePipelineState

        /// The pipelines of `functionNames`, in that order; nil for another number, or a device that
        /// can't run a block of the scan in one threadgroup.
        public init?(_ pipelines: ArraySlice<MTLComputePipelineState>) {
            guard pipelines.count == GPUStrokeMeasure.functionNames.count else { return nil }
            let start = pipelines.startIndex
            guard pipelines[start + 3].maxTotalThreadsPerThreadgroup >= GPUStrokeMeasure.scanBlockSize else { return nil }
            strokeBounds = pipelines[start]
            strokeRecords = pipelines[start + 1]
            measureSegments = pipelines[start + 2]
            measureBlocks = pipelines[start + 3]
            measureSums = pipelines[start + 4]
            measureCarries = pipelines[start + 5]
            measureFinish = pipelines[start + 6]
        }
    }

    /// Per point, what the measure found. Each buffer holds one entry per point.
    public struct Measures {
        /// Its stroke's record (`recordLength` bytes): first point, count, closed (1) and reserved.
        /// Points in no stroke, past a GPU-written count, have a count of 0.
        public let records: MTLBuffer
        /// Float: its distance along its stroke from the stroke's first point.
        public let distances: MTLBuffer
        /// simd_float2: at a stroke's first point, x is the stroke's length, a closed stroke's
        /// including its closing side; y is 0, for the caller.
        public let strokeMeasures: MTLBuffer
        /// UInt32: the nearest earlier point at another place, wrapping around a closed stroke, or `none`.
        public let previousDistinct: MTLBuffer
        /// UInt32: the nearest later point at another place, wrapping around a closed stroke, or `none`.
        public let nextDistinct: MTLBuffer
    }

    private struct Uniforms {
        var pointCount: UInt32
        var blockCount: UInt32
        var hasGPUCount: UInt32
        var closesAll: UInt32
        var positionStride: UInt32
        var positionOffset: UInt32
        var hasStrokeStarts: UInt32
        var strokeStartStride: UInt32
        var strokeStartOffset: UInt32
        var reserved0: UInt32 = 0
        var reserved1: UInt32 = 0
        var reserved2: UInt32 = 0
    }

    /// Records the measures of `points` into `encoder` and returns them, or nil for no points. The
    /// caller checks the layouts first: positions float32 with at least three components, stroke
    /// starts uint8. With `closesAll`, every stroke of three or more points closes.
    ///
    /// Binds buffers 0, 3, 4, 9, 10 and 16 to 24, which the caller binds again for its own passes.
    public static func encode(points: Points, closesAll: Bool, pipelines: Pipelines, encoder: MTLComputeCommandEncoder,
                              allocator: GPUAllocator) throws -> Measures?
    {
        let pointCount = points.count
        guard pointCount >= 1 else { return nil }
        let position = points.position
        let strokeStart = points.attribute(.strokeStart)
        let blockCount = (pointCount + scanBlockSize - 1) / scanBlockSize
        let uintStride = MemoryLayout<UInt32>.stride
        let floatStride = MemoryLayout<Float>.stride

        let measures = Measures(
            records: try allocator.makeBuffer(length: pointCount * recordLength, memoryClass: .gpuOnly, label: "Stroke Records"),
            distances: try allocator.makeBuffer(length: pointCount * floatStride, memoryClass: .gpuOnly, label: "Stroke Distances"),
            strokeMeasures: try allocator.makeBuffer(length: pointCount * MemoryLayout<simd_float2>.stride, memoryClass: .gpuOnly,
                                                     label: "Stroke Strip Measures"),
            previousDistinct: try allocator.makeBuffer(length: pointCount * uintStride, memoryClass: .gpuOnly, label: "Stroke Previous Points"),
            nextDistinct: try allocator.makeBuffer(length: pointCount * uintStride, memoryClass: .gpuOnly, label: "Stroke Next Points"))
        // The scans' running sums and run flags, and each block's carry.
        let prefix = try allocator.makeBuffer(length: pointCount * floatStride, memoryClass: .gpuOnly, label: "Stroke Running Lengths")
        let runStarts = try allocator.makeBuffer(length: pointCount * uintStride, memoryClass: .gpuOnly, label: "Stroke Run Starts")
        let runEnds = try allocator.makeBuffer(length: pointCount * uintStride, memoryClass: .gpuOnly, label: "Stroke Run Ends")
        let measureBlocks = try allocator.makeBuffer(length: blockCount * 4 * uintStride, memoryClass: .gpuOnly, label: "Stroke Measure Blocks")

        var uniforms = Uniforms(pointCount: UInt32(pointCount),
                                blockCount: UInt32(blockCount),
                                hasGPUCount: points.drawArguments == nil ? 0 : 1,
                                closesAll: closesAll ? 1 : 0,
                                positionStride: UInt32(position.layout.byteStride),
                                positionOffset: UInt32(position.layout.byteOffset),
                                hasStrokeStarts: strokeStart == nil ? 0 : 1,
                                strokeStartStride: UInt32(strokeStart?.layout.byteStride ?? 0),
                                strokeStartOffset: UInt32(strokeStart?.layout.byteOffset ?? 0))

        encoder.setBuffer(position.buffer, offset: 0, index: 0)
        encoder.setBuffer(measures.records, offset: 0, index: 3)
        encoder.setBytes(&uniforms, length: MemoryLayout<Uniforms>.stride, index: 4)
        encoder.setBuffer(measures.distances, offset: 0, index: 9)
        encoder.setBuffer(measures.strokeMeasures, offset: 0, index: 10)
        encoder.setBuffer(measures.previousDistinct, offset: 0, index: 16)
        encoder.setBuffer(measures.nextDistinct, offset: 0, index: 17)
        encoder.setBuffer(prefix, offset: 0, index: 18)
        encoder.setBuffer(runStarts, offset: 0, index: 19)
        encoder.setBuffer(runEnds, offset: 0, index: 20)
        encoder.setBuffer(measureBlocks, offset: 0, index: 21)
        // Points a GPU pass counted are measured only that many; the rest of their buffers may be unwritten.
        // Unused inputs are bound to the positions, which the kernels never read as them.
        if let inputArguments = points.drawArguments {
            encoder.setBuffer(inputArguments.buffer, offset: inputArguments.offset, index: 22)
        } else {
            encoder.setBuffer(position.buffer, offset: 0, index: 22)
        }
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
        // The strokes, through the measure scans, which the measuring then reuses.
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
        return measures
    }

    public static let source = """
    #include <metal_stdlib>
    using namespace metal;

    #define STROKE_NONE 0xFFFFFFFFu
    #define STROKE_SCAN_BLOCK 256u

    struct StrokeMeasureUniforms {
        uint pointCount;
        uint blockCount;
        uint hasGPUCount;
        uint closesAll;
        uint positionStride;
        uint positionOffset;
        uint hasStrokeStarts;
        uint strokeStartStride;
        uint strokeStartOffset;
        uint reserved0;
        uint reserved1;
        uint reserved2;
    };

    struct StrokeStrip {
        uint start;
        uint count;
        uint closed;
        uint reserved;
    };

    // One block of the measure scans: its segment lengths summed, and the latest run start and run
    // end flagged in it.
    struct StrokeMeasureBlock {
        float length;
        uint runStart;
        uint runEnd;
        uint reserved;
    };

    static float3 strokePosition(device const uchar *data, uint byteOffset, uint byteStride, uint index) {
        device const float *value = (device const float *)(data + byteOffset + index * byteStride);
        return float3(value[0], value[1], value[2]);
    }

    // How many points are valid: all of them, or the count a GPU pass wrote, at most all of them.
    static uint strokeActiveCount(uint hasGPUCount, uint pointCount, device const uint *gpuCount) {
        return hasGPUCount != 0 ? min(gpuCount[0], pointCount) : pointCount;
    }

    // The stroke holding point `id`, cut short at the last valid point, in `strip`; returns the index
    // its measures are kept at, its first point's, or `none` when none holds it. Every point's record
    // is its stroke's (`strokeRecordsKernel`).
    static uint strokeOf(uint id, constant StrokeStrip *strips, uint closesAll, uint none, uint active, thread StrokeStrip &strip) {
        strip = strips[id];
        strip.closed = strip.closed != 0 || closesAll != 0;
        const uint end = min(strip.start + strip.count, active);
        strip.count = end > strip.start ? end - strip.start : 0;
        return id >= strip.start && id < strip.start + strip.count ? strip.start : none;
    }

    static float3 measurePosition(device const uchar *data, constant StrokeMeasureUniforms &u, uint index) {
        return strokePosition(data, u.positionOffset, u.positionStride, index);
    }

    static uint measureActiveCount(constant StrokeMeasureUniforms &u, device const uint *gpuCount) {
        return strokeActiveCount(u.hasGPUCount, u.pointCount, gpuCount);
    }

    static bool samePlace(float3 a, float3 b) {
        return distance(a, b) <= 1e-6;
    }

    // Whether a stroke starts at point `id`: the first point, a point past the valid ones (each its
    // own empty stroke), or one whose stroke start is nonzero.
    static bool startsStroke(uint id, device const uchar *strokeStartData, constant StrokeMeasureUniforms &u, uint active) {
        if (id == 0 || id >= active) { return true; }
        return u.hasStrokeStarts != 0 && strokeStartData[u.strokeStartOffset + id * u.strokeStartStride] != 0;
    }

    // Strokes are found as the measure scans find runs: per point, its index where a stroke starts and,
    // indexed back to front, its reversed index where one ends, with no lengths. The measure scans then
    // carry the latest of each to every point.
    kernel void strokeBoundsKernel(constant StrokeMeasureUniforms &u [[buffer(4)]],
                                   device float *prefix [[buffer(18)]],
                                   device uint *runStarts [[buffer(19)]],
                                   device uint *runEnds [[buffer(20)]],
                                   device const uint *gpuCount [[buffer(22)]],
                                   device const uchar *strokeStartData [[buffer(24)]],
                                   uint id [[thread_position_in_grid]]) {
        if (id >= u.pointCount) { return; }
        const uint active = measureActiveCount(u, gpuCount);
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
                                    constant StrokeMeasureUniforms &u [[buffer(4)]],
                                    device const uint *runStarts [[buffer(19)]],
                                    device const uint *runEnds [[buffer(20)]],
                                    device const uint *gpuCount [[buffer(22)]],
                                    uint id [[thread_position_in_grid]]) {
        if (id >= u.pointCount) { return; }
        if (id >= measureActiveCount(u, gpuCount)) {
            records[id] = StrokeStrip { id, 0, 0, 0 };
            return;
        }
        const uint lastReversed = u.pointCount - 1;
        const uint start = runStarts[id];
        const uint last = lastReversed - runEnds[lastReversed - id];
        uint count = last - start + 1;
        uint closed = 0;
        if (count >= 4 && all(as_type<uint3>(measurePosition(positionData, u, start)) == as_type<uint3>(measurePosition(positionData, u, last)))) {
            count -= 1;
            closed = 1;
        }
        records[id] = StrokeStrip { start, count, closed, 0 };
    }

    // Measuring runs as three scans over every point at once. Per point: the length of the segment
    // that reaches it (0 at a strip's start), its index where a run of points at one place starts,
    // and, indexed back to front, its reversed index where such a run ends. A strip's first point
    // always starts a run and its last always ends one, so the max scans never cross a strip.
    kernel void measureSegmentsKernel(device const uchar *positionData [[buffer(0)]],
                                      constant StrokeStrip *strips [[buffer(3)]],
                                      constant StrokeMeasureUniforms &u [[buffer(4)]],
                                      device float *prefix [[buffer(18)]],
                                      device uint *runStarts [[buffer(19)]],
                                      device uint *runEnds [[buffer(20)]],
                                      device const uint *gpuCount [[buffer(22)]],
                                      uint id [[thread_position_in_grid]]) {
        if (id >= u.pointCount) { return; }
        const uint reversed = u.pointCount - 1 - id;
        StrokeStrip strip;
        const uint stripIndex = strokeOf(id, strips, u.closesAll, u.pointCount, measureActiveCount(u, gpuCount), strip);
        if (stripIndex >= u.pointCount) {
            prefix[id] = 0.0;
            runStarts[id] = id;
            runEnds[reversed] = reversed;
            return;
        }
        const uint last = strip.start + strip.count - 1;
        const float3 here = measurePosition(positionData, u, id);
        if (id == strip.start) {
            prefix[id] = 0.0;
            runStarts[id] = id;
        } else {
            const float3 before = measurePosition(positionData, u, id - 1);
            prefix[id] = distance(before, here);
            runStarts[id] = samePlace(before, here) ? 0 : id;
        }
        runEnds[reversed] = id == last || !samePlace(here, measurePosition(positionData, u, id + 1)) ? reversed : 0;
    }

    // Within each block of STROKE_SCAN_BLOCK: running sums of the lengths and running maxima of the
    // run flags, in place, and each block's totals.
    kernel void scanMeasureBlocksKernel(constant StrokeMeasureUniforms &u [[buffer(4)]],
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
    kernel void scanMeasureSumsKernel(constant StrokeMeasureUniforms &u [[buffer(4)]],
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
    kernel void measureCarriesKernel(constant StrokeMeasureUniforms &u [[buffer(4)]],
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
                                    constant StrokeMeasureUniforms &u [[buffer(4)]],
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
        const uint stripIndex = strokeOf(id, strips, u.closesAll, u.pointCount, measureActiveCount(u, gpuCount), strip);
        if (stripIndex >= u.pointCount) {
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

        const float3 first = measurePosition(positionData, u, start);
        const float3 lastPoint = measurePosition(positionData, u, last);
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
    """
}
