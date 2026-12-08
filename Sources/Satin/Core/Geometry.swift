//
//  Geometry.swift
//
//
//  Created by Reza Ali on 7/13/23.
//

import Combine
import Foundation
import Metal

#if SWIFT_PACKAGE
import SatinCore
#endif

// add on change publishers for vertex & index data

/// Describes whether geometry data is expected to change after initial upload. Every content change
/// uploads into a new buffer today, so a recorded draw keeps the contents it was recorded with;
/// dynamic geometry is where uploading into the frame arena instead would pay off.
public enum GeometryMutability {
    case staticData
    case dynamicData
}

/// How a geometry divides into rigid pieces: the pieces of a cut, glyphs of text, islands of a mesh.
/// A piece may contain pieces (a word holds glyphs; a piece of a first cut holds the pieces of a
/// second), stored flat as in glTF and USD skeletons: piece `i` is index `i` in every array, and
/// each piece names its parent.
///
/// Contract with the geometry that carries it:
/// - Every vertex belongs to exactly one lowest-level piece and carries that piece's index as its
///   joint (JointIndices x, JointWeights 1). A pose is then one matrix per piece, a model-space
///   delta from rest; a parent's matrix composes into its children's.
/// - Vertices are laid out depth-first, so each piece's range covers its whole subtree: a parent
///   spans its children, and a lowest-level piece spans its own vertices.
/// - Everything is in the geometry's local space and units.
///
/// Built once by whatever makes the pieces and given to the geometry with `Geometry.setPieces(_:)`,
/// which writes the joints; new pieces are a new value.
/// The initializer checks the hierarchy, sizes and piece count; `Geometry.setPieces(_:)` checks
/// that the ranges fit the geometry. Neither checks that every vertex belongs to a piece.
public struct GeometryPieces: Equatable {
    /// What `sizes` measures: closed pieces have volume; open ones, such as flat text, area.
    public enum SizeMeasure: Equatable {
        case volume
        case area
    }

    /// One piece, read across the arrays.
    public struct Piece: Equatable {
        public let center: simd_float3
        public let size: Float
        public let parentIndex: Int
        public let vertexRange: Range<Int>
    }

    public enum ValidationError: Error, Equatable {
        /// The arrays do not all have one entry per piece.
        case mismatchedCounts
        /// A parent index is out of range or not before its child.
        case parentNotBeforeChild(piece: Int)
        /// A piece's vertices are not inside its parent's.
        case rangeOutsideParent(piece: Int)
        /// Siblings' vertices overlap or are out of order.
        case siblingsOverlap(piece: Int)
        /// A size is negative or not finite.
        case invalidSize(piece: Int)
        /// A parent's size is not the sum of its children's.
        case parentSizeMismatch(piece: Int)
        /// More pieces than UShort joint indices can name.
        case tooManyPieces
    }

    /// Each piece's parent in these same arrays, or -1 for a top-level piece. Parents come
    /// before their children.
    public let parentIndices: [Int]
    /// Each piece's pivot at rest.
    public let centers: [simd_float3]
    /// Each piece's volume or area (see `sizeMeasure`); a parent's is the sum of its children's.
    public let sizes: [Float]
    public let sizeMeasure: SizeMeasure
    /// Each piece's vertices, covering its whole subtree.
    public let vertexRanges: [Range<Int>]

    public var count: Int { parentIndices.count }

    /// The pieces no piece names as its parent, in order: the ones vertices belong to.
    public var lowestLevelIndices: [Int] {
        var hasChildren = [Bool](repeating: false, count: count)
        for parentIndex in parentIndices where parentIndex >= 0 { hasChildren[parentIndex] = true }
        return parentIndices.indices.filter { !hasChildren[$0] }
    }

    public subscript(index: Int) -> Piece {
        Piece(center: centers[index], size: sizes[index], parentIndex: parentIndices[index], vertexRange: vertexRanges[index])
    }

    public init(parentIndices: [Int], centers: [simd_float3], sizes: [Float], sizeMeasure: SizeMeasure, vertexRanges: [Range<Int>]) throws {
        let count = parentIndices.count
        guard centers.count == count, sizes.count == count, vertexRanges.count == count else { throw ValidationError.mismatchedCounts }
        guard count <= Int(UInt16.max) + 1 else { throw ValidationError.tooManyPieces }

        var childSizeSums = [Float](repeating: 0, count: count)
        var hasChildren = [Bool](repeating: false, count: count)
        // The end of the last sibling seen under each parent (top level keyed by -1).
        var lastSiblingEnd: [Int: Int] = [:]
        for piece in 0..<count {
            let size = sizes[piece]
            guard size.isFinite, size >= 0 else { throw ValidationError.invalidSize(piece: piece) }
            let parent = parentIndices[piece]
            guard parent == -1 || (parent >= 0 && parent < piece) else { throw ValidationError.parentNotBeforeChild(piece: piece) }
            let range = vertexRanges[piece]
            if parent >= 0 {
                let parentRange = vertexRanges[parent]
                guard range.lowerBound >= parentRange.lowerBound, range.upperBound <= parentRange.upperBound else {
                    throw ValidationError.rangeOutsideParent(piece: piece)
                }
                childSizeSums[parent] += size
                hasChildren[parent] = true
            }
            if let previousEnd = lastSiblingEnd[parent], range.lowerBound < previousEnd { throw ValidationError.siblingsOverlap(piece: piece) }
            lastSiblingEnd[parent] = range.upperBound
        }
        for piece in 0..<count where hasChildren[piece] {
            let tolerance = max(abs(sizes[piece]), abs(childSizeSums[piece])) * 1e-4 + 1e-12
            guard abs(sizes[piece] - childSizeSums[piece]) <= tolerance else { throw ValidationError.parentSizeMismatch(piece: piece) }
        }

        self.parentIndices = parentIndices
        self.centers = centers
        self.sizes = sizes
        self.sizeMeasure = sizeMeasure
        self.vertexRanges = vertexRanges
    }
}

open class Geometry {
    public var id: String = UUID().uuidString

    public let context: Context

    // MARK: - Mutability

    public var mutability: GeometryMutability = .staticData {
        didSet {
            if mutability != oldValue {
                _updateVertexBuffers = true
            }
        }
    }

    private var vertexBufferOffsets: [VertexBufferIndex: Int] = [:] {
        didSet { vertexBufferBindingsAreCurrent = false }
    }

    /// `vertexBuffers` with their offsets, flattened in slot order when either changes, so each
    /// draw walks an array instead of iterating a dictionary and looking up every offset.
    private var vertexBufferBindings = ContiguousArray<(index: VertexBufferIndex, buffer: MTLBuffer, offset: Int)>()
    private var vertexBufferBindingsAreCurrent = false
    private var indexBufferOffset = 0

