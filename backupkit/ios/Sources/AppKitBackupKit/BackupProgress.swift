import Foundation

/// Which leg of a transfer a progress report belongs to — it decides whether the UI says
/// "uploading", "downloading" or "compressing".
public enum TransferPhase: String, Sendable, CaseIterable {
    case uploading
    case downloading
    case compressing
}

/// Per-media-file progress. Media movement is where nearly all the time goes, so the unit is
/// media files, not bytes — same choice as Android's `BackupProgress`.
public struct BackupProgress: Equatable, Sendable {
    public let phase: TransferPhase
    public let completed: Int
    public let total: Int

    public init(phase: TransferPhase, completed: Int, total: Int) {
        self.phase = phase
        self.completed = completed
        self.total = total
    }

    /// `0...1`, or `nil` while the total is still unknown.
    public var fraction: Double? {
        guard total > 0 else { return nil }
        return min(1, Double(completed) / Double(total))
    }
}

/// Progress sink. A plain closure type would work in Swift, but an explicit protocol keeps the
/// call site readable and leaves room for a listener that also needs a start/finish hook.
public protocol ProgressListener: AnyObject {
    func onProgress(_ progress: BackupProgress)
}

public final class ClosureProgressListener: ProgressListener {
    private let handler: (BackupProgress) -> Void

    public init(_ handler: @escaping (BackupProgress) -> Void) {
        self.handler = handler
    }

    public func onProgress(_ progress: BackupProgress) {
        handler(progress)
    }
}
