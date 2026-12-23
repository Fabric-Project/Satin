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

    /// Every triangle its own three corners, with its face normal and the generator's texture
    /// coordinates, so it shades faceted; off, triangles share the generator's vertices. Changing it
    /// regenerates, like any of the generator's parameters.
    public var flatFaces: Bool = false {
        didSet {
            if oldValue != flatFaces {
                _updateData = true
            }
        }
    }

    public init(context: Context) {
        super.init(context: context)
        updateGeometryData()
    }

    deinit {
        freeGeometryData(&geometryData)
    }

    open func updateData() {
        freeGeometryData(&geometryData)
        var generated = generateGeometryData()
        guard flatFaces, generated.indexCount > 0 else {
            setFrom(geometryData: generated)
            return
        }
        var flattened = createGeometryData()
        flattenGeometryData(&flattened, &generated)
        freeGeometryData(&generated)
        setFrom(geometryData: flattened)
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
