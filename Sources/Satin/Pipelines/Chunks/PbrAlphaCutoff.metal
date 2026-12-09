// A PBR material's alpha cutoff as it draws, on the same alpha its shadow casts with: the
// material's alpha, point sprite applied, and its base color map's alpha. Included after
// `PixelInfoInit.metal` and the point sprite; see `ShadowAlpha.metal`.
#if defined(BASE_COLOR_MAP) && defined(HAS_TEXCOORD)
SATIN_ALPHA_CUTOFF(pixel.material.alpha * baseColorAlpha);
#else
SATIN_ALPHA_CUTOFF(pixel.material.alpha);
#endif
