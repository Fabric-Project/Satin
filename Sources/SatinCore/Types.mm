//
//  Types.c
//  Satin
//
//  Created by Reza Ali on 7/5/20.
//

#include <malloc/_malloc.h>
#include <string.h>
#include <cmath>
#include <vector>

#include "Bounds.h"
#include "Geometry.h"
#include "Types.h"
#include <Accelerate/Accelerate.h>

Points2D createPoints2D(void) { return (Points2D) { .count = 0, .data = NULL }; }

void freePoints2D(Points2D *points) {
    if (points->count > 0 && points->data != NULL) {
        free(points->data);
        points->count = 0;
        points->data = NULL;
    }
}

TriangleFaceMap createTriangleFaceMap() { return (TriangleFaceMap) { .count = 0, .data = NULL }; }

void appendFaceMapData(TriangleFaceMap *dest, int index, int count) {
    if (dest->count > 0) {
        int totalCount = dest->count + count;
        size_t newSize = sizeof(uint32_t) * totalCount;

        dest->data = (uint32_t *)realloc(dest->data, newSize);
        for (int i = dest->count; i < totalCount; i++) {
            dest->data[i] = index;
        }

        dest->count = totalCount;
    } else {
        size_t newSize = sizeof(uint32_t) * count;
        dest->data = (uint32_t *)malloc(newSize);

        for (int i = 0; i < count; i++) {
            dest->data[i] = index;
        }

        dest->count = count;
    }
}

void freeTriangleFaceMap(TriangleFaceMap *map) {
    if (map->count > 0 && map->data != NULL) {
        free(map->data);
        map->count = 0;
        map->data = NULL;
    }
}

TriangleData createTriangleData(void) { return (TriangleData) { .count = 0, .indices = NULL }; }

void freeTriangleData(TriangleData *data) {
    if (data->count > 0 && data->indices != NULL) {
        free(data->indices);
        data->count = 0;
        data->indices = NULL;
    }
}

GeometryData createGeometryData() {
    return (
        GeometryData) { .vertexCount = 0, .vertexData = NULL, .indexCount = 0, .indexData = NULL };
}

void freeGeometryData(GeometryData *data) {
    if (data->vertexCount > 0 && data->vertexData != NULL) {
        free(data->vertexData);
        data->vertexCount = 0;
        data->vertexData = NULL;
    }

    if (data->indexCount > 0 && data->indexData != NULL) {
        free(data->indexData);
        data->indexCount = 0;
        data->indexData = NULL;
    }
}

void combineVertexGeometryData(GeometryData *dest, GeometryData *src) {
    if (src->vertexCount > 0) {
        if (dest->vertexCount > 0) {
            int totalCount = src->vertexCount + dest->vertexCount;
            dest->vertexData =
                (SatinVertex *)realloc(dest->vertexData, totalCount * sizeof(SatinVertex));
            memcpy(
                dest->vertexData + dest->vertexCount,
                src->vertexData,
                src->vertexCount * sizeof(SatinVertex));
            dest->vertexCount += src->vertexCount;
        } else {
            dest->vertexData = (SatinVertex *)malloc(src->vertexCount * sizeof(SatinVertex));
            memcpy(dest->vertexData, src->vertexData, src->vertexCount * sizeof(SatinVertex));
            dest->vertexCount = src->vertexCount;
        }
    }
}

void combineIndexGeometryData(
    GeometryData *dest, GeometryData *src, int destPreCombineVertexCount) {
    if (src->indexCount > 0) {
        if (dest->indexCount > 0) {
            int totalCount = src->indexCount + dest->indexCount;
            dest->indexData =
                (TriangleIndices *)realloc(dest->indexData, totalCount * sizeof(TriangleIndices));
            memcpy(
                dest->indexData + dest->indexCount,
                src->indexData,
                src->indexCount * sizeof(TriangleIndices));
            if (destPreCombineVertexCount > 0) {
                for (int i = dest->indexCount; i < totalCount; i++) {
                    dest->indexData[i].i0 += destPreCombineVertexCount;
                    dest->indexData[i].i1 += destPreCombineVertexCount;
                    dest->indexData[i].i2 += destPreCombineVertexCount;
                }
            }
            dest->indexCount += src->indexCount;
        } else {
            dest->indexData = (TriangleIndices *)malloc(sizeof(TriangleIndices) * src->indexCount);
            memcpy(dest->indexData, src->indexData, sizeof(TriangleIndices) * src->indexCount);
            dest->indexCount = src->indexCount;
        }
    }
}

