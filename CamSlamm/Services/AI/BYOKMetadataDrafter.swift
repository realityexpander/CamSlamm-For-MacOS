import Foundation

// MARK: - BYOK API Key Storage Abstraction

public protocol APIKeyStorage: Sendable {
    func loadAPIKey(for provider: AIImageProvider) throws -> String?
    func saveAPIKey(_ key: String, for provider: AIImageProvider) throws
    func deleteAPIKey(for provider: AIImageProvider) throws
}

extension APIKeyStorage {
    public func configuredProviders() -> [AIImageProvider] {
        AIImageProvider.allCases.filter { provider in
            guard let key = try? loadAPIKey(for: provider)?.trimmingCharacters(in: .whitespacesAndNewlines) else {
                return false
            }
            return !key.isEmpty
        }
    }

    public func resolveProvider(preferred: AIImageProvider?) -> AIImageProvider? {
        AIProviderResolver.resolveActiveProvider(
            configuredProviders: configuredProviders(),
            preferred: preferred
        )
    }
}

public struct KeychainAPIKeyStorage: APIKeyStorage {
    public init() {}

    public func loadAPIKey(for provider: AIImageProvider) throws -> String? {
        try KeychainStore.loadAPIKey(for: provider)
    }

    public func saveAPIKey(_ key: String, for provider: AIImageProvider) throws {
        try KeychainStore.saveAPIKey(key, provider: provider)
    }

    public func deleteAPIKey(for provider: AIImageProvider) throws {
        try KeychainStore.deleteAPIKey(for: provider)
    }
}

// MARK: - Drafted Metadata DTO & Errors

public struct DraftedVideoMetadata: Codable, Sendable, Equatable {
    public let title: String
    public let description: String
    public let tags: [String]
    public let thumbnailConcept: String

    public init(title: String, description: String, tags: [String], thumbnailConcept: String) {
        self.title = title
        self.description = description
        self.tags = tags
        self.thumbnailConcept = thumbnailConcept
    }
}

public enum AIServiceError: Error, LocalizedError, Sendable, Equatable {
    case missingAPIKey(AIImageProvider)
    case emptyTranscript
    case invalidResponse
    case malformedJSON(String)
    case httpError(Int, String)
    case imageDecodingFailed
    case imageEncodingFailed

    public var errorDescription: String? {
        switch self {
        case .missingAPIKey(let provider):
            return "Missing \(provider.displayName) API key. Please add an AI key in Preferences → AI & Thumbnails."
        case .emptyTranscript:
            return "No spoken words were detected in the recording to draft metadata from."
        case .invalidResponse:
            return "Received an invalid response from the AI service."
        case .malformedJSON(let detail):
            return "Could not parse AI metadata response (\(detail))."
        case .httpError(let status, let rawBody):
            let extracted = Self.extractAPIErrorMessage(from: rawBody)
            if let extracted, !extracted.isEmpty {
                return "AI service error (HTTP \(status)): \(extracted)"
            }
            return "AI service request failed (HTTP \(status))."
        case .imageDecodingFailed:
            return "Could not decode the generated thumbnail image."
        case .imageEncodingFailed:
            return "Could not encode the thumbnail as a 1280×720 JPEG."
        }
    }

    private static func extractAPIErrorMessage(from rawBody: String) -> String? {
        guard let data = rawBody.data(using: .utf8),
              let json = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
              let errorObj = json["error"] as? [String: Any],
              let msg = errorObj["message"] as? String else {
            let trimmed = rawBody.trimmingCharacters(in: .whitespacesAndNewlines)
            return trimmed.isEmpty ? nil : String(trimmed.prefix(240))
        }
        return msg
    }
}

// MARK: - BYOK Metadata Drafter (Gemini / OpenAI)

public final class BYOKMetadataDrafter: Sendable {
    public static let defaultGeminiModel = "gemini-3.5-flash-lite"
    public static let fallbackGeminiModels = ["gemini-2.5-flash-lite", "gemini-2.0-flash"]

    public static let defaultMetadataPromptTemplate: String = """
    You are an expert YouTube producer. Using the timestamped video transcript below, return ONLY a single valid JSON object (no markdown fences, no commentary) with these exact keys:
    - "title": concise, engaging YouTube title (max 80 characters, no angle brackets < or >)
    - "description": clear 2-3 paragraph YouTube video description summarizing the key points, followed by a "Chapters:" section using YouTube timestamp format (e.g., "00:00 Intro", "01:25 Topic") derived directly from the [MM:SS] timestamps in the transcript (no angle brackets < or >)
    - "tags": JSON array of 5 to 12 concise SEO tag strings
    - "thumbnailConcept": vivid 1-2 sentence visual concept plus a punchy 2-4 word text hook for a 16:9 YouTube thumbnail
    {{CHANNEL_CONTEXT}}

    Transcript (with timestamps):
    {{TRANSCRIPT}}
    """

