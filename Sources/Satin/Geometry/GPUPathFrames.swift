//
//  GPUPathFrames.swift
//  Satin
//

import Metal
import simd

/// Parallel-transport frames along strokes on the GPU, with no readback: each point's frame turns
/// from the one before by the least rotation that carries the previous tangent onto its own, so a
/// frame never flips or spins about its path. A sweep places its profile in these frames.
///
/// A frame is a quaternion (x, y, z, w; w real) taking local axes to world: local z is the point's
/// tangent, and local x and y span the plane across the path. A stroke's first frame is the least
/// rotation from local z to its first tangent; each later one is that, turned by every turn along
/// the stroke before it.
///
/// Turns compose along a stroke, which is sequential, so they run as a segmented scan of quaternion
/// products in the same three passes as `GPUStrokeTessellation`'s measure scans, restarting at each
/// stroke's first point. Quaternion products keep their order: a later turn multiplies on the left.
/// Each product is renormalized, so long strokes don't drift off unit length.
///
/// Five passes, recorded into the caller's compute encoder:
/// 1. **Turns**, one thread per point: the least rotation from the previous tangent to its own;
///    none at a stroke's first point.
/// 2. **Scan blocks**, 256 points per threadgroup: the products of turns within each block.
/// 3. **Scan sums**, one thread: what the blocks before each block carry into it.
/// 4. **Carries**, one thread per point: its product across every block before it.
/// 5. **Frames**, one thread per point: its stroke's first frame turned by that product.
///
/// The caller gives tangents and each point's stroke's first point, and compiles `source`
/// (`functionNames`) and passes the pipelines to `encode`.
public enum GPUPathFrames {
    /// The kernels `Pipelines(_:)` takes, in order.
    public static let functionNames = [
        "pathTurnsKernel", "scanPathFrameBlocksKernel", "scanPathFrameSumsKernel", "pathFrameCarriesKernel", "pathFramesKernel",
    ]

    /// Points per threadgroup in the block scan; the kernels' must match.
    static let scanBlockSize = 256

    public struct Pipelines {
        let turns: MTLComputePipelineState
        let scanBlocks: MTLComputePipelineState
        let scanSums: MTLComputePipelineState
        let carries: MTLComputePipelineState
        let frames: MTLComputePipelineState

        /// The pipelines of `functionNames`, in that order; nil for another number, or a device that
        /// can't run a block of the scan in one threadgroup.
        public init?(_ pipelines: [MTLComputePipelineState]) {
            guard pipelines.count == GPUPathFrames.functionNames.count,
                  pipelines[1].maxTotalThreadsPerThreadgroup >= GPUPathFrames.scanBlockSize
            else { return nil }
            turns = pipelines[0]
            scanBlocks = pipelines[1]
            scanSums = pipelines[2]
            carries = pipelines[3]
            frames = pipelines[4]
        }
    }

    private struct Uniforms {
        var pointCount: UInt32
        var blockCount: UInt32
        var hasGPUCount: UInt32
        var reserved: UInt32 = 0
    }

    /// Bytes in one block's carry: its product and whether a stroke starts in it (`PathFrameBlock`).
    private static let blockRecordLength = 2 * MemoryLayout<simd_float4>.stride

