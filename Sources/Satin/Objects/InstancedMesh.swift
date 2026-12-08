//
//  InstancedMesh.swift
//  Satin
//
//  Created by Reza Ali on 10/19/22.
//

import Foundation
import Metal
import simd

#if SWIFT_PACKAGE
import SatinCore
#endif

public class InstancedMesh: Mesh {
    public var drawCount: Int? {
        didSet {
            if let drawCount = drawCount, drawCount > instanceCount {
                instanceCount = drawCount
                print("maxed out instances, adding more: \(instanceCount)")
            }
        }
    }

    override public var instanceCount: Int {
        didSet {
            if instanceCount != oldValue {
                instanceMatrices.reserveCapacity(instanceCount)
                instanceMatricesUniforms.reserveCapacity(instanceCount)
                while instanceMatrices.count < instanceCount {
                    instanceMatrices.append(matrix_identity_float4x4)
                    instanceMatricesUniforms.append(InstanceMatrixUniforms(modelMatrix: matrix_identity_float4x4, normalMatrix: matrix_identity_float3x3))
                }
                updateLocalBounds = true
            }
        }
    }

    var instanceMatrices: [simd_float4x4]
    public private(set) var instanceMatricesUniforms: [InstanceMatrixUniforms]

    /// The world revision the instance uniforms were built at: a move of this mesh or an
    /// ancestor rebuilds them.
    private var instanceUniformsWorldRevision: UInt64 = .max
    private var _updateInstanceMatricesUniforms = true

    // Motion: instance matrices by snapshot ordinal, the kth snapshot of a frame pairing with the
    // kth of the frame before when the instance count is the same; flat, ordinal × count.
    private var motionHistory = MotionHistory<simd_float4x4>()

    // The current occurrence's snapshot, reused by each of its passes.
    private var instanceSnapshotLeaseToken: UInt64 = 0
    private var instanceSnapshotOccurrence = -1
    private var instanceSnapshot: (buffer: MTLBuffer, offset: Int)?

    /// Draws with instancing, whatever else shares its material.
    override public var isInstanced: Bool { true }

    /// Instance transforms in a published buffer, drawn instead of the instance matrices; see
    /// `setInstanceTransforms(_:capacity:liveCount:pipelines:)`.
    private struct GPUTransformSource {
        let transforms: PublishedAttribute
        let capacity: Int
        let liveCount: PointsDrawArguments?
        let pipelines: GPUInstanceTransforms.Pipelines
        let coordinateTransform: simd_float4x4
    }
    private struct GPUTransformHistory {
        let source: GPUTransformSource
        let world: simd_float4x4
    }
    private var gpuTransforms: GPUTransformSource?
    private var gpuDrawArguments = ContiguousArray<(buffer: MTLBuffer, offset: Int)>()
    /// The recording `encode(in:)` made draw arguments for matrices the CPU gave; see
    /// `encodeInstanceDrawArguments(in:)`. Only that recording draws with them.
    private var instanceDrawArgumentsLeaseToken: UInt64?
    /// The matrices `encode(in:)` made from `gpuTransforms` for the recording it was given, which
    /// that recording's passes draw.
    private var gpuInstanceSnapshot: (buffer: MTLBuffer, offset: Int, leaseToken: UInt64)?
    /// The mesh's world matrix by encode ordinal, for each instance's previous model matrix.
    /// `encode(in:)` runs before the occurrence begins, so it keeps its own.
    private var gpuTransformMotion = MotionHistory<GPUTransformHistory>()

    /// What one set of indirect draw arguments is made from: the elements' index or vertex count,
    /// and the geometry's own GPU-written arguments, if any.
    private struct DrawArgumentsSource {
        let count: Int
        let geometryArguments: MTLBuffer?
        let geometryArgumentsOffset: Int

        func isSame(as other: DrawArgumentsSource) -> Bool {
            count == other.count && geometryArguments === other.geometryArguments && geometryArgumentsOffset == other.geometryArgumentsOffset
        }
    }

