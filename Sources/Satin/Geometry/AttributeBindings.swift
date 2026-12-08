//
//  AttributeBindings.swift
//  Satin
//

import Foundation
import Metal

/// What an attribute means: its name. Geometry and points hold attributes by name, and every slot a
/// draw binds them to comes from `AttributeBindings`, never from the code that adds them.
///
/// A canonical name has a type every shader agrees on and the slot it has always had
/// (`standardIndex`), so shaders written for it read it where they always have. A custom name is
/// data only its own consumers understand; it takes a free slot (`customIndices`), and shaders find
/// it through the generated `Vertex` struct's field of the same name, or `SATIN_BUFFER_<NAME>`.
public enum AttributeName: Hashable {
    case position
    case normal
    case texcoord
    case tangent
    case bitangent
    case color
    case anisotropy
    case binormal
    case occlusion
    case edgeCrease
    case jointIndices
    case jointWeights
    case shadingBasisU
    case shadingBasisV
    /// Size in pixels, multiplying a material's point size.
    case size
    /// Where each vertex was last frame, in the same space as `position`: materials that output
    /// velocity measure each point's own motion from it, not just its object's and the camera's.
    case previousPosition
    /// Per-point scale along each axis: a splat's Gaussian radii, or an instance's scale.
    case scale
    /// Per-point orientation, a unit quaternion x y z w.
    case rotation
    /// Spherical harmonics beyond the DC term: one record per point of RGB triples, coefficient by
    /// coefficient (3, 8 or 15 for degrees 1 to 3), float16 or float32. Wider than a vertex format,
    /// so shaders read it from its buffer (`SATIN_BUFFER_SH`).
    case sh
    /// Nonzero where a new stroke starts at this point, one uint8 per point: a stroke runs from its
    /// start to the point before the next start. Zero or absent continues the stroke, and the first
    /// point always starts one. A stroke whose last point has its first point's exact position closes.
    case strokeStart
    case custom(String)

    /// The slot this canonical name always takes, or nil for a custom one and for the canonical
    /// names Satin had no slot for (`scale`, `rotation`, `sh`, `strokeStart`), which take free slots as custom
    /// names do.
    public var standardIndex: VertexAttributeIndex? {
        switch self {
            case .position: return .Position
            case .normal: return .Normal
            case .texcoord: return .Texcoord
            case .tangent: return .Tangent
            case .bitangent: return .Bitangent
            case .color: return .Color
            case .anisotropy: return .Anisotropy
            case .binormal: return .Binormal
            case .occlusion: return .Occlusion
            case .edgeCrease: return .EdgeCrease
            case .jointIndices: return .JointIndices
            case .jointWeights: return .JointWeights
            case .shadingBasisU: return .ShadingBasisU
            case .shadingBasisV: return .ShadingBasisV
            case .size: return .PointSize
            case .previousPosition: return .PreviousPosition
            case .scale, .rotation, .sh, .strokeStart, .custom: return nil
        }
    }

    /// What a canonical name's attribute holds: its components, and the scalars it may be stored as,
    /// the first being what new ones use. Nil where the width isn't fixed: `sh` (3, 8 or 15 RGB
    /// triples), names whose data comes from an asset as it is (`anisotropy`, `occlusion`,
    /// `edgeCrease`, `shadingBasisU`, `shadingBasisV`), and custom names, which declare their own.
    public var canonicalType: (components: Int, scalars: [AttributeScalar])? {
        let floats: [AttributeScalar] = [.float32, .float16]
        switch self {
            case .size: return (1, floats)
            case .texcoord: return (2, floats)
            case .position, .normal, .tangent, .bitangent, .binormal, .previousPosition, .scale: return (3, floats)
            case .color, .rotation, .jointWeights: return (4, floats)
            case .jointIndices: return (4, [.uint16])
            case .strokeStart: return (1, [.uint8])
            case .anisotropy, .occlusion, .edgeCrease, .shadingBasisU, .shadingBasisV, .sh, .custom: return nil
        }
    }

