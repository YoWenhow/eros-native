/// Bounded detail readback tied to one accepted feed. The active rules are
/// evaluated against these tags on every projection.
public struct LibraryRuleTags: Sendable {
    private var context: RequestContext?
    private var keys: [GalleryKey] = []
    private var values: [GalleryKey: [TagGroup]] = [:]

    public init() {}

    public func tags(for context: RequestContext?) -> [GalleryKey: [TagGroup]] {
        self.context == context ? values : [:]
    }

    public mutating func record(_ tags: [TagGroup], for key: GalleryKey, context: RequestContext) {
        if self.context != context {
            self.context = context
            keys.removeAll()
            values.removeAll()
        }
        keys.removeAll { $0 == key }
        keys.append(key)
        values[key] = tags
        if keys.count > 128 { values.removeValue(forKey: keys.removeFirst()) }
    }
}
