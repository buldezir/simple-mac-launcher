import Foundation

@MainActor
final class AskAIService: ObservableObject {
    @Published private(set) var answer: String = ""
    @Published private(set) var isStreaming = false
    @Published private(set) var errorMessage: String?
    @Published private(set) var isAnswerMode = false
    /// Shown in the answer pane while working (e.g. Thinking… / Searching…).
    @Published private(set) var statusText: String = "Thinking…"

    private var task: Task<Void, Never>?
    private let settings: SettingsStore
    private let history: AIHistoryStore
    private let maxToolRounds = 3
    private var currentPrompt: String = ""

    init(settings: SettingsStore = .shared, history: AIHistoryStore = .shared) {
        self.settings = settings
        self.history = history
    }

    func ask(_ prompt: String) {
        cancel()
        let trimmed = prompt.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return }

        currentPrompt = trimmed
        isAnswerMode = true
        answer = ""
        errorMessage = nil
        let provider = settings.aiProvider
        statusText = provider.usesCLI ? "Asking \(provider.title)…" : "Thinking…"

        switch provider {
        case .api:
            askWithAPI(trimmed)
        case .codex, .claude, .cursor, .opencode:
            askWithCLI(trimmed, provider: provider)
        }
    }

    private func askWithAPI(_ prompt: String) {
        guard settings.isAIConfigured else {
            errorMessage = "Configure endpoint, API key, and model name in Settings."
            return
        }
        guard let url = settings.chatCompletionsURL() else {
            errorMessage = "Invalid endpoint URL."
            return
        }

        isStreaming = true
        let apiKey = settings.apiKey
        let model = settings.modelName
        let tavilyKey = settings.isTavilyConfigured ? settings.tavilyAPIKey : nil
        // Every turn of one question shares a session id so gateways can route it consistently.
        let sessionID = UUID().uuidString

        task = Task { [weak self] in
            do {
                try await self?.runConversation(
                    url: url,
                    apiKey: apiKey,
                    model: model,
                    prompt: prompt,
                    tavilyAPIKey: tavilyKey,
                    sessionID: sessionID
                )
            } catch is CancellationError {
                // ignored
            } catch {
                await MainActor.run {
                    self?.errorMessage = error.localizedDescription
                    self?.isStreaming = false
                }
            }
        }
    }

    private func askWithCLI(_ prompt: String, provider: AIProvider) {
        let model = settings.cliModel(for: provider)
        let customPath = settings.cliExecutableOverride(for: provider)
        let autoMode = settings.cliAutoMode
        isStreaming = true

        task = Task { [weak self] in
            let resolved = await Task.detached(priority: .userInitiated) {
                CLIAgentLocator.resolve(provider: provider, customPath: customPath)
            }.value
            switch resolved {
            case .failure(let error):
                await MainActor.run {
                    self?.errorMessage = error.localizedDescription
                    self?.isStreaming = false
                }
            case .success(let executable):
                do {
                    try await CLIAgentSession.run(
                        provider: provider,
                        executable: executable,
                        model: model,
                        prompt: prompt,
                        autoMode: autoMode
                    ) { update in
                        await MainActor.run { self?.applyCLI(update) }
                    }
                    await MainActor.run {
                        guard let self, !Task.isCancelled, self.isAnswerMode else { return }
                        if self.errorMessage == nil,
                           self.answer.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
                            self.errorMessage = "\(provider.title) returned an empty response."
                        }
                        self.finishSuccessfulAnswer()
                    }
                } catch is CancellationError {
                    // ignored
                } catch {
                    guard !Task.isCancelled else { return }
                    await MainActor.run {
                        self?.errorMessage = error.localizedDescription
                        self?.isStreaming = false
                    }
                }
            }
        }
    }

    private func applyCLI(_ update: CLIStreamUpdate) {
        guard isAnswerMode else { return }
        if let status = update.status, status != statusText {
            statusText = status
        }
        if let answer = update.answer {
            self.answer = answer
        }
        if let error = update.error, !error.isEmpty {
            errorMessage = error
        }
    }

    func cancel() {
        task?.cancel()
        task = nil
        isStreaming = false
    }

    func exitAnswerMode() {
        cancel()
        isAnswerMode = false
        answer = ""
        errorMessage = nil
        statusText = "Thinking…"
        currentPrompt = ""
    }

    private func finishSuccessfulAnswer() {
        isStreaming = false
        guard errorMessage == nil, !answer.isEmpty, !currentPrompt.isEmpty else { return }
        history.record(prompt: currentPrompt, answer: answer)
    }

    // MARK: - Agent loop

    private func runConversation(
        url: URL,
        apiKey: String,
        model: String,
        prompt: String,
        tavilyAPIKey: String?,
        sessionID: String
    ) async throws {
        var messages: [[String: Any]] = []
        if tavilyAPIKey != nil {
            messages.append([
                "role": "system",
                "content": """
                You have web_search and web_fetch tools. Use web_search for current events, \
                facts you are unsure about, news, prices, versions, or "latest". Use web_fetch \
                to read a specific URL in full (e.g. after search finds a promising link). \
                Cite source URLs briefly. Answer concisely in markdown.
                """,
            ])
        }
        messages.append(["role": "user", "content": prompt])

        let tools: [[String: Any]]? = tavilyAPIKey.map { _ in
            [Self.webSearchTool, Self.webFetchTool]
        }

        for round in 0..<maxToolRounds {
            try Task.checkCancellation()
            await MainActor.run { self.statusText = "Thinking…" }

            let turn = try await streamTurn(
                url: url,
                apiKey: apiKey,
                model: model,
                messages: messages,
                tools: tools,
                sessionID: sessionID
            )

            if turn.toolCalls.isEmpty {
                await MainActor.run {
                    if turn.content.isEmpty, self.answer.isEmpty {
                        self.errorMessage = "The model returned an empty response."
                    }
                    self.finishSuccessfulAnswer()
                }
                return
            }

            // Model requested tools — keep any preamble out of the final answer pane.
            await MainActor.run { self.answer = "" }

            var assistantMessage: [String: Any] = [
                "role": "assistant",
                "tool_calls": turn.toolCalls.map(\.asAPIObject),
            ]
            if !turn.content.isEmpty {
                assistantMessage["content"] = turn.content
            }
            messages.append(assistantMessage)

            for call in turn.toolCalls {
                try Task.checkCancellation()
                let resultContent = try await executeToolCall(call, tavilyAPIKey: tavilyAPIKey)
                messages.append([
                    "role": "tool",
                    "tool_call_id": call.id,
                    "content": resultContent,
                ])
            }
        }

        // Final pass without tools if we hit the round limit mid-search.
        await MainActor.run { self.statusText = "Thinking…" }
        let finalTurn = try await streamTurn(
            url: url,
            apiKey: apiKey,
            model: model,
            messages: messages,
            tools: nil,
            sessionID: sessionID
        )
        await MainActor.run {
            if finalTurn.content.isEmpty, self.answer.isEmpty {
                self.errorMessage = "The model kept requesting tools and never answered."
            }
            self.finishSuccessfulAnswer()
        }
    }

    private func executeToolCall(_ call: ToolCall, tavilyAPIKey: String?) async throws -> String {
        switch call.name {
        case "web_search":
            guard let tavilyAPIKey, !tavilyAPIKey.isEmpty else {
                return "Web search is not configured. Tell the user to add a Tavily API key in Settings."
            }
            let query = Self.parseStringArgument("query", from: call.arguments)
            await MainActor.run { self.statusText = "Searching…" }
            let results = try await TavilySearchService.search(query: query, apiKey: tavilyAPIKey)
            return TavilySearchService.formatResults(results, query: query)
        case "web_fetch":
            guard let tavilyAPIKey, !tavilyAPIKey.isEmpty else {
                return "Web fetch is not configured. Tell the user to add a Tavily API key in Settings."
            }
            let pageURL = Self.parseStringArgument("url", from: call.arguments)
            await MainActor.run { self.statusText = "Fetching…" }
            return try await TavilySearchService.extract(url: pageURL, apiKey: tavilyAPIKey)
        default:
            return "Unknown tool \"\(call.name)\"."
        }
    }

    // MARK: - Streaming turn

    private struct StreamTurn {
        var content: String = ""
        var toolCalls: [ToolCall] = []
    }

    private struct ToolCall {
        var id: String
        var name: String
        var arguments: String

        var asAPIObject: [String: Any] {
            [
                "id": id,
                "type": "function",
                "function": [
                    "name": name,
                    "arguments": arguments,
                ],
            ]
        }
    }

    private func streamTurn(
        url: URL,
        apiKey: String,
        model: String,
        messages: [[String: Any]],
        tools: [[String: Any]]?,
        sessionID: String
    ) async throws -> StreamTurn {
        var request = URLRequest(url: url)
        request.httpMethod = "POST"
        request.setValue("application/json", forHTTPHeaderField: "Content-Type")
        request.setValue("Bearer \(apiKey)", forHTTPHeaderField: "Authorization")
        for (field, value) in Self.providerHeaders(for: url, sessionID: sessionID) {
            request.setValue(value, forHTTPHeaderField: field)
        }
        request.timeoutInterval = 120

        var body: [String: Any] = [
            "model": model,
            "stream": true,
            "messages": messages,
        ]
        if let tools {
            body["tools"] = tools
            body["tool_choice"] = "auto"
        }
        request.httpBody = try JSONSerialization.data(withJSONObject: body)

        let (bytes, response) = try await URLSession.shared.bytes(for: request)
        if let http = response as? HTTPURLResponse, !(200...299).contains(http.statusCode) {
            var data = Data()
            for try await byte in bytes {
                data.append(byte)
                if data.count > 4096 { break }
            }
            let message = String(data: data, encoding: .utf8) ?? "HTTP \(http.statusCode)"
            throw NSError(domain: "AskAI", code: http.statusCode, userInfo: [
                NSLocalizedDescriptionKey: message,
            ])
        }

        var turn = StreamTurn()
        var pendingTools: [Int: (id: String, name: String, arguments: String)] = [:]

        for try await line in bytes.lines {
            try Task.checkCancellation()
            guard line.hasPrefix("data:") else { continue }
            let payload = line.dropFirst(5).trimmingCharacters(in: .whitespaces)
            if payload == "[DONE]" { break }
            guard let data = payload.data(using: .utf8),
                  let json = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
                  let choices = json["choices"] as? [[String: Any]],
                  let first = choices.first
            else { continue }

            let delta = first["delta"] as? [String: Any]
                ?? (first["message"] as? [String: Any])
                ?? [:]

            if let content = delta["content"] as? String, !content.isEmpty {
                turn.content += content
                // Only show streamed text when we're not accumulating tool calls.
                if pendingTools.isEmpty {
                    let visible = Self.visibleText(turn.content, streaming: true)
                    await MainActor.run {
                        self.answer = visible
                    }
                }
            }

            if let toolDeltas = delta["tool_calls"] as? [[String: Any]] {
                for toolDelta in toolDeltas {
                    let index = toolDelta["index"] as? Int ?? 0
                    var entry = pendingTools[index] ?? (id: "", name: "", arguments: "")
                    if let id = toolDelta["id"] as? String, !id.isEmpty {
                        entry.id += id
                    }
                    if let function = toolDelta["function"] as? [String: Any] {
                        if let name = function["name"] as? String, !name.isEmpty {
                            entry.name += name
                        }
                        if let arguments = function["arguments"] as? String {
                            entry.arguments += arguments
                        }
                    }
                    pendingTools[index] = entry
                }
            }
        }

        turn.toolCalls = pendingTools
            .sorted { $0.key < $1.key }
            .compactMap { _, value in
                let id = value.id.isEmpty ? "call_\(UUID().uuidString)" : value.id
                let name = value.name
                guard !name.isEmpty else { return nil }
                return ToolCall(id: id, name: name, arguments: value.arguments)
            }

        // Some models (DeepSeek V3.2+/V4) sometimes emit tool calls as DSML markup in the
        // text instead of structured tool_calls when the gateway doesn't convert them.
        if Self.dsmlStartRange(in: turn.content) != nil {
            let visible = Self.visibleText(turn.content, streaming: false)
            if turn.toolCalls.isEmpty, tools != nil {
                turn.toolCalls = Self.parseDSMLToolCalls(turn.content)
            }
            turn.content = visible
            if pendingTools.isEmpty {
                await MainActor.run { self.answer = visible }
            }
        }

        return turn
    }

    // MARK: - DSML fallback

    /// Matches the start of a DeepSeek DSML tag, e.g. `<｜DSML｜function_calls>`.
    private static let dsmlTagPrefix = #"<\s*/?\s*[|｜]\s*DSML\s*[|｜]"#

    private static func dsmlStartRange(in text: String) -> Range<String.Index>? {
        text.range(of: dsmlTagPrefix, options: .regularExpression)
    }

    /// Text that should be shown to the user: everything before any DSML markup.
    /// While streaming, also hides a trailing `<…` that may be the start of a DSML tag.
    private static func visibleText(_ text: String, streaming: Bool) -> String {
        var visible = text
        if let range = dsmlStartRange(in: visible) {
            visible = String(visible[..<range.lowerBound])
        } else if streaming,
                  let lastOpen = visible.lastIndex(of: "<"),
                  !visible[lastOpen...].contains(">"),
                  visible.distance(from: lastOpen, to: visible.endIndex) <= 12 {
            visible = String(visible[..<lastOpen])
        }
        return streaming ? visible : visible.trimmingCharacters(in: .whitespacesAndNewlines)
    }

    private static func parseDSMLToolCalls(_ text: String) -> [ToolCall] {
        let bar = #"\s*[|｜]\s*DSML\s*[|｜]\s*"#
        let invokePattern = "<\(bar)invoke\\s+name\\s*=\\s*\"([^\"]+)\"\\s*>(.*?)<\\s*/\(bar)invoke\\s*>"
        let paramPattern = "<\(bar)parameter\\s+name\\s*=\\s*\"([^\"]+)\"(?:\\s+string\\s*=\\s*\"(true|false)\")?\\s*>(.*?)<\\s*/\(bar)parameter\\s*>"
        guard let invokeRegex = try? NSRegularExpression(pattern: invokePattern, options: [.dotMatchesLineSeparators]),
              let paramRegex = try? NSRegularExpression(pattern: paramPattern, options: [.dotMatchesLineSeparators])
        else { return [] }

        let ns = text as NSString
        return invokeRegex.matches(in: text, range: NSRange(location: 0, length: ns.length)).compactMap { match in
            let name = ns.substring(with: match.range(at: 1)).trimmingCharacters(in: .whitespaces)
            let body = ns.substring(with: match.range(at: 2))
            let bodyNS = body as NSString
            var arguments: [String: Any] = [:]
            for param in paramRegex.matches(in: body, range: NSRange(location: 0, length: bodyNS.length)) {
                let key = bodyNS.substring(with: param.range(at: 1))
                let isString = param.range(at: 2).location == NSNotFound
                    || bodyNS.substring(with: param.range(at: 2)) == "true"
                let raw = bodyNS.substring(with: param.range(at: 3))
                if !isString,
                   let data = raw.data(using: .utf8),
                   let value = try? JSONSerialization.jsonObject(with: data, options: [.fragmentsAllowed]) {
                    arguments[key] = value
                } else {
                    arguments[key] = raw.trimmingCharacters(in: .whitespacesAndNewlines)
                }
            }
            guard !name.isEmpty,
                  let data = try? JSONSerialization.data(withJSONObject: arguments),
                  let json = String(data: data, encoding: .utf8)
            else { return nil }
            return ToolCall(id: "call_\(UUID().uuidString)", name: name, arguments: json)
        }
    }

    // MARK: - Provider-specific headers

    /// opencode's gateway rejects requests that arrive without a session id to route on.
    private static func providerHeaders(for url: URL, sessionID: String) -> [String: String] {
        guard let host = url.host?.lowercased(),
              host == "opencode.ai" || host.hasSuffix(".opencode.ai")
        else { return [:] }
        return ["x-opencode-session": sessionID]
    }

    // MARK: - Tool schema helpers

    private static let webSearchTool: [String: Any] = [
        "type": "function",
        "function": [
            "name": "web_search",
            "description": "Search the web for up-to-date information. Returns titles, URLs, and snippets.",
            "parameters": [
                "type": "object",
                "properties": [
                    "query": [
                        "type": "string",
                        "description": "The search query to look up.",
                    ],
                ],
                "required": ["query"],
            ],
        ],
    ]

    private static let webFetchTool: [String: Any] = [
        "type": "function",
        "function": [
            "name": "web_fetch",
            "description": "Fetch and read the full content of a specific web page URL as markdown.",
            "parameters": [
                "type": "object",
                "properties": [
                    "url": [
                        "type": "string",
                        "description": "The http(s) URL of the page to fetch.",
                    ],
                ],
                "required": ["url"],
            ],
        ],
    ]

    private static func parseStringArgument(_ key: String, from argumentsJSON: String) -> String {
        guard let data = argumentsJSON.data(using: .utf8),
              let json = try? JSONSerialization.jsonObject(with: data) as? [String: Any]
        else {
            return argumentsJSON.trimmingCharacters(in: .whitespacesAndNewlines)
        }
        if let value = json[key] as? String, !value.isEmpty {
            return value
        }
        return argumentsJSON.trimmingCharacters(in: .whitespacesAndNewlines)
    }
}
