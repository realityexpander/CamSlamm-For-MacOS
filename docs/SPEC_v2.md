# CamSlamm — Product & Technical Specification (v2 — Historical)

> **Status:** **Superseded by [`docs/SPEC_v3.md`](SPEC_v3.md)** (which reflects all changes shipped through Build 42).
> **Supersedes:** `Native_macOS_Video_Recorder_&_Auto-YouTube_Uploade...-mdlkf6.pdf` (v1)
> **Updated:** December 2026

## 1. Product Overview & Business Model

- **App Name:** **CamSlamm**
- **Placeholder Bundle ID / StoreKit Product ID:** `com.camslamm.app` / `com.camslamm.app.pro.monthly` *(update reverse-DNS prefix to match your owned domain before creating App Store Connect & Google Cloud entries)*.
- **Goal:** Lightweight, native macOS replacement for Ecamm Live focused exclusively on multi-input video recording, real-time scene switching, overlays, optional on-device transcription for metadata drafting, AI thumbnail generation, and **manual-trigger YouTube uploading** from a local queue — **with no built-in video editing**.
- **100% Local Processing (Zero Backend Servers):** Capture, GPU compositing, encoding, OAuth token handling, transcription, thumbnail resizing, and resumable YouTube uploads run directly on-device.
- **Target OS:** macOS 14.0 (Sonoma) or newer, using `#available(macOS 26.0, *)` enhancements where beneficial.
- **Distribution:** Mac App Store (App Sandbox, strictly **4 entitlements**).
- **Monetization:** `$7.99/month` auto-renewable subscription via StoreKit 2 with a **7-day free introductory trial**, then a **hard paywall**.
  - Under the Apple Small Business Program (15% commission), revenue is `~$6.80/month` per active subscriber.
  - **Lapsed-subscriber policy:** Recording, YouTube uploads, and AI generation require an active trial or subscription; lapsed users retain **read-only access** to their local recordings library and "Reveal in Finder" so their files are never locked away.
  - **Paywall compliance:** Includes a **Restore Purchases** button (`AppStore.sync()`), clear trial/renewal terms, and links to Privacy Policy and Terms of Use.
- **AI Cost Strategy:** Bring Your Own Key (**BYOK**) for Gemini / OpenAI stored locally in the macOS Keychain, keeping marginal AI and server cost per subscriber at **`$0.00`**.

---

## 2. System Architecture Overview

```mermaid
flowchart LR
    subgraph Capture["Capture Layer (AVFoundation & ScreenCaptureKit)"]
        CAM["Webcams (N x AVCaptureSession, 32BGRA)"]
        MIC["USB Mics (N x AVCaptureSession AudioDataOutput)"]
        SCK["Screen & System Audio (SCContentSharingPicker)"]
        VID["Video Layers (AVPlayer + AVPlayerItemVideoOutput)"]
        IMG["Image/Text Overlays (Cached CIImage)"]
    end

    subgraph Sync["Real-Time Engine (Master Host Clock)"]
        RING["Lock-Free Audio Ring Buffers + Drift Resampler"]
        MIX["Audio Mixer (Gain, Mute, Feedback Warning, Optional Monitor)"]
        COMP["GPU Compositor (Core Image + Metal, CVPixelBufferPool)"]
    end

    subgraph Output["Local Recording"]
        ENC["AVAssetWriter (Fragmented .mov, H.264 / HEVC + AAC 48kHz)"]
    end

    subgraph Queue["Post-Recording Upload Queue (Persistent JSON)"]
        REC["Saved Recording Item"]
        STT["Optional On-Device Speech (SpeechAnalyzer / SFSpeechRecognizer)"]
        DRAFT["Optional BYOK Draft (Title, Desc, Tags, Thumbnail Prompt)"]
        THUMB["BYOK AI Thumbnail (Gemini / OpenAI -> 1280x720 JPEG <2MB)"]
    end

    subgraph YT["YouTube Data API v3"]
        AUTH["OAuth 2.0 + PKCE (Custom URI Scheme, Keychain per Profile)"]
        UP["Resumable Upload (URLSession.uploadTask fromFile)"]
        SET["thumbnails.set (50 units)"]
    end

    CAM --> COMP
    SCK --> COMP
    VID --> COMP
    IMG --> COMP
    MIC --> RING
    SCK --> RING
    VID --> RING
    RING --> MIX
    COMP --> ENC
    MIX --> ENC
    ENC --> REC
    REC --> STT
    STT --> DRAFT
    DRAFT --> THUMB
    REC --> UP
    THUMB --> SET
    AUTH --> UP
    AUTH --> SET
```

---

## 3. Core Functional Requirements

### A. Video & Audio Capture

