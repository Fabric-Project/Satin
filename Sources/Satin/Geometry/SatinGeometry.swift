//
//  SatinGeometry.swift
//
//
//  Created by Reza Ali on 7/17/23.
//

#if SWIFT_PACKAGE
import SatinCore
#endif

open class SatinGeometry: Geometry {
    public internal(set) var geometryData: GeometryData = createGeometryData()

    public var _updateData: Bool = true

    public init(context: Context) {
        super.init(context: context)
        updateGeometryData()
    }

    deinit {
        freeGeometryData(&geometryData)
    }

    open func updateData() {
        freeGeometryData(&geometryData)
        setFrom(geometryData: generateGeometryData())
    }

    override open func update() {
        updateGeometryData()
        super.update()
    }

    override open func prepareVertexData() {
        updateGeometryData()
    }

    open func updateGeometryData() {
        if _updateData {
            updateData()
            _updateData = false
        }
    }

    open func generateGeometryData() -> GeometryData {
        createGeometryData()
    }

    public func setFrom(geometryData: GeometryData) {
        self.geometryData = geometryData

        let vertexCount = Int(geometryData.vertexCount)
        let interleavedBuffer = InterleavedBuffer(
            index: .Vertices,
            data: geometryData.vertexData,
            stride: MemoryLayout<SatinVertex>.size,
            count: vertexCount,
            source: geometryData
        )

        if geometryData.indexCount > 0, let indexData = geometryData.indexData {
            setElements(
                ElementBuffer(
                    type: .uint32,
                    data: indexData,
                    count: Int(geometryData.indexCount) * 3,
                    source: geometryData
                )
            )
        } else {
            setElements(nil)
        }

        var offset = 0
        try! addAttribute(Float3InterleavedBufferAttribute(parent: interleavedBuffer, offset: offset), named: .position)
        offset += MemoryLayout<Float>.size * 4
        try! addAttribute(Float3InterleavedBufferAttribute(parent: interleavedBuffer, offset: offset), named: .normal)
        offset += MemoryLayout<Float>.size * 4
        try! addAttribute(Float2InterleavedBufferAttribute(parent: interleavedBuffer, offset: offset), named: .texcoord)
    }
}