    /// Matrices and draw arguments kept across frames in a buffer of the mesh's own, made once the
    /// transforms settle: the same source, world and coordinate transform as the frame before, so
    /// each instance's previous matrix is its current one and the result no longer changes. A still
    /// mesh then encodes no work. Kept only for a mesh encoded once a frame, as each of an
    /// Iterator's occurrences has its own world.
    private struct SettledInstances {
        let source: GPUTransformSource
        let world: simd_float4x4
        let elements: ContiguousArray<DrawArgumentsSource>
        let buffer: MTLBuffer
        let drawArguments: ContiguousArray<(buffer: MTLBuffer, offset: Int)>
    }
    private var settledInstances: SettledInstances?
    private var drawArgumentsSources = ContiguousArray<DrawArgumentsSource>()
    /// How many times `encode(in:)` ran in the frame it last ran in, and the frame before it.
    private var encodeFrameNumber: Int?
    private var encodesThisFrame = 0
    private var encodesLastFrame = 0

    /// The same transforms, count, live count and placement: the same matrices for the same world.
    private static func isSame(_ lhs: GPUTransformSource, _ rhs: GPUTransformSource) -> Bool {
        let sameLiveCount: Bool
        switch (lhs.liveCount, rhs.liveCount) {
            case (nil, nil): sameLiveCount = true
            case let (left?, right?): sameLiveCount = left.isSameRecord(as: right)
            default: sameLiveCount = false
        }
        return lhs.transforms === rhs.transforms && lhs.capacity == rhs.capacity && sameLiveCount
            && lhs.coordinateTransform == rhs.coordinateTransform
    }

    /// The instances' bounds in the mesh's space, from transforms the CPU wrote, and the geometry
    /// bounds they were measured from: measured again only when either changes.
    private var gpuTransformBounds: (geometryBounds: Bounds, bounds: Bounds)?

    /// The union of the geometry's bounds under each instance's matrix in the mesh's space,
    /// inverse(C) × transform × C, from transforms the CPU wrote with a count it knows, read once,
    /// so the mesh culls as one with matrices does. Nil for a GPU-written count, transforms a GPU
    /// pass wrote, or a geometry whose box is unknown: the mesh is then never culled.
    private func knownGPUTransformBounds(_ source: GPUTransformSource) -> Bounds? {
        guard source.liveCount == nil, source.transforms.isCPUWritten, let geometryBounds = bounds else { return nil }
        if let cached = gpuTransformBounds,
           cached.geometryBounds.min == geometryBounds.min, cached.geometryBounds.max == geometryBounds.max {
            return cached.bounds
        }
        let layout = source.transforms.layout
        let contents = UnsafeRawPointer(source.transforms.buffer.contents())
        let inverse = source.coordinateTransform.inverse
        var result = createBounds()
        for index in 0 ..< source.capacity {
            let transform = contents.loadUnaligned(fromByteOffset: layout.byteOffset + index * layout.byteStride, as: simd_float4x4.self)
            result = mergeBounds(result, transformBounds(geometryBounds, inverse * transform * source.coordinateTransform))
        }
        gpuTransformBounds = (geometryBounds, result)
        return result
    }

    /// The instances need draw arguments the GPU writes only when a GPU pass wrote a count: the
    /// instances', or the geometry's own. Otherwise they draw directly, every one of `capacity`.
    private func needsIndirectDraws(_ source: GPUTransformSource) -> Bool {
        source.liveCount != nil || geometry.indexedDrawArguments != nil || geometry.drawArguments != nil
    }

    public init(context: Context, label: String = "Instanced Mesh", geometry: Geometry, material: Material?, count: Int) {

        instanceMatricesUniforms = .init(repeating: InstanceMatrixUniforms(modelMatrix: matrix_identity_float4x4, normalMatrix: matrix_identity_float3x3), count: count)

        instanceMatrices = .init(repeating: matrix_identity_float4x4, count: count)

        super.init(context: context, label: label, geometry: geometry, material: material)

        instanceCount = count
    }

    public required init(from _: Decoder) throws {
        fatalError("init(from:) has not been implemented")
    }
    