void copyVertexDataToGeometryData(SatinVertex *vertices, int count, GeometryData *destData) {
    GeometryData srcData = createGeometryData();
    srcData.vertexData = vertices;
    srcData.vertexCount = count;

    combineVertexGeometryData(destData, &srcData);
}

void copyTriangleDataToGeometryData(TriangleData *triData, GeometryData *destData) {
    GeometryData srcData = createGeometryData();
    srcData.indexData = triData->indices;
    srcData.indexCount = triData->count;

    combineIndexGeometryData(destData, &srcData, destData->vertexCount);
}

void createGeometryDataFromPaths(
    simd_float2 **paths, int *lengths, int count, GeometryData *geoData, simd_float4 pathBounds ) {
    int vertexCount = 0;
    for (int i = 0; i < count; i++) {
        vertexCount += lengths[i];
    }

    geoData->vertexCount = vertexCount;
    geoData->vertexData = (SatinVertex *)malloc(sizeof(SatinVertex) * geoData->vertexCount);

    int index = 0;
    for (int i = 0; i < count; i++) {
        const int pathLength = lengths[i];
        const simd_float2 *subpath = paths[i];
        for (int j = 0; j < pathLength; j++) {
            const simd_float2 &pt = subpath[j];
            
            geoData->vertexData[index++] =
            (SatinVertex) { .position = simd_make_float3(pt.x, pt.y, 0.0),
                    .normal = simd_make_float3(0.0, 0.0, 1.0),
                    .uv = simd_make_float2((pt.x - pathBounds[0])/(pathBounds[2] - pathBounds[0]),
                                           (pathBounds[3] - pt.y)/(pathBounds[3] - pathBounds[1]) )};
//                                                       (float)pt.x / (float)pathLength ,
//                                                       (float)pt.y / (float)pathLength ) };
//                                .uv = simd_make_float2((float)j / (float)pathLength, 0.0) };
        }
    }
}

void createGeometryDataFromPath( simd_float2 *path, int length, GeometryData *geoData, simd_float4 pathBounds ) {
    
    geoData->vertexCount = length;
    geoData->vertexData = (SatinVertex *)malloc(sizeof(SatinVertex) * geoData->vertexCount);
    
    for (int j = 0; j < length; j++) {
        const simd_float2 &pt = path[j];
        
        geoData->vertexData[j] = (SatinVertex) {
            .position = simd_make_float3(pt.x, pt.y, 0.0),
                .normal = simd_make_float3(0.0, 0.0, 1.0),
                .uv = simd_make_float2((pt.x - pathBounds[0])/(pathBounds[2] - pathBounds[0]),
                                       (pathBounds[3] - pt.y)/(pathBounds[3] - pathBounds[1]) )};
        //                                                       (float)pt.x / (float)pathLength ,
        //                                                       (float)pt.y / (float)pathLength ) };
        //                                .uv = simd_make_float2((float)j / (float)pathLength, 0.0) };
    }
}


void createGeometryDataFromPolylines(Polylines2D *polylines, GeometryData *geoData) {
    int vertexCount = 0;
    for (int i = 0; i < polylines->count; i++) {
        vertexCount += polylines->data[i].count;
    }

    geoData->vertexCount = vertexCount;
    geoData->vertexData = (SatinVertex *)malloc(sizeof(SatinVertex) * geoData->vertexCount);

    int index = 0;
    for (int i = 0; i < polylines->count; i++) {
        const Polyline2D *polyline = &polylines->data[i];
        const int pathLength = polyline->count;
        const simd_float2 *subpath = polyline->data;
        for (int j = 0; j < pathLength; j++) {
            const simd_float2 &pt = subpath[j];
            geoData->vertexData[index++] =
                (SatinVertex) { .position = simd_make_float3(pt.x, pt.y, 0.0),
                                .normal = simd_make_float3(0.0, 0.0, 1.0),
                                .uv = simd_make_float2((float)j / (float)pathLength, 0.0) };
        }
    }
}

void addTrianglesToGeometryData(GeometryData *dest, TriangleIndices *triangles, int triangleCount) {
    if (triangleCount > 0) {
        if (dest->indexCount > 0) {
            int totalCount = triangleCount + dest->indexCount;
            dest->indexData =
                (TriangleIndices *)realloc(dest->indexData, totalCount * sizeof(TriangleIndices));
            memcpy(
                dest->indexData + dest->indexCount,
                triangles,
                triangleCount * sizeof(TriangleIndices));
            dest->indexCount += triangleCount;
        } else {
            dest->indexData = (TriangleIndices *)malloc(sizeof(TriangleIndices) * triangleCount);
            memcpy(dest->indexData, triangles, sizeof(TriangleIndices) * triangleCount);
            dest->indexCount = triangleCount;
        }
    }
}