    /// Records the frames of `pointCount` points into `encoder` and returns them, one quaternion
    /// (`simd_float4`, w real) per point, or nil for no points.
    ///
    /// - `tangents`: one `simd_float4` per point, its unit tangent in xyz. A zero tangent turns
    ///   nothing into or out of it, so callers pass each point's direction to its distinct neighbors.
    /// - `strokeFirsts`: one `UInt32` per point, the index of its stroke's first point.
    /// - `activeCount`: a count a GPU pass wrote; points past it get the identity frame.
    public static func encode(tangents: MTLBuffer, strokeFirsts: MTLBuffer, pointCount: Int, activeCount: PointsDrawArguments?,
                              pipelines: Pipelines, encoder: MTLComputeCommandEncoder, allocator: GPUAllocator) throws -> MTLBuffer?
    {
        guard pointCount >= 1 else { return nil }
        let blockCount = (pointCount + scanBlockSize - 1) / scanBlockSize
        let frames = try allocator.makeBuffer(length: pointCount * MemoryLayout<simd_float4>.stride, memoryClass: .gpuOnly, label: "Path Frames")
        let startFlags = try allocator.makeBuffer(length: pointCount * MemoryLayout<UInt32>.stride, memoryClass: .gpuOnly, label: "Path Frame Starts")
        let blocks = try allocator.makeBuffer(length: blockCount * blockRecordLength, memoryClass: .gpuOnly, label: "Path Frame Blocks")

        var uniforms = Uniforms(pointCount: UInt32(pointCount), blockCount: UInt32(blockCount), hasGPUCount: activeCount == nil ? 0 : 1)
        encoder.setBuffer(tangents, offset: 0, index: 0)
        encoder.setBuffer(strokeFirsts, offset: 0, index: 1)
        encoder.setBytes(&uniforms, length: MemoryLayout<Uniforms>.stride, index: 2)
        encoder.setBuffer(frames, offset: 0, index: 3)
        encoder.setBuffer(startFlags, offset: 0, index: 4)
        encoder.setBuffer(blocks, offset: 0, index: 5)
        // Without a GPU count the kernels never read it; the tangents stand in.
        encoder.setBuffer(activeCount?.buffer ?? tangents, offset: activeCount?.offset ?? 0, index: 6)

        func dispatch(_ pipeline: MTLComputePipelineState, threads: Int) {
            encoder.setComputePipelineState(pipeline)
            encoder.dispatchThreads(MTLSize(width: threads, height: 1, depth: 1),
                                    threadsPerThreadgroup: MTLSize(width: min(pipeline.maxTotalThreadsPerThreadgroup, 64), height: 1, depth: 1))
        }
        dispatch(pipelines.turns, threads: pointCount)
        encoder.setComputePipelineState(pipelines.scanBlocks)
        encoder.dispatchThreadgroups(MTLSize(width: blockCount, height: 1, depth: 1),
                                     threadsPerThreadgroup: MTLSize(width: scanBlockSize, height: 1, depth: 1))
        dispatch(pipelines.scanSums, threads: 1)
        dispatch(pipelines.carries, threads: pointCount)
        dispatch(pipelines.frames, threads: pointCount)
        return frames
    }

