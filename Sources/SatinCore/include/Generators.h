//
//  Generators.h
//  Satin
//
//  Created by Reza Ali on 6/5/20.
//

#ifndef Generators_h
#define Generators_h

#import <stdio.h>

#pragma clang diagnostic push
#pragma clang diagnostic ignored "-Wquoted-include-in-framework-header"
#include "Types.h"
#pragma clang diagnostic pop

#if defined(__cplusplus)
extern "C" {
#endif

GeometryData generateLineGeometryData(void);

GeometryData generateBoxGeometryData(
    float width,
    float height,
    float depth,
    float centerX,
    float centerY,
    float centerZ,
    int widthResolution,
    int heightResolution,
    int depthResolution);

GeometryData generateCapsuleGeometryData(
    float radius,
    float height,
    int angularResolution,
    int radialResolution,
    int verticalResolution,
    int axis);

GeometryData generateConeGeometryData(
    float radius,
    float height,
    int angularResolution,
    int radialResolution,
    int verticalResolution);

GeometryData generateCylinderGeometryData(
    float radius,
    float height,
    int angularResolution,
    int radialResolution,
    int verticalResolution);

GeometryData generateCycloramaGeometryData(
    float width,
    float length,
    float depth,
    float radius,
    int widthResolution,
    int lengthResolution,
    int depthResolution,
    int angularResolution);

GeometryData generatePlaneGeometryData(
    float width, float height, int widthResolution, int heightResolution, int plane, bool centered);

GeometryData generateArcGeometryData(
    float innerRadius,
    float outerRadius,
    float startAngle,
    float endAngle,
    int angularResolution,
    int radialResolution);

GeometryData generateTorusGeometryData(
    float minorRadius, float majorRadius, int minorResolution, int majorResolution);

GeometryData generateSkyboxGeometryData(float size);

GeometryData generateUVDiskGeometryData(float innerRadius, float outerRadius);

GeometryData generateCircleGeometryData(float radius, int angularResolution, int radialResolution, bool radialUVs);

GeometryData generateTriangleGeometryData(float size);

GeometryData generateQuadGeometryData(float size);

GeometryData
generateSphereGeometryData(float radius, int angularResolution, int verticalResolution);

GeometryData generateIcoSphereGeometryData(float radius, int res);

GeometryData generateOctaSphereGeometryData(float radius, int res);

GeometryData
generateSquircleGeometryData(float size, float p, int angularResolution, int radialResolution);

GeometryData generateRoundedRectGeometryData(
    float width,
    float height,
    float radius,
    int angularResolution,
    int edgeXResolution,
    int edgeYResolution,
    int radialResolution,
    bool radialUVs);

GeometryData generateExtrudedRoundedRectGeometryData(
    float width,
    float height,
    float depth,
    float radius,
    int angularResolution,
    int edgeXResolution,
    int edgeYResolution,
    int edgeZResolution,
    int radialResolution,
    bool radialUVs);

GeometryData generateTubeGeometryData(
    float radius,
    float height,
    float startAngle,
    float endAngle,
    int angularResolution,
    int verticalResolution);

GeometryData
generateRoundedBoxGeometryData(float width, float height, float depth, float radius, int res);

// joinStyle: 0 = miter, 1 = bevel, 2 = round; others draw a bevel. capStyle: 0 = butt,
// 1 = square, 2 = round; others draw round (capStyle is ignored when closed). pointWidthScales (multiples of width) and
// pointColors are optional per point (pass NULL/0 for 1 and opaque white), as are pointUps, the way
// each point's ribbon faces (NULL/0 for `up`; each segment twists from its first point's facing to its next's); each is
// indexed against the caller's original, pre-dedupe point array, carried along when
// consecutive duplicate points are collapsed, and its last value pads out any points
// beyond its count. Appends one stroke to `result`, after any it already holds, reusing its storage
// and growing it only when needed. A stroke of one distinct point adds a disc when its cap is
// round and nothing otherwise; a stroke with no points or no width adds nothing. The caller owns `result`, empties it with resetStrokeGeometryData and releases it with
// freeStrokeGeometryData.
void appendStrokeGeometryData(
    StrokeGeometryData *result,
    const simd_float3 *points,
    int pointCount,
    bool closed,
    float width,
    int joinStyle,
    int capStyle,
    float miterLimit,
    simd_float3 up,
    int roundResolution,
    const float *pointWidthScales,
    int pointWidthScaleCount,
    const simd_float4 *pointColors,
    int pointColorCount,
    const simd_float3 *pointUps,
    int pointUpCount);

#if defined(__cplusplus)
}
#endif

#endif /* Generators_h */
