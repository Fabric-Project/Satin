import Metal
import Satin
import simd
import XCTest

/// Satin's generated geometry: texture coordinates laid out as the plane's, seen from the side the
/// normals face (u to the right, v down), normals that face the way the triangles are wound, no
/// duplicate vertices, seams split so no triangle stretches back across a texture, and flat faces
/// that give every triangle its own corners and regenerate when changed.
final class GeneratedGeometryTests: XCTestCase {
    private var context: Context!

    override func setUpWithError() throws {
        let device = try XCTUnwrap(MTLCreateSystemDefaultDevice())
        context = Context(device: device, sampleCount: 1, colorPixelFormat: .bgra8Unorm)
    }

    private func vertices(_ geometry: SatinGeometry) -> [SatinVertex] {
        geometry.prepareVertexData()
        let data = geometry.geometryData
        return Array(UnsafeBufferPointer(start: data.vertexData, count: Int(data.vertexCount)))
    }

    private func triangles(_ geometry: SatinGeometry) -> [TriangleIndices] {
        geometry.prepareVertexData()
        let data = geometry.geometryData
        return Array(UnsafeBufferPointer(start: data.indexData, count: Int(data.indexCount)))
    }

    private func corners(_ triangle: TriangleIndices, _ vertices: [SatinVertex]) -> [SatinVertex] {
        [vertices[Int(triangle.i0)], vertices[Int(triangle.i1)], vertices[Int(triangle.i2)]]
    }

    /// Every triangle with area faces the way its corners' normals do, and its texture runs as the
    /// plane's: across u then v turns against the normal.
    private func assertLaidOutAsThePlane(_ vertices: [SatinVertex], _ triangles: [TriangleIndices], _ label: String) {
        var checked = 0
        for triangle in triangles {
            let corner = corners(triangle, vertices)
            let alongFirst = corner[1].position - corner[0].position
            let alongSecond = corner[2].position - corner[0].position
            let faceNormal = cross(alongFirst, alongSecond)
            guard length(faceNormal) > 1e-8 else { continue }
            XCTAssertGreaterThan(dot(faceNormal, corner[0].normal + corner[1].normal + corner[2].normal), 0, "\(label): normals face the winding")

            let uvFirst = corner[1].uv - corner[0].uv
            let uvSecond = corner[2].uv - corner[0].uv
            let determinant = uvFirst.x * uvSecond.y - uvSecond.x * uvFirst.y
            guard abs(determinant) > 1e-10 else { continue }
            let alongU = (alongFirst * uvSecond.y - alongSecond * uvFirst.y) / determinant
            let alongV = (alongSecond * uvFirst.x - alongFirst * uvSecond.x) / determinant
            XCTAssertLessThan(dot(cross(alongU, alongV), faceNormal), 0, "\(label): texture laid out as the plane's")
            checked += 1
        }
        XCTAssertGreaterThan(checked, 0, "\(label): has triangles")
    }

    /// No triangle spans more than half the texture, as one across an unsplit seam does.
    private func assertNoSeamStretch(_ vertices: [SatinVertex], _ triangles: [TriangleIndices], _ label: String) {
        for triangle in triangles {
            let uvs = corners(triangle, vertices).map(\.uv)
            let span = uvs.reduce(uvs[0]) { simd_max($0, $1) } - uvs.reduce(uvs[0]) { simd_min($0, $1) }
            XCTAssertLessThanOrEqual(max(span.x, span.y), 0.5, "\(label): no triangle across the seam")
        }
    }

    /// No two vertices are in one place with the same normal and texture coordinates.
    private func assertNoDuplicates(_ vertices: [SatinVertex], _ label: String) {
        for first in vertices.indices {
            for second in vertices.indices where second > first {
                let a = vertices[first]
                let b = vertices[second]
                let same = distance(a.position, b.position) < 1e-5 && distance(a.normal, b.normal) < 1e-4 && distance(a.uv, b.uv) < 1e-5
                XCTAssertFalse(same, "\(label): vertices \(first) and \(second) are one vertex")
            }
        }
    }