    public var windingOrder: MTLWinding = .counterClockwise {
        didSet { if windingOrder != oldValue { storedContentRevision &+= 1 } }
    }
    public var primitiveType: MTLPrimitiveType = .triangle {
        didSet {
            if primitiveType != oldValue, primitiveType != .triangle {
                updateBVH = true
            }
            if primitiveType != oldValue { storedContentRevision &+= 1 }
        }
    }

    // MARK: - Content Revision

    private var storedContentRevision: UInt64 = 0
    /// The pose of `jointPalette` that `contentRevision` last counted, so a pose change counts once,
    /// when read. Replacing the palette counts as a change of its own and records the new pose.
    private var revisionPoseVersion = 0

    /// Goes up whenever anything a draw or a reader would see changes: attributes and their
    /// buffers' contents, indices, draw arguments, supplied bounds, primitive type, winding, pieces,
    /// the joint palette and its pose. Equal values mean the same content, so a holder of the same
    /// geometry can tell whether it changed without comparing it. Never goes down.
    open var contentRevision: UInt64 {
        if let jointPalette, jointPalette.poseVersion != revisionPoseVersion {
            revisionPoseVersion = jointPalette.poseVersion
            storedContentRevision &+= 1
        }
        return storedContentRevision
    }

    /// Records a change to what draws see and tells meshes (`onUpdate`). Every change meshes must
    /// hear of goes through here, so none happens without the revision; primitive type and winding,
    /// which meshes read as they draw, only raise the revision.
    func contentChanged() {
        storedContentRevision &+= 1
        onUpdate.send(self)
    }

    private var cachedVertexDescriptor: MTLVertexDescriptor?
    /// Check, build outside, store: building never runs inside an access to the cache.
    open var vertexDescriptor: MTLVertexDescriptor {
        if let cached = cachedVertexDescriptor { return cached }
        let descriptor = generateVertexDescriptor()
        cachedVertexDescriptor = descriptor
        return descriptor
    }

    private var internedVertexLayout = InternedVertexLayout()
    /// `vertexDescriptor`'s layout as a small integer, equal for geometries with equal layouts, so
    /// pipeline lookups don't hash the descriptor on every draw.
    public var vertexLayoutID: Int { internedVertexLayout.layoutID(for: vertexDescriptor) }
    public var tessellationDescriptor: TessellationDescriptor? { nil }

    /// Every attribute, by slot. Changed only with the typed tables below, and announced only by
    /// `attributesChanged(layoutChanged:)` once they all agree: an observer reading the vertex
    /// descriptor during a change would otherwise cache the old layout.
    private(set) var vertexAttributes: [VertexAttributeIndex: VertexAttribute] = [:] {
        didSet { positionAttribute = vertexAttributes[.Position] }
    }
    /// Depth of `changeAttributes` calls in progress: changes inside are announced once, at the end.
    private var attributeChangeDepth = 0
    /// Changes made inside `changeAttributes` not yet announced: nil for none, true when one of
    /// them changed the layout.
    private var pendingAttributeChange: Bool?
    private var bufferAttributes: [VertexAttributeIndex: BufferAttribute] = [:]
    private var interleavedAttributes: [VertexAttributeIndex: InterleavedBufferAttribute] = [:]
    /// Bound as published: never uploaded or observed, since their contents never change.
    private var publishedAttributes: [VertexAttributeIndex: PublishedAttribute] = [:]

    /// Registered with every buffer this geometry uses, which notify it through it; see
    /// `GeometryBufferObserver`. Created on first registration, so nil means none.
    private var bufferObserverStorage: GeometryBufferObserver?
    private var bufferObserver: GeometryBufferObserver {
        if let bufferObserverStorage { return bufferObserverStorage }
        let observer = GeometryBufferObserver(geometry: self)
        bufferObserverStorage = observer
        return observer
    }

    public let onUpdate = PassthroughSubject<Geometry, Never>()

    /// The position attribute, held directly so counting vertices on every draw needs no lookup.
    private var positionAttribute: VertexAttribute?
    public var vertexCount: Int { positionAttribute?.count ?? 0 }

    /// The pose of this geometry's joints. Together with `JointIndices` and `JointWeights`
    /// attributes it makes the geometry skinned: any mesh drawing it, with any standard
    /// material, moves its vertices by the palette on the GPU.
    public var jointPalette: JointPalette? {
        didSet {
            guard jointPalette !== oldValue else { return }
            // Replacing a palette changes the pose dependency even when both palettes exist.
            updateBounds = true
            revisionPoseVersion = jointPalette?.poseVersion ?? 0
            contentChanged()
        }
    }

    /// How this geometry divides into rigid pieces; nil for ordinary geometry. Set with `setPieces(_:)`.
    open var pieces: GeometryPieces? { storedPieces }
    private var storedPieces: GeometryPieces?
    /// The uniform weights `setPieces` last wrote, to recognise them when the pieces regroup.
    /// Strong: replaced by the next `setPieces`; no side table on the attribute.
    private var pieceJointWeights: Float4BufferAttribute?

    /// Divides the geometry into `pieces` and gives each vertex its lowest-level piece's index as
    /// its joint (see `GeometryPieces`), so a palette with a matrix per piece moves each on its
    /// own. Set after the positions; nil removes the pieces and their joints.
    open func setPieces(_ pieces: GeometryPieces?) {
        storedPieces = pieces
        contentChanged()
        guard let pieces else {
            removeAttribute(named: .jointIndices)
            removeAttribute(named: .jointWeights)
            return
        }
        precondition(pieces.vertexRanges.allSatisfy { $0.lowerBound >= 0 && $0.upperBound <= vertexCount },
                     "Piece vertex ranges must lie within the geometry's \(vertexCount) vertices")
        var jointIndices = [simd_ushort4](repeating: .zero, count: vertexCount)
        // Parents come before their children and span them, so a child's index overwrites its parent's.
        for (pieceIndex, vertexRange) in pieces.vertexRanges.enumerated() {
            let joint = simd_ushort4(UInt16(pieceIndex), 0, 0, 0)
            for vertex in vertexRange { jointIndices[vertex] = joint }
        }
        try! addAttribute(UShort4BufferAttribute(defaultValue: .zero, data: jointIndices), named: .jointIndices)
        // Every piece weighs (1, 0, 0, 0): regrouping the same vertices keeps the weights written last time.
        if let pieceJointWeights, getAttribute(named: .jointWeights) === pieceJointWeights, pieceJointWeights.count == vertexCount { return }
        let weights = Float4BufferAttribute(defaultValue: simd_float4(1, 0, 0, 0),
                                            data: Array(repeating: simd_float4(1, 0, 0, 0), count: vertexCount))
        try! addAttribute(weights, named: .jointWeights)
        pieceJointWeights = weights
    }

