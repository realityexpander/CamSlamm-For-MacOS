import CoreGraphics
import CoreImage
import Foundation
import ImageIO
import UniformTypeIdentifiers

// MARK: - Core Image 1280x720 (< 2 MB) YouTube Thumbnail Processor

public enum ThumbnailImageProcessor {
    public static let targetWidth: Int = 1280
    public static let targetHeight: Int = 720
    /// YouTube `thumbnails.set` hard file-size limit is 2 MB; target a tiny safety margin below 2,000,000 bytes.
    public static let maxJPEGBytes: Int = 1_950_000

    /// Resizes & center-crops any input PNG/JPEG/WebP image data via Core Image to exact `1280×720` JPEG `< 2 MB`.
    public static func processToYouTubeJPEG(
        rawImageData: Data,
        maxBytes: Int = maxJPEGBytes
    ) throws -> Data {
        guard let inputCI = CIImage(data: rawImageData) else {
            throw AIServiceError.imageDecodingFailed
        }

        let targetRect = CGRect(x: 0, y: 0, width: targetWidth, height: targetHeight)
        let cropped = aspectFill(inputCI, into: targetRect)

        let colorSpace = CGColorSpace(name: CGColorSpace.sRGB) ?? CGColorSpaceCreateDeviceRGB()
        let context = CIContext(options: [.workingColorSpace: colorSpace, .outputColorSpace: colorSpace])
        guard let cgImage = context.createCGImage(cropped, from: targetRect) else {
            throw AIServiceError.imageEncodingFailed
        }

        // Step down JPEG compression quality until file size is strictly under `maxBytes`.
        let qualities: [CGFloat] = [0.90, 0.82, 0.74, 0.65, 0.55, 0.45]
        var lastData: Data?
        for quality in qualities {
            if let jpeg = encodeJPEG(cgImage: cgImage, quality: quality) {
                lastData = jpeg
                if jpeg.count <= maxBytes {
                    return jpeg
                }
            }
        }

        guard let fallback = lastData else {
            throw AIServiceError.imageEncodingFailed
        }
        return fallback
    }

    private static func aspectFill(_ image: CIImage, into rect: CGRect) -> CIImage {
        let src = image.extent
        guard src.width > 0, src.height > 0 else { return image }

        let scale = max(rect.width / src.width, rect.height / src.height)
        let scaledW = src.width * scale
        let scaledH = src.height * scale
        let dx = rect.minX + (rect.width - scaledW) * 0.5 - src.minX * scale
        let dy = rect.minY + (rect.height - scaledH) * 0.5 - src.minY * scale

        let transform = CGAffineTransform(scaleX: scale, y: scale)
            .concatenating(CGAffineTransform(translationX: dx, y: dy))
        return image.transformed(by: transform).cropped(to: rect)
    }

    private static func encodeJPEG(cgImage: CGImage, quality: CGFloat) -> Data? {
        let data = NSMutableData()
        guard let dest = CGImageDestinationCreateWithData(
            data as CFMutableData,
            UTType.jpeg.identifier as CFString,
            1,
            nil
        ) else {
            return nil
        }
        let props: [CFString: Any] = [
            kCGImageDestinationLossyCompressionQuality: quality
        ]
        CGImageDestinationAddImage(dest, cgImage, props as CFDictionary)
        guard CGImageDestinationFinalize(dest) else { return nil }
        return data as Data
    }
}

// MARK: - BYOK AI Thumbnail Generator (Gemini & OpenAI)

public final class AIThumbnailGenerator: Sendable {
    public let geminiImageModel: String
    public let openAIImageModel: String
    private let apiKeyStorage: any APIKeyStorage
    private let urlSession: URLSession

    public init(
        apiKeyStorage: any APIKeyStorage = KeychainAPIKeyStorage(),
        urlSession: URLSession = .shared,
        geminiImageModel: String = "gemini-2.5-flash-image",
        openAIImageModel: String = "gpt-image-1"
    ) {
        self.apiKeyStorage = apiKeyStorage
        self.urlSession = urlSession
        self.geminiImageModel = geminiImageModel
        self.openAIImageModel = openAIImageModel
    }

    public func resolveProvider(preferred: AIImageProvider?) -> AIImageProvider {
        apiKeyStorage.resolveProvider(preferred: preferred) ?? preferred ?? .openAI
    }

