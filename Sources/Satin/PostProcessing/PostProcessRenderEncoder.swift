//
//  PostProcessRenderEncoder.swift
//  Satin
//
//  Created by OpenAI on 7/29/26.
//

import Metal
import simd

open class PostProcessRenderEncoder {
    public var label = "Satin PostProcessRenderEncoder"

    public let context: Context
    public let colorPixelFormat: MTLPixelFormat
    public let depthPixelFormat: MTLPixelFormat
    public let stencilPixelFormat: MTLPixelFormat

    public var size: (width: Float, height: Float) = (0, 0) {
        didSet {
            guard oldValue.width != size.width || oldValue.height != size.height else { return }
            updateViewport()
            updateColorTexture = true
        }
    }

    public var viewport = MTLViewport()
    public var clearColor: MTLClearColor
    public var colorLoadAction: MTLLoadAction
    public var colorStoreAction: MTLStoreAction
    public var frameBufferOnly: Bool {
        didSet {
            guard oldValue != frameBufferOnly else { return }
            updateColorTexture = true
        }
    }

    /// Per-draw storage: the mesh's vertex uniforms in the arena, its packets in leased storage.
    private lazy var frameArena = FrameArena(allocator: context.gpuAllocator, label: "\(label) Frame Arena")
    private let packetStoragePool = PacketStoragePool()
    private var updateColorTexture = true
    /// The texture a pass draws into when its descriptor supplies none.
    public private(set) var colorTexture: MTLTexture?

    private func colorAttachment(_ renderPassDescriptor: MTLRenderPassDescriptor) -> MTLRenderPassColorAttachmentDescriptor {
        guard let attachment = renderPassDescriptor.colorAttachments[0] else {
            preconditionFailure("PostProcessRenderEncoder requires color attachment 0.")
        }
        return attachment
    }

    public init(
        label: String = "Satin PostProcessRenderEncoder",
        context: Context,
        colorPixelFormat: MTLPixelFormat,
        depthPixelFormat: MTLPixelFormat = .invalid,
        stencilPixelFormat: MTLPixelFormat = .invalid,
        clearColor: simd_float4 = .init(0, 0, 0, 1),
        colorLoadAction: MTLLoadAction = .clear,
        colorStoreAction: MTLStoreAction = .store,
        frameBufferOnly: Bool = true
    ) {
        self.label = label
        self.context = context
        self.colorPixelFormat = colorPixelFormat
        self.depthPixelFormat = depthPixelFormat
        self.stencilPixelFormat = stencilPixelFormat
        self.clearColor = MTLClearColor(clearColor)
        self.colorLoadAction = colorLoadAction
        self.colorStoreAction = colorStoreAction
        self.frameBufferOnly = frameBufferOnly
    }

    public convenience init(
        label: String = "Satin PostProcessRenderEncoder",
        context: Context,
        clearColor: simd_float4 = .init(0, 0, 0, 1),
        colorLoadAction: MTLLoadAction = .clear,
        colorStoreAction: MTLStoreAction = .store,
        frameBufferOnly: Bool = true
    ) {
        self.init(
            label: label,
            context: context,
            colorPixelFormat: context.colorPixelFormat,
            depthPixelFormat: context.depthPixelFormat,
            stencilPixelFormat: context.stencilPixelFormat,
            clearColor: clearColor,
            colorLoadAction: colorLoadAction,
            colorStoreAction: colorStoreAction,
            frameBufferOnly: frameBufferOnly
        )
    }

    open func resize(_ size: (width: Float, height: Float)) {
        self.size = size
    }

    open func draw(
        frame: FrameTime,
        renderPassDescriptor: MTLRenderPassDescriptor,
        commandBuffer: MTLCommandBuffer,
        mesh: Mesh,
        camera: Camera,
        renderTarget: MTLTexture
    ) throws {
        let colorAttachment = colorAttachment(renderPassDescriptor)
        let originalTexture = colorAttachment.texture
        let originalResolveTexture = colorAttachment.resolveTexture
        defer {
            colorAttachment.texture = originalTexture
            colorAttachment.resolveTexture = originalResolveTexture
        }

        // The pass takes its sample count from this target, so a single-sample image is drawn into directly
        colorAttachment.texture = renderTarget

        try draw(
            frame: frame,
            renderPassDescriptor: renderPassDescriptor,
            commandBuffer: commandBuffer,
            mesh: mesh,
            camera: camera
        )
    }