    /// Has a joint palette and the joint attributes it applies to, with a joint for every piece:
    /// a palette with fewer would be read past its end.
    open var isSkinned: Bool {
        guard let jointPalette,
              skinningSource.hasAttribute(named: .jointIndices),
              skinningSource.hasAttribute(named: .jointWeights)
        else { return false }
        return jointPalette.jointCount >= pieces?.count ?? 0
    }
    public private(set) var vertexBuffers: [VertexBufferIndex: MTLBuffer] = [:] {
        didSet { vertexBufferBindingsAreCurrent = false }
    }

    /// Has vertex data on the GPU, so a mesh can draw it.
    open var hasVertexBuffers: Bool { !vertexBuffers.isEmpty }

    private var _updateVertexBuffers = true {
        didSet {
            if _updateVertexBuffers {
                updateBounds = true
                updateBVH = true
                // Both are built from the vertices: rebuilt when next needed.
                jointRestBoundsCache = nil
                posedBVHPalette = nil
                contentChanged()
            }
        }
    }

    public internal(set) var elementBuffer: ElementBuffer? {
        didSet {
            if oldValue != elementBuffer {
                _updateIndexBuffer = true
            }
        }
    }

    public var indexType: MTLIndexType? { elementBuffer?.type }
    public var indexCount: Int { elementBuffer?.count ?? 0 }

    public private(set) var indexBuffer: MTLBuffer? {
        didSet {
            _updateIndexBuffer = false
        }
    }

    private var _updateIndexBuffer = true {
        didSet {
            if _updateIndexBuffer {
                updateBounds = true
                updateBVH = true
                contentChanged()
            }
        }
    }

    public var updateBVH = true

    private var _bvh: BVH?
    public var bvh: BVH? {
        if updateBVH, primitiveType == .triangle {
            _bvh = createBVH()
            updateBVH = false
        }
        return _bvh
    }

    public var updateBounds = true

    /// The pose used by `computeBounds`; a view may instead use its source's pose.
    var boundsPaletteDependency: JointPalette? { jointPalette }

    private var _bounds: Bounds?
    /// The box around what the geometry draws, posed when skinned; nil when it can't be known, and a
    /// mesh drawing it is then never culled. See `computeBounds()`.
    public var bounds: Bounds? {
        let palette = boundsPaletteDependency
        let poseVersion = palette?.poseVersion ?? -1
        if palette !== boundsPalette || poseVersion != boundsPoseVersion {
            updateBounds = true
        }
        if updateBounds {
            _bounds = computeBounds()
            boundsPalette = palette
            boundsPoseVersion = poseVersion
            updateBounds = false
        }
        return _bounds
    }

    /// Bounds given from outside, used instead of any computed from the positions: for positions
    /// with no CPU copy to scan, such as published ones.
    public var suppliedBounds: Bounds? {
        didSet {
            updateBounds = true
            contentChanged()
        }
    }

    // MARK: - Init

    public init(context: Context, primitiveType: MTLPrimitiveType = .triangle, windingOrder: MTLWinding = .counterClockwise) {
        self.context = context
        self.windingOrder = windingOrder
        self.primitiveType = primitiveType
        setup()
    }

    /// Draws `points` as `primitiveType`, binding their published attributes without copying them,
    /// in the order `indices` gives, or every point in order without them (see `setPoints`).
    public convenience init(context: Context, points: Points, indices: ElementBuffer? = nil, primitiveType: MTLPrimitiveType) {
        self.init(context: context, primitiveType: primitiveType)
        setPoints(points, indices: indices)
    }

    /// Every attribute's name and the slot `AttributeBindings` gave it, in the order they were
    /// added: what shaders, `location(of:)` and the draw's bindings find attributes by.
    public private(set) var attributeBindings = ContiguousArray<AttributeBinding>()
    /// `attributeBindings`' custom names as one integer (`AttributeNamesRegistry`), 0 for none.
    /// Pipelines are told apart by it, since two names in one slot share a vertex layout.
    public private(set) var attributeNamesID = 0
    /// The names the last `setPoints` added, to remove the ones the next points don't have.
    private var pointNames = ContiguousArray<AttributeName>()
    /// Reused when names are added or removed, so it allocates only as the set grows.
    private var reassignedBindings = ContiguousArray<AttributeBinding>()
    /// The last points were given an empty index list: they connect to nothing, so there is nothing to draw.
    /// Readable, for code that reads a geometry's primitives itself.
    public private(set) var drawsNothing = false
    /// The last points' GPU-written count, drawn instead of `vertexCount`, which is then only the
    /// capacity. Readable, for code that reads a geometry's vertices itself, on the GPU.
    public private(set) var drawArguments: PointsDrawArguments?
    /// How many of the last indices a GPU pass counted, drawn instead of `indexCount`, which is then
    /// only their capacity.
    public private(set) var indexedDrawArguments: IndexedDrawArguments?

    /// Draws `points` from now on, in place of whatever points, bounds and indices this geometry
    /// had: every attribute by its name. Attributes the geometry has under other names, such as
    /// pieces' joints, stay. Draws already recorded keep the points they were recorded with.
    ///
    /// `indices` are the points to draw, in order, with their own count: nil draws every point in
    /// order (as many as `points.drawArguments` counts, when a GPU pass counted them), and an empty
    /// list draws nothing. With a strip primitive (`.lineStrip`, `.triangleStrip`), a uint32 index of
    /// 0xFFFFFFFF (an int32 -1) restarts the strip. Every other index must name one of the points.
    /// `indexedDrawArguments`, with `indices`, draws as many of them as a GPU pass counted
    /// (see `GPUIndexPreparation`); `indices.count` is then their capacity.
    public func setPoints(_ points: Points, indices: ElementBuffer? = nil, indexedDrawArguments: IndexedDrawArguments? = nil) {
        // One change for the whole set: observers never see some slots from the old points and
        // some from the new.
        changeAttributes {
            for name in pointNames where !points.attributes.contains(where: { $0.key == name }) {
                removeAttribute(named: name)
            }
            // The same names as last time, as when a producer publishes every frame, keep their
            // slots: each attribute replaces the one before it, and nothing is reassigned.
            pointNames.removeAll(keepingCapacity: true)
            for declared in points.attributes {
                // `Points` validated these names together. Pieces' joints have slots of their own;
                // only an attribute added separately under a name holding a custom slot, such as a
                // tangent, could still leave one of these without a slot.
                try! addAttribute(declared.attribute, named: declared.key)
                pointNames.append(declared.key)
            }
        }

        drawsNothing = indices?.count == 0
        // Indices choose the points themselves, so a GPU count of the points doesn't apply to them.
        drawArguments = indices == nil ? points.drawArguments : nil
        self.indexedDrawArguments = indices == nil ? nil : indexedDrawArguments
        setElements(indices)

        suppliedBounds = points.bounds
    }

