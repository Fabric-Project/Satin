//
//  ElementBuffer.swift
//
//
//  Created by Reza Ali on 7/17/23.
//

import Foundation
import Metal

public class ElementBuffer: Equatable {
    public let id: String = UUID().uuidString

    public private(set) var type: MTLIndexType
    public private(set) var data: UnsafeMutableRawPointer?
    public var size: Int {
        type == .uint32 ? MemoryLayout<UInt32>.stride : MemoryLayout<UInt16>.stride
    }

    public private(set) var count: Int // represents the total number of indices
    public var length: Int { size * count }
    /// Where the first index starts in `buffer`: nonzero only for an adopted buffer.
    public private(set) var byteOffset: Int = 0

    var source: Any?

    public private(set) var needsUpdate: Bool = true
    public private(set) var buffer: MTLBuffer?
    /// Counts changes to the indices, so a copy of them can tell whether it is current.
    public private(set) var revision: UInt64 = 0

    /// The geometries using this buffer; see `GeometryBufferObserver`.
    var observers = GeometryBufferObservers()
    var observerCount: Int { observers.count }

    public init(type: MTLIndexType, data: UnsafeMutableRawPointer?, count: Int, source: Any?) {
        self.type = type
        self.data = data
        self.count = count
        self.source = source
    }

    /// Adopts immutable published indices, `count` of them from `byteOffset` (a multiple of the index
    /// size); no upload or CPU pointer is needed.
    public init(adopting buffer: MTLBuffer, type: MTLIndexType, count: Int, byteOffset: Int = 0) {
        let indexSize = type == .uint32 ? 4 : 2
        precondition(count >= 0 && byteOffset >= 0 && byteOffset % indexSize == 0 && byteOffset + count * indexSize <= buffer.length)
        self.type = type
        self.count = count
        self.byteOffset = byteOffset
        self.buffer = buffer
        self.data = nil
        self.source = nil
        self.needsUpdate = false
    }

    public func updateData(data: UnsafeMutableRawPointer?, count: Int, source: Any?) {
        self.data = data
        self.count = count
        self.source = source
        needsUpdate = true
        revision &+= 1
        observers.notifyIndexDataChanged()
    }

    func markClean() {
        needsUpdate = false
    }

    func getBuffer(device: MTLDevice) -> MTLBuffer? {
        if !needsUpdate { return buffer }
        guard count > 0, let data else { return nil }

        if needsUpdate {
            buffer = device.makeBuffer(bytes: data, length: length)
            buffer?.label = "Indices"
            needsUpdate = false
        }

        return buffer
    }

    deinit {
        source = nil
    }

    public static func == (lhs: ElementBuffer, rhs: ElementBuffer) -> Bool {
        lhs === rhs
    }
}
