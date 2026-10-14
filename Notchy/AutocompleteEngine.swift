import Foundation

actor AutocompleteEngine {
    static let shared = AutocompleteEngine()
    private let ranker = AutocompleteRanker()

    func suggestions(for input: String, in directory: String) async -> [AutocompleteSuggestion] {
        guard input.count >= 2 else { return [] }
        let commands = await CommandStore.shared.commands(for: directory)
        return ranker.rank(input: input, commands: commands)
    }
}
