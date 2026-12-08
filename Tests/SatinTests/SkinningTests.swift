import Metal
import Satin
import simd
import XCTest

/// GPU skinning: a geometry with `JointIndices`, `JointWeights` and a `JointPalette` moves its
/// vertices on the GPU through the standard materials, and nothing changes for geometry
/// without them.
final class SkinningTests: XCTestCase {
    /// The right side of the frame, where the unskinned bar never reaches.
    private let rightOfBar = CGRect(x: 0.62, y: 0.05, width: 0.3, height: 0.9)

    func testIdentityPaletteMatchesUnskinned() throws {
        let unskinned = try renderBar(skinned: false, palette: nil) { NormalColorMaterial(context: $0) }
        let skinned = try renderBar(skinned: true, palette: [matrix_identity_float4x4, matrix_identity_float4x4]) { NormalColorMaterial(context: $0) }
        XCTAssertEqual(unskinned.pixels, skinned.pixels, "An identity pose must render exactly like the rest pose")
    }

    func testJointAttributesWithoutPaletteRenderUnskinned() throws {
        let plain = try renderBar(skinned: false, palette: nil) { BasicColorMaterial(context: $0) }
        let attributesOnly = try renderBar(skinned: true, palette: nil) { BasicColorMaterial(context: $0) }
        XCTAssertEqual(plain.pixels, attributesOnly.pixels, "Joint attributes alone must not change rendering")
    }

    func testPaletteMovesWeightedVertices() throws {
        let rest = try renderBar(skinned: false, palette: nil) { BasicColorMaterial(context: $0) }
        let shifted = matrix_float4x4(columns: (
            simd_float4(1, 0, 0, 0),
            simd_float4(0, 1, 0, 0),
            simd_float4(0, 0, 1, 0),
            simd_float4(1.0, 0, 0, 1)
        ))
        // Joint 1 (the bar's upper half) moves right by one unit; joint 0 stays.
        let posed = try renderBar(skinned: true, palette: [matrix_identity_float4x4, shifted]) { BasicColorMaterial(context: $0) }

        XCTAssertLessThan(VisualTestHarness.contentCoverage(rest, in: rightOfBar).changedPixelRatio, 0.001,
                          "The rest pose should leave the right side empty")
        VisualTestHarness.assertContainsVisibleContent(
            posed,
            in: ImageRegion(name: "right of bar", normalizedRect: rightOfBar),
            minimumChangedPixelRatio: 0.03
        )
    }

    func testIdentityPaletteMatchesUnskinnedLitAndShadowed() throws {
        let materials: [(name: String, make: (Context) -> Material)] = [
            ("Standard", { StandardMaterial(context: $0) }),
            ("Physical", { PhysicalMaterial(context: $0) }),
            ("BasicDiffuse", { BasicDiffuseMaterial(context: $0) }),
        ]
        for material in materials {
            let unskinned = try renderBar(skinned: false, palette: nil, lit: true, material: material.make)
            let skinned = try renderBar(skinned: true, palette: [matrix_identity_float4x4, matrix_identity_float4x4], lit: true, material: material.make)
            XCTAssertEqual(unskinned.pixels, skinned.pixels, "\(material.name): an identity pose must render and shadow exactly like the rest pose")
        }
    }

    func testPaletteMovesLitGeometry() throws {
        let shifted = matrix_float4x4(columns: (
            simd_float4(1, 0, 0, 0),
            simd_float4(0, 1, 0, 0),
            simd_float4(0, 0, 1, 0),
            simd_float4(1.0, 0, 0, 1)
        ))
        let rest = try renderBar(skinned: false, palette: nil, lit: true) { StandardMaterial(context: $0) }
        let posed = try renderBar(skinned: true, palette: [matrix_identity_float4x4, shifted], lit: true) { StandardMaterial(context: $0) }
        XCTAssertNotEqual(rest.pixels, posed.pixels)
        VisualTestHarness.assertContainsVisibleContent(
            posed,
            in: ImageRegion(name: "right of bar", normalizedRect: CGRect(x: 0.62, y: 0.05, width: 0.3, height: 0.6)),
            minimumChangedPixelRatio: 0.02
        )
    }

    // MARK: - Instancing

    func testInstancedSkinnedMatchesSeparateMeshes() throws {
        let offsets: [Float] = [-0.9, 0.0, 0.9]
        let pose = [matrix_identity_float4x4, translation(x: 0.25)]
        let separate = try VisualTestHarness.render(size: [160, 160]) { renderer, camera in
            let context = renderer.context
            let geometry = makeSkinnedBar(context: context, pose: pose)
            let scene = Object(context: context, label: "Scene")
            for offset in offsets {
                let mesh = Mesh(context: context, label: "Bar", geometry: geometry, material: NormalColorMaterial(context: context))
                mesh.cullMode = .none
                mesh.position.x = offset
                scene.add(mesh)
            }
            return (scene: scene, camera: camera)
        }
        let instanced = try VisualTestHarness.render(size: [160, 160]) { renderer, camera in
            let context = renderer.context
            let geometry = makeSkinnedBar(context: context, pose: pose)
            let mesh = InstancedMesh(context: context, label: "Bars", geometry: geometry, material: NormalColorMaterial(context: context), count: offsets.count)
            mesh.cullMode = .none
            mesh.setInstanceMatrices(offsets.map { translation(x: $0) })
            return (scene: Object(context: context, label: "Scene", [mesh]), camera: camera)
        }
        // Instancing multiplies the matrices in a different order, so allow edge-pixel rounding.
        XCTAssertLessThan(differingPixelRatio(separate, instanced), 0.005, "Each instance must skin, then take its own transform")
        VisualTestHarness.assertContainsVisibleContent(instanced, minimumChangedPixelRatio: 0.03)
    }

