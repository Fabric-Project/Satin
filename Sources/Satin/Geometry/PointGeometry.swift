//
//  PointGeometry.swift
//  Satin
//
//  Created by Reza Ali on 10/9/19.
//

import Foundation
import Metal

#if SWIFT_PACKAGE
import SatinCore
#endif

public final class PointGeometry: Geometry {
    public var data: [simd_float3] {
        didSet {
            pointBufferAttribute.data = data
        }
    }

    let pointBufferAttribute = Float3BufferAttribute(defaultValue: .zero, data: [])

    public init(context: Context, data: [simd_float3] = [.zero]) {
        self.data = data
        super.init(context: context, primitiveType: .point)
        try! addAttribute(pointBufferAttribute, named: .position)
        pointBufferAttribute.data = data
    }
}