void combineTriangleFaceMap(TriangleFaceMap *dest, const TriangleFaceMap *src) {
    if (src->count > 0) {
        size_t srcSize = sizeof(uint32_t) * src->count;

        if (dest->count > 0) {
            int totalCount = src->count + dest->count;
            size_t destSize = sizeof(uint32_t) * totalCount;

            dest->data = (uint32_t *)realloc(dest->data, destSize);
            memcpy(dest->data + dest->count, src->data, srcSize);

            dest->count = totalCount;
        } else {
            dest->data = (uint32_t *)malloc(srcSize);
            memcpy(dest->data, src->data, srcSize);

            dest->count = src->count;
        }
    }
}

void combineTriangleData(TriangleData *dest, const TriangleData *src, int offset) {
    if (src->count > 0) {
        if (dest->count > 0) {
            int totalCount = src->count + dest->count;
            dest->indices =
                (TriangleIndices *)realloc(dest->indices, totalCount * sizeof(TriangleIndices));
            memcpy(dest->indices + dest->count, src->indices, src->count * sizeof(TriangleIndices));
            if (offset > 0) {
                for (int i = dest->count; i < totalCount; i++) {
                    TriangleIndices *t = &dest->indices[i];
                    t->i0 += offset;
                    t->i1 += offset;
                    t->i2 += offset;
                }
            }
            dest->count = totalCount;
        } else {
            dest->indices = (TriangleIndices *)malloc(sizeof(TriangleIndices) * src->count);
            memcpy(dest->indices, src->indices, sizeof(TriangleIndices) * src->count);
            dest->count = src->count;
        }
    }
}

void combineGeometryData(GeometryData *dest, GeometryData *src) {
    int destPreCombineVertexCount = dest->vertexCount;
    combineVertexGeometryData(dest, src);
    combineIndexGeometryData(dest, src, destPreCombineVertexCount);
}

void combineGeometryDataAndTriangleFaceMap(
    GeometryData *destGeo,
    GeometryData *srcGeo,
    TriangleFaceMap *destMap,
    TriangleFaceMap *srcMap) {
    combineGeometryData(destGeo, srcGeo);

    if (srcMap->count > 0) {
        if (destMap->count > 0) {
            int totalCount = srcMap->count + destMap->count;
            destMap->data = (uint32_t *)realloc(destMap->data, totalCount * sizeof(uint32_t));
            memcpy(destMap->data + destMap->count, srcMap->data, srcMap->count * sizeof(uint32_t));
            destMap->count += srcMap->count;
        } else {
            destMap->data = (uint32_t *)malloc(srcMap->count * sizeof(uint32_t));
            memcpy(destMap->data, srcMap->data, srcMap->count * sizeof(uint32_t));
            destMap->count = srcMap->count;
        }
    }
}

void combineAndOffsetGeometryData(GeometryData *dest, GeometryData *src, simd_float3 offset) {
    int destPreCombineVertexCount = dest->vertexCount;

    if (src->vertexCount > 0) {
        if (dest->vertexCount > 0) {
            int totalCount = src->vertexCount + dest->vertexCount;
            dest->vertexData =
                (SatinVertex *)realloc(dest->vertexData, totalCount * sizeof(SatinVertex));
            memcpy(
                dest->vertexData + dest->vertexCount,
                src->vertexData,
                src->vertexCount * sizeof(SatinVertex));
            for (int i = dest->vertexCount; i < totalCount; i++) {
                dest->vertexData[i].position += offset;
            }
            dest->vertexCount += src->vertexCount;
        } else {
            dest->vertexData = (SatinVertex *)malloc(src->vertexCount * sizeof(SatinVertex));
            memcpy(dest->vertexData, src->vertexData, src->vertexCount * sizeof(SatinVertex));
            for (int i = 0; i < src->vertexCount; i++) {
                dest->vertexData[i].position += offset;
            }
            dest->vertexCount = src->vertexCount;
        }
    }

    combineIndexGeometryData(dest, src, destPreCombineVertexCount);
}

