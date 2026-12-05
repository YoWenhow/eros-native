/// Records whether this key actually displayed an on-screen placeholder.
public struct PreviewArrivalState<Key: Equatable> {
    private var placeholder: Key?

    public init() {}

    public func waitsForImage(_ key: Key) -> Bool { placeholder == key }

    public mutating func observe(key: Key, visible: Bool, ready: Bool) {
        placeholder = visible && !ready ? key : nil
    }
}
