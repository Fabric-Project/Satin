//
//  PolyhedronGeometry.swift
//  Satin
//

import Metal
import simd

#if SWIFT_PACKAGE
import SatinCore
#endif

/// A flat-faced solid, centred on the origin.
public enum PolyhedronShape: Equatable, Sendable {
    case tetrahedron
    case cube
    case octahedron
    case dodecahedron
    case icosahedron
    /// Two n-sided faces, top and bottom, joined by n quads.
    case prism(sides: Int)
    /// Two n-sided faces, the top turned half a side, joined by 2n triangles.
    case antiprism(sides: Int)
    /// An n-sided base and n triangles meeting at the apex.
    case pyramid(sides: Int)
    /// Two pyramids joined at their n-sided base.
    case bipyramid(sides: Int)

    public static let sidesRange = 3 ... 256

    /// The Platonic solids, which have no sides or height to set.
    public var isPlatonic: Bool {
        switch self {
        case .tetrahedron, .cube, .octahedron, .dodecahedron, .icosahedron: return true
        case .prism, .antiprism, .pyramid, .bipyramid: return false
        }
    }
}

/// A polyhedron's faces as an indexed triangle list of SatinVertex.
///
/// The Platonic solids have every corner on a sphere of `radius`. The n-sided shapes have their
/// rings at `radius` and their height along y.
///
/// With `flatFaces`, every face has its own corners, the face's normal, and texture coordinates
/// laid out by its own plane, so it shades faceted. Without, each corner is one vertex with the
/// average of its faces' normals and spherical texture coordinates, so the vertices are the
/// shape's corners and the indices its real faces.
public final class PolyhedronGeometry: Geometry {
    public var shape: PolyhedronShape {
        didSet {
            if oldValue != shape {
                _updateGeometry = true
            }
        }
    }

    public var radius: Float {
        didSet {
            if oldValue != radius {
                _updateGeometry = true
            }
        }
    }

    /// The n-sided shapes' height; the Platonic solids have none.
    public var height: Float {
        didSet {
            if oldValue != height {
                _updateGeometry = true
            }
        }
    }

    public var flatFaces: Bool {
        didSet {
            if oldValue != flatFaces {
                _updateGeometry = true
            }
        }
    }

    public private(set) var vertexData: [SatinVertex] = []
    public private(set) var indexData: [UInt32] = []

    private var _updateGeometry = true

    public init(context: Context, shape: PolyhedronShape, radius: Float = 1, height: Float = 2, flatFaces: Bool = true) {
        self.shape = shape
        self.radius = radius
        self.height = height
        self.flatFaces = flatFaces
        super.init(context: context)
        setupGeometry()
    }

    // Regenerating is CPU work: it belongs to the update, before the buffers are refreshed.
    override public func update() {
        updateGeometry()
        super.update()
    }

    override public func prepareVertexData() {
        updateGeometry()
    }

    private func updateGeometry() {
        if _updateGeometry {
            setupGeometry()
        }
    }

    private func setupGeometry() {
        let polyhedron = Polyhedron.make(shape, radius: radius, height: height)
        if flatFaces {
            polyhedron.flatVertices(vertices: &vertexData, indices: &indexData)
        } else {
            polyhedron.sharedVertices(vertices: &vertexData, indices: &indexData)
        }

        let interleavedBuffer = InterleavedBuffer(
            index: .Vertices,
            data: &vertexData,
            stride: MemoryLayout<SatinVertex>.size,
            count: vertexData.count,
            source: vertexData
        )

        setElements(
            ElementBuffer(
                data: &indexData,
                count: indexData.count,
                source: indexData
            )
        )

        let componentSize = MemoryLayout<Float>.size
        try! addAttribute(Float3InterleavedBufferAttribute(parent: interleavedBuffer, offset: 0), named: .position)
        try! addAttribute(Float3InterleavedBufferAttribute(parent: interleavedBuffer, offset: componentSize * 4), named: .normal)
        try! addAttribute(Float2InterleavedBufferAttribute(parent: interleavedBuffer, offset: componentSize * 8), named: .texcoord)

        _updateGeometry = false
    }
}

/// Corners and faces, each face its corners' indices in counter-clockwise order seen from outside.
struct Polyhedron {
    var corners: [simd_float3]
    var faces: [[Int]]