void combineAndScaleGeometryData(GeometryData *dest, GeometryData *src, simd_float3 scale) {
    int destPreCombineVertexCount = dest->vertexCount;

    if (src->vertexCount > 0) {
        if (dest->vertexCount > 0) {
            int totalCount = src->vertexCount + dest->vertexCount;
            dest->vertexData =
                (SatinVertex *)realloc(dest->vertexData, totalCount * sizeof(SatinVertex));
            memcpy(
                dest->vertexData + dest->vertexCount,
                src->vertexData,
                src->vertexCount * sizeof(SatinVertex));
            for (int i = dest->vertexCount; i < totalCount; i++) {
                dest->vertexData[i].position *= scale;
            }
            dest->vertexCount += src->vertexCount;
        } else {
            dest->vertexData = (SatinVertex *)malloc(src->vertexCount * sizeof(SatinVertex));
            memcpy(dest->vertexData, src->vertexData, src->vertexCount * sizeof(SatinVertex));
            for (int i = 0; i < src->vertexCount; i++) {
                dest->vertexData[i].position *= scale;
            }
            dest->vertexCount = src->vertexCount;
        }
    }

    combineIndexGeometryData(dest, src, destPreCombineVertexCount);
}

void combineAndScaleAndOffsetGeometryData(
    GeometryData *dest, GeometryData *src, simd_float3 scale, simd_float3 offset) {
    int destPreCombineVertexCount = dest->vertexCount;

    if (src->vertexCount > 0) {
        if (dest->vertexCount > 0) {
            int totalCount = src->vertexCount + dest->vertexCount;
            dest->vertexData =
                (SatinVertex *)realloc(dest->vertexData, totalCount * sizeof(SatinVertex));
            memcpy(
                dest->vertexData + dest->vertexCount,
                src->vertexData,
                src->vertexCount * sizeof(SatinVertex));
            for (int i = dest->vertexCount; i < totalCount; i++) {
                dest->vertexData[i].position *= scale;
                dest->vertexData[i].position += offset;
            }
            dest->vertexCount += src->vertexCount;
        } else {
            dest->vertexData = (SatinVertex *)malloc(src->vertexCount * sizeof(SatinVertex));
            memcpy(dest->vertexData, src->vertexData, src->vertexCount * sizeof(SatinVertex));
            for (int i = 0; i < src->vertexCount; i++) {
                dest->vertexData[i].position *= scale;
                dest->vertexData[i].position += offset;
            }
            dest->vertexCount = src->vertexCount;
        }
    }

    combineIndexGeometryData(dest, src, destPreCombineVertexCount);
}

void combineAndTransformGeometryData(
    GeometryData *dest, GeometryData *src, simd_float4x4 transform) {
    int destPreCombineVertexCount = dest->vertexCount;
    simd_float4x4 rotation = simd_transpose(simd_inverse(transform));
    simd_float3x3 rot = simd_matrix(
        simd_make_float3(rotation.columns[0]),
        simd_make_float3(rotation.columns[1]),
        simd_make_float3(rotation.columns[2]));

    if (src->vertexCount > 0) {
        if (dest->vertexCount > 0) {
            int totalCount = src->vertexCount + dest->vertexCount;
            dest->vertexData =
                (SatinVertex *)realloc(dest->vertexData, totalCount * sizeof(SatinVertex));
            memcpy(
                dest->vertexData + dest->vertexCount,
                src->vertexData,
                src->vertexCount * sizeof(SatinVertex));
            for (int i = dest->vertexCount; i < totalCount; i++) {
                dest->vertexData[i].position = simd_make_float3(
                    simd_mul(transform, simd_make_float4(dest->vertexData[i].position, 1.0)));
                dest->vertexData[i].normal = simd_mul(rot, dest->vertexData[i].normal);
            }
            dest->vertexCount += src->vertexCount;
        } else {
            dest->vertexData = (SatinVertex *)malloc(src->vertexCount * sizeof(SatinVertex));
            memcpy(dest->vertexData, src->vertexData, src->vertexCount * sizeof(SatinVertex));
            for (int i = 0; i < src->vertexCount; i++) {
                dest->vertexData[i].position = simd_make_float3(
                    simd_mul(transform, simd_make_float4(dest->vertexData[i].position, 1.0)));
                dest->vertexData[i].normal = simd_mul(rot, dest->vertexData[i].normal);
            }
            dest->vertexCount = src->vertexCount;
        }
    }

    combineIndexGeometryData(dest, src, destPreCombineVertexCount);
}

void copyGeometryVertexData(GeometryData *dest, GeometryData *src, int start, int count) {
    if (src->vertexCount > 0) {
        dest->vertexCount = count;
        dest->vertexData = (SatinVertex *)malloc(count * sizeof(SatinVertex));
        memcpy(dest->vertexData, src->vertexData + start, count * sizeof(SatinVertex));
    }
}