    /// Draws `capacity` instances, one per transform in `transforms` (16 float32 components each,
    /// column by column), which a GPU pass may have written, instead of the instance matrices, with
    /// no readback: `GPUInstanceTransforms` makes each instance's matrices on the GPU as the mesh is
    /// encoded. `liveCount`, when a GPU pass wrote one, draws only that many: the rest draw nothing.
    /// The bounds are then unknown, so the mesh is never culled. `setInstanceMatrices` returns to
    /// matrices the CPU gives.
    public func setInstanceTransforms(_ transforms: PublishedAttribute, capacity: Int, liveCount: PointsDrawArguments?,
                                      pipelines: GPUInstanceTransforms.Pipelines, coordinateTransform: simd_float4x4 = matrix_identity_float4x4) throws {
        let layout = transforms.layout
        guard layout.scalar == .float32, layout.components == 16, layout.byteStride % 4 == 0, layout.byteOffset % 4 == 0,
              capacity >= 0, capacity <= transforms.count, capacity <= Int(UInt32.max),
              layout.byteStride <= Int(UInt32.max), layout.byteOffset <= Int(UInt32.max),
              capacity == 0 || capacity - 1 <= (Int(UInt32.max) - layout.byteOffset) / layout.byteStride
        else { throw GPUInstanceTransforms.TransformError.unsupportedLayout }
        gpuTransforms = GPUTransformSource(transforms: transforms, capacity: capacity, liveCount: liveCount, pipelines: pipelines, coordinateTransform: coordinateTransform)
        // Settled matrices of the same transforms stay: the same source makes the same matrices.
        gpuInstanceSnapshot = nil
        gpuTransformBounds = nil
        updateLocalBounds = true
    }

    public func setInstanceMatrices(_ matrices: [simd_float4x4]) {
        gpuTransforms = nil
        gpuInstanceSnapshot = nil
        settledInstances = nil
        gpuTransformBounds = nil
        gpuTransformMotion.reset()
        gpuDrawArguments.removeAll(keepingCapacity: true)

        self.instanceCount = matrices.count
        self.instanceMatrices = matrices
        
        self.updateInstanceMatricesUniforms()
        updateLocalBounds = true
        

    }
    

    public func setMatrixAt(index: Int, matrix: matrix_float4x4) {
        guard index < instanceCount else { return }
        instanceMatrices[index] = matrix
        instanceMatricesUniforms[index].modelMatrix = simd_mul(worldMatrix, matrix)
        let n = instanceMatricesUniforms[index].modelMatrix.inverse.transpose
        instanceMatricesUniforms[index].normalMatrix = simd_float3x3(
            simd_make_float3(n.columns.0),
            simd_make_float3(n.columns.1),
            simd_make_float3(n.columns.2)
        )

        updateLocalBounds = true
    }

    // MARK: - Instancing

    public func getMatrixAt(index: Int) -> matrix_float4x4 {
        guard index < instanceCount else { fatalError("Unable to get matrix at \(index)") }
        return instanceMatrices[index]
    }

    /// From the world matrix as it is now: the instance uniforms update only in `update()`.
    public func getWorldMatrixAt(index: Int) -> matrix_float4x4 {
        guard index < instanceCount else { fatalError("Unable to get world matrix at \(index)") }
        return simd_mul(worldMatrix, instanceMatrices[index])
    }

    override public func update() {
        if _updateInstanceMatricesUniforms || instanceUniformsWorldRevision != worldRevision { updateInstanceMatricesUniforms() }
        super.update()
    }

    override public func resetMotion() {
        super.resetMotion()
        motionHistory.reset()
        gpuTransformMotion.reset()
        settledInstances = nil
        instanceSnapshot = nil
    }



    // MARK: - Private Instancing

    /// The instances' matrices as they are now, with each one's previous matrix, in `recorder`'s
    /// arena: taken once per occurrence and shared by its passes.
    private func instanceSnapshot(recorder: PacketRecorder) throws -> (buffer: MTLBuffer, offset: Int) {
        let leaseToken = recorder.storage.leaseToken
        let occurrenceSerial = occurrence.serial
        if let instanceSnapshot, instanceSnapshotLeaseToken == leaseToken, instanceSnapshotOccurrence == occurrenceSerial {
            return instanceSnapshot
        }

        let count = instanceMatricesUniforms.count
        motionHistory.beginOccurrence(frameNumber: recorder.frame.frameNumber, sampleCount: count)

        let slice = try recorder.allocate(length: MemoryLayout<InstanceMatrixUniforms>.stride * count)
        let uniforms = slice.contents.bindMemory(to: InstanceMatrixUniforms.self, capacity: count)
        for index in 0 ..< count {
            var instance = instanceMatricesUniforms[index]
            let current = instance.modelMatrix
            instance.previousModelMatrix = motionHistory.record(current)
            uniforms[index] = instance
        }

        let snapshot = (buffer: slice.buffer, offset: slice.offset)
        instanceSnapshot = snapshot
        instanceSnapshotLeaseToken = leaseToken
        instanceSnapshotOccurrence = occurrenceSerial
        return snapshot
    }