- **Multiple Camera Inputs:** Separate `AVCaptureSession` per built-in or external USB webcam outputting `kCVPixelFormatType_32BGRA`.
- **Multiple Audio Inputs *(v2 fix)*:** `AVAudioEngine` binds to only one input device at a time. To capture multiple USB microphones simultaneously **without** requiring users to configure a macOS Aggregate Device in Audio MIDI Setup:
  - Run one `AVCaptureSession` + `AVCaptureAudioDataOutput` per selected microphone/audio interface.
  - Stamp every audio buffer against `CMClockGetHostTimeClock()` and push into a per-device lock-free ring buffer.
  - Apply gentle drift-compensating resampling (e.g., `AVAudioConverter` / dynamic rate ratio capped within `±0.5%`) when mixing USB mics alongside `ScreenCaptureKit` system audio and unmuted video-layer audio.
  - Use `AVAudioEngine` only if live headphone monitoring is enabled (routing mixed output to the selected output device).
- **Desktop & Call Capture (Zoom / Google Meet):** `ScreenCaptureKit` + sandbox-compliant `SCContentSharingPicker` (single window or single display + internal system audio, no virtual audio drivers).
  - **Relaunch persistence note:** `SCContentFilter` is not `Codable` across launches. When reopening a scene containing a `screenShare` layer, display a non-blocking "Select Window or Display" placeholder on canvas until the user re-picks via `SCContentSharingPicker`.
- **Feedback / Echo Warning Heuristic:** On the Sound Levels window, display the warning icon (⚠️) when system audio capture is active *and* an unmuted microphone's RMS envelope correlates with the system audio envelope above threshold (e.g., cross-correlation `> 0.65` with 20–250 ms lag for `> 1.5 s`), or when user enables headphone-less monitoring.
- **Real-Time Scene Switching:** Instant, zero-drop cuts (plus optional cross-dissolve) via GPU-accelerated compositing (`Core Image` + `Metal` + `CVPixelBufferPool`) targeting 1080p60 or 4K30.
- **Crash-Safe Direct Hardware Encoding:**
  - Default container: **Fragmented `.mov`** (`AVAssetWriter` with `movieFragmentInterval = CMTime(seconds: 2, preferredTimescale: 600)`) so power loss or app crashes leave a playable, YouTube-native file.
  - Codec options: **H.264** (default, max compatibility) or **HEVC** (optional smaller files) on Apple Silicon hardware encoders.
  - Color space: Rec. 709 (`AVVideoColorPropertiesKey`).
  - Audio output: AAC-LC, 48 kHz, stereo, 192 kbps (configurable up to 256 kbps).
  - Bitrate targets: ~12–18 Mbps (1080p60 H.264) / ~30–40 Mbps (4K30 H.264); ~25% lower for HEVC.
  - Also support optional `.mp4` setting in Preferences for users who specifically need `.mp4`.

### B. Overlays, Media Playback, Camera Effects & Transitions

- **Primary Source Mode per Scene:** `Blank`, `Camera`, `Screen Share`, or `Video File`. (`Blank` builds a scene purely from overlays.)
- **Supported Layer Types:**
  - Cameras (built-in and external USB webcams; supports Split Screen and PiP)
  - Screen Share (`ScreenCaptureKit` display or window)
  - Image Overlays (PNG/JPEG/WebP with alpha decoded once via `CIImage(contentsOf:)` and cached; **animated GIFs** decoded frame-by-frame via `ImageIO` `CGImageSource` with per-frame durations in the render loop)
  - Video Playback Layers (`.mp4`/`.mov`/ProRes 4444 alpha via `AVPlayer` + `AVPlayerItemVideoOutput` configured with `kCVPixelFormatType_32BGRA`)
  - Text / Lower-Third Overlays (configurable font, size, text/background colors, padding, corner radius, alignment)
- **Show in All Scenes (Global Overlays):** `Profile.globalLayers` stores overlays (e.g., channel logos, watermarks, persistent lower-thirds) that render across every scene alongside the active scene's `layers`.
- **Video Playback Controls:** `autoPlay`, `loop`, `hideOnFinish`, `resetOnShow`, and `isMuted` flags (audio mixed through the master audio mixer when unmuted).
- **Layer Visibility, Styling & Transitions:**
  - Per-layer `isVisible` ("eyeball") toggle, `opacity`, `zIndex`, `cornerRadius`, `rotationDegrees`, optional `borderWidth` + `borderColorHex`.
  - Enter & exit transitions: `none`, `fade`, `slide(edge:)`, and `slideAndFade(edge:)` with configurable `duration` and `easing` (`linear`, `easeIn`, `easeOut`, `easeInOut`).
  - Driven inside the GPU render loop via lightweight `LayerAnimationState` (`CIColorMatrix` alpha, `CGAffineTransform` translation/rotation).
  - Canvas ergonomics: drag/resize handles, snap alignment guides, and Shift-arrow nudging.