    // MARK: - Velocity

    func testStillPoseVelocityMatchesUnskinned() throws {
        let unskinned = try renderBarVelocity(previousPose: nil, currentPose: nil)
        let still = try renderBarVelocity(previousPose: [matrix_identity_float4x4, matrix_identity_float4x4],
                                          currentPose: [matrix_identity_float4x4, matrix_identity_float4x4])
        XCTAssertEqual(unskinned, still, "A pose that has not moved adds no velocity")
        XCTAssertTrue(unskinned.contains { $0 != 0 }, "The bar must draw into the velocity target")
    }

    func testPreviousPoseDrivesVelocity() throws {
        let shifted = [matrix_identity_float4x4, translation(x: 0.5)]
        // Same current pose in both; only the pose they came from differs.
        let settled = try renderBarVelocity(previousPose: shifted, currentPose: shifted)
        let moving = try renderBarVelocity(previousPose: [matrix_identity_float4x4, matrix_identity_float4x4], currentPose: shifted)
        let differing = zip(settled, moving).filter { $0 != $1 }.count
        XCTAssertGreaterThan(Double(differing) / Double(settled.count), 0.01, "Motion between poses must reach the velocity output")
    }

    /// Points' `previousPosition` binds to `PreviousPosition`, so each point's own motion reaches
    /// velocity: the same current points write none when they came from where they are, and some
    /// when they came from elsewhere.
    func testPointsPreviousPositionDrivesVelocity() throws {
        let quad: ContiguousArray<simd_float3> = [[-0.5, -0.5, 0], [0.5, -0.5, 0], [0.5, 0.5, 0],
                                                  [-0.5, -0.5, 0], [0.5, 0.5, 0], [-0.5, 0.5, 0]]
        func render(previous: ContiguousArray<simd_float3>) throws -> [UInt16] {
            try renderVelocityFrames(frameCount: 2) { context in
                let allocator = context.gpuAllocator
                let points = try! Points(attributes: [
                    (.position, try! PublishedAttribute.publishing(quad, scalar: .float32, components: 3, allocator: allocator)),
                    (.previousPosition, try! PublishedAttribute.publishing(previous, scalar: .float32, components: 3, allocator: allocator)),
                ], bounds: nil)
                XCTAssertEqual(AttributeBindings.bindings(for: points).map(\.index), [.Position, .PreviousPosition])
                let mesh = Mesh(context: context, label: "Quad", geometry: Geometry(context: context, points: points, primitiveType: .triangle),
                                material: VelocityMaterial(context: context))
                mesh.cullMode = .none
                return Object(context: context, label: "Scene", [mesh])
            } beforeFrame: { _ in }[1]
        }

        let still = try render(previous: quad)
        let moved = try render(previous: ContiguousArray(quad.map { $0 - simd_float3(0.3, 0, 0) }))
        // The sign bit is masked: the shader negates y, so zero velocity can read as -0.
        XCTAssertFalse(still.contains { $0 & 0x7FFF != 0 }, "Points that came from where they are write zero velocity")
        XCTAssertTrue(moved.contains { $0 & 0x7FFF != 0 }, "Points that moved write velocity")
    }

    func testInstanceMotionReachesVelocityAndSettles() throws {
        let offsets: [Float] = [-0.9, 0.0, 0.9]
        var instanced: InstancedMesh?
        let frames = try renderVelocityFrames(frameCount: 4) { context in
            let mesh = InstancedMesh(context: context, label: "Bars", geometry: makeBarGeometry(context: context, withJoints: false),
                                     material: VelocityMaterial(context: context), count: offsets.count)
            mesh.cullMode = .none
            mesh.setInstanceMatrices(offsets.map { translation(x: $0) })
            instanced = mesh
            return Object(context: context, label: "Scene", [mesh])
        } beforeFrame: { frame in
            // Frame 2 moves the middle instance; frame 3 holds it there.
            if frame == 2 { instanced?.setMatrixAt(index: 1, matrix: translation(x: 0.3)) }
        }
        // Frame 0 has no real previous camera; frame 1 is still; frame 2 moves; frame 3 is still again.
        // The sign bit is masked: the shader negates y, so zero velocity can read as -0.
        XCTAssertFalse(frames[1].contains { $0 & 0x7FFF != 0 }, "Still instances under a still camera write zero velocity")
        XCTAssertTrue(frames[2].contains { $0 & 0x7FFF != 0 }, "A moved instance writes velocity")
        XCTAssertFalse(frames[3].contains { $0 & 0x7FFF != 0 }, "Velocity returns to zero once the instance stops")
    }

    func testPoseMotionReachesVelocityAndSettles() throws {
        var jointPalette: JointPalette?
        let frames = try renderVelocityFrames(frameCount: 4) { context in
            let geometry = makeSkinnedBar(context: context, pose: [matrix_identity_float4x4, matrix_identity_float4x4])
            jointPalette = geometry.jointPalette
            let mesh = Mesh(context: context, label: "Bar", geometry: geometry, material: VelocityMaterial(context: context))
            mesh.cullMode = .none
            return Object(context: context, label: "Scene", [mesh])
        } beforeFrame: { frame in
            // Frame 2 moves the bar's second joint; frame 3 holds the pose without updating it.
            if frame == 2 { jointPalette?.update(matrices: [matrix_identity_float4x4, translation(x: 0.5)]) }
        }
        // The sign bit is masked: the shader negates y, so zero velocity can read as -0.
        XCTAssertFalse(frames[1].contains { $0 & 0x7FFF != 0 }, "A still pose under a still camera writes zero velocity")
        XCTAssertTrue(frames[2].contains { $0 & 0x7FFF != 0 }, "A moved pose writes velocity")
        XCTAssertFalse(frames[3].contains { $0 & 0x7FFF != 0 }, "Velocity returns to zero once the pose is held")
    }

