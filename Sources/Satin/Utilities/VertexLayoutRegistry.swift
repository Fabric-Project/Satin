//
//  VertexLayoutRegistry.swift
//  Satin
//

import Metal

/// Gives every distinct vertex layout a small integer, so a per-draw pipeline lookup compares
/// integers instead of `MTLVertexDescriptor`s. Descriptors are interned by value: equal layouts share
/// one ID, its position here, for the life of the process. An app draws with a handful of distinct
/// layouts, and a lookup runs only when a geometry hands over a new descriptor object, so the layouts
/// are compared in turn rather than hashed.
enum VertexLayoutRegistry {
    private static let lock = UnfairLock()
    /// Copies, so a later change to a caller's descriptor can't change what an ID stands for.
    private nonisolated(unsafe) static var layouts: [MTLVertexDescriptor] = []

    static func layoutID(for descriptor: MTLVertexDescriptor) -> Int {
        lock.sync {
            if let layoutID = layouts.firstIndex(where: { $0 == descriptor }) { return layoutID }

            layouts.append((descriptor.copy() as? MTLVertexDescriptor) ?? descriptor)
            return layouts.count - 1
        }
    }
}

/// The interned layout ID of the last descriptor object it was asked about. Asking again about the
/// same object costs a pointer compare; a different object is interned again. A descriptor changed
/// in place after it was interned keeps its old ID, so replace a descriptor rather than editing it.
struct InternedVertexLayout {
    private var descriptor: MTLVertexDescriptor?
    private var layoutID = 0

    mutating func layoutID(for descriptor: MTLVertexDescriptor) -> Int {
        if self.descriptor === descriptor { return layoutID }

        layoutID = VertexLayoutRegistry.layoutID(for: descriptor)
        self.descriptor = descriptor
        return layoutID
    }
}

/// Gives every distinct table of custom attribute bindings a small integer, 0 for a table with
/// none, so a pipeline lookup compares integers. Standard attributes are left out: their slots never
/// change, and the vertex layout already tells them apart. Tables are interned by value for the life
/// of the process and compared in turn, as layouts are; a lookup runs only when a geometry's
/// bindings change, never per draw.
enum AttributeNamesRegistry {
    private static let lock = UnfairLock()
    private nonisolated(unsafe) static var tables: [ContiguousArray<AttributeBinding>] = []

    static func namesID(for bindings: ContiguousArray<AttributeBinding>) -> Int {
        guard bindings.contains(where: { $0.key.standardIndex == nil }) else { return 0 }
        let custom = ContiguousArray(bindings.lazy.filter { $0.key.standardIndex == nil })
        return lock.sync {
            if let position = tables.firstIndex(of: custom) { return position + 1 }
            tables.append(custom)
            return tables.count
        }
    }
}
