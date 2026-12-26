import Foundation

/// Shared switch for every writer to `~/susurrus_debug.log`.
public enum DebugLog {
    /// True inside `swift test`: tests ran the real services and wrote
    /// dozens of start/stop lines with one timestamp into the user's log
    /// (11-18, 11-20), which read like a second app instance.
    public static let isTestProcess: Bool = {
        let name = ProcessInfo.processInfo.processName
        let env = ProcessInfo.processInfo.environment
        return name == "xctest" || name == "swiftpm-testing-helper" || name.hasSuffix("PackageTests")
            || env["XCTestConfigurationFilePath"] != nil || env["XCTestSessionIdentifier"] != nil
            || NSClassFromString("XCTestCase") != nil
    }()

    /// Appends to the log and drops the line if that fails. The older
    /// `write(_:)` raises an exception Swift can't catch, so a full disk
    /// aborted the app at launch (12-23).
    public static func append(_ line: String, toPath path: String) {
        let data = Data(line.utf8)
        if let handle = FileHandle(forWritingAtPath: path) {
            append(data, to: handle)
        } else {
            FileManager.default.createFile(atPath: path, contents: data)
        }
    }

    /// Returns false when the write failed. Closes the handle either way.
    @discardableResult
    static func append(_ data: Data, to handle: FileHandle) -> Bool {
        defer { try? handle.close() }
        do {
            try handle.seekToEnd()
            try handle.write(contentsOf: data)
            return true
        } catch {
            return false
        }
    }
}