    private func generatedGeometries() -> [(String, SatinGeometry)] {
        [
            ("Plane xy", PlaneGeometry(context: context, size: 2, resolution: 3, orientation: .xy)),
            ("Plane yx", PlaneGeometry(context: context, size: 2, resolution: 3, orientation: .yx)),
            ("Plane xz", PlaneGeometry(context: context, size: 2, resolution: 3, orientation: .xz)),
            ("Plane zx", PlaneGeometry(context: context, size: 2, resolution: 3, orientation: .zx)),
            ("Plane yz", PlaneGeometry(context: context, size: 2, resolution: 3, orientation: .yz)),
            ("Plane zy", PlaneGeometry(context: context, size: 2, resolution: 3, orientation: .zy)),
            ("Quad", QuadGeometry(context: context)),
            ("Triangle", TriangleGeometry(context: context)),
            ("Box", BoxGeometry(context: context, size: 2, resolution: 2)),
            ("Sphere", SphereGeometry(context: context, radius: 1, angularResolution: 24, verticalResolution: 12)),
            ("IcoSphere", IcoSphereGeometry(context: context, radius: 1, resolution: 2)),
            ("OctaSphere", OctaSphereGeometry(context: context, radius: 1, resolution: 2)),
            ("Cylinder", CylinderGeometry(context: context, radius: 1, height: 2, angularResolution: 24, radialResolution: 2, verticalResolution: 2)),
            ("Cone", ConeGeometry(context: context, radius: 1, height: 2, angularResolution: 24, radialResolution: 2, verticalResolution: 2)),
            ("Capsule", CapsuleGeometry(context: context, radius: 0.5, height: 1, angularResolution: 24, radialResolution: 6, verticalResolution: 2, axis: .y)),
            ("Capsule x", CapsuleGeometry(context: context, radius: 0.5, height: 1, angularResolution: 24, radialResolution: 6, verticalResolution: 2, axis: .x)),
            ("Torus", TorusGeometry(context: context, minorRadius: 0.25, majorRadius: 1, minorResolution: 16, majorResolution: 24)),
            ("Tube", TubeGeometry(context: context, radius: 1, height: 2, startAngle: 0, endAngle: .pi * 2, angularResolution: 24, verticalResolution: 2)),
            ("Circle", CircleGeometry(context: context, radius: 1)),
            ("Arc", ArcGeometry(context: context, radius: (inner: 0.5, outer: 1), angle: (start: 0, end: .pi), res: (angular: 24, radial: 2))),
            ("Squircle", SquircleGeometry(context: context, size: 2, radius: 4, angularResolution: 24, radialResolution: 2)),
            ("Rounded Rect", RoundedRectGeometry(context: context, width: 2, height: 1, radius: 0.25, angularResolution: 8, radialResolution: 3)),
            ("Extruded Rounded Rect", ExtrudedRoundedRectGeometry(context: context, width: 2, height: 1, depth: 0.5, radius: 0.25, angularResolution: 8, radialResolution: 3, depthResolution: 3)),
            ("Rounded Box", RoundedBoxGeometry(context: context, size: 2, radius: 0.25, resolution: 2)),
            ("Cyclorama", CycloramaGeometry(context: context, width: 4, length: 3, depth: 2, radius: 0.5, widthResolution: 4, lengthResolution: 3, depthResolution: 2, angularResolution: 6)),
        ]
    }

    func testEveryGeneratorLaysOutItsTextureAsThePlaneAndHasNoDuplicates() {
        for (label, geometry) in generatedGeometries() {
            let vertices = vertices(geometry)
            let triangles = triangles(geometry)
            assertLaidOutAsThePlane(vertices, triangles, label)
            assertNoDuplicates(vertices, label)
            for vertex in vertices {
                XCTAssertEqual(length(vertex.normal), 1, accuracy: 1e-3, "\(label): unit normals")
            }
        }
    }

