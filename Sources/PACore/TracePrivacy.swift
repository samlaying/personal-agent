import Foundation

extension TracePayload {
    /// 持久化边界集中处理所有快照，包括兼容旧查看器的顶层副本。
    func forStorage(includeContent: Bool, secrets: [String]) throws -> TracePayload {
        var result = self
        if !includeContent {
            result.input = ""
            result.answer = ""
            result.systemSections = []
            result.messages = []
            result.promptSnapshots = []
            let counts = ["字数", "已压缩到", "丢弃", "回答字符", "工具调用"]
            result.steps = steps.map { step in
                var item = step
                item.detail = ""
                // 调用 ID 不是用户内容，保留它，元数据轨迹里步骤仍能精确配对到自己的调用。
                item.meta = item.meta.filter { $0.key == "调用ID" || (counts.contains($0.key) && Int($0.value) != nil) }
                if item.name.hasPrefix("工具 · "), !toolNames.contains(String(item.name.dropFirst(5))) {
                    item.name = "工具 · 未注册"
                }
                return item
            }
            result.toolCalls = toolCalls.map { call in
                var item = call
                item.arguments = ""
                item.resultPreview = ""
                return item
            }
        }
        let keys = secrets.filter { !$0.isEmpty }.sorted { $0.count > $1.count }
        func scrub(_ value: JSONValue) -> JSONValue {
            switch value {
            case .string(var text):
                for key in keys {
                    text = text.replacingOccurrences(of: key, with: "〔已隐藏〕", options: .literal)
                }
                for pattern in Self.credentialPatterns {
                    text = pattern.stringByReplacingMatches(in: text, range: NSRange(text.startIndex..., in: text),
                                                            withTemplate: "〔已隐藏〕")
                }
                return .string(text)
            case .object(let fields): return .object(fields.mapValues(scrub))
            case .array(let items): return .array(items.map(scrub))
            default: return value
            }
        }
        let tree = try JSONValue.parse(JSONEncoder().encode(result))
        return try JSONDecoder().decode(TracePayload.self, from: scrub(tree).encoded())
    }

    private static let credentialPatterns = [
        #"(?i)\b(?:tvly-|sk-)[a-z0-9_-]{6,}"#,
        #"(?i)\bBearer\s+[a-z0-9._~+/=-]+"#,
        #"(?i)["']?(?:api[_-]?key|access[_-]?token|password|secret)["']?\s*[:=]\s*(?:"[^"]*"|'[^']*'|[^\s,}]+)"#
    ].map { try! NSRegularExpression(pattern: $0) }
}
