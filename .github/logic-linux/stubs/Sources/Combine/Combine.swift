// What the logic tests need from Combine and CoreFoundation and Linux does not have.
import Foundation

public protocol ObservableObject: AnyObject {}

@propertyWrapper public struct Published<Value> {
    public var wrappedValue: Value
    public init(wrappedValue: Value) { self.wrappedValue = wrappedValue }
    public init(initialValue: Value) { self.wrappedValue = initialValue }
}

/// Only ever compared with each other, to tell a JSON true from a 1.
public func CFGetTypeID(_ n: NSNumber) -> Int { String(cString: n.objCType) == "c" ? 1 : 0 }
public func CFBooleanGetTypeID() -> Int { 1 }