    open func setup() {
        updateBuffers()
    }

    open func update() {
        updateBuffers()
    }

    /// Builds any vertex data still waiting to be built on the CPU, without touching the GPU, as
    /// `update()` would first: geometries that generate their data lazily override it. Called by
    /// `snapshot(reusing:allocator:)`, so a geometry not yet drawn is taken whole.
    open func prepareVertexData() {}

    open func encode(in context: EncodingContext) throws {}

    // MARK: - Bind

    /// Records this geometry's vertex buffers and its joint palette: the context's when a posed view
    /// gives one, otherwise its own when skinned.
    public final func recordBindings(in context: GeometryDrawContext) throws {
        if !vertexBufferBindingsAreCurrent {
            vertexBufferBindings = ContiguousArray(vertexBuffers
                .map { (index: $0.key, buffer: $0.value, offset: vertexBufferOffsets[$0.key, default: 0]) }
                .sorted { $0.index.rawValue < $1.index.rawValue })
            vertexBufferBindingsAreCurrent = true
        }
        for binding in vertexBufferBindings {
            try context.setVertexBuffer(binding.buffer, offset: binding.offset, index: binding.index)
        }
        if let jointPalette = context.jointPalette {
            try context.setJointPalette(jointPalette)
        } else if isSkinned, let jointPalette {
            try context.setJointPalette(jointPalette)
        }
    }

    // MARK: - Draw

    /// Records one draw of this geometry: every draw of it, a submesh's included, comes here. The
    /// default records its bindings, then its draw call, after the draw's material: a slot both
    /// bind takes the geometry's. Override to add bindings or replace the draw call, and call
    /// `super` for the defaults. A replaced draw call draws `context.elements`' indices when given.
    open func draw(in context: GeometryDrawContext) throws {
        try recordBindings(in: context)
        recordDrawCall(in: context)
    }

    /// Records the draw call: over the context's elements when given, else indexed when there is
    /// an index buffer, otherwise by vertex count.
    final func recordDrawCall(in context: GeometryDrawContext) {
        guard !drawsNothing else { return }
        if let drawArguments, context.elements == nil {
            context.drawPrimitives(type: primitiveType, indirectBuffer: drawArguments.buffer, indirectBufferOffset: drawArguments.offset)
            return
        }
        let elements = context.elements ?? self
        if let indexedDrawArguments, context.elements == nil, let indexBuffer, let indexType {
            context.drawIndexedPrimitives(type: primitiveType, indexType: indexType, indexBuffer: indexBuffer,
                                          indexBufferOffset: indexBufferOffset + context.indexBufferOffset,
                                          indirectBuffer: indexedDrawArguments.buffer, indirectBufferOffset: indexedDrawArguments.offset)
            return
        }
        if let indexBuffer = elements.indexBuffer, let indexType = elements.indexType {
            let indexCount = elements.indexCount
            if indexCount > 0 {
                context.drawIndexedPrimitives(
                    type: primitiveType,
                    indexCount: indexCount,
                    indexType: indexType,
                    indexBuffer: indexBuffer,
                    indexBufferOffset: elements.indexBufferOffset + context.indexBufferOffset,
                    instanceCount: context.instanceCount
                )
            }
        }
        else {
            let drawVertexCount = vertexCount
            if drawVertexCount > 0 {
                context.drawPrimitives(
                    type: primitiveType,
                    vertexStart: context.vertexStart,
                    vertexCount: drawVertexCount,
                    instanceCount: context.instanceCount
                )
            }
        }
    }

    // MARK: - Elements

    public func setElements(_ elementBuffer: ElementBuffer?) {
        if let oldElementBuffer = self.elementBuffer, oldElementBuffer !== elementBuffer, let bufferObserverStorage {
            oldElementBuffer.observers.remove(bufferObserverStorage)
        }

        self.elementBuffer = elementBuffer
        if let newElementBuffer = self.elementBuffer {
            newElementBuffer.observers.add(bufferObserver)
        }
    }

    // MARK: - Attributes

    /// The attribute named `name`, or nil if this geometry has none.
    public func getAttribute(named name: AttributeName) -> VertexAttribute? {
        guard let index = binding(named: name)?.index else { return nil }
        return vertexAttributes[index]
    }

    public func hasAttribute(named name: AttributeName) -> Bool {
        binding(named: name) != nil
    }

    /// Adds `attribute` under `name`, replacing the one with that name if there is one. A new name
    /// gets its slot from `AttributeBindings`: a canonical name its fixed slot, a custom name a free
    /// one. Throws `AttributeNameError`, and changes nothing, for a custom name that differs only by
    /// case from one the geometry has, a Metal reserved word, or one past the last free slot: there
    /// are at most `AttributeName.customIndices.count` custom names, fewer when canonical names hold
    /// some of those slots. Canonical names with slots of their own (position, normal, texcoord,
    /// color, joints, size, previous position) never throw.
    public func addAttribute(_ attribute: VertexAttribute, named name: AttributeName) throws {
        if let index = binding(named: name)?.index {
            bind(attribute, at: index)
            return
        }
        try AttributeBindings.validate(attributeBindings.lazy.map(\.key) + [name])
        changeAttributes {
            reassignBindings(adding: name)
            // Validated above: every name has a slot.
            guard let index = binding(named: name)?.index else { preconditionFailure("No slot for attribute \(name)") }
            bind(attribute, at: index)
        }
    }

    /// Removes the attribute named `name`, if there is one.
    public func removeAttribute(named name: AttributeName) {
        guard let index = binding(named: name)?.index else { return }
        changeAttributes {
            unbind(at: index)
            reassignBindings(removing: name)
        }
    }

    private func binding(named name: AttributeName) -> AttributeBinding? {
        attributeBindings.first(where: { $0.key == name })
    }