    static func make(_ shape: PolyhedronShape, radius: Float, height: Float) -> Polyhedron {
        let height = max(abs(height), 0.0001)
        switch shape {
        case .tetrahedron:
            return platonic([[1, 1, 1], [1, -1, -1], [-1, 1, -1], [-1, -1, 1]], faces: [[0, 1, 2], [0, 1, 3], [0, 2, 3], [1, 2, 3]], radius: radius)
        case .cube:
            // Corner index bits: x 4, y 2, z 1, set for +.
            let corners: [simd_float3] = (0 ..< 8).map { index in
                [index & 4 != 0 ? 1 : -1, index & 2 != 0 ? 1 : -1, index & 1 != 0 ? 1 : -1]
            }
            return platonic(corners, faces: [[0, 1, 3, 2], [4, 5, 7, 6], [0, 1, 5, 4], [2, 3, 7, 6], [0, 2, 6, 4], [1, 3, 7, 5]], radius: radius)
        case .octahedron:
            let corners: [simd_float3] = [[1, 0, 0], [-1, 0, 0], [0, 1, 0], [0, -1, 0], [0, 0, 1], [0, 0, -1]]
            var faces: [[Int]] = []
            for x in 0 ... 1 {
                for y in 2 ... 3 {
                    for z in 4 ... 5 {
                        faces.append([x, y, z])
                    }
                }
            }
            return platonic(corners, faces: faces, radius: radius)
        case .icosahedron:
            return icosahedron(radius: radius)
        case .dodecahedron:
            return icosahedron(radius: radius).dual(radius: radius)
        case let .prism(sides):
            let sides = clampedSides(sides)
            let bottom = ring(sides: sides, radius: radius, y: -height / 2, turn: 0)
            let top = ring(sides: sides, radius: radius, y: height / 2, turn: 0)
            var faces: [[Int]] = [Array(0 ..< sides), Array(sides ..< 2 * sides)]
            for side in 0 ..< sides {
                let next = (side + 1) % sides
                faces.append([side, next, sides + next, sides + side])
            }
            return Polyhedron(corners: bottom + top, faces: faces).ordered()
        case let .antiprism(sides):
            let sides = clampedSides(sides)
            let bottom = ring(sides: sides, radius: radius, y: -height / 2, turn: 0)
            let top = ring(sides: sides, radius: radius, y: height / 2, turn: 0.5)
            var faces: [[Int]] = [Array(0 ..< sides), Array(sides ..< 2 * sides)]
            for side in 0 ..< sides {
                let next = (side + 1) % sides
                faces.append([side, next, sides + side])
                faces.append([sides + side, next, sides + next])
            }
            return Polyhedron(corners: bottom + top, faces: faces).ordered()
        case let .pyramid(sides):
            let sides = clampedSides(sides)
            let base = ring(sides: sides, radius: radius, y: -height / 2, turn: 0)
            var faces: [[Int]] = [Array(0 ..< sides)]
            for side in 0 ..< sides {
                faces.append([side, (side + 1) % sides, sides])
            }
            return Polyhedron(corners: base + [[0, height / 2, 0]], faces: faces).ordered()
        case let .bipyramid(sides):
            let sides = clampedSides(sides)
            let equator = ring(sides: sides, radius: radius, y: 0, turn: 0)
            var faces: [[Int]] = []
            for side in 0 ..< sides {
                faces.append([side, (side + 1) % sides, sides])
                faces.append([side, (side + 1) % sides, sides + 1])
            }
            return Polyhedron(corners: equator + [[0, height / 2, 0], [0, -height / 2, 0]], faces: faces).ordered()
        }
    }

    private static func clampedSides(_ sides: Int) -> Int {
        min(max(sides, PolyhedronShape.sidesRange.lowerBound), PolyhedronShape.sidesRange.upperBound)
    }

    /// `sides` corners at `radius` around y, the first turned `turn` of a side from +x.
    private static func ring(sides: Int, radius: Float, y: Float, turn: Float) -> [simd_float3] {
        (0 ..< sides).map { side in
            let angle = (Float(side) + turn) * 2 * .pi / Float(sides)
            return [radius * cos(angle), y, radius * sin(angle)]
        }
    }

    private static func platonic(_ corners: [simd_float3], faces: [[Int]], radius: Float) -> Polyhedron {
        Polyhedron(corners: corners.map { normalize($0) * radius }, faces: faces).ordered()
    }

    /// Twelve corners at the golden ratio's rectangles; its faces every three corners an edge apart.
    private static func icosahedron(radius: Float) -> Polyhedron {
        let golden = (1 + Float(5).squareRoot()) / 2
        var corners: [simd_float3] = []
        for first: Float in [-1, 1] {
            for second in [-golden, golden] {
                corners.append([0, first, second])
                corners.append([first, second, 0])
                corners.append([second, 0, first])
            }
        }
        let edgeSquared: Float = 4
        func isEdge(_ a: Int, _ b: Int) -> Bool { abs(distance_squared(corners[a], corners[b]) - edgeSquared) < 0.01 }
        var faces: [[Int]] = []
        for a in 0 ..< corners.count {
            for b in a + 1 ..< corners.count where isEdge(a, b) {
                for c in b + 1 ..< corners.count where isEdge(a, c) && isEdge(b, c) {
                    faces.append([a, b, c])
                }
            }
        }
        return platonic(corners, faces: faces, radius: radius)
    }

