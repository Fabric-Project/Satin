import Metal
import Satin
import simd
import XCTest

/// `PolyhedronGeometry`: every shape closed, wound outward, with its faces' count of triangles, and
/// with shared corners, one vertex per corner.
final class PolyhedronGeometryTests: XCTestCase {
    private var context: Context!

    override func setUpWithError() throws {
        let device = try XCTUnwrap(MTLCreateSystemDefaultDevice())
        context = Context(device: device, sampleCount: 1, colorPixelFormat: .bgra8Unorm)
    }

    /// Shape, triangles, corners.
    private let expectations: [(PolyhedronShape, Int, Int)] = [
        (.tetrahedron, 4, 4),
        (.cube, 12, 8),
        (.octahedron, 8, 6),
        (.dodecahedron, 36, 20),
        (.icosahedron, 20, 12),
        (.prism(sides: 5), 16, 10),
        (.antiprism(sides: 5), 16, 10),
        (.pyramid(sides: 6), 10, 7),
        (.bipyramid(sides: 7), 14, 9),
    ]

    private func triangles(_ geometry: PolyhedronGeometry) -> [[Int]] {
        stride(from: 0, to: geometry.indexData.count, by: 3).map { start in
            (0 ..< 3).map { Int(geometry.indexData[start + $0]) }
        }
    }

    func testEveryShapeHasItsTrianglesAndCorners() {
        for (shape, triangleCount, cornerCount) in expectations {
            let flat = PolyhedronGeometry(context: context, shape: shape)
            XCTAssertEqual(flat.indexData.count, triangleCount * 3, "\(shape)")
            let shared = PolyhedronGeometry(context: context, shape: shape, flatFaces: false)
            XCTAssertEqual(shared.indexData.count, triangleCount * 3, "\(shape)")
            XCTAssertEqual(shared.vertexData.count, cornerCount, "\(shape): one vertex per corner")
        }
    }

    func testPlatonicCornersLieOnTheRadius() {
        for shape in [PolyhedronShape.tetrahedron, .cube, .octahedron, .dodecahedron, .icosahedron] {
            let geometry = PolyhedronGeometry(context: context, shape: shape, radius: 2.5, flatFaces: false)
            for vertex in geometry.vertexData {
                XCTAssertEqual(length(vertex.position), 2.5, accuracy: 1e-4, "\(shape)")
            }
        }
    }

    func testFacesAreWoundOutwardWithTheirNormals() {
        for (shape, _, _) in expectations {
            let geometry = PolyhedronGeometry(context: context, shape: shape)
            for triangle in triangles(geometry) {
                let a = geometry.vertexData[triangle[0]], b = geometry.vertexData[triangle[1]], c = geometry.vertexData[triangle[2]]
                let wound = normalize(cross(b.position - a.position, c.position - a.position))
                let centre = (a.position + b.position + c.position) / 3
                XCTAssertGreaterThan(dot(wound, centre), 0, "\(shape): counter-clockwise seen from outside")
                XCTAssertEqual(dot(wound, a.normal), 1, accuracy: 1e-3, "\(shape): the face's normal")
                XCTAssertTrue((0 ... 1).contains(a.uv.x) && (0 ... 1).contains(a.uv.y), "\(shape)")
            }
        }
    }

    func testEveryShapeIsClosed() {
        for (shape, _, _) in expectations {
            let geometry = PolyhedronGeometry(context: context, shape: shape, flatFaces: false)
            var edges: [SIMD2<Int>: Int] = [:]
            for triangle in triangles(geometry) {
                for offset in 0 ..< 3 {
                    let from = triangle[offset], to = triangle[(offset + 1) % 3]
                    edges[SIMD2(min(from, to), max(from, to)), default: 0] += 1
                }
            }
            XCTAssertTrue(edges.values.allSatisfy { $0 == 2 }, "\(shape): every edge between two triangles")
        }
    }

    func testChangingTheShapeRebuilds() {
        let geometry = PolyhedronGeometry(context: context, shape: .prism(sides: 3))
        XCTAssertEqual(geometry.indexCount, 8 * 3)
        geometry.shape = .prism(sides: 8)
        geometry.prepareVertexData()
        XCTAssertEqual(geometry.indexCount, 28 * 3)
        geometry.shape = .prism(sides: 1)
        geometry.prepareVertexData()
        XCTAssertEqual(geometry.indexCount, 8 * 3, "sides below 3 clamp to 3")
    }
}