    /// Gives every name its slot again after `name` is added or removed. Only a custom name can
    /// move, when a canonical name takes or frees the slot it had; its attribute moves with it.
    private func reassignBindings(adding added: AttributeName? = nil, removing removed: AttributeName? = nil) {
        var names = ContiguousArray(attributeBindings.lazy.map(\.key).filter { $0 != removed })
        if let added { names.append(added) }
        AttributeBindings.assign(names, into: &reassignedBindings)

        // Unbind every moved attribute before binding any, so two that swap slots don't overwrite each other.
        var moved = ContiguousArray<(attribute: VertexAttribute, index: VertexAttributeIndex)>()
        for old in attributeBindings {
            guard let new = reassignedBindings.first(where: { $0.key == old.key }), new.index != old.index,
                  let attribute = vertexAttributes[old.index]
            else { continue }
            moved.append((attribute, new.index))
            unbind(at: old.index)
        }
        for move in moved { bind(move.attribute, at: move.index) }

        swap(&attributeBindings, &reassignedBindings)
        attributeNamesID = AttributeNamesRegistry.namesID(for: attributeBindings)
        cachedAttributeLocations = nil
    }

    /// Puts `attribute` in slot `index`: every attribute gets there through a name.
    private func bind(_ attribute: VertexAttribute, at index: VertexAttributeIndex) {
        let replacedAttribute = vertexAttributes[index]
        // One published attribute replacing another with the same layout keeps the vertex
        // descriptor as it is, so points published every frame don't rebuild it.
        var keepsLayout = false
        if let replacedPublished = replacedAttribute as? PublishedAttribute,
           let published = attribute as? PublishedAttribute,
           replacedPublished.layout == published.layout,
           replacedPublished.stepRate == published.stepRate,
           replacedPublished.stepFunction == published.stepFunction {
            keepsLayout = true
        }
        vertexAttributes[index] = attribute
        if let bufferAttribute = attribute as? BufferAttribute {
            bufferAttributes[index] = bufferAttribute
            interleavedAttributes.removeValue(forKey: index)
            publishedAttributes.removeValue(forKey: index)
            bufferAttribute.observers.add(bufferObserver)
        } else if let interleavedBuffer = attribute as? InterleavedBufferAttribute {
            interleavedAttributes[index] = interleavedBuffer
            bufferAttributes.removeValue(forKey: index)
            publishedAttributes.removeValue(forKey: index)
            interleavedBuffer.parent.observers.add(bufferObserver)
        } else if let publishedAttribute = attribute as? PublishedAttribute {
            publishedAttributes[index] = publishedAttribute
            bufferAttributes.removeValue(forKey: index)
            interleavedAttributes.removeValue(forKey: index)
        } else {
            bufferAttributes.removeValue(forKey: index)
            interleavedAttributes.removeValue(forKey: index)
            publishedAttributes.removeValue(forKey: index)
        }
        if let replacedAttribute, replacedAttribute !== attribute {
            stopObservingIfUnused(replacedAttribute)
        }
        attributesChanged(layoutChanged: !keepsLayout)
    }

    private func unbind(at index: VertexAttributeIndex) {
        if let attribute = vertexAttributes[index] {
            vertexAttributes.removeValue(forKey: index)
            bufferAttributes.removeValue(forKey: index)
            interleavedAttributes.removeValue(forKey: index)
            publishedAttributes.removeValue(forKey: index)
            stopObservingIfUnused(attribute)
            attributesChanged(layoutChanged: true)
        }
    }

    public func removeAttributes() {
        stopObservingAttributeBuffers()
        vertexAttributes.removeAll()
        bufferAttributes.removeAll()
        interleavedAttributes.removeAll()
        publishedAttributes.removeAll()
        attributeBindings.removeAll()
        attributeNamesID = 0
        pointNames.removeAll()
        drawsNothing = false
        drawArguments = nil
        indexedDrawArguments = nil
        attributesChanged(layoutChanged: true)
    }

    /// Where the attribute named `key` is bound, or nil if this geometry has none. For renderers
    /// that bind or read attributes themselves.
    public func location(of key: AttributeName) -> AttributeLocation? {
        attributeLocations.first(where: { $0.key == key })
    }

    private var cachedAttributeLocations: ContiguousArray<AttributeLocation>?
    /// Every attribute's location, in `attributeBindings`' order: built with the vertex descriptor
    /// and kept until the layout or the names change, so a draw reads it without building anything.
    /// `DrawLayout` carries it to materials that read attributes themselves.
    public var attributeLocations: ContiguousArray<AttributeLocation> {
        if let cached = cachedAttributeLocations { return cached }
        let descriptor = vertexDescriptor
        var locations = ContiguousArray<AttributeLocation>()
        locations.reserveCapacity(attributeBindings.count)
        for binding in attributeBindings {
            guard let attribute = vertexAttributes[binding.index] else { continue }
            let published = attribute as? PublishedAttribute
            if let described = descriptor.attributes[binding.index.rawValue], described.format != .invalid {
                locations.append(AttributeLocation(
                    key: binding.key, index: binding.index,
                    bufferIndex: VertexBufferIndex(rawValue: described.bufferIndex) ?? binding.index.bufferIndex,
                    byteOffset: described.offset, byteStride: descriptor.layouts[described.bufferIndex]?.stride ?? 0,
                    vertexFormat: described.format, scalar: published?.layout.scalar, components: published?.layout.components ?? 0))
            } else if let published {
                // Pulled: bound at its own offset, read by its shader with its own stride.
                locations.append(AttributeLocation(
                    key: binding.key, index: binding.index, bufferIndex: binding.index.bufferIndex,
                    byteOffset: 0, byteStride: published.layout.byteStride,
                    vertexFormat: nil, scalar: published.layout.scalar, components: published.layout.components))
            }
        }
        cachedAttributeLocations = locations
        return locations
    }

    /// Runs `changes`, a series of attribute changes, and announces them once when it returns,
    /// so observers see the final state, never one partway through.
    public func changeAttributes(_ changes: () throws -> Void) rethrows {
        attributeChangeDepth += 1
        defer {
            attributeChangeDepth -= 1
            if attributeChangeDepth == 0, let layoutChanged = pendingAttributeChange {
                pendingAttributeChange = nil
                announceAttributeChange(layoutChanged: layoutChanged)
            }
        }
        try changes()
    }

    /// Called after an attribute change, once `vertexAttributes` and the typed tables the vertex
    /// descriptor is built from all hold it. Inside `changeAttributes`, held until it ends.
    private func attributesChanged(layoutChanged: Bool) {
        if layoutChanged {
            // Cleared now as well as when announced: anything reading the descriptor in between
            // builds it from the tables as they now are, and the announcement clears that too.
            cachedVertexDescriptor = nil
            cachedAttributeLocations = nil
        }
        if attributeChangeDepth > 0 {
            pendingAttributeChange = (pendingAttributeChange ?? false) || layoutChanged
        } else {
            announceAttributeChange(layoutChanged: layoutChanged)
        }
    }