    public let geminiModel: String
    public let openAIModel: String
    private let apiKeyStorage: any APIKeyStorage
    private let urlSession: URLSession

    public init(
        apiKeyStorage: any APIKeyStorage = KeychainAPIKeyStorage(),
        urlSession: URLSession = .shared,
        geminiModel: String = BYOKMetadataDrafter.defaultGeminiModel,
        openAIModel: String = "gpt-4o-mini"
    ) {
        self.apiKeyStorage = apiKeyStorage
        self.urlSession = urlSession
        self.geminiModel = geminiModel
        self.openAIModel = openAIModel
    }

    public func resolveProvider(preferred: AIImageProvider?) -> AIImageProvider {
        apiKeyStorage.resolveProvider(preferred: preferred) ?? preferred ?? .openAI
    }

    /// Drafts YouTube title, description, tags, and thumbnail concept from a local transcript using the user's BYOK key.
    public func draftMetadata(
        fromTranscript transcript: String,
        provider: AIImageProvider,
        channelConfig: YouTubeChannelConfig? = nil,
        customPromptTemplate: String? = nil
    ) async throws -> DraftedVideoMetadata {
        let cleanedTranscript = transcript.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !cleanedTranscript.isEmpty else {
            throw AIServiceError.emptyTranscript
        }

        guard let apiKey = try apiKeyStorage.loadAPIKey(for: provider)?.trimmingCharacters(in: .whitespacesAndNewlines),
              !apiKey.isEmpty else {
            throw AIServiceError.missingAPIKey(provider)
        }

        let excerpt = Self.condenseTranscript(cleanedTranscript, maxCharacters: 12_000)
        let prompt = Self.buildPrompt(
            transcript: excerpt,
            channelConfig: channelConfig,
            customPromptTemplate: customPromptTemplate
        )

        let rawJSONText: String
        switch provider {
        case .gemini:
            rawJSONText = try await callGeminiTextAPI(prompt: prompt, apiKey: apiKey)
        case .openAI:
            rawJSONText = try await callOpenAIChatAPI(prompt: prompt, apiKey: apiKey)
        }

        var drafted = try Self.decodeMetadataJSON(rawJSONText)
        if let footer = channelConfig?.defaultDescriptionFooter.trimmingCharacters(in: .whitespacesAndNewlines),
           !footer.isEmpty,
           !drafted.description.contains(footer) {
            let combinedDesc = drafted.description.isEmpty ? footer : "\(drafted.description)\n\n\(footer)"
            drafted = DraftedVideoMetadata(
                title: drafted.title,
                description: combinedDesc,
                tags: drafted.tags,
                thumbnailConcept: drafted.thumbnailConcept
            )
        }
        return drafted
    }

    /// Keeps opening, middle, and closing slices of very long transcripts so token limits are respected.
    public static func condenseTranscript(_ transcript: String, maxCharacters: Int) -> String {
        guard transcript.count > maxCharacters, maxCharacters >= 300 else {
            return transcript
        }
        let sliceLen = maxCharacters / 3
        let start = transcript.prefix(sliceLen)
        let midStart = transcript.index(transcript.startIndex, offsetBy: (transcript.count - sliceLen) / 2)
        let midEnd = transcript.index(midStart, offsetBy: sliceLen)
        let middle = transcript[midStart..<midEnd]
        let end = transcript.suffix(sliceLen)
        return "\(start)\n[...]\n\(middle)\n[...]\n\(end)"
    }

    public static func decodeMetadataJSON(_ rawText: String) throws -> DraftedVideoMetadata {
        var cleaned = rawText.trimmingCharacters(in: .whitespacesAndNewlines)
        if cleaned.hasPrefix("```") {
            let lines = cleaned.components(separatedBy: .newlines)
            let stripped = lines.dropFirst().dropLast().joined(separator: "\n")
            cleaned = stripped.trimmingCharacters(in: .whitespacesAndNewlines)
        }
        guard let data = cleaned.data(using: .utf8) else {
            throw AIServiceError.malformedJSON(rawText)
        }
        do {
            return try JSONDecoder().decode(DraftedVideoMetadata.self, from: data)
        } catch {
            throw AIServiceError.malformedJSON(error.localizedDescription)
        }
    }

