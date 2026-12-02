import Metal

/// Immutable GPU-authored strip topology. Each 16-byte record is four UInt32s: start, count,
/// closed (0/1), reserved (0). Records must be ordered, nonoverlapping ranges within the live
/// points. Empty records are allowed. Producers must publish new buffers for each evaluation.
/// `indices` contains uint32 indices with UInt32.max strip restarts, including unused padding;
/// it lets ordinary line/triangle-strip geometry draw these points without a CPU readback.
public struct GPUPointStrips {
    public let records: MTLBuffer
    public let count: Int
    public let elements: ElementBuffer

    public init(records: MTLBuffer, count: Int, indices: MTLBuffer, indexCount: Int) throws {
        guard count >= 0, count <= records.length / 16,
              indexCount >= 0, indexCount <= indices.length / 4 else { throw PointsError.topologyOutOfRange }
        self.records = records
        self.count = count
        self.elements = ElementBuffer(adopting: indices, type: .uint32, count: indexCount)
    }
}
