//
//  Injections.swift
//  Satin
//
//  Created by Reza Ali on 3/3/23.
//

import Foundation
import Metal

public func injectComputeConstants(source: inout String) {
    source = source.replacingOccurrences(of: "// inject compute constants\n", with: (ComputeConstantsSource.get() ?? "\n") + "\n")
}

public func injectMeshConstants(source: inout String) {
    source = source.replacingOccurrences(of: "// inject mesh constants\n", with: (MeshConstantsSource.get() ?? "\n") + "\n")
}

public func injectVertexConstants(source: inout String) {
    source = source.replacingOccurrences(of: "// inject vertex constants\n", with: (VertexConstantsSource.get() ?? "\n") + "\n")
}

public func injectFragmentConstants(source: inout String) {
    source = source.replacingOccurrences(of: "// inject fragment constants\n", with: (FragmentConstantsSource.get() ?? "\n") + "\n")
}

public func injectPBRConstants(source: inout String) {
    source = source.replacingOccurrences(of: "// inject pbr constants\n", with: (PBRConstantsSource.get() ?? "\n") + "\n")
}

// MARK: - Constants

public func injectConstants(source: inout String, constants: [String]) {
    var injection = ""
    for constant in constants {
        injection += constant + "\n"
    }
    source = source.replacingOccurrences(of: "// inject constants\n", with: injection.isEmpty ? "\n" : injection + "\n")
}

// MARK: - Defines

public func injectDefines(source: inout String, defines: [ShaderDefine]) {
    var injection = ""
    for define in defines {
        injection += define.description
    }
    for define in ShaderDefine.defaultDefines {
        injection += define.description
    }
    source = source.replacingOccurrences(of: "// inject defines\n", with: injection.isEmpty ? "\n" : injection + "\n")
}

// MARK: - Vertex, VertexData, VertexUniforms, Vertex Shader

/// The `Vertex` struct a shader reads with `[[stage_in]]`: one field per attribute the vertex
/// descriptor describes, named after the attribute (`in.normal`, `in.size`, `in.trailAge`), at the
/// slot its binding gave it. A custom name that isn't a shader identifier gets no field.
public func injectVertex(source: inout String, vertexDescriptor: MTLVertexDescriptor,
                         attributeBindings: ContiguousArray<AttributeBinding> = []) {
    var vertexSource: String?
    // Satin's own layout under canonical names reads the shared struct, as it always has.
    if vertexDescriptor == SatinVertexDescriptor(), !attributeBindings.contains(where: { $0.key.standardIndex == nil }) {
        vertexSource = VertexSource.get()
    } else {
        var structMembers: [String] = []
        AttributeBindings.forEachShaderName(descriptor: vertexDescriptor, bindings: attributeBindings) { name, index in
            guard let dataType = vertexDescriptor.attributes[index.rawValue].format.dataType else { return }
            structMembers.append("\t\(dataType) \(name) [[attribute(\(index.rawValue))]];")
        }

        if !structMembers.isEmpty {
            var generatedVertexSource = "typedef struct {\n"
            generatedVertexSource += structMembers.joined(separator: "\n")
            generatedVertexSource += "\n} Vertex;\n"
            vertexSource = generatedVertexSource
        }
    }

    source = source.replacingOccurrences(of: "// inject vertex\n", with: (vertexSource ?? "\n") + "\n")
}

public func injectVertexData(source: inout String) {
    source = source.replacingOccurrences(of: "// inject vertex data\n", with: (VertexDataSource.get() ?? "\n") + "\n")
}

public func injectVertexUniforms(source: inout String) {
    source = source.replacingOccurrences(of: "// inject vertex uniforms\n", with: (VertexUniformsSource.get() ?? "\n") + "\n")
}

public func injectPassThroughVertex(label: String, source: inout String) {
    let vertexFunctionName = label.camelCase + "Vertex"
    if !source.contains(vertexFunctionName),
       let passThroughVertexSource = PassThroughVertexPipelineSource.get()
    {
        let vertexSource = passThroughVertexSource.replacingOccurrences(of: "satinVertex", with: vertexFunctionName)
        source = source.replacingOccurrences(of: "// inject vertex shader\n", with: vertexSource + "\n")
    } else {
        source = source.replacingOccurrences(of: "// inject vertex shader\n", with: "\n")
    }
}

// MARK: - Instancing

public func injectInstanceMatrixUniforms(source: inout String) {
    source = source.replacingOccurrences(of: "// inject instance matrix uniforms\n", with: InstanceMatrixUniformsSource.get() ?? "\n")
}

/// Adds the joint palette argument at the instancing marker, leaving the marker for
/// `injectInstancingArgs`, so skinning and instancing combine. Run before it.
public func injectSkinningArgs(source: inout String, skinning: Bool) {
    guard skinning else { return }
    let injection = "\tconstant SkinJoint *skinJoints [[buffer(VertexBufferJointMatrices)]],\n"
    source = source.replacingOccurrences(of: "// inject instancing args\n", with: injection + "// inject instancing args\n")
}

public func injectInstancingArgs(source: inout String, instancing: Bool) {
    let injection =
        """
        \tuint instanceID [[instance_id]],
        \tconst device InstanceMatrixUniforms *instanceUniforms [[buffer(VertexBufferInstanceMatrixUniforms)]],\n
        """
    source = source.replacingOccurrences(of: "// inject instancing args\n", with: instancing ? injection : "")
}

// MARK: - Lights

public func injectLighting(source: inout String, lighting: Bool) {
    source = source.replacingOccurrences(of: "// inject lighting\n", with: lighting ? (LightingSource.get() ?? "\n") : "\n")
}

public func injectLightingArgs(source: inout String, lighting: Bool) {
    let injection = "\tconstant LightData *lights [[buffer(FragmentBufferLighting)]],\n"
    source = source.replacingOccurrences(of: "// inject lighting args\n", with: lighting ? injection : "")
}

public func injectDirectShadowArgs(source: inout String, directShadowCount: Int, directShadowTextureCount: Int) {
    var injection = ""
    if directShadowCount > 0 && directShadowTextureCount > 0 {
        injection += "\tconstant ShadowData *directShadows [[buffer(FragmentBufferDirectShadows)]],\n"
        injection += "\tconstant float4x4 *directShadowMatrices [[buffer(FragmentBufferDirectShadowMatrices)]],\n"
        injection += "\tarray<depth2d<float>, DIRECT_SHADOW_TEXTURE_COUNT> directShadowTextures [[texture(FragmentTextureDirectShadow0)]],\n"
    }
    source = source.replacingOccurrences(of: "// inject direct shadow args\n", with: injection)
}

public func injectPassThroughShadowVertex(label: String, source: inout String) {
    let shadowFunctionName = label.camelCase + "ShadowVertex"
    if !source.contains(shadowFunctionName),
       let passThroughShadowSource = PassThroughShadowPipelineSource.get()
    {
        let shadowSource = passThroughShadowSource.replacingOccurrences(of: "satinShadowVertex", with: shadowFunctionName)
        source = source.replacingOccurrences(of: "// inject shadow shader\n", with: shadowSource + "\n")
    } else {
        source = source.replacingOccurrences(of: "// inject shadow shader\n", with: "\n")
    }
}
