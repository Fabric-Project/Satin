@testable import Satin
import Metal
import simd
import XCTest

/// Attributes are found by name: slots come only from `AttributeBindings`, canonical names keep the
/// slots they have always had, and custom names reach shaders under their own names.
final class NamedAttributeTests: XCTestCase {
    private var context: Context!

    override func setUpWithError() throws {
        let device = try XCTUnwrap(MTLCreateSystemDefaultDevice())
        context = Context(device: device, sampleCount: 1, colorPixelFormat: .bgra8Unorm, depthPixelFormat: .depth32Float)
    }

    private func positions(count: Int = 3) throws -> PublishedAttribute {
        try PublishedAttribute.publishing(ContiguousArray(repeating: simd_float3.zero, count: count), scalar: .float32, components: 3,
                                          allocator: context.gpuAllocator)
    }

    private func floats(count: Int = 3) throws -> PublishedAttribute {
        try PublishedAttribute.publishing(ContiguousArray(repeating: Float(1), count: count), scalar: .float32, components: 1,
                                          allocator: context.gpuAllocator)
    }

    private func points(_ customs: [String]) throws -> Points {
        try Points(attributes: [(.position, try positions())] + customs.map { (AttributeName.custom($0), try floats()) },
                   bounds: nil)
    }

    // MARK: - Existing meshes

    func testAnExistingMeshKeepsItsLayoutAndHasNoCustomNames() {
        let box = BoxGeometry(context: context)
        XCTAssertEqual(box.attributeBindings.map(\.key), [.position, .normal, .texcoord])
        XCTAssertEqual(box.attributeBindings.map(\.index), [.Position, .Normal, .Texcoord])
        XCTAssertEqual(box.attributeNamesID, 0)
        XCTAssertTrue(box.vertexDescriptor == SatinVertexDescriptor())

        let location = try? XCTUnwrap(box.location(of: .normal))
        XCTAssertEqual(location?.bufferIndex, .Vertices)
        XCTAssertEqual(location?.vertexFormat, .float3)
    }

    func testCanonicalNamesMakeTheSameMacrosAsBefore() {
        var configuration = RenderingConfiguration()
        configuration.vertexDescriptor = BoxGeometry(context: context).vertexDescriptor
        let keys = configuration.getDefines().map(\.key)
        XCTAssertTrue(keys.contains("HAS_NORMAL"))
        XCTAssertTrue(keys.contains("HAS_TEXCOORD"))
        XCTAssertFalse(keys.contains { $0.hasPrefix("HAS_CUSTOM") })
    }

    // MARK: - Custom names

    func testACustomAttributeIsFoundByNameWhateverOrderItWasAddedIn() throws {
        let first = try points(["heat", "age"])
        let second = try points(["age", "heat"])
        for points in [first, second] {
            let geometry = Geometry(context: context, points: points, primitiveType: .point)
            XCTAssertTrue(geometry.getAttribute(named: .custom("heat")) === points.attribute(.custom("heat")))
            XCTAssertTrue(geometry.getAttribute(named: .custom("age")) === points.attribute(.custom("age")))
            let location = try XCTUnwrap(geometry.location(of: .custom("heat")))
            XCTAssertEqual(location.components, 1)
            XCTAssertEqual(location.scalar, .float32)
        }
    }

    func testTwoNamesInOneSlotAreDifferentPipelines() throws {
        let heat = Geometry(context: context, points: try points(["heat"]), primitiveType: .point)
        let age = Geometry(context: context, points: try points(["age"]), primitiveType: .point)
        XCTAssertEqual(heat.vertexLayoutID, age.vertexLayoutID, "same slots and formats")
        XCTAssertNotEqual(heat.attributeNamesID, age.attributeNamesID)
        XCTAssertNotEqual(heat.attributeNamesID, 0)

        let material = BasicColorMaterial(context: context)
        let heatMesh = Mesh(context: context, geometry: heat, material: material)
        let ageMesh = Mesh(context: context, geometry: age, material: material)
        heatMesh.update()
        ageMesh.update()
        let shader = try XCTUnwrap(material.shader)
        let heatPipeline = try XCTUnwrap(shader.getPipeline(renderContext: context, shadow: false, layout: heatMesh.drawLayout))
        let agePipeline = try XCTUnwrap(shader.getPipeline(renderContext: context, shadow: false, layout: ageMesh.drawLayout))
        XCTAssertFalse(heatPipeline === agePipeline)
    }

    func testTheVertexStructAndMacrosUseTheAttributesNames() throws {
        let geometry = Geometry(context: context, points: try points(["heat", "not a name"]), primitiveType: .point)
        var source = "// inject vertex\n"
        injectVertex(source: &source, vertexDescriptor: geometry.vertexDescriptor, attributeBindings: geometry.attributeBindings)
        XCTAssertTrue(source.contains("float heat [[attribute(\(VertexAttributeIndex.Custom0.rawValue))]];"))
        XCTAssertTrue(source.contains("float3 position [[attribute(\(VertexAttributeIndex.Position.rawValue))]];"))
        XCTAssertFalse(source.contains("not a name"), "a name that isn't an identifier gets no field")

        var configuration = RenderingConfiguration()
        configuration.vertexDescriptor = geometry.vertexDescriptor
        configuration.attributeBindings = geometry.attributeBindings
        let defines = configuration.getDefines()
        XCTAssertTrue(defines.contains { $0.key == "HAS_HEAT" })
        XCTAssertTrue(defines.contains { $0.key == "SATIN_BUFFER_HEAT" && ($0.value as? NSNumber)?.intValue == VertexBufferIndex.Custom0.rawValue })
        // The name that isn't an identifier still binds, and is found by name.
        XCTAssertNotNil(geometry.location(of: .custom("not a name")))
    }