    func testSwappingInSkinnedGeometryUnderExistingMaterialSkins() throws {
        // Fabric's Mesh node keeps its material and swaps geometry when its input changes.
        var mesh: Mesh?
        var posedGeometry: Geometry?
        let frames = try renderVelocityFrames(frameCount: 2) { context in
            posedGeometry = makeSkinnedBar(context: context, pose: [matrix_identity_float4x4, translation(x: 1.0)])
            let bar = Mesh(context: context, label: "Bar", geometry: makeBarGeometry(context: context, withJoints: false),
                           material: BasicColorMaterial(context: context))
            bar.cullMode = .none
            mesh = bar
            return Object(context: context, label: "Scene", [bar])
        } beforeFrame: { frame in
            if frame == 1, let posedGeometry { mesh?.geometry = posedGeometry }
        }
        // The right quarter of the frame: empty at rest, covered once the upper half shifts right.
        XCTAssertFalse(hasContent(frames[0], inColumnsFrom: 0.75), "The rest pose leaves the right side empty")
        XCTAssertTrue(hasContent(frames[1], inColumnsFrom: 0.75), "The swapped-in geometry must render skinned")
    }

    func testSharedMaterialDrawsSkinnedAndUnskinnedMeshesEachCorrectly() throws {
        let leftOfFrame = CGRect(x: 0.12, y: 0.05, width: 0.26, height: 0.9)
        // Either mesh may be the last to configure the shared material.
        for skinnedFirst in [true, false] {
            let image = try VisualTestHarness.render(size: [160, 160]) { renderer, camera in
                let context = renderer.context
                let material = BasicColorMaterial(context: context)
                // The skinned bar's upper half moves right; the plain bar stands to the left.
                let skinned = Mesh(context: context, label: "Skinned", geometry: makeSkinnedBar(context: context, pose: [matrix_identity_float4x4, translation(x: 1.0)]), material: material)
                let plain = Mesh(context: context, label: "Plain", geometry: makeBarGeometry(context: context, withJoints: false), material: material)
                plain.position.x = -1
                let meshes = skinnedFirst ? [skinned, plain] : [plain, skinned]
                for mesh in meshes { mesh.cullMode = .none }
                return (scene: Object(context: context, label: "Scene", meshes), camera: camera)
            }
            VisualTestHarness.assertContainsVisibleContent(image, in: ImageRegion(name: "skinned upper half, right", normalizedRect: rightOfBar), minimumChangedPixelRatio: 0.03)
            VisualTestHarness.assertContainsVisibleContent(image, in: ImageRegion(name: "plain bar, left", normalizedRect: leftOfFrame), minimumChangedPixelRatio: 0.03)
        }
    }

    func testLiveReloadRecompilesASharedMaterialsVariants() throws {
        let shaderURL = try temporaryProbeShader(skinnedFragment: "return buildColorFragmentOutput(half4(1, 0, 0, 1) SATIN_ALPHA_OIT_FORWARD_ARGS);")
        var material: SourceMaterial?
        let frames = try renderVelocityFrames(frameCount: 2) { context in
            let probe = SourceMaterial(context: context, pipelineURL: shaderURL)
            probe.label = "Probe"
            material = probe
            return probeScene(context: context, material: probe)
        } beforeFrame: { frame in
            guard frame == 1 else { return }
            // The skinned variant's code changes from red to green, then the shader reloads.
            try? probeShaderSource(skinnedFragment: "return buildColorFragmentOutput(half4(0, 1, 0, 1) SATIN_ALPHA_OIT_FORWARD_ARGS);")
                .write(to: shaderURL, atomically: true, encoding: .utf8)
            (material?.shader as? SourceShader)?.reloadFromSource()
        }
        XCTAssertGreaterThan(pixelCount(frames[0], red: true, inColumnsFrom: 0.62), 50, "The skinned bar draws red before the reload")
        XCTAssertGreaterThan(pixelCount(frames[1], red: false, inColumnsFrom: 0.62), 50, "and green after it: its variant recompiled")
    }

    func testVariantOnlyResourcesAreBound() throws {
        // Only the skinned variant samples a texture: the plain mesh's pipeline never uses it.
        let shaderURL = try temporaryProbeShader(skinnedFragment: "constexpr sampler probeSampler; return buildColorFragmentOutput(half4(probeTexture.sample(probeSampler, float2(0.5))) SATIN_ALPHA_OIT_FORWARD_ARGS);",
                                                 skinnedArguments: "texture2d<float> probeTexture [[texture(FragmentTextureCustom0)]],")
        let frames = try renderVelocityFrames(frameCount: 1) { context in
            let probe = SourceMaterial(context: context, pipelineURL: shaderURL)
            probe.label = "Probe"
            probe.set(greenTexture(device: context.device), index: FragmentTextureIndex.Custom0)
            return probeScene(context: context, material: probe)
        } beforeFrame: { _ in }
        XCTAssertGreaterThan(pixelCount(frames[0], red: false, inColumnsFrom: 0.62), 50, "The skinned bar samples the bound texture")
    }

    func testBoundsAndRaycastsFollowThePose() throws {
        let context = try headlessContext()
        let geometry = makeSkinnedBar(context: context, pose: [matrix_identity_float4x4, translation(x: 1.0)])
        // The upper half moved right by 1: bounds reach x = 1.2.
        XCTAssertEqual(try XCTUnwrap(geometry.bounds).max.x, 1.2, accuracy: 1e-4)
        XCTAssertEqual(try XCTUnwrap(geometry.bounds).min.x, -0.2, accuracy: 1e-4)
        XCTAssertTrue(hits(geometry, x: 1.1, y: 0.6), "The upper half is hit where it is drawn")
        XCTAssertFalse(hits(geometry, x: 0.1, y: 0.6), "Not where it rests")
        XCTAssertTrue(hits(geometry, x: 0.1, y: -0.4), "The lower half did not move")

        // A new pose updates both.
        geometry.jointPalette?.update(matrices: [matrix_identity_float4x4, matrix_identity_float4x4])
        XCTAssertEqual(try XCTUnwrap(geometry.bounds).max.x, 0.2, accuracy: 1e-4)
        XCTAssertTrue(hits(geometry, x: 0.1, y: 0.6))
    }

