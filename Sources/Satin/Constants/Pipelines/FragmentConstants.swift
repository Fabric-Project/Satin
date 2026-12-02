//
//  FragmentFunction.swift
//
//
//  Created by Reza Ali on 3/17/23.
//

import Foundation

public enum FragmentConstantIndex: Int {
    case Custom0 = 0
}

public enum FragmentBufferIndex: Int {
    case VertexUniforms = 0
    case MaterialUniforms = 1
    case Lighting = 2
    case Shadows = 3
    case ShadowData = 4
    case Custom0 = 5
    case Custom1 = 6
    case Custom2 = 7
    case Custom3 = 8
    case Custom4 = 9
    case Custom5 = 10
    case Custom6 = 11
    case Custom7 = 12
    case Custom8 = 13
    case Custom9 = 14
    case Custom10 = 15
    case ProjectorMatrices = 16
    case ProjectorTransforms = 17
    case DirectShadows = 18
    case DirectShadowMatrices = 19
    /// A material's point sprite uniforms (`PointSpriteUniforms`).
    case PointSprite = 20
    /// A material's shadow alpha uniforms (`ShadowAlphaUniforms`), for `ShadowAlpha.cutoff`.
    case ShadowAlpha = 21
}

public enum FragmentTextureIndex: Int {
    case Custom0 = 0
    case Custom1 = 1
    case Custom2 = 2
    case Custom3 = 3
    case Custom4 = 4
    case Custom5 = 5
    case Custom6 = 6
    case Custom7 = 7
    case Custom8 = 8
    case Custom9 = 9
    case Custom10 = 10
    case Custom11 = 11
    case Custom12 = 12
    case Custom13 = 13
    case Custom14 = 14
    case Custom15 = 15
    case Custom16 = 16
    case Custom17 = 17
    case Custom18 = 18
    case Custom19 = 19
    case Custom20 = 20
    case Custom21 = 21
    case Custom22 = 22
    case Custom23 = 23
    case Custom24 = 24
    case Shadow0 = 25
    case Shadow1 = 26
    case Shadow2 = 27
    case Shadow3 = 28
    case Shadow4 = 29
    case Shadow5 = 30
    case Shadow6 = 31
    case Shadow7 = 32
    case Projector0 = 33
    case DirectShadow0 = 41
    /// A material's point sprite texture: past every direct shadow texture.
    case PointSprite = 89
}

public enum FragmentSamplerIndex: Int {
    case Custom0 = 0
    case Custom1 = 1
    case Custom2 = 2
    case Custom3 = 3
    case Custom4 = 4
    case Custom5 = 5
    case Custom6 = 6
    case Custom7 = 7
    case Custom8 = 8
    case Custom9 = 9
    case Custom10 = 10
    case Custom11 = 11
    case Custom12 = 12
    case Custom13 = 13
    case Custom14 = 14
    case Custom15 = 15
    case Custom16 = 16
    case Custom17 = 17
    case Custom18 = 18
    case Custom19 = 19
    case Custom20 = 20
    case Custom21 = 21
    case Custom22 = 22
    case Custom23 = 23
    case Custom24 = 24
    case Shadow0 = 25
    case Shadow1 = 26
    case Shadow2 = 27
    case Shadow3 = 28
    case Shadow4 = 29
    case Shadow5 = 30
    case Shadow6 = 31
    case Shadow7 = 32
}
