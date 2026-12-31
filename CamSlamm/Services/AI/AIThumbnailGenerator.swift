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

    public static func pixelDimensions(of rawImageData: Data) -> (width: Int, height: Int)? {
        guard let source = CGImageSourceCreateWithData(rawImageData as CFData, nil),
              let props = CGImageSourceCopyPropertiesAtIndex(source, 0, nil) as? [CFString: Any],
              let w = props[kCGImagePropertyPixelWidth] as? Int,
              let h = props[kCGImagePropertyPixelHeight] as? Int,
              w > 0, h > 0 else {
            return nil
        }
        return (w, h)
    }

    /// Returns `true` if `width / height` matches a 16:9 aspect ratio within `tolerance` (default ±0.02).
    public static func isSixteenByNine(width: Int, height: Int, tolerance: Double = 0.02) -> Bool {
        guard width > 0, height > 0 else { return false }
        let ratio = Double(width) / Double(height)
        return abs(ratio - (16.0 / 9.0)) <= tolerance
    }

    /// Enforces that a prompt image is readable and its dimensions do not exceed `1280×1280`.
    @discardableResult
    public static func validatePromptImageDimensions(
        data: Data,
        filename: String
    ) throws -> (width: Int, height: Int) {
        guard let dims = pixelDimensions(of: data) else {
            throw ThumbnailPresetError.invalidImageFile(filename)
        }
        if dims.width > ThumbnailPromptImageRef.maxPixelWidth || dims.height > ThumbnailPromptImageRef.maxPixelHeight {
            throw ThumbnailPresetError.imageExceedsMaxDimensions(
                filename: filename,
                width: dims.width,
                height: dims.height
            )
        }
        return dims
    }

    /// Proportionally scales an image down so both width and height fit inside `maxWidth × maxHeight` (`1280×1280`),
    /// preserving aspect ratio and returning encoded image bytes + file extension (`jpg` or `png`).
    public static func reduceImageToMaxDimensions(
        rawData: Data,
        preferredExtension: String? = nil,
        maxWidth: Int = ThumbnailPromptImageRef.maxPixelWidth,
        maxHeight: Int = ThumbnailPromptImageRef.maxPixelHeight
    ) throws -> (data: Data, fileExtension: String, width: Int, height: Int) {
        guard let ci = CIImage(data: rawData, options: [.applyOrientationProperty: true]) ?? CIImage(data: rawData) else {
            throw AIServiceError.imageDecodingFailed
        }
        let extent = ci.extent
        guard extent.width > 0, extent.height > 0 else {
            throw AIServiceError.imageDecodingFailed
        }

        let scale = min(
            1.0,
            min(
                CGFloat(maxWidth) / extent.width,
                CGFloat(maxHeight) / extent.height
            )
        )
        let targetW = max(1, min(maxWidth, Int((extent.width * scale).rounded())))
        let targetH = max(1, min(maxHeight, Int((extent.height * scale).rounded())))

        let colorSpace = CGColorSpace(name: CGColorSpace.sRGB) ?? CGColorSpaceCreateDeviceRGB()
        let ciContext = CIContext(options: [.workingColorSpace: colorSpace, .outputColorSpace: colorSpace])
        let normalizedCI = ci.transformed(by: CGAffineTransform(translationX: -extent.minX, y: -extent.minY))
        let srcRect = CGRect(x: 0, y: 0, width: extent.width, height: extent.height)
        guard let srcCG = ciContext.createCGImage(normalizedCI, from: srcRect) else {
            throw AIServiceError.imageDecodingFailed
        }

        guard let bitmapCtx = CGContext(
            data: nil,
            width: targetW,
            height: targetH,
            bitsPerComponent: 8,
            bytesPerRow: 0,
            space: colorSpace,
            bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue
        ) else {
            throw AIServiceError.imageEncodingFailed
        }
        bitmapCtx.interpolationQuality = .high
        bitmapCtx.draw(srcCG, in: CGRect(x: 0, y: 0, width: targetW, height: targetH))
        guard let scaledCG = bitmapCtx.makeImage() else {
            throw AIServiceError.imageEncodingFailed
        }

        let lowerExt = preferredExtension?.lowercased() ?? ""
        let isInputJPEG = rawData.starts(with: [0xFF, 0xD8])
        let encodeAsJPEG = (lowerExt == "jpg" || lowerExt == "jpeg") || (lowerExt.isEmpty && isInputJPEG)

        if encodeAsJPEG, let jpeg = encodeJPEG(cgImage: scaledCG, quality: 0.90) {
            return (jpeg, "jpg", targetW, targetH)
        }
        guard let png = encodePNG(cgImage: scaledCG) else {
            throw AIServiceError.imageEncodingFailed
        }
        return (png, "png", targetW, targetH)
    }

    /// Builds `<originalBaseName>_reduced.<outputExtension>` for saving a reduced prompt image beside the video file.
    public static func reducedOutputFilename(originalURL: URL, outputExtension: String) -> String {
        let base = originalURL.deletingPathExtension().lastPathComponent
            .trimmingCharacters(in: .whitespacesAndNewlines)
        let cleanBase = base.isEmpty ? "image" : base
        let cleanExt = outputExtension.trimmingCharacters(in: CharacterSet(charactersIn: ". "))
        return "\(cleanBase)_reduced.\(cleanExt.isEmpty ? "png" : cleanExt)"
    }

    /// Normalizes a prompt image to PNG/JPEG/WebP within `1280×1280` for Gemini / OpenAI multimodal upload.
    public static func normalizePromptImageForAPI(
        _ rawData: Data
    ) throws -> (data: Data, mimeType: String, fileExtension: String) {
        let detected = detectSupportedWebImageFormat(for: rawData)
        if let detected,
           let dims = pixelDimensions(of: rawData),
           dims.width <= ThumbnailPromptImageRef.maxPixelWidth,
           dims.height <= ThumbnailPromptImageRef.maxPixelHeight {
            return (rawData, detected.mimeType, detected.ext)
        }

        let reduced = try reduceImageToMaxDimensions(rawData: rawData, preferredExtension: detected?.ext)
        let mime = reduced.fileExtension == "jpg" ? "image/jpeg" : "image/png"
        return (reduced.data, mime, reduced.fileExtension)
    }

    private static func detectSupportedWebImageFormat(for data: Data) -> (mimeType: String, ext: String)? {
        if data.starts(with: [0x89, 0x50, 0x4E, 0x47]) {
            return ("image/png", "png")
        }
        if data.starts(with: [0xFF, 0xD8]) {
            return ("image/jpeg", "jpg")
        }
        if data.count >= 12 && data.starts(with: [0x52, 0x49, 0x46, 0x46]) {
            return ("image/webp", "webp")
        }
        return nil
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

    private static func encodePNG(cgImage: CGImage) -> Data? {
        let data = NSMutableData()
        guard let dest = CGImageDestinationCreateWithData(
            data as CFMutableData,
            UTType.png.identifier as CFString,
            1,
            nil
        ) else {
            return nil
        }
        CGImageDestinationAddImage(dest, cgImage, nil)
        guard CGImageDestinationFinalize(dest) else { return nil }
        return data as Data
    }
}

