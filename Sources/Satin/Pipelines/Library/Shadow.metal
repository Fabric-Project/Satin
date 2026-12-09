// Shadow filter disks: offsets in a unit disk, evenly spread by the golden angle, and a weight
// falling toward the rim, as (x, y, weight). Fixed, so every pixel samples the same pattern with no
// noise to shimmer, and constant, so nothing is computed per sample.
constant float3 shadowDisk8[8] = {
    float3(0.250000, 0.000000, 0.882497), float3(-0.319290, 0.292496, 0.687289),
    float3(0.048872, -0.556877, 0.535261), float3(0.402444, 0.524918, 0.416862),
    float3(-0.738535, -0.130636, 0.324652), float3(0.699605, -0.445031, 0.252840),
    float3(-0.234004, 0.870484, 0.196912), float3(-0.446271, -0.859268, 0.153355),
};
constant float3 shadowDisk16[16] = {
    float3(0.176777, 0.000000, 0.939413), float3(-0.225772, 0.206826, 0.829029),
    float3(0.034558, -0.393771, 0.731616), float3(0.284571, 0.371173, 0.645649),
    float3(-0.522223, -0.092374, 0.569783), float3(0.494695, -0.314685, 0.502832),
    float3(-0.165466, 0.615525, 0.443747), float3(-0.315561, -0.607594, 0.391606),
    float3(0.684642, 0.250030, 0.345591), float3(-0.712256, 0.294009, 0.304983),
    float3(0.343355, -0.733729, 0.269146), float3(0.253730, 0.808932, 0.237521),
    float3(-0.764746, -0.443186, 0.209611), float3(0.897134, -0.197232, 0.184981),
    float3(-0.547507, 0.778772, 0.163246), float3(-0.126487, -0.976090, 0.144064),
};
constant float3 shadowDisk32[32] = {
    float3(0.125000, 0.000000, 0.969233), float3(-0.159645, 0.146248, 0.910510),
    float3(0.024436, -0.278438, 0.855345), float3(0.201222, 0.262459, 0.803523),
    float3(-0.369268, -0.065318, 0.754840), float3(0.349802, -0.222516, 0.709106),
    float3(-0.117002, 0.435242, 0.666144), float3(-0.223136, -0.429634, 0.625784),
    float3(0.484115, 0.176798, 0.587870), float3(-0.503641, 0.207896, 0.552252),
    float3(0.242788, -0.518824, 0.518793), float3(0.179414, 0.572001, 0.487361),
    float3(-0.540757, -0.313380, 0.457833), float3(0.634370, -0.139464, 0.430095),
    float3(-0.387146, 0.550675, 0.404037), float3(-0.089440, -0.690200, 0.379557),
    float3(0.549072, 0.462758, 0.356561), float3(-0.738878, 0.030555, 0.334958),
    float3(0.538955, -0.536332, 0.314664), float3(-0.036058, 0.779792, 0.295599),
    float3(-0.512818, -0.614527, 0.277690), float3(0.812360, 0.109302, 0.260866),
    float3(-0.688311, 0.478909, 0.245061), float3(0.188086, -0.836061, 0.230213),
    float3(0.435033, 0.759191, 0.216265), float3(-0.850448, -0.271316, 0.203162),
    float3(0.826102, -0.381680, 0.190853), float3(-0.357888, 0.855156, 0.179290),
    float3(-0.319407, -0.888034, 0.168427), float3(0.849909, 0.446688, 0.158223),
    float3(-0.944035, 0.248844, 0.148637), float3(0.536596, -0.834530, 0.139631),
};

// A disk of `count` gathers `radius` texels wide. Each gather compares the 2×2 texels around its
// point at once, so 32 of them cover a disk about six texels across without gaps.
inline float shadowDiskFilter(depth2d<float> shadowTex, sampler shadowSampler, float3 shadowCoord, float2 texelSize,
                              float radius, constant float3 *disk, int count) {
    float shadow = 0.0;
    float weights = 0.0;
    for (int index = 0; index < count; index++) {
        const float2 offset = disk[index].xy * radius * texelSize;
        const float4 lit = shadowTex.gather_compare(shadowSampler, shadowCoord.xy + offset, shadowCoord.z);
        shadow += disk[index].z * dot(lit, float4(0.25));
        weights += disk[index].z;
    }
    return shadow / weights;
}

float calculateShadow(
    float4 shadowCoord, depth2d<float> shadowTex, ShadowData data, sampler shadowSampler) {
    shadowCoord.xyz /= shadowCoord.w;

    // SDF Box Calculation to see if we are within the shadow frustrum
    const float3 v = abs(shadowCoord.xyz) - 1.0;
    const float inFrustum = step(max(max(v.x, v.y), v.z), 0.0);

    shadowCoord.y *= -1.0;
    shadowCoord.xy = 0.5 + shadowCoord.xy * 0.5;

    shadowCoord.z += data.parameters.y;
    const float radius = max(data.parameters.w, 0.0);
    const float2 texelSize = 1.0 / float2(shadowTex.get_width(), shadowTex.get_height());

    // Radius 0 is one sample that compares four texels and blends them: a one-texel soft edge.
    // Wider, a disk of gathers sized to cover it, weighted toward its center, so edges soften round
    // and smooth and a stray lit texel fades into a faint blur instead of a hard square.
    float shadow;
    if (radius <= 0.0) {
        shadow = shadowTex.sample_compare(shadowSampler, shadowCoord.xy, shadowCoord.z);
    } else if (radius <= 1.5) {
        shadow = shadowDiskFilter(shadowTex, shadowSampler, shadowCoord.xyz, texelSize, radius, shadowDisk8, 8);
    } else if (radius <= 3.0) {
        shadow = shadowDiskFilter(shadowTex, shadowSampler, shadowCoord.xyz, texelSize, radius, shadowDisk16, 16);
    } else {
        shadow = shadowDiskFilter(shadowTex, shadowSampler, shadowCoord.xyz, texelSize, radius, shadowDisk32, 32);
    }

    return clamp(mix(1.0, shadow, data.parameters.x * inFrustum), 0.0, 1.0);
}
