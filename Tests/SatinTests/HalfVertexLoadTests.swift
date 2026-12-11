import Foundation
import Metal
import ModelIO
@testable import Satin
import XCTest

/// Models whose vertex attributes are stored as half floats load as float32: Satin geometry, and
/// so its snapshots, points and streams, carries no half data.
final class HalfVertexLoadTests: XCTestCase {
    func testHalfAttributesLoadAsFloat32() throws {
        let device = try XCTUnwrap(MTLCreateSystemDefaultDevice())
        let context = VisualTestHarness.makeContext(device: device)

        // Three vertices, interleaved: a float3 position (12 bytes) and a half2 texture coordinate
        // (4 bytes), 16 bytes apart. Halves by their bits, so the test needs no Float16 type.
        let positions: [simd_float3] = [[0, 0, 0], [1, 0, 0], [0, 1, 0]]
        let texcoordBits: [(UInt16, UInt16)] = [(0x3C00, 0xC100), (0x3800, 0x7BFF), (0x0000, 0x4000)]
        var bytes = Data(count: 48)
        bytes.withUnsafeMutableBytes { buffer in
            for vertex in 0 ..< 3 {
                let base = vertex * 16
                for component in 0 ..< 3 {
                    buffer.storeBytes(of: positions[vertex][component], toByteOffset: base + component * 4, as: Float.self)
                }
                buffer.storeBytes(of: texcoordBits[vertex].0, toByteOffset: base + 12, as: UInt16.self)
                buffer.storeBytes(of: texcoordBits[vertex].1, toByteOffset: base + 14, as: UInt16.self)
            }
        }

        let allocator = MDLMeshBufferDataAllocator()
        let descriptor = MDLVertexDescriptor()
        descriptor.attributes[0] = MDLVertexAttribute(name: MDLVertexAttributePosition, format: .float3, offset: 0, bufferIndex: 0)
        descriptor.attributes[1] = MDLVertexAttribute(name: MDLVertexAttributeTextureCoordinate, format: .half2, offset: 12, bufferIndex: 0)
        descriptor.layouts[0] = MDLVertexBufferLayout(stride: 16)
        var indices: [UInt32] = [0, 1, 2]
        let indexData = Data(bytes: &indices, count: indices.count * MemoryLayout<UInt32>.stride)
        let submesh = MDLSubmesh(indexBuffer: allocator.newBuffer(with: indexData, type: .index), indexCount: 3,
                                 indexType: .uInt32, geometryType: .triangles, material: nil)
        let mdlMesh = MDLMesh(vertexBuffer: allocator.newBuffer(with: bytes, type: .vertex), vertexCount: 3,
                              descriptor: descriptor, submeshes: [submesh])

        let mesh = loadMesh(mdlMesh: mdlMesh, context: context, textureLoader: nil, instanced: false,
                            materials: LoadedMaterials(), generatesNormals: false)

        let texcoords = try XCTUnwrap(mesh.geometry.getAttribute(named: .texcoord) as? Float2BufferAttribute,
                                      "A half2 texture coordinate loads as a float2 attribute")
        XCTAssertEqual(texcoords.data, [simd_float2(1, -2.5), simd_float2(0.5, 65504), simd_float2(0, 2)])
        XCTAssertNotNil(mesh.geometry.getAttribute(named: .position), "Float attributes beside it still load")
    }
}