    @inline(__always)
    private func normalMatrix(from modelMatrix: simd_float4x4) -> simd_float3x3 {
        let c0 = simd_make_float3(modelMatrix.columns.0)
        let c1 = simd_make_float3(modelMatrix.columns.1)
        let c2 = simd_make_float3(modelMatrix.columns.2)

        let m3 = simd_float3x3(c0, c1, c2)
        return simd_transpose(simd_inverse(m3))
    }
    
    func updateInstanceMatricesUniforms() {
        instanceUniformsWorldRevision = worldRevision

        let count = instanceCount
        guard count > 0 else {
            _updateInstanceMatricesUniforms = false
            return
        }

        let cores = ProcessInfo.processInfo.processorCount
        let iterations = min(count, max(1, cores))        // docs guidance + cap to work
        let chunkSize = (count + iterations - 1) / iterations  // ceil-div
        let w = self.worldMatrix
        
        self.instanceMatrices.withUnsafeBufferPointer { src in
            self.instanceMatricesUniforms.withUnsafeMutableBufferPointer { dst in
                
                DispatchQueue.concurrentPerform(iterations: iterations) { iter in
                    let start = iter * chunkSize
                    if start >= count { return }
                    let end = min(start + chunkSize, count)
                    
                    var i = start
                    let unroll = 4
                    let limit = end - ((end - start) % unroll)
                    
                    while i < limit
                    {
                        let m0 = simd_mul(w, src[i    ]); dst[i    ].modelMatrix = m0; dst[i    ].normalMatrix = normalMatrix(from: m0)
                        let m1 = simd_mul(w, src[i + 1]); dst[i + 1].modelMatrix = m1; dst[i + 1].normalMatrix = normalMatrix(from: m1)
                        let m2 = simd_mul(w, src[i + 2]); dst[i + 2].modelMatrix = m2; dst[i + 2].normalMatrix = normalMatrix(from: m2)
                        let m3 = simd_mul(w, src[i + 3]); dst[i + 3].modelMatrix = m3; dst[i + 3].normalMatrix = normalMatrix(from: m3)
                        i += 4
                    }
                    
                    while i < end
                    {
                        let m = simd_mul(w, src[i])
                        dst[i].modelMatrix = m
                        dst[i].normalMatrix = normalMatrix(from: m)
                        i += 1
                    }
                }
            }
        }

        _updateInstanceMatricesUniforms = false
    }

    
//    func updateInstanceMatricesUniforms() {
//        
//        // Simple thread safe array access
//        let threadCount = ProcessInfo.processInfo.processorCount * 3
//        let offset = instanceCount / threadCount
//        
//        DispatchQueue.concurrentPerform(iterations: threadCount, execute: { threadCount in
//            
//            for i in 0 ..< offset
//            {
//                let matrix = simd_mul(worldMatrix, instanceMatrices[i])
//                let n = matrix.inverse.transpose
//                
//                instanceMatricesUniforms[i].modelMatrix = matrix
//                instanceMatricesUniforms[i].normalMatrix = simd_float3x3(
//                    simd_make_float3(n.columns.0),
//                    simd_make_float3(n.columns.1),
//                    simd_make_float3(n.columns.2)
//                )
//            }
//            
//          
//        })
//        
//        _updateInstanceMatricesUniforms = false
//    }

//    
//    @inline(__always)
//    private func normalMatrix(from modelMatrix: simd_float4x4) -> simd_float3x3 {
//        let c0 = simd_make_float3(modelMatrix.columns.0)
//        let c1 = simd_make_float3(modelMatrix.columns.1)
//        let c2 = simd_make_float3(modelMatrix.columns.2)
//
//        let m3 = simd_float3x3(c0, c1, c2)
//        return simd_transpose(simd_inverse(m3))
//    }
//    
//    func updateInstanceMatricesUniforms()
//    {
//        let count = instanceCount
//        let w = worldMatrix
//
//        instanceMatrices.withUnsafeBufferPointer { src in
//            instanceMatricesUniforms.withUnsafeMutableBufferPointer { dst in
//                // If you really need parallelism, prefer chunking (see below).
//                var i = 0
//                let unroll = 4
//                let limit = count - (count % unroll)
//
//                // 4× unrolled
//                while i < limit {
//                    @inline(__always) func process(_ j: Int) {
//                        let model = simd_mul(w, src[j])
//                        dst[j].modelMatrix = model
//                        dst[j].normalMatrix = normalMatrix(from: model)
//                    }
//
//                    process(i)
//                    process(i + 1)
//                    process(i + 2)
//                    process(i + 3)
//                    i += unroll
//                }
//
//                // tail
//                while i < count {
//                    let model = simd_mul(w, src[i])
//                    dst[i].modelMatrix = model
//                    dst[i].normalMatrix = normalMatrix(from: model)
//                    i += 1
//                }
//            }
//        }
//
//        _updateInstanceMatricesUniforms = false
//    }

    
    /// Makes the instances' matrices from `gpuTransforms` on the GPU for this recording, before any
    /// of its passes draw, in the arena they draw from; or, once they settle, in a buffer of the
    /// mesh's own, which later frames draw from with no work while they stay settled. The matrices
    /// and draw arguments take one compute pass of the mesh's own.
    override public func encode(in context: EncodingContext) throws {
        gpuInstanceSnapshot = nil
        gpuDrawArguments.removeAll(keepingCapacity: true)
        instanceDrawArgumentsLeaseToken = nil
        try super.encode(in: context)
        guard let gpuTransforms else {
            settledInstances = nil
            try encodeInstanceDrawArguments(in: context)
            return
        }

        let frameNumber = context.frame.frameNumber
        if encodeFrameNumber != frameNumber {
            encodesLastFrame = encodeFrameNumber == frameNumber - 1 ? encodesThisFrame : 0
            encodesThisFrame = 0
            encodeFrameNumber = frameNumber
        }
        encodesThisFrame += 1

        gpuTransformMotion.beginOccurrence(frameNumber: frameNumber)
        let world = worldMatrix * gpuTransforms.coordinateTransform.inverse
        let previous = gpuTransformMotion.record(GPUTransformHistory(source: gpuTransforms, world: world))
        guard gpuTransforms.capacity > 0 else { return }

        drawArgumentsSources.removeAll(keepingCapacity: true)
        if needsIndirectDraws(gpuTransforms) {
            if submeshes.isEmpty {
                drawArgumentsSources.append(try drawArgumentsSource(for: geometry))
            } else {
                for submesh in submeshes {
                    drawArgumentsSources.append(try drawArgumentsSource(for: submesh.geometry))
                }
            }
        }

        let leaseToken = context.recorder.storage.leaseToken
        let settles = encodesThisFrame == 1 && encodesLastFrame == 1
            && Self.isSame(previous.source, gpuTransforms) && previous.world == world
        guard settles else {
            settledInstances = nil
            let matrices = try context.allocate(length: MemoryLayout<InstanceMatrixUniforms>.stride * gpuTransforms.capacity)
            var arguments = ContiguousArray<(buffer: MTLBuffer, offset: Int)>()
            for _ in drawArgumentsSources {
                arguments.append(try context.allocate(length: MemoryLayout<MTLDrawIndexedPrimitivesIndirectArguments>.stride))
            }
            let encoder = try makeComputeEncoder(context)
            encodeMatrices(gpuTransforms, previous: previous, world: world, into: matrices, encoder: encoder)
            for (source, destination) in zip(drawArgumentsSources, arguments) {
                encodeDrawArguments(source, transforms: gpuTransforms, into: destination, encoder: encoder)
            }
            encoder.endEncoding()
            gpuInstanceSnapshot = (matrices.buffer, matrices.offset, leaseToken)
            gpuDrawArguments.append(contentsOf: arguments)
            return
        }

        if let settled = settledInstances, Self.isSame(settled.source, gpuTransforms), settled.world == world,
           settled.elements.count == drawArgumentsSources.count,
           zip(settled.elements, drawArgumentsSources).allSatisfy({ $0.isSame(as: $1) }) {
            gpuInstanceSnapshot = (settled.buffer, 0, leaseToken)
            gpuDrawArguments.append(contentsOf: settled.drawArguments)
            return
        }

        // A new buffer each time they settle: an earlier one may still be in a frame the GPU draws.
        let matricesLength = MemoryLayout<InstanceMatrixUniforms>.stride * gpuTransforms.capacity
        let argumentsStride = MemoryLayout<MTLDrawIndexedPrimitivesIndirectArguments>.stride
        let buffer = try self.context.gpuAllocator.makeBuffer(length: matricesLength + argumentsStride * drawArgumentsSources.count,
                                                         memoryClass: .gpuOnly, label: "\(label) Settled Instances")
        let encoder = try makeComputeEncoder(context)
        encodeMatrices(gpuTransforms, previous: previous, world: world, into: (buffer, 0), encoder: encoder)
        var drawArguments = ContiguousArray<(buffer: MTLBuffer, offset: Int)>()
        for (index, source) in drawArgumentsSources.enumerated() {
            let arguments = (buffer: buffer, offset: matricesLength + argumentsStride * index)
            encodeDrawArguments(source, transforms: gpuTransforms, into: arguments, encoder: encoder)
            drawArguments.append(arguments)
        }
        encoder.endEncoding()
        settledInstances = SettledInstances(source: gpuTransforms, world: world, elements: drawArgumentsSources,
                                            buffer: buffer, drawArguments: drawArguments)
        gpuInstanceSnapshot = (buffer, 0, leaseToken)
        gpuDrawArguments.append(contentsOf: drawArguments)
    }

