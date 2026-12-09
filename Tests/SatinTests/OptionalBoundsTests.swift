@testable import Satin
import Metal
import simd
import XCTest

/// Bounds are `Bounds?`: nil is unknown, and an empty box is known to hold nothing. A box is only
/// ever one proven to hold what is drawn, and an unknown box never hides the known ones around it.
final class OptionalBoundsTests: XCTestCase {
    private var context: Context!

    override func setUpWithError() throws {
        let device = try XCTUnwrap(MTLCreateSystemDefaultDevice())
        context = Context(device: device, sampleCount: 1, colorPixelFormat: .bgra8Unorm, depthPixelFormat: .depth32Float)
    }

    /// Three points whose positions only the GPU knows.
    private func unknownPosition() throws -> PublishedAttribute {
        let buffer = try XCTUnwrap(context.device.makeBuffer(length: 3 * 16, options: .storageModePrivate))
        return PublishedAttribute(adopting: buffer,
                                  layout: AttributeLayout(scalar: .float32, components: 3, byteOffset: 0, byteStride: 16),
                                  count: 3)
    }

    private func unknownMesh() throws -> Mesh {
        let geometry = Geometry(context: context, points: Points(position: try unknownPosition(), bounds: nil), primitiveType: .point)
        return Mesh(context: context, geometry: geometry, material: nil)
    }

    private func knownMesh(at x: Float) -> Mesh {
        let mesh = Mesh(context: context, geometry: QuadGeometry(context: context, size: 1), material: nil)
        mesh.position = [x, 0, 0]
        return mesh
    }

    func testAnUnknownChildLeavesItsParentTheBoxesItKnows() throws {
        let unknown = try unknownMesh()
        let parent = Object(context: context, label: "Parent", [knownMesh(at: 2), unknown])

        XCTAssertNil(unknown.worldBounds)
        XCTAssertEqual(try XCTUnwrap(parent.worldBounds).min.x, 1.5, accuracy: 0.001)
        XCTAssertEqual(try XCTUnwrap(parent.worldBounds).max.x, 2.5, accuracy: 0.001)
    }

    func testAMeshOfUnknownGeometryIsNeverCulledByItsChildrensBox() throws {
        let mesh = try unknownMesh()
        mesh.add(knownMesh(at: 2))

        XCTAssertNil(mesh.cullingBounds, "Its own box is unknown, so it is drawn")
        XCTAssertEqual(try XCTUnwrap(mesh.worldBounds).max.x, 2.5, accuracy: 0.001, "Its subtree still gives the box it knows")
    }

    func testNoPositionsMakeAKnownEmptyBox() {
        let empty = Bounds(containing: [simd_float3]())
        XCTAssertEqual(empty.min, simd_float3(repeating: .infinity))
        XCTAssertEqual(empty.max, simd_float3(repeating: -.infinity))
    }

    func testASnapshotOfUnknownBoundsIsNotReusedOnceTheyAreKnown() throws {
        let position = try unknownPosition()
        let geometry = Geometry(context: context, points: Points(position: position, bounds: nil), primitiveType: .point)
        let first = try geometry.snapshot(allocator: context.gpuAllocator)
        XCTAssertNil(first.points.bounds)

        geometry.setPoints(Points(position: position, bounds: Bounds(min: .zero, max: .one)))
        let second = try geometry.snapshot(reusing: first, allocator: context.gpuAllocator)
        XCTAssertNotEqual(second.points.version, first.points.version)
        XCTAssertEqual(try XCTUnwrap(second.points.bounds).max, simd_float3.one)

        let third = try geometry.snapshot(reusing: second, allocator: context.gpuAllocator)
        XCTAssertEqual(third.points.version, second.points.version, "Nothing changed, so the snapshot is reused")
    }
}
