import Foundation

/// 每次运行单独创建，依次处理本轮工具调用及其审批。
struct TurnToolExecutor {
    let tools: ToolRegistry
    let agentID: String
    let sessionID: String
    let trustedDirectory: String?
    let destination: String
    var approvals: Set<String>
    let trace: TraceRecorder?
    let out: AsyncStream<AgentEvent>.Continuation

    private struct ToolResult {
        var text: String
        var outcome: ToolOutcome
    }

    mutating func perform(_ call: ToolCall) async throws -> String {
        guard let tool = tools[call.name] else {
            trace?.step(TraceStep(name: "工具 · \(call.name)", detail: "未注册", status: "失败", meta: ["调用ID": call.id]))
            let text = "没有名为 \(call.name) 的工具。可用工具：\(tools.names.joined(separator: ", "))"
            out.yield(.toolFinished(callID: call.id, result: text, outcome: .error))
            return text
        }

        var access: FileReadAccess?
        if let reader = tool as? any FileReadingTool {
            do {
                access = try FileReadAccess(path: reader.readPath(arguments: call.arguments), trustedDirectory: trustedDirectory)
            } catch {
                let text = error.localizedDescription
                trace?.step(TraceStep(name: "工具 · \(tool.name)", status: "失败", meta: ["调用ID": call.id]))
                out.yield(.toolFinished(callID: call.id, result: text, outcome: .error))
                return text
            }
        }
        let risk = access?.risk ?? tool.risk
        // 用户选择始终允许后，本轮后续的同名调用可复用该授权。
        var decision = Decision.allowOnce
        if risk.needsApproval, !(risk.allowsSessionGrant && approvals.contains(tool.name)) {
            let ticket = ApprovalTicket()
            out.yield(
                .approvalRequired(
                    ApprovalRequest(
                        call: call,
                        risk: risk,
                        summary: (access?.path ?? tool.approvalSummary(for: call.arguments))
                            + (risk == .sensitiveRead ? "\n结果将发送至：\(destination)" : ""),
                        ticket: ticket
                    )
                )
            )
            decision = await ticket.wait()
            if decision == .allowAlways, risk.allowsSessionGrant {
                approvals.insert(tool.name)
            }
        }

        if decision == .deny {
            trace?.step(TraceStep(name: "工具 · \(call.name)", detail: String(call.arguments.prefix(200)), status: "已拒绝", meta: ["调用ID": call.id]))
            out.yield(.toolFinished(callID: call.id, result: "已拒绝", outcome: .denied))
            return "用户拒绝了这个操作。不要换一种方式重试，直接向用户说明情况。"
        }

        try Task.checkCancellation()
        out.yield(.toolStarted(callID: call.id, name: call.name, arguments: call.arguments))
        var context = ToolContext(sessionID: sessionID, agentID: agentID) { [out] note in
            out.yield(.note(note))
        }

        context.fileAccess = access
        var result = ToolResult(text: "", outcome: .ok)
        let clock = ContinuousClock()
        let runStart = clock.now
        do {
            result.text = try await tool.run(arguments: call.arguments, context: context)
        } catch is CancellationError {
            throw CancellationError()
        } catch {
            result.text = "工具执行出错：\(error.localizedDescription)"
            result.outcome = .error
        }
        if let trace {
            let elapsed = clock.now - runStart
            let ms = Double(elapsed.components.seconds) * 1000
                + Double(elapsed.components.attoseconds) / 1e15
            trace.step(TraceStep(
                name: "工具 · \(call.name)",
                detail: String(call.arguments.prefix(200)),
                durationMs: (ms * 10).rounded() / 10,
                status: result.outcome == .ok ? "成功" : "出错",
                meta: ["调用ID": call.id]
            ))
            trace.appendToolCall(TraceToolCall(
                id: call.id,
                name: call.name,
                arguments: String(call.arguments.prefix(2000)),
                durationMs: (ms * 10).rounded() / 10,
                outcome: result.outcome == .ok ? "成功" : (result.outcome == .denied ? "已拒绝" : "出错"),
                resultPreview: String(result.text.prefix(400))
            ))
        }
        out.yield(.toolFinished(callID: call.id, result: result.text, outcome: result.outcome))
        return result.text
    }
}