    func testPosedViewIsBoundedByItsOwnPose() throws {
        let context = try headlessContext()
        let source = makeBarGeometry(context: context, withJoints: true)
        let palette = JointPalette(jointCount: 2)
        palette.reset(matrices: [matrix_identity_float4x4, translation(x: -1.0)])
        let view = PosedGeometry(source: source, jointPalette: palette)
        XCTAssertEqual(try XCTUnwrap(view.bounds).min.x, -1.2, accuracy: 1e-4)
        XCTAssertEqual(try XCTUnwrap(source.bounds).min.x, -0.2, accuracy: 1e-4, "The source rests")
        XCTAssertTrue(hits(view, x: -0.9, y: 0.6))
        XCTAssertFalse(hits(source, x: -0.9, y: 0.6))
    }

    func testMeshBoundsFollowAPoseChange() throws {
        let context = try headlessContext()
        let geometry = makeSkinnedBar(context: context, pose: [matrix_identity_float4x4, matrix_identity_float4x4])
        let mesh = Mesh(context: context, label: "Bar", geometry: geometry, material: nil)
        mesh.update()
        XCTAssertEqual(try XCTUnwrap(mesh.bounds).max.x, 0.2, accuracy: 1e-4)
        geometry.jointPalette?.update(matrices: [matrix_identity_float4x4, translation(x: 2.0)])
        mesh.update()
        XCTAssertEqual(try XCTUnwrap(mesh.bounds).max.x, 2.2, accuracy: 1e-4)
    }

    func testSharedMaterialsKeepEachMeshsShadowSettings() throws {
        let alone = try renderShadowScene(withOffscreenSharers: false)
        let unshadowed = try renderShadowScene(withOffscreenSharers: false, barCastsShadow: false)
        XCTAssertGreaterThan(differingPixelRatio(alone, unshadowed), 0.005, "The bar casts a visible shadow")
        // Offscreen meshes sharing the caster's and the floor's materials, with casting and
        // receiving turned off, must not change what the visible meshes draw.
        let shared = try renderShadowScene(withOffscreenSharers: true)
        XCTAssertEqual(alone.pixels, shared.pixels)
    }

    func testSharedMaterialDrawsInstancedAndPlainMeshesEachCorrectly() throws {
        let leftOfFrame = CGRect(x: 0.12, y: 0.05, width: 0.26, height: 0.9)
        // Either mesh may be the last to configure the shared material.
        for instancedFirst in [true, false] {
            let image = try VisualTestHarness.render(size: [160, 160]) { renderer, camera in
                let context = renderer.context
                let material = BasicColorMaterial(context: context)
                // Two instances to the right; the plain bar stands to the left.
                let instanced = InstancedMesh(context: context, geometry: makeBarGeometry(context: context, withJoints: false), material: material, count: 2)
                instanced.setMatrixAt(index: 0, matrix: translation(x: 1.0))
                instanced.setMatrixAt(index: 1, matrix: translation(x: 1.3))
                let plain = Mesh(context: context, label: "Plain", geometry: makeBarGeometry(context: context, withJoints: false), material: material)
                plain.position.x = -1
                let meshes: [Mesh] = instancedFirst ? [instanced, plain] : [plain, instanced]
                for mesh in meshes { mesh.cullMode = .none }
                return (scene: Object(context: context, label: "Scene", meshes), camera: camera)
            }
            VisualTestHarness.assertContainsVisibleContent(image, in: ImageRegion(name: "instances, right", normalizedRect: rightOfBar), minimumChangedPixelRatio: 0.03)
            VisualTestHarness.assertContainsVisibleContent(image, in: ImageRegion(name: "plain bar, left", normalizedRect: leftOfFrame), minimumChangedPixelRatio: 0.03)
        }
    }

    func testSubmeshesSkinAfterTheGeometryIsSwappedToASkinnedOne() throws {
        // The bar has 8 rows of 2 triangles, unindexed: 48 vertices.
        let indices = UnsafeMutablePointer<UInt32>.allocate(capacity: 48)
        for index in 0..<48 { indices[index] = UInt32(index) }
        defer { indices.deallocate() }
        var submeshMaterial: Material?
        let image = try VisualTestHarness.render(size: [160, 160]) { renderer, camera in
            let context = renderer.context
            let mesh = Mesh(context: context, label: "Bar", geometry: makeBarGeometry(context: context, withJoints: false),
                            material: BasicColorMaterial(context: context))
            let material = BasicColorMaterial(context: context)
            submeshMaterial = material
            mesh.addSubmesh(Submesh(context: mesh.context, elementBuffer: ElementBuffer(type: .uint32, data: indices, count: 48, source: nil), material: material))
            // Swapped afterwards, as Fabric's Mesh node does.
            mesh.geometry = makeSkinnedBar(context: context, pose: [matrix_identity_float4x4, translation(x: 1.0)])
            mesh.cullMode = .none
            return (scene: Object(context: context, label: "Scene", [mesh]), camera: camera)
        }
        XCTAssertEqual(submeshMaterial?.vertexDescriptor.attributes[VertexAttributeIndex.JointIndices.rawValue].format, .ushort4,
                       "The submesh's material takes the new layout as its default")
        VisualTestHarness.assertContainsVisibleContent(image, in: ImageRegion(name: "right of bar", normalizedRect: rightOfBar), minimumChangedPixelRatio: 0.03)
    }