void copyGeometryIndexData(GeometryData *dest, GeometryData *src, int start, int count) {
    if (src->indexCount > 0) {
        dest->indexCount = count;
        dest->indexData = (TriangleIndices *)malloc(sizeof(TriangleIndices) * count);
        memcpy(dest->indexData, src->indexData + start, count * sizeof(TriangleIndices));
    }
}

void copyGeometryData(GeometryData *dest, GeometryData *src) {
    copyGeometryVertexData(dest, src, 0, src->vertexCount);
    copyGeometryIndexData(dest, src, 0, src->indexCount);
}

GeometryData duplicateGeometryData(GeometryData *src) {
    GeometryData dest = createGeometryData();
    copyGeometryData(&dest, src);
    return dest;
}

void computeNormalsOfGeometryData(GeometryData *data) {
    const simd_float3 zero = simd_make_float3(0.0);
    for (int i = 0; i < data->vertexCount; i++) {
        data->vertexData[i].normal = zero;
    }

    if (data->indexCount > 0) {
        int count = data->indexCount;
        for (int i = 0; i < count; i++) {
            const TriangleIndices tri = data->indexData[i];
            const uint32_t i0 = tri.i0;
            const uint32_t i1 = tri.i1;
            const uint32_t i2 = tri.i2;

            SatinVertex *v0 = &data->vertexData[i0];
            SatinVertex *v1 = &data->vertexData[i1];
            SatinVertex *v2 = &data->vertexData[i2];

            const simd_float3 p0 = simd_make_float3(v0->position);
            const simd_float3 p1 = simd_make_float3(v1->position);
            const simd_float3 p2 = simd_make_float3(v2->position);

            const simd_float3 normal = simd_cross(p1 - p0, p2 - p0);
            if (simd_length(normal) > 0) {
                v0->normal += normal;
                v1->normal += normal;
                v2->normal += normal;
            }
        }

        count = data->vertexCount;
        for (int i = 0; i < count; i++) {
            SatinVertex *v = &data->vertexData[i];
            v->normal = simd_normalize(v->normal);
        }
    } else {
        int count = data->vertexCount;
        for (int i = 0; i < count; i += 3) {
            SatinVertex *v0 = &data->vertexData[i];
            SatinVertex *v1 = &data->vertexData[i + 1];
            SatinVertex *v2 = &data->vertexData[i + 2];

            simd_float3 p0 = simd_make_float3(v0->position);
            simd_float3 p1 = simd_make_float3(v1->position);
            simd_float3 p2 = simd_make_float3(v2->position);

            simd_float3 normal = simd_normalize(simd_cross(p1 - p0, p2 - p0));

            v0->normal = normal;
            v1->normal = normal;
            v2->normal = normal;
        }
    }
}

void reverseFacesOfGeometryData(GeometryData *data) {
    int indexCount = data->indexCount;
    if (indexCount > 0) {
        for (int i = 0; i < indexCount; i++) {
            uint32_t i1 = data->indexData[i].i1;
            uint32_t i2 = data->indexData[i].i2;
            data->indexData[i].i1 = i2;
            data->indexData[i].i2 = i1;
        }
    }

    int vertexCount = data->vertexCount;
    if (vertexCount > 0) {
        for (int i = 0; i < vertexCount; i++) {
            data->vertexData[i].normal *= -1.0;
        }
    }
}

void transformVertices(SatinVertex *vertices, int vertexCount, simd_float4x4 transform) {
    simd_float4x4 rotation = simd_transpose(simd_inverse(transform));
    simd_float3x3 rot = simd_matrix(
        simd_make_float3(rotation.columns[0]),
        simd_make_float3(rotation.columns[1]),
        simd_make_float3(rotation.columns[2]));
    int count = vertexCount;
    for (int i = 0; i < count; i++) {
        vertices[i].position =
            simd_make_float3(simd_mul(transform, simd_make_float4(vertices[i].position, 1.0)));
        vertices[i].normal = simd_mul(rot, vertices[i].normal);
    }
}

void transformGeometryData(GeometryData *data, simd_float4x4 transform) {
    transformVertices(data->vertexData, data->vertexCount, transform);
}