    func testRoundShapesSplitTheirSeams() {
        let round: [(String, SatinGeometry)] = [
            ("Sphere", SphereGeometry(context: context, radius: 1, angularResolution: 24, verticalResolution: 12)),
            ("IcoSphere", IcoSphereGeometry(context: context, radius: 1, resolution: 3)),
            ("OctaSphere", OctaSphereGeometry(context: context, radius: 1, resolution: 3)),
            ("Torus", TorusGeometry(context: context, minorRadius: 0.25, majorRadius: 1, minorResolution: 16, majorResolution: 24)),
            ("Capsule", CapsuleGeometry(context: context, radius: 0.5, height: 1, angularResolution: 24, radialResolution: 6, verticalResolution: 2, axis: .y)),
        ]
        for (label, geometry) in round {
            assertNoSeamStretch(vertices(geometry), triangles(geometry), label)
        }
    }

    func testSphereTopIsTheTextureTopAndItsPolesHaveNoSlivers() {
        let sphere = SphereGeometry(context: context, radius: 1, angularResolution: 8, verticalResolution: 6)
        let vertices = vertices(sphere)
        XCTAssertEqual(vertices.count, 9 * 5 + 2 * 8, "Five rings of nine and a vertex per pole triangle at each pole")
        XCTAssertEqual(triangles(sphere).count, 8 * 6 * 2 - 2 * 8, "The triangle with no area at each pole quad is dropped")
        for vertex in vertices where vertex.position.y > 0.999 {
            XCTAssertEqual(vertex.uv.y, 0, accuracy: 1e-6, "North pole at the texture's top")
        }
    }

    func testIcoSphereHasOneVertexPerMidpoint() {
        let icoSphere = IcoSphereGeometry(context: context, radius: 1, resolution: 2)
        let triangleCount = triangles(icoSphere).count
        XCTAssertEqual(triangleCount, 320)
        XCTAssertLessThan(vertices(icoSphere).count, 320 * 3 / 2, "Subdivision's midpoints, made once per triangle, are shared")
    }

    func testRoundedBoxHasTextureCoordinates() {
        let roundedBox = RoundedBoxGeometry(context: context, size: 2, radius: 0.25, resolution: 2)
        XCTAssertTrue(vertices(roundedBox).contains { $0.uv != .zero })
    }

    func testFlatFacesGiveEveryTriangleItsOwnCornersAndNormal() {
        let sphere = SphereGeometry(context: context, radius: 1, angularResolution: 8, verticalResolution: 6)
        let smoothTriangles = triangles(sphere).count
        sphere.flatFaces = true
        let flat = vertices(sphere)
        let flatTriangles = triangles(sphere)
        XCTAssertEqual(flatTriangles.count, smoothTriangles)
        XCTAssertEqual(flat.count, flatTriangles.count * 3)
        for triangle in flatTriangles {
            let corner = corners(triangle, flat)
            XCTAssertEqual(corner[0].normal, corner[1].normal)
            XCTAssertEqual(corner[1].normal, corner[2].normal)
            XCTAssertGreaterThan(dot(corner[0].normal, corner[0].position + corner[1].position + corner[2].position), 0, "Faces out")
        }
        assertLaidOutAsThePlane(flat, flatTriangles, "Flat sphere")
    }

    func testFlatFacesForEveryGenerator() {
        for (label, geometry) in generatedGeometries() {
            geometry.flatFaces = true
            let flat = vertices(geometry)
            let flatTriangles = triangles(geometry)
            XCTAssertEqual(flat.count, flatTriangles.count * 3, label)
            assertLaidOutAsThePlane(flat, flatTriangles, "Flat \(label)")
        }
    }