    func testSubmeshMaterialsAreSetUpWhenAdded() throws {
        // As the loader builds a multi-material mesh: one submesh per material, none on the mesh.
        // Drawn after a single-material mesh, a submesh material without a depth-stencil state
        // would hand Metal a nil one and crash.
        let indices = UnsafeMutablePointer<UInt32>.allocate(capacity: 48)
        for index in 0..<48 { indices[index] = UInt32(index) }
        defer { indices.deallocate() }
        var submeshMaterials: [Material] = []
        let image = try VisualTestHarness.render(size: [160, 160]) { renderer, camera in
            let context = renderer.context
            let plain = Mesh(context: context, label: "Plain", geometry: makeBarGeometry(context: context, withJoints: false),
                             material: BasicColorMaterial(context: context))
            let multiMaterial = Mesh(context: context, label: "Two Materials", geometry: makeBarGeometry(context: context, withJoints: false), material: nil)
            for halfIndex in 0 ..< 2 {
                let material = BasicColorMaterial(context: context)
                submeshMaterials.append(material)
                multiMaterial.addSubmesh(Submesh(context: multiMaterial.context, elementBuffer: ElementBuffer(type: .uint32, data: indices.advanced(by: halfIndex * 24), count: 24, source: nil),
                                                 material: material))
            }
            plain.cullMode = .none
            multiMaterial.cullMode = .none
            multiMaterial.position = [1, 0, 0]
            return (scene: Object(context: context, label: "Scene", [plain, multiMaterial]), camera: camera)
        }
        for material in submeshMaterials {
            XCTAssertNotNil(material.depthStencilState, "Adding a submesh sets up its material")
        }
        VisualTestHarness.assertContainsVisibleContent(image, in: ImageRegion(name: "right of bar", normalizedRect: rightOfBar), minimumChangedPixelRatio: 0.03)
    }

    // MARK: - Posed Views

    func testPosedViewWithIdentityPaletteMatchesSource() throws {
        let source = try VisualTestHarness.render(size: [160, 160]) { renderer, camera in
            let mesh = Mesh(context: renderer.context, label: "Bar", geometry: makeBarGeometry(context: renderer.context, withJoints: true),
                            material: NormalColorMaterial(context: renderer.context))
            mesh.cullMode = .none
            return (scene: Object(context: renderer.context, label: "Scene", [mesh]), camera: camera)
        }
        let view = try renderPosedViews(poses: [[matrix_identity_float4x4, matrix_identity_float4x4]], sourceHasJoints: true,
                                        material: { NormalColorMaterial(context: $0) })
        XCTAssertEqual(source.pixels, view.pixels, "A view in the identity pose must render exactly like its source")
    }

    func testTwoPosedViewsPoseOneSourceIndependently() throws {
        let leftOfBar = CGRect(x: 0.08, y: 0.05, width: 0.3, height: 0.9)
        var sharedSource: Geometry?
        var views: [PosedGeometry] = []
        let image = try renderPosedViews(poses: [
            [matrix_identity_float4x4, translation(x: 1.0)],
            [matrix_identity_float4x4, translation(x: -1.0)],
        ], sourceHasJoints: true, inspect: { source, posedViews in
            sharedSource = source
            views = posedViews
        })
        VisualTestHarness.assertContainsVisibleContent(image, in: ImageRegion(name: "right of bar", normalizedRect: rightOfBar), minimumChangedPixelRatio: 0.03)
        VisualTestHarness.assertContainsVisibleContent(image, in: ImageRegion(name: "left of bar", normalizedRect: leftOfBar), minimumChangedPixelRatio: 0.03)
        XCTAssertNil(sharedSource?.jointPalette, "Views must not pose their source")
        for view in views {
            XCTAssertTrue(view.vertexBuffers.isEmpty, "Views draw the source's buffers instead of copying them")
        }
    }

    func testPosedViewOfUnskinnedSourceRendersUnskinned() throws {
        let plain = try renderBar(skinned: false, palette: nil) { BasicColorMaterial(context: $0) }
        let view = try renderPosedViews(poses: [[matrix_identity_float4x4, translation(x: 1.0)]], sourceHasJoints: false)
        XCTAssertEqual(plain.pixels, view.pixels, "A palette without joint attributes to apply to must not change rendering")
    }

    func testSourceChangesReachPosedView() throws {
        let device = try XCTUnwrap(MTLCreateSystemDefaultDevice())
        let context = Context(device: device, sampleCount: 1, colorPixelFormat: .bgra8Unorm)
        let source = makeBarGeometry(context: context, withJoints: false)
        let jointPalette = JointPalette(jointCount: 2)
        let view = PosedGeometry(source: source, jointPalette: jointPalette)
        XCTAssertFalse(view.isSkinned)

        var notifications = 0
        let subscription = view.onUpdate.sink { _ in notifications += 1 }
        let jointedBar = makeBarGeometry(context: context, withJoints: true)
        for name in [AttributeName.jointIndices, .jointWeights] {
            try source.addAttribute(try XCTUnwrap(jointedBar.getAttribute(named: name)), named: name)
        }
        withExtendedLifetime(subscription) {
            XCTAssertGreaterThan(notifications, 0, "Meshes drawing the view must hear about changes to its source")
        }
        XCTAssertTrue(view.isSkinned, "Joint attributes added to the source skin the view")
        XCTAssertEqual(view.vertexDescriptor.attributes[VertexAttributeIndex.JointIndices.rawValue].format, .ushort4,
                       "The view's layout follows the source's")
    }

    // MARK: - Helpers

