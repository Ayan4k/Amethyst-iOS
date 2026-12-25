//
//  NSPredicateUtilitiesExternal.swift
//  Amethyst
//
//  Swift conversion of customcontrols/NSPredicateUtilitiesExternal.h/.m.
//  Same class name, selectors and behaviour; no redesign.
//
//  ControlButton copies every class method of this class onto the
//  private _NSPredicateUtilities class at runtime (class_copyMethodList
//  on the metaclass), so NSExpression can evaluate cbrt:/ceil:/sin:/...
//  in dynamic positions. Every method below is therefore an @objc class
//  method taking and returning NSNumber, with the exact original
//  selector, and no extra @objc class methods may be added here (they
//  would be copied onto _NSPredicateUtilities too). dp:/px: were
//  #if 0 in the original and stay absent.
//
//  The bridging header must NOT import
//  customcontrols/NSPredicateUtilitiesExternal.h (this file now
//  defines the class).
//

import Darwin
import Foundation

@objc(NSPredicateUtilitiesExternal)
class NSPredicateUtilitiesExternal: NSObject {

    @objc class func cbrt(_ number: NSNumber) -> NSNumber {
        return NSNumber(value: Darwin.cbrt(number.doubleValue))
    }

    @objc class func ceil(_ number: NSNumber) -> NSNumber {
        return NSNumber(value: Darwin.ceil(number.doubleValue))
    }

    @objc class func signum(_ number: NSNumber) -> NSNumber {
        if number.doubleValue > 0 {
            return NSNumber(value: 1)
        } else if number.doubleValue < 0 {
            return NSNumber(value: -1)
        } else {
            return NSNumber(value: 0)
        }
    }

    @objc class func asin(_ number: NSNumber) -> NSNumber {
        return NSNumber(value: Darwin.asin(number.doubleValue))
    }

    @objc class func sin(_ number: NSNumber) -> NSNumber {
        return NSNumber(value: Darwin.sin(number.doubleValue))
    }

    @objc class func sinh(_ number: NSNumber) -> NSNumber {
        return NSNumber(value: Darwin.sinh(number.doubleValue))
    }

    @objc class func acos(_ number: NSNumber) -> NSNumber {
        return NSNumber(value: Darwin.acos(number.doubleValue))
    }

    @objc class func cos(_ number: NSNumber) -> NSNumber {
        return NSNumber(value: Darwin.cos(number.doubleValue))
    }

    @objc class func cosh(_ number: NSNumber) -> NSNumber {
        return NSNumber(value: Darwin.cosh(number.doubleValue))
    }

    @objc class func atan(_ number: NSNumber) -> NSNumber {
        return NSNumber(value: Darwin.atan(number.doubleValue))
    }

    @objc class func tan(_ number: NSNumber) -> NSNumber {
        return NSNumber(value: Darwin.tan(number.doubleValue))
    }

    @objc class func tanh(_ number: NSNumber) -> NSNumber {
        return NSNumber(value: Darwin.tanh(number.doubleValue))
    }

    @objc class func log2(_ number: NSNumber) -> NSNumber {
        return NSNumber(value: Darwin.log2(number.doubleValue))
    }

    @objc class func log10(_ number: NSNumber) -> NSNumber {
        return NSNumber(value: Darwin.log10(number.doubleValue))
    }
}
