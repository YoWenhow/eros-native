import Foundation
import ErosServices

/// Complete decision shared by the interception probe and its sequence tests.
/// A child or a tab switch always clears the library root's double-tap pair.
struct TabReselection: Sendable {
    struct Decision: Equatable, Sendable {
        let forwardSelection: Bool
        let scrollToTop: Bool
        let refresh: Bool
    }
    private var library = LibraryTabInteraction()
    init() {}
    mutating func reset() { library.reset() }
    mutating func select(tab: Int, reselected: Bool, isRoot: Bool?,
        position: TabScrollInteraction.Position, enabled: Bool, voiceOver: Bool,
        at now: Duration) -> Decision {
        guard enabled else { reset(); return .init(forwardSelection: false, scrollToTop: false, refresh: false) }
        guard reselected else { reset(); return .init(forwardSelection: true, scrollToTop: false, refresh: false) }
        guard let isRoot else { reset(); return .init(forwardSelection: false, scrollToTop: false, refresh: false) }
        guard isRoot else {
            reset()
            let child = TabScrollInteraction.select(reselected: true, isRoot: false, position: position)
            return .init(forwardSelection: child == .nativeSelection, scrollToTop: child == .scrollToTop, refresh: false)
        }
        guard tab == 0 else { reset(); return .init(forwardSelection: true, scrollToTop: false, refresh: false) }
        let action = library.select(tab: 0, reselected: true, rootVisible: true,
            enabled: true, voiceOver: voiceOver, at: now)
        return .init(forwardSelection: true, scrollToTop: true, refresh: action == .refresh)
    }
}
