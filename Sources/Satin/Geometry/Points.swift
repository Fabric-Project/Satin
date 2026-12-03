//
//  Points.swift
//  Satin
//

import Metal
import simd

#if SWIFT_PACKAGE
import SatinCore
#endif

/// Whether the box around a set of points is known. Unknown bounds, as for points a GPU pass wrote,
/// are never culled.
public enum PointsBounds {
    case known(Bounds)
    case unknown

    /// The box around `positions`; unknown when there are none.
    public static func of(_ positions: ContiguousArray<simd_float3>) -> PointsBounds {
        guard !positions.isEmpty else { return .unknown }
        var bounds = createBounds()
        for position in positions {
            bounds = expandBounds(bounds, position)
        }
        return .known(bounds)
    }
}

public enum PointsError: Error, Equatable {
    case missingPosition
    case duplicateAttribute(AttributeName)
    /// More custom attributes than `AttributeName.customIndices` has slots for.
    case tooManyCustomAttributes(limit: Int)
    /// An attribute with fewer elements than there are positions.
    case attributeTooShort(AttributeName)
    /// Draw arguments whose record isn't wholly inside their buffer, or at an offset that isn't a
    /// multiple of 4.
    case drawArgumentsOutOfRange
}

/// A count of points to draw that a GPU pass wrote: a whole `MTLDrawPrimitivesIndirectArguments`
/// (count, instance count 1, vertex start 0, base instance 0) in `buffer` at `offset`, read by GPU
/// passes and indirect draws. Immutable once published, like the points' attributes.
public struct PointsDrawArguments {
    public let buffer: MTLBuffer
    public let offset: Int

    /// Bytes in one record.
    public static let recordLength = MemoryLayout<MTLDrawPrimitivesIndirectArguments>.stride

    /// Throws `drawArgumentsOutOfRange` unless the record at `offset` is 4-byte aligned and lies
    /// wholly inside `buffer`.
    public init(buffer: MTLBuffer, offset: Int) throws {
        guard offset >= 0, offset % 4 == 0,
              offset <= buffer.length - Self.recordLength
        else { throw PointsError.drawArgumentsOutOfRange }
        self.buffer = buffer
        self.offset = offset
    }

    /// The same record: the same buffer at the same offset.
    public func isSameRecord(as other: PointsDrawArguments) -> Bool {
        buffer === other.buffer && offset == other.offset
    }
}

/// How many indices to draw, as a GPU pass wrote it: a whole `MTLDrawIndexedPrimitivesIndirectArguments`
/// (count, instance count 1, then zeros) in `buffer` at `offset`, read by indexed indirect draws.
/// Immutable once published. Its count is its first UInt32, as `PointsDrawArguments`' is.
public struct IndexedDrawArguments {
    public let buffer: MTLBuffer
    public let offset: Int

    /// Bytes in one record.
    public static let recordLength = MemoryLayout<MTLDrawIndexedPrimitivesIndirectArguments>.stride

    /// Throws `drawArgumentsOutOfRange` unless the record at `offset` is 4-byte aligned and lies
    /// wholly inside `buffer`.
    public init(buffer: MTLBuffer, offset: Int) throws {
        guard offset >= 0, offset % 4 == 0,
              offset <= buffer.length - Self.recordLength
        else { throw PointsError.drawArgumentsOutOfRange }
        self.buffer = buffer
        self.offset = offset
    }
}

/// A published set of points: immutable, so it can be held, queued and drawn by any number of
/// consumers while its producer publishes the next. Draw it with `Geometry(context:points:indices:primitiveType:)`.
///
/// Points say what each point is, not how points connect: connectivity is a separate index list
/// with its own count, given to the geometry that draws them. Per-point data that shapes drawing,
/// such as where a stroke starts (`.strokeStart`), is an ordinary attribute.
///
/// Attributes are held by name. They have no slots until a draw binds them: `Geometry.setPoints`
/// gives each one its slot through `AttributeBindings`.
public struct Points: Equatable {
    /// The attributes as declared, position first.
    public let attributes: ContiguousArray<(key: AttributeName, attribute: PublishedAttribute)>
    public let position: PublishedAttribute
    public let bounds: PointsBounds
    /// Where a GPU pass wrote how many of these points to draw, as `MTLDrawPrimitivesIndirectArguments`,
    /// for points whose count only the GPU knows; `count` is then their capacity. Nil draws `count`.
    public let drawArguments: PointsDrawArguments?
    /// Unique among everything published in this process; a new publish always has a new one.
    public let version: UInt64

    public var count: Int { position.count }