    func testCustomNamesThatDifferOnlyByCaseOrShadowACanonicalNameAreKeptApart() throws {
        XCTAssertThrowsError(try points(["age", "Age"]))
        XCTAssertNil(AttributeName.custom("Normal").shaderName, "a canonical name's field can't be taken")
        XCTAssertEqual(AttributeName.custom("trailAge").shaderName, "trailAge")
        XCTAssertNil(AttributeName.custom("2d").shaderName)
    }

    // MARK: - One function assigns every slot

    func testACanonicalNameTakesItsSlotBackFromACustomName() throws {
        let geometry = Geometry(context: context)
        try geometry.addAttribute(Float3BufferAttribute(defaultValue: .zero, data: [.zero]), named: .position)
        // Ten custom names: the tenth takes Tangent's slot, the first mesh-only one.
        let customs = (0 ..< 10).map { AttributeName.custom("c\($0)") }
        var attributes: [AttributeName: FloatBufferAttribute] = [:]
        for name in customs {
            let attribute = FloatBufferAttribute(defaultValue: 0, data: [0])
            attributes[name] = attribute
            try geometry.addAttribute(attribute, named: name)
        }
        XCTAssertEqual(geometry.location(of: customs[9])?.index, .Tangent)

        let tangent = Float4BufferAttribute(defaultValue: .zero, data: [.zero])
        try geometry.addAttribute(tangent, named: .tangent)
        XCTAssertEqual(geometry.location(of: .tangent)?.index, .Tangent)
        XCTAssertTrue(geometry.getAttribute(named: .tangent) === tangent)
        XCTAssertNotEqual(geometry.location(of: customs[9])?.index, .Tangent, "the custom name moved")
        for name in customs {
            XCTAssertTrue(geometry.getAttribute(named: name) === attributes[name], "\(name) still holds its own attribute")
        }
    }

    func testAddingANameItCantBindThrowsAndChangesNothing() throws {
        let geometry = Geometry(context: context)
        try geometry.addAttribute(Float3BufferAttribute(defaultValue: .zero, data: [.zero]), named: .position)
        try geometry.addAttribute(FloatBufferAttribute(defaultValue: 0, data: [0]), named: .custom("age"))
        let bindings = geometry.attributeBindings

        XCTAssertThrowsError(try geometry.addAttribute(FloatBufferAttribute(defaultValue: 0, data: [0]), named: .custom("Age"))) {
            XCTAssertEqual($0 as? AttributeNameError, .duplicate(.custom("Age")))
        }
        XCTAssertThrowsError(try geometry.addAttribute(FloatBufferAttribute(defaultValue: 0, data: [0]), named: .custom("half"))) {
            XCTAssertEqual($0 as? AttributeNameError, .reservedWord("half"))
        }
        for index in 1 ..< AttributeName.customIndices.count {
            try geometry.addAttribute(FloatBufferAttribute(defaultValue: 0, data: [0]), named: .custom("c\(index)"))
        }
        XCTAssertThrowsError(try geometry.addAttribute(FloatBufferAttribute(defaultValue: 0, data: [0]), named: .custom("oneTooMany"))) {
            XCTAssertEqual($0 as? AttributeNameError, .tooManyCustomNames(limit: AttributeName.customIndices.count))
        }
        XCTAssertEqual(geometry.attributeBindings.count, bindings.count + AttributeName.customIndices.count - 1,
                       "Only the names that could bind were added")
        // Replacing an attribute under a name the geometry has is never refused.
        try geometry.addAttribute(FloatBufferAttribute(defaultValue: 1, data: [1]), named: .custom("age"))
    }

    func testReservedWordsAreMetalsAndCaseMatters() {
        for word in ["float", "half", "kernel", "vertex", "constant", "float3", "packed_half4", "float4x4", "texture2d", "struct"] {
            XCTAssertTrue(AttributeBindings.isReservedWord(word), word)
        }
        for name in ["heat", "Float", "age", "velocity", "float5"] {
            XCTAssertFalse(AttributeBindings.isReservedWord(name), name)
        }
    }

    func testPublishingTheSameNamesAgainKeepsTheirSlotsAndID() throws {
        let geometry = Geometry(context: context, points: try points(["heat"]), primitiveType: .point)
        let bindings = geometry.attributeBindings
        let namesID = geometry.attributeNamesID
        geometry.setPoints(try points(["heat"]))
        XCTAssertEqual(geometry.attributeBindings, bindings)
        XCTAssertEqual(geometry.attributeNamesID, namesID)

        geometry.setPoints(try points([]))
        XCTAssertFalse(geometry.hasAttribute(named: .custom("heat")))
        XCTAssertEqual(geometry.attributeNamesID, 0)
    }
}
