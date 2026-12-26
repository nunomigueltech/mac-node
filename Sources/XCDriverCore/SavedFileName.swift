import Foundation

/// The file name that a save panel gives for what was typed into its name field.
public enum SavedFileName {
    /// Only the last part of what was typed, so that the file stays in the panel's folder, with the first of
    /// `allowedExtensions` added unless it has one of them. Nil where that leaves no file name.
    public static func resolve(_ typed: String, allowedExtensions: [String]) -> String? {
        let name = (typed as NSString).lastPathComponent
        guard !["", ".", "..", "/"].contains(name) else { return nil }
        let typedExtension = (name as NSString).pathExtension.lowercased()
        guard let required = allowedExtensions.first, !allowedExtensions.contains(typedExtension) else { return name }
        return "\(name).\(required)"
    }
}