void deindexGeometryData(GeometryData *dest, GeometryData *src) {
    int triangleCount = src->indexCount;
    int newVertexCount = triangleCount * 3;
    SatinVertex *vertices = (SatinVertex *)malloc(newVertexCount * sizeof(SatinVertex));

    int vertexIndex = 0;
    for (int i = 0; i < triangleCount; i++) {
        TriangleIndices t = src->indexData[i];
        SatinVertex v0 = src->vertexData[t.i0];
        SatinVertex v1 = src->vertexData[t.i1];
        SatinVertex v2 = src->vertexData[t.i2];

        vertices[vertexIndex].position = v0.position;
        vertices[vertexIndex].normal = v0.normal;
        vertices[vertexIndex].uv = v0.uv;

        vertexIndex += 1;

        vertices[vertexIndex].position = v1.position;
        vertices[vertexIndex].normal = v1.normal;
        vertices[vertexIndex].uv = v1.uv;

        vertexIndex += 1;

        vertices[vertexIndex].position = v2.position;
        vertices[vertexIndex].normal = v2.normal;
        vertices[vertexIndex].uv = v2.uv;

        vertexIndex += 1;
    }

    dest->indexCount = 0;
    dest->indexData = NULL;
    dest->vertexCount = vertexIndex;
    dest->vertexData = vertices;
}

void unrollGeometryData(GeometryData *dest, GeometryData *src) {
    int triangleCount = src->indexCount;
    int newVertexCount = triangleCount * 3;
    SatinVertex *vertices = (SatinVertex *)malloc(newVertexCount * sizeof(SatinVertex));

    int vertexIndex = 0;
    simd_float3 p01, p02, p0, p1, p2;
    simd_float3 normal;
    for (int i = 0; i < triangleCount; i++) {
        TriangleIndices t = src->indexData[i];

        SatinVertex v0 = src->vertexData[t.i0];
        SatinVertex v1 = src->vertexData[t.i1];
        SatinVertex v2 = src->vertexData[t.i2];

        p0 = simd_make_float3(v0.position);
        p1 = simd_make_float3(v1.position);
        p2 = simd_make_float3(v2.position);

        p01 = p1 - p0;
        p02 = p2 - p0;

        normal = simd_normalize(simd_cross(p01, p02));

        vertices[vertexIndex++] =
            (SatinVertex) { .position = v0.position, .normal = normal, .uv = v0.uv };
        vertices[vertexIndex++] =
            (SatinVertex) { .position = v1.position, .normal = normal, .uv = v1.uv };
        vertices[vertexIndex++] =
            (SatinVertex) { .position = v2.position, .normal = normal, .uv = v2.uv };
    }

    dest->indexCount = 0;
    dest->indexData = NULL;
    dest->vertexCount = vertexIndex;
    dest->vertexData = vertices;
}

static bool isFinitePosition(simd_float3 position) {
    return std::isfinite(position.x) && std::isfinite(position.y) && std::isfinite(position.z);
}

// Tells which place a position is in. A position within the tolerance of a place's first position on
// every axis is in that place, the earliest where there are several; one that isn't finite is a place
// of its own. Places are numbered in the order they are found, and kept in a hash table of grid cells.
struct PlaceFinder {
    simd_float3 origin;
    float tolerance;
    float cellSize;
    std::vector<int> newestInBucket;    // each bucket's newest place, or -1
    std::vector<int> nextInBucket;      // each place's next older place in its bucket, or -1
    std::vector<simd_float3> positions; // each place's first position

    PlaceFinder(GeometryData *data) {
        Bounds bounds = createBounds();
        for (int i = 0; i < data->vertexCount; i++) {
            const simd_float3 position = data->vertexData[i].position;
            if (isFinitePosition(position)) { bounds = expandBounds(bounds, position); }
        }
        tolerance = simd_max(simd_reduce_max(bounds.max - bounds.min), 0.0f) * 1e-5f;
        cellSize = tolerance > 0.0f ? tolerance * 16.0f : 1.0f;
        // Set back from the bounds, so that their sides aren't on the edge of a cell.
        origin = bounds.min - cellSize * 0.37f;

        size_t bucketCount = 1;
        while (bucketCount < (size_t)data->vertexCount) { bucketCount *= 2; }
        newestInBucket.assign(bucketCount, -1);
        nextInBucket.reserve(data->vertexCount);
        positions.reserve(data->vertexCount);
    }

    simd_int3 cellOf(simd_float3 position) const {
        return simd_int(simd::floor((position - origin) / cellSize));
    }

    size_t bucketOf(simd_int3 cell) const {
        uint32_t hash = (uint32_t)cell.x * 73856093u ^ (uint32_t)cell.y * 19349663u ^ (uint32_t)cell.z * 83492791u;
        hash = (hash ^ (hash >> 16)) * 0x45d9f3bu;
        return (hash ^ (hash >> 16)) & (newestInBucket.size() - 1);
    }

