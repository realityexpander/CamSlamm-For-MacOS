import Foundation
import SwiftUI
import UniformTypeIdentifiers

/// Shared drag-and-drop payload and parser for cross-window Camera Switcher drags
/// and Finder file drops (Images, Animated GIFs, Movies) into both the Main Canvas
/// and the Compositing panel.
public enum StudioDropHandler {
    public nonisolated static let cameraPayloadPrefix = "camslamm-camera:"
    public nonisolated static let supportedDropTypes: [UTType] = [.fileURL, .plainText]

    public nonisolated static func cameraPayload(for deviceID: String) -> String {
        "\(cameraPayloadPrefix)\(deviceID)"
    }

    public nonisolated static func parseCameraDeviceID(from string: String) -> String? {
        let trimmed = string.trimmingCharacters(in: .whitespacesAndNewlines)
        guard trimmed.hasPrefix(cameraPayloadPrefix) else { return nil }
        let id = String(trimmed.dropFirst(cameraPayloadPrefix.count))
        return id.isEmpty ? nil : id
    }

    @MainActor
    public static func handleDrop(
        providers: [NSItemProvider],
        onCameraID: @escaping @MainActor (String) -> Void,
        onFileURLs: @escaping @MainActor ([URL]) -> Void
    ) -> Bool {
        var matchedAny = false

        let fileProviders = providers.filter { $0.hasItemConformingToTypeIdentifier(UTType.fileURL.identifier) }
        if !fileProviders.isEmpty {
            matchedAny = true
            for provider in fileProviders {
                _ = provider.loadObject(ofClass: URL.self) { url, _ in
                    guard let url else { return }
                    Task { @MainActor in
                        onFileURLs([url])
                    }
                }
            }
        }

        let textProviders = providers.filter {
            !$0.hasItemConformingToTypeIdentifier(UTType.fileURL.identifier)
                && $0.hasItemConformingToTypeIdentifier(UTType.plainText.identifier)
        }
        if !textProviders.isEmpty {
            matchedAny = true
            for provider in textProviders {
                _ = provider.loadObject(ofClass: String.self) { text, _ in
                    guard let text, let deviceID = parseCameraDeviceID(from: text) else { return }
                    Task { @MainActor in
                        onCameraID(deviceID)
                    }
                }
            }
        }

        return matchedAny
    }
}
