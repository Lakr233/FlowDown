import Foundation

public protocol Updatable: AnyObject {
    func markModified(_ date: Date)

    @discardableResult
    func update<Value: Equatable>(_ keyPath: KeyPath<Self, Value>, to newValue: Value) -> Bool

    @discardableResult
    func update<Value: Equatable>(_ keyPath: ReferenceWritableKeyPath<Self, Value>, to newValue: Value) -> Bool

    func assign<Value>(_ keyPath: KeyPath<Self, Value>, to newValue: Value)
    func assign<Value>(_ keyPath: ReferenceWritableKeyPath<Self, Value>, to newValue: Value)
}

public extension Updatable {
    @discardableResult
    func update<Value: Equatable>(_ keyPath: KeyPath<Self, Value>, to newValue: Value) -> Bool {
        guard let writable = keyPath as? ReferenceWritableKeyPath<Self, Value> else {
            assertionFailure("Attempted to update a read-only keyPath: \(keyPath)")
            return false
        }
        return update(writable, to: newValue)
    }

    @discardableResult
    func update<Value: Equatable>(_ keyPath: ReferenceWritableKeyPath<Self, Value>, to newValue: Value) -> Bool {
        guard self[keyPath: keyPath] != newValue else { return false }
        assign(keyPath, to: newValue)
        return true
    }

    func assign<Value>(_ keyPath: KeyPath<Self, Value>, to newValue: Value) {
        guard let writable = keyPath as? ReferenceWritableKeyPath<Self, Value> else {
            assertionFailure("Attempted to assign to a read-only keyPath: \(keyPath)")
            return
        }
        assign(writable, to: newValue)
    }

    func assign<Value>(_ keyPath: ReferenceWritableKeyPath<Self, Value>, to newValue: Value) {
        self[keyPath: keyPath] = newValue
        markModified(.now)
    }
}
