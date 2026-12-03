//
//  EncodingContext.swift
//  Satin
//

import Metal

/// What an object's `encode(in:)` encodes GPU work with: the submission's command buffer, frame and
/// views, and storage in its frame arena. Work written to a slice allocated here stays valid, and
/// distinct from any other encode's, until the command buffer completes, so encoding one object
/// twice before either draw executes never overwrites the first result.
public struct EncodingContext {
    /// The submission's command buffer. Reading it ends the shared compute encoder, so an encoder
    /// made from it is the only one open.
    public var commandBuffer: MTLCommandBuffer {
        sharedCompute.end()
        return storedCommandBuffer
    }
    public let frame: FrameTime
    /// The submission's views: the cameras as they were when it was made, as its draws see them.
    public let views: [RenderView]
    let recorder: PacketRecorder
    private let preparation: Int
    private let storedCommandBuffer: MTLCommandBuffer
    private let sharedCompute = SharedComputeEncoder()

    init(commandBuffer: MTLCommandBuffer, frame: FrameTime, views: [RenderView], recorder: PacketRecorder) {
        self.storedCommandBuffer = commandBuffer
        self.frame = frame
        self.views = views
        self.recorder = recorder
        preparation = recorder.beginPreparation()
    }

    /// `length` bytes, aligned for any buffer binding, valid until the command buffer completes.
    public func allocate(length: Int) throws -> (buffer: MTLBuffer, offset: Int) {
        let slice = try recorder.allocate(length: length)
        recorder.retainArena(for: preparation, untilCompleted: storedCommandBuffer)
        return (buffer: slice.buffer, offset: slice.offset)
    }

    /// A compute encoder shared by every object that encodes through this, so many small dispatches,
    /// such as each part's instance matrices, take one pass instead of one each. It stays open until
    /// `commandBuffer` is read or the preparation ends; don't end it yourself. Dispatches run in order.
    public func sharedComputeEncoder() throws -> MTLComputeCommandEncoder {
        if let encoder = sharedCompute.encoder { return encoder }
        guard let encoder = storedCommandBuffer.makeComputeCommandEncoder() else { throw EncodingContextError.encoderUnavailable }
        encoder.label = "Shared Compute"
        sharedCompute.encoder = encoder
        return encoder
    }

    /// Ends the shared compute encoder, if open. Satin's own preparation calls this once every object
    /// has encoded; a caller of `SubmissionBuilder.encodingContext(commandBuffer:)` calls it before
    /// encoding anything else into the command buffer, or committing it.
    public func endSharedComputeEncoding() {
        sharedCompute.end()
    }
}

public enum EncodingContextError: Error {
    case encoderUnavailable
}

/// The open shared encoder; a class so every copy of the context sees the same one.
private final class SharedComputeEncoder {
    var encoder: MTLComputeCommandEncoder?

    func end() {
        encoder?.endEncoding()
        encoder = nil
    }
}
