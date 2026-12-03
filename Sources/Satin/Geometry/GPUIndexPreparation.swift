//
//  GPUIndexPreparation.swift
//  Satin
//

import Metal

/// Prepares an index list a GPU pass wrote for drawing, on the GPU, with no readback: packs it into
/// uint32 indices Metal can fetch, checks every index, and writes the draw's indexed indirect
/// arguments. An index list the CPU wrote can be checked on the CPU and drawn as it is instead.
///
/// Two passes in one compute encoder:
/// 1. **Prepare**, one thread per index: reads its int32 at any 4-byte-aligned offset and stride,
///    writes it packed, and flags it when it names no point (or is -1 where restarts aren't allowed).
/// 2. **Finish**, one thread: writes the indexed indirect arguments, with the live count, or with
///    no indices at all when any was flagged, so bad indices draw nothing rather than read out of bounds.
///
/// Counts a GPU pass wrote, of the indices or of the points they name, are read where the passes run.
/// The caller compiles `source` (`functionNames`) and passes the pipelines to `encode`.
public enum GPUIndexPreparation {
    /// The kernels `Pipelines(_:)` takes, in order.
    public static let functionNames = ["prepareIndicesKernel", "finishIndicesKernel"]

    public struct Pipelines {
        let prepare: MTLComputePipelineState
        let finish: MTLComputePipelineState

        /// The pipelines of `functionNames`, in that order; nil for another number.
        public init?(_ pipelines: [MTLComputePipelineState]) {
            guard pipelines.count == GPUIndexPreparation.functionNames.count else { return nil }
            prepare = pipelines[0]
            finish = pipelines[1]
        }
    }

    public enum PreparationError: Error, Equatable {
        /// Indices must be one int32 or uint32 each, at a 4-byte-aligned offset and stride.
        case unsupportedLayout
        /// The command buffer couldn't make a compute encoder.
        case noEncoder
    }

    private struct Uniforms {
        var capacity: UInt32
        var stride: UInt32
        var offset: UInt32
        var hasGPUCount: UInt32
        var pointCapacity: UInt32
        var hasPointGPUCount: UInt32
        var allowsRestart: UInt32
        var reserved: UInt32 = 0
    }

    /// Encodes the passes for `capacity` of `indices` into `commandBuffer`, and returns the packed
    /// indices and the arguments to draw them by (`Geometry.setPoints(_:indices:indexedDrawArguments:)`).
    /// `indexCount`, when given, is how many of them a GPU pass wrote; `pointDrawArguments`, how many
    /// of the `pointCount` points. -1 restarts a strip only when `allowsRestart`.
    public static func encode(indices: PublishedAttribute, capacity: Int, indexCount: PointsDrawArguments?,
                              pointCount: Int, pointDrawArguments: PointsDrawArguments?, allowsRestart: Bool,
                              pipelines: Pipelines, commandBuffer: MTLCommandBuffer,
                              allocator: GPUAllocator) throws -> (indices: ElementBuffer, drawArguments: IndexedDrawArguments)
    {
        let layout = indices.layout
        guard layout.scalar == .int32 || layout.scalar == .uint32, layout.components >= 1,
              layout.byteStride % 4 == 0, layout.byteOffset % 4 == 0, capacity >= 0, capacity <= indices.count
        else { throw PreparationError.unsupportedLayout }

        let packed = try allocator.makeBuffer(length: max(capacity, 1) * 4, memoryClass: .gpuOnly, label: "Prepared Indices")
        let arguments = try allocator.makeBuffer(length: IndexedDrawArguments.recordLength, memoryClass: .gpuOnly, label: "Prepared Index Arguments")
        // Cleared here, so the passes only ever set it.
        let flagged = try allocator.makeBuffer(length: 4, memoryClass: .cpuWrites, label: "Prepared Index Flag")
        flagged.contents().storeBytes(of: UInt32(0), as: UInt32.self)

        var uniforms = Uniforms(capacity: UInt32(capacity),
                                stride: UInt32(layout.byteStride),
                                offset: UInt32(layout.byteOffset),
                                hasGPUCount: indexCount == nil ? 0 : 1,
                                pointCapacity: UInt32(pointCount),
                                hasPointGPUCount: pointDrawArguments == nil ? 0 : 1,
                                allowsRestart: allowsRestart ? 1 : 0)

        guard let encoder = commandBuffer.makeComputeCommandEncoder() else { throw PreparationError.noEncoder }
        encoder.label = "Prepare Indices"
        encoder.setBuffer(indices.buffer, offset: 0, index: 0)
        encoder.setBuffer(packed, offset: 0, index: 1)
        encoder.setBytes(&uniforms, length: MemoryLayout<Uniforms>.stride, index: 2)
        // Unused counts are bound to the flag, which the passes never read as them.
        encoder.setBuffer(indexCount?.buffer ?? flagged, offset: indexCount?.offset ?? 0, index: 3)
        encoder.setBuffer(pointDrawArguments?.buffer ?? flagged, offset: pointDrawArguments?.offset ?? 0, index: 4)
        encoder.setBuffer(flagged, offset: 0, index: 5)
        encoder.setBuffer(arguments, offset: 0, index: 6)
        if capacity > 0 {
            encoder.setComputePipelineState(pipelines.prepare)
            encoder.dispatchThreads(MTLSize(width: capacity, height: 1, depth: 1),
                                    threadsPerThreadgroup: MTLSize(width: min(pipelines.prepare.maxTotalThreadsPerThreadgroup, 64), height: 1, depth: 1))
        }
        // A serial encoder runs the finish after every index is checked.
        encoder.setComputePipelineState(pipelines.finish)
        encoder.dispatchThreads(MTLSize(width: 1, height: 1, depth: 1), threadsPerThreadgroup: MTLSize(width: 1, height: 1, depth: 1))
        encoder.endEncoding()

        return (ElementBuffer(adopting: packed, type: .uint32, count: capacity),
                try IndexedDrawArguments(buffer: arguments, offset: 0))
    }

