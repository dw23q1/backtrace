import Foundation

/// The window speaks Chinese when the Mac does, and English otherwise. The command line and handoff briefs are read by agents, so they stay in English.
enum Lang {
    static let choices = [("", "System"), ("en", "English"), ("zh", "中文")]
    nonisolated(unsafe) static var chosen = Prefs.text("language")
    nonisolated(unsafe) static var now = pick(chosen)
    /// "en", "zh" or "hant". The first language on the Mac that Backtrace knows wins.
    static func pick(_ chosen: String, _ system: [String] = ProcessInfo.processInfo.environment["BACKTRACE_LANG"].map { [$0] } ?? Locale.preferredLanguages) -> String {
        let all = system.map { $0.lowercased() }, zh = all.first { $0.hasPrefix("zh") }
        let hant = zh.map { z in ["hant", "-tw", "-hk", "-mo"].contains { z.contains($0) } } ?? false
        let first = chosen.isEmpty ? all.first { $0.hasPrefix("en") || $0.hasPrefix("zh") } ?? "en" : chosen
        return first.hasPrefix("zh") ? hant ? "hant" : "zh" : "en"
    }
    static func choose(_ c: String) { Prefs.write(c.isEmpty ? nil : Data(c.utf8), "language"); chosen = c; now = pick(c) }
}
func L(_ en: String, _ zh: String) -> String {
    switch Lang.now { case "zh": zh; case "hant": zh.applyingTransform(StringTransform("Hans-Hant"), reverse: false) ?? zh; default: en }
}
