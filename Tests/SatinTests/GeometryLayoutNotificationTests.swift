import Combine
import Metal
import Satin
import simd
import XCTest

/// A geometry announces an attribute change only once its vertex layout reflects it. Meshes read
/// `vertexDescriptor` synchronously when told, and it caches what they read: announcing early
/// cached the previous layout, so a mesh drew new buffers with old strides and slots.
final class GeometryLayoutNotificationTests: XCTestCase {
    private var context: Context!
    private var geometry: Geometry!
    /// What a mesh-like observer read on each announcement.
    private var observedDescriptors: [MTLVertexDescriptor] = []
    private var subscription: AnyCancellable?

    override func setUpWithError() throws {
        let device = try XCTUnwrap(MTLCreateSystemDefaultDevice())
        context = Context(device: device, sampleCount: 1, colorPixelFormat: .bgra8Unorm)
        geometry = Geometry(context: context, primitiveType: .point)
        // As Mesh does: read the layout the moment the geometry says it changed.
        subscription = geometry.onUpdate.sink { [unowned self] geometry in
            observedDescriptors.append(geometry.vertexDescriptor)
        }
    }

    override func tearDown() {
        subscription = nil
        geometry = nil
        context = nil
    }

    private func attribute(count: Int, scalar: AttributeScalar = .float32, components: Int, stride: Int) throws -> PublishedAttribute {
        let buffer = try XCTUnwrap(context.device.makeBuffer(length: count * stride, options: .storageModeShared))
        return PublishedAttribute(adopting: buffer,
                                  layout: AttributeLayout(scalar: scalar, components: components, byteOffset: 0, byteStride: stride),
                                  count: count)
    }

    private func points(positionStride: Int, order: Bool, count: Int = 128) throws -> Points {
        var attributes: [(AttributeName, PublishedAttribute)] = [
            (.position, try attribute(count: count, components: 3, stride: positionStride)),
            (.color, try attribute(count: count, components: 4, stride: 16)),
            (.custom("Scale"), try attribute(count: count, components: 3, stride: 12)),
            (.custom("Rotation"), try attribute(count: count, components: 4, stride: 16)),
        ]
        if order {
            attributes.append((.custom("Order"), try attribute(count: count, scalar: .uint32, components: 1, stride: 4)))
        }
        return try Points(attributes: attributes, topology: .implicit, bounds: .unknown)
    }

    private func positionStride(_ descriptor: MTLVertexDescriptor) -> Int {
        descriptor.layouts[VertexAttributeIndex.Position.bufferIndex.rawValue].stride
    }

    private func orderFormat(_ descriptor: MTLVertexDescriptor) -> MTLVertexFormat {
        descriptor.attributes[VertexAttributeIndex.Custom2.rawValue].format
    }

    /// Packed positions, then padded ones (Stream Noise's float3), then packed again: what the
    /// observer reads, and what the geometry draws with afterwards, follows each change.
    func testStrideChangesReachObserversAndTheCache() throws {
        geometry.setPoints(try points(positionStride: 12, order: true))
        XCTAssertEqual(positionStride(try XCTUnwrap(observedDescriptors.last)), 12)

        geometry.setPoints(try points(positionStride: 16, order: true))
        XCTAssertEqual(positionStride(try XCTUnwrap(observedDescriptors.last)), 16)
        XCTAssertEqual(positionStride(geometry.vertexDescriptor), 16)

        geometry.setPoints(try points(positionStride: 12, order: true))
        XCTAssertEqual(positionStride(try XCTUnwrap(observedDescriptors.last)), 12)
        XCTAssertEqual(positionStride(geometry.vertexDescriptor), 12)
    }

    /// Dropping an attribute (a sort bypassed) removes it from the layout observers read.
    func testRemovedAttributeLeavesTheLayout() throws {
        geometry.setPoints(try points(positionStride: 12, order: true))
        XCTAssertEqual(orderFormat(try XCTUnwrap(observedDescriptors.last)), .uint)

        geometry.setPoints(try points(positionStride: 12, order: false))
        XCTAssertEqual(orderFormat(try XCTUnwrap(observedDescriptors.last)), .invalid)
        XCTAssertEqual(orderFormat(geometry.vertexDescriptor), .invalid)

        geometry.setPoints(try points(positionStride: 12, order: true))
        XCTAssertEqual(orderFormat(geometry.vertexDescriptor), .uint)
    }

    func testRemovingOneOrEveryAttributeUpdatesTheLayout() throws {
        geometry.setPoints(try points(positionStride: 12, order: true))

        geometry.removeAttribute(named: .custom("Order"))
        XCTAssertEqual(orderFormat(try XCTUnwrap(observedDescriptors.last)), .invalid)

        geometry.removeAttributes()
        let cleared = try XCTUnwrap(observedDescriptors.last)
        XCTAssertEqual(cleared.attributes[VertexAttributeIndex.Position.rawValue].format, .invalid)
        XCTAssertEqual(geometry.vertexDescriptor.attributes[VertexAttributeIndex.Position.rawValue].format, .invalid)
    }

    /// A whole set of points is one attribute change: no announcement during `setPoints` shows some
    /// slots from the old points and some from the new. (Bounds announce separately, after it.)
    func testSetPointsNeverAnnouncesAPartialLayout() throws {
        geometry.setPoints(try points(positionStride: 12, order: false))
        observedDescriptors.removeAll()

        geometry.setPoints(try points(positionStride: 16, order: true))
        XCTAssertFalse(observedDescriptors.isEmpty)
        for descriptor in observedDescriptors {
            XCTAssertEqual(positionStride(descriptor), 16)
            XCTAssertEqual(orderFormat(descriptor), .uint)
        }
    }

    /// New points with the same layout keep the very same descriptor, so pipelines aren't looked
    /// up again for points republished every frame.
    func testSameLayoutKeepsTheDescriptor() throws {
        geometry.setPoints(try points(positionStride: 12, order: true))
        let descriptor = geometry.vertexDescriptor

        geometry.setPoints(try points(positionStride: 12, order: true))
        XCTAssertTrue(geometry.vertexDescriptor === descriptor)
        XCTAssertTrue(try XCTUnwrap(observedDescriptors.last) === descriptor)
    }
}
