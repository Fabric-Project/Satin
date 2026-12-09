@testable import Satin
import Metal
import simd
import XCTest

/// `Geometry.contentRevision` goes up on every change a draw or a reader would see, and only then,
/// so a holder of the same geometry can tell whether it changed.
final class GeometryContentRevisionTests: XCTestCase {
    private var context: Context!

    override func setUpWithError() throws {
        let device = try XCTUnwrap(MTLCreateSystemDefaultDevice())
        context = Context(device: device, sampleCount: 1, colorPixelFormat: .bgra8Unorm, depthPixelFormat: .depth32Float)
    }

    private func makeGeometry() throws -> (Geometry, Float3BufferAttribute) {
        let positions = Float3BufferAttribute(defaultValue: .zero, data: [[0, 0, 0], [1, 0, 0], [0, 1, 0]])
        let geometry = Geometry(context: context)
        try geometry.addAttribute(positions, named: .position)
        return (geometry, positions)
    }

    /// Asserts `change` raises `geometry`'s revision.
    private func assertRaises(_ geometry: Geometry, _ label: String, _ change: () throws -> Void) rethrows {
        let before = geometry.contentRevision
        try change()
        XCTAssertGreaterThan(geometry.contentRevision, before, label)
    }

    func testReadingAndDrawingWithoutChangesKeepsTheRevision() throws {
        let (geometry, _) = try makeGeometry()
        geometry.update()
        let revision = geometry.contentRevision
        XCTAssertEqual(geometry.contentRevision, revision, "Reading changes nothing")
        geometry.update()
        _ = geometry.bounds
        XCTAssertEqual(geometry.contentRevision, revision, "Updating an unchanged geometry changes nothing")
    }

    func testEverySetterRaisesTheRevision() throws {
        let (geometry, positions) = try makeGeometry()
        geometry.update()

        try assertRaises(geometry, "adding an attribute") {
            try geometry.addAttribute(Float3BufferAttribute(defaultValue: .zero, data: [[0, 0, 1], [0, 0, 1], [0, 0, 1]]), named: .normal)
        }
        assertRaises(geometry, "removing an attribute") { geometry.removeAttribute(named: .normal) }
        assertRaises(geometry, "editing a buffer in place") { positions.data[1] = [5, 0, 0] }
        let indices = UnsafeMutableBufferPointer<UInt32>.allocate(capacity: 3)
        _ = indices.initialize(from: [0, 1, 2])
        defer { indices.deallocate() }
        assertRaises(geometry, "setting indices") {
            geometry.setElements(ElementBuffer(type: .uint32, data: UnsafeMutableRawPointer(indices.baseAddress), count: indices.count, source: nil))
        }
        assertRaises(geometry, "supplying bounds") { geometry.suppliedBounds = Bounds(min: .zero, max: .one) }
        assertRaises(geometry, "changing the primitive") { geometry.primitiveType = .point }
        assertRaises(geometry, "changing the winding") { geometry.windingOrder = .clockwise }
        let pieces = try GeometryPieces(parentIndices: [-1], centers: [.zero], sizes: [1], sizeMeasure: .area, vertexRanges: [0 ..< 3])
        assertRaises(geometry, "setting pieces") { geometry.setPieces(pieces) }

        let palette = JointPalette(jointCount: 1)
        assertRaises(geometry, "setting a palette") { geometry.jointPalette = palette }
        assertRaises(geometry, "posing it") { palette.update(matrices: [translation(1, 0, 0)]) }
        let posed = geometry.contentRevision
        XCTAssertEqual(geometry.contentRevision, posed, "A pose counts once")
        assertRaises(geometry, "removing the palette") { geometry.jointPalette = nil }
    }

    func testSettingPointsRaisesTheRevision() throws {
        let points = try Points(positions: [[0, 0, 0], [1, 1, 1]], allocator: context.gpuAllocator)
        let geometry = Geometry(context: context, points: points, primitiveType: .point)
        assertRaises(geometry, "the same points again") { geometry.setPoints(points) }
    }

    func testAPosedViewChangesWithItsSourceAndItsPose() throws {
        let (source, positions) = try makeGeometry()
        source.update()
        let palette = JointPalette(jointCount: 1)
        let view = PosedGeometry(source: source, jointPalette: palette)

        assertRaises(view, "its source's buffer edited") { positions.data[0] = [2, 0, 0] }
        assertRaises(view, "its pose") { palette.update(matrices: [translation(0, 1, 0)]) }
    }

    private func translation(_ x: Float, _ y: Float, _ z: Float) -> simd_float4x4 {
        var matrix = matrix_identity_float4x4
        matrix.columns.3 = simd_float4(x, y, z, 1)
        return matrix
    }
}
