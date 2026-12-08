@testable import Satin
import Metal
import simd
import XCTest

/// `Material.shadowAlpha`: alpha, point sprites included, shaping the shadow a material casts.
final class ShadowAlphaTests: XCTestCase {
    private var device: MTLDevice!
    private var context: Context!

    override func setUpWithError() throws {
        device = try XCTUnwrap(MTLCreateSystemDefaultDevice())
        context = Context(device: device, sampleCount: 1, colorPixelFormat: .bgra8Unorm, depthPixelFormat: .depth32Float)
    }

    /// One triangle, or three points, with normals, texture coordinates and colors.
    private func geometry(_ primitiveType: MTLPrimitiveType) -> Geometry {
        let geometry = Geometry(context: context, primitiveType: primitiveType)
        try! geometry.addAttribute(Float3BufferAttribute(defaultValue: .zero, data: [[-1, -1, 0], [3, -1, 0], [-1, 3, 0]]), named: .position)
        try! geometry.addAttribute(Float3BufferAttribute(defaultValue: .zero, data: Array(repeating: [0, 0, 1], count: 3)), named: .normal)
        try! geometry.addAttribute(Float2BufferAttribute(defaultValue: .zero, data: [[0, 0], [2, 0], [0, 2]]), named: .texcoord)
        try! geometry.addAttribute(Float4BufferAttribute(defaultValue: .one, data: Array(repeating: [1, 1, 1, 0.5], count: 3)), named: .color)
        return geometry
    }

    /// Every built-in material that takes point sprites, so takes shadow alpha.
    private func builtInMaterials() -> [Material] {
        [BasicColorMaterial(context: context), BasicTextureMaterial(context: context), BasicDiffuseMaterial(context: context),
         MatCapMaterial(context: context), UVColorMaterial(context: context), DepthMaterial(context: context),
         StandardMaterial(context: context), PhysicalMaterial(context: context)]
    }

    private func mesh(_ material: Material, primitiveType: MTLPrimitiveType, sprite: PointSprite, shadowAlpha: ShadowAlpha) -> Mesh {
        material.pointSprite = sprite
        material.shadowAlpha = shadowAlpha
        let mesh = Mesh(context: context, geometry: geometry(primitiveType), material: material)
        mesh.castShadow = true
        mesh.update()
        return mesh
    }

    private func record(_ mesh: Mesh, pass: RenderPass) throws -> [PacketCommand] {
        mesh.beginOccurrence(frame: .zero)
        let recorder = PacketRecorder(storage: PacketStoragePool().lease(), lease: FrameArena(device: device).lease(frame: .zero))
        let camera = OrthographicCamera(context: context)
        let packets = try recorder.record(mesh, renderContext: context, pass: pass, materialPass: .all,
                                          views: [RenderView(camera: camera, viewport: [0, 0, 32, 32])])
        return packets.flatMap { index in
            let packet = recorder.storage.packets[index]
            return Array(recorder.storage.commands[Int(packet.commandStart) ..< Int(packet.commandStart + packet.commandCount)])
        }
    }

    private func fragmentBufferSlots(_ commands: [PacketCommand]) -> Set<FragmentBufferIndex> {
        Set(commands.compactMap { if case let .fragmentBuffer(_, _, slot) = $0 { return slot }; return nil })
    }

    func testTheShadowFragmentIsNamedAfterTheFragment() {
        XCTAssertEqual(ShaderConfiguration(fragmentFunctionName: "basicColorFragment").shadowFragmentFunctionName, "basicColorShadowFragment")
        XCTAssertEqual(ShaderConfiguration(fragmentFunctionName: "customShade").shadowFragmentFunctionName, "customShadeShadowFragment")
    }

