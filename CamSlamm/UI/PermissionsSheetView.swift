import AppKit
import AVFoundation
import CoreGraphics
import SwiftUI

/// Professional macOS Studio permissions sheet presented at launch when Camera or Microphone
/// access has not yet been granted (and accessible anytime from Preferences or Camera Switcher).
public struct PermissionsSheetView: View {
    @Bindable var appState: AppState
    @Environment(\.dismiss) private var dismiss

    public init(appState: AppState) {
        self.appState = appState
    }

    public var body: some View {
        VStack(spacing: 0) {
            header
            Divider()

            VStack(spacing: 12) {
                permissionRow(
                    icon: "video.fill",
                    iconColor: .blue,
                    title: "Camera",
                    badgeText: "Required",
                    description: "Capture your built-in FaceTime, Continuity, and external USB cameras.",
                    state: avStatusToState(appState.cameraManager.authorizationStatus),
                    settingsURLString: "x-apple.systempreferences:com.apple.preference.security?Privacy_Camera",
                    onRequest: {
                        Task { await appState.requestCameraPermission() }
                    }
                )

                permissionRow(
                    icon: "mic.fill",
                    iconColor: .orange,
                    title: "Microphone",
                    badgeText: "Required",
                    description: "Mix built-in and USB microphones into your recordings.",
                    state: avStatusToState(appState.audioCaptureManager.authorizationStatus),
                    settingsURLString: "x-apple.systempreferences:com.apple.preference.security?Privacy_Microphone",
                    onRequest: {
                        Task { await appState.requestMicrophonePermission() }
                    }
                )

                permissionRow(
                    icon: "rectangle.dashed.badge.record",
                    iconColor: .purple,
                    title: "Screen & System Audio",
                    badgeText: "Optional",
                    description: "Capture displays, windows, and system audio for screen-share scenes.",
                    state: appState.screenRecordingGranted ? .granted : .notDetermined,
                    settingsURLString: "x-apple.systempreferences:com.apple.preference.security?Privacy_ScreenCapture",
                    onRequest: {
                        appState.requestScreenRecordingPermission()
                    }
                )
            }
            .padding(20)

            if !appState.cameraManager.availableCameras.isEmpty {
                HStack(spacing: 6) {
                    Image(systemName: "checkmark.circle.fill")
                        .foregroundStyle(.green)
                    Text("Detected \(appState.cameraManager.availableCameras.count) camera\(appState.cameraManager.availableCameras.count == 1 ? "" : "s"): \(appState.cameraManager.availableCameras.map(\.name).joined(separator: ", "))")
                        .font(.caption)
                        .foregroundStyle(.secondary)
                        .lineLimit(2)
                    Spacer()
                }
                .padding(.horizontal, 20)
                .padding(.bottom, 12)
            }

            Divider()
            footer
        }
        .frame(width: 520)
        .onReceive(NotificationCenter.default.publisher(for: NSApplication.didBecomeActiveNotification)) { _ in
            Task { await appState.refreshPermissionsAndDevices() }
        }
    }

    // MARK: - Header & Footer

    private var header: some View {
        HStack(spacing: 14) {
            ZStack {
                RoundedRectangle(cornerRadius: 12, style: .continuous)
                    .fill(
                        LinearGradient(
                            colors: [Color.accentColor, Color.purple],
                            startPoint: .topLeading,
                            endPoint: .bottomTrailing
                        )
                    )
                    .frame(width: 48, height: 48)
                Image(systemName: "video.badge.checkmark")
                    .font(.system(size: 22, weight: .semibold))
                    .foregroundStyle(.white)
            }

            VStack(alignment: .leading, spacing: 3) {
                Text("Studio Permissions")
                    .font(.title3.weight(.semibold))
                Text("Allow CamSlamm to access your studio devices so cameras and mics appear immediately.")
                    .font(.callout)
                    .foregroundStyle(.secondary)
                    .fixedSize(horizontal: false, vertical: true)
            }
            Spacer()
        }
        .padding(20)
    }