    public static let source = """
    #include <metal_stdlib>
    using namespace metal;

    #define PATH_FRAME_SCAN_BLOCK 256u

    struct PathFrameUniforms {
        uint pointCount;
        uint blockCount;
        uint hasGPUCount;
        uint reserved;
    };

    // One block's product of turns, and whether a stroke starts in it.
    struct PathFrameBlock {
        float4 turn;
        uint starts;
        uint reserved0;
        uint reserved1;
        uint reserved2;
    };

    static uint pathFrameActiveCount(constant PathFrameUniforms &u, device const uint *gpuCount) {
        return u.hasGPUCount != 0 ? min(gpuCount[0], u.pointCount) : u.pointCount;
    }

    // a then b's product, b applied first: (x, y, z, w) with w real.
    static float4 pathFrameMultiply(float4 a, float4 b) {
        return float4(a.w * b.xyz + b.w * a.xyz + cross(a.xyz, b.xyz), a.w * b.w - dot(a.xyz, b.xyz));
    }

    // The least rotation carrying unit `from` onto unit `to`; half a turn about any perpendicular
    // when they point apart.
    static float4 pathFrameRotationBetween(float3 from, float3 to) {
        const float cosine = dot(from, to);
        if (cosine < -0.9999) {
            const float3 other = abs(from.x) < 0.9 ? float3(1.0, 0.0, 0.0) : float3(0.0, 1.0, 0.0);
            return float4(normalize(cross(from, other)), 0.0);
        }
        return normalize(float4(cross(from, to), 1.0 + cosine));
    }

    // The unit tangent of point `index`, or zero where it has none.
    static float3 pathFrameTangent(device const float4 *tangents, uint index) {
        const float3 tangent = tangents[index].xyz;
        const float lengthSquared = dot(tangent, tangent);
        return lengthSquared > 1e-20 ? tangent * rsqrt(lengthSquared) : float3(0.0);
    }

    // A segmented scan's step: `later` after `earlier`, unless a stroke starts in `later`.
    static float4 pathFrameCombine(float4 earlier, float4 later, uint laterStarts) {
        return laterStarts != 0 ? later : normalize(pathFrameMultiply(later, earlier));
    }

    // Per point: the least rotation from the previous tangent to its own, or none where its stroke
    // starts, either tangent is zero, or it is past the count. Points past the count start strokes
    // of their own, so nothing carries through them.
    kernel void pathTurnsKernel(device const float4 *tangents [[buffer(0)]],
                                device const uint *strokeFirsts [[buffer(1)]],
                                constant PathFrameUniforms &u [[buffer(2)]],
                                device float4 *turns [[buffer(3)]],
                                device uint *startFlags [[buffer(4)]],
                                device const uint *gpuCount [[buffer(6)]],
                                uint id [[thread_position_in_grid]]) {
        if (id >= u.pointCount) { return; }
        const float4 identity = float4(0.0, 0.0, 0.0, 1.0);
        if (id >= pathFrameActiveCount(u, gpuCount) || strokeFirsts[id] >= id) {
            turns[id] = identity;
            startFlags[id] = 1;
            return;
        }
        const float3 previous = pathFrameTangent(tangents, id - 1);
        const float3 here = pathFrameTangent(tangents, id);
        const bool degenerate = all(previous == 0.0) || all(here == 0.0);
        turns[id] = degenerate ? identity : pathFrameRotationBetween(previous, here);
        startFlags[id] = 0;
    }

    // Within each block of PATH_FRAME_SCAN_BLOCK: the running product of turns since the latest
    // stroke start, in place, and each block's totals.
    kernel void scanPathFrameBlocksKernel(constant PathFrameUniforms &u [[buffer(2)]],
                                          device float4 *turns [[buffer(3)]],
                                          device uint *startFlags [[buffer(4)]],
                                          device PathFrameBlock *blocks [[buffer(5)]],
                                          uint id [[thread_position_in_grid]],
                                          uint local [[thread_position_in_threadgroup]],
                                          uint block [[threadgroup_position_in_grid]]) {
        threadgroup float4 products[PATH_FRAME_SCAN_BLOCK];
        threadgroup uint starts[PATH_FRAME_SCAN_BLOCK];
        const bool inside = id < u.pointCount;
        products[local] = inside ? turns[id] : float4(0.0, 0.0, 0.0, 1.0);
        starts[local] = inside ? startFlags[id] : 0;
        threadgroup_barrier(mem_flags::mem_threadgroup);
        for (uint stride = 1; stride < PATH_FRAME_SCAN_BLOCK; stride *= 2) {
            const bool reaches = local >= stride;
            const float4 earlier = reaches ? products[local - stride] : float4(0.0, 0.0, 0.0, 1.0);
            const uint earlierStarts = reaches ? starts[local - stride] : 0;
            threadgroup_barrier(mem_flags::mem_threadgroup);
            products[local] = pathFrameCombine(earlier, products[local], starts[local]);
            starts[local] = max(starts[local], earlierStarts);
            threadgroup_barrier(mem_flags::mem_threadgroup);
        }
        if (inside) {
            turns[id] = products[local];
            startFlags[id] = starts[local];
        }
        if (local == PATH_FRAME_SCAN_BLOCK - 1) {
            blocks[block] = PathFrameBlock { products[local], starts[local], 0, 0, 0 };
        }
    }

    // What the blocks before each block carry into it; one thread.
    kernel void scanPathFrameSumsKernel(constant PathFrameUniforms &u [[buffer(2)]],
                                        device PathFrameBlock *blocks [[buffer(5)]],
                                        uint id [[thread_position_in_grid]]) {
        if (id != 0) { return; }
        PathFrameBlock carried = { float4(0.0, 0.0, 0.0, 1.0), 0, 0, 0, 0 };
        for (uint block = 0; block < u.blockCount; block++) {
            const PathFrameBlock totals = blocks[block];
            blocks[block] = carried;
            carried.turn = pathFrameCombine(carried.turn, totals.turn, totals.starts);
            carried.starts = max(carried.starts, totals.starts);
        }
    }

    // Each point's product across the blocks before it, unless its stroke starts within its block.
    kernel void pathFrameCarriesKernel(constant PathFrameUniforms &u [[buffer(2)]],
                                       device float4 *turns [[buffer(3)]],
                                       device const uint *startFlags [[buffer(4)]],
                                       device const PathFrameBlock *blocks [[buffer(5)]],
                                       uint id [[thread_position_in_grid]]) {
        if (id >= u.pointCount) { return; }
        turns[id] = pathFrameCombine(blocks[id / PATH_FRAME_SCAN_BLOCK].turn, turns[id], startFlags[id]);
    }

    // Each point's frame: its stroke's first frame, the least rotation from local z to the first
    // tangent, turned by every turn since. The identity past the count.
    kernel void pathFramesKernel(device const float4 *tangents [[buffer(0)]],
                                 device const uint *strokeFirsts [[buffer(1)]],
                                 constant PathFrameUniforms &u [[buffer(2)]],
                                 device float4 *frames [[buffer(3)]],
                                 device const uint *gpuCount [[buffer(6)]],
                                 uint id [[thread_position_in_grid]]) {
        if (id >= u.pointCount) { return; }
        if (id >= pathFrameActiveCount(u, gpuCount)) {
            frames[id] = float4(0.0, 0.0, 0.0, 1.0);
            return;
        }
        const float3 firstTangent = pathFrameTangent(tangents, min(strokeFirsts[id], id));
        const float4 first = all(firstTangent == 0.0) ? float4(0.0, 0.0, 0.0, 1.0)
                                                      : pathFrameRotationBetween(float3(0.0, 0.0, 1.0), firstTangent);
        frames[id] = normalize(pathFrameMultiply(frames[id], first));
    }
    """
}
