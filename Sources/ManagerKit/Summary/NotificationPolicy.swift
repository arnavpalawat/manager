import Foundation

/// A notification worth sending about one terminal.
public struct Notice: Equatable, Sendable {
    public enum Kind: String, Sendable { case waiting, failed, finished }
    public let kind: Kind
    public let title: String
    public let body: String
}

/// Decides when a terminal's status change deserves a notification. Pure and testable;
/// the app adds delivery, throttling and "is the user looking at it" context.
public enum NotificationPolicy {
    /// Commands shorter than this don't announce that they finished.
    public static let longCommand: TimeInterval = 10
    /// Minimum gap between notices of the same kind for the same terminal.
    public static let throttle: TimeInterval = 30

    /// - Parameters:
    ///   - finishedDuration: run time of a job that just returned to the prompt, if any.
    ///   - userIsLooking: the app is frontmost and this terminal is focused (then nothing is sent).
    public static func notice(from old: TermStatus, to new: TermStatus,
                              finishedDuration: TimeInterval?, userIsLooking: Bool) -> Notice? {
        guard !userIsLooking, old != new else { return nil }
        if new.state == .waiting && old.state != .waiting {
            return Notice(kind: .waiting, title: "Needs your input", body: line(new))
        }
        if new.state == .failed && old.state != .failed {
            return Notice(kind: .failed, title: "Error", body: line(new))
        }
        if let d = finishedDuration, d >= longCommand, new.state == .idle || new.state == .succeeded {
            return Notice(kind: .finished, title: "Finished", body: line(new))
        }
        return nil
    }

    static func line(_ s: TermStatus) -> String {
        guard let d = s.detail, !d.isEmpty else { return s.headline }
        return s.headline + "\n" + d
    }
}

/// Per-terminal, per-kind rate limit.
public struct NoticeThrottle: Sendable {
    private var last: [String: Date] = [:]
    public init() {}

    /// True if a notice may be sent now (and records it).
    public mutating func allow(_ kind: Notice.Kind, for key: String, at now: Date = Date()) -> Bool {
        let k = key + "/" + kind.rawValue
        if let t = last[k], now.timeIntervalSince(t) < NotificationPolicy.throttle { return false }
        last[k] = now
        return true
    }

    public mutating func forget(_ key: String) { last = last.filter { !$0.key.hasPrefix(key + "/") } }
}