    /// Matrices the CPU gave, drawn on geometry with a GPU-written count. That count's draw
    /// arguments are the geometry's own, written for one instance, and an indirect draw takes its
    /// instance count from them alone. So each element gets arguments of its own in this
    /// recording's arena: the instance count written here, and the vertex or index count the GPU
    /// wrote copied in by the GPU, with no readback. Geometry with a count the CPU knows draws
    /// directly and needs none.
    private func encodeInstanceDrawArguments(in context: EncodingContext) throws {
        guard geometry.drawArguments != nil || geometry.indexedDrawArguments != nil else { return }
        let instances = min(drawCount.map { min($0, instanceCount) } ?? instanceCount, Int(UInt32.max))
        guard instances > 0 else { return }

        drawArgumentsSources.removeAll(keepingCapacity: true)
        if submeshes.isEmpty {
            drawArgumentsSources.append(try drawArgumentsSource(for: geometry))
        } else {
            for submesh in submeshes {
                drawArgumentsSources.append(try drawArgumentsSource(for: submesh.geometry))
            }
        }

        var blitEncoder: MTLBlitCommandEncoder?
        for source in drawArgumentsSources {
            // As MTLDrawIndexedPrimitivesIndirectArguments; a draw that isn't indexed reads the
            // first four as MTLDrawPrimitivesIndirectArguments. Both start with the element count.
            let arguments = try context.allocate(length: MemoryLayout<MTLDrawIndexedPrimitivesIndirectArguments>.stride)
            let record = (arguments.buffer.contents() + arguments.offset).bindMemory(to: UInt32.self, capacity: 5)
            record[0] = UInt32(source.count)
            record[1] = UInt32(instances)
            record[2] = 0
            record[3] = 0
            record[4] = 0
            if let geometryArguments = source.geometryArguments {
                if blitEncoder == nil {
                    guard let encoder = context.commandBuffer.makeBlitCommandEncoder() else {
                        throw GPUInstanceTransforms.TransformError.encodingFailed
                    }
                    encoder.label = "Instance Draw Arguments"
                    blitEncoder = encoder
                }
                blitEncoder?.copy(from: geometryArguments, sourceOffset: source.geometryArgumentsOffset,
                                  to: arguments.buffer, destinationOffset: arguments.offset, size: MemoryLayout<UInt32>.stride)
            }
            gpuDrawArguments.append(arguments)
        }
        blitEncoder?.endEncoding()
        instanceDrawArgumentsLeaseToken = context.recorder.storage.leaseToken
    }