    func testChangingFlatFacesRegeneratesAndRaisesTheRevision() {
        let sphere = SphereGeometry(context: context, radius: 1, angularResolution: 8, verticalResolution: 6)
        sphere.prepareVertexData()
        let smoothRevision = sphere.contentRevision

        sphere.flatFaces = true
        sphere.prepareVertexData()
        XCTAssertGreaterThan(sphere.contentRevision, smoothRevision)
        XCTAssertEqual(sphere.vertexCount, sphere.indexCount)

        let flatRevision = sphere.contentRevision
        sphere.flatFaces = true
        sphere.prepareVertexData()
        XCTAssertEqual(sphere.contentRevision, flatRevision, "Setting the same value doesn't regenerate")
    }

    func testParametricSurfaceNormalsAndTextureAndFlatFaces() {
        let surface = ParametricGeometry(
            context: context,
            rangeU: 0 ... (.pi * 2),
            rangeV: 0 ... .pi,
            resolution: simd_int2(8, 6)
        ) { u, v in
            [sin(v) * cos(u), cos(v), sin(v) * sin(u)]
        }
        surface.prepareVertexData()
        for vertex in surface.vertexData {
            XCTAssertEqual(length(vertex.normal), 1, accuracy: 1e-3, "Unit normals")
        }
        let triangles = stride(from: 0, to: surface.indexData.count, by: 3).map {
            TriangleIndices(i0: surface.indexData[$0], i1: surface.indexData[$0 + 1], i2: surface.indexData[$0 + 2])
        }
        assertLaidOutAsThePlane(surface.vertexData, triangles, "Parametric sphere")
        XCTAssertEqual(triangles.count, 8 * 6 * 2 - 2 * 8, "The triangles with no area at the poles are dropped")

        let revision = surface.contentRevision
        surface.flatFaces = true
        surface.prepareVertexData()
        XCTAssertGreaterThan(surface.contentRevision, revision)
        XCTAssertEqual(surface.vertexData.count, surface.indexData.count)
    }

    func testWeldMergesOnlyVerticesThatDrawTheSame() {
        // Two triangles of a quad, each with its own corners; the shared edge's ends match in
        // position, normal and texture coordinates, and one corner differs only in its coordinates.
        var source = [
            SatinVertex(position: [0, 0, 0], normal: [0, 0, 1], uv: [0, 1]),
            SatinVertex(position: [1, 0, 0], normal: [0, 0, 1], uv: [1, 1]),
            SatinVertex(position: [1, 1, 0], normal: [0, 0, 1], uv: [1, 0]),
            SatinVertex(position: [0, 0, 0], normal: [0, 0, 1], uv: [0, 1]),
            SatinVertex(position: [1, 1, 0], normal: [0, 0, 1], uv: [1, 0]),
            SatinVertex(position: [0, 1, 0], normal: [0, 0, 1], uv: [0, 0]),
            SatinVertex(position: [0, 1, 0], normal: [0, 0, 1], uv: [0.5, 0]),
        ]
        var indices = [TriangleIndices(i0: 0, i1: 1, i2: 2), TriangleIndices(i0: 3, i1: 4, i2: 5), TriangleIndices(i0: 2, i1: 4, i2: 6)]
        var welded = source.withUnsafeMutableBufferPointer { vertexBuffer in
            indices.withUnsafeMutableBufferPointer { indexBuffer in
                var data = GeometryData(vertexCount: 7, vertexData: vertexBuffer.baseAddress, indexCount: 3, indexData: indexBuffer.baseAddress)
                var welded = createGeometryData()
                weldGeometryData(&welded, &data)
                return welded
            }
        }
        defer { freeGeometryData(&welded) }
        XCTAssertEqual(welded.vertexCount, 4, "The quad's four corners; the corner with other coordinates is only on the triangle with no area, which is dropped")
        XCTAssertEqual(welded.indexCount, 2)
    }
}
