import Foundation

/// Only accounting metadata leaves the reader. Cache hits are excluded from input.
public struct AIUsageEvent: Codable, Sendable {
    public let id: String
    public let tool: String
    public let model: String
    public let date: Date
    public let input: Int64
    public let output: Int64
    public let cached: Int64

    public init(id: String, tool: String, model: String, date: Date,
                input: Int64, output: Int64, cached: Int64) {
        self.id = id
        self.tool = tool
        self.model = model
        self.date = date
        self.input = input
        self.output = output
        self.cached = cached
    }
}
