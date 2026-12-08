//
//  AttributeTransformKind.swift
//  Satin
//

/// How an attribute's values change when the points or geometry holding them are moved by a
/// transform. It belongs to the attribute's name, so every node that moves points treats each
/// attribute the same way, and a new canonical name says in one place what moving it means.
public enum AttributeTransformKind: Hashable {
    /// A place: the whole affine transform, translation included.
    case point
    /// A surface normal: the inverse transpose of the transform's linear part, kept unit length.
    /// A singular transform gives zero, and a mirroring one keeps it facing out.
    case normal
    /// A unit direction along the surface: the transform's linear part, no translation, kept unit
    /// length. A fourth component, a tangent's handedness, is kept as it is.
    case tangent
    /// A unit quaternion x y z w: the transform's rotation applied before it. Scale and shear are
    /// left to `scale`; a mirroring transform can't be a rotation, so it doesn't turn the quaternion
    /// over.
    case orientation
    /// Per-axis scale: multiplied by the length of each of the transform's axes. Exact for a
    /// uniform scale; a non-uniform scale of a rotated element is approximated.
    case scale
    /// Data a transform doesn't change: colors, coordinates, sizes, weights, custom names.
    case none
}

public extension AttributeName {
    /// What moving this attribute's values by a transform does to them.
    var transformKind: AttributeTransformKind {
        switch self {
            case .position, .previousPosition: return .point
            case .normal: return .normal
            case .tangent, .bitangent, .binormal, .shadingBasisU, .shadingBasisV: return .tangent
            case .rotation: return .orientation
            case .scale: return .scale
            case .texcoord, .color, .anisotropy, .occlusion, .edgeCrease, .jointIndices, .jointWeights,
                 .size, .sh, .strokeStart, .custom:
                return .none
        }
    }
}
