import Testing
import Foundation
@testable import PACore

/// A scriptable ModelClient for runner tests that must not depend on the mock server.
/// The step for each API round is picked by counting assistant turns already in the
/// transcript: round 0 (system+user only) takes steps[0], the round after one tool
/// exchange takes steps[1], and so on. The last step repeats from there.
struct ScriptedClient: ModelClient {
    enum Step: Sendable {
        case text(String)
        case tool(name: String, arguments: String)
        /// 指定调用 id 的版本：同名工具多次调用时，验证步骤与调用按 id 精确配对。
        case toolCall(id: String, name: String, arguments: String)
        case nothing
    }

    var steps: [Step]

    func stream(_ request: ChatRequest) -> AsyncThrowingStream<StreamEvent, Error> {
        let assistantTurns = request.messages.filter { $0.role == .assistant }.count
        let step = steps[min(assistantTurns, steps.count - 1)]
        return AsyncThrowingStream { continuation in
            Task {
                switch step {
                case .text(let text):
                    continuation.yield(.textDelta(text))
                    continuation.yield(.finish(reason: "stop"))
                case .tool(let name, let arguments):
                    continuation.yield(.toolCallDelta(index: 0, id: "call_\(name)", name: name, argumentsFragment: arguments))
                    continuation.yield(.finish(reason: "tool_calls"))
                case .toolCall(let id, let name, let arguments):
                    continuation.yield(.toolCallDelta(index: 0, id: id, name: name, argumentsFragment: arguments))
                    continuation.yield(.finish(reason: "tool_calls"))
                case .nothing:
                    continuation.yield(.finish(reason: "stop"))
                }
                continuation.finish()
            }
        }
    }
}

struct AgentRunnerTests {
    private func runner(
        _ client: any ModelClient,
        tools: [any AgentTool],
        maxSteps: Int = 12
    ) -> AgentRunner {
        AgentRunner(
            client: client,
            tools: ToolRegistry(tools),
            prompt: PromptContext(userProfile: "", memoryNotes: "", environmentSummary: "macOS 测试机"),
            defaultModel: "mock-model",
            maxSteps: maxSteps
        )
    }

    private func run(_ agent: AgentRunner, input: String, autoApprove: Bool = true) async -> RunOutcome {
        var outcome = RunOutcome()
        for await event in agent.events(for: RunRequest(
            profile: .makeDefault(), history: [], input: input, sessionID: "s1"
        )) {
            switch event {
            case .textDelta(let fragment):
                outcome.text += fragment
            case .assistantMessage(let message):
                outcome.messages.append(message)
            case .toolMessage(let message):
                outcome.toolResults.append(message.content)
            case .approvalRequired(let request):
                outcome.approvals.append(request.call.name)
                request.ticket.resolve(autoApprove ? .allowOnce : .deny)
            case .toolFinished(_, _, let status):
                outcome.toolOutcomes.append(status)
            case .toolStarted, .reasoningDelta, .note, .summaryUpdated:
                break
            case .finished(let reason):
                outcome.finish = reason
            }
        }
        return outcome
    }

    struct RunOutcome {
        var text = ""
        var messages: [ChatMessage] = []
        var toolResults: [String] = []
        var toolOutcomes: [ToolOutcome] = []
        var approvals: [String] = []
        var finish: FinishReason?
    }

    @Test func plainTextRun() async {
        let agent = runner(ScriptedClient(steps: [.text("你好，我是助手")]), tools: [])
        let outcome = await run(agent, input: "打个招呼")
        #expect(outcome.text == "你好，我是助手")
        #expect(outcome.messages.count == 1)
        #expect(outcome.finish == .completed)
    }