    /// Points with `attributes`, which must include `.position` and may each appear once. Every
    /// attribute has at least as many elements as there are positions. `drawArguments` gives a count a
    /// GPU pass wrote.
    public init(attributes: [(AttributeName, PublishedAttribute)], bounds: PointsBounds,
                drawArguments: PointsDrawArguments? = nil) throws {
        guard let position = attributes.first(where: { $0.0 == .position })?.1 else { throw PointsError.missingPosition }
        guard attributes.filter({ $0.0 == .position }).count == 1 else { throw PointsError.duplicateAttribute(.position) }

        var seen = Set<AttributeName>()
        var declared = ContiguousArray<(key: AttributeName, attribute: PublishedAttribute)>()
        // Position first, then the rest in the order given.
        for (key, attribute) in [(AttributeName.position, position)] + attributes.filter({ $0.0 != .position }) {
            guard seen.insert(key).inserted else { throw PointsError.duplicateAttribute(key) }
            // Names a shader tells apart only by case would make the same macros.
            if case let .custom(name) = key,
               seen.contains(where: { if case let .custom(other) = $0 { return other != name && other.caseInsensitiveCompare(name) == .orderedSame }; return false })
            {
                throw PointsError.duplicateAttribute(key)
            }
            guard attribute.count >= position.count else { throw PointsError.attributeTooShort(key) }
            declared.append((key, attribute))
        }
        // Checked here, so a draw can always give every attribute a slot.
        var bindings = ContiguousArray<AttributeBinding>()
        AttributeBindings.assign(declared.lazy.map(\.key), into: &bindings)
        guard bindings.count == declared.count else {
            throw PointsError.tooManyCustomAttributes(limit: AttributeName.customIndices.count)
        }

        self.attributes = declared
        self.position = position
        self.bounds = bounds
        self.drawArguments = drawArguments
        self.version = PublishedVersion.next()
    }

    /// Positions alone, every point in order.
    public init(position: PublishedAttribute, bounds: PointsBounds) {
        self.attributes = [(.position, position)]
        self.position = position
        self.bounds = bounds
        self.drawArguments = nil
        self.version = PublishedVersion.next()
    }

    /// Publishes a copy of `positions`, with their bounds.
    public init(positions: ContiguousArray<simd_float3>, allocator: GPUAllocator) throws {
        let position = try PublishedAttribute.publishing(positions, scalar: .float32, components: 3,
                                                         allocator: allocator, label: "Points Position")
        self.init(position: position, bounds: .of(positions))
    }

    /// The attribute declared for `key`, if any.
    public func attribute(_ key: AttributeName) -> PublishedAttribute? {
        attributes.first(where: { $0.key == key })?.attribute
    }

    public static func == (lhs: Points, rhs: Points) -> Bool {
        lhs.version == rhs.version
    }
}

public extension Points {
    /// The strokes these points draw, read on the CPU: each starts at the first point and wherever
    /// `.strokeStart` is nonzero, and runs to the point before the next start. A stroke of four or
    /// more points whose last has its first's exact position (bit for bit) is closed, and leaves that
    /// repeat out of its range; `closesAll` closes the rest. Nil when the CPU can't read the positions,
    /// or `.strokeStart` when present (see `PublishedAttribute.isCPUWritten`).
    func strokeRanges(closesAll: Bool) -> [(range: Range<Int>, closed: Bool)]? {
        guard let positions = position.cpuFloats(components: 3) else { return nil }
        guard count > 0 else { return [] }
        var starts = [0]
        if let strokeStart = attribute(.strokeStart) {
            guard let flags = strokeStart.cpuBytes() else { return nil }
            for index in 1 ..< count where flags[index] != 0 { starts.append(index) }
        }
        var ranges: [(range: Range<Int>, closed: Bool)] = []
        ranges.reserveCapacity(starts.count)
        for (strokeIndex, start) in starts.enumerated() {
            let end = strokeIndex + 1 < starts.count ? starts[strokeIndex + 1] : count
            let last = end - 1
            let repeatsFirst = end - start >= 4 && (0 ..< 3).allSatisfy {
                positions[start * 3 + $0].bitPattern == positions[last * 3 + $0].bitPattern
            }
            ranges.append(repeatsFirst ? (start ..< last, true) : (start ..< end, closesAll))
        }
        return ranges
    }

    /// How many strokes these points draw at most, without reading them on the GPU: one without
    /// `.strokeStart`, its starts when the CPU can read it, else one per point.
    var strokeCapacity: Int {
        guard let strokeStart = attribute(.strokeStart) else { return min(count, 1) }
        guard let flags = strokeStart.cpuBytes() else { return count }
        return min(count, 1) + flags.dropFirst().reduce(0) { $0 + ($1 != 0 ? 1 : 0) }
    }
}