    /// Generates a YouTube-ready `1280×720` JPEG (`< 2 MB`) thumbnail using the profile's `ThumbnailTemplate`,
    /// video topic/title, optional reference image bytes, and optional captured camera frame JPEG bytes.
    public func generateThumbnailJPEG(
        topic: String,
        template: ThumbnailTemplate,
        referenceImageData: Data? = nil,
        cameraFrameJPEGData: Data? = nil
    ) async throws -> Data {
        let effectiveProvider = apiKeyStorage.resolveProvider(preferred: template.provider) ?? template.provider
        guard let apiKey = try apiKeyStorage.loadAPIKey(for: effectiveProvider)?
            .trimmingCharacters(in: .whitespacesAndNewlines),
              !apiKey.isEmpty else {
            throw AIServiceError.missingAPIKey(effectiveProvider)
        }

        let prompt = Self.buildThumbnailPrompt(
            topic: topic,
            template: template,
            hasReferenceImage: referenceImageData != nil,
            hasCameraFrame: cameraFrameJPEGData != nil
        )

        let rawImageData: Data
        switch effectiveProvider {
        case .gemini:
            rawImageData = try await generateWithGemini(
                prompt: prompt,
                apiKey: apiKey,
                referenceImageData: referenceImageData,
                cameraFrameJPEGData: cameraFrameJPEGData
            )
        case .openAI:
            rawImageData = try await generateWithOpenAI(
                prompt: prompt,
                apiKey: apiKey
            )
        }

        return try ThumbnailImageProcessor.processToYouTubeJPEG(rawImageData: rawImageData)
    }

    public static func buildThumbnailPrompt(
        topic: String,
        template: ThumbnailTemplate,
        hasReferenceImage: Bool,
        hasCameraFrame: Bool
    ) -> String {
        var lines: [String] = [
            "Design a high-click-through 16:9 YouTube video thumbnail.",
            "Video topic / hook: \(topic.trimmingCharacters(in: .whitespacesAndNewlines))."
        ]
        let style = template.stylePrompt.trimmingCharacters(in: .whitespacesAndNewlines)
        if !style.isEmpty {
            lines.append("Channel visual style: \(style)")
        }
        if template.maxTextWords <= 0 {
            lines.append("Do not include any text on the image.")
        } else {
            lines.append("Use at most \(template.maxTextWords) bold, high-contrast words on the thumbnail.")
        }
        if hasReferenceImage {
            lines.append("Match the layout aesthetic and branding cues from the provided reference image.")
        }
        if hasCameraFrame {
            lines.append("Feature the presenter from the provided camera frame cleanly lit and framed.")
        }
        lines.append("No watermarks, no tiny unreadable text, crisp 16:9 composition.")
        return lines.joined(separator: " ")
    }

    // MARK: - Gemini Image Modality (`generateContent`)

    private func generateWithGemini(
        prompt: String,
        apiKey: String,
        referenceImageData: Data?,
        cameraFrameJPEGData: Data?
    ) async throws -> Data {
        let urlString = "https://generativelanguage.googleapis.com/v1beta/models/\(geminiImageModel):generateContent"
        guard let url = URL(string: urlString) else {
            throw AIServiceError.invalidResponse
        }

        var parts: [[String: Any]] = [["text": prompt]]
        if let referenceImageData {
            parts.append([
                "inline_data": [
                    "mime_type": Self.detectImageMIMEType(for: referenceImageData),
                    "data": referenceImageData.base64EncodedString()
                ]
            ])
        }
        if let cameraFrameJPEGData {
            parts.append([
                "inline_data": [
                    "mime_type": "image/jpeg",
                    "data": cameraFrameJPEGData.base64EncodedString()
                ]
            ])
        }

        let payload: [String: Any] = [
            "contents": [
                ["parts": parts]
            ],
            "generationConfig": [
                "responseModalities": ["IMAGE"],
                "imageConfig": [
                    "aspectRatio": "16:9"
                ]
            ]
        ]

        var request = URLRequest(url: url)
        request.httpMethod = "POST"
        request.setValue("application/json", forHTTPHeaderField: "Content-Type")
        request.setValue(apiKey, forHTTPHeaderField: "x-goog-api-key")
        request.httpBody = try JSONSerialization.data(withJSONObject: payload)

        let (data, response) = try await urlSession.data(for: request)
        guard let http = response as? HTTPURLResponse else {
            throw AIServiceError.invalidResponse
        }
        guard (200...299).contains(http.statusCode) else {
            let msg = String(data: data, encoding: .utf8) ?? "HTTP \(http.statusCode)"
            throw AIServiceError.httpError(http.statusCode, msg)
        }

        let decoded = try JSONDecoder().decode(GeminiImageResponse.self, from: data)
        let responseParts = decoded.candidates?.first?.content?.parts ?? []
        guard let b64 = responseParts.compactMap({ $0.inlineData?.data }).first,
              let imageData = Data(base64Encoded: b64) else {
            throw AIServiceError.imageDecodingFailed
        }
        return imageData
    }

