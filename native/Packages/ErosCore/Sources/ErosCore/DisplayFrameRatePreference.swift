public enum DisplayFrameRatePreference {
    /// An active scene may express an opt-in preference up to its display's advertised limit.
    public static func target(prefers120Hz: Bool, sceneIsActive: Bool, screenMaximum: Int) -> Int? {
        guard prefers120Hz, sceneIsActive, screenMaximum > 0 else { return nil }
        return min(120, screenMaximum)
    }
}