    /// The mesh's compute pass for its matrices and draw arguments; the caller ends it.
    private func makeComputeEncoder(_ context: EncodingContext) throws -> MTLComputeCommandEncoder {
        guard let encoder = context.commandBuffer.makeComputeCommandEncoder() else { throw GPUInstanceTransforms.TransformError.encodingFailed }
        encoder.label = "Instance Transforms"
        return encoder
    }

    /// Each instance's model, normal and previous model matrices, from `source` in `world`.
    private func encodeMatrices(_ source: GPUTransformSource, previous: GPUTransformHistory, world: simd_float4x4,
                                into destination: (buffer: MTLBuffer, offset: Int), encoder: MTLComputeCommandEncoder) {
        let layout = source.transforms.layout
        var uniforms = GPUInstanceTransforms.Uniforms(worldMatrix: world,
                                                      previousWorldMatrix: previous.world,
                                                      coordinateTransform: source.coordinateTransform,
                                                      previousCoordinateTransform: previous.source.coordinateTransform,
                                                      capacity: UInt32(source.capacity),
                                                      stride: UInt32(layout.byteStride),
                                                      offset: UInt32(layout.byteOffset),
                                                      hasGPUCount: source.liveCount == nil ? 0 : 1,
                                                      previousCapacity: UInt32(previous.source.capacity),
                                                      previousStride: UInt32(previous.source.transforms.layout.byteStride),
                                                      previousOffset: UInt32(previous.source.transforms.layout.byteOffset),
                                                      previousHasGPUCount: previous.source.liveCount == nil ? 0 : 1)
        let pipeline = source.pipelines.transforms
        encoder.setComputePipelineState(pipeline)
        encoder.setBuffer(source.transforms.buffer, offset: 0, index: 0)
        encoder.setBuffer(destination.buffer, offset: destination.offset, index: 1)
        encoder.setBytes(&uniforms, length: MemoryLayout<GPUInstanceTransforms.Uniforms>.stride, index: 2)
        // Without a GPU count, the transforms stand in; the kernel never reads them as one.
        encoder.setBuffer(source.liveCount?.buffer ?? source.transforms.buffer, offset: source.liveCount?.offset ?? 0, index: 3)
        encoder.setBuffer(previous.source.transforms.buffer, offset: 0, index: 4)
        encoder.setBuffer(previous.source.liveCount?.buffer ?? previous.source.transforms.buffer,
                          offset: previous.source.liveCount?.offset ?? 0, index: 5)
        encoder.dispatchThreads(MTLSize(width: source.capacity, height: 1, depth: 1),
                                threadsPerThreadgroup: MTLSize(width: min(pipeline.maxTotalThreadsPerThreadgroup, 64), height: 1, depth: 1))
    }

