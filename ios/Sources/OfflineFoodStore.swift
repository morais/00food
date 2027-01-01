import CryptoKit
import Foundation

enum OfflineFoodOperation: Codable {
    case saveProfile(FoodProfile)
    case createFood(FoodItem)
    case log(FoodLog)
    case dismissFood(String)
    case setFruitVegPortions(String, Int)
    case moveLog(String, String)
    case deleteLog(String)
    case estimate(PendingEstimation, Data?)
    case clarifyEstimate(String, String, String)
    case deleteEstimate(String)
    case requestDailyFeedback(DailyFeedbackUpload)
}

struct OfflineFoodState: Codable {
    var snapshot: FoodSnapshot
    var operations: [OfflineFoodOperation]
}

enum OfflineFoodDisk {
    private static var directory: URL {
        FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask)[0]
            .appendingPathComponent("00Food", isDirectory: true)
    }

    private static func file(for token: String, in root: URL?) -> URL {
        let hash = SHA256.hash(data: Data(token.utf8)).map { String(format: "%02x", $0) }.joined()
        return (root ?? directory).appendingPathComponent("food-\(hash).json")
    }

    static func load(for token: String, in root: URL? = nil) throws -> OfflineFoodState? {
        let url = file(for: token, in: root)
        guard FileManager.default.fileExists(atPath: url.path) else { return nil }
        return try JSONDecoder().decode(OfflineFoodState.self, from: Data(contentsOf: url))
    }

    static func save(_ state: OfflineFoodState, for token: String, in root: URL? = nil) throws {
        try FileManager.default.createDirectory(at: root ?? directory, withIntermediateDirectories: true)
        let data = try JSONEncoder().encode(state)
        try data.write(to: file(for: token, in: root), options: [.atomic, .completeFileProtectionUntilFirstUserAuthentication])
    }

    static func renewSession(from oldToken: String, to newToken: String, accountId: String,
                             in root: URL? = nil, saveToken: (String) throws -> Void) throws {
        if let state = try load(for: oldToken, in: root) {
            guard state.snapshot.accountId == accountId else {
                throw FoodServiceError.sameAccountRequired
            }
            try save(state, for: newToken, in: root)
        }
        // Keep the old queue recoverable until the Keychain points to the new copy.
        do { try saveToken(newToken) }
        catch {
            try? clear(for: newToken, in: root)
            throw error
        }
        try? clear(for: oldToken, in: root)
    }

    static func clear(for token: String, in root: URL? = nil) throws {
        let url = file(for: token, in: root)
        if FileManager.default.fileExists(atPath: url.path) {
            try FileManager.default.removeItem(at: url)
        }
    }
}
