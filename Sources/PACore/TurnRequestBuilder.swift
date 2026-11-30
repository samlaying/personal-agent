import Foundation

/// 使用同一份裁剪后的历史构建模型请求和轨迹快照。
struct TurnRequestBuilder {
    let profile: AgentProfile
    let model: String
    let context: PromptContext
    let tools: ToolRegistry
    let temperature: Double?
    let transcriptBudgetChars: Int
    let summaryThrough: Int

    func make(transcript: [ChatMessage], trace: TraceRecorder?) -> ChatRequest {
        let sections = SystemPrompt.sections(
            profile: profile,
            context: context,
            toolNames: tools.names,
            now: Date()
        )
        let system = sections.map(\.text).joined(separator: "\n\n")
        let trimmed = TranscriptBuilder.trim(transcript, budgetChars: transcriptBudgetChars)
        if let trace {
            let snapshotID = trace.appendPromptSnapshot(
                sections: sections.map {
                    TraceSection(
                        id: $0.id, title: $0.title, source: $0.source,
                        origin: $0.origin, rule: $0.rule, text: $0.text
                    )
                },
                messages: trimmed.enumerated().map { index, message in
                    TraceMessage(
                        id: "M\(index + 1)",
                        role: message.role.rawValue,
                        name: message.name,
                        seq: message.seq,
                        text: message.role == .tool ? "[工具结果] " + message.content : message.content,
                        origin: "messages 表 seq=\(message.seq)",
                        rule: "TranscriptBuilder.trim：预算 \(transcriptBudgetChars) 字符，从最新往回累加"
                    )
                },
                budget: [
                    "预算字符": "\(transcriptBudgetChars)",
                    "实际字符": "\(trimmed.reduce(0) { $0 + $1.content.count })",
                    "消息条数": "\(trimmed.count)",
                    "被压缩到": "\(summaryThrough)",
                ],
                toolNames: tools.names
            )
            trace.step(TraceStep(
                name: "组装提示词",
                detail: "system \(sections.count) 段 · 消息 \(trimmed.count) 条",
                meta: [
                    "段": sections.map(\.title).joined(separator: "、"),
                    "快照": snapshotID,
                ]
            ))
        }
        let messages = [RequestMessage(role: .system, content: system)] + trimmed.map(RequestMessage.init)
        return ChatRequest(
            model: model,
            messages: messages,
            tools: tools.definitions,
            temperature: temperature
        )
    }
}
