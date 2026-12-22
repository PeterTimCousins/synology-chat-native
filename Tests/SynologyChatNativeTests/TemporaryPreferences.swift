import Foundation

/// A preference suite in the temporary folder. A plain suite name leaves an empty file in
/// ~/Library/Preferences for every run, even after its values are removed.
func temporaryPreferences(_ prefix: String) -> String {
    NSTemporaryDirectory() + prefix + UUID().uuidString
}
