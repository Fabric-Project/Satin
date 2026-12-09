// The alpha a PBR material casts its shadow with, read as its fragment reads it: its base color's
// alpha, base color map's alpha, alpha map and vertex color's alpha, shaped as a point sprite. Maps
// are averaged over each shadow texel (`satinShadowAlphaSample`).
// Included in a `<name>ShadowFragment`'s body; see `ShadowAlpha.metal`. Empty for an opaque shadow,
// whose pipeline never runs the shadow fragment.
#if defined(SATIN_SHADOW_ALPHA_CUTOFF) || defined(SATIN_SHADOW_ALPHA_HASHED)
float shadowAlpha = uniforms.baseColor.a;
#if defined(BASE_COLOR_MAP) && defined(HAS_TEXCOORD)
shadowAlpha *= satinShadowAlphaSample(baseColorMap, baseColorSampler, applyTextureTransform(in.texcoord, uniforms.baseColorTexcoordTransform)).a;
#endif
#if defined(ALPHA_MAP) && defined(HAS_TEXCOORD)
shadowAlpha *= satinShadowAlphaSample(alphaMap, alphaSampler, applyTextureTransform(in.texcoord, uniforms.alphaTexcoordTransform)).r;
#endif
#if defined(HAS_COLOR)
shadowAlpha *= in.color.a;
#endif
SATIN_SHADOW_ALPHA(SATIN_POINT_SPRITE(float4(1.0, 1.0, 1.0, shadowAlpha)).a, in.position);
#endif