    int placeOf(simd_float3 position) {
        const int newPlace = (int)positions.size();
        if (!isFinitePosition(position)) {
            positions.push_back(position);
            nextInBucket.push_back(-1);
            return newPlace;
        }

        // The cells within the tolerance, and some room for rounding: nearly always just one.
        const simd_int3 first = cellOf(position - tolerance * 1.1f);
        const simd_int3 last = cellOf(position + tolerance * 1.1f);
        int found = newPlace;
        for (int z = first.z; z <= last.z; z++) {
            for (int y = first.y; y <= last.y; y++) {
                for (int x = first.x; x <= last.x; x++) {
                    int place = newestInBucket[bucketOf(simd_make_int3(x, y, z))];
                    for (; place != -1; place = nextInBucket[place]) {
                        const simd_float3 offset = simd_abs(positions[place] - position);
                        if (place < found && simd_reduce_max(offset) <= tolerance) { found = place; }
                    }
                }
            }
        }

        if (found == newPlace) {
            int &newest = newestInBucket[bucketOf(cellOf(position))];
            positions.push_back(position);
            nextInBucket.push_back(newest);
            newest = newPlace;
        }
        return found;
    }
};

// Whether `triangle` indexes only `data`'s vertices.
static bool isIndexedTriangle(GeometryData *data, TriangleIndices triangle) {
    const uint32_t vertexCount = (uint32_t)data->vertexCount;
    return triangle.i0 < vertexCount && triangle.i1 < vertexCount && triangle.i2 < vertexCount;
}

// Whether `triangle` indexes only `data`'s vertices and has its corners in three places.
static bool isKeptTriangle(GeometryData *data, const std::vector<int> &places, TriangleIndices triangle) {
    if (!isIndexedTriangle(data, triangle)) { return false; }
    const int place0 = places[triangle.i0];
    const int place1 = places[triangle.i1];
    const int place2 = places[triangle.i2];
    return place0 != place1 && place1 != place2 && place0 != place2;
}

// `triangle`'s normal, as long as twice its area, turned to agree with its corners' normals.
static simd_float3 orientedFaceNormal(GeometryData *data, TriangleIndices triangle) {
    const SatinVertex vertex0 = data->vertexData[triangle.i0];
    const SatinVertex vertex1 = data->vertexData[triangle.i1];
    const SatinVertex vertex2 = data->vertexData[triangle.i2];
    simd_float3 normal = simd_cross(vertex1.position - vertex0.position, vertex2.position - vertex0.position);
    if (simd_dot(normal, vertex0.normal + vertex1.normal + vertex2.normal) < 0.0f) { normal = -normal; }
    return normal;
}

// `normal` at unit length, or `fallback` where it has none.
static simd_float3 unitNormal(simd_float3 normal, simd_float3 fallback) {
    const float length = simd_length(normal);
    return (length > 0.0f && std::isfinite(length)) ? normal / length : fallback;
}

// Whether two vertices in one place draw the same: their normals and texture coordinates match.
static bool drawsTheSame(SatinVertex first, SatinVertex second) {
    return simd_reduce_max(simd_abs(first.normal - second.normal)) <= 1e-4f &&
           simd_reduce_max(simd_abs(first.uv - second.uv)) <= 1e-5f;
}