    // MARK: - OpenAI Image API (`images/generations`)

    private func generateWithOpenAI(
        prompt: String,
        apiKey: String
    ) async throws -> Data {
        guard let url = URL(string: "https://api.openai.com/v1/images/generations") else {
            throw AIServiceError.invalidResponse
        }

        let primaryPayload: [String: Any] = [
            "model": openAIImageModel,
            "prompt": prompt,
            "n": 1,
            "size": "1536x1024",
            "quality": "medium"
        ]

        do {
            return try await performOpenAIImageRequest(url: url, payload: primaryPayload, apiKey: apiKey)
        } catch let AIServiceError.httpError(status, body) where openAIImageModel == "gpt-image-1" && (status == 400 || status == 403 || status == 404) {
            let lower = body.lowercased()
            let shouldFallback = lower.contains("verified")
                || lower.contains("organization")
                || lower.contains("model_not_found")
                || lower.contains("does not have access")
            guard shouldFallback else {
                throw AIServiceError.httpError(status, body)
            }
            let fallbackPayload: [String: Any] = [
                "model": "dall-e-3",
                "prompt": prompt,
                "n": 1,
                "size": "1792x1024",
                "response_format": "b64_json"
            ]
            return try await performOpenAIImageRequest(url: url, payload: fallbackPayload, apiKey: apiKey)
        }
    }

    private func performOpenAIImageRequest(
        url: URL,
        payload: [String: Any],
        apiKey: String
    ) async throws -> Data {
        var request = URLRequest(url: url)
        request.httpMethod = "POST"
        request.setValue("application/json", forHTTPHeaderField: "Content-Type")
        request.setValue("Bearer \(apiKey)", forHTTPHeaderField: "Authorization")
        request.httpBody = try JSONSerialization.data(withJSONObject: payload)

        let (data, response) = try await urlSession.data(for: request)
        guard let http = response as? HTTPURLResponse else {
            throw AIServiceError.invalidResponse
        }
        guard (200...299).contains(http.statusCode) else {
            let msg = String(data: data, encoding: .utf8) ?? "HTTP \(http.statusCode)"
            throw AIServiceError.httpError(http.statusCode, msg)
        }

        let decoded = try JSONDecoder().decode(OpenAIImageResponse.self, from: data)
        guard let b64 = decoded.data.first?.b64JSON,
              let imageData = Data(base64Encoded: b64) else {
            throw AIServiceError.imageDecodingFailed
        }
        return imageData
    }

    private static func detectImageMIMEType(for data: Data) -> String {
        if data.starts(with: [0x89, 0x50, 0x4E, 0x47]) {
            return "image/png"
        }
        if data.starts(with: [0x52, 0x49, 0x46, 0x46]) {
            return "image/webp"
        }
        return "image/jpeg"
    }
}

// MARK: - Wire DTOs

private struct GeminiImageResponse: Decodable {
    struct Candidate: Decodable {
        struct Content: Decodable {
            struct Part: Decodable {
                struct InlineData: Decodable {
                    let mimeType: String?
                    let data: String
                }
                let inlineData: InlineData?
            }
            let parts: [Part]?
        }
        let content: Content?
    }
    let candidates: [Candidate]?
}

private struct OpenAIImageResponse: Decodable {
    struct Item: Decodable {
        let b64JSON: String?

        enum CodingKeys: String, CodingKey {
            case b64JSON = "b64_json"
        }
    }
    let data: [Item]
}