    private var footer: some View {
        HStack(spacing: 10) {
            Button {
                Task { await appState.refreshPermissionsAndDevices() }
            } label: {
                Label("Refresh", systemImage: "arrow.clockwise")
            }
            .buttonStyle(.bordered)

            Spacer()

            if !appState.hasEssentialPermissions {
                Button("Not Now") {
                    dismiss()
                }
                .buttonStyle(.bordered)

                Button("Allow Camera & Mic") {
                    Task {
                        let camNotDetermined = appState.cameraManager.authorizationStatus == .notDetermined
                        let micNotDetermined = appState.audioCaptureManager.authorizationStatus == .notDetermined
                        if camNotDetermined {
                            await appState.requestCameraPermission()
                        }
                        if micNotDetermined {
                            await appState.requestMicrophonePermission()
                        }
                        if appState.hasEssentialPermissions {
                            dismiss()
                        } else if !camNotDetermined && !micNotDetermined {
                            let target = appState.cameraManager.authorizationStatus != .authorized
                                ? "x-apple.systempreferences:com.apple.preference.security?Privacy_Camera"
                                : "x-apple.systempreferences:com.apple.preference.security?Privacy_Microphone"
                            if let url = URL(string: target) {
                                NSWorkspace.shared.open(url)
                            }
                        }
                    }
                }
                .buttonStyle(.borderedProminent)
            } else {
                Button("Continue to Studio") {
                    dismiss()
                }
                .buttonStyle(.borderedProminent)
            }
        }
        .padding(.horizontal, 20)
        .padding(.vertical, 14)
    }

    // MARK: - Row Builder

    private enum PermissionUIState {
        case granted
        case notDetermined
        case denied
    }

    private func avStatusToState(_ status: AVAuthorizationStatus) -> PermissionUIState {
        switch status {
        case .authorized:
            return .granted
        case .notDetermined:
            return .notDetermined
        case .denied, .restricted:
            return .denied
        @unknown default:
            return .notDetermined
        }
    }

    private func permissionRow(
        icon: String,
        iconColor: Color,
        title: String,
        badgeText: String,
        description: String,
        state: PermissionUIState,
        settingsURLString: String,
        onRequest: @escaping () -> Void
    ) -> some View {
        HStack(spacing: 14) {
            ZStack {
                RoundedRectangle(cornerRadius: 10, style: .continuous)
                    .fill(iconColor.opacity(0.14))
                    .frame(width: 40, height: 40)
                Image(systemName: icon)
                    .font(.system(size: 18, weight: .semibold))
                    .foregroundStyle(iconColor)
            }

            VStack(alignment: .leading, spacing: 3) {
                HStack(spacing: 6) {
                    Text(title)
                        .font(.headline)
                    Text(badgeText)
                        .font(.caption2.weight(.medium))
                        .padding(.horizontal, 6)
                        .padding(.vertical, 2)
                        .background(Color.secondary.opacity(0.15), in: Capsule())
                        .foregroundStyle(.secondary)
                }
                Text(description)
                    .font(.caption)
                    .foregroundStyle(.secondary)
                    .fixedSize(horizontal: false, vertical: true)
            }

            Spacer(minLength: 8)

            switch state {
            case .granted:
                Label("Allowed", systemImage: "checkmark.circle.fill")
                    .font(.callout.weight(.medium))
                    .foregroundStyle(.green)
            case .notDetermined:
                Button("Allow", action: onRequest)
                    .buttonStyle(.borderedProminent)
                    .controlSize(.small)
            case .denied:
                Button("Open Settings") {
                    if let url = URL(string: settingsURLString) {
                        NSWorkspace.shared.open(url)
                    }
                }
                .buttonStyle(.bordered)
                .controlSize(.small)
            }
        }
        .padding(12)
        .background(
            RoundedRectangle(cornerRadius: 10, style: .continuous)
                .fill(Color(nsColor: .controlBackgroundColor))
        )
        .overlay(
            RoundedRectangle(cornerRadius: 10, style: .continuous)
                .strokeBorder(Color.primary.opacity(0.08), lineWidth: 1)
        )
    }
}
