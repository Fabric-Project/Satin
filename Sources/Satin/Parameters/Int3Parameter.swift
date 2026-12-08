//
//  Int3Parameter.swift
//  Satin
//
//  Created by Reza Ali on 2/10/20.
//  Copyright © 2020 Reza Ali. All rights reserved.
//

import Foundation
import simd

public final class Int3Parameter: GenericParameterWithMinMax<simd_int3> {
    override public var type: ParameterType { .int3 }

    /// Without a range, a slider takes 0...1 and an input field takes all an int32 holds, which is
    /// what a shader reads: a field is clamped to its range, and 0...1 would hold a count to 0 or 1.
    public convenience init(_ label: String, _ value: ValueType, _ controlType: ControlType = .none, _ description:String = "") {
        if controlType == .inputfield {
            self.init(label, value, ValueType(repeating: .min), ValueType(repeating: .max), controlType, description)
        } else {
            self.init(label, value, .zero, .one, controlType, description)
        }
    }

    override public func clone() -> any Parameter {
        Int3Parameter(label, value, min, max, controlType, description)
    }
}
