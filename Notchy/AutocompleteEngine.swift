import Foundation

actor AutocompleteEngine {
    static let shared = AutocompleteEngine()
    private let ranker = AutocompleteRanker()
    private let store: CommandStore
    private let privacy: PrivacyPreferences
    private var epoch: UUID

    init(store: CommandStore = .shared, privacy: PrivacyPreferences = .shared) {
        self.store = store
        self.privacy = privacy
        epoch = privacy.snapshot.commandEpoch
    }

    func clearCache() { ranker.clearCache() }

    var cachedCommandCount: Int { ranker.cachedCommandCount }

    func suggestions(for input: String, in directory: String) async -> [AutocompleteSuggestion] {
        let requestedEpoch = privacy.snapshot.commandEpoch
        if epoch != requestedEpoch { ranker.clearCache(); epoch = requestedEpoch }
        guard input.count >= 2, !privacy.snapshot.isErasing else { return [] }
        let commands = await store.commands(for: directory)
        guard privacy.snapshot.commandEpoch == requestedEpoch else { return [] }
        return ranker.rank(input: input, commands: commands)
    }
}
