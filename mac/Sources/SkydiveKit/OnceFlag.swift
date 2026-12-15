import Foundation

/// Thread-safe boolean that can be set once ("has the first action happened yet?").
public final class OnceFlag: @unchecked Sendable {
    private var value = false
    private let lock = NSLock()
    public init() {}
    /// Sets the flag; returns true only for the first call.
    public func set() -> Bool { lock.withLock { defer { value = true }; return !value } }
}
