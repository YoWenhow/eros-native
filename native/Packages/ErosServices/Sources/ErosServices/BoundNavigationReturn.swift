import Foundation

/// Reconciles native return decisions with a bound navigation path. Observing
/// a new incoming transition must not erase an older return's acknowledgement.
@MainActor public final class BoundNavigationReturn<Route: Equatable> {
    private struct Pending {
        let id: UUID
        let original: [Route]
        let target: [Route]
    }
    private var observations: [UUID: Pending] = [:]
    private var acknowledgement: Pending?
    private let isSingleUse: (Route) -> Bool
    public init(isSingleUse: @escaping (Route) -> Bool = { _ in false }) {
        self.isSingleUse = isSingleUse
    }
    public func begin(from original: [Route], to target: [Route]) -> UUID? {
        guard target.count < original.count, original.starts(with: target) else { return nil }
        let id = UUID()
        observations[id] = Pending(id: id, original: original, target: target)
        return id
    }
    public func commit(_ id: UUID, current: [Route]) -> [Route]? {
        guard let value = observations.removeValue(forKey: id), current == value.original else { return nil }
        acknowledgement = value
        return value.target
    }
    public func endObservation(_ id: UUID) { observations[id] = nil }
    public func cancel(_ id: UUID) {
        observations[id] = nil
        if acknowledgement?.id == id { acknowledgement = nil }
    }
    public func acceptsBinding(_ value: [Route], current: [Route]) -> Bool {
        guard let pending = acknowledgement, current != value else { return true }
        // After a second pop, the first pop's acknowledgement can restore the
        // page we just left. Only reject a route that cannot be pushed again.
        if value == pending.original, let leaf = value.last, isSingleUse(leaf) { return false }
        return value != pending.target
    }
    public func invalidate() { observations = [:]; acknowledgement = nil }
}
