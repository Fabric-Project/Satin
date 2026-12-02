inline int getLightShadowIndex(const LightData light) {
    return int(light.shadowInfo.x);
}

inline int getLightProjectorIndex(const LightData light) {
    return int(light.shadowInfo.y);
}

inline int getLightProjectorMode(const LightData light) {
    return int(light.shadowInfo.z);
}

inline float3 projectorIdentity() {
    return float3(1.0);
}

inline float shadowIdentity() {
    return 1.0;
}

inline float shadowFrustum(float4 shadowCoord) {
    shadowCoord.xyz /= shadowCoord.w;
    const float3 v = abs(shadowCoord.xyz) - 1.0;
    return step(max(max(v.x, v.y), v.z), 0.0);
}

inline int getPointShadowFace(float3 direction) {
    const float3 absoluteDirection = abs(direction);
    if (absoluteDirection.x >= absoluteDirection.y && absoluteDirection.x >= absoluteDirection.z) {
        return direction.x >= 0.0 ? 0 : 1;
    }

    if (absoluteDirection.y >= absoluteDirection.x && absoluteDirection.y >= absoluteDirection.z) {
        return direction.y >= 0.0 ? 2 : 3;
    }

    return direction.z >= 0.0 ? 4 : 5;
}

#if defined(PROJECTOR_COUNT)
inline float3 calculateProjectorContribution(
    const LightData light,
    float3 worldPosition,
    constant float4x4 *projectorMatrices,
    constant float4x4 *projectorTransforms,
    array<texture2d<float>, PROJECTOR_COUNT> projectorTextures
) {
    const int projectorIndex = getLightProjectorIndex(light);
    if (projectorIndex < 0 || projectorIndex >= PROJECTOR_COUNT) {
        return projectorIdentity();
    }

    constexpr sampler projectorSampler(coord::normalized, address::clamp_to_zero, filter::linear);

    float4 projectorCoord = projectorMatrices[projectorIndex] * float4(worldPosition, 1.0);
    if (shadowFrustum(projectorCoord) == 0.0) {
        return projectorIdentity();
    }

    projectorCoord.xyz /= projectorCoord.w;
    float2 uv = 0.5 + float2(projectorCoord.x, -projectorCoord.y) * 0.5;
    const float4 transformedUV = projectorTransforms[projectorIndex] * float4(uv, 0.0, 1.0);
    uv = transformedUV.xy;

    if (any(uv < 0.0) || any(uv > 1.0)) {
        return projectorIdentity();
    }

    const float4 sample = projectorTextures[projectorIndex].sample(projectorSampler, uv);
    const int projectorMode = getLightProjectorMode(light);
    if (projectorMode == 2) {
        return sample.rgb;
    }

    const float mask = max(sample.a, dot(sample.rgb, float3(0.2126, 0.7152, 0.0722)));
    return float3(mask);
}
#endif

#if defined(DIRECT_SHADOW_COUNT) && defined(DIRECT_SHADOW_TEXTURE_COUNT)
// How wide one texel of a shadow map is in world units at `worldPosition`: the map's width
// across its clip space, scaled by depth for a perspective map.
inline float shadowTexelWorldSize(float4x4 shadowMatrix, float3 worldPosition, float textureWidth) {
    const float4 clip = shadowMatrix * float4(worldPosition, 1.0);
    const float3 clipXPerWorld = float3(shadowMatrix[0].x, shadowMatrix[1].x, shadowMatrix[2].x);
    return 2.0 * abs(clip.w) / max(length(clipXPerWorld) * textureWidth, 1e-6);
}

// The point a surface reads its shadow at: moved along its normal by the shadow's normal bias, plus
// a texel and the filter's reach in texels, so the filter's farthest samples still fall in front of
// the surface's own depth on slopes, instead of the surface shadowing itself in speckles.
inline float3 shadowReceiverPosition(float4x4 shadowMatrix, float textureWidth, ShadowData shadow,
                                     float3 worldPosition, float3 surfaceNormal) {
    const float normalLength = length(surfaceNormal);
    const float3 normal = normalLength > 1e-6 ? surfaceNormal / normalLength : float3(0.0);
    const float filterReach = max(shadow.parameters.w, 0.0) + 1.0;
    const float texelOffset = shadowTexelWorldSize(shadowMatrix, worldPosition, textureWidth) * filterReach;
    return worldPosition + normal * (shadow.parameters.z + texelOffset);
}

inline float calculateDirectShadow(
    const LightData light,
    constant ShadowData *shadowData,
    constant float4x4 *shadowMatrices,
    array<depth2d<float>, DIRECT_SHADOW_TEXTURE_COUNT> shadowTextures,
    float3 worldPosition,
    float3 surfaceNormal
) {
    const int shadowIndex = getLightShadowIndex(light);
    if (shadowIndex < 0 || shadowIndex >= DIRECT_SHADOW_COUNT) {
        return shadowIdentity();
    }

    const ShadowData shadow = shadowData[shadowIndex];
    int matrixIndex = int(shadow.indices.y);
    int textureIndex = int(shadow.indices.x);
    const int viewCount = int(shadow.indices.z);

    constexpr sampler shadowSampler(coord::normalized, address::clamp_to_edge, filter::linear, compare_func::greater_equal);

    if (viewCount > 1) {
        const int faceIndex = getPointShadowFace(worldPosition + surfaceNormal * shadow.parameters.z - light.position.xyz);
        matrixIndex += faceIndex;
        textureIndex += faceIndex;
        if (matrixIndex >= DIRECT_SHADOW_TEXTURE_COUNT || textureIndex >= DIRECT_SHADOW_TEXTURE_COUNT) {
            return shadowIdentity();
        }
    }

    const float4x4 shadowMatrix = shadowMatrices[matrixIndex];
    const float3 receiver = shadowReceiverPosition(shadowMatrix, float(shadowTextures[textureIndex].get_width()), shadow,
                                                   worldPosition, surfaceNormal);
    return calculateShadow(shadowMatrix * float4(receiver, 1.0), shadowTextures[textureIndex], shadow, shadowSampler);
}
#endif
