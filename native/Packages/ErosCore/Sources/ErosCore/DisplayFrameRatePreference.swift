public enum DisplayFrameRatePreference {
    /// Keep the system's adaptive rates available during slow motion and settling.
    public static func range(prefers120Hz: Bool, sceneIsActive: Bool, screenMaximum: Int) -> ClosedRange<Int>? {
        guard let maximum = target(prefers120Hz: prefers120Hz, sceneIsActive: sceneIsActive,
                                   screenMaximum: screenMaximum) else { return nil }
        return min(10, maximum)...maximum
    }

    /// An active scene may express an opt-in preference up to its display's advertised limit.
    public static func target(prefers120Hz: Bool, sceneIsActive: Bool, screenMaximum: Int) -> Int? {
        guard prefers120Hz, sceneIsActive, screenMaximum > 0 else { return nil }
        return min(120, screenMaximum)
    }
}