    /// Every canonical name.
    public static let canonical: [AttributeName] = [
        .position, .normal, .texcoord, .tangent, .bitangent, .color, .anisotropy, .binormal, .occlusion,
        .edgeCrease, .jointIndices, .jointWeights, .shadingBasisU, .shadingBasisV, .size, .previousPosition,
        .scale, .rotation, .sh, .strokeStart
    ]

    /// The canonical name whose slot is `index`, or nil for a slot only custom names take.
    public init?(standardIndex index: VertexAttributeIndex) {
        guard let name = Self.canonical.first(where: { $0.standardIndex == index }) else { return nil }
        self = name
    }

    /// The canonical name for a ModelIO attribute name (`MDLVertexAttributePosition` and the rest).
    public init?(modelIOName: String) {
        guard let index = VertexAttributeIndex(name: modelIOName), let name = AttributeName(standardIndex: index) else { return nil }
        self = name
    }

    /// Its field in a shader's generated `Vertex` struct, and the base of its macros: a canonical
    /// name's, or a custom name that is a shader identifier and no canonical name's. Nil for a custom
    /// name that can't be one: it still binds, but shaders don't see it.
    public var shaderName: String? {
        switch self {
            case .position: return "position"
            case .normal: return "normal"
            case .texcoord: return "texcoord"
            case .tangent: return "tangent"
            case .bitangent: return "bitangent"
            case .color: return "color"
            case .anisotropy: return "anisotropy"
            case .binormal: return "binormal"
            case .occlusion: return "occlusion"
            case .edgeCrease: return "edgeCrease"
            case .jointIndices: return "jointIndices"
            case .jointWeights: return "jointWeights"
            case .shadingBasisU: return "shadingBasisU"
            case .shadingBasisV: return "shadingBasisV"
            case .size: return "size"
            case .previousPosition: return "previousPosition"
            case .scale: return "scale"
            case .rotation: return "rotation"
            case .sh: return "sh"
            case .strokeStart: return "strokeStart"
            case let .custom(name):
                guard AttributeBindings.isShaderIdentifier(name),
                      !Self.canonical.contains(where: { $0.shaderName?.caseInsensitiveCompare(name) == .orderedSame })
                else { return nil }
                return name
        }
    }

    /// The slots custom names may take, in the order a draw hands them out: the custom slots, then
    /// the mesh-only ones, each only while no canonical name in the same set holds it. `Custom9` and
    /// `Custom10` belong to `size` and `previousPosition`.
    public static let customIndices: [VertexAttributeIndex] = [
        .Custom0, .Custom1, .Custom2, .Custom3, .Custom4, .Custom5, .Custom6, .Custom7, .Custom8,
        .Tangent, .Bitangent, .Anisotropy, .Binormal, .Occlusion, .EdgeCrease, .ShadingBasisU, .ShadingBasisV
    ]
}

/// Where one named attribute binds in a draw: its vertex attribute slot, and the buffer slot that
/// goes with it.
public struct AttributeBinding: Equatable {
    public let key: AttributeName
    public let index: VertexAttributeIndex

    public var bufferIndex: VertexBufferIndex { index.bufferIndex }

    public init(key: AttributeName, index: VertexAttributeIndex) {
        self.key = key
        self.index = index
    }
}

/// Why a set of attribute names can't bind together.
public enum AttributeNameError: Error, Equatable {
    /// A name given twice. Custom names that differ only by case count as the same name, since
    /// shaders' macros (`HAS_AGE`) are made from them in capitals.
    case duplicate(AttributeName)
    /// A custom name that is a Metal keyword or type name, such as `float`, `half` or `kernel`,
    /// which no shader field can be called.
    case reservedWord(String)
    /// More custom names than `AttributeName.customIndices` has free slots for, fewer when
    /// canonical names hold some of those slots.
    case tooManyCustomNames(limit: Int)
}

extension AttributeNameError: LocalizedError {
    public var errorDescription: String? {
        switch self {
            case let .duplicate(.custom(name)): return "More than one attribute is named \(name), ignoring case"
            case let .duplicate(name): return "More than one attribute is named \(name.shaderName ?? "\(name)")"
            case let .reservedWord(name): return "\(name) is a word Metal shaders reserve, so no attribute can be named it"
            case let .tooManyCustomNames(limit): return "Points can have at most \(limit) custom attributes"
        }
    }
}

