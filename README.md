# CamSlamm for YouTube Creators

A lightweight, native macOS (14.0+) multi-input video recorder, GPU scene compositor, optional on-device transcriber, BYOK AI thumbnail generator, and manual-queue YouTube uploader — built with SwiftUI, AVFoundation, ScreenCaptureKit, Core Image / Metal, and StoreKit 2.

See [docs/SPEC_v3.md](docs/SPEC_v3.md) for the current architecture and product specification (Build 42+).

## Build & CI (No Local Xcode Required)

The Xcode project is generated dynamically from `project.yml` via **XcodeGen** and built on GitHub Actions (`macos-26` arm64 runner, Xcode 26.6).

### Required GitHub Actions Secrets (for `release.yml`)
- `MAC_CERT_P12_BASE64` — Mac App Store distribution `.p12` (base64)
- `MAC_CERT_PASSWORD` — `.p12` password
- `PROVISIONING_PROFILE_BASE64` — Mac App Store `.provisionprofile` (base64)
- `ASC_KEY_ID`, `ASC_ISSUER_ID`, `ASC_KEY_P8_BASE64` — App Store Connect API key
- `APPLE_TEAM_ID` — 10-character Apple Developer Team ID
- `GOOGLE_OAUTH_CLIENT_ID` — iOS OAuth client ID from Google Cloud Console

## Implementation Progress

- [x] **Module 0:** Repository scaffold (`project.yml`, 4-entitlement App Sandbox, `Info.plist`, v2 Swift models, `BookmarkHelper`, `KeychainStore`, `JSONStore`, unit tests, `ci.yml`, `release.yml`)
- [x] **Module 1:** Multi-Camera, Multi-Mic sync (`AVCaptureAudioDataOutput` + ring buffer/resampler), Feedback Detector, `ScreenCaptureKit` stream manager, Image/Animated GIF/Video/Text layer loaders
- [x] **Module 2:** 60fps Core Image + Metal Scene Compositor (fade/slide/easing, borders, corner radius, rotation, camera effects, split-screen, global overlays, Preview Mode / Publish) & crash-safe fragmented `.mov` `AVAssetWriter` recorder
- [x] **Module 3:** Multi-Account Google OAuth (`ASWebAuthenticationSession` + PKCE custom URI scheme + Brand Account check) & YouTube Resumable Upload Queue (byte-offset resume + HTTP 403 `quotaExceeded` pause)
- [x] **Module 4:** Optional On-Device Speech Transcription (`SpeechAnalyzer` on macOS 26+ / `SFSpeechRecognizer` on macOS 14–25), BYOK Metadata Drafting, & BYOK AI Thumbnail Generator (`1280x720` JPEG `< 2 MB`)
- [x] **Module 5:** Ecamm-parity Multi-Window SwiftUI Workspace, Keyboard Shortcuts, Window Layouts, and StoreKit 2 Paywall (`$7.99/mo`, 7-day trial)
