//
//  RenderingConfiguration.swift
//
//
//  Created by Reza Ali on 6/15/23.
//

import Foundation
import Metal

public struct TessellationDescriptor: Equatable, CustomStringConvertible {
    public let partitionMode: MTLTessellationPartitionMode
    public let factorStepFunction: MTLTessellationFactorStepFunction
    public let outputWindingOrder: MTLWinding
    public let controlPointIndexType: MTLTessellationControlPointIndexType

    public var description: String {
        var output = "TessellationDescriptor: \n"
        output += "\tpartitionMode: \(partitionMode)\n"
        output += "\tfactorStepFunction: \(factorStepFunction)\n"
        output += "\toutputWindingOrder: \(outputWindingOrder)\n"
        output += "\tcontrolPointIndexType: \(controlPointIndexType)\n"
        return output
    }
}

public struct RenderingConfiguration: Hashable {
    // Blending
    var blending = ShaderBlending()

    // Vertex Descriptor
    var vertexDescriptor = SatinVertexDescriptor()
    /// The names the draw's attributes have, and their slots (`AttributeBindings`): what the
    /// generated `Vertex` struct and the `HAS_` macros are named after. Empty for a material's own
    /// layout, whose slots are named by their canonical names.
    var attributeBindings = ContiguousArray<AttributeBinding>()
    /// `attributeBindings`' custom names as one integer, 0 for none: the part of them the vertex
    /// descriptor doesn't already tell apart.
    var attributeNamesID = 0
    var tessellationDescriptor: TessellationDescriptor?

    // Instancing
    var instancing: Bool = false

    // Skinning: joint palette bound and joint attributes present
    var skinning: Bool = false

    // Lighting
    var lighting: Bool = false
    var lightCount: Int = 0

    // Shadows
    var castShadow: Bool = false
    var receiveShadow: Bool = false
    var directShadowCount: Int = 0
    var directShadowTextureCount: Int = 0
    var projectorCount: Int = 0

    // Points: whether the draw is of points, and how the material shapes them (`PointSprite`)
    var points: Bool = false
    var pointSprite: PointSprite = .square

    // How alpha shapes the material's shadow (`ShadowAlpha`)
    var shadowAlphaMode: ShadowAlphaMode = .opaque

    var defines: [ShaderDefine] = []
    var constants: [String] = []

    public func hash(into hasher: inout Hasher) {
        hasher.combine(blending)
        hasher.combine(vertexDescriptor)
        // Only when set, so configurations without custom names hash exactly as before.
        if attributeNamesID != 0 { hasher.combine(attributeNamesID) }

        hasher.combine(instancing)
        // Only when on, so configurations without skinning hash exactly as before.
        if skinning { hasher.combine(skinning) }
        hasher.combine(lighting)
        hasher.combine(lightCount)

        hasher.combine(castShadow)
        hasher.combine(receiveShadow)
        hasher.combine(directShadowCount)
        hasher.combine(directShadowTextureCount)
        hasher.combine(projectorCount)

        // Only when set, so configurations without them hash exactly as before.
        if points { hasher.combine(points) }
        if pointSprite != .square { hasher.combine(pointSprite) }
        if shadowAlphaMode != .opaque { hasher.combine(shadowAlphaMode) }

        if !defines.isEmpty { hasher.combine(defines) }
        if !constants.isEmpty { hasher.combine(constants) }
    }