    public static func buildPrompt(
        transcript: String,
        channelConfig: YouTubeChannelConfig?,
        customPromptTemplate: String? = nil
    ) -> String {
        let channelContext = channelConfig.map { "YouTube Channel: \($0.channelTitle)." } ?? ""
        let trimmedCustom = customPromptTemplate?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        let template = trimmedCustom.isEmpty ? defaultMetadataPromptTemplate : trimmedCustom

        var rendered = template.replacingOccurrences(of: "{{CHANNEL_CONTEXT}}", with: channelContext)
        if rendered.contains("{{TRANSCRIPT}}") {
            rendered = rendered.replacingOccurrences(of: "{{TRANSCRIPT}}", with: transcript)
        } else {
            if !channelContext.isEmpty && !rendered.contains(channelContext) {
                rendered += "\n\n\(channelContext)"
            }
            rendered += "\n\nTranscript (with timestamps):\n\(transcript)"
        }
        return rendered
    }

    // MARK: - Private Provider Calls

    private func callGeminiTextAPI(prompt: String, apiKey: String) async throws -> String {
        var candidateModels: [String] = [geminiModel]
        for fallback in Self.fallbackGeminiModels where !candidateModels.contains(fallback) {
            candidateModels.append(fallback)
        }

        var lastError: Error = AIServiceError.invalidResponse
        for model in candidateModels {
            do {
                return try await callGeminiSingleModel(model: model, prompt: prompt, apiKey: apiKey)
            } catch let serviceError as AIServiceError {
                lastError = serviceError
                if case .httpError(let status, _) = serviceError, status == 404 {
                    continue
                }
                throw serviceError
            }
        }
        throw lastError
    }

    private func callGeminiSingleModel(model: String, prompt: String, apiKey: String) async throws -> String {
        let urlString = "https://generativelanguage.googleapis.com/v1beta/models/\(model):generateContent"
        guard let url = URL(string: urlString) else { throw AIServiceError.invalidResponse }

        var request = URLRequest(url: url)
        request.httpMethod = "POST"
        request.setValue("application/json", forHTTPHeaderField: "Content-Type")
        request.setValue(apiKey, forHTTPHeaderField: "x-goog-api-key")

        let payload: [String: Any] = [
            "contents": [
                [
                    "parts": [
                        ["text": prompt]
                    ]
                ]
            ],
            "generationConfig": [
                "responseMimeType": "application/json"
            ]
        ]
        request.httpBody = try JSONSerialization.data(withJSONObject: payload)

        let (data, response) = try await urlSession.data(for: request)
        guard let http = response as? HTTPURLResponse else { throw AIServiceError.invalidResponse }
        guard (200...299).contains(http.statusCode) else {
            let msg = String(data: data, encoding: .utf8) ?? "HTTP \(http.statusCode)"
            throw AIServiceError.httpError(http.statusCode, msg)
        }

        let decoded = try JSONDecoder().decode(GeminiTextResponse.self, from: data)
        guard let text = decoded.candidates?.first?.content?.parts?.compactMap(\.text).first,
              !text.isEmpty else {
            throw AIServiceError.invalidResponse
        }
        return text
    }

    private func callOpenAIChatAPI(prompt: String, apiKey: String) async throws -> String {
        guard let url = URL(string: "https://api.openai.com/v1/chat/completions") else {
            throw AIServiceError.invalidResponse
        }

        var request = URLRequest(url: url)
        request.httpMethod = "POST"
        request.setValue("application/json", forHTTPHeaderField: "Content-Type")
        request.setValue("Bearer \(apiKey)", forHTTPHeaderField: "Authorization")

        let payload: [String: Any] = [
            "model": openAIModel,
            "response_format": ["type": "json_object"],
            "messages": [
                ["role": "system", "content": "Return valid JSON only."],
                ["role": "user", "content": prompt]
            ]
        ]
        request.httpBody = try JSONSerialization.data(withJSONObject: payload)

        let (data, response) = try await urlSession.data(for: request)
        guard let http = response as? HTTPURLResponse else { throw AIServiceError.invalidResponse }
        guard (200...299).contains(http.statusCode) else {
            let msg = String(data: data, encoding: .utf8) ?? "HTTP \(http.statusCode)"
            throw AIServiceError.httpError(http.statusCode, msg)
        }

        let decoded = try JSONDecoder().decode(OpenAIChatResponse.self, from: data)
        guard let content = decoded.choices.first?.message.content, !content.isEmpty else {
            throw AIServiceError.invalidResponse
        }
        return content
    }
}

// MARK: - Wire DTOs

private struct GeminiTextResponse: Decodable {
    struct Candidate: Decodable {
        struct Content: Decodable {
            struct Part: Decodable {
                let text: String?
            }
            let parts: [Part]?
        }
        let content: Content?
    }
    let candidates: [Candidate]?
}

private struct OpenAIChatResponse: Decodable {
    struct Choice: Decodable {
        struct Message: Decodable {
            let content: String?
        }
        let message: Message
    }
    let choices: [Choice]
}
