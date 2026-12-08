//
//  GeometrySnapshot.swift
//  Satin
//

import Metal
import simd

/// What a geometry draws, published: its points, with every per-vertex attribute by name, and the
/// indices it draws them by, so they can be edited and drawn again (`Geometry.setPoints(_:indices:)`)
/// without the geometry. Published attributes are kept as they are. Attributes the CPU builds are
/// taken from the geometry's current upload when it has one, which a change replaces rather than
/// rewrites, and copied otherwise; each interleaved buffer once, keeping its offsets and stride. So
/// later changes to the geometry never reach a snapshot already taken.
public struct GeometrySnapshot {
    public let points: Points
    /// One int32 per index, -1 restarting a strip (0xFFFFFFFF, Metal's uint32 restart). Nil when the
    /// geometry draws its points in order; empty when it draws nothing.
    public let indices: PublishedAttribute?
    /// How many of `indices` a GPU pass counted, when one did; `indices.count` is then their capacity.
    /// Its count is its first UInt32.
    public let indexedDrawArguments: IndexedDrawArguments?
    /// Attributes the snapshot couldn't carry: per-instance data, layouts no `AttributeScalar` names,
    /// or attributes with fewer elements than there are vertices.
    public let leftOut: [AttributeName]
    /// The geometry has a joint palette, its pose, which the snapshot doesn't carry: its joint
    /// attributes are in `points`, drawn unposed. A pieces' joints, which `Geometry.setPieces` makes
    /// from the pieces, are left out instead.
    public let leftOutPose: Bool

    /// What each published value was made from, to keep it when that hasn't changed.
    fileprivate let attributeSources: [(name: AttributeName, source: SnapshotSource, attribute: PublishedAttribute)]
    fileprivate let indexSource: SnapshotSource?
    fileprivate let drewNothing: Bool
    fileprivate let drawArguments: PointsDrawArguments?
    fileprivate let geometryID: String
}

/// The same box, or both unknown.
fileprivate func isSameBounds(_ lhs: Bounds?, _ rhs: Bounds?) -> Bool {
    switch (lhs, rhs) {
        case (nil, nil): return true
        case let (left?, right?): return left.equals(right)
        default: return false
    }
}

public enum GeometrySnapshotError: Error, Equatable {
    /// Tessellated geometry is made by the GPU as it draws, so there are no points to take.
    case tessellated
    /// A posed view draws another geometry in its own pose; take the source geometry instead.
    case posed
    /// The geometry has no positions.
    case missingPosition
    /// A uint32 index too big for an int32 index list: only 0xFFFFFFFF, restart, is.
    case indexOutOfRange(position: Int, value: UInt32)
    /// uint16 indices only the GPU holds can't be widened to int32 without a GPU pass.
    case gpuShortIndices
}

/// A source buffer as it was copied: its identity and how many times it had changed.
fileprivate struct SnapshotSource: Equatable {
    let id: String
    let revision: UInt64
}