    func getDefines() -> [ShaderDefine] {
        var results = defines

        // `HAS_<NAME>` for every attribute a shader reads through the vertex descriptor, and
        // `SATIN_BUFFER_<NAME>` for every attribute, for shaders that read its buffer themselves.
        AttributeBindings.forEachShaderName(descriptor: vertexDescriptor, bindings: attributeBindings) { name, index in
            let described = vertexDescriptor.attributes[index.rawValue]
            // The buffer the attribute is in as bound: an interleaved one shares its parent's.
            var bufferIndex = index.bufferIndex.rawValue
            if let described, described.format != .invalid {
                results.append(ShaderDefine(key: "HAS_" + name.uppercased(), value: NSString(string: "true")))
                bufferIndex = described.bufferIndex
            }
            results.append(ShaderDefine(key: "SATIN_BUFFER_" + name.uppercased(), value: NSNumber(value: bufferIndex)))
        }

        if instancing { results.append(ShaderDefine(key: "INSTANCING", value: NSString(string: "true"))) }
        if skinning { results.append(ShaderDefine(key: "SKINNING", value: NSString(string: "true"))) }
        if lighting { results.append(ShaderDefine(key: "LIGHTING", value: NSString(string: "true"))) }
        if lightCount > 0 { results.append(ShaderDefine(key: "MAX_LIGHTS", value: NSNumber(value: lightCount))) }
        if receiveShadow { results.append(ShaderDefine(key: "HAS_SHADOWS", value: NSString(string: "true"))) }
        if directShadowCount > 0 { results.append(ShaderDefine(key: "DIRECT_SHADOW_COUNT", value: NSNumber(value: directShadowCount))) }
        if directShadowTextureCount > 0 { results.append(ShaderDefine(key: "DIRECT_SHADOW_TEXTURE_COUNT", value: NSNumber(value: directShadowTextureCount))) }
        if projectorCount > 0 { results.append(ShaderDefine(key: "PROJECTOR_COUNT", value: NSNumber(value: projectorCount))) }
        if points { results.append(ShaderDefine(key: "SATIN_POINT_PRIMITIVE", value: NSString(string: "true"))) }
        switch pointSprite {
            case .square: break
            case .disc: results.append(ShaderDefine(key: "SATIN_POINT_SPRITE_DISC", value: NSString(string: "true")))
            case .texture: results.append(ShaderDefine(key: "SATIN_POINT_SPRITE_TEXTURE", value: NSString(string: "true")))
        }
        switch shadowAlphaMode {
            case .opaque: break
            case .cutoff: results.append(ShaderDefine(key: "SATIN_SHADOW_ALPHA_CUTOFF", value: NSString(string: "true")))
            case .hashed: results.append(ShaderDefine(key: "SATIN_SHADOW_ALPHA_HASHED", value: NSString(string: "true")))
        }

        return results
    }

    func getConstants() -> [String] {
        return constants
    }
}

extension RenderingConfiguration: Equatable {
    public static func == (lhs: RenderingConfiguration, rhs: RenderingConfiguration) -> Bool {
        lhs.blending == rhs.blending &&
            lhs.vertexDescriptor == rhs.vertexDescriptor &&
            lhs.attributeNamesID == rhs.attributeNamesID &&
            lhs.instancing == rhs.instancing &&
            lhs.skinning == rhs.skinning &&
            lhs.lighting == rhs.lighting &&
            lhs.lightCount == rhs.lightCount &&
            lhs.castShadow == rhs.castShadow &&
            lhs.receiveShadow == rhs.receiveShadow &&
            lhs.directShadowCount == rhs.directShadowCount &&
            lhs.directShadowTextureCount == rhs.directShadowTextureCount &&
            lhs.projectorCount == rhs.projectorCount &&
            lhs.points == rhs.points &&
            lhs.pointSprite == rhs.pointSprite &&
            lhs.shadowAlphaMode == rhs.shadowAlphaMode &&
            lhs.defines == rhs.defines &&
            lhs.constants == rhs.constants &&
            lhs.tessellationDescriptor == rhs.tessellationDescriptor
    }
}

extension RenderingConfiguration: CustomStringConvertible {
    public var description: String {
        var output = "RenderingConfiguration: \n"

        output += "\t\t \(blending.description)"

        output += "\t\t instancing: \(instancing)\n"
        output += "\t\t skinning: \(skinning)\n"
        output += "\t\t lighting: \(lighting)\n"
        output += "\t\t lightCount: \(lightCount)\n"
        output += "\t\t castShadow: \(castShadow)\n"
        output += "\t\t receiveShadow: \(receiveShadow)\n"
        output += "\t\t directShadowCount: \(directShadowCount)\n"
        output += "\t\t directShadowTextureCount: \(directShadowTextureCount)\n"
        output += "\t\t projectorCount: \(projectorCount)\n"

        output += "\t\t vertexDecriptor: \(vertexDescriptor)\n"
        if let tessellationDescriptor {
            output += "\t\t tessellationDescriptor: \(tessellationDescriptor)\n"
        }

        if !defines.isEmpty {
            output += "\t\t defines:\n"
            for (index, define) in defines.enumerated() {
                output += "\t\t\t \(index): \(define.description)"
            }
        }

        if !constants.isEmpty {
            output += "\t\t constants:\n"
            for (index, constant) in constants.enumerated() {
                output += "\t\t\t \(index): \(constant)\n"
            }
        }

        return output
    }
}
