import Foundation
import os

/// Central loggers. Never log API keys, request headers or transcript text.
enum Log {
    private static let subsystem = "io.github.meetco.Meetco"

    static let app = Logger(subsystem: subsystem, category: "app")
    static let audio = Logger(subsystem: subsystem, category: "audio")
    static let transcription = Logger(subsystem: subsystem, category: "transcription")
    static let assistant = Logger(subsystem: subsystem, category: "assistant")
    static let network = Logger(subsystem: subsystem, category: "network")
    static let storage = Logger(subsystem: subsystem, category: "storage")

    /// Error type, case and status code without any message text, safe to log as public.
    /// (Messages can carry server text, model refusals or transcript fragments: log those `.private`.)
    static func kind(_ error: Error) -> String {
        if case .http(let status, _, let code, _) = error as? OpenAIError {
            return "OpenAIError.http(\(status)\(code.map { ", \($0)" } ?? ""))"
        }
        let mirror = Mirror(reflecting: error)
        if mirror.displayStyle == .enum {
            // A case with associated values reflects as one child labelled with the case name.
            let name = mirror.children.first?.label ?? String(describing: error)
            return "\(type(of: error)).\(name)"
        }
        let nsError = error as NSError
        return "\(nsError.domain) \(nsError.code)"
    }
}
