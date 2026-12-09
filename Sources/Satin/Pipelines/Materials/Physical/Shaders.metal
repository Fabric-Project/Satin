#include "Satin/PbrConstants.metal"

#include "Library/Pbr/Pbr.metal"
#include "../../Includes/FragmentOutput.metal"

typedef struct {
#include "Chunks/PhysicalUniforms.metal"
} PhysicalUniforms;

typedef struct {
    float4 position [[position]];
    float pointSize [[point_size]];
    float3 normal;
    float2 texcoord;

#if defined(HAS_COLOR)
    float4 color;
#endif

#if defined(HAS_TANGENT)
    float3 tangent;
#endif

#if defined(HAS_BITANGENT)
    float3 bitangent;
#endif

    float3 worldPosition;
    float3 cameraPosition;
#if defined(HAS_TRANSMISSION)
    float3 thickness;
#endif

#ifdef OUTPUT_VELOCITY
    float4 currentClipPos;
    float4 previousClipPos;
#endif
} CustomVertexData;

vertex CustomVertexData physicalVertex(
    Vertex in [[stage_in]],
    // inject instancing args
    constant PhysicalUniforms &uniforms [[buffer(VertexBufferMaterialUniforms)]],
    ushort amp_id [[amplification_id]],
    constant VertexUniforms *vertexUniforms [[buffer(VertexBufferVertexUniforms)]]) {
#if defined(INSTANCING)
    const float3x3 normalMatrix = instanceUniforms[instanceID].normalMatrix;
    const float4x4 modelMatrix = instanceUniforms[instanceID].modelMatrix;
#else
    const float3x3 normalMatrix = vertexUniforms[amp_id].normalMatrix;
    const float4x4 modelMatrix = vertexUniforms[amp_id].modelMatrix;
#endif

    const float4 position = SATIN_SKIN_POSITION(in);
    const float4 worldPosition = modelMatrix * position;
    CustomVertexData out;
    out.position = vertexUniforms[amp_id].viewProjectionMatrix * worldPosition;
#if defined(HAS_TEXCOORD)
    out.texcoord = in.texcoord;
#endif
    out.normal = normalMatrix * SATIN_SKIN_NORMAL(in);

#if defined(HAS_COLOR)
    out.color = float4(in.color.rgb, 1.0);
#endif

#if defined(HAS_TANGENT)
    out.tangent = normalMatrix * SATIN_SKIN_DIRECTION(in, in.tangent);
#endif

#if defined(HAS_BITANGENT)
    out.bitangent = SATIN_SKIN_DIRECTION(in, in.bitangent);
#endif

    out.worldPosition = worldPosition.xyz;
    out.cameraPosition = vertexUniforms[amp_id].worldCameraPosition.xyz;
    out.pointSize = SATIN_POINT_SIZE(in, uniforms.pointSize);
#if defined(HAS_TRANSMISSION)
    float3 modelScale;
    modelScale.x = length(modelMatrix[0].xyz);
    modelScale.y = length(modelMatrix[1].xyz);
    modelScale.z = length(modelMatrix[2].xyz);
    out.thickness = uniforms.thickness * modelScale;
#endif

#ifdef OUTPUT_VELOCITY
    out.currentClipPos = out.position;
    out.previousClipPos = SATIN_PREVIOUS_CLIP_POSITION(in);
#endif

    return out;
}

fragment void physicalShadowFragment(
    CustomVertexData in [[stage_in]],
    // Only the maps alpha reads: `PbrTextures.metal` is included once, by the fragment below.
    texture2d<float> baseColorMap [[texture(PBRTextureBaseColor)]],
    texture2d<float> alphaMap [[texture(PBRTextureAlpha)]],
    constant PhysicalUniforms &uniforms [[buffer(FragmentBufferMaterialUniforms)]]
    SATIN_POINT_SPRITE_FRAGMENT_DATA
    SATIN_SHADOW_ALPHA_FRAGMENT_DATA) {
#include "Chunks/PbrShadowAlpha.metal"
}

fragment FragmentOutput physicalFragment(
    CustomVertexData in [[stage_in]],
// inject lighting args
#if defined(PROJECTOR_COUNT)
    constant float4x4 *projectorMatrices [[buffer(FragmentBufferProjectorMatrices)]],
    constant float4x4 *projectorTransforms [[buffer(FragmentBufferProjectorTransforms)]],
    array<texture2d<float>, PROJECTOR_COUNT> projectorTextures [[texture(FragmentTextureProjector0)]],
#endif
#if defined(DIRECT_SHADOW_COUNT) && defined(DIRECT_SHADOW_TEXTURE_COUNT)
    constant ShadowData *directShadows [[buffer(FragmentBufferDirectShadows)]],
    constant float4x4 *directShadowMatrices [[buffer(FragmentBufferDirectShadowMatrices)]],
    array<depth2d<float>, DIRECT_SHADOW_TEXTURE_COUNT> directShadowTextures [[texture(FragmentTextureDirectShadow0)]],
#endif
#include "Chunks/PbrTextures.metal"
    constant PhysicalUniforms &uniforms [[buffer(FragmentBufferMaterialUniforms)]]
    SATIN_POINT_SPRITE_FRAGMENT_DATA
    SATIN_SHADOW_ALPHA_FRAGMENT_DATA
    SATIN_ALPHA_OIT_FRAGMENT_DATA) {
    float4 outColor;

#include "Chunks/PixelInfoInit.metal"
#include "Chunks/PbrInit.metal"
#if defined(SATIN_POINT_SPRITE_ENABLED)
    {
        const float4 sprited = SATIN_POINT_SPRITE(float4(pixel.material.baseColor, pixel.material.alpha));
        pixel.material.baseColor = sprited.rgb;
        pixel.material.alpha = sprited.a;
    }
#endif
#include "Chunks/PbrAlphaCutoff.metal"

    SurfaceOutput surface;
#include "Chunks/PixelInfoSurfaceOutput.metal"

#if defined(DEFERRED_GEOMETRY)
    outColor = float4(pbrTonemap(pixel), pixel.material.alpha);
#else
#include "Chunks/PbrDirectLighting.metal"
#include "Chunks/PbrInDirectLighting.metal"
#include "Chunks/PbrTonemap.metal"
#endif

    return buildFragmentOutput(surface, half4(outColor)
#ifdef OUTPUT_VELOCITY
        , in.currentClipPos, in.previousClipPos
#endif
        SATIN_ALPHA_OIT_FORWARD_ARGS
    );
}
