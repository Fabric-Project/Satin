//
//  ARPlaneContainer.swift
//  Example
//
//  Created by Reza Ali on 4/26/23.
//  Copyright © 2023 Hi-Rez. All rights reserved.
//

#if os(iOS)

import ARKit
import Foundation
import Metal

class ARPlaneMesh: Mesh {
    public var anchor: ARPlaneAnchor {
        didSet {
            updateAnchor()
        }
    }

    public init(context: Context, label: String, anchor: ARPlaneAnchor, material: Satin.Material) {
        self.anchor = anchor
        let geometry = Geometry(context: context)
        try! geometry.addAttribute(Float3BufferAttribute(defaultValue: .zero, data: []), named: .position)
        try! geometry.addAttribute(Float2BufferAttribute(defaultValue: .zero, data: []), named: .texcoord)
        super.init(context: context, geometry: geometry, material: material)
        self.label = label
    }

    required init(from decoder: Decoder) throws {
        fatalError("init(from:) has not been implemented")
    }

    private func updateAnchor() {
        updateTransform()
        updateGeometry()
    }

    private func updateTransform() {
        worldMatrix = anchor.transform
    }

    private func updateGeometry() {
        guard let positionBuffer = geometry.getAttribute(named: .position) as? Float3BufferAttribute,
              let texcoordBuffer = geometry.getAttribute(named: .texcoord) as? Float2BufferAttribute else { return }

        positionBuffer.data = anchor.geometry.vertices
        texcoordBuffer.data = anchor.geometry.textureCoordinates

        // ARKit's uint16 indices, widened to Satin's uint32 ones.
        var elements = anchor.geometry.triangleIndices.map { UInt32($0) }
        geometry.setElements(ElementBuffer(data: &elements, count: elements.count, source: elements))
    }
}

#endif
