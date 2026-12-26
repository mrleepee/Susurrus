import Foundation
import Testing
@testable import SusurrusKit

/// Daily reviews 12-23 to 12-26, using the reports' real examples.
@Suite("Daily reviews 12-23 to 12-26")
struct DailyReview1223Tests {

    @Test("Counting up stays in words (12-23)", arguments: [
        "file name one two three etc",
        "One two three is a count",
        "steps four five six",
    ])
    func countingSequence(input: String) {
        #expect(TextNormalizer.normalize(input) == input)
    }

    @Test("Digit strings that don't count up still convert", arguments: [
        ("ticket one five one", "ticket 151"),
        ("ticket one two five", "ticket 125"),
        ("ticket one one nine", "ticket 119"),
    ])
    func digitStrings(input: String, expected: String) {
        #expect(TextNormalizer.normalize(input) == expected)
    }

    @Test("Whisper tokens in the preview don't count towards its length (12-22)")
    func previewTokens() {
        // 454 shown characters, 461 decoded, 111.5 s of audio.
        let segment = "<|startoftranscript|><|en|><|transcribe|><|0.00|>" + String(repeating: "word ", count: 5) + "<|4.00|><|endoftext|>"
        let preview = String(repeating: segment, count: 18)
        let decoded = String(repeating: "word ", count: 92)
        #expect(Double(decoded.count) < Double(preview.count) * Qwen3OutputGuard.minRatio)
        #expect(Qwen3OutputGuard.problem(text: decoded, terms: [], previewText: preview, audioSeconds: 111.5) == nil)
        // A decode that really was cut short is still caught.
        #expect(Qwen3OutputGuard.problem(text: "Also, I don", terms: [], previewText: preview, audioSeconds: 111.5) == .shortOutput)
    }

    @Test("A log line that can't be written is dropped, not fatal (12-23)")
    func logWriteFailure() throws {
        let url = FileManager.default.temporaryDirectory.appendingPathComponent("susurrus-log-\(UUID().uuidString).log")
        defer { try? FileManager.default.removeItem(at: url) }
        DebugLog.append("one\n", toPath: url.path)
        DebugLog.append("two\n", toPath: url.path)
        #expect(try String(contentsOf: url, encoding: .utf8) == "one\ntwo\n")

        // A read-only handle makes the write fail, as a full disk does.
        let readOnly = try FileHandle(forReadingFrom: url)
        #expect(DebugLog.append(Data("three\n".utf8), to: readOnly) == false)
        #expect(try String(contentsOf: url, encoding: .utf8) == "one\ntwo\n")
    }
}