public extension Geometry {
    /// This geometry as published points and indices (see `GeometrySnapshot`). With `previous`, a
    /// snapshot of this geometry, whatever hasn't changed since is kept, and an unchanged geometry
    /// gives `previous` back as it is.
    func snapshot(reusing previous: GeometrySnapshot? = nil, allocator: GPUAllocator) throws -> GeometrySnapshot {
        guard !(self is TessellationGeometry) else { throw GeometrySnapshotError.tessellated }
        guard !(self is PosedGeometry) else { throw GeometrySnapshotError.posed }
        prepareVertexData()
        guard getAttribute(named: .position) != nil else { throw GeometrySnapshotError.missingPosition }
        let previous = previous?.geometryID == id ? previous : nil

        // Joints `setPieces` made are derived from the pieces: they come back with the pieces.
        let piecesMakeJoints = pieces != nil
        var attributeSources: [(name: AttributeName, source: SnapshotSource, attribute: PublishedAttribute)] = []
        var leftOut: [AttributeName] = []
        // Each interleaved buffer is copied once, and its attributes share the copy.
        var interleavedCopies: [(source: SnapshotSource, buffer: MTLBuffer)] = []
        for binding in attributeBindings {
            let name = binding.key
            if piecesMakeJoints, name == .jointIndices || name == .jointWeights { continue }
            guard let attribute = vertexAttributes[binding.index] else { continue }
            guard attribute.stepFunction == .perVertex, attribute.count >= vertexCount,
                  let published = try publishedSnapshot(of: attribute, name: name, previous: previous,
                                                        interleavedCopies: &interleavedCopies, allocator: allocator)
            else {
                leftOut.append(name)
                continue
            }
            attributeSources.append((name, published.source, published.attribute))
        }

        let indexSource = elementBuffer.map { SnapshotSource(id: $0.id, revision: $0.revision) }
        // The points draw unposed, so they carry the rest box (`computeBounds()` without the pose).
        let bounds = restBounds()
        let isPosed = jointPalette != nil
        if let previous, previous.drewNothing == drawsNothing, previous.indexSource == indexSource,
           isSameBounds(previous.points.bounds, bounds), previous.leftOutPose == isPosed,
           previous.drawArguments.map({ drawArguments?.isSameRecord(as: $0) ?? false }) ?? (drawArguments == nil),
           previous.indexedDrawArguments.map({ $0.buffer === indexedDrawArguments?.buffer && $0.offset == indexedDrawArguments?.offset })
               ?? (indexedDrawArguments == nil),
           previous.attributeSources.count == attributeSources.count,
           zip(previous.attributeSources, attributeSources).allSatisfy({ $0.name == $1.name && $0.attribute === $1.attribute })
        {
            return previous
        }

        let indices: PublishedAttribute?
        if indexSource != nil, let previous, previous.indexSource == indexSource, previous.drewNothing == drawsNothing {
            indices = previous.indices
        } else {
            indices = try publishedIndices(allocator: allocator)
        }

        let points = try Points(attributes: attributeSources.map { ($0.name, $0.attribute) }, bounds: bounds, drawArguments: drawArguments)
        return GeometrySnapshot(points: points, indices: indices, indexedDrawArguments: indexedDrawArguments, leftOut: leftOut, leftOutPose: isPosed,
                                attributeSources: attributeSources, indexSource: indexSource, drewNothing: drawsNothing,
                                drawArguments: drawArguments, geometryID: id)
    }

    /// `attribute` published: itself when it already is, else a copy of its data, or the previous
    /// snapshot's copy when its source hasn't changed. Nil for a layout no `AttributeScalar` names.
    private func publishedSnapshot(of attribute: VertexAttribute, name: AttributeName, previous: GeometrySnapshot?,
                                   interleavedCopies: inout [(source: SnapshotSource, buffer: MTLBuffer)],
                                   allocator: GPUAllocator) throws -> (source: SnapshotSource, attribute: PublishedAttribute)?
    {
        let count = vertexCount
        if let published = attribute as? PublishedAttribute {
            return (SnapshotSource(id: published.id, revision: 0), published)
        }
        guard let element = Self.scalarAndComponents(of: attribute.format) else { return nil }

        let source: SnapshotSource
        if let interleaved = attribute as? InterleavedBufferAttribute {
            source = SnapshotSource(id: interleaved.parent.id, revision: interleaved.parent.revision)
        } else if let buffered = attribute as? BufferAttribute {
            source = SnapshotSource(id: buffered.id, revision: buffered.revision)
        } else {
            return nil
        }
        if let kept = previous?.attributeSources.first(where: { $0.name == name && $0.source == source }) {
            return (source, kept.attribute)
        }

        if let interleaved = attribute as? InterleavedBufferAttribute {
            let parent = interleaved.parent
            guard let data = parent.data, parent.length > 0 else { return nil }
            let buffer: MTLBuffer
            if let copied = interleavedCopies.first(where: { $0.source == source }) {
                buffer = copied.buffer
            } else if !parent.needsUpdate, let uploaded = parent.buffer, uploaded.length >= parent.length {
                // A current upload is never written again: a change uploads a new buffer.
                buffer = uploaded
                interleavedCopies.append((source, buffer))
            } else {
                buffer = try allocator.makeBuffer(length: parent.length, memoryClass: .cpuWrites, label: "Geometry Snapshot")
                buffer.contents().copyMemory(from: data, byteCount: parent.length)
                interleavedCopies.append((source, buffer))
            }
            let layout = AttributeLayout(scalar: element.scalar, components: element.components,
                                         byteOffset: interleaved.offset, byteStride: parent.stride)
            return (source, PublishedAttribute(adopting: buffer, layout: layout, count: count, isCPUWritten: true))
        }

        guard let buffered = attribute as? BufferAttribute else { return nil }
        let layout = AttributeLayout(scalar: element.scalar, components: element.components, byteOffset: 0, byteStride: buffered.stride)
        // A current upload is never written again: a change uploads a new buffer.
        if !buffered.needsUpdate, let uploaded = buffered.buffer, uploaded.length >= buffered.length {
            return (source, PublishedAttribute(adopting: uploaded, layout: layout, count: count, isCPUWritten: true))
        }
        let bytes = buffered.getData()
        guard !bytes.isEmpty else { return nil }
        let buffer = try allocator.makeBuffer(length: bytes.count, memoryClass: .cpuWrites, label: "Geometry Snapshot")
        bytes.copyBytes(to: UnsafeMutableRawBufferPointer(start: buffer.contents(), count: bytes.count))
        return (source, PublishedAttribute(adopting: buffer, layout: layout, count: count, isCPUWritten: true))
    }

