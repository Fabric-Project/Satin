//
//  Types.h
//  Satin
//
//  Created by Reza Ali on 6/4/20.
//

#ifndef Types_h
#define Types_h

#import <stdbool.h>
#import <simd/simd.h>

#if defined(__cplusplus)
extern "C" {
#endif

typedef struct SatinVertex {
    simd_float3 position;
    simd_float3 normal;
    simd_float2 uv;
} SatinVertex;

typedef struct Bounds {
    simd_float3 min;
    simd_float3 max;
} Bounds;

typedef struct Rectangle {
    simd_float2 min;
    simd_float2 max;
} Rectangle;

typedef struct Ray {
    simd_float3 origin;
    simd_float3 direction;
} Ray;

typedef struct Polyline2D {
    int count;
    int capacity;
    simd_float2 *data;
} Polyline2D;

typedef struct Polylines2D {
    int count;
    Polyline2D *data;
} Polylines2D;

typedef struct Polyline3D {
    int count;
    int capacity;
    simd_float3 *data;
} Polyline3D;

typedef struct Polylines3D {
    int count;
    Polyline3D *data;
} Polylines3D;

typedef struct Points2D {
    int count;
    simd_float2 *data;
} Points2D;

typedef struct TriangleIndices {
    uint32_t i0;
    uint32_t i1;
    uint32_t i2;
} TriangleIndices;

typedef struct TriangleFaceMap {
    int count;
    uint32_t *data;
} TriangleFaceMap;

typedef struct TriangleData {
    int count;
    TriangleIndices *indices;
} TriangleData;

typedef struct GeometryData {
    int vertexCount;
    SatinVertex *vertexData;
    int indexCount;
    TriangleIndices *indexData;
} GeometryData;

// Extends SatinVertex with the extra per-vertex channels a stroke's
// vertex shader needs to recompute a camera-facing/resolution-independent
// offset: custom0 = (side, widthScale, cornerType, reserved), custom1 = core
// point, custom2 = neighbor point (see appendStrokeGeometryData). `color`
// is the per-point vertex color (defaults to opaque white when the caller
// supplies none), independent of that billboard bookkeeping.
typedef struct StrokeVertex {
    simd_float3 position;
    simd_float3 normal;
    simd_float2 uv;
    simd_float4 custom0;
    simd_float3 custom1;
    simd_float3 custom2;
    simd_float4 color;
} StrokeVertex;

// Reused across updates: resetStrokeGeometryData empties it and appendStrokeGeometryData adds to
// it, growing the storage only when strokes need more than the capacity it has. `scratch` is the
// tessellator's working storage, kept here for the same reason; only appendStrokeGeometryData reads it.
typedef struct StrokeGeometryData {
    int vertexCount;
    StrokeVertex *vertexData;
    int indexCount;
    TriangleIndices *indexData;
    int vertexCapacity;
    int indexCapacity;
    void *scratch;
} StrokeGeometryData;

typedef struct BVHNode {
    Bounds aabb;
    uint32_t leftFirst;
    uint32_t triCount;
} BVHNode;

typedef struct BVH {
    BVHNode *nodes;
    simd_float3 *centroids;
    simd_float3 *positions;
    TriangleIndices *triangles;
    uint32_t *triIDs;
    uint32_t nodesUsed;
    bool useSAH;
} BVH;

typedef struct VertexUniforms {
    simd_float4x4 modelMatrix;
    simd_float4x4 viewMatrix;
    simd_float4x4 modelViewMatrix;
    simd_float4x4 projectionMatrix;
    simd_float4x4 viewProjectionMatrix;
    simd_float4x4 modelViewProjectionMatrix;
    simd_float4x4 inverseModelViewProjectionMatrix;
    simd_float4x4 inverseViewMatrix;
    simd_float3x3 normalMatrix;
    simd_float4 viewport;
    simd_float3 worldCameraPosition;
    simd_float3 worldCameraViewDirection;
    simd_float4x4 previousModelMatrix;
    simd_float4x4 previousViewProjectionMatrix;
    simd_float4x4 previousModelViewProjectionMatrix;
} VertexUniforms;

Points2D createPoints2D(void);
void freePoints2D(Points2D *points);

TriangleFaceMap createTriangleFaceMap(void);
void freeTriangleFaceMap(TriangleFaceMap *map);
void appendFaceMapData(TriangleFaceMap *map, int index, int count);

TriangleData createTriangleData(void);
void freeTriangleData(TriangleData *data);

GeometryData createGeometryData(void);
void freeGeometryData(GeometryData *data);

StrokeGeometryData createStrokeGeometryData(void);
void freeStrokeGeometryData(StrokeGeometryData *data);
void resetStrokeGeometryData(StrokeGeometryData *data);

void copyVertexDataToGeometryData(SatinVertex *vertices, int count, GeometryData *destData);
void copyTriangleDataToGeometryData(TriangleData *triData, GeometryData *destData);

void createGeometryDataFromPath(simd_float2 *path, int length, GeometryData *geoData, simd_float4 pathBounds );
void createGeometryDataFromPaths(simd_float2 **paths, int *lengths, int count, GeometryData *tData, simd_float4 pathBounds);
void createGeometryDataFromPolylines(Polylines2D *polylines, GeometryData *tData);

void copyGeometryVertexData(GeometryData *dest, GeometryData *src, int start, int end);
void copyGeometryIndexData(GeometryData *dest, GeometryData *src, int start, int end);
void copyGeometryData(GeometryData *dest, GeometryData *src);
GeometryData duplicateGeometryData(GeometryData *src);

void addTrianglesToGeometryData(GeometryData *dest, TriangleIndices *triangles, int triangleCount);

void combineTriangleFaceMap(TriangleFaceMap *dest, const TriangleFaceMap *src);
void combineTriangleData(TriangleData *dest, const TriangleData *src, int offset);

void combineGeometryData(GeometryData *dest, GeometryData *src);
void combineAndOffsetGeometryData(GeometryData *dest, GeometryData *src, simd_float3 offset);
void combineAndScaleGeometryData(GeometryData *dest, GeometryData *src, simd_float3 scale);
void combineAndScaleAndOffsetGeometryData(
    GeometryData *dest, GeometryData *src, simd_float3 scale, simd_float3 offset);
void combineAndTransformGeometryData(
    GeometryData *dest, GeometryData *src, simd_float4x4 transform);

void computeNormalsOfGeometryData(GeometryData *data);
void reverseFacesOfGeometryData(GeometryData *data);

void transformVertices(SatinVertex *vertices, int vertexCount, simd_float4x4 transform);
void transformGeometryData(GeometryData *data, simd_float4x4 transform);

void deindexGeometryData(GeometryData *dest, GeometryData *src);
void unrollGeometryData(GeometryData *dest, GeometryData *src);

// Both read src's indexed triangles and fill dest, which they overwrite, with new indexed data the
// caller frees; triangles with an index past src's vertices are dropped.
// weld: src without its duplicate vertices. Vertices within 1e-5 of src's largest extent on every
// axis are in one place, and those in one place with matching normals and texture coordinates are
// one vertex, so nothing draws differently. Triangles with two corners in one place, which have no
// area, are dropped, and so are vertices no kept triangle uses. The rest keep src's order.
void weldGeometryData(GeometryData *dest, GeometryData *src);
// flatten: every triangle, in src's order, its own three vertices, with its corners' texture
// coordinates and its face normal, turned to agree with its corners' normals so it faces out however
// src is wound. Triangle i's corners are vertices 3i to 3i + 2.
void flattenGeometryData(GeometryData *dest, GeometryData *src);
// Gives vertices in one place, as weld finds them, the average of their normals, so a surface whose
// normals were computed from its triangles shades smoothly across its seams.
void smoothNormalsAtCoincidentVerticesOfGeometryData(GeometryData *data);

void combineGeometryDataAndTriangleFaceMap(
    GeometryData *destGeo, GeometryData *srcGeo, TriangleFaceMap *destMap, TriangleFaceMap *srcMap);

#if defined(__cplusplus)
}
#endif

#endif /* Types_h */