    open func draw(
        frame: FrameTime,
        renderPassDescriptor: MTLRenderPassDescriptor,
        commandBuffer: MTLCommandBuffer,
        mesh: Mesh,
        camera: Camera
    ) throws {
        try draw(
            frame: frame,
            renderPassDescriptor: renderPassDescriptor,
            commandBuffer: commandBuffer,
            mesh: mesh,
            cameras: [camera],
            viewports: [viewport]
        )
    }

    open func draw(
        frame: FrameTime,
        renderPassDescriptor: MTLRenderPassDescriptor,
        commandBuffer: MTLCommandBuffer,
        mesh: Mesh,
        cameras: [Camera],
        viewports: [MTLViewport],
        viewMappings: [MTLVertexAmplificationViewMapping] = [],
        renderTarget: MTLTexture
    ) throws {
        let colorAttachment = colorAttachment(renderPassDescriptor)
        let originalTexture = colorAttachment.texture
        let originalResolveTexture = colorAttachment.resolveTexture
        defer {
            colorAttachment.texture = originalTexture
            colorAttachment.resolveTexture = originalResolveTexture
        }

        // The pass takes its sample count from this target, so a single-sample image is drawn into directly
        colorAttachment.texture = renderTarget

        try draw(
            frame: frame,
            renderPassDescriptor: renderPassDescriptor,
            commandBuffer: commandBuffer,
            mesh: mesh,
            cameras: cameras,
            viewports: viewports,
            viewMappings: viewMappings
        )
    }

    open func draw(
        frame: FrameTime,
        renderPassDescriptor: MTLRenderPassDescriptor,
        commandBuffer: MTLCommandBuffer,
        mesh: Mesh,
        cameras: [Camera],
        viewports: [MTLViewport],
        viewMappings: [MTLVertexAmplificationViewMapping] = []
    ) throws {
        let sealed = try prepareSubmission(frame: frame, renderPassDescriptor: renderPassDescriptor, mesh: mesh, cameras: cameras,
                                       viewports: viewports, viewMappings: viewMappings, preparationCommandBuffer: commandBuffer)
        try sealed.encode(into: commandBuffer)
    }

    /// Captures a postprocess pass without a command buffer. Custom GPU preparation must be
    /// scheduled separately before this pass; draw(...) retains its automatic immediate hooks.
    public func seal(frame: FrameTime, renderPassDescriptor: MTLRenderPassDescriptor, mesh: Mesh,
                     cameras: [Camera], viewports: [MTLViewport], viewMappings: [MTLVertexAmplificationViewMapping] = []) throws -> SealedSubmission {
        try prepareSubmission(frame: frame, renderPassDescriptor: renderPassDescriptor, mesh: mesh, cameras: cameras,
                          viewports: viewports, viewMappings: viewMappings, preparationCommandBuffer: nil)
    }

    private func prepareSubmission(frame: FrameTime, renderPassDescriptor inputDescriptor: MTLRenderPassDescriptor, mesh: Mesh,
                                   cameras: [Camera], viewports: [MTLViewport], viewMappings: [MTLVertexAmplificationViewMapping],
                                   preparationCommandBuffer: MTLCommandBuffer?) throws -> SealedSubmission {
        let descriptor = inputDescriptor.privateCopy()
        prepare(descriptor)
        let renderContext = self.renderContext(sampleCount: self.colorAttachment(descriptor).texture?.sampleCount ?? 1)
        let lease = frameArena.lease(frame: frame)
        let recorder = PacketRecorder(storage: packetStoragePool.lease(), lease: lease)
        var didRecord = false
        defer {
            if !didRecord {
                lease.finishRecording()
                packetStoragePool.returnStorage(recorder.storage)
            }
        }
        for camera in cameras { camera.update() }
        let views = cameras.enumerated().map { index, camera in
            RenderView(camera: camera, viewport: viewports.isEmpty ? .zero : viewports[min(index, viewports.count - 1)].float4, frame: frame)
        }
        mesh.update()
        if let commandBuffer = preparationCommandBuffer {
            try mesh.encode(in: EncodingContext(commandBuffer: commandBuffer, frame: frame, views: views, recorder: recorder))
        }
        mesh.beginOccurrence(frame: frame)
        let packets = try recorder.record(mesh, renderContext: renderContext, pass: .color, materialPass: .all, views: views)
        var pass = RecordedRenderPass(descriptor: descriptor, label: label, viewports: viewports,
                                      amplificationCount: context.vertexAmplificationCount, viewMappings: viewMappings)
        pass.commands.append(.range(packets, viewIndex: 0))
        didRecord = true
        return SealedSubmission(frame: frame, recorder: recorder, lease: lease, pool: packetStoragePool, passes: [pass])
    }

