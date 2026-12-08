import Foundation

/// One node in the call chain shown in the trace viewer.
public struct TraceStep: Codable, Hashable, Sendable {
    public var name: String
    public var detail: String
    public var durationMs: Double
    public var status: String
    public var meta: [String: String]

    public init(name: String, detail: String = "", durationMs: Double = 0, status: String = "成功", meta: [String: String] = [:]) {
        self.name = name
        self.detail = detail
        self.durationMs = durationMs
        self.status = status
        self.meta = meta
    }
}

/// A piece of the system prompt, with where it came from.
public struct TraceSection: Codable, Hashable, Sendable {
    public var id: String
    public var title: String
    public var source: String
    public var origin: String
    public var rule: String
    public var text: String

    public init(
        id: String = "",
        title: String,
        source: String,
        origin: String = "",
        rule: String = "",
        text: String
    ) {
        self.id = id
        self.title = title
        self.source = source
        self.origin = origin
        self.rule = rule
        self.text = text
    }
}

public struct TraceMessage: Codable, Hashable, Sendable {
    public var id: String
    public var role: String
    public var name: String?
    public var seq: Int?
    public var chars: Int
    public var text: String
    public var truncated: Bool
    /// Where this message came from (table + seq, this turn's input, tool result…).
    public var origin: String
    /// Which windowing rule kept it in the request.
    public var rule: String

    public init(
        id: String = "",
        role: String,
        name: String? = nil,
        seq: Int? = nil,
        text: String,
        cap: Int = 4000,
        origin: String = "",
        rule: String = ""
    ) {
        self.id = id
        self.role = role
        self.name = name
        self.seq = seq
        self.chars = text.count
        let cut = text.count > cap
        self.text = cut ? String(text.suffix(cap)) : text
        self.truncated = cut
        self.origin = origin
        self.rule = rule
    }
}

public struct TraceToolCall: Codable, Hashable, Sendable {
    /// 模型侧的调用 id，用于和「工具 · X」步骤精确配对。旧轨迹没有这个字段，解码成 nil。
    public var id: String?
    public var name: String
    public var arguments: String
    public var durationMs: Double
    public var outcome: String
    public var resultPreview: String

    public init(id: String? = nil, name: String, arguments: String, durationMs: Double, outcome: String, resultPreview: String) {
        self.id = id
        self.name = name
        self.arguments = arguments
        self.durationMs = durationMs
        self.outcome = outcome
        self.resultPreview = resultPreview
    }
}

/// One assembly state: what the prompt looked like at that moment. A tool loop assembles
/// the prompt once per round, and every round keeps its own snapshot instead of the last
/// one overwriting the rest.
public struct TracePromptSnapshot: Codable, Hashable, Sendable {
    public var id: String
    public var sections: [TraceSection]
    public var messages: [TraceMessage]
    public var budget: [String: String]

    public init(id: String, sections: [TraceSection], messages: [TraceMessage], budget: [String: String]) {
        self.id = id
        self.sections = sections
        self.messages = messages
        self.budget = budget
    }
}

/// Everything one turn did, serialized into `turn_traces.payload`.
public struct TracePayload: Codable, Hashable, Sendable {
    public var route: String
    public var model: String
    public var temperature: Double?
    public var durationMs: Double
    public var steps: [TraceStep]
    public var systemSections: [TraceSection]
    public var messages: [TraceMessage]
    public var toolNames: [String]
    public var budget: [String: String]
    public var toolCalls: [TraceToolCall]
    /// One per 组装提示词 step; the last entry mirrors `systemSections`/`messages`.
    public var promptSnapshots: [TracePromptSnapshot]?
    /// 本轮用户输入的原文。
    public var input: String
    /// 最后一次模型请求产出的最终回答。
    public var answer: String

    public init(
        route: String, model: String, temperature: Double? = nil, durationMs: Double = 0,
        steps: [TraceStep] = [], systemSections: [TraceSection] = [], messages: [TraceMessage] = [],
        toolNames: [String] = [], budget: [String: String] = [:], toolCalls: [TraceToolCall] = [],
        promptSnapshots: [TracePromptSnapshot]? = [], input: String = "", answer: String = ""
    ) {
        self.route = route
        self.model = model
        self.temperature = temperature
        self.durationMs = durationMs
        self.steps = steps
        self.systemSections = systemSections
        self.messages = messages
        self.toolNames = toolNames
        self.budget = budget
        self.toolCalls = toolCalls
        self.promptSnapshots = promptSnapshots
        self.input = input
        self.answer = answer
    }

