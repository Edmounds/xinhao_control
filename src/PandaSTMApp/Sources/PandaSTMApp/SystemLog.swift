import Foundation

public enum LogLevel: String, CaseIterable, Identifiable, Sendable {
    case info = "INFO"
    case debug = "DEBUG"
    case error = "ERROR"

    public var id: String { rawValue }
}

public struct SystemLogEntry: Identifiable, Sendable {
    public let id: UUID
    public let timestamp: Date
    public let level: LogLevel
    public let category: String
    public let message: String

    @MainActor
    private static let clockFormat: DateFormatter = {
        let formatter = DateFormatter()
        formatter.locale = Locale(identifier: "en_US_POSIX")
        formatter.dateFormat = "HH:mm:ss.SSS"
        return formatter
    }()

    @MainActor
    var clockTime: String { Self.clockFormat.string(from: timestamp) }
}