    /// A plain bar on the left and a skinned bar whose upper half moved right, sharing one
    /// material: the plain bar sets the material's own configuration, so the skinned bar draws
    /// with a layout variant.
    private func probeScene(context: Context, material: Material) -> Object {
        let plain = Mesh(context: context, label: "Plain", geometry: makeBarGeometry(context: context, withJoints: false), material: material)
        plain.position.x = -1
        let skinned = Mesh(context: context, label: "Skinned", geometry: makeSkinnedBar(context: context, pose: [matrix_identity_float4x4, translation(x: 1.0)]), material: material)
        for mesh in [plain, skinned] { mesh.cullMode = .none }
        return Object(context: context, label: "Scene", [skinned, plain])
    }

    /// A probe shader in a temporary file: blue for plain meshes; `skinnedFragment` for skinned.
    private func temporaryProbeShader(skinnedFragment: String, skinnedArguments: String = "") throws -> URL {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent("SatinProbe-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        addTeardownBlock { try? FileManager.default.removeItem(at: directory) }
        let url = directory.appendingPathComponent("Shaders.metal")
        try probeShaderSource(skinnedFragment: skinnedFragment, skinnedArguments: skinnedArguments).write(to: url, atomically: true, encoding: .utf8)
        return url
    }

    private func probeShaderSource(skinnedFragment: String, skinnedArguments: String = "") -> String {
        let fragmentOutput = getPipelinesURL()!.appendingPathComponent("Includes/FragmentOutput.metal").path
        return """
        #include "\(fragmentOutput)"

        typedef struct {
            float4 position [[position]];
        } ProbeVertexData;

        vertex ProbeVertexData probeVertex(
            Vertex in [[stage_in]],
            // inject instancing args
            ushort amp_id [[amplification_id]],
            constant VertexUniforms *vertexUniforms [[buffer(VertexBufferVertexUniforms)]]) {
            ProbeVertexData out;
            out.position = vertexUniforms[amp_id].modelViewProjectionMatrix * SATIN_SKIN_POSITION(in);
            return out;
        }

        fragment FragmentOutput probeFragment(
        #if SKINNING
            \(skinnedArguments)
        #endif
            ProbeVertexData in [[stage_in]]
            SATIN_ALPHA_OIT_FRAGMENT_DATA) {
        #if SKINNING
            \(skinnedFragment)
        #else
            return buildColorFragmentOutput(half4(0, 0, 1, 1) SATIN_ALPHA_OIT_FORWARD_ARGS);
        #endif
        }
        """
    }

    private func greenTexture(device: MTLDevice) -> MTLTexture? {
        let descriptor = MTLTextureDescriptor.texture2DDescriptor(pixelFormat: .rgba8Unorm, width: 1, height: 1, mipmapped: false)
        let texture = device.makeTexture(descriptor: descriptor)
        let green: [UInt8] = [0, 255, 0, 255]
        texture?.replace(region: MTLRegionMake2D(0, 0, 1, 1), mipmapLevel: 0, withBytes: green, bytesPerRow: 4)
        return texture
    }

    /// Pixels in the columns from `fraction` rightwards that are pure red (`red`) or pure green
    /// (not `red`), in a two-channel half-float frame from `renderVelocityFrames`.
    private func pixelCount(_ values: [UInt16], red: Bool, inColumnsFrom fraction: Double, size: Int = 160) -> Int {
        let one: UInt16 = 0x3C00
        var count = 0
        for row in 0..<size {
            for column in Int(Double(size) * fraction)..<size {
                let pixel = (row * size + column) * 2
                let (r, g) = (values[pixel], values[pixel + 1])
                if red ? (r == one && g == 0) : (r == 0 && g == one) { count += 1 }
            }
        }
        return count
    }

    private func headlessContext() throws -> Context {
        Context(device: try XCTUnwrap(MTLCreateSystemDefaultDevice()), sampleCount: 1, colorPixelFormat: .bgra8Unorm)
    }

    /// Whether a ray straight down -z through (x, y) hits the geometry. Probe triangle interiors:
    /// the bar's row edges and diagonals sit on y = k/4 and x = 0.
    private func hits(_ geometry: Geometry, x: Float, y: Float) -> Bool {
        var intersections: [IntersectionResult] = []
        geometry.intersect(ray: Ray(origin: simd_float3(x, y, 5), direction: simd_float3(0, 0, -1)), intersections: &intersections)
        return !intersections.isEmpty
    }

    /// A shadow-casting bar over a shadow-receiving floor. With sharers, two meshes far off
    /// screen share the bar's and the floor's materials, with casting and receiving switched
    /// on and then off.
    private func renderShadowScene(withOffscreenSharers: Bool, barCastsShadow: Bool = true) throws -> RGBAImage {
        try VisualTestHarness.render(size: [160, 160]) { renderer, camera in
            let context = renderer.context
            let barMaterial = BasicDiffuseMaterial(context: context, color: simd_float4(0.9, 0.9, 0.9, 1.0), blending: .disabled, hardness: 0.2)
            let floorMaterial = BasicDiffuseMaterial(context: context, color: simd_float4(0.6, 0.6, 0.65, 1.0), blending: .disabled, hardness: 0.2)
            let bar = Mesh(context: context, label: "Bar", geometry: makeBarGeometry(context: context, withJoints: false), material: barMaterial)
            bar.castShadow = barCastsShadow
            bar.cullMode = .none
            let floor = Mesh(context: context, label: "Floor", geometry: PlaneGeometry(context: context, size: 6.0, orientation: .zx), material: floorMaterial)
            floor.position.y = -1.05
            floor.receiveShadow = true
            let light = DirectionalLight(context: context, color: simd_float3(repeating: 1.0), intensity: 1.5)
            light.position = [1.5, 3.0, 2.5]
            light.lookAt(target: .zero, up: Satin.worldUpDirection)
            light.castShadow = true
            light.shadow.resolution = (width: 512, height: 512)
            if let shadowCamera = light.shadow.camera as? OrthographicCamera {
                shadowCamera.update(left: -3.0, right: 3.0, bottom: -3.0, top: 3.0)
            }
            var objects: [Object] = [bar, floor, light]
            if withOffscreenSharers {
                let nonCaster = Mesh(context: context, label: "Non-caster", geometry: makeBarGeometry(context: context, withJoints: false), material: barMaterial)
                nonCaster.castShadow = true
                nonCaster.castShadow = false
                nonCaster.position.x = 100
                let nonReceiver = Mesh(context: context, label: "Non-receiver", geometry: PlaneGeometry(context: context, size: 1.0, orientation: .zx), material: floorMaterial)
                nonReceiver.receiveShadow = true
                nonReceiver.receiveShadow = false
                nonReceiver.position.x = 100
                objects += [nonCaster, nonReceiver]
            }
            return (scene: Object(context: context, label: "Scene", objects), camera: camera)
        }
    }

    /// The bar drawn once per pose, each by its own mesh through its own `PosedGeometry` of one
    /// shared source. `inspect` receives the source and the views.
    private func renderPosedViews(poses: [[simd_float4x4]], sourceHasJoints: Bool,
                                  material makeMaterial: (Context) -> Material = { BasicColorMaterial(context: $0) },
                                  inspect: (Geometry, [PosedGeometry]) -> Void = { _, _ in }) throws -> RGBAImage
    {
        try VisualTestHarness.render(size: [160, 160]) { renderer, camera in
            let context = renderer.context
            let source = makeBarGeometry(context: context, withJoints: sourceHasJoints)
            let views = poses.map { pose in
                let jointPalette = JointPalette(jointCount: pose.count)
                jointPalette.reset(matrices: pose)
                return PosedGeometry(source: source, jointPalette: jointPalette)
            }
            inspect(source, views)
            let meshes = views.map { view in
                let mesh = Mesh(context: context, label: "Bar", geometry: view, material: makeMaterial(context))
                mesh.cullMode = .none
                return mesh
            }
            return (scene: Object(context: context, label: "Scene", meshes), camera: camera)
        }
    }

    /// With `lit`, adds a shadow-casting directional light and a floor below the bar that
    /// receives the bar's shadow.
    private func renderBar(skinned: Bool, palette: [simd_float4x4]?, lit: Bool = false, material makeMaterial: (Context) -> Material) throws -> RGBAImage {
        try VisualTestHarness.render(size: [160, 160]) { renderer, camera in
            let context = renderer.context
            let geometry = makeBarGeometry(context: context, withJoints: skinned)
            if let palette {
                let jointPalette = JointPalette(jointCount: palette.count)
                jointPalette.reset(matrices: palette)
                geometry.jointPalette = jointPalette
            }
            let mesh = Mesh(context: context, label: "Bar", geometry: geometry, material: makeMaterial(context))
            mesh.cullMode = .none
            let scene = Object(context: context, label: "Scene", [mesh])

            if lit {
                let light = DirectionalLight(context: context, color: simd_float3(repeating: 1.0), intensity: 1.5)
                light.position = [1.5, 3.0, 2.5]
                light.lookAt(target: .zero, up: Satin.worldUpDirection)
                light.castShadow = true
                light.shadow.resolution = (width: 512, height: 512)
                if let shadowCamera = light.shadow.camera as? OrthographicCamera {
                    shadowCamera.update(left: -3.0, right: 3.0, bottom: -3.0, top: 3.0)
                }
                let floor = Mesh(
                    context: context,
                    label: "Floor",
                    geometry: PlaneGeometry(context: context, size: 6.0, orientation: .zx),
                    material: BasicDiffuseMaterial(context: context, color: simd_float4(0.6, 0.6, 0.65, 1.0), blending: .disabled, hardness: 0.2)
                )
                floor.position.y = -1.05
                floor.receiveShadow = true
                mesh.castShadow = true
                scene.add(light)
                scene.add(floor)
            }
            return (scene: scene, camera: camera)
        }
    }

    /// The bar with joints and a palette holding `pose`, with no motion.
    private func makeSkinnedBar(context: Context, pose: [simd_float4x4]) -> Geometry {
        let geometry = makeBarGeometry(context: context, withJoints: true)
        let jointPalette = JointPalette(jointCount: pose.count)
        jointPalette.reset(matrices: pose)
        geometry.jointPalette = jointPalette
        return geometry
    }

    /// The bar drawn with `VelocityMaterial` over two frames, returning the second. With poses,
    /// frame 0 draws `previousPose` and frame 1 `currentPose`: a palette's previous pose is the one
    /// drawn the frame before.
    private func renderBarVelocity(previousPose: [simd_float4x4]?, currentPose: [simd_float4x4]?) throws -> [UInt16] {
        var jointPalette: JointPalette?
        let frames = try renderVelocityFrames(frameCount: 2) { context in
            let geometry = makeBarGeometry(context: context, withJoints: previousPose != nil)
            if let previousPose {
                let palette = JointPalette(jointCount: previousPose.count)
                palette.reset(matrices: previousPose)
                geometry.jointPalette = palette
                jointPalette = palette
            }
            let mesh = Mesh(context: context, label: "Bar", geometry: geometry, material: VelocityMaterial(context: context))
            mesh.cullMode = .none
            return Object(context: context, label: "Scene", [mesh])
        } beforeFrame: { frame in
            if frame == 1, let currentPose { jointPalette?.update(matrices: currentPose) }
        }
        return frames[1]
    }

    /// Renders `frameCount` frames of one scene with `VelocityMaterial`-style output into a
    /// two-channel half-float target, the format velocity is written in, and returns each
    /// frame as raw half-float bits (two per pixel). `beforeFrame` runs before each frame.
    private func renderVelocityFrames(frameCount: Int, makeScene: (Context) -> Object, beforeFrame: (Int) -> Void) throws -> [[UInt16]] {
        let size = 160
        let device = try XCTUnwrap(MTLCreateSystemDefaultDevice())
        let commandQueue = try XCTUnwrap(device.makeCommandQueue())
        let context = Context(device: device, sampleCount: 1, colorPixelFormat: .rg16Float, depthPixelFormat: .depth32Float)
        let renderer = RenderEncoder(context: context, clearColor: .zero)
        renderer.resize((width: Float(size), height: Float(size)))
        let camera = PerspectiveCamera(context: context, position: [0, 0, 5], near: 0.1, far: 100.0, fov: 30.0)
        camera.aspect = 1
        let scene = makeScene(context)

        let descriptor = MTLTextureDescriptor.texture2DDescriptor(pixelFormat: .rg16Float, width: size, height: size, mipmapped: false)
        descriptor.usage = [.renderTarget, .shaderRead]
        descriptor.storageMode = .managed
        let target = try XCTUnwrap(device.makeTexture(descriptor: descriptor))

        var frames: [[UInt16]] = []
        var frameTime = FrameTime.zero
        for frame in 0 ..< frameCount {
            beforeFrame(frame)
            if frame > 0 { frameTime = frameTime.next(time: Double(frame) / 60.0) }
            let commandBuffer = try XCTUnwrap(commandQueue.makeCommandBuffer())
            try renderer.draw(frame: frameTime, renderPassDescriptor: MTLRenderPassDescriptor(), commandBuffer: commandBuffer, scene: scene, camera: camera, renderTarget: target)
            if let blitEncoder = commandBuffer.makeBlitCommandEncoder() {
                blitEncoder.synchronize(resource: target)
                blitEncoder.endEncoding()
            }
            commandBuffer.commit()
            commandBuffer.waitUntilCompleted()
            if let error = commandBuffer.error { throw error }

            var values = [UInt16](repeating: 0, count: size * size * 2)
            values.withUnsafeMutableBytes { bytes in
                guard let baseAddress = bytes.baseAddress else { return }
                target.getBytes(baseAddress, bytesPerRow: size * 4, from: MTLRegionMake2D(0, 0, size, size), mipmapLevel: 0)
            }
            frames.append(values)
        }
        return frames
    }

    /// Whether any pixel of a two-channel half-float frame (from `renderVelocityFrames`) is
    /// non-zero at or right of `fraction` of the width.
    private func hasContent(_ values: [UInt16], inColumnsFrom fraction: Double, size: Int = 160) -> Bool {
        let firstColumn = Int(Double(size) * fraction)
        for row in 0 ..< size {
            for column in firstColumn ..< size {
                let index = (row * size + column) * 2
                if values[index] & 0x7FFF != 0 || values[index + 1] & 0x7FFF != 0 { return true }
            }
        }
        return false
    }

    private func translation(x: Float) -> simd_float4x4 {
        matrix_float4x4(columns: (
            simd_float4(1, 0, 0, 0),
            simd_float4(0, 1, 0, 0),
            simd_float4(0, 0, 1, 0),
            simd_float4(x, 0, 0, 1)
        ))
    }

    private func differingPixelRatio(_ first: RGBAImage, _ second: RGBAImage) -> Double {
        guard first.pixels.count == second.pixels.count, !first.pixels.isEmpty else { return 1 }
        var differing = 0
        for pixel in stride(from: 0, to: first.pixels.count, by: 4) where first.pixels[pixel ..< pixel + 4] != second.pixels[pixel ..< pixel + 4] {
            differing += 1
        }
        return Double(differing) / Double(first.pixels.count / 4)
    }

    /// A vertical bar, 0.4 wide and 2 tall, facing the camera, as plain triangles. With joints,
    /// vertices above y = 0 follow joint 1 and the rest follow joint 0, each with weight 1.
    private func makeBarGeometry(context: Context, withJoints: Bool) -> Geometry {
        let rowCount = 8
        let halfWidth: Float = 0.2
        var positions: [simd_float3] = []
        for row in 0 ..< rowCount {
            let bottom = -1 + 2 * Float(row) / Float(rowCount)
            let top = -1 + 2 * Float(row + 1) / Float(rowCount)
            positions += [
                simd_float3(-halfWidth, bottom, 0), simd_float3(halfWidth, bottom, 0), simd_float3(halfWidth, top, 0),
                simd_float3(-halfWidth, bottom, 0), simd_float3(halfWidth, top, 0), simd_float3(-halfWidth, top, 0),
            ]
        }
        let geometry = Geometry(context: context)
        try! geometry.addAttribute(Float3BufferAttribute(defaultValue: .zero, data: positions), named: .position)
        try! geometry.addAttribute(Float3BufferAttribute(defaultValue: .zero, data: Array(repeating: simd_float3(0, 0, 1), count: positions.count)), named: .normal)
        try! geometry.addAttribute(Float2BufferAttribute(defaultValue: .zero, data: positions.map { simd_float2($0.x + 0.5, $0.y * 0.5 + 0.5) }), named: .texcoord)
        if withJoints {
            let indices = positions.map { simd_ushort4($0.y > 1e-4 ? 1 : 0, 0, 0, 0) }
            try! geometry.addAttribute(UShort4BufferAttribute(defaultValue: simd_ushort4(0, 0, 0, 0), data: indices), named: .jointIndices)
            try! geometry.addAttribute(Float4BufferAttribute(defaultValue: .zero, data: Array(repeating: simd_float4(1, 0, 0, 0), count: positions.count)), named: .jointWeights)
        }
        return geometry
    }
}
