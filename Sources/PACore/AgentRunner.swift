import Foundation

public struct RunRequest: Sendable {
    public var profile: AgentProfile
    /// The transcript so far. `input` is sent after it.
    public var history: [ChatMessage]
    public var input: String
    public var sessionID: String
    /// Tools the user has already said "always allow" for in this session.
    public var preApprovedTools: Set<String>
    /// What earlier turns were compressed into, if the session was summarized before.
    public var summary: ConversationSummary?
    /// Optional observer: when present, the runner records what it did and how the prompt
    /// was assembled, so the trace viewer can show exactly where every part came from.
    public var trace: TraceRecorder?

    public init(
        profile: AgentProfile,
        history: [ChatMessage],
        input: String,
        sessionID: String,
        preApprovedTools: Set<String> = [],
        summary: ConversationSummary? = nil,
        trace: TraceRecorder? = nil
    ) {
        self.profile = profile
        self.history = history
        self.input = input
        self.sessionID = sessionID
        self.preApprovedTools = preApprovedTools
        self.summary = summary
        self.trace = trace
    }
}

public enum Decision: String, Sendable, Hashable {
    case allowOnce
    case allowAlways
    case deny
}

/// One pending approval. The runner waits on it; the UI resolves it. Safe to resolve
/// before, during or after the wait, and exactly once no matter how often it is called.
/// The lock makes it safe to share between the two sides.
public final class ApprovalTicket: @unchecked Sendable {
    private let lock = NSLock()
    private var continuation: CheckedContinuation<Decision, Never>?
    private var decision: Decision?

    public init() {}

    public func wait() async -> Decision {
        await withTaskCancellationHandler {
            await withCheckedContinuation { continuation in
                lock.withLock {
                    if let decision {
                        continuation.resume(returning: decision)
                    } else {
                        self.continuation = continuation
                    }
                }
            }
        } onCancel: {
            resolve(.deny)
        }
    }

    public func resolve(_ decision: Decision) {
        let pending = lock.withLock { () -> CheckedContinuation<Decision, Never>? in
            if self.decision == nil {
                self.decision = decision
            }
            let pending = continuation
            continuation = nil
            return pending
        }
        pending?.resume(returning: decision)
    }
}

public struct ApprovalRequest: Sendable, Identifiable {
    public var id: String { call.id }

    public let call: ToolCall
    public let risk: RiskLevel
    public let summary: String
    public let ticket: ApprovalTicket

    public init(call: ToolCall, risk: RiskLevel, summary: String, ticket: ApprovalTicket) {
        self.call = call
        self.risk = risk
        self.summary = summary
        self.ticket = ticket
    }
}

public enum FinishReason: Sendable, Hashable {
    case completed
    case cancelled
    case maxSteps
    case failed(String)

    public var errorMessage: String? {
        if case .failed(let message) = self { message } else { nil }
    }
}

public enum ToolOutcome: Sendable, Hashable {
    case ok
    case error
    case denied
}

/// Progress of one run, in order. Persistable messages arrive whole; deltas are for display only.
public enum AgentEvent: Sendable {
    case reasoningDelta(String)
    case textDelta(String)
    case note(String)
    case assistantMessage(ChatMessage)
    case approvalRequired(ApprovalRequest)
    case toolStarted(callID: String, name: String, arguments: String)
    case toolFinished(callID: String, result: String, outcome: ToolOutcome)
    case toolMessage(ChatMessage)
    /// The dropped part of the conversation has been compressed; the caller should store it.
    case summaryUpdated(ConversationSummary)
    case finished(FinishReason)
}

/// One agent turn: stream a reply, run the tool calls it asks for (asking the user when the
/// tool is risky), feed the results back, repeat until the agent answers or a limit is hit.
///
/// The runner holds no state between runs, so it can be nested: a team member can be run by
/// the same type from inside a `delegate` tool, and its events fold into the parent transcript.
public struct AgentRunner: Sendable {
    public var trustedReadDirectory: String?
    public var modelDestination = "当前模型服务"
    public let client: any ModelClient
    public let tools: ToolRegistry
    public var prompt: PromptContext
    public var defaultModel: String
    public var temperature: Double?
    public var maxSteps: Int
    public var transcriptBudgetChars: Int
    public var summarizer = ContextSummarizer()

    public init(
        client: any ModelClient,
        tools: ToolRegistry,
        prompt: PromptContext,
        defaultModel: String,
        temperature: Double? = nil,
        maxSteps: Int = 12,
        transcriptBudgetChars: Int = 60_000
    ) {
        self.client = client
        self.tools = tools
        self.prompt = prompt
        self.defaultModel = defaultModel
        self.temperature = temperature
        self.maxSteps = maxSteps
        self.transcriptBudgetChars = transcriptBudgetChars
    }

    public func events(for request: RunRequest) -> AsyncStream<AgentEvent> {
        AsyncStream { continuation in
            let task = Task {
                do {
                    try await execute(request, into: continuation)
                } catch is CancellationError {
                    continuation.yield(.finished(.cancelled))
                } catch {
                    continuation.yield(.finished(.failed(error.localizedDescription)))
                }
                continuation.finish()
            }
            // Cancelling the consuming task ends `for await`, so the stream has to stop its work too.
            continuation.onTermination = { _ in task.cancel() }
        }
    }