    public static let source = """
    #include <metal_stdlib>
    using namespace metal;

    struct IndexPreparationUniforms {
        uint capacity;
        uint stride;
        uint offset;
        uint hasGPUCount;
        uint pointCapacity;
        uint hasPointGPUCount;
        uint allowsRestart;
        uint reserved;
    };

    // How many indices are valid: all of them, or the count a GPU pass wrote, at most all of them.
    static uint liveIndexCount(constant IndexPreparationUniforms &u, device const uint *indexCount) {
        return u.hasGPUCount != 0 ? min(indexCount[0], u.capacity) : u.capacity;
    }

    kernel void prepareIndicesKernel(device const uchar *source [[buffer(0)]],
                                     device uint *packed [[buffer(1)]],
                                     constant IndexPreparationUniforms &u [[buffer(2)]],
                                     device const uint *indexCount [[buffer(3)]],
                                     device const uint *pointCount [[buffer(4)]],
                                     device atomic_uint *flagged [[buffer(5)]],
                                     uint id [[thread_position_in_grid]]) {
        if (id >= liveIndexCount(u, indexCount)) { return; }
        const uint points = u.hasPointGPUCount != 0 ? min(pointCount[0], u.pointCapacity) : u.pointCapacity;
        const int value = *(device const int *)(source + u.offset + id * u.stride);
        const bool valid = (value == -1 && u.allowsRestart != 0) || (value >= 0 && uint(value) < points);
        packed[id] = valid ? as_type<uint>(value) : 0u;
        if (!valid) { atomic_store_explicit(flagged, 1u, memory_order_relaxed); }
    }

    // MTLDrawIndexedPrimitivesIndirectArguments: index count, instance count, index start, base
    // vertex, base instance.
    kernel void finishIndicesKernel(constant IndexPreparationUniforms &u [[buffer(2)]],
                                    device const uint *indexCount [[buffer(3)]],
                                    device atomic_uint *flagged [[buffer(5)]],
                                    device uint *arguments [[buffer(6)]],
                                    uint id [[thread_position_in_grid]]) {
        if (id != 0) { return; }
        const bool bad = atomic_load_explicit(flagged, memory_order_relaxed) != 0;
        arguments[0] = bad ? 0u : liveIndexCount(u, indexCount);
        arguments[1] = 1u;
        arguments[2] = 0u;
        arguments[3] = 0u;
        arguments[4] = 0u;
    }
    """
}
