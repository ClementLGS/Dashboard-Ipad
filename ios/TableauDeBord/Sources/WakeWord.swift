import Foundation

/// Cherche « Claude » dans les trois premiers mots d'une transcription (la dictée française écrit
/// aussi « Clode », « Cloud »…). Renvoie ce qui suit (la question, éventuellement vide), ou nil.
enum WakeWord {
    static let variants: Set<String> = ["claude", "claudes", "claud", "clode", "clod", "cloud", "klod", "klaude"]

    static func question(in text: String) -> String? {
        let words = text.split(whereSeparator: { $0.isWhitespace }).map(String.init)
        for (i, w) in words.prefix(3).enumerated() {
            let bare = w.lowercased().trimmingCharacters(in: CharacterSet.punctuationCharacters)
            if variants.contains(bare) { return words.dropFirst(i + 1).joined(separator: " ") }
        }
        return nil
    }
}