    /// Times `body` when a recorder is present, otherwise just runs it.
    private func traced<T>(
        _ trace: TraceRecorder?, _ name: String, detail: String = "",
        meta: [String: String] = [:], _ body: () async throws -> T
    ) async throws -> T {
        guard let trace else { return try await body() }
        return try await trace.span(name, detail: detail, meta: meta, body)
    }

    private func execute(_ request: RunRequest, into out: AsyncStream<AgentEvent>.Continuation) async throws {
        let agentID = request.profile.id
        let model = request.profile.model ?? defaultModel
        let trace = request.trace

        var executor = TurnToolExecutor(
            tools: tools, agentID: agentID, sessionID: request.sessionID,
            trustedDirectory: trustedReadDirectory, destination: modelDestination,
            approvals: request.preApprovedTools, trace: trace, out: out
        )

        if let trace {
            trace.setInput(request.input)
            trace.step(TraceStep(
                name: "用户输入",
                detail: String(request.input.prefix(300)),
                meta: ["字数": "\(request.input.count)"]
            ))
            let seqs = request.history.map(\.seq)
            trace.step(TraceStep(
                name: "载入历史",
                detail: request.history.isEmpty
                    ? "0 条（首轮）"
                    : "\(request.history.count) 条 · seq \(seqs.min() ?? 0)–\(seqs.max() ?? 0)",
                meta: ["模型": model, "已压缩到": "\(request.summary?.throughSeq ?? 0)"]
            ))
        }

        var context = prompt
        var summaryThrough = request.summary?.throughSeq ?? 0
        if let existing = request.summary?.text, !existing.isEmpty {
            context.earlierSummary = existing
        }
        var pending = request.history.filter { $0.seq > summaryThrough }

        // If what is left does not fit the budget, compress the overflow instead of
        // dropping it silently. Runs at most once per turn; the summary is handed to the
        // caller so later turns reuse it instead of paying for it again.
        let initial = TranscriptBuilder.split(pending, budgetChars: transcriptBudgetChars)
        if !initial.dropped.isEmpty {
            do {
                let merged = try await traced(trace, "压缩摘要", detail: "\(initial.dropped.count) 条消息超出预算", meta: ["丢弃": "\(initial.dropped.count)"]) {
                    try await self.summarizer.summarize(
                        existing: context.earlierSummary,
                        dropped: initial.dropped,
                        client: client,
                        model: model
                    )
                }
                context.earlierSummary = merged
                let droppedThrough = initial.dropped.map(\.seq).max() ?? summaryThrough
                summaryThrough = max(summaryThrough, droppedThrough)
                pending = pending.filter { $0.seq > summaryThrough }
                out.yield(.summaryUpdated(ConversationSummary(text: merged, throughSeq: summaryThrough)))
            } catch is CancellationError {
                throw CancellationError()
            } catch {
                out.yield(.note("上下文压缩失败，已直接截断更早的消息"))
            }
        }

        var transcript = pending + [ChatMessage(role: .user, author: .user, content: request.input)]

        let builder = TurnRequestBuilder(
            profile: request.profile, model: model, context: context, tools: tools,
            temperature: temperature, transcriptBudgetChars: transcriptBudgetChars,
            summaryThrough: summaryThrough
        )

        var requestIndex = 0
        for _ in 0..<maxSteps {
            try Task.checkCancellation()
            requestIndex += 1

            let chatRequest = builder.make(transcript: transcript, trace: trace)
            var aggregate = StreamAggregator()
            let clock = ContinuousClock()
            let streamStart = clock.now
            for try await event in client.stream(chatRequest) {
                aggregate.apply(event)
                switch event {
                case .textDelta(let fragment):
                    out.yield(.textDelta(fragment))
                case .reasoningDelta(let fragment):
                    out.yield(.reasoningDelta(fragment))
                case .toolCallDelta, .finish:
                    break
                }
            }
            if let trace {
                let elapsed = clock.now - streamStart
                let ms = Double(elapsed.components.seconds) * 1000
                    + Double(elapsed.components.attoseconds) / 1e15
                trace.step(TraceStep(
                    name: "模型请求 #\(requestIndex)",
                    detail: model,
                    durationMs: (ms * 10).rounded() / 10,
                    meta: [
                        "回答字符": "\(aggregate.text.count)",
                        "工具调用": "\(aggregate.normalizedToolCalls().count)",
                    ]
                ))
            }

            let assistant = ChatMessage(
                role: .assistant,
                author: .agent(agentID),
                content: aggregate.text,
                toolCalls: aggregate.normalizedToolCalls()
            )
            guard !assistant.content.isEmpty || !assistant.toolCalls.isEmpty else {
                throw ProviderError.emptyResponse
            }
            out.yield(.assistantMessage(assistant))
            // The next request needs the assistant turn with its tool_calls before the results.
            transcript.append(assistant)

            if assistant.toolCalls.isEmpty {
                trace?.setAnswer(assistant.content)
                trace?.step(TraceStep(
                    name: "最终回答",
                    detail: String(assistant.content.prefix(300)),
                    meta: ["字数": "\(assistant.content.count)"]
                ))
                out.yield(.finished(.completed))
                return
            }

            for call in assistant.toolCalls {
                try Task.checkCancellation()
                let result = try await executor.perform(call)
                let toolMessage = ChatMessage(
                    role: .tool,
                    author: .agent(agentID),
                    content: result,
                    toolCallID: call.id,
                    name: call.name
                )
                transcript.append(toolMessage)
                out.yield(.toolMessage(toolMessage))
            }
        }

        out.yield(.finished(.maxSteps))
    }
}
