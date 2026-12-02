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

    var source: Any?

    public private(set) var needsUpdate: Bool = true
    public private(set) var buffer: MTLBuffer?

    /// The geometries using this buffer; see `GeometryBufferObserver`.
    var observers = GeometryBufferObservers()
    var observerCount: Int { observers.count }

    public init(type: MTLIndexType, data: UnsafeMutableRawPointer?, count: Int, source: Any?) {
        self.type = type
        self.data = data
        self.count = count
        self.source = source
    }

    /// Adopts immutable GPU-produced indices; no upload or CPU pointer is needed.
    public init(adopting buffer: MTLBuffer, type: MTLIndexType, count: Int) {
        precondition(count >= 0 && count <= buffer.length / (type == .uint32 ? 4 : 2))
        self.type = type
        self.count = count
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