    /// A post-process pass draws at its target's sample count, not the context's: a full-screen quad
    /// covers every sample, so multisampling it costs memory and changes nothing. A pass given a
    /// single-sample texture, or none, draws single-sample into it or into `colorTexture`. A pass
    /// given a multisample texture, such as a multisampled view's, resolves it, into `colorTexture`
    /// when the descriptor names no resolve texture.
    private func prepare(_ renderPassDescriptor: MTLRenderPassDescriptor) {
        let colorAttachment = colorAttachment(renderPassDescriptor)
        let wantsStore = colorStoreAction == .store || colorStoreAction == .storeAndMultisampleResolve

        if let texture = colorAttachment.texture, texture.sampleCount > 1 {
            if colorAttachment.resolveTexture == nil {
                setupColorTexture()
                colorAttachment.resolveTexture = colorTexture
            }

            // A memoryless texture keeps nothing past the pass, so only its resolve can be stored
            colorAttachment.storeAction = wantsStore && texture.storageMode != .memoryless
                ? .storeAndMultisampleResolve
                : .multisampleResolve
        }
        else {
            if colorAttachment.texture == nil {
                setupColorTexture()
                colorAttachment.texture = colorTexture
            }

            colorAttachment.storeAction = wantsStore ? .store : .dontCare
        }

        colorAttachment.loadAction = colorLoadAction
        colorAttachment.clearColor = clearColor

        renderPassDescriptor.renderTargetWidth = colorAttachment.resolveTexture?.width ?? colorAttachment.texture?.width ?? Int(size.width)
        renderPassDescriptor.renderTargetHeight = colorAttachment.resolveTexture?.height ?? colorAttachment.texture?.height ?? Int(size.height)

        if depthPixelFormat == .invalid {
            renderPassDescriptor.depthAttachment.texture = nil
            renderPassDescriptor.depthAttachment.resolveTexture = nil
        }

        if stencilPixelFormat == .invalid {
            renderPassDescriptor.stencilAttachment.texture = nil
            renderPassDescriptor.stencilAttachment.resolveTexture = nil
        }
    }

    /// The forward context for this encoder's formats, which never change, at the context's sample count.
    lazy var forwardRenderContext = makeForwardRenderContext(sampleCount: context.sampleCount)

    /// The forward context for single-sample targets, which every image a post-process makes is.
    lazy var singleSampleRenderContext = context.sampleCount == 1 ? forwardRenderContext : makeForwardRenderContext(sampleCount: 1)

    private func makeForwardRenderContext(sampleCount: Int) -> Context {
        Context(
            device: context.device,
            sampleCount: sampleCount,
            colorPixelFormat: colorPixelFormat,
            depthPixelFormat: depthPixelFormat,
            stencilPixelFormat: stencilPixelFormat,
            vertexAmplificationCount: context.vertexAmplificationCount,
            maxBuffersInFlight: context.maxBuffersInFlight,
            renderingMode: .forward,
            activeOutputs: .color,
            alphaOitEnabled: false,
            albedoPixelFormat: context.albedoPixelFormat,
            normalsPixelFormat: context.normalsPixelFormat,
            pbrPixelFormat: context.pbrPixelFormat,
            velocityPixelFormat: context.velocityPixelFormat,
            emissivePixelFormat: context.emissivePixelFormat,
            gpuAllocator: context.gpuAllocator
        )
    }

    /// The render context whose pipelines match a target of this many samples.
    private func renderContext(sampleCount: Int) -> Context {
        if sampleCount == 1 { return singleSampleRenderContext }
        precondition(sampleCount == context.sampleCount,
                     "\(label) was given a \(sampleCount)-sample target; it draws single-sample or at its context's \(context.sampleCount) samples.")
        return forwardRenderContext
    }

    private func setupColorTexture() {
        guard updateColorTexture, colorPixelFormat != .invalid, size.width > 0, size.height > 0 else { return }

        let descriptor = MTLTextureDescriptor.texture2DDescriptor(
            pixelFormat: colorPixelFormat,
            width: Int(size.width),
            height: Int(size.height),
            mipmapped: false
        )
        descriptor.sampleCount = 1
        descriptor.usage = frameBufferOnly ? .renderTarget : [.renderTarget, .shaderRead, .shaderWrite]
        // The pass stores or resolves into this texture, so it needs memory
        descriptor.storageMode = .private

        colorTexture = context.device.makeTexture(descriptor: descriptor)
        colorTexture?.label = label + " Color Texture"
        updateColorTexture = false
    }

    private func updateViewport() {
        viewport = MTLViewport(
            originX: 0,
            originY: 0,
            width: Double(size.width),
            height: Double(size.height),
            znear: 0,
            zfar: 1
        )
    }
}