    /// What `elements`' draw arguments are made from.
    private func drawArgumentsSource(for elements: Geometry) throws -> DrawArgumentsSource {
        guard geometry.tessellationDescriptor == nil else { throw GPUInstanceTransforms.TransformError.unsupportedGeometry }
        let indexed = elements.indexBuffer != nil
        let count = indexed ? elements.indexCount : geometry.vertexCount
        guard count <= Int(UInt32.max) else { throw GPUInstanceTransforms.TransformError.unsupportedLayout }
        if elements === geometry, let indexedArguments = geometry.indexedDrawArguments, indexed {
            return DrawArgumentsSource(count: count, geometryArguments: indexedArguments.buffer, geometryArgumentsOffset: indexedArguments.offset)
        }
        if elements === geometry, let arguments = geometry.drawArguments, !indexed {
            return DrawArgumentsSource(count: count, geometryArguments: arguments.buffer, geometryArgumentsOffset: arguments.offset)
        }
        return DrawArgumentsSource(count: count, geometryArguments: nil, geometryArgumentsOffset: 0)
    }

    private func encodeDrawArguments(_ elements: DrawArgumentsSource, transforms source: GPUTransformSource,
                                     into destination: (buffer: MTLBuffer, offset: Int), encoder: MTLComputeCommandEncoder) {
        encoder.setComputePipelineState(source.pipelines.arguments)
        encoder.setBuffer(destination.buffer, offset: destination.offset, index: 0)
        encoder.setBuffer(source.liveCount?.buffer ?? source.transforms.buffer, offset: source.liveCount?.offset ?? 0, index: 1)
        encoder.setBuffer(elements.geometryArguments ?? source.transforms.buffer, offset: elements.geometryArgumentsOffset, index: 2)
        var uniforms = SIMD4<UInt32>(UInt32(elements.count), UInt32(source.capacity), elements.geometryArguments == nil ? 0 : 1,
                                     source.liveCount == nil ? 0 : 1)
        encoder.setBytes(&uniforms, length: MemoryLayout<SIMD4<UInt32>>.stride, index: 3)
        encoder.dispatchThreads(MTLSize(width: 1, height: 1, depth: 1), threadsPerThreadgroup: MTLSize(width: 1, height: 1, depth: 1))
    }