- **Per-Camera Effects:** Zoom (`1.0x–4.0x`), crop insets, horizontal mirror, and framing offset (`panX`/`panY`) stored in `CameraEffectConfig` keyed by `deviceID`.
- **Preview Mode / Publish:** Maintain dual state (`liveSceneID` vs. `stagedSceneSnapshot`). When Preview Mode is enabled, edits affect only the staged copy rendered in the preview view until the user presses **Publish (`↵`)**, committing the staged state live.
- **Explicitly Out of Scope:** Live streaming (RTMP), Interview Mode guests, transparent HTML web widgets, 3D perspective, Scene folders/auto-cycling, Sound Effects, and Comments.

### C. Per-YouTube-Channel Profiles & OAuth (4-Entitlement Sandbox)

- Each `Profile` maps to one YouTube channel (including Brand Accounts) and stores:
  - Scenes, canvas resolution/codec, output folder security-scoped bookmark, and camera effect overrides.
  - Isolated Google OAuth 2.0 tokens (`access_token`, `refresh_token`, `expiresAt`) in macOS Keychain keyed by `profile.id`.
  - Default upload settings (`privacyStatus`: Private / Unlisted / Public, `categoryID`, `descriptionFooter`, `tags`).
  - Per-channel `ThumbnailTemplate` and optional transcription/metadata-drafting preferences.
- **OAuth 2.0 Flow *(v2 sandbox fix)*:**
  - Keep the 4 sandbox entitlements (no `com.apple.security.network.server`).
  - Create an **iOS OAuth 2.0 Client ID** in Google Cloud Console (supports reversed client ID custom URI scheme redirect without a local HTTP server).
  - Use `ASWebAuthenticationSession` with **PKCE (`S256`)** and redirect URI `com.googleusercontent.apps.<CLIENT_ID>:/oauth2redirect`.
  - Register `com.googleusercontent.apps.<CLIENT_ID>` in `Info.plist` under `CFBundleURLTypes`.
  - Immediately after token exchange, call `GET /youtube/v3/channels?part=snippet&mine=true` to retrieve and store `channelID` and `channelTitle` (handles Brand Accounts cleanly — warn if that `channelID` is already attached to another profile).
  - Scopes: `https://www.googleapis.com/auth/youtube.upload` and `https://www.googleapis.com/auth/youtube.readonly`.
  - Note: Always validate the OAuth `state` parameter on callback to mitigate custom-scheme hijacking.

### D. Manual-Trigger Upload Queue & Resilience

