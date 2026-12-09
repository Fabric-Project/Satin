//
//  ARLidarMesh.swift
//  Example
//
//  Created by Reza Ali on 4/10/23.
//  Copyright © 2023 Hi-Rez. All rights reserved.
//

#if os(iOS)

import ARKit
import Metal

/// The layout ARKit's mesh vertices have, as a geometry a material takes its layout from: packed
/// float3 positions in buffer 0 (`.Vertices`), where `ARLidarMesh` binds ARKit's vertex buffer.
/// It holds no vertices itself.
func makeARLidarMeshLayout(context: Context) -> Geometry {
    let geometry = Geometry(context: context)
    let vertices = InterleavedBuffer(index: .Vertices, data: nil, stride: MemoryLayout<MTLPackedFloat3>.stride, count: 0, source: nil)
    try! geometry.addAttribute(Float3InterleavedBufferAttribute(parent: vertices, offset: 0), named: .position)
    return geometry
}

public class ARLidarMesh: Renderable {

    override public var opaque: Bool { material?.blending == .disabled }


    public var indexBuffer: MTLBuffer? {
        meshAnchor?.geometry.faces.buffer ?? nil
    }

    public var indexCount: Int {
        (meshAnchor?.geometry.faces.count ?? 0) * 3
    }

    public var vertexBuffer: MTLBuffer? {
        meshAnchor?.geometry.vertices.buffer ?? nil
    }

    public var vertexCount: Int {
        meshAnchor?.geometry.vertices.count ?? 0
    }

    public var normalBuffer: MTLBuffer? {
        meshAnchor?.geometry.normals.buffer ?? nil
    }

    public var normalCount: Int {
        meshAnchor?.geometry.normals.count ?? 0
    }

    public var meshAnchor: ARMeshAnchor?

    public init(context: Context, meshAnchor: ARMeshAnchor, material: Material) {
        self.meshAnchor = meshAnchor
        super.init(context: context, label: "Lidar Mesh \(meshAnchor.identifier)")
        material.setVertexLayout(of: makeARLidarMeshLayout(context: context))
        self.material = material
    }

    override public func setup() {
        setupMaterial()
    }

    func setupMaterial() {}

    required init(from decoder: Decoder) throws {
        try super.init(from: decoder)
    }

    // MARK: - Update

    override public func encode(in context: EncodingContext) throws {
        try material?.encode(in: context)
        try super.encode(in: context)
    }

    override public func update() {
        if let meshAnchor = meshAnchor { localMatrix = meshAnchor.transform }
        super.update()
    }

    // MARK: - Draw

    override public func draw(in context: RenderableDrawContext) throws {
        guard let vertexBuffer = vertexBuffer,
              let indexBuffer = indexBuffer,
              let material = material
        else { return }

        try context.setVertexBuffer(context.vertexUniforms.buffer, offset: context.vertexUniforms.offset, index: .VertexUniforms)
        try context.setVertexBuffer(vertexBuffer, offset: 0, index: .Vertices)
        try material.draw(in: context.materialContext(layout: nil))

        context.geometryContext(instanceCount: 1).drawIndexedPrimitives(
            type: .triangle,
            indexCount: indexCount,
            indexType: .uint32,
            indexBuffer: indexBuffer,
            indexBufferOffset: 0,
            instanceCount: 1
        )
    }
}

#endif