    override public func draw(in context: RenderableDrawContext) throws {
        if let gpuTransforms {
            // Only matrices made for this recording: never another's, nor none.
            guard gpuTransforms.capacity > 0, let snapshot = gpuInstanceSnapshot, snapshot.leaseToken == context.recorder.storage.leaseToken else { return }
            try context.setVertexBuffer(snapshot.buffer, offset: snapshot.offset, index: .InstanceMatrixUniforms)
            try drawMesh(in: context, instanceCount: gpuTransforms.capacity, indirectArguments: gpuDrawArguments)
            return
        }
        // Nothing to draw without matrices for every instance, or with a draw count of zero.
        guard instanceCount > 0, instanceMatricesUniforms.count >= instanceCount else { return }
        let instances = try instanceSnapshot(recorder: context.recorder)
        try context.setVertexBuffer(instances.buffer, offset: instances.offset, index: .InstanceMatrixUniforms)
        // Geometry with a GPU-written count draws with the arguments `encode(in:)` made for this recording.
        let isEncodedForThisRecording = instanceDrawArgumentsLeaseToken == context.recorder.storage.leaseToken
        try drawMesh(in: context, instanceCount: drawCount.map { min($0, instanceCount) } ?? instanceCount,
                     indirectArguments: isEncodedForThisRecording ? gpuDrawArguments : [])
    }

    // MARK: - Intersections

    /// The instances' box in the mesh's space; nil when the geometry's box or the instances'
    /// transforms aren't known on the CPU.
    override public func computeLocalBounds() -> Bounds? {
        if let gpuTransforms {
            return knownGPUTransformBounds(gpuTransforms)
        }
        guard let geometryBounds = bounds else { return nil }
        var result = createBounds()
        for i in 0 ..< instanceCount {
            result = mergeBounds(result, transformBounds(geometryBounds, getMatrixAt(index: i)))
        }
        return result
    }

    /// What the instances draw, in world space: what culling judges.
    override public func computeOwnWorldBounds(_ own: Bounds?) -> Bounds? {
        if let gpuTransforms {
            // The instances' box in the mesh's space, boxed again in the world: never smaller
            // than the instances, so nothing seen is culled.
            return knownGPUTransformBounds(gpuTransforms).map { transformBounds($0, worldMatrix) }
        }
        guard let own else { return nil }
        var result = createBounds()
        for i in 0 ..< instanceCount {
            result = mergeBounds(result, transformBounds(own, getWorldMatrixAt(index: i)))
        }
        return result
    }

    override public func intersects(ray: Ray) -> Bool {
        guard let bounds else { return false }
        for i in 0 ..< instanceCount {
            if rayBoundsIntersect(getWorldMatrixAt(index: i).inverse.act(ray), bounds) {
                return true
            }
        }
        return false
    }

    override open func intersect(
        ray: Ray,
        intersections: inout [RaycastResult],
        options: RaycastOptions
    ) -> Bool {
        guard visible || options.invisible, intersects(ray: ray) else { return false }

        var geometryIntersections = [IntersectionResult]()

        var instanceIntersections = [Int]()
        for i in 0 ..< instanceCount {
            let preCount = geometryIntersections.count
            geometry.intersect(
                ray: getWorldMatrixAt(index: i).inverse.act(ray),
                intersections: &geometryIntersections
            )
            let postCount = geometryIntersections.count

            for i in preCount ..< postCount {
                instanceIntersections.append(i)
            }
        }

        var results = [RaycastResult]()
        for (instance, intersection) in zip(instanceIntersections, geometryIntersections) {
            let raycastResult = RaycastResult(
                barycentricCoordinates: intersection.barycentricCoordinates,
                distance: intersection.distance,
                normal: intersection.normal,
                position: simd_make_float3(getWorldMatrixAt(index: instance) * simd_make_float4(intersection.position, 1.0)),
                primitiveIndex: intersection.primitiveIndex,
                object: self,
                submesh: nil,
                instance: instance
            )

            if options.first {
                intersections.append(raycastResult)
                return true
            }
            else {
                results.append(raycastResult)
            }
        }

        intersections.append(contentsOf: results)

        if options.recursive {
            for child in children {
                if child.intersect(
                    ray: ray,
                    intersections: &intersections,
                    options: options
                ) && options.first {
                    return true
                }
            }
        }

        return results.count > 0
    }

}