- **No Automatic Uploads on Stop:** Stopping a recording finalizes the fragmented `.mov` on disk and creates a persistent `UploadQueueItem` (status: `.draft`) referencing the file via a security-scoped bookmark (or relative path within the profile's bookmarked output folder) and the target `profile.id`.
- **Upload Queue Window / Inspector:**
  - Lists recorded items with status badges: `Draft`, `Transcribing`, `Generating Thumbnail`, `Queued`, `Uploading (progress %)`, `Waiting for Quota`, `Uploaded`, `Failed`.
  - Editable fields per item: **Title**, **Description** (pre-populated with profile footer), **Tags**, **Privacy Status** (defaults to profile setting; *explicitly* sent on every upload so tests are never accidentally public), **Category ID**, and **Thumbnail** preview/regenerate/replace.
  - Primary action button: **Upload to YouTube** (plus Retry, Reveal in Finder, Open in YouTube Studio, Delete from Queue without deleting file).
- **Resumable Upload Engine:**
  - Uses YouTube Data API v3 Resumable Uploads (`POST /upload/youtube/v3/videos?uploadType=resumable&part=snippet,status` followed by `URLSession.uploadTask(with:fromFile:)` or chunked resume via `Content-Range`).
  - Persists the resumable `uploadSessionURI` and `bytesUploaded` in `UploadQueueItem` so uploads survive network drops and app restarts (query byte offset with `PUT` + `Content-Range: bytes */TOTAL`).
  - **Quota Handling:** Explicitly catch HTTP `403` with reason `quotaExceeded` (transition item to `.waitingForQuota`, schedule optional reminder/retry after next **midnight Pacific Time**). Distinguish `uploadLimitExceeded` (per-channel daily limit).
  - **Persistence:** Atomic JSON writes to `~/Library/Application Support/CamSlamm/upload_queue.json` inside the app sandbox container.

### E. Optional On-Device Transcription & Automated AI Thumbnails (BYOK)

- **Optional On-Device Apple Speech Transcription:**
  - User-triggered button ("Transcribe & Draft Metadata") inside the Upload Queue item (or optional post-stop background toggle per profile, disabled by default).
  - Protocol `TranscriptionService` with dual OS paths to preserve **macOS 14.0** minimum target while leveraging **macOS 26**:
    - **macOS 26.0+:** `SpeechAnalyzer` + `SpeechTranscriber` + `AssetInventory` (fully on-device, system-managed assets, optimized for long-form recorded audio files).
    - **macOS 14.0–25.x:** `SFSpeechRecognizer` with `requiresOnDeviceRecognition = true` (no cloud fallback; requires `NSSpeechRecognitionUsageDescription` + `requestAuthorization`).
  - Extract audio track locally (`AVAssetReader` / `AVAudioFile`) and cache transcript text on the `UploadQueueItem`.
  - **Metadata Drafting (BYOK, optional):** Send the truncated transcript (or summary chunks for long recordings) to the user's configured Gemini or OpenAI text endpoint with a strict JSON schema prompt returning `{ title, description, tags, thumbnailConcept }`. User reviews and edits before uploading.
- **Template-Driven AI Thumbnail Generation (BYOK):**
  - Each profile stores `ThumbnailTemplate`: `isEnabled`, `provider` (Gemini or OpenAI), `stylePrompt`, optional `referenceImageBookmark`, `maxTextWords`, and `captureFrameFromCamera` (optionally grab a clean camera frame at recording start or chosen timestamp from the recorded file).
  - Topic input comes from the **Upload Queue item's Title / Thumbnail Concept** (typed manually or drafted from the transcript).
  - Providers:
    - **Gemini API:** `generateContent` with `IMAGE` modality and `16:9` aspect ratio (supports inline reference image + clean frame).
    - **OpenAI Image API:** image generation / edits endpoint (`1536x1024` or `16:9`-compatible crop to 1280×720).
  - Post-processing: Resize & center-crop via Core Image to **`1280×720` JPEG (`< 2 MB`)**; attach after video upload completes via `POST /upload/youtube/v3/thumbnails/set?videoId=<ID>`.

---

## 4. Window UI Layout (Ecamm-Parity Workspace)

Multi-window macOS workspace (`WindowGroup` + auxiliary `Window` scenes) so panels float across displays or dock around the canvas. Save/restore layouts via **Window → Window Layout → New Window Layout**.

### Main Window
- **Top Left:** Active **Scene Selector** dropdown.
- **Top Center:** Primary **Source Mode** segmented control — `Blank`, `Camera`, `Screen Share`, `Video File`.
- **Top Right:** Panel toggle buttons matching Ecamm's toolbar order — **Sound Levels**, **Overlays**, **Camera Switcher**, **Camera Effects**, **Upload Queue**, and **Preferences**.
- **Center:** 16:9 live composited preview canvas (with Preview Mode split/indicator when active), drag/resize handles, snap guides, and Shift-arrow nudging.
- **Bottom Bar:** **Record / Pause** controls, recording timer, active **YouTube Profile** indicator, pending Upload Queue count badge, and **Preview Mode / Publish** buttons.

### Auxiliary Floating Windows
- **Scenes Window:** Ordered scene list with lock toggle and search bar.
- **Overlays Window:** Two-section layer stack (**SHOW IN ALL SCENES** for `Profile.globalLayers` and **SHOW IN CURRENT SCENE** for `Scene.layers`) with eyeball (`isVisible`), drag reorder (`zIndex`), opacity, border, rotation, video playback flags, and fade/slide transition + easing controls.
- **Sound Levels Window:** Live dB meters (green/yellow/red), gain sliders, multi-USB mic selectors (toggle multiple active simultaneously), `ScreenCaptureKit` system audio app selector + meter, mute toggle, optional headphone monitor toggle, and feedback/echo warning icon (⚠️).
- **Camera Switcher Window:** Live thumbnail grid of connected webcams for quick switching and split-screen selection.
- **Camera Effects Window:** Per-camera zoom, crop, mirror, and framing offset controls.
- **Upload Queue Window:** Local recordings list, status/progress, optional **Transcribe & Draft Metadata** button, Title/Description/Tags/Privacy/Category editors, AI Thumbnail generator/previewer, and **Upload to YouTube** button.

### Workspace Behavior
- **Window → Window Layout → New Window Layout** saves/restores window frames (relative to display identifiers).
- **Window → Move All Windows To** for multi-monitor setups.
- **Hide Window Chrome:** Hold `fn` to temporarily hide Main Window overlay controls (note in Preferences/Help if macOS's `System Settings → Keyboard → Press 🌐 key` is bound to Emoji/Dictation), plus a menu fallback toggle **`⌃⌥H`**.

---

## 5. Keyboard Shortcuts (Ecamm-Parity Hot Keys, Conflicts Resolved)

Implemented via SwiftUI `.commands { }` plus a local key-event monitor (`NSEvent.addLocalMonitorForEvents(matching: .keyDown)`) for unmodified keys.
- **Focus guard:** Ignore unmodified keys (`1–9`, `SPACE`, `↵`) whenever `NSApp.keyWindow?.firstResponder` is any text input (`NSText`, `NSTextView`, `NSTextField`), slider, search field, or popover, or whenever a modal sheet / Preferences / Upload Queue window is key.
- Replace macOS default **File → Save** via `CommandGroup(replacing: .saveItem)` so `⌘S` cleanly triggers **Screen Share Mode**.

### App / Recording Menu
| Action | Shortcut |
|---|---|
| Start / Stop Recording | `⌥⇧⌘N` |
| Pause / Resume Recording | `⌘P` |
| Enter or Leave Preview Mode | `⌘↵` |
| Publish Preview Mode | `↵` |
| Save Still Photo Frame | `⇧⌘G` |
| Open Upload Queue Window | `⇧⌘U` |
| Preferences | `⌘,` |
| Hide App / Hide Others / Quit | `⌘H` / `⌥⌘H` / `⌘Q` |

### Edit Menu
| Action | Shortcut |
|---|---|
| Undo / Redo | `⌘Z` / `⇧⌘Z` |
| Cut / Copy / Paste | `⌘X` / `⌘C` / `⌘V` |
| Paste and Match Style | `⌥⇧⌘V` |
| Paste as Overlay | `⇧⌘V` |
| Paste Overlay Settings | `⌥⌘V` |
| Paste Overlay Text Style | `⌃⇧⌘V` |
| Select All | `⌘A` |
| Search Active Window (Scenes / Overlays / Queue) | `⌘F` |
| Overlay Bigger / Smaller *(v2 conflict fix)* | `⇧⌘=` / `⌘-` |

### Scene Menu
| Action | Shortcut |
|---|---|
| New Empty Scene | `⌘B` |
| Duplicate Current Scene | `⌘D` |
| Lock / Unlock Current Scene | `⇧⌘L` |
| Previous Scene | `⌘←` |
| Next Scene | `⌘→` |
| Last Used Scene | `⌘⌫` |

### Source Menu
| Action | Shortcut |
|---|---|
| Blank Mode | `⇧⌘B` |
| Camera Mode | `⌘L` |
| Screen Share Mode | `⌘S` |
| Video File → Choose File | `⌘O` |
| Video File → Play Most Recent Video | `⌘R` |
| Video File → Resume Last Video | `⌥⌘R` |
| Video File → Play / Pause | `SPACE` |

### Camera, Mic, Overlays & Window Menus
| Action | Shortcut |
|---|---|
| Show Camera Switcher Window | `⇧⌘;` |
| Switch Camera (1–9) | `1–9` (no modifier) |
| Select All Cameras (Split Screen) | `⌥⌘A` |
| Add / Remove Camera in Split Screen | `⇧` + `1–9` |
| Mute Primary Microphone | `⇧⌘M` |
| Show Overlays Window | `⌘]` |
| Show Sound Levels Window *(kept Ecamm-parity)* | `⌘=` |
| Show Picture-in-Picture | `⇧⌘P` |
| Video Monitor | `⇧⌘E` |
| Minimize Window | `⌘M` |
| Hide Window Controls (Hold / Toggle Fallback) | Hold `fn` / `⌃⌥H` |

---

## 6. Technical Stack, Sandbox Entitlements & `Info.plist`

### App Sandbox Entitlements (Strictly 4)
1. `com.apple.security.network.client` — YouTube API v3, Google OAuth, Gemini / OpenAI APIs
2. `com.apple.security.device.camera` — Webcams
3. `com.apple.security.device.audio-input` — Microphones / audio interfaces
4. `com.apple.security.files.user-selected.read-write` — Output folder, media overlays, reference images

### Required `Info.plist` Keys
- `NSCameraUsageDescription` — "CamSlamm uses your connected cameras to record video scenes and capture thumbnail frames."
- `NSMicrophoneUsageDescription` — "CamSlamm captures audio from your selected microphones to mix into recordings."
- `NSSpeechRecognitionUsageDescription` — "CamSlamm uses on-device speech recognition to optionally draft YouTube titles, descriptions, and thumbnail prompts." *(required even with `requiresOnDeviceRecognition = true`)*
- `CFBundleURLTypes` — Register reversed Google OAuth client ID scheme `com.googleusercontent.apps.<CLIENT_ID>`.

### Local Persistence Layout (inside App Sandbox Container)
- `~/Library/Application Support/CamSlamm/profiles.json` — Profiles, scenes, overlays, camera effects, window layouts
- `~/Library/Application Support/CamSlamm/upload_queue.json` — Persistent `UploadQueueItem` array + resumable session URIs
- `~/Library/Application Support/CamSlamm/thumbnails/` — Cached generated 1280×720 JPEG thumbnails
- macOS Keychain (`kSecAttrService = com.camslamm.app`):
  - Per-profile OAuth tokens keyed by `profile.id`
  - BYOK API keys (`gemini_api_key`, `openai_api_key`)

---

## 7. Updated Swift Data Models (v2)

```swift
import Foundation
import CoreGraphics

// MARK: - Profile & Output Settings

struct Profile: Identifiable, Codable, Sendable {
    var id: UUID = UUID()
    var name: String
    var resolution: VideoResolution = .fhd1080p60
    var codec: VideoCodec = .h264
    var container: RecordingContainer = .movFragmented
    var scenes: [Scene] = []
    var globalLayers: [VideoLayer] = [] // "Show in All Scenes" overlays
    var cameraEffects: [String: CameraEffectConfig] = [:] // Keyed by AVCaptureDevice.uniqueID
    var outputFolderBookmark: Data?
    var youtubeChannel: YouTubeChannelConfig?
    var autoTranscribeAfterRecording: Bool = false
}

enum VideoResolution: String, Codable, CaseIterable, Sendable {
    case fhd1080p60 = "1080p60"
    case uhd4K30 = "4K30"
}

enum VideoCodec: String, Codable, CaseIterable, Sendable {
    case h264 = "H.264"
    case hevc = "HEVC"
}

enum RecordingContainer: String, Codable, CaseIterable, Sendable {
    case movFragmented = "mov" // Crash-safe default
    case mp4 = "mp4"
}

// MARK: - Scene, Preview & Audio Mix

enum SceneSourceMode: String, Codable, CaseIterable, Sendable {
    case blank
    case camera
    case screenShare
    case videoFile
}

struct Scene: Identifiable, Codable, Sendable {
    var id: UUID = UUID()
    var name: String
    var isLocked: Bool = false
    var sourceMode: SceneSourceMode = .camera
    var primaryCameraDeviceIDs: [String] = [] // Supports single or split-screen cameras
    var primaryVideoBookmark: Data?
    var layers: [VideoLayer] = []
    var audioMix: [AudioSourceMixConfig] = []
    var includeSystemAudio: Bool = false
    var systemAudioGain: Float = 1.0
}

struct AudioSourceMixConfig: Identifiable, Codable, Hashable, Sendable {
    var id: String // AVCaptureDevice.uniqueID
    var gain: Float = 1.0 // 0.0 ... 2.0 (linear)
    var isMuted: Bool = false
}

struct CameraEffectConfig: Codable, Hashable, Sendable {
    var zoom: CGFloat = 1.0          // 1.0 ... 4.0
    var panX: CGFloat = 0.0          // -1.0 ... 1.0
    var panY: CGFloat = 0.0          // -1.0 ... 1.0
    var cropTop: CGFloat = 0.0       // 0.0 ... 0.45
    var cropBottom: CGFloat = 0.0
    var cropLeft: CGFloat = 0.0
    var cropRight: CGFloat = 0.0
    var isMirrored: Bool = false
}

// MARK: - Layers, Styling & Transitions

struct VideoLayer: Identifiable, Codable, Sendable {
    var id: UUID = UUID()
    var name: String = "Layer"
    var sourceType: SourceType
    var frame: CGRect                 // Normalized (0.0 ... 1.0)
    var zIndex: Int
    var isVisible: Bool = true
    var opacity: CGFloat = 1.0
    var cornerRadius: CGFloat = 0.0
    var rotationDegrees: CGFloat = 0.0
    var borderWidth: CGFloat = 0.0
    var borderColorHex: String? = nil
    var enterTransition: LayerTransition = .fade(duration: 0.25, easing: .easeOut)
    var exitTransition: LayerTransition = .fade(duration: 0.25, easing: .easeIn)
}

enum SourceType: Codable, Hashable, Sendable {
    case camera(deviceID: String)
    case screenShare(displayHint: String?) // SCContentFilter re-selected on relaunch
    case image(bookmark: Data)
    case video(bookmark: Data, options: VideoPlaybackOptions)
    case text(content: String, style: TextOverlayStyle)
}

struct VideoPlaybackOptions: Codable, Hashable, Sendable {
    var autoPlay: Bool = true
    var loop: Bool = false
    var hideOnFinish: Bool = true
    var resetOnShow: Bool = true
    var isMuted: Bool = false
}

enum TextAlignmentOption: String, Codable, CaseIterable, Sendable {
    case leading, center, trailing
}

struct TextOverlayStyle: Codable, Hashable, Sendable {
    var fontName: String = "HelveticaNeue-Bold"
    var fontSize: CGFloat = 48
    var textColorHex: String = "#FFFFFF"
    var backgroundColorHex: String? = "#000000AA"
    var horizontalPadding: CGFloat = 20
    var verticalPadding: CGFloat = 10
    var alignment: TextAlignmentOption = .leading
    var isLowerThird: Bool = false
}

enum TransitionEasing: String, Codable, CaseIterable, Sendable {
    case linear, easeIn, easeOut, easeInOut
}

enum SlideEdge: String, Codable, CaseIterable, Sendable {
    case left, right, top, bottom
}

enum LayerTransition: Codable, Hashable, Sendable {
    case none
    case fade(duration: TimeInterval, easing: TransitionEasing = .easeOut)
    case slide(edge: SlideEdge, duration: TimeInterval, easing: TransitionEasing = .easeOut)
    case slideAndFade(edge: SlideEdge, duration: TimeInterval, easing: TransitionEasing = .easeOut)
}

// MARK: - YouTube Profile & Thumbnail Template

struct YouTubeChannelConfig: Codable, Sendable {
    var channelID: String
    var channelTitle: String
    var defaultPrivacyStatus: YouTubePrivacyStatus = .private
    var defaultCategoryID: String = "22" // People & Blogs
    var defaultDescriptionFooter: String = ""
    var defaultTags: [String] = []
    var thumbnailTemplate: ThumbnailTemplate?
}

enum YouTubePrivacyStatus: String, Codable, CaseIterable, Sendable {
    case `private` = "private"
    case unlisted = "unlisted"
    case `public` = "public"
}

struct ThumbnailTemplate: Codable, Sendable {
    var isEnabled: Bool = true
    var provider: AIImageProvider = .gemini
    var stylePrompt: String = ""
    var referenceImageBookmark: Data?
    var captureFrameFromCamera: Bool = true
    var maxTextWords: Int = 4
}

enum AIImageProvider: String, Codable, CaseIterable, Sendable {
    case gemini = "Gemini"
    case openAI = "ChatGPT"
}

// MARK: - Persistent Upload Queue

enum UploadItemStatus: String, Codable, Sendable {
    case draft
    case transcribing
    case generatingThumbnail
    case queued
    case uploading
    case waitingForQuota
    case uploaded
    case failed
}

struct UploadQueueItem: Identifiable, Codable, Sendable {
    var id: UUID = UUID()
    var profileID: UUID
    var createdAt: Date = Date()
    var videoFileBookmark: Data
    var durationSeconds: TimeInterval
    var fileSizeBytes: Int64

    // Editable YouTube metadata
    var title: String
    var description: String
    var tags: [String]
    var privacyStatus: YouTubePrivacyStatus
    var categoryID: String

    // Optional transcription & AI thumbnail state
    var transcript: String?
    var thumbnailPromptConcept: String?
    var localThumbnailFilename: String? // Stored under Application Support/CamSlamm/thumbnails/
    var cameraFrameFilename: String?

    // Upload lifecycle & resumable state
    var status: UploadItemStatus = .draft
    var resumableSessionURI: String?
    var bytesUploaded: Int64 = 0
    var uploadedVideoID: String?
    var thumbnailAttached: Bool = false
    var lastError: String?
    var nextRetryAfter: Date?
}
```

### Balanced Security-Scoped Bookmark Helper *(v2 fix)*

```swift
import Foundation

enum BookmarkHelper {
    static func createBookmark(for url: URL) throws -> Data {
        try url.bookmarkData(
            options: .withSecurityScope,
            includingResourceValuesForKeys: nil,
            relativeTo: nil
        )
    }

    /// Resolves a bookmark, scopes access strictly for the duration of `operation`,
    /// always balances `stopAccessingSecurityScopedResource()`, and returns refreshed data if stale.
    static func withResolvedBookmark<T>(
        _ data: Data,
        perform operation: (URL) throws -> T
    ) throws -> (value: T, refreshedBookmark: Data?) {
        var isStale = false
        let url = try URL(
            resolvingBookmarkData: data,
            options: .withSecurityScope,
            relativeTo: nil,
            bookmarkDataIsStale: &isStale
        )
        let started = url.startAccessingSecurityScopedResource()
        defer {
            if started {
                url.stopAccessingSecurityScopedResource()
            }
        }
        let value = try operation(url)
        let refreshed = isStale ? try? createBookmark(for: url) : nil
        return (value, refreshed)
    }
}
```

---

## 8. CI/CD Build & Signing Setup (No Local Xcode Required)

- **Build Tooling:** Plain-text `project.yml` for **XcodeGen**, generating `CamSlamm.xcodeproj` dynamically in CI.
- **Runner:** GitHub Actions `macos-26` (arm64, Xcode 26.6 default as of Dec 2026).
- **Concurrency:** Target Swift 6 language mode (or Swift 5 mode with strict concurrency checking enabled) from Module 0 so audio/video threads remain race-free.
- **Required GitHub Actions Secrets:**
  - `MAC_CERT_P12_BASE64` — Mac App Store distribution `.p12`
  - `MAC_CERT_PASSWORD` — `.p12` password
  - `PROVISIONING_PROFILE_BASE64` — Mac App Store `.provisionprofile`
  - `ASC_KEY_ID`, `ASC_ISSUER_ID`, `ASC_KEY_P8_BASE64` — App Store Connect API key
  - `APPLE_TEAM_ID` — 10-character Apple Developer Team ID
  - `GOOGLE_OAUTH_CLIENT_ID` — injected into `Info.plist` / build config at CI time

---

## 9. Commercial Launch Checklist & Verified API Rules (Dec 2026)

1. **Apple Developer Program ($99/year):**
   - Register Bundle ID (`com.camslamm.app` or final domain).
   - Create `com.camslamm.app.pro.monthly` (`$7.99/mo`) with a **7-day free introductory offer**.
   - Enroll in the **Apple Small Business Program** (15% fee).
2. **Paywall Compliance:** Restore Purchases (`AppStore.sync()`), clear trial & auto-renewal disclosure, Privacy Policy URL, Terms of Use URL.
3. **Google Cloud Console:**
   - Enable **YouTube Data API v3**.
   - Create an **iOS OAuth 2.0 client** (for reversed client ID custom URI scheme + PKCE without needing `com.apple.security.network.server`).
   - Submit **Google OAuth Verification** (`youtube.upload`, `youtube.readonly`) with demo video & privacy policy URL.
4. **YouTube Data API v3 Rules (Verified Dec 2026):**
   - **Granular Quotas (since June 1, 2026):**
     - `videos.insert`: **1 unit** in its own dedicated bucket of **100 calls/day** per project.
     - `search.list`: **100 calls/day** dedicated bucket.
     - All other methods (incl. `thumbnails.set` at **50 units**): shared **10,000 units/day** pool.
     - All buckets reset at **midnight Pacific Time**.
   - **Unverified Project Policy (updated Nov 2, 2026):** Uploads from unverified API projects are **no longer restricted to Private**. *(Important: omitting `status.privacyStatus` defaults to `public`, so CamSlamm must always send `status.privacyStatus` explicitly.)* API Compliance Audit is still required for quota increases above defaults.

---

## 10. Implementation Roadmap (Modules 0–5)

> **Reminder:** Before starting each module, set your AI effort level to match the module's target below.

- [x] **Module 0 — Repository Scaffold & CI** *(AI Effort: **Low**)*
  - `project.yml` (XcodeGen), `CamSlamm.entitlements` (4 capabilities), `Info.plist` (camera/mic/speech usage + URL scheme), core v2 models, `BookmarkHelper`, Keychain wrapper, JSON store, and `.github/workflows/release.yml` (`macos-26`).
  - *Done when:* `xcodegen generate` + CI archive/type-check succeeds on `macos-26`.
- [x] **Module 1 — Capture & Multi-Mic Sync** *(AI Effort: **High**)*
  - Per-camera `AVCaptureSession` manager (`32BGRA`), per-USB-mic `AVCaptureAudioDataOutput` manager, host-time-synced lock-free ring buffer + drift resampler, echo/feedback detector, `ScreenCaptureKit` + `SCContentSharingPicker` manager, image/animated GIF/video layer loaders.
- [x] **Module 2 — GPU Compositor & Crash-Safe Recorder** *(AI Effort: **High**)*
  - 60fps `Core Image` + `Metal` scene compositor (`CVPixelBufferPool`, `LayerAnimationState`, border/rotation/easing, camera zoom/crop/mirror, global `globalLayers` + scene `layers`, Preview Mode dual-state).
  - `AVAssetWriter` recording engine outputting fragmented `.mov` (H.264 / HEVC + AAC 48kHz) + automatic `UploadQueueItem` draft creation on stop.
- [x] **Module 3 — OAuth, Upload Queue & YouTube Resumable Uploader** *(AI Effort: **Medium**)*
  - `ASWebAuthenticationSession` + PKCE custom URI OAuth + `channels.list(mine: true)` Brand Account check + per-profile Keychain storage.
  - Persistent `UploadQueueStore`, resumable `URLSession` uploader with byte-offset recovery, explicit `status.privacyStatus`, HTTP 403 `quotaExceeded` pause/retry state.
- [x] **Module 4 — On-Device Transcription & AI Thumbnails (BYOK)** *(AI Effort: **Medium**)*
  - `TranscriptionService` (`SpeechAnalyzer` on macOS 26+, `SFSpeechRecognizer` on macOS 14–25).
  - BYOK metadata drafting (Title, Description, Tags, Thumbnail Concept).
  - Gemini / OpenAI image generation + Core Image `1280×720` JPEG (`< 2 MB`) + `thumbnails.set` uploader.
- [x] **Module 5 — Multi-Window SwiftUI Workspace & StoreKit 2 Paywall** *(AI Effort: **Medium**)*
  - Ecamm-parity Main Window + floating Scenes, Overlays (**SHOW IN ALL SCENES** + **SHOW IN CURRENT SCENE**), Sound Levels, Camera Switcher, Camera Effects, Upload Queue, and Preferences windows.
  - Window Layout save/restore, `Move All Windows To`, `fn` / `⌃⌥H` chrome hiding, full menu + unmodified hotkey monitor with focus guard & `CommandGroup(replacing: .saveItem)`.
  - StoreKit 2 `SubscriptionManager` (`7-day free trial` + hard paywall with read-only local library access).
