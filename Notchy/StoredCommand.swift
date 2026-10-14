import Foundation

nonisolated struct StoredCommand: Codable, Equatable {
    var text: String
    var count: Int
    var lastUsed: Date
}

nonisolated struct CommandFile: Codable {
    var commands: [StoredCommand]
    var seededRunID: String?
}