public struct NumberedPromptImagePayload: Sendable, Equatable {
    /// 1-based badge number (`1 ... 10`) matching the UI thumbnail prompt strip.
    public let number: Int
    public let data: Data

    public init(number: Int, data: Data) {
        self.number = number
        self.data = data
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

    /// Default editable prompt script used by Auto-Generate AI Thumbnail (both OpenAI and Gemini start with this prompt).
    public static let defaultAutoThumbnailPromptScript: String = """
    Identify the single most compelling takeaway, problem, or transformation in the video, then design a high-click-through 16:9 (1280×720) YouTube thumbnail built around that single hook:
    - Focal point: One clear, dominant subject (expressive face, hero object, or bold visual contrast) framed cleanly using the rule of thirds—never a busy collage.
    - Text: Include at most 2–4 punchy, high-contrast words (large sans-serif, thick outline/drop shadow, instantly readable at small mobile sizes)—or zero text if the visual tells the story alone. Never repeat the full video title.
    - Visual clarity & YouTube safe zones: High saturation and strong foreground/background separation; keep the bottom-right corner clear of key text or details so YouTube's duration badge does not cover it.
    - Quality: Crisp studio lighting, clean composition, no watermarks, no tiny unreadable UI or paragraph text.
    """

    /// Generates a YouTube-ready `1280×720` JPEG (`< 2 MB`) thumbnail using the profile's `ThumbnailTemplate`,
    /// video topic/summary, optional custom `promptDescription`, up to 10 numbered prompt images (`1...10`),
    /// optional reference image bytes, optional captured camera frame JPEG bytes, and optional transcript file input.
    public func generateThumbnailJPEG(
        topic: String,
        template: ThumbnailTemplate,
        customPromptDescription: String? = nil,
        numberedPromptImages: [NumberedPromptImagePayload] = [],
        referenceImageData: Data? = nil,
        cameraFrameJPEGData: Data? = nil,
        transcriptText: String? = nil,
        useAutoTranscriptPrompt: Bool = false,
        customAutoPromptScript: String? = nil
    ) async throws -> Data {
        let effectiveProvider = apiKeyStorage.resolveProvider(preferred: template.provider) ?? template.provider
        guard let apiKey = try apiKeyStorage.loadAPIKey(for: effectiveProvider)?
            .trimmingCharacters(in: .whitespacesAndNewlines),
              !apiKey.isEmpty else {
            throw AIServiceError.missingAPIKey(effectiveProvider)
        }

        let cleanTranscript = transcriptText?.trimmingCharacters(in: .whitespacesAndNewlines)
        let effectiveTranscript = (cleanTranscript?.isEmpty == false) ? cleanTranscript : nil

        let cappedPromptImages = Array(numberedPromptImages.prefix(ThumbnailPromptImageRef.maxAllowedCount))
        let prompt: String
        if useAutoTranscriptPrompt {
            var openAISummary: String?
            if effectiveProvider == .openAI, let transcript = effectiveTranscript {
                openAISummary = try await summarizeTranscriptForOpenAIThumbnail(
                    transcript: transcript,
                    apiKey: apiKey
                )
            }
            prompt = Self.buildAutoGenerateThumbnailPrompt(
                topic: topic,
                transcriptSummary: openAISummary,
                hasAttachedTranscriptFile: effectiveProvider == .gemini && effectiveTranscript != nil,
                template: template,
                hasReferenceImage: referenceImageData != nil,
                hasCameraFrame: cameraFrameJPEGData != nil,
                customAutoPromptScript: customAutoPromptScript
            )
        } else {
            prompt = Self.buildThumbnailPrompt(
                topic: topic,
                template: template,
                customPromptDescription: customPromptDescription,
                numberedImageNumbers: cappedPromptImages.map(\.number),
                hasReferenceImage: referenceImageData != nil,
                hasCameraFrame: cameraFrameJPEGData != nil
            )
        }

        let rawImageData: Data
        switch effectiveProvider {
        case .gemini:
            let transcriptAttachmentData: Data? = (useAutoTranscriptPrompt && effectiveTranscript != nil)
                ? effectiveTranscript?.data(using: .utf8)
                : nil
            rawImageData = try await generateWithGemini(
                prompt: prompt,
                apiKey: apiKey,
                numberedPromptImages: useAutoTranscriptPrompt ? [] : cappedPromptImages,
                referenceImageData: referenceImageData,
                cameraFrameJPEGData: cameraFrameJPEGData,
                transcriptFileData: transcriptAttachmentData
            )
        case .openAI:
            rawImageData = try await generateWithOpenAI(
                prompt: prompt,
                apiKey: apiKey,
                numberedPromptImages: useAutoTranscriptPrompt ? [] : cappedPromptImages
            )
        }

        return try ThumbnailImageProcessor.processToYouTubeJPEG(rawImageData: rawImageData)
    }

    public static func buildAutoGenerateThumbnailPrompt(
        topic: String,
        transcriptSummary: String? = nil,
        hasAttachedTranscriptFile: Bool = false,
        template: ThumbnailTemplate,
        hasReferenceImage: Bool,
        hasCameraFrame: Bool,
        customAutoPromptScript: String? = nil
    ) -> String {
        var lines: [String] = []
        let trimmedCustom = customAutoPromptScript?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        let baseScript = trimmedCustom.isEmpty ? defaultAutoThumbnailPromptScript : trimmedCustom
        if hasAttachedTranscriptFile {
            lines.append("Using the attached video transcript file, follow these instructions:")
        } else {
            lines.append("Using the video summary below, follow these instructions:")
        }
        lines.append(baseScript)

        if let summary = transcriptSummary?.trimmingCharacters(in: .whitespacesAndNewlines), !summary.isEmpty {
            lines.append("Video transcript summary & visual hook: \(summary)")
        }
        let cleanTopic = topic.trimmingCharacters(in: .whitespacesAndNewlines)
        if !cleanTopic.isEmpty {
            lines.append("Video context: \(cleanTopic)")
        }
        let style = template.stylePrompt.trimmingCharacters(in: .whitespacesAndNewlines)
        if !style.isEmpty {
            lines.append("Channel visual style: \(style)")
        }
        if hasReferenceImage {
            lines.append("Match the layout aesthetic and branding cues from the provided reference image.")
        }
        if hasCameraFrame {
            lines.append("Feature the presenter from the provided camera frame cleanly lit and framed.")
        }
        return lines.joined(separator: "\n")
    }

    public static func buildThumbnailPrompt(
        topic: String,
        template: ThumbnailTemplate,
        customPromptDescription: String? = nil,
        numberedImageNumbers: [Int] = [],
        hasReferenceImage: Bool,
        hasCameraFrame: Bool
    ) -> String {
        var lines: [String] = [
            "Design a high-click-through 16:9 YouTube video thumbnail."
        ]

        let cleanCustom = customPromptDescription?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        if !cleanCustom.isEmpty {
            lines.append("Thumbnail Description & Creative Instructions: \(cleanCustom)")
        }

        let cleanTopic = topic.trimmingCharacters(in: .whitespacesAndNewlines)
        if !cleanTopic.isEmpty {
            lines.append("Video topic / context: \(cleanTopic).")
        }

        if !numberedImageNumbers.isEmpty {
            let mapping = numberedImageNumbers.enumerated()
                .map { offset, num in "attachment #\(offset + 1) corresponds to Image \(num)" }
                .joined(separator: ", ")
            lines.append("You are provided \(numberedImageNumbers.count) numbered prompt image(s) (\(mapping)). Whenever the instructions refer to an image by number (e.g. 'Image 1', '#1', 'image 2'), incorporate that exact numbered prompt image.")
        }

        let style = template.stylePrompt.trimmingCharacters(in: .whitespacesAndNewlines)
        if !style.isEmpty {
            lines.append("Channel visual style: \(style)")
        }
        if cleanCustom.isEmpty {
            if template.maxTextWords <= 0 {
                lines.append("Do not include any text on the image.")
            } else {
                lines.append("Use at most \(template.maxTextWords) bold, high-contrast words on the thumbnail.")
            }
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
        numberedPromptImages: [NumberedPromptImagePayload],
        referenceImageData: Data?,
        cameraFrameJPEGData: Data?,
        transcriptFileData: Data? = nil
    ) async throws -> Data {
        let urlString = "https://generativelanguage.googleapis.com/v1beta/models/\(geminiImageModel):generateContent"
        guard let url = URL(string: urlString) else {
            throw AIServiceError.invalidResponse
        }

        var parts: [[String: Any]] = [["text": prompt]]
        if let transcriptFileData, !transcriptFileData.isEmpty {
            parts.append([
                "inline_data": [
                    "mime_type": "text/plain",
                    "data": transcriptFileData.base64EncodedString()
                ]
            ])
        }
        for item in numberedPromptImages {
            let normalized = try ThumbnailImageProcessor.normalizePromptImageForAPI(item.data)
            parts.append(["text": "Image \(item.number):"])
            parts.append([
                "inline_data": [
                    "mime_type": normalized.mimeType,
                    "data": normalized.data.base64EncodedString()
                ]
            ])
        }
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

    // MARK: - OpenAI Transcript Summarization + Image API (`images/generations` & `images/edits`)

    private func summarizeTranscriptForOpenAIThumbnail(
        transcript: String,
        apiKey: String
    ) async throws -> String {
        guard let url = URL(string: "https://api.openai.com/v1/chat/completions") else {
            throw AIServiceError.invalidResponse
        }
        let condensed = BYOKMetadataDrafter.condenseTranscript(transcript, maxCharacters: 12_000)
        let payload: [String: Any] = [
            "model": "gpt-4o-mini",
            "temperature": 0.4,
            "messages": [
                [
                    "role": "system",
                    "content": "Summarize the video transcript in 2–3 concise sentences focusing on the single most compelling takeaway and concrete visual hook for a 16:9 YouTube thumbnail."
                ],
                [
                    "role": "user",
                    "content": condensed
                ]
            ]
        ]

        var request = URLRequest(url: url)
        request.httpMethod = "POST"
        request.setValue("application/json", forHTTPHeaderField: "Content-Type")
        request.setValue("Bearer \(apiKey)", forHTTPHeaderField: "Authorization")
        request.httpBody = try JSONSerialization.data(withJSONObject: payload)

        let (data, response) = try await urlSession.data(for: request)
        guard let http = response as? HTTPURLResponse,
              (200...299).contains(http.statusCode),
              let decoded = try? JSONDecoder().decode(OpenAITextSummaryResponse.self, from: data),
              let content = decoded.choices.first?.message.content?.trimmingCharacters(in: .whitespacesAndNewlines),
              !content.isEmpty else {
            return BYOKMetadataDrafter.condenseTranscript(transcript, maxCharacters: 600)
        }
        return content
    }

    private func generateWithOpenAI(
        prompt: String,
        apiKey: String,
        numberedPromptImages: [NumberedPromptImagePayload]
    ) async throws -> Data {
        if !numberedPromptImages.isEmpty {
            return try await generateWithOpenAIMultipartEdits(
                prompt: prompt,
                apiKey: apiKey,
                numberedPromptImages: numberedPromptImages
            )
        }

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

    private func generateWithOpenAIMultipartEdits(
        prompt: String,
        apiKey: String,
        numberedPromptImages: [NumberedPromptImagePayload]
    ) async throws -> Data {
        guard let url = URL(string: "https://api.openai.com/v1/images/edits") else {
            throw AIServiceError.invalidResponse
        }

        let boundary = "CamSlammBoundary-\(UUID().uuidString)"
        var body = Data()

        func appendField(name: String, value: String) {
            body.append(Data("--\(boundary)\r\n".utf8))
            body.append(Data("Content-Disposition: form-data; name=\"\(name)\"\r\n\r\n".utf8))
            body.append(Data("\(value)\r\n".utf8))
        }

        appendField(name: "model", value: openAIImageModel)
        appendField(name: "prompt", value: prompt)
        appendField(name: "n", value: "1")
        appendField(name: "size", value: "1536x1024")
        appendField(name: "quality", value: "medium")

        let imageFieldName = numberedPromptImages.count == 1 ? "image" : "image[]"
        for entry in numberedPromptImages {
            let normalized = try ThumbnailImageProcessor.normalizePromptImageForAPI(entry.data)
            let filename = "image_\(entry.number).\(normalized.fileExtension)"
            body.append(Data("--\(boundary)\r\n".utf8))
            body.append(Data("Content-Disposition: form-data; name=\"\(imageFieldName)\"; filename=\"\(filename)\"\r\n".utf8))
            body.append(Data("Content-Type: \(normalized.mimeType)\r\n\r\n".utf8))
            body.append(normalized.data)
            body.append(Data("\r\n".utf8))
        }
        body.append(Data("--\(boundary)--\r\n".utf8))

        var request = URLRequest(url: url)
        request.httpMethod = "POST"
        request.setValue("multipart/form-data; boundary=\(boundary)", forHTTPHeaderField: "Content-Type")
        request.setValue("Bearer \(apiKey)", forHTTPHeaderField: "Authorization")
        request.httpBody = body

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

private struct OpenAITextSummaryResponse: Decodable {
    struct Choice: Decodable {
        struct Message: Decodable {
            let content: String?
        }
        let message: Message
    }
    let choices: [Choice]
}
