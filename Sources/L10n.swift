import Foundation

/// The app speaks Russian when the first preferred macOS language is Russian,
/// and English otherwise.
enum L10n {
    static let isRussian: Bool = {
        guard let first = Locale.preferredLanguages.first else { return false }
        return first.lowercased().hasPrefix("ru")
    }()
}

/// Picks the English or Russian text for the current system language.
func tr(_ english: String, _ russian: String) -> String {
    L10n.isRussian ? russian : english
}