    private func announceAttributeChange(layoutChanged: Bool) {
        if layoutChanged {
            cachedVertexDescriptor = nil
            cachedAttributeLocations = nil
            // Slots can move or disappear. Rebuild these derived bindings on update;
            // attributes retain their existing buffers and do not need another upload.
            vertexBuffers.removeAll(keepingCapacity: true)
            vertexBufferOffsets.removeAll(keepingCapacity: true)
        }
        // Tells meshes, which read the new layout at once: last, so they read a finished one.
        _updateVertexBuffers = true
    }

    /// Unregisters from the buffers behind every attribute.
    private func stopObservingAttributeBuffers() {
        guard let bufferObserverStorage else { return }
        for attribute in bufferAttributes.values {
            attribute.observers.remove(bufferObserverStorage)
        }
        for attribute in interleavedAttributes.values {
            attribute.parent.observers.remove(bufferObserverStorage)
        }
    }

    /// Unregisters from the buffer behind `attribute`, a removed or replaced attribute, unless
    /// another of this geometry's attributes still uses it.
    private func stopObservingIfUnused(_ attribute: VertexAttribute) {
        guard let bufferObserverStorage else { return }
        if let bufferAttribute = attribute as? BufferAttribute {
            if !bufferAttributes.values.contains(where: { $0 === bufferAttribute }) {
                bufferAttribute.observers.remove(bufferObserverStorage)
            }
        } else if let interleavedAttribute = attribute as? InterleavedBufferAttribute {
            let buffer = interleavedAttribute.parent
            if !interleavedAttributes.values.contains(where: { $0.parent === buffer }) {
                buffer.observers.remove(bufferObserverStorage)
            }
        }
    }

    // MARK: - Update Buffers

    private func updateBuffers() {
        if _updateVertexBuffers {
            setupVertexBuffers()
            _updateVertexBuffers = false
        }
        if _updateIndexBuffer {
            setupIndexBuffer()
            _updateIndexBuffer = false
        }
    }

    // MARK: - Setup Vertex Buffers

    private func setupVertexBuffers() {
        let device = context.device
        for (attributeIndex, attribute) in bufferAttributes {
            setupBufferAttribute(device, attribute: attribute, for: attributeIndex)
        }
        for attribute in interleavedAttributes.values {
            setupInterleavedBufferAttribute(device, attribute: attribute)
        }
        for (attributeIndex, attribute) in publishedAttributes {
            setupPublishedAttribute(attribute, for: attributeIndex)
        }
    }

    // MARK: - Setup Index Buffer

    private func setupIndexBuffer() {
        guard let elementBuffer else {
            indexBuffer = nil
            indexBufferOffset = 0
            return
        }

        indexBuffer = elementBuffer.getBuffer(device: context.device)
        indexBufferOffset = elementBuffer.byteOffset
    }

    // MARK: - Setup Vertex Attributes

    private func setupBufferAttribute(_ device: MTLDevice, attribute: BufferAttribute, for index: VertexAttributeIndex) {
        let bufferIndex = index.bufferIndex

        guard attribute.needsUpdate || vertexBuffers[bufferIndex] == nil else { return }

        if let buffer = attribute.getBuffer(device: device) {
            buffer.label = index.name
            vertexBuffers[bufferIndex] = buffer
            vertexBufferOffsets[bufferIndex] = 0
        }
        else {
            vertexBuffers.removeValue(forKey: bufferIndex)
            vertexBufferOffsets.removeValue(forKey: bufferIndex)
        }

        attribute.needsUpdate = false
    }

    private func setupInterleavedBufferAttribute(_ device: MTLDevice, attribute: InterleavedBufferAttribute) {
        let interleavedBuffer = attribute.parent
        let bufferIndex = interleavedBuffer.index

        guard interleavedBuffer.needsUpdate || vertexBuffers[bufferIndex] == nil else { return }

        if let buffer = interleavedBuffer.getBuffer(device: device) {
            buffer.label = bufferIndex.label
            vertexBuffers[bufferIndex] = buffer
            vertexBufferOffsets[bufferIndex] = 0
        }
        else {
            vertexBuffers[bufferIndex] = nil
            vertexBufferOffsets.removeValue(forKey: bufferIndex)
        }
    }

    /// Binds a published attribute's buffer as it is, at its layout's offset: nothing to upload.
    private func setupPublishedAttribute(_ attribute: PublishedAttribute, for index: VertexAttributeIndex) {
        let bufferIndex = index.bufferIndex
        guard vertexBuffers[bufferIndex] !== attribute.buffer
              || vertexBufferOffsets[bufferIndex] != attribute.layout.byteOffset
        else { return }
        vertexBuffers[bufferIndex] = attribute.buffer
        vertexBufferOffsets[bufferIndex] = attribute.layout.byteOffset
    }

    // MARK: - Vertex Descriptor

    open func generateVertexDescriptor() -> MTLVertexDescriptor {
        let descriptor = MTLVertexDescriptor()

        for (attributeIndex, attribute) in bufferAttributes {
            let index = attributeIndex.rawValue
            let bufferIndex = attributeIndex.bufferIndex.rawValue
            descriptor.attributes[index].format = attribute.format
            descriptor.attributes[index].offset = 0
            descriptor.attributes[index].bufferIndex = bufferIndex

            descriptor.layouts[bufferIndex].stride = attribute.stride
            descriptor.layouts[bufferIndex].stepRate = attribute.stepRate
            descriptor.layouts[bufferIndex].stepFunction = attribute.stepFunction
        }

        for (attributeIndex, interleavedAttribute) in interleavedAttributes {
            let index = attributeIndex.rawValue
            let interleavedBuffer = interleavedAttribute.parent
            let bufferIndex = interleavedBuffer.index.rawValue

            descriptor.attributes[index].format = interleavedAttribute.format
            descriptor.attributes[index].offset = interleavedAttribute.offset
            descriptor.attributes[index].bufferIndex = bufferIndex

            descriptor.layouts[bufferIndex].stride = interleavedBuffer.stride
            descriptor.layouts[bufferIndex].stepRate = interleavedBuffer.stepRate
            descriptor.layouts[bufferIndex].stepFunction = interleavedBuffer.stepFunction
        }

        // A pulled attribute is bound but not described: its shader reads the buffer itself.
        // The buffer is bound at the layout's offset, so the attribute starts at 0 within it.
        for (attributeIndex, publishedAttribute) in publishedAttributes {
            guard let format = publishedAttribute.layout.vertexFormat else { continue }
            let index = attributeIndex.rawValue
            let bufferIndex = attributeIndex.bufferIndex.rawValue

            descriptor.attributes[index].format = format
            descriptor.attributes[index].offset = 0
            descriptor.attributes[index].bufferIndex = bufferIndex

            descriptor.layouts[bufferIndex].stride = publishedAttribute.layout.byteStride
            descriptor.layouts[bufferIndex].stepRate = publishedAttribute.stepRate
            descriptor.layouts[bufferIndex].stepFunction = publishedAttribute.stepFunction
        }

        return descriptor
    }

