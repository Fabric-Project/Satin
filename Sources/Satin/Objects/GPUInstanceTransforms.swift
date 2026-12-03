//
//  GPUInstanceTransforms.swift
//  Satin
//

import Metal
import simd

/// Turns a published buffer of instance transforms, which a GPU pass may have written, into the
/// per-instance matrices an `InstancedMesh` draws with, on the GPU, with no readback: each
/// instance's model matrix (the mesh's world matrix times its transform), normal matrix, and
/// previous model matrix from the corresponding prior-frame occurrence. New instance slots
/// start with no motion. GPU counts are carried into indirect draw arguments. The caller compiles `source` (`functionNames`)
/// and gives the pipelines to `InstancedMesh.setInstanceTransforms`.
public enum GPUInstanceTransforms {
    /// The kernels `Pipelines(_:)` takes, in order.
    public static let functionNames = ["instanceTransformsKernel", "instanceDrawArgumentsKernel"]

    public struct Pipelines {
        let transforms: MTLComputePipelineState
        let arguments: MTLComputePipelineState

        /// The pipelines of `functionNames`, in that order; nil for another number.
        public init?(_ pipelines: [MTLComputePipelineState]) {
            guard pipelines.count == GPUInstanceTransforms.functionNames.count else { return nil }
            transforms = pipelines[0]
            arguments = pipelines[1]
        }
    }

    public enum TransformError: Error, Equatable {
        /// Transforms must be 16 float32 components each, column by column, at 4-byte-aligned offsets and strides.
        case unsupportedLayout
        case encodingFailed
        case unsupportedGeometry
    }

    struct Uniforms {
        var worldMatrix: simd_float4x4
        var previousWorldMatrix: simd_float4x4
        var coordinateTransform: simd_float4x4
        var previousCoordinateTransform: simd_float4x4
        var capacity: UInt32
        var stride: UInt32
        var offset: UInt32
        var hasGPUCount: UInt32
        var previousCapacity: UInt32
        var previousStride: UInt32
        var previousOffset: UInt32
        var previousHasGPUCount: UInt32
    }

    public static let source = """
    #include <metal_stdlib>
    using namespace metal;

    // As Satin's InstanceMatrixUniforms.
    struct InstanceMatrixUniforms {
        float4x4 modelMatrix;
        float3x3 normalMatrix;
        float4x4 previousModelMatrix;
    };

    struct InstanceTransformUniforms {
        float4x4 worldMatrix;
        float4x4 previousWorldMatrix;
        float4x4 coordinateTransform;
        float4x4 previousCoordinateTransform;
        uint capacity;
        uint stride;
        uint offset;
        uint hasGPUCount;
        uint previousCapacity;
        uint previousStride;
        uint previousOffset;
        uint previousHasGPUCount;
    };

    kernel void instanceTransformsKernel(device const uchar *transforms [[buffer(0)]],
                                         device InstanceMatrixUniforms *instances [[buffer(1)]],
                                         constant InstanceTransformUniforms &u [[buffer(2)]],
                                         device const uint *gpuCount [[buffer(3)]],
                                         device const uchar *previousTransforms [[buffer(4)]],
                                         device const uint *previousGPUCount [[buffer(5)]],
                                         uint id [[thread_position_in_grid]]) {
        if (id >= u.capacity) { return; }
        const uint live = u.hasGPUCount != 0 ? min(gpuCount[0], u.capacity) : u.capacity;
        if (id >= live) {
            instances[id].modelMatrix = float4x4(0.0);
            instances[id].normalMatrix = float3x3(0.0);
            instances[id].previousModelMatrix = float4x4(0.0);
            return;
        }
        device const float *m = (device const float *)(transforms + u.offset + id * u.stride);
        const float4x4 transform = float4x4(float4(m[0], m[1], m[2], m[3]), float4(m[4], m[5], m[6], m[7]),
                                            float4(m[8], m[9], m[10], m[11]), float4(m[12], m[13], m[14], m[15]));
        const float4x4 model = u.worldMatrix * transform * u.coordinateTransform;
        // The inverse transpose of the upper 3×3: its cofactors over its determinant.
        const float3 a = model[0].xyz;
        const float3 b = model[1].xyz;
        const float3 c = model[2].xyz;
        const float3 bc = cross(b, c);
        const float determinant = dot(a, bc);
        const float3x3 normal = abs(determinant) > 1e-20 ? float3x3(bc, cross(c, a), cross(a, b)) * (1.0 / determinant) : float3x3(1.0);
        instances[id].modelMatrix = model;
        instances[id].normalMatrix = normal;
        const uint previousLive = u.previousHasGPUCount != 0 ? min(previousGPUCount[0], u.previousCapacity) : u.previousCapacity;
        if (id < previousLive) {
            device const float *p = (device const float *)(previousTransforms + u.previousOffset + id * u.previousStride);
            const float4x4 previous = float4x4(float4(p[0],p[1],p[2],p[3]), float4(p[4],p[5],p[6],p[7]),
                                              float4(p[8],p[9],p[10],p[11]), float4(p[12],p[13],p[14],p[15]));
            instances[id].previousModelMatrix = u.previousWorldMatrix * previous * u.previousCoordinateTransform;
        } else {
            instances[id].previousModelMatrix = model;
        }
    }
    kernel void instanceDrawArgumentsKernel(device uint *arguments [[buffer(0)]],
                                             device const uint *instanceCount [[buffer(1)]],
                                             device const uint *geometryCount [[buffer(2)]],
                                             constant uint4 &u [[buffer(3)]]) {
        arguments[0] = u.z != 0 ? min(geometryCount[0], u.x) : u.x;
        arguments[1] = u.w != 0 ? min(instanceCount[0], u.y) : u.y;
        arguments[2] = 0;
        arguments[3] = 0;
        arguments[4] = 0;
    }
    """
}
