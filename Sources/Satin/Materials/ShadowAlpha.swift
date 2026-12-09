//
//  ShadowAlpha.swift
//  Satin
//

import Metal

/// How a material's alpha shapes the shadow it casts. A shadow map holds only depth, so each pixel
/// of a caster either casts or doesn't; these choose which. Shaders take it with
/// `SATIN_SHADOW_ALPHA_FRAGMENT_DATA`, `SATIN_ALPHA_CUTOFF(alpha)` and a `<name>ShadowFragment`
/// that calls `SATIN_SHADOW_ALPHA(alpha, position)`; see `ShadowAlpha.metal`.
///
/// Anything but `.opaque` draws the shadow with the material's own vertex function and its shadow
/// fragment, so point size, texture coordinates and color reach it, and a point sprite's disc or
/// texture shapes the shadow as it shapes the point. A fragment that can discard costs the shadow
/// pass its early depth test for that material's draws. A shader without a shadow fragment casts
/// as `.opaque` does.
public enum ShadowAlpha: Hashable, Sendable {
    /// Every pixel the material covers casts, as a depth-only pass draws it.
    case opaque
    /// Pixels whose alpha is below the cutoff cast nothing, and aren't drawn either, so what is seen
    /// matches its shadow: foliage, fences, cut-out sprites.
    case cutoff(Float)
    /// Each pixel casts with a chance equal to its alpha, by a hash of where it is, so filtered
    /// shadows of translucent things come out partial and soft. Drawing is unchanged: blending
    /// shows the translucency there.
    case hashed

    var mode: ShadowAlphaMode {
        switch self {
            case .opaque: .opaque
            case .cutoff: .cutoff
            case .hashed: .hashed
        }
    }
}

/// What compiles differently for each `ShadowAlpha`; a cutoff's value is a uniform, so changing it
/// compiles nothing.
enum ShadowAlphaMode: Hashable, Sendable {
    case opaque
    case cutoff
    case hashed
}

/// What the shadow alpha chunk reads at `FragmentBufferIndex.ShadowAlpha`.
struct ShadowAlphaUniforms {
    var cutoff: Float
}
