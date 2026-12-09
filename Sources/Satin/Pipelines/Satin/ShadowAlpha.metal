// Shadow alpha: how a material's alpha shapes the shadow it casts (`Material.shadowAlpha`).
//
// A material opts in with:
// 1. A shadow fragment named after its fragment function (`fooFragment` gives
//    `fooShadowFragment`), taking its own vertex data, ending its arguments with
//    `SATIN_POINT_SPRITE_FRAGMENT_DATA SATIN_SHADOW_ALPHA_FRAGMENT_DATA`, returning void, and
//    calling `SATIN_SHADOW_ALPHA(alpha, in.position)` with its alpha, point sprite applied.
// 2. In its fragment function, `SATIN_SHADOW_ALPHA_FRAGMENT_DATA` after
//    `SATIN_POINT_SPRITE_FRAGMENT_DATA` (before `SATIN_ALPHA_OIT_FRAGMENT_DATA`), and
//    `SATIN_ALPHA_CUTOFF(alpha);` on the alpha it draws, so a cutoff cuts what is seen as it cuts
//    the shadow.
//
// Both expand to nothing for an opaque shadow, so materials that don't use it pay nothing, and
// the shadow pass draws depth only. A shadow map holds depth alone, so each pixel casts or doesn't:
// a cutoff discards below its value, and hashed alpha discards each pixel with a chance of one
// less its alpha, so filtered shadows of translucent things come out partial.

typedef struct {
    float cutoff;
} ShadowAlphaUniforms;

#if defined(SATIN_SHADOW_ALPHA_CUTOFF)
#define SATIN_SHADOW_ALPHA_FRAGMENT_DATA , constant ShadowAlphaUniforms &satinShadowAlpha [[buffer(FragmentBufferShadowAlpha)]]
#define SATIN_ALPHA_CUTOFF(alpha) satinShadowAlphaCutoff(float(alpha), satinShadowAlpha)
#define SATIN_SHADOW_ALPHA(alpha, position) satinShadowAlphaCutoff(float(alpha), satinShadowAlpha)
#elif defined(SATIN_SHADOW_ALPHA_HASHED)
#define SATIN_SHADOW_ALPHA_FRAGMENT_DATA
#define SATIN_ALPHA_CUTOFF(alpha)
#define SATIN_SHADOW_ALPHA(alpha, position) satinShadowAlphaHashed(float(alpha), (position))
#else
#define SATIN_SHADOW_ALPHA_FRAGMENT_DATA
#define SATIN_ALPHA_CUTOFF(alpha)
#define SATIN_SHADOW_ALPHA(alpha, position)
#endif

// A texture's average over the patch of it one shadow-map texel covers, for a shadow fragment's
// alpha: a 4×4 grid spread by how the texture coordinates change across the texel, each sample
// filtered over its own quarter. A shadow texel covers far more of a texture than a screen pixel
// does, and one sample at its center would catch detail finer than the texel or miss it at
// random, so a cutoff would leave scattered holes and a hash would add noise to them.
#if defined(SATIN_SHADOW_ALPHA_CUTOFF) || defined(SATIN_SHADOW_ALPHA_HASHED)
inline float4 satinShadowAlphaSample(texture2d<float> texture, sampler textureSampler, float2 uv) {
    const float2 acrossX = dfdx(uv);
    const float2 acrossY = dfdy(uv);
    const gradient2d quarter = gradient2d(acrossX * 0.25, acrossY * 0.25);
    float4 sum = float4(0.0);
    for (int y = 0; y < 4; y++) {
        for (int x = 0; x < 4; x++) {
            const float2 offset = (float2(float(x), float(y)) + 0.5) * 0.25 - 0.5;
            sum += texture.sample(textureSampler, uv + acrossX * offset.x + acrossY * offset.y, quarter);
        }
    }
    return sum * (1.0 / 16.0);
}
#else
// An opaque shadow never runs a shadow fragment: one sample, and no derivatives outside one.
inline float4 satinShadowAlphaSample(texture2d<float> texture, sampler textureSampler, float2 uv) {
    return texture.sample(textureSampler, uv);
}
#endif

#if defined(SATIN_SHADOW_ALPHA_CUTOFF)
inline void satinShadowAlphaCutoff(float alpha, constant ShadowAlphaUniforms &shadowAlpha) {
    if (alpha < shadowAlpha.cutoff) { discard_fragment(); }
}
#endif

#if defined(SATIN_SHADOW_ALPHA_HASHED)
// A uniform value in [0, 1) for the pixel at `position`, its depth included, so overlapping
// translucent layers keep pixels independently and together block more light than either.
inline float satinShadowAlphaHash(float4 position) {
    uint3 value = uint3(uint2(position.xy), as_type<uint>(position.z));
    value = value * 1664525u + 1013904223u;
    value.x += value.y * value.z;
    value.y += value.z * value.x;
    value.z += value.x * value.y;
    value ^= value >> 16u;
    value.x += value.y * value.z;
    return float(value.x) * (1.0 / 4294967296.0);
}

inline void satinShadowAlphaHashed(float alpha, float4 position) {
    if (alpha <= satinShadowAlphaHash(position)) { discard_fragment(); }
}
#endif