/// Gives named attributes their slots for a draw: the one place a slot comes from. Canonical names
/// with a fixed slot take it (`AttributeName.standardIndex`); the rest take the free slots in
/// `AttributeName.customIndices` in turn, in the order given. Shaders find attributes by name, through
/// the generated `Vertex` struct and `RenderingConfiguration`'s macros, and raw renderers through
/// `Geometry.location(of:)`, never by assuming a slot.
public enum AttributeBindings {
    /// The bindings for `keys`, written into `bindings`, which is emptied first and keeps its
    /// capacity, so binding the same shape every frame allocates nothing. A custom name past the last
    /// free slot gets none; `validate(_:)` refuses such sets first.
    public static func assign(_ keys: some Collection<AttributeName>, into bindings: inout ContiguousArray<AttributeBinding>) {
        bindings.removeAll(keepingCapacity: true)
        var nextCustom = 0
        for key in keys {
            if let standardIndex = key.standardIndex {
                bindings.append(AttributeBinding(key: key, index: standardIndex))
                continue
            }
            // The next custom slot no canonical name in this set holds.
            while nextCustom < AttributeName.customIndices.count,
                  keys.contains(where: { $0.standardIndex == AttributeName.customIndices[nextCustom] })
            {
                nextCustom += 1
            }
            guard nextCustom < AttributeName.customIndices.count else { continue }
            bindings.append(AttributeBinding(key: key, index: AttributeName.customIndices[nextCustom]))
            nextCustom += 1
        }
    }

    /// Throws unless `keys` can bind together: no name twice (custom names compared ignoring
    /// case), no custom name a Metal reserved word, and a free slot for every custom name. The one
    /// check every named attribute passes, whether it comes through `Points` or
    /// `Geometry.addAttribute(_:named:)`.
    public static func validate(_ keys: some Collection<AttributeName>) throws {
        var seen = Set<AttributeName>()
        var seenCustomNames = Set<String>()
        for key in keys {
            guard seen.insert(key).inserted else { throw AttributeNameError.duplicate(key) }
            guard case let .custom(name) = key else { continue }
            guard seenCustomNames.insert(name.lowercased()).inserted else { throw AttributeNameError.duplicate(key) }
            guard !isReservedWord(name) else { throw AttributeNameError.reservedWord(name) }
        }
        var bindings = ContiguousArray<AttributeBinding>()
        assign(keys, into: &bindings)
        guard bindings.count == keys.count else {
            throw AttributeNameError.tooManyCustomNames(limit: AttributeName.customIndices.count)
        }
    }

    /// Whether `name` is a word a Metal shader reserves: a keyword of the C++ it is based on, one
    /// of its own (address spaces, stages), or a type name, scalar, vector, packed or matrix.
    /// Case matters, as it does in Metal: `float` is reserved, `Float` is not.
    public static func isReservedWord(_ name: String) -> Bool {
        reservedWords.contains(name)
    }

