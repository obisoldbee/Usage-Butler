import Foundation

/// The bounded local receipt contains no destination, credentials, command output or quota body.
public struct QuotaAlertReceipt: Codable, Identifiable, Sendable {
    public enum State: String, Codable, Sendable {
        case unsent = "未发送", unconfirmed = "结果未确认", accepted = "已接受", failed = "发送失败",
             unavailable = "未配置", denied = "未获授权"
    }
    public struct Channel: Codable, Sendable {
        public let state: State
        public let attempts: Int
    }
    public struct Event: Codable, Equatable, Sendable {
        public enum Action: String, Codable, Sendable {
            case reset = "下次重置", refresh = "下次刷新", expiry = "到期"
        }
        public let action: Action
        public let at: Date
        public var metric: String?
    }

    public let id: UUID
    public let timestamp: Date
    public let title: String
    public var channels: [String: Channel]
    public var events: [Event]?

    static let key = "quota-delivery-history|v1"
    static func history(in markers: [String: String]) -> [Self] {
        guard let raw = markers[key] else { return [] }
        return (try? JSONDecoder().decode([Self].self, from: Data(raw.utf8))) ?? []
    }
    public static func history(in defaultsData: Data) -> [Self] {
        guard let markers = try? JSONDecoder().decode([String: String].self, from: defaultsData) else { return [] }
        return history(in: markers)
    }
    static func write(_ history: [Self], into markers: inout [String: String]) {
        if let bytes = try? JSONEncoder().encode(Array(history.prefix(20))) { markers[key] = String(decoding: bytes, as: UTF8.self) }
    }
}