    public func encoded() throws -> String {
        let data = try JSONEncoder().encode(self)
        return String(decoding: data, as: UTF8.self)
    }

    public static func decode(_ text: String) -> TracePayload? {
        guard let data = text.data(using: .utf8) else { return nil }
        return try? JSONDecoder().decode(TracePayload.self, from: data)
    }
}

public extension TracePayload {
    /// 工具步骤 → 调用记录。同一轮里同名工具可能调用多次，不能按名字取 last。
    /// 新轨迹步骤的 meta 里带调用 ID，直接精确配对；旧轨迹没有 ID，退回按「同名第 n 个真正
    /// 执行的步骤 ↔ 同名第 n 条调用」对位——被拒绝 / 未注册的步骤不产生调用记录，不参与计数。
    func toolCall(forStepAt index: Int) -> TraceToolCall? {
        guard steps.indices.contains(index) else { return nil }
        let step = steps[index]
        guard step.name.hasPrefix("工具 · ") else { return nil }
        if let id = step.meta["调用ID"] {
            return toolCalls.first { $0.id == id }
        }
        guard step.status == "成功" || step.status == "出错" else { return nil }
        let executed = steps[..<index].filter {
            $0.name == step.name && ($0.status == "成功" || $0.status == "出错")
        }.count
        let same = toolCalls.filter { $0.name == String(step.name.dropFirst("工具 · ".count)) }
        return executed < same.count ? same[executed] : nil
    }
}

/// Row summary for the trace list (all sessions, newest first).
public struct TraceSummary: Codable, Hashable, Sendable {
    public var id: String
    public var sessionID: String
    public var sessionTitle: String
    public var createdAt: Date
    public var model: String
    public var route: String
    public var durationMs: Double
    public var promptChars: Int
}

/// Collects what one run did. Held by `RunRequest`; the runner fills it in as it goes.
/// Thread-safe because tool runs and the stream loop may interleave on different executors.
public final class TraceRecorder: @unchecked Sendable {
    private let lock = NSLock()
    private var payload: TracePayload
    private let startedAt = Date()

    public init(route: String, model: String, temperature: Double? = nil, input: String = "") {
        payload = TracePayload(route: route, model: model, temperature: temperature, input: input)
    }

    /// 记录最终回答全文，供轨迹侧栏展示。
    public func setAnswer(_ text: String) {
        lock.withLock { payload.answer = text }
    }

    /// 由 runner 从请求回填，调用方不必在构造时传入。
    public func setInput(_ text: String) {
        lock.withLock { payload.input = text }
    }

    public func step(_ step: TraceStep) {
        lock.withLock { payload.steps.append(step) }
    }

    /// Times an async body and records it as a step.
    public func span<T>(
        _ name: String, detail: String = "", meta: [String: String] = [:],
        _ body: () async throws -> T
    ) async rethrows -> T {
        let clock = ContinuousClock()
        let start = clock.now
        let value = try await body()
        let elapsed = clock.now - start
        let ms = Double(elapsed.components.seconds) * 1000
            + Double(elapsed.components.attoseconds) / 1e15
        step(TraceStep(name: name, detail: detail, durationMs: (ms * 100).rounded() / 100, meta: meta))
        return value
    }

    /// Appends one assembly snapshot and returns its id (P1, P2, …). Every round keeps its
    /// own state so the trace viewer can show the prompt as it looked at that moment.
    @discardableResult
    public func appendPromptSnapshot(
        sections: [TraceSection], messages: [TraceMessage], budget: [String: String], toolNames: [String]
    ) -> String {
        lock.withLock {
            if payload.promptSnapshots == nil { payload.promptSnapshots = [] }
            let id = "P\(payload.promptSnapshots!.count + 1)"
            payload.promptSnapshots?.append(
                TracePromptSnapshot(id: id, sections: sections, messages: messages, budget: budget)
            )
            // 顶层字段始终是最后一次组装的状态（兼容旧查看路径）。
            payload.systemSections = sections
            payload.messages = messages
            payload.budget = budget
            payload.toolNames = toolNames
            return id
        }
    }

    public func appendToolCall(_ call: TraceToolCall) {
        lock.withLock { payload.toolCalls.append(call) }
    }

    public func finish() -> TracePayload {
        lock.withLock {
            payload.durationMs = Date().timeIntervalSince(startedAt) * 1000
            return payload
        }
    }
}