    func testEveryBuiltInMaterialCompilesItsShadowFragmentInEveryMode() throws {
        let cases: [(MTLPrimitiveType, PointSprite)] = [(.triangle, .square), (.point, .square), (.point, .disc), (.point, .texture)]
        for shadowAlpha in [ShadowAlpha.cutoff(0.5), .hashed] {
            for (primitiveType, sprite) in cases {
                for material in builtInMaterials() {
                    let label = "\(material.label) \(shadowAlpha) \(primitiveType == .point ? "points" : "triangles") \(sprite)"
                    let mesh = mesh(material, primitiveType: primitiveType, sprite: sprite, shadowAlpha: shadowAlpha)
                    let shader = try XCTUnwrap(material.shader, label)
                    XCTAssertNotNil(shader.getPipeline(renderContext: context, shadow: false, layout: mesh.drawLayout), "\(label) draws")
                    let shadow = try XCTUnwrap(shader.getPipeline(renderContext: context, shadow: true, layout: mesh.drawLayout), "\(label) casts")
                    XCTAssertNil(shader.shadowPipelineError, label)
                    if case .cutoff = shadowAlpha {
                        let usage = try XCTUnwrap(shader.resourceUsage(for: shadow), label)
                        XCTAssertTrue(usage.fragment.buffers.contains(FragmentBufferIndex.ShadowAlpha.rawValue), "\(label) shadow reads the cutoff")
                    }
                }
            }
        }
    }

    func testAnOpaqueShadowStaysDepthOnly() throws {
        let material = BasicColorMaterial(context: context)
        let mesh = mesh(material, primitiveType: .point, sprite: .disc, shadowAlpha: .opaque)
        let shader = try XCTUnwrap(material.shader)
        let shadow = try XCTUnwrap(shader.getPipeline(renderContext: context, shadow: true, layout: mesh.drawLayout))
        let usage = try XCTUnwrap(shader.resourceUsage(for: shadow))
        XCTAssertTrue(usage.fragment.buffers.isEmpty && usage.fragment.textures.isEmpty, "no fragment stage")
        let slots = fragmentBufferSlots(try record(mesh, pass: .shadow))
        XCTAssertFalse(slots.contains(.PointSprite))
        XCTAssertFalse(slots.contains(.ShadowAlpha))
    }

    func testACutoffShadowOfSpritedPointsReadsTheSpriteAndTheCutoff() throws {
        let material = BasicColorMaterial(context: context)
        let mesh = mesh(material, primitiveType: .point, sprite: .disc, shadowAlpha: .cutoff(0.5))
        let shadow = fragmentBufferSlots(try record(mesh, pass: .shadow))
        XCTAssertTrue(shadow.contains(.PointSprite), "the shadow is shaped as the point")
        XCTAssertTrue(shadow.contains(.ShadowAlpha))
        XCTAssertTrue(shadow.contains(.MaterialUniforms), "the shadow reads the material's color")
        XCTAssertTrue(fragmentBufferSlots(try record(mesh, pass: .color)).contains(.ShadowAlpha), "a cutoff cuts what is drawn too")
    }

    func testAHashedShadowReadsNoCutoff() throws {
        let material = BasicColorMaterial(context: context)
        let mesh = mesh(material, primitiveType: .point, sprite: .disc, shadowAlpha: .hashed)
        let shadow = fragmentBufferSlots(try record(mesh, pass: .shadow))
        XCTAssertTrue(shadow.contains(.PointSprite))
        XCTAssertFalse(shadow.contains(.ShadowAlpha))
    }

    func testChangingTheCutoffCompilesNothing() throws {
        let material = BasicColorMaterial(context: context)
        material.shadowAlpha = .cutoff(0.25)
        material.update()
        let shader = try XCTUnwrap(material.shader)
        let configuration = shader.configuration
        material.shadowAlpha = .cutoff(0.75)
        XCTAssertEqual(shader.configuration, configuration)
        material.shadowAlpha = .hashed
        XCTAssertNotEqual(shader.configuration, configuration)
        material.shadowAlpha = .opaque
        XCTAssertNotEqual(shader.configuration, configuration)
    }
}