    // MARK: - BVH

    private func createBVH() -> BVH {
        guard let positionAttribute = vertexAttributes[.Position] else { return BVH() }

        if let positionBufferAttribute = positionAttribute as? Float4BufferAttribute {
            return createBVHFromFloatData(
                &positionBufferAttribute.data,
                Int32(positionBufferAttribute.stride/MemoryLayout<Float>.size),
                Int32(positionBufferAttribute.count),
                elementBuffer?.data,
                Int32(indexCount),
                elementBuffer?.type == .uint32,
                false
            )
        }
        else if let positionBufferAttribute = positionAttribute as? Float3BufferAttribute {
            return createBVHFromFloatData(
                &positionBufferAttribute.data,
                Int32(positionBufferAttribute.stride/MemoryLayout<Float>.size),
                Int32(positionBufferAttribute.count),
                elementBuffer?.data,
                Int32(indexCount),
                elementBuffer?.type == .uint32,
                false
            )
        }
        // The model loader's 12-byte-stride positions.
        else if let positionBufferAttribute = positionAttribute as? PackedFloat3BufferAttribute {
            return createBVHFromFloatData(
                &positionBufferAttribute.data,
                Int32(positionBufferAttribute.stride/MemoryLayout<Float>.size),
                Int32(positionBufferAttribute.count),
                elementBuffer?.data,
                Int32(indexCount),
                elementBuffer?.type == .uint32,
                false
            )
        }
        else if let interleavedBufferAttribute = positionAttribute as? InterleavedBufferAttribute {
            let interleavedBuffer = interleavedBufferAttribute.parent
            return createBVHFromFloatData(
                interleavedBuffer.data?.advanced(by: interleavedBufferAttribute.offset),
                Int32(interleavedBuffer.stride/MemoryLayout<Float>.size),
                Int32(interleavedBuffer.count),
                elementBuffer?.data,
                Int32(indexCount),
                elementBuffer?.type == .uint32,
                false
            )
        }
        else {
            return BVH()
        }
    }

    // MARK: - Bounds

    /// The geometry's box, the one function every reader of a geometry's bounds goes through: posed
    /// when skinned, otherwise its rest box (see `restBounds()`). A skinned geometry is boxed joint
    /// by joint when its rest positions are on the CPU, and otherwise its whole rest box is moved by
    /// every joint, which is looser but never smaller. Nil when neither box can be known.
    open func computeBounds() -> Bounds? {
        if isSkinned, let jointPalette {
            if let jointRestBounds = skinningSource.jointRestBounds() {
                return Self.posedBounds(jointRestBounds: jointRestBounds, palette: jointPalette)
            }
            return skinningSource.restBounds().map { Self.posedBounds(jointRestBounds: Array(repeating: $0, count: jointPalette.matrices.count),
                                                                      palette: jointPalette) }
        }
        return restBounds()
    }

    /// The box around the unposed positions: `suppliedBounds` when given, else the triangle
    /// hierarchy's root box when one is current, else a scan of the CPU positions. Nil for
    /// positions with no CPU copy and no box given, such as points a GPU pass wrote.
    func restBounds() -> Bounds? {
        if let suppliedBounds {
            return suppliedBounds
        }
        // Bounds are needed by culling on every geometry change. Reuse a current hierarchy,
        // but never build one just for its root box: a position scan is enough.
        if primitiveType == .triangle, !updateBVH, let node = _bvh?.getNode(index: 0) {
            return node.aabb
        }
        else if let positionAttribute = vertexAttributes[.Position] {
            if let positionBufferAttribute = positionAttribute as? Float4BufferAttribute {
                return computeBoundsFromFloatData(
                    &positionBufferAttribute.data,
                    Int32(positionBufferAttribute.stride/MemoryLayout<Float>.size),
                    Int32(positionBufferAttribute.count)
                )
            }
            else if let positionBufferAttribute = positionAttribute as? Float3BufferAttribute {
                return computeBoundsFromFloatData(
                    &positionBufferAttribute.data,
                    Int32(positionBufferAttribute.stride/MemoryLayout<Float>.size),
                    Int32(positionBufferAttribute.count)
                )
            }
            else if let positionBufferAttribute = positionAttribute as? PackedFloat3BufferAttribute {
                return computeBoundsFromFloatData(
                    &positionBufferAttribute.data,
                    Int32(positionBufferAttribute.stride/MemoryLayout<Float>.size),
                    Int32(positionBufferAttribute.count)
                )
            }
            else if let interleavedBufferAttribute = positionAttribute as? InterleavedBufferAttribute {
                let interleavedBuffer = interleavedBufferAttribute.parent
                return computeBoundsFromFloatData(
                    interleavedBuffer.data?.advanced(by: interleavedBufferAttribute.offset),
                    Int32(interleavedBuffer.stride/MemoryLayout<Float>.size),
                    Int32(interleavedBuffer.count)
                )
            }
        }

        return nil
    }

    // MARK: - Intersects

    public func intersects(ray: Ray) -> Bool {
        guard let bounds else { return false }
        return rayBoundsIntersect(ray, bounds)
    }

    /// Skinned geometry is hit where its pose draws it.
    open func intersect(ray: Ray, intersections: inout [IntersectionResult]) {
        if let posedBVH = currentPosedBVH() {
            posedBVH.intersect(ray: ray, intersections: &intersections)
        } else {
            bvh?.intersect(ray: ray, intersections: &intersections)
        }
    }

    // MARK: - Posed Bounds and Raycasts

    /// The geometry whose vertex attributes a pose moves: this one, or a view's source.
    open var skinningSource: Geometry { self }

    private var posedBVH: BVH?
    // Strong: each is the palette in use, replaced when it changes; no side table on palettes.
    private var posedBVHPalette: JointPalette?
    private var posedBVHPoseVersion = -1
    private var boundsPalette: JointPalette?
    private var boundsPoseVersion = -1
    private var jointRestBoundsCache: [Bounds]?