void weldGeometryData(GeometryData *dest, GeometryData *src) {
    *dest = createGeometryData();
    const int sourceCount = src->vertexCount;

    // Each vertex's place, and the vertex that stands for it: the first in its place that draws the
    // same, or itself. The vertices that stand for themselves are chained, newest first, by place.
    PlaceFinder finder(src);
    std::vector<int> places(sourceCount);
    std::vector<int> standsFor(sourceCount);
    std::vector<int> newestInPlace;
    std::vector<int> nextInPlace(sourceCount, -1);
    for (int i = 0; i < sourceCount; i++) {
        const int place = finder.placeOf(src->vertexData[i].position);
        if (place == (int)newestInPlace.size()) { newestInPlace.push_back(-1); }
        places[i] = place;
        standsFor[i] = i;
        for (int earlier = newestInPlace[place]; earlier != -1; earlier = nextInPlace[earlier]) {
            if (drawsTheSame(src->vertexData[earlier], src->vertexData[i])) { standsFor[i] = earlier; }
        }
        if (standsFor[i] == i) {
            nextInPlace[i] = newestInPlace[place];
            newestInPlace[place] = i;
        }
    }

    std::vector<TriangleIndices> triangles;
    triangles.reserve(src->indexCount);
    for (int i = 0; i < src->indexCount; i++) {
        const TriangleIndices triangle = src->indexData[i];
        if (!isKeptTriangle(src, places, triangle)) { continue; }
        triangles.push_back(TriangleIndices {
            (uint32_t)standsFor[triangle.i0], (uint32_t)standsFor[triangle.i1], (uint32_t)standsFor[triangle.i2] });
    }
    if (triangles.empty()) { return; }

    // The vertices the kept triangles use, numbered in src's order.
    std::vector<int> compacted(sourceCount, -1);
    for (const TriangleIndices &triangle : triangles) {
        compacted[triangle.i0] = 0;
        compacted[triangle.i1] = 0;
        compacted[triangle.i2] = 0;
    }
    int vertexCount = 0;
    for (int i = 0; i < sourceCount; i++) {
        if (compacted[i] == 0) { compacted[i] = vertexCount++; }
    }

    SatinVertex *vertices = (SatinVertex *)malloc(vertexCount * sizeof(SatinVertex));
    for (int i = 0; i < sourceCount; i++) {
        if (compacted[i] >= 0) { vertices[compacted[i]] = src->vertexData[i]; }
    }

    const int triangleCount = (int)triangles.size();
    TriangleIndices *indices = (TriangleIndices *)malloc(triangleCount * sizeof(TriangleIndices));
    for (int i = 0; i < triangleCount; i++) {
        const TriangleIndices triangle = triangles[i];
        indices[i] = TriangleIndices {
            (uint32_t)compacted[triangle.i0], (uint32_t)compacted[triangle.i1], (uint32_t)compacted[triangle.i2] };
    }

    dest->vertexCount = vertexCount;
    dest->vertexData = vertices;
    dest->indexCount = triangleCount;
    dest->indexData = indices;
}

void flattenGeometryData(GeometryData *dest, GeometryData *src) {
    *dest = createGeometryData();

    int triangleCount = 0;
    for (int i = 0; i < src->indexCount; i++) {
        if (isIndexedTriangle(src, src->indexData[i])) { triangleCount++; }
    }
    if (triangleCount == 0) { return; }

    SatinVertex *vertices = (SatinVertex *)malloc(triangleCount * 3 * sizeof(SatinVertex));
    TriangleIndices *indices = (TriangleIndices *)malloc(triangleCount * sizeof(TriangleIndices));
    uint32_t vertexIndex = 0;
    int triangleIndex = 0;
    for (int i = 0; i < src->indexCount; i++) {
        const TriangleIndices triangle = src->indexData[i];
        if (!isIndexedTriangle(src, triangle)) { continue; }
        const SatinVertex vertex0 = src->vertexData[triangle.i0];
        const SatinVertex vertex1 = src->vertexData[triangle.i1];
        const SatinVertex vertex2 = src->vertexData[triangle.i2];
        const simd_float3 normal = unitNormal(orientedFaceNormal(src, triangle), vertex0.normal);
        vertices[vertexIndex] = (SatinVertex) { .position = vertex0.position, .normal = normal, .uv = vertex0.uv };
        vertices[vertexIndex + 1] = (SatinVertex) { .position = vertex1.position, .normal = normal, .uv = vertex1.uv };
        vertices[vertexIndex + 2] = (SatinVertex) { .position = vertex2.position, .normal = normal, .uv = vertex2.uv };
        indices[triangleIndex++] = TriangleIndices { vertexIndex, vertexIndex + 1, vertexIndex + 2 };
        vertexIndex += 3;
    }

    dest->vertexCount = (int)vertexIndex;
    dest->vertexData = vertices;
    dest->indexCount = triangleCount;
    dest->indexData = indices;
}

void smoothNormalsAtCoincidentVerticesOfGeometryData(GeometryData *data) {
    PlaceFinder finder(data);
    std::vector<int> places(data->vertexCount);
    std::vector<simd_float3> normals;
    for (int i = 0; i < data->vertexCount; i++) {
        const SatinVertex &vertex = data->vertexData[i];
        const int place = finder.placeOf(vertex.position);
        if (place == (int)normals.size()) { normals.push_back(simd_make_float3(0.0f)); }
        if (std::isfinite(simd_reduce_add(vertex.normal))) { normals[place] += vertex.normal; }
        places[i] = place;
    }
    for (int i = 0; i < data->vertexCount; i++) {
        data->vertexData[i].normal = unitNormal(normals[places[i]], data->vertexData[i].normal);
    }
}
