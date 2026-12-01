import Foundation

/// Local snapshot of the read-only "agy /usage" result. The original output
/// and unrelated command metadata are discarded at import.
public struct AntigravityQuotaSnapshot: Codable, Equatable, Sendable {
    public enum Window: String, Codable, Hashable, Sendable {
        case fiveHour = "5h"
        case weekly
    }

    public struct Group: Codable, Equatable, Identifiable, Sendable {
        public let name: String
        public let buckets: [Bucket]
        public var id: String { name }
    }

    public struct Bucket: Codable, Equatable, Identifiable, Sendable {
        public let id: String
        public let window: Window
        public let remainingFraction: Decimal?
        public let resetAt: Date?
    }

    public enum ImportError: LocalizedError, Equatable, Sendable {
        case tooLarge
        case invalidOutput
        case invalidQuota

        public var errorDescription: String? {
            switch self {
            case .tooLarge:
                String(localized: "导入内容过大。请复制 Antigravity 的额度查询结果。")
            case .invalidOutput:
                String(localized: "无法识别查询结果。请复制 agy /usage 成功返回的完整 JSON。")
            case .invalidQuota:
                String(localized: "查询结果缺少有效的五小时或每周额度，或包含无效读数。")
            }
        }
    }

    public let importedAt: Date
    public let groups: [Group]

    public static func parse(_ input: String, importedAt: Date = .now) throws -> Self {
        guard input.utf8.count <= 128 * 1024 else { throw ImportError.tooLarge }
        guard let result = try? JSONDecoder().decode(UsageResult.self, from: Data(input.utf8)),
              result.status == "SUCCESS",
              result.numTurns == 0,
              result.command.name == "usage" else {
            throw ImportError.invalidOutput
        }

        let rawGroups = result.command.data.groups
        guard (1...16).contains(rawGroups.count) else { throw ImportError.invalidQuota }

        let seconds = ISO8601DateFormatter()
        let fractionalSeconds = ISO8601DateFormatter()
        fractionalSeconds.formatOptions = [.withInternetDateTime, .withFractionalSeconds]

        var groups: [Group] = []
        var groupNames: Set<String> = []
        var bucketIDs: Set<String> = []
        for rawGroup in rawGroups {
            guard isDisplayName(rawGroup.name),
                  groupNames.insert(rawGroup.name.lowercased()).inserted,
                  rawGroup.buckets.count <= 16 else {
                throw ImportError.invalidQuota
            }
            var buckets: [Bucket] = []
            var windows: Set<Window> = []
            for rawBucket in rawGroup.buckets {
                // Only expose the windows documented for these model pools.
                guard let window = Window(rawValue: rawBucket.window) else { continue }
                guard isBucketID(rawBucket.id),
                      bucketIDs.insert(rawBucket.id).inserted,
                      windows.insert(window).inserted else {
                    throw ImportError.invalidQuota
                }
                if let fraction = rawBucket.remainingFraction,
                   fraction.isNaN || !(0...1).contains(fraction) {
                    throw ImportError.invalidQuota
                }

                let resetAt: Date?
                if let timestamp = rawBucket.resetTime {
                    guard let date = fractionalSeconds.date(from: timestamp) ?? seconds.date(from: timestamp) else {
                        throw ImportError.invalidQuota
                    }
                    resetAt = date
                } else {
                    resetAt = nil
                }
                buckets.append(Bucket(id: rawBucket.id, window: window,
                                      remainingFraction: rawBucket.remainingFraction, resetAt: resetAt))
            }

            if !buckets.isEmpty {
                groups.append(Group(name: rawGroup.name, buckets: buckets))
            }
        }
        guard !groups.isEmpty else { throw ImportError.invalidQuota }
        return Self(importedAt: importedAt, groups: groups)
    }

    private static let displayNameCharacters = CharacterSet.alphanumerics
        .union(CharacterSet(charactersIn: " &()+-./"))

    private static func isDisplayName(_ value: String) -> Bool {
        !value.isEmpty && value.utf8.count <= 80 &&
            value == value.trimmingCharacters(in: .whitespacesAndNewlines) &&
            value.unicodeScalars.allSatisfy { displayNameCharacters.contains($0) }
    }

    private static let bucketIDCharacters = CharacterSet(
        charactersIn: "abcdefghijklmnopqrstuvwxyzABCDEFGHIJKLMNOPQRSTUVWXYZ0123456789-_."
    )

    private static func isBucketID(_ value: String) -> Bool {
        !value.isEmpty && value.utf8.count <= 64 &&
            value.unicodeScalars.allSatisfy { bucketIDCharacters.contains($0) }
    }
}

private struct UsageResult: Decodable {
    let status: String
    let numTurns: Int
    let command: Command

    private enum CodingKeys: String, CodingKey {
        case status, command
        case numTurns = "num_turns"
    }

    struct Command: Decodable {
        let name: String
        let data: Payload
    }

    struct Payload: Decodable {
        let groups: [Group]
    }

    struct Group: Decodable {
        let name: String
        let buckets: [Bucket]
    }

    struct Bucket: Decodable {
        let id: String
        let window: String
        let remainingFraction: Decimal?
        let resetTime: String?

        private enum CodingKeys: String, CodingKey {
            case id, window
            case remainingFraction = "remaining_fraction"
            case resetTime = "reset_time"
        }
    }
}
