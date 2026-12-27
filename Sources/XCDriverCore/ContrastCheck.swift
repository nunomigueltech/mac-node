/// Whether an audit that was asked for the contrast checked it. The engine judges it on pictures that it asks for.
public enum ContrastCheck {
    /// Why it did not, or nil. An app that shows no text gives the engine nothing to ask for.
    public static func findProblem(answeredPictures: Int, skippedPictures: Int, isTextShown: Bool) -> String? {
        guard answeredPictures == 0 else { return nil }
        if skippedPictures > 0 {
            return "every picture it asked for lies outside the app's windows, so no contrast was checked"
        }
        return isTextShown ? "the engine asked for no picture although the app shows text, so no contrast was checked" : nil
    }
}
