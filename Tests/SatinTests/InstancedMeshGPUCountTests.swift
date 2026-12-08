import Metal
import Satin
import simd
import XCTest

/// Matrices the CPU gives an `InstancedMesh` draw every instance, on geometry whose count a GPU
/// pass wrote as well: that count's draw arguments are written for one instance, so the mesh
/// draws with arguments of its own.
final class InstancedMeshGPUCountTests: XCTestCase {
    private let leftOfFrame = CGRect(x: 0.12, y: 0.05, width: 0.26, height: 0.9)
    private let rightOfFrame = CGRect(x: 0.62, y: 0.05, width: 0.3, height: 0.9)

    func testCPUMatricesDrawEveryInstanceOnGPUCountedGeometry() throws {
        let image = try VisualTestHarness.render(size: [160, 160]) { renderer, camera in
            let context = renderer.context
            // One triangle, its count written as a GPU pass writes one: three vertices, one instance.
            let position = try PublishedAttribute.publishing(ContiguousArray<simd_float3>([[-0.3, -0.5, 0], [0.3, -0.5, 0], [0, 0.5, 0]]),
                                                             scalar: .float32, components: 3, allocator: context.gpuAllocator)
            let arguments = try XCTUnwrap(context.device.makeBuffer(length: PointsDrawArguments.recordLength, options: .storageModeShared))
            arguments.contents().storeBytes(of: MTLDrawPrimitivesIndirectArguments(vertexCount: 3, instanceCount: 1, vertexStart: 0, baseInstance: 0),
                                            as: MTLDrawPrimitivesIndirectArguments.self)
            let points = try Points(attributes: [(.position, position)], bounds: nil,
                                    drawArguments: try PointsDrawArguments(buffer: arguments, offset: 0))
            let geometry = Geometry(context: context, points: points, primitiveType: .triangle)

            // One instance to the left, one to the right.
            let mesh = InstancedMesh(context: context, geometry: geometry, material: BasicColorMaterial(context: context), count: 2)
            mesh.setInstanceMatrices([translation(x: -1), translation(x: 1)])
            mesh.cullMode = .none
            return (scene: Object(context: context, label: "Scene", [mesh]), camera: camera)
        }
        VisualTestHarness.assertContainsVisibleContent(image, in: ImageRegion(name: "first instance, left", normalizedRect: leftOfFrame),
                                                       minimumChangedPixelRatio: 0.03)
        VisualTestHarness.assertContainsVisibleContent(image, in: ImageRegion(name: "second instance, right", normalizedRect: rightOfFrame),
                                                       minimumChangedPixelRatio: 0.03)
    }

    private func translation(x: Float) -> simd_float4x4 {
        var matrix = matrix_identity_float4x4
        matrix.columns.3 = simd_float4(x, 0, 0, 1)
        return matrix
    }
}
