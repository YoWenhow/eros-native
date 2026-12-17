import ErosCore

actor MutableSessionProvider: SessionProvider {
    private var state: SessionState
    init(_ state: SessionState) { self.state = state }
    func current() -> SessionState { state }
    /// SessionManager must cancel old work and advance generation before publishing a new state.
    func update(_ state: SessionState) { self.state = state }
}
