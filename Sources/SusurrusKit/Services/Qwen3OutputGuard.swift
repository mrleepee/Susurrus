import Foundation

/// Checks for a Qwen3-ASR decode that went wrong in a way the text alone
/// shows: the context list echoed back (12-17) or a long clip cut short
/// (12-18, 178 chars for 140 s while the Whisper preview had 882).
enum Qwen3OutputGuard {
    enum Problem: String {
        case contextEcho = "context echo"
        case shortOutput = "qwen short output"
    }

    /// Longer than this, and shorter than `minRatio` of the preview, is cut short.
    static let minSeconds = 30.0
    static let minRatio = 0.4

    static func problem(text: String, terms: [String], previewText: String, audioSeconds: Double) -> Problem? {
        if isContextEcho(text, terms: terms) { return .contextEcho }
        // The preview arrives with Whisper's <|…|> tokens in it. Counting them
        // rejected a full 461-char decode against a 454-char preview (12-22).
        let preview = StreamingTranscriptionService.stripNoiseTokens(from: previewText).count
        if audioSeconds > minSeconds, preview > 200,
           Double(text.trimmingCharacters(in: .whitespacesAndNewlines).count) < Double(preview) * minRatio {
            return .shortOutput
        }
        return nil
    }

    /// Most comma-separated items are context terms, in context order.
    static func isContextEcho(_ text: String, terms: [String]) -> Bool {
        guard terms.count >= 4 else { return false }
        let items = text.split(separator: ",").map {
            $0.trimmingCharacters(in: .whitespacesAndNewlines.union(.punctuationCharacters)).lowercased()
        }.filter { !$0.isEmpty }
        guard items.count >= 4 else { return false }
        let lowered = terms.map { $0.lowercased() }
        var position = 0
        var hits = 0
        for item in items {
            guard let found = lowered[position...].firstIndex(of: item) else { continue }
            hits += 1
            position = found + 1
        }
        return Double(hits) / Double(items.count) > 0.7
    }
}
