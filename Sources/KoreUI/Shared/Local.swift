import Combine

final class Local<Value>: ObservableObject {
    let objectWillChange = ObservableObjectPublisher()
    private let same: (Value, Value) -> Bool
    var value: Value {
        willSet { if !same(value, newValue) { objectWillChange.send() } }
    }

    init(_ value: Value) {
        self.value = value
        same = { _, _ in false }
    }

    init(_ value: Value) where Value: Equatable {
        self.value = value
        same = (==)
    }
}

final class Held<Value>: ObservableObject {
    var value: Value
    init(_ value: Value) { self.value = value }
}