    /// The dual: a corner at each face's centre, pushed out to `radius`, and a face around each corner.
    func dual(radius: Float) -> Polyhedron {
        let centres = faces.map { face in normalize(face.reduce(simd_float3.zero) { $0 + corners[$1] }) * radius }
        let dualFaces = corners.indices.map { corner in faces.indices.filter { faces[$0].contains(corner) } }
        return Polyhedron(corners: centres, faces: dualFaces).ordered()
    }

    /// Each face's corners turned counter-clockwise seen from outside. Convex and around the origin,
    /// so a face's centre points out of it.
    func ordered() -> Polyhedron {
        var ordered = self
        ordered.faces = faces.map { face in
            let centre = face.reduce(simd_float3.zero) { $0 + corners[$1] } / Float(face.count)
            let outward = normalize(centre)
            let across = normalize(corners[face[0]] - centre)
            let along = cross(outward, across)
            return face.sorted { first, second in
                let toFirst = corners[first] - centre
                let toSecond = corners[second] - centre
                return atan2(dot(toFirst, along), dot(toFirst, across)) < atan2(dot(toSecond, along), dot(toSecond, across))
            }
        }
        return ordered
    }

    /// A face's normal, from all its corners (Newell's method).
    func normal(of face: [Int]) -> simd_float3 {
        var sum = simd_float3.zero
        for (offset, corner) in face.enumerated() {
            let current = corners[corner]
            let next = corners[face[(offset + 1) % face.count]]
            sum += cross(current, next)
        }
        return normalize(sum)
    }

    /// Every face with its own corners, its normal, and texture coordinates laid out in its plane.
    func flatVertices(vertices: inout [SatinVertex], indices: inout [UInt32]) {
        vertices.removeAll(keepingCapacity: true)
        indices.removeAll(keepingCapacity: true)
        for face in faces {
            let normal = self.normal(of: face)
            let centre = face.reduce(simd_float3.zero) { $0 + corners[$1] } / Float(face.count)
            let across = normalize(corners[face[0]] - centre)
            let along = cross(normal, across)
            let planar = face.map { corner -> simd_float2 in
                let offset = corners[corner] - centre
                return [dot(offset, across), dot(offset, along)]
            }
            let lower = planar.reduce(planar[0]) { simd_min($0, $1) }
            let upper = planar.reduce(planar[0]) { simd_max($0, $1) }
            let extent = max(upper.x - lower.x, upper.y - lower.y, .ulpOfOne)
            let first = UInt32(vertices.count)
            for (offset, corner) in face.enumerated() {
                // v counts down `along`, so seen from outside the texture reads the right way round.
                let uv = simd_float2(planar[offset].x - lower.x, upper.y - planar[offset].y) / extent
                vertices.append(SatinVertex(position: corners[corner], normal: normal, uv: uv))
            }
            for offset in 1 ..< UInt32(face.count - 1) {
                indices.append(contentsOf: [first, first + offset, first + offset + 1])
            }
        }
    }

    /// One vertex per corner, with its faces' averaged normal and spherical texture coordinates.
    func sharedVertices(vertices: inout [SatinVertex], indices: inout [UInt32]) {
        vertices.removeAll(keepingCapacity: true)
        indices.removeAll(keepingCapacity: true)
        var normals = [simd_float3](repeating: .zero, count: corners.count)
        for face in faces {
            let normal = self.normal(of: face)
            for corner in face {
                normals[corner] += normal
            }
            for offset in 1 ..< face.count - 1 {
                indices.append(contentsOf: [UInt32(face[0]), UInt32(face[offset]), UInt32(face[offset + 1])])
            }
        }
        for (corner, position) in corners.enumerated() {
            let direction = normalize(position)
            // As IcoSphereGeometry's: u runs to the right seen from outside, and v down from the top.
            // A corner is one vertex, so the faces across the seam where u wraps stretch the texture
            // back across it; flat faces have no seam.
            let uv = simd_float2((atan2(direction.x, direction.z) + .pi) / (2 * .pi), acos(simd_clamp(direction.y, -1, 1)) / .pi)
            vertices.append(SatinVertex(position: position, normal: normalize(normals[corner]), uv: uv))
        }
    }
}