    /// The indices as one int32 each: uint32 ones as they are, uint16 ones widened, restart as -1.
    /// Nil without indices; empty when the geometry draws nothing.
    private func publishedIndices(allocator: GPUAllocator) throws -> PublishedAttribute? {
        let layout = AttributeLayout(scalar: .int32, components: 1, byteOffset: 0, byteStride: 4)
        if drawsNothing {
            let empty = try allocator.makeBuffer(length: 4, memoryClass: .cpuWrites, label: "Geometry Snapshot Indices")
            return PublishedAttribute(adopting: empty, layout: layout, count: 0, isCPUWritten: true)
        }
        guard let elementBuffer else { return nil }
        let count = elementBuffer.count

        // Adopted indices are published already: uint32 ones are int32 ones as they are.
        guard let data = elementBuffer.data else {
            guard let adopted = elementBuffer.buffer else { return nil }
            guard elementBuffer.type == .uint32 else { throw GeometrySnapshotError.gpuShortIndices }
            return PublishedAttribute(adopting: adopted,
                                      layout: AttributeLayout(scalar: .int32, components: 1, byteOffset: elementBuffer.byteOffset, byteStride: 4),
                                      count: count, isCPUWritten: false)
        }

        let buffer = try allocator.makeBuffer(length: max(count, 1) * 4, memoryClass: .cpuWrites, label: "Geometry Snapshot Indices")
        let destination = buffer.contents().bindMemory(to: Int32.self, capacity: max(count, 1))
        if elementBuffer.type == .uint32 {
            let source = UnsafeRawPointer(data).bindMemory(to: UInt32.self, capacity: count)
            for position in 0 ..< count {
                let value = source[position]
                guard value <= UInt32(Int32.max) || value == UInt32.max else {
                    throw GeometrySnapshotError.indexOutOfRange(position: position, value: value)
                }
                destination[position] = Int32(bitPattern: value)
            }
        } else {
            let source = UnsafeRawPointer(data).bindMemory(to: UInt16.self, capacity: count)
            for position in 0 ..< count {
                let value = source[position]
                destination[position] = value == UInt16.max ? -1 : Int32(value)
            }
        }
        return PublishedAttribute(adopting: buffer, layout: layout, count: count, isCPUWritten: true)
    }

    /// The scalar and component count of a vertex format, or nil for one no `AttributeScalar` names.
    private static func scalarAndComponents(of format: MTLVertexFormat) -> (scalar: AttributeScalar, components: Int)? {
        switch format {
            case .float: return (.float32, 1)
            case .float2: return (.float32, 2)
            case .float3: return (.float32, 3)
            case .float4: return (.float32, 4)
            case .half: return (.float16, 1)
            case .half2: return (.float16, 2)
            case .half3: return (.float16, 3)
            case .half4: return (.float16, 4)
            case .int: return (.int32, 1)
            case .int2: return (.int32, 2)
            case .int3: return (.int32, 3)
            case .int4: return (.int32, 4)
            case .uint: return (.uint32, 1)
            case .uint2: return (.uint32, 2)
            case .uint3: return (.uint32, 3)
            case .uint4: return (.uint32, 4)
            case .short: return (.int16, 1)
            case .short2: return (.int16, 2)
            case .short3: return (.int16, 3)
            case .short4: return (.int16, 4)
            case .ushort: return (.uint16, 1)
            case .ushort2: return (.uint16, 2)
            case .ushort3: return (.uint16, 3)
            case .ushort4: return (.uint16, 4)
            case .uchar: return (.uint8, 1)
            case .uchar2: return (.uint8, 2)
            case .uchar3: return (.uint8, 3)
            case .uchar4: return (.uint8, 4)
            case .ucharNormalized: return (.uint8Normalized, 1)
            case .uchar2Normalized: return (.uint8Normalized, 2)
            case .uchar3Normalized: return (.uint8Normalized, 3)
            case .uchar4Normalized: return (.uint8Normalized, 4)
            default: return nil
        }
    }
}