    private static let reservedWords: Set<String> = {
        let keywords = [
            // C++14
            "alignas", "alignof", "and", "and_eq", "asm", "auto", "bitand", "bitor", "bool", "break", "case", "catch",
            "char", "char16_t", "char32_t", "class", "compl", "const", "constexpr", "const_cast", "continue", "decltype",
            "default", "delete", "do", "double", "dynamic_cast", "else", "enum", "explicit", "export", "extern", "false",
            "float", "for", "friend", "goto", "if", "inline", "int", "long", "mutable", "namespace", "new", "noexcept",
            "not", "not_eq", "nullptr", "operator", "or", "or_eq", "private", "protected", "public", "register",
            "reinterpret_cast", "return", "short", "signed", "sizeof", "static", "static_assert", "static_cast",
            "struct", "switch", "template", "this", "thread_local", "throw", "true", "try", "typedef", "typeid",
            "typename", "union", "unsigned", "using", "virtual", "void", "volatile", "wchar_t", "while", "xor", "xor_eq",
            // Metal
            "metal", "kernel", "vertex", "fragment", "visible", "object", "mesh", "device", "constant", "thread",
            "threadgroup", "threadgroup_imageblock", "ray_data", "object_data", "stage_in", "patch",
            "half", "bfloat", "uchar", "ushort", "uint", "ulong", "size_t", "ptrdiff_t", "sampler", "buffer",
            "int8_t", "uint8_t", "int16_t", "uint16_t", "int32_t", "uint32_t", "int64_t", "uint64_t",
            "texture1d", "texture1d_array", "texture2d", "texture2d_array", "texture2d_ms", "texture2d_ms_array",
            "texture3d", "texturecube", "texturecube_array", "texture_buffer", "depth2d", "depth2d_array",
            "depth2d_ms", "depth2d_ms_array", "depthcube", "depthcube_array",
        ]
        let scalars = ["bool", "char", "uchar", "short", "ushort", "int", "uint", "long", "ulong", "half", "float", "bfloat"]
        var words = Set(keywords)
        for scalar in scalars {
            for width in 2 ... 4 {
                words.insert("\(scalar)\(width)")
                words.insert("packed_\(scalar)\(width)")
            }
        }
        for scalar in ["half", "float"] {
            for columns in 2 ... 4 {
                for rows in 2 ... 4 { words.insert("\(scalar)\(columns)x\(rows)") }
            }
        }
        return words
    }()

    /// The bindings a draw of `points` uses, in the order the points declare their attributes.
    public static func bindings(for points: Points) -> ContiguousArray<AttributeBinding> {
        var bindings = ContiguousArray<AttributeBinding>()
        assign(points.attributes.lazy.map(\.key), into: &bindings)
        return bindings
    }

    /// Every attribute a shader can name, with its slot: each of `bindings` whose name is a shader
    /// identifier, or, with no bindings (a material's own layout), each slot `descriptor` describes,
    /// under its canonical name. What the generated `Vertex` struct and the `HAS_` and
    /// `SATIN_BUFFER_` macros are made from.
    static func forEachShaderName(descriptor: MTLVertexDescriptor, bindings: ContiguousArray<AttributeBinding>,
                                  _ body: (_ shaderName: String, _ index: VertexAttributeIndex) -> Void) {
        if bindings.isEmpty {
            for index in VertexAttributeIndex.allCases where descriptor.attributes[index.rawValue].format != .invalid {
                if let name = AttributeName(standardIndex: index)?.shaderName { body(name, index) }
            }
        } else {
            for binding in bindings {
                if let name = binding.key.shaderName { body(name, binding.index) }
            }
        }
    }

    /// Whether `name` can become part of a Metal macro name: letters, digits and underscores,
    /// starting with a letter. A custom attribute with another name still binds and is found by
    /// `Geometry.location(of:)`, but has no shader macros.
    public static func isShaderIdentifier(_ name: String) -> Bool {
        guard let first = name.unicodeScalars.first, first.isASCII, first.properties.isAlphabetic else { return false }
        return name.unicodeScalars.allSatisfy { $0.isASCII && ($0.properties.isAlphabetic || ("0" ... "9").contains($0) || $0 == "_") }
    }
}

/// Where a geometry's named attribute is, for a renderer that binds or reads it itself: its slots,
/// and the offset and stride it has in the buffer as bound.
public struct AttributeLocation: Equatable {
    public let key: AttributeName
    public let index: VertexAttributeIndex
    public let bufferIndex: VertexBufferIndex
    /// Where the attribute starts in each element of the buffer as bound: an interleaved member's
    /// offset, or 0, since a published attribute's buffer is bound at its own offset.
    public let byteOffset: Int
    public let byteStride: Int
    /// Its vertex format, or nil when a shader reads it from its buffer itself (`PublishedAttribute.isPulled`).
    public let vertexFormat: MTLVertexFormat?
    /// A published attribute's scalar type and component count, which a shader reading a pulled
    /// attribute needs; nil for other attributes, which have a vertex format.
    public let scalar: AttributeScalar?
    public let components: Int
}