    @Test func toolLoopReachesFinalAnswer() async {
        let agent = runner(
            ScriptedClient(steps: [.tool(name: "get_current_time", arguments: "{}"), .text("时间已经查好了")]),
            tools: [CurrentTimeTool()]
        )
        let outcome = await run(agent, input: "现在几点")
        #expect(outcome.approvals.isEmpty, "只读工具不应请求批准")
        #expect(outcome.toolOutcomes == [.ok])
        #expect(outcome.toolResults.count == 1)
        #expect(!outcome.toolResults[0].isEmpty)
        #expect(outcome.text == "时间已经查好了")
        #expect(outcome.finish == .completed)
    }

    @Test func writeToolRequiresApproval() async throws {
        let directory = FileManager.default.temporaryDirectory
            .appendingPathComponent("pa-runner-\(UUID().uuidString)", isDirectory: true)
        defer { try? FileManager.default.removeItem(at: directory) }

        let target = directory.appendingPathComponent("out.txt").path
        let agent = runner(
            ScriptedClient(steps: [
                .tool(name: "write_file", arguments: #"{"path":"\#(target)","content":"写点东西"}"#),
                .text("写完了"),
            ]),
            tools: [WriteFileTool()]
        )
        let outcome = await run(agent, input: "帮我写文件")
        #expect(outcome.approvals == ["write_file"])
        #expect(outcome.toolOutcomes == [.ok])
        let written = try String(contentsOf: URL(fileURLWithPath: target), encoding: .utf8)
        #expect(written == "写点东西")
        #expect(outcome.finish == .completed)
    }

    @Test func alwaysAllowIsScopedToTheRunAndHonorsSessionGrants() async {
        struct Probe: AgentTool {
            let name = "probe"
            let summary = "测试审批"
            let risk = RiskLevel.write
            let parameters = JSONSchema.object([:], required: [])

            func run(arguments: String, context: ToolContext) async throws -> String { "完成" }
        }

        let call = ScriptedClient.Step.tool(name: "probe", arguments: "{}")
        let agent = runner(ScriptedClient(steps: [call, call, .text("结束")]), tools: [Probe()])
        for (session, grants, expected) in [("a", Set<String>(), 1), ("b", [], 1), ("a", ["probe"], 0)] {
            let request = RunRequest(
                profile: .makeDefault(), history: [], input: "执行两次", sessionID: session,
                preApprovedTools: grants
            )
            var prompts = 0
            var results: [ToolOutcome] = []
            for await event in agent.events(for: request) {
                switch event {
                case .approvalRequired(let approval):
                    prompts += 1
                    approval.ticket.resolve(.allowAlways)
                case .toolFinished(_, _, let outcome):
                    results.append(outcome)
                default:
                    break
                }
            }
            #expect(prompts == expected)
            #expect(results == [.ok, .ok])
        }
    }

    @Test func dangerousCallsAlwaysPrompt() async {
        let call = ScriptedClient.Step.tool(name: "run_shell_command", arguments: #"{"command":"pwd","cwd":"/tmp"}"#)
        let agent = runner(ScriptedClient(steps: [call, call, .text("结束")]), tools: [ShellTool()])
        var prompts = 0
        for await event in agent.events(for: RunRequest(
            profile: .makeDefault(), history: [], input: "测试", sessionID: "s",
            preApprovedTools: ["run_shell_command"]
        )) {
            if case .approvalRequired(let approval) = event {
                #expect(approval.summary.contains("/tmp"))
                #expect(approval.summary.contains("命令：\npwd"))
                prompts += 1
                approval.ticket.resolve(.allowAlways)
            }
        }
        #expect(prompts == 2)
    }

    @Test func fileScopeIsEnforcedAtRunnerEntryPoint() async throws {
        let file = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try Data("读取成功".utf8).write(to: file)
        defer { try? FileManager.default.removeItem(at: file) }
        let arguments = JSONValue.object(["path": .string(file.path)]).prettyPrinted()
        var agent = runner(ScriptedClient(steps: [.tool(name: "read_file", arguments: arguments), .text("结束")]),
                           tools: [ReadFileTool()])
        agent.modelDestination = "model.example"
        let request = RunRequest(profile: .makeDefault(), history: [], input: "读取", sessionID: "s",
                                 preApprovedTools: ["read_file"])
        var prompted = false
        var outcomes: [ToolOutcome] = []
        for await event in agent.events(for: request) {
            switch event {
            case .approvalRequired(let approval):
                prompted = true
                #expect(approval.summary.contains(file.lastPathComponent))
                #expect(approval.summary.contains("model.example"))
                approval.ticket.resolve(.deny)
            case .toolFinished(_, _, let outcome):
                outcomes.append(outcome)
            default: break
            }
        }
        #expect(prompted && outcomes == [.denied])
        agent.trustedReadDirectory = try FileReadAccess(path: file.deletingLastPathComponent().path,
                                                       trustedDirectory: nil).path
        let result = await run(agent, input: "读取")
        #expect(result.approvals.isEmpty)
        #expect(result.toolResults == ["读取成功"])
    }

    @Test func denialFeedsBackToModel() async {
        let agent = runner(
            ScriptedClient(steps: [
                .tool(name: "run_shell_command", arguments: #"{"command":"echo hi"}"#),
                .text("好的，不执行了"),
            ]),
            tools: [ShellTool()]
        )
        let outcome = await run(agent, input: "执行命令", autoApprove: false)
        #expect(outcome.approvals == ["run_shell_command"])
        #expect(outcome.toolOutcomes == [.denied])
        #expect(outcome.toolResults.count == 1)
        #expect(outcome.toolResults[0].contains("拒绝"))
        #expect(outcome.text == "好的，不执行了")
        #expect(outcome.finish == .completed)
    }

    @Test func unknownToolReportsInsteadOfCrashing() async {
        let agent = runner(
            ScriptedClient(steps: [.tool(name: "no_such_tool", arguments: "{}"), .text("抱歉没有这个工具")]),
            tools: []
        )
        let outcome = await run(agent, input: "试试")
        #expect(outcome.toolOutcomes == [.error])
        #expect(outcome.toolResults.count == 1)
        #expect(outcome.toolResults[0].contains("没有名为"))
        #expect(outcome.finish == .completed)
    }

    @Test func maxStepsStopsTheLoop() async {
        let agent = runner(
            ScriptedClient(steps: [
                .tool(name: "get_current_time", arguments: "{}"),
                .tool(name: "get_current_time", arguments: "{}"),
                .tool(name: "get_current_time", arguments: "{}"),
            ]),
            tools: [CurrentTimeTool()],
            maxSteps: 3
        )
        let outcome = await run(agent, input: "一直查时间")
        #expect(outcome.finish == .maxSteps)
    }

    @Test func emptyStreamFails() async {
        let agent = runner(ScriptedClient(steps: [.nothing]), tools: [])
        let outcome = await run(agent, input: "空回复")
        #expect(outcome.finish?.errorMessage?.contains("空回复") == true)
    }

    @Test func systemPromptCarriesContextAndRules() {
        let profile = AgentProfile(id: "x", name: "小助手", instructions: "保持简短")
        let prompt = SystemPrompt.make(
            profile: profile,
            context: PromptContext(userProfile: "用户喜欢喝拿铁", memoryNotes: "上次聊过 Swift", environmentSummary: "macOS 26"),
            toolNames: ["read_file", "write_file"],
            now: Date(timeIntervalSince1970: 0)
        )
        #expect(prompt.contains("小助手"))
        #expect(prompt.contains("保持简短"))
        #expect(prompt.contains("用户喜欢喝拿铁"))
        #expect(prompt.contains("上次聊过 Swift"))
        #expect(prompt.contains("read_file"))
        #expect(prompt.contains("不要换一种方式重试"))
        #expect(prompt.contains("当前时间"))
    }
}


struct AgentTraceTests {
    private struct Echo: AgentTool {
        let name = "echo"
        let summary = "回显输入"
        let risk = RiskLevel.readOnly
        let parameters = JSONSchema.object(["text": "要回显的内容"], required: ["text"])

        func run(arguments: String, context: ToolContext) async throws -> String { "已回显" }
    }

    private func runner(_ client: any ModelClient) -> AgentRunner {
        AgentRunner(
            client: client,
            tools: ToolRegistry([Echo()]),
            prompt: PromptContext(userProfile: "喜欢简洁", memoryNotes: "", environmentSummary: "macOS 测试机"),
            defaultModel: "mock-model"
        )
    }

    @Test func traceRecordsChainAndPromptComposition() async throws {
        let recorder = TraceRecorder(route: "agent", model: "mock-model")
        let agent = runner(ScriptedClient(steps: [
            .tool(name: "echo", arguments: "{\"text\":\"你好\"}"),
            .text("回答完成"),
        ]))

        for await _ in agent.events(for: RunRequest(
            profile: .makeDefault(), history: [], input: "打个招呼", sessionID: "s1", trace: recorder
        )) {}

        let payload = recorder.finish()
        let names = payload.steps.map(\.name)
        #expect(names.first == "用户输入")
        #expect(names.last == "最终回答")
        #expect(payload.answer == "回答完成")
        #expect(payload.input == "打个招呼")
        #expect(names.contains("载入历史"))
        #expect(names.contains("组装提示词"))
        #expect(names.contains("模型请求 #1"))
        #expect(names.contains("模型请求 #2"))
        #expect(names.contains("工具 · echo"))

        // Prompt composition: identity first, sources attached, provenance filled in.
        #expect(payload.systemSections.first?.title == "身份")
        #expect(payload.systemSections.first?.id == "S1")
        #expect(payload.systemSections.contains { $0.source == "USER.md" && $0.text.contains("喜欢简洁") })
        #expect(payload.systemSections.allSatisfy { !$0.origin.isEmpty && !$0.rule.isEmpty })
        #expect(payload.systemSections.contains { $0.source == "ToolRegistry" })
        // The transcript never contains system (it is separate) and the final assembly
        // happens after the tool exchange, so it ends with the tool result.
        #expect(payload.messages.first?.role == "user")
        #expect(payload.messages.first?.id == "M1")
        #expect(payload.messages.last?.role == "tool")
        #expect(payload.messages.allSatisfy { $0.origin.contains("seq=") })

        // Tool call card got its result preview.
        #expect(payload.toolCalls.count == 1)
        #expect(payload.toolCalls[0].name == "echo")

        // Budget block is filled in.
        #expect(payload.budget["预算字符"] != nil)

        // 每次组装各有一份快照：首轮 1 条消息，工具回合后 3 条，互不覆盖。
        let snapshots = payload.promptSnapshots ?? []
        #expect(snapshots.count == 2)
        #expect(snapshots[0].id == "P1")
        #expect(snapshots[0].messages.count == 1)
        #expect(snapshots[1].id == "P2")
        #expect(snapshots[1].messages.count == 3)
        #expect(payload.steps
            .filter { $0.name == "组装提示词" }
            .compactMap { $0.meta["快照"] } == ["P1", "P2"])
    }

    @Test func traceWithoutRecorderRunsNormally() async throws {
        let agent = runner(ScriptedClient(steps: [.text("ok")]))
        var answer = ""
        for await event in agent.events(for: RunRequest(
            profile: .makeDefault(), history: [], input: "hi", sessionID: "s1"
        )) {
            if case .textDelta(let fragment) = event { answer += fragment }
        }
        #expect(answer == "ok")
    }

    /// 同名工具一轮里调用多次时，每个「工具 · X」步骤都要对准自己的那次调用，而不是最后一条。
    @Test func repeatedToolCallsPairStepsById() async throws {
        let recorder = TraceRecorder(route: "agent", model: "mock-model")
        let agent = runner(ScriptedClient(steps: [
            .toolCall(id: "call_a", name: "echo", arguments: "{\"text\":\"第一次\"}"),
            .toolCall(id: "call_b", name: "echo", arguments: "{\"text\":\"第二次\"}"),
            .text("回答完成"),
        ]))

        for await _ in agent.events(for: RunRequest(
            profile: .makeDefault(), history: [], input: "连读两次", sessionID: "s1", trace: recorder
        )) {}

        let payload = recorder.finish()
        let toolSteps = payload.steps.enumerated().filter { $0.element.name == "工具 · echo" }
        #expect(toolSteps.count == 2)
        #expect(payload.toolCalls.map(\.id) == ["call_a", "call_b"])
        #expect(payload.toolCalls.map(\.arguments) == ["{\"text\":\"第一次\"}", "{\"text\":\"第二次\"}"])

        // 每个步骤按 meta 里的调用 ID 找回自己的参数与结果。
        #expect(toolSteps.map { $0.element.meta["调用ID"] } == ["call_a", "call_b"])
        let paired = toolSteps.compactMap { payload.toolCall(forStepAt: $0.offset) }
        #expect(paired.map(\.arguments) == ["{\"text\":\"第一次\"}", "{\"text\":\"第二次\"}"])
    }

    /// 旧轨迹没有调用 ID：按同名第 n 个真正执行的步骤对位；被拒绝的步骤没有调用记录。
    @Test func legacyTracePairsStepsByPosition() {
        let payload = TracePayload(
            route: "agent", model: "mock-model",
            steps: [
                TraceStep(name: "工具 · echo", detail: "a1", status: "成功"),
                TraceStep(name: "工具 · read", detail: "r1", status: "成功"),
                TraceStep(name: "工具 · echo", detail: "a2", status: "成功"),
                TraceStep(name: "工具 · echo", detail: "a3", status: "已拒绝"),
            ],
            toolCalls: [
                TraceToolCall(name: "echo", arguments: "a1", durationMs: 1, outcome: "成功", resultPreview: ""),
                TraceToolCall(name: "read", arguments: "r1", durationMs: 1, outcome: "成功", resultPreview: ""),
                TraceToolCall(name: "echo", arguments: "a2", durationMs: 1, outcome: "成功", resultPreview: ""),
            ]
        )
        #expect(payload.toolCall(forStepAt: 0)?.arguments == "a1")
        #expect(payload.toolCall(forStepAt: 1)?.arguments == "r1")
        #expect(payload.toolCall(forStepAt: 2)?.arguments == "a2")
        #expect(payload.toolCall(forStepAt: 3) == nil)
        // 下标越界、非工具步骤都返回 nil。
        #expect(payload.toolCall(forStepAt: 99) == nil)
        #expect(payload.toolCall(forStepAt: 0 - 1) == nil)
    }

    /// 新轨迹的调用 id 落库要能原样读回；旧轨迹 JSON 没有 id 字段也要能解码。
    @Test func toolCallIDRoundTripsAndOldJSONStillDecodes() throws {
        var payload = TracePayload(route: "agent", model: "mock-model")
        payload.steps = [TraceStep(name: "工具 · echo", detail: "a", meta: ["调用ID": "call_a"])]
        payload.toolCalls = [TraceToolCall(id: "call_a", name: "echo", arguments: "a",
                                           durationMs: 1, outcome: "成功", resultPreview: "r")]
        let restored = try #require(TracePayload.decode(try payload.encoded()))
        #expect(restored.toolCalls[0].id == "call_a")
        #expect(restored.toolCall(forStepAt: 0)?.arguments == "a")

        let legacy = """
        {"route":"agent","model":"mock-model","durationMs":1,"steps":[],"systemSections":[],
         "messages":[],"toolNames":[],"budget":{},
         "toolCalls":[{"name":"echo","arguments":"a","durationMs":1,"outcome":"成功","resultPreview":"r"}],
         "input":"","answer":""}
        """
        let old = try #require(TracePayload.decode(legacy))
        #expect(old.toolCalls[0].id == nil)
        #expect(old.toolCalls[0].name == "echo")
    }
}