    /// Each joint's box around the rest positions of the vertices it moves, indexed like the
    /// palette; empty for joints that move none. Built once from the vertices. Nil without
    /// CPU-readable positions, joint indices (UShort4) and weights (Float4).
    func jointRestBounds() -> [Bounds]? {
        if let jointRestBoundsCache { return jointRestBoundsCache }
        guard let jointIndices = getAttribute(named: .jointIndices) as? UShort4BufferAttribute,
              let jointWeights = getAttribute(named: .jointWeights) as? Float4BufferAttribute,
              let restPositions = Self.restPositions(of: self)
        else { return nil }
        var boxes: [Bounds] = []
        for vertexIndex in restPositions.indices where vertexIndex < jointIndices.data.count && vertexIndex < jointWeights.data.count {
            let indices = jointIndices.data[vertexIndex]
            let weights = jointWeights.data[vertexIndex]
            for influence in 0 ..< 4 where weights[influence] != 0 {
                let jointIndex = Int(indices[influence])
                if jointIndex >= boxes.count {
                    boxes += Array(repeating: createBounds(), count: jointIndex + 1 - boxes.count)
                }
                boxes[jointIndex] = expandBounds(boxes[jointIndex], restPositions[vertexIndex])
            }
        }
        jointRestBoundsCache = boxes
        return boxes
    }

    /// Encloses every posed vertex without skinning one. A skinned vertex is its joints'
    /// matrices applied to it, averaged by weights that sum to one, so it lies among those
    /// joints' moved rest boxes; the bounds are the union of every joint's moved box. Looser
    /// than the posed vertices' own bounds where joints turn, never smaller.
    static func posedBounds(jointRestBounds: [Bounds], palette: JointPalette) -> Bounds {
        var bounds = createBounds()
        for (jointIndex, box) in jointRestBounds.enumerated() where jointIndex < palette.matrices.count && box.min.x <= box.max.x {
            bounds = mergeBounds(bounds, transformBounds(box, palette.matrices[jointIndex]))
        }
        return bounds
    }

    /// The triangles where the joint palette draws them, skinned on the CPU exactly as the
    /// vertex shader does and rebuilt only when a raycast needs them after the pose changed. Nil unless skinned triangles with CPU-readable positions, joint indices
    /// (UShort4) and weights (Float4).
    func currentPosedBVH() -> BVH? {
        guard isSkinned, primitiveType == .triangle, let jointPalette else { return nil }
        if let posedBVH, posedBVHPalette === jointPalette, posedBVHPoseVersion == jointPalette.poseVersion {
            return posedBVH
        }
        let source = skinningSource
        guard let positions = Self.skinnedPositions(of: source, palette: jointPalette) else { return nil }
        let vertexCount = positions.count / 3
        let bvh = positions.withUnsafeBytes { bytes in
            createBVHFromFloatData(bytes.baseAddress, 3, Int32(vertexCount), source.elementBuffer?.data,
                                   Int32(source.indexCount), source.elementBuffer?.type == .uint32, false)
        }
        if let posedBVH { freeBVH(posedBVH) }
        posedBVH = bvh
        posedBVHPalette = jointPalette
        posedBVHPoseVersion = jointPalette.poseVersion
        return bvh
    }

    /// Each vertex's posed position, packed xyz: the weighted sum of its joints' current
    /// matrices applied to its rest position, as `satinSkinMatrix` in Skinning.metal computes it.
    private static func skinnedPositions(of geometry: Geometry, palette: JointPalette) -> [Float]? {
        guard let jointIndices = geometry.getAttribute(named: .jointIndices) as? UShort4BufferAttribute,
              let jointWeights = geometry.getAttribute(named: .jointWeights) as? Float4BufferAttribute,
              let restPositions = restPositions(of: geometry)
        else { return nil }
        let joints = palette.matrices
        let indexData = jointIndices.data
        let weightData = jointWeights.data
        var posed = [Float]()
        posed.reserveCapacity(restPositions.count * 3)
        for vertexIndex in restPositions.indices {
            let rest = simd_float4(restPositions[vertexIndex], 1)
            var position = simd_float4.zero
            if vertexIndex < indexData.count, vertexIndex < weightData.count {
                let indices = indexData[vertexIndex]
                let weights = weightData[vertexIndex]
                for influence in 0..<4 where weights[influence] != 0 && Int(indices[influence]) < joints.count {
                    position += weights[influence] * (joints[Int(indices[influence])] * rest)
                }
            }
            posed.append(position.x)
            posed.append(position.y)
            posed.append(position.z)
        }
        return posed
    }

    /// Rest positions from a Float3 or Float4 buffer attribute or an interleaved one.
    private static func restPositions(of geometry: Geometry) -> [simd_float3]? {
        switch geometry.getAttribute(named: .position) {
        case let attribute as Float3BufferAttribute:
            return attribute.data
        case let attribute as PackedFloat3BufferAttribute:
            return attribute.data.map { simd_float3($0.x, $0.y, $0.z) }
        case let attribute as Float4BufferAttribute:
            return attribute.data.map { simd_make_float3($0) }
        case let attribute as InterleavedBufferAttribute:
            let buffer = attribute.parent
            guard let data = buffer.data else { return nil }
            return (0..<buffer.count).map { vertexIndex in
                let vertex = data.advanced(by: vertexIndex * buffer.stride + attribute.offset)
                return simd_float3(vertex.loadUnaligned(as: Float.self),
                                   vertex.loadUnaligned(fromByteOffset: 4, as: Float.self),
                                   vertex.loadUnaligned(fromByteOffset: 8, as: Float.self))
            }
        default:
            return nil
        }
    }

    // MARK: - Deinit

    deinit {
        if let posedBVH { freeBVH(posedBVH) }
        // Only unregister: clearing the attributes or element buffer would run their observers,
        // which send `onUpdate` with a geometry that is being destroyed.
        stopObservingAttributeBuffers()
        if let elementBuffer, let bufferObserverStorage {
            elementBuffer.observers.remove(bufferObserverStorage)
        }
        // Any buffer that outlives this geometry is unregistered above; a stray reference to the
        // observer now finds no geometry.
        bufferObserverStorage?.geometry = nil
    }

    // MARK: - Buffer Changes

    /// Called by `GeometryBufferObserver` when a vertex attribute or interleaved buffer this
    /// geometry uses changes its data.
    func vertexDataChanged() {
        _updateVertexBuffers = true
    }

    /// Called by `GeometryBufferObserver` when this geometry's element buffer changes its data.
    func indexDataChanged() {
        _updateIndexBuffer = true
    }
}

extension Geometry: Equatable {
    public static func == (lhs: Geometry, rhs: Geometry) -> Bool {
        return lhs === rhs
    }
}

extension Geometry: Hashable {
    public func hash(into hasher: inout Hasher) {
        hasher.combine(id)
    }
}
