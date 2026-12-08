import Combine
import Metal
import Satin
import XCTest

final class GeometryBindingCacheTests: XCTestCase {
    func testRemovingCustomAttributeRebindsWithoutReplacingBuffers() throws {
        let device = try XCTUnwrap(MTLCreateSystemDefaultDevice())
        let context = Context(device: device, sampleCount: 1, colorPixelFormat: .bgra8Unorm)
        let geometry = Geometry(context: context, primitiveType: .point)
        let first = FloatBufferAttribute(defaultValue: 0, data: [1, 2])
        let second = FloatBufferAttribute(defaultValue: 0, data: [3, 4])
        try geometry.addAttribute(first, named: .custom("First"))
        try geometry.addAttribute(second, named: .custom("Second"))
        geometry.update()
        let retainedBuffer = try XCTUnwrap(geometry.vertexBuffers[VertexAttributeIndex.Custom1.bufferIndex])
        var updates = 0
        let subscription = geometry.onUpdate.sink { _ in updates += 1 }

        geometry.removeAttribute(named: .custom("First"))
        XCTAssertEqual(updates, 1)
        XCTAssertFalse(second.needsUpdate)
        geometry.update()
        XCTAssertTrue(geometry.vertexBuffers[VertexAttributeIndex.Custom0.bufferIndex] === retainedBuffer)
        XCTAssertNil(geometry.vertexBuffers[VertexAttributeIndex.Custom1.bufferIndex])
        XCTAssertEqual(updates, 1, "Rebinding must not publish another data change")
        geometry.update()
        XCTAssertTrue(geometry.vertexBuffers[VertexAttributeIndex.Custom0.bufferIndex] === retainedBuffer)

        geometry.removeAttributes()
        geometry.update()
        XCTAssertTrue(geometry.vertexBuffers.isEmpty)
        withExtendedLifetime(subscription) {}
    }
}
