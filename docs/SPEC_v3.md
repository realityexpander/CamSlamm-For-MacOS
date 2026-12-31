# CamSlamm — Product & Technical Specification (v3)

> **⚠️ Superseded:** This document has been superseded by [**`docs/SPEC_v4.md`**](SPEC_v4.md) (covering through Build 51, `v0.1.1`). Please refer to `SPEC_v4.md` as the current canonical specification.
> **Original Status:** Implemented through Build 42 (`v0.1.1`).
> **Updated:** December 30, 2026

---

## 1. Product Overview & Business Model

- **App Name:** **CamSlamm**
- **Bundle ID / StoreKit Product ID:** `com.camslamm.app` / `com.camslamm.app.pro.monthly`
- **Goal:** Lightweight, native macOS replacement for Ecamm Live focused on multi-input video recording, real-time scene switching & transitions, rich compositing overlays, green screen chroma keying, hardware & software echo cancellation, sound effects, optional on-device transcription for metadata drafting, AI thumbnail generation, and **manual-trigger YouTube uploading** from a local queue — **with no built-in timeline video editor**.
- **100% Local Processing (Zero Backend Servers):** Capture, GPU compositing, chroma keying, echo cancellation, encoding, OAuth token handling, transcription, thumbnail resizing, and resumable YouTube uploads run directly on-device.
- **Target OS:** macOS 14.0 (Sonoma) or newer, using `#available(macOS 26.0, *)` enhancements (such as `SpeechAnalyzer`) where available.
- **Distribution:** Mac App Store (App Sandbox, strictly **4 entitlements**).
- **Monetization:** `\$7.99/month` auto-renewable subscription via StoreKit 2 with a **7-day free introductory trial**, then a **hard paywall**.
  - **Lapsed-subscriber policy:** Recording, YouTube uploads, and AI generation require an active trial or subscription; lapsed users retain **read-only access** to their local recordings library and "Reveal in Finder" so their files are never locked away.
  - **Paywall compliance:** Includes a **Restore Purchases** button (`AppStore.sync()`), clear trial/renewal terms, and links to Privacy Policy and Terms of Use.
- **AI Cost Strategy:** Bring Your Own Key (**BYOK**) for Gemini / OpenAI stored locally in the macOS Keychain, keeping marginal AI and server cost per subscriber at **`\$0.00`**.

---

## 2. System Architecture Overview

```mermaid
flowchart LR
    subgraph Capture["Capture & Media Layer (AVFoundation & ScreenCaptureKit)"]
        CAM["Webcams (N x AVCaptureSession, 32BGRA)"]
        MIC["USB/BT Mics (AVCaptureSession + VoiceProcessingIO / Software AEC)"]
        SCK["Screen & System Audio (SCContentSharingPicker)"]
        SFX["Sound Effects Engine (AVAudioEngine + Trim/Loop/Hotkeys)"]
        VID["Video Layers (AVPlayer + AVPlayerItemVideoOutput)"]
        IMG["Image / GIF / Rich Text / Shape Overlays (Cached CIImage)"]
    end

    subgraph Sync["Real-Time Engine (Master Host Clock)"]
        RING["Lock-Free Audio Ring Buffers + Drift Resampler"]
        MIX["2-Pass Audio Mixer (Far-End Ref AEC, Master Gain/Mute, Limiter, Feedback Warning)"]
        COMP["GPU Compositor (Core Image + Metal, 3D LUT Chroma Key, Transitions, CVPixelBufferPool)"]
    end

    subgraph Output["Local Recording"]
        ENC["AVAssetWriter (Fragmented .mov / .mp4, H.264 / HEVC + AAC 48kHz)"]
    end

    subgraph Queue["Post-Recording Upload Queue (Persistent JSON)"]
        REC["Saved Recording Item (Draft / Discard Guard / Presets)"]
        STT["On-Device Speech (SpeechAnalyzer / SFSpeechRecognizer)"]
        DRAFT["BYOK Metadata Draft (Title, Desc, Tags, Category)"]
        THUMB["BYOK AI Thumbnails (1-5 Variations, Gemini / OpenAI -> 1280x720 JPEG)"]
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
    SFX --> RING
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

### A. Video & Audio Capture, Echo Cancellation & Sound Effects

- **Multiple Camera Inputs:** Separate `AVCaptureSession` per built-in or external USB webcam outputting `kCVPixelFormatType_32BGRA`.
- **Multiple Audio Inputs (Zero Virtual Audio Drivers):**
  - Runs one `AVCaptureSession` + `AVCaptureAudioDataOutput` per selected microphone/audio interface (no macOS Aggregate Device required).
  - Stamps every audio buffer against `CMClockGetHostTimeClock()`, pushes into a per-device lock-free `AudioRingBuffer`, and applies gentle drift-compensating resampling (`AudioDriftResampler`, capped within `±0.5%`).
  - Uses `AVAudioEngine` for live headphone monitoring when enabled and for the Sound Effects playback graph.
- **Per-Microphone Per-Profile Echo Cancellation (AEC):**
  - Stored per microphone per profile in `Profile.microphoneEchoCancellation: [String: Bool]`.
  - **Single wired microphone:** Uses Apple's hardware-accelerated `VoiceProcessingIO` audio unit with live hot-swap and safe fallback.
  - **Bluetooth & Multi-Mic Safe AEC:** Automatically routes to a full-48 kHz Accelerate `vDSP` partitioned block frequency-domain adaptive filter (**`SoftwareEchoCanceller`**, PBFDAF) fed by a 2-pass far-end reference mix (system audio + video layer audio + sound effects) in `AudioMixerEngine` so Bluetooth A2DP quality is preserved and multiple simultaneous microphones never conflict.
  - **Feedback / Echo Warning Heuristic:** Displays a warning banner on the Sound Levels panel with a 1-click **"Enable Echo Cancellation"** button when system audio correlates with an unmuted mic.
- **Sound Effects Engine:**
  - Dedicated **Sound Effects** floating panel with 1-level folders, per-effect Start/Stop trim, volume (`0–100%`), mute, playhead scrubbing, and custom user-definable hotkeys.
  - Global shortcuts: **`⌘.`** stops the most recent sound effect (guarded so it never interferes with modal dialogs) and **`⌘⌥.`** pauses/continues the most recent sound effect.
- **Desktop & Call Capture (Zoom / Google Meet):**
  - `ScreenCaptureKit` + sandbox-compliant `SCContentSharingPicker` supporting both primary scene screen share and per-layer display/window captures plus internal system audio.
- **Output Resolutions & Crash-Safe Hardware Encoding:**
  - Resolutions: **`1080p30`** (`fhd1080p30`), **`1080p60`** (`fhd1080p60`, default), and **`4K30`** (`uhd4K30`).
  - When **Green Screen** is active on any visible camera or layer with `capOutputTo1080p30 == true`, `AppState.effectiveOutputResolution` automatically caps live compositing, screen capture, and recording to **`1080p30`**.
  - Default container: **Fragmented `.mov`** (`movieFragmentInterval = 2s`) with optional `.mp4`; **H.264** (default) or **HEVC**; Rec. 709; AAC-LC 48 kHz stereo.

### B. Scenes, Folders, Hotkeys & Scene Transitions

- **Primary Source Mode per Scene:** `Blank`, `Camera`, `Screen Share`, or `Video File` (Composite).
- **1-Level Scene Folders & Drag-and-Drop:**
  - Organize scenes into collapsible `SceneFolder` groups, drag-and-drop to reorder or move into/out of folders, and **Option-drag** (showing a `+` badge) to duplicate a scene.
  - Per-row **Lock** icon on each scene; deleting a scene shows an undoable confirmation (`"Are you sure you want to delete <SCENE_NAME>?"` with `OK` as default).
- **Scene Activation Hotkeys:**
  - Auto-assigned defaults **`⌘⌥1`…`⌘⌥9`, `⌘⌥0`** for new scenes.
  - Custom `Key…` dialog with unified conflict detection across built-in shortcuts, scenes, layers, and sound effects, plus **Override** confirmation for user-assigned hotkeys.
- **Per-Scene In & Out Transitions:**
  - Supported transitions (`SceneTransitionKind`): `None (Cut)`, **`Cross Dissolve`** (true Core Image `CIDissolveTransition` without dipping through black), `Fade In / Fade Out`, `Slide Left`, `Slide Right`, `Slide Up`, `Slide Down`.
  - Configurable duration in **`SS.s`** format (`0.0…60.0` seconds; `↑`/`↓` ±0.1s, `⇧↑`/`⇧↓` ±1.0s) with a live real-time preview inside the **Set Transition** dialog.
- **Preview Mode / Publish (Live Editing While Recording):**
  - Dual-state controller (`ScenePresentationController`) stages edits to both scene layers and global layers during Preview Mode until **Publish (`↵`)** commits them live or **Cancel Edits (`⌘-esc`)** discards them.

### C. Compositing Panel (Layers), Crop/Size, Rich Text & Media Playback

- **Two-Section Layer Stack:** **SHOW IN CURRENT SCENE** (`Scene.layers`) and **SHOW IN ALL SCENES** (`Profile.globalLayers`).
- **Aligned Single-Line 8-Column Rows:**
  1. Grab handle (`line.3.horizontal`)
  2. Monochrome B&W object-type icon
  3. `28×18` Mini Preview (1fps live camera feed, 50% middle frame + `GIF` badge for animated GIFs, movie poster frame, scaled image, rectangle/oval color swatch, monitor/window icon for desktops)
  4. Layer Name (double-click inline rename)
  5. Inline **Play / Pause / Stop** buttons for Movie & Animated GIF layers
  6. Monochrome B&W **Lock / Unlock** icon
  7. Monochrome B&W **Gear** settings icon (opens Camera Effects, Desktop Picker, Movie Settings, or Text Settings panel)
  8. Monochrome B&W **Eye** visibility icon + **`⌘` Hotkey** pill
- **Drag-to-Trash Deletion:** Dragging any layer(s) onto the Trash icon highlights it red and deletes immediately without confirmation (undoable with `⌘Z`).
- **Supported Layer Types:**
  - **Camera PiP** (live webcam + per-scene camera effects)
  - **Desktop / Application Window** (`ScreenCaptureKit` per-layer capture)
  - **Image & Animated GIF** (PNG/JPEG/WebP with alpha; animated GIFs with Play/Pause/Stop/Restart state)
  - **Movie Playback** (`.mp4`/`.mov`/ProRes 4444 alpha; inline Play/Pause/Stop + **Movie Settings** dialog with timeline scrub slider, Rewind, Play/Pause, Stop, and playback flags)
  - **Rich Text / Lower-Third** (plain quick-edit field + Gear icon opening the **Text Settings** floating panel)
  - **Shapes** (`LayerShapeKind`: **Rectangle** and **Circle / Oval**, freely resizable into ovals, with Fill Color, Corner Radius, and Border)
- **Layer Hotkey Behavior:**
  - **Movies:** Hotkey pauses/unpauses playback.
  - **Animated GIFs:** Hotkey starts/restarts animation from frame 0.
  - **All other layers:** Hotkey toggles layer visibility.
- **Non-Destructive Crop & Size Editing (All Layer Types):**
  - Stored in `VideoLayer.cropInsets: LayerCropInsets`.
  - **On-Canvas Crop Mode:** Right-click → `Edit Crop` shows corner bracket handles and edge bars; right-click → `Revert Crop`; `Esc`/`Return` or deselecting exits Crop Mode; holding **`⌘⌥`** and dragging any corner/edge crops directly without entering Crop Mode.
  - **Inspect Panel:** Inline `X / Y / W / H` arrow-steppable fields (`↑`/`↓` ±1, `⇧↑`/`⇧↓` ±10) for both **Size** and **Crop**, plus **`Size…`** and **`Crop…`** buttons opening draggable live-preview modal dialogs with Top/Left/Right/Bottom/Width/Height fields, Aspect Ratio Lock, 1-click **`Clear Crop`**, **`Reset ⌘R`**, **`Cancel - esc`**, and **`OK ⏎`**.
- **Resizable Text Settings Floating Panel (`TextSettingsWindowView`):**
  - Non-modal resizable floating utility panel (opened from Text row Gear, Inspect Overlay Text Gear, or Window menu).
  - Shows *"No text layer selected. Select a text layer to edit its text."* when no text layer is selected.
  - Rich-text `NSTextView` backed by `TextOverlayStyle.richTextRTFData` (RTF), allowing **multiple fonts** (`NSFontDescriptor`-based family picker), per-selection **Size** (`10…240 pt` arrow-steppable), **Bold / Italic / Underline / Strikethrough**, per-selection **Text Color**, block **Alignment**, **Line Height**, **Drop Shadow**, **Background Box + Opacity**, and macOS native **Emoji & Symbols** (`NSApp.orderFrontCharacterPalette`).
  - Footer has **`Reset ⌘R`** and **`Apply`** (no Cancel button); clicking away, switching layers, or closing the panel with unapplied edits prompts **"Text has been changed. Apply changes?"** with **`Apply`** and **`Revert`**.

### D. Camera Effects & Green Screen (Chroma Key)

- **Per-Scene Camera Effects:** Stored in `Scene.cameraEffects[deviceID]` (falling back to `Profile.cameraEffects[deviceID]`), with an undoable **`Apply to All Scenes`** button.
- **Camera Effects Panel Sections:**
  1. **Camera Picker** (top)
  2. **Collapsible `Digital Zoom`:** Checkbox toggle, `Immediate | On Apply` segmented control, person-framed slider + `100…400%` arrow-steppable box, live 16:9 camera preview with drag-to-pan (double-click to center), `Reset` and `Apply` buttons.
  3. **Collapsible `Picture Settings`:** `Reset` button + 5 sliders with left/right icons and `-100…100` arrow-steppable boxes: **Brightness**, **Temperature**, **Tint**, **Saturation**, **Gamma**.
  4. **Collapsible `Green Screen`:** Shared `ChromaKeyConfig` controls (see below).
  5. **Effects & Orientation:** **Black and White**, **Sepia Tone**, **Blur Effect** + Amount (`0…100`), **Mirror Horizontally**, **Rotate (`+90°`/click)**, and **Apply to All Scenes**.
- **Green Screen (Chroma Key + Blur Background):**
  - Available on **Camera inputs** (in Camera Effects) AND on **Compositing layers** (Camera PiP, Movies, Animated GIFs, Static Images, Desktops — in **Compositing → Inspect** with inline Enable toggle, opaque Color Picker, Fade Level slider, and **`Settings…`** draggable modal).
  - GPU-accelerated 3D color cube LUT (`CIColorCubeWithColorSpace`) in YCbCr chroma space with:
    - **`Transparent | Blur Background`** mode switch (Blur Background composites keyed foreground over a Gaussian-blurred source)
    - Opaque-only **Key Color** picker (alpha disallowed), **Green (`#00B140`)** & **Blue (`#0047BB`)** presets, and macOS screen **Eyedropper** (`NSColorSampler`)
    - Arrow-steppable sliders (`0…100`) for **Fade Level** (cutoff), **Smoothness**, **Spill Suppression**, and **Blur Level**
    - Optional **`Cap output to 1080p30 while active`** checkbox (enabled by default).

### E. Per-YouTube-Channel Profiles, Upload Queue & BYOK AI

- **Profiles & OAuth 2.0 (4-Entitlement Sandbox):**
  - Each `Profile` maps to one YouTube channel (including Brand Accounts) using `ASWebAuthenticationSession` + PKCE (`S256`) with reversed iOS Client ID custom URI scheme (`com.googleusercontent.apps.<CLIENT_ID>:/oauth2redirect`), Keychain token storage keyed by `profile.id`, and per-profile Presets.
  - Selecting *"Manage Profiles & YouTube…"* from the Main Window profile menu opens Preferences directly to the **Profiles** tab.
- **Upload Queue & Draft Workflow:**
  - Stopping a recording creates a persistent `.draft` item (no automatic upload). Users can also import external recordings (`+`) or delete items/files via context menu (`Reveal Recording in Finder…`).
  - Narrow 4pt split divider, persistent dim highlight on the active queue item, `"Discard Edits?"` guard when switching items with unsaved edits (retaining transcripts, generated thumbnails, and presets), **`Save Draft` (`⌘⌥S`)** (defers file rename until saved), and **`Revert Changes`**.
  - Human-readable `Rec MM min SS sec ago` / `Rec HH hr MM min ago` / `Rec DD day HH hr ago` timestamps.
  - **Video Title:** 100-char YouTube limit with live counter.
  - **Video Content Description:** Live YouTube illegal-text highlighter, `chars` counter, and per-profile Presets + Default checkbox.
  - **Privacy & Category / Tags:** Spaced Privacy & right-justified Category with Preset + Default checkbox; Tags with Preset + Default checkbox.
- **On-Device Transcription & AI Thumbnails (BYOK):**
  - **Gear (`⚙️`)** button to the left of the AI Key status indicator; auto-detects configured Gemini / OpenAI keys.
  - **`Transcribe & Draft Metadata` (`⌘T`):** `SpeechAnalyzer` on macOS 26+, `SFSpeechRecognizer` (`requiresOnDeviceRecognition = true`) on macOS 14–25, plus BYOK JSON metadata drafting.
  - **Top Thumbnail Box:** 16:9 aspect-ratio warning dialog, `> 1280×1280` Reduce / Import As-is prompt (`_reduced` saved in the same folder as the video), hover path display (replacing hint text), right-click `Remove Image` & `Reveal in Finder…`, plus movie `HH:MM:SS:ff` frame picker.
  - **Two AI Thumbnail Modes:**
    - **`Auto-Generate AI Thumbnail` (`⌘⌥G`):** Uses the recording transcript as a file input with a structured YouTube thumbnail prompt (and optional `"Auto-generate thumbnail after transcription"` checkbox).
    - **`Generate AI Thumbnail` (`⌘G`):** Uses the user's custom *"Thumbnail description for AI generation prompt"* + 1–10 numbered reference images (`> 1280×1280` Reduce/Import As-is) + Presets + Default checkbox, generating 1–5 clickable variations with hover file path, hover `X` delete confirmation, and right-click `Delete Generated Image…` / `Reveal in Finder…`.
  - **Resumable YouTube Uploader:** Persists `resumableSessionURI` and `bytesUploaded`, explicitly sends `status.privacyStatus`, handles HTTP `403 quotaExceeded` (`waitingForQuota`), and attaches `1280×720` JPEG (`< 2 MB`) thumbnails via `thumbnails.set`.

---

## 4. Window Architecture & UI Layout

### Main Studio Window (Always Open & Non-Closable)
- `.closable` is removed from the Main Studio Window's `styleMask`, its close button is disabled, and `⌘W` never closes it.
- **Top Left:** Active **Scene Selector** dropdown.
- **Top Center:** Primary **Source Mode** segmented control (`Blank`, `Camera`, `Screen`, `Composite`).
- **Top Right:** Toolbar buttons with shortcut tooltips — **Scenes (`⌘[`)**, **Sound Levels (`⌘=`)**, **Sound Effects (`⌘'`)**, **Compositing (`⌘]`)**, **Camera Switcher (`⇧⌘;`)**, **Camera Effects (`⌘;`)**, **Upload Queue (`⇧⌘U`)**, and **Preferences (`⌘,`)**.
- **Center:** 16:9 live composited preview canvas with drag/resize/crop handles, snap guides, and Shift-arrow nudging.
- **Bottom Bar:** **Record / Pause**, timer, **Manage Profiles** menu, Upload Queue badge, and **Preview Mode / Cancel Edits (`⌘-esc`) / Publish (`↵`)**.

### Floating Utility Panels (`FloatingPanelManager` + `NonEscClosablePanel`)
- All floating panels subclass `NSPanel` to ignore `cancelOperation(_:)`: **`Esc` never closes floating panels** — only **`⌘W`** or the close button closes them.
- Panels: **Scenes**, **Compositing**, **Sound Levels**, **Sound Effects**, **Camera Switcher**, **Camera Effects**, and **Text Settings** (resizable).
- **Window Layout** save/restore + **Move All Windows To** + **Hide Window Controls** (hold `fn` or `⌃⌥H`).

---

## 5. Keyboard Shortcuts (Verified Conflict-Free as of Build 42)

Implemented via SwiftUI `.commands { }`, `KeyboardShortcutMonitor`, and validated by `AppState.builtInHotkeyConflictDescription`.

### App, Recording & File Menu
| Action | Shortcut |
|---|---|
| Close Active Window / Panel *(never closes Main Window)* | `⌘W` |
| Start / Stop Recording | `⌥⇧⌘N` |
| Pause / Resume Recording | `⌘P` |
| Enter or Leave Preview Mode | `⌘↵` |
| Publish Preview Mode | `↵` |
| Cancel Preview Mode Edits | `⌘-esc` |
| Save Still Photo Frame | `⇧⌘G` |
| Open Upload Queue Window | `⇧⌘U` |
| Preferences | `⌘,` |

### Edit Menu & Modal Dialogs
| Action | Shortcut |
|---|---|
| Undo / Redo | `⌘Z` / `⇧⌘Z` |
| Cut / Copy / Paste / Select All | `⌘X` / `⌘C` / `⌘V` / `⌘A` |
| Paste as Overlay / Settings / Text Style | `⇧⌘V` / `⌥⌘V` / `⌃⇧⌘V` |
| Search Active Window | `⌘F` |
| Overlay Bigger / Smaller | `⇧⌘=` / `⌘-` |
| Nudge Selected Layer (1% canvas) | `⇧` + Arrow Keys |
| Modal Dialogs (Size, Crop, Green Screen Settings) | `Reset ⌘R` / `Cancel - esc` / `OK ⏎` |
| Numeric Stepper Fields (all panels & dialogs) | `↑`/`↓` ±1, `⇧↑`/`⇧↓` ±10 (`0.1s` / `1.0s` for transitions) |

### Scene, Source & Camera/Audio Menus
| Action | Shortcut |
|---|---|
| New Empty Scene / Duplicate / Lock | `⌘B` / `⌘D` / `⇧⌘L` |
| Previous / Next / Last Used Scene | `⌘←` / `⌘→` / `⌘⌫` |
| Default Scene Activation Hotkeys | `⌘⌥1`…`⌘⌥9`, `⌘⌥0` *(customizable)* |
| Blank / Camera / Screen Share Mode | `⇧⌘B` / `⌘L` / `⌘S` |
| Video File: Choose / Play Recent / Resume / Play-Pause | `⌘O` / `⌘R` / `⌥⌘R` / `SPACE` |
| Switch Camera / Split-Screen Toggle | `1–9` / `⇧` + `1–9` |
| Select All Cameras / Add Camera PiP | `⌥⌘A` / `⇧⌘P` |
| Mute / Unmute Primary Microphone | `⇧⌘M` |
| Stop Recent Sound Effect *(guarded when modal sheet open)* | `⌘.` |
| Pause / Continue Recent Sound Effect | `⌘⌥.` |

### Floating Panels & Upload Queue
| Action | Shortcut |
|---|---|
| Scenes Window | `⌘[` |
| Compositing Window | `⌘]` |
| Sound Levels Window | `⌘=` |
| Sound Effects Window | `⌘'` |
| Camera Effects Window | `⌘;` |
| Camera Switcher Window | `⇧⌘;` |
| Hide / Show Window Controls | Hold `fn` / `⌃⌥H` |
| Queue: Transcribe & Draft Metadata | `⌘T` |
| Queue: Generate AI Thumbnail (Prompt) | `⌘G` |
| Queue: Auto-Generate AI Thumbnail (Transcript) | `⌘⌥G` |
| Queue: Save Draft | `⌘⌥S` |

---

## 6. Technical Stack, Sandbox Entitlements & Persistence

- **App Sandbox Entitlements (Strictly 4):**
  1. `com.apple.security.network.client`
  2. `com.apple.security.device.camera`
  3. `com.apple.security.device.audio-input`
  4. `com.apple.security.files.user-selected.read-write`
- **Swift Concurrency:** `SWIFT_VERSION: "6.0"`, `SWIFT_STRICT_CONCURRENCY: complete`.
- **Persistence Layout (`~/Library/Application Support/CamSlamm/`):**
  - `profiles.json` — Profiles, scenes, folders, layers, camera effects, chroma key, presets, echo cancellation preferences, sound effects
  - `upload_queue.json` — Persistent `UploadQueueItem` array + resumable session URIs
  - `thumbnails/` — Cached `1280×720` JPEG thumbnails
  - Keychain (`com.camslamm.app`) — Per-profile OAuth tokens + BYOK API keys (`gemini_api_key`, `openai_api_key`)

---

## 7. Current Swift Data Models (v3 — Build 42)

All persisted models implement backward-compatible `Codable` (`decodeIfPresent` defaults) so older user profiles load without migration loss. Canonical source: [`CamSlamm/Models/CamSlammModels.swift`](../CamSlamm/Models/CamSlammModels.swift).

- **`VideoResolution`:** `.fhd1080p30`, `.fhd1080p60`, `.uhd4K30`
- **`Profile`:** `resolution`, `codec`, `container`, `scenes`, `sceneFolders`, `globalLayers`, `cameraEffects`, `microphoneEchoCancellation`, `soundEffectFolders`, `soundEffects`, `outputFolderBookmark`, `youtubeChannel`, `autoTranscribeAfterRecording`, `autoGenerateThumbnailAfterTranscription`, `videoDescriptionPresets`, `videoTagsPresets`, `thumbnailPromptPresets` + default preset IDs
- **`Scene`:** `id`, `name`, `isLocked`, `folderID`, `hotkey`, `sourceMode`, `primaryCameraDeviceIDs`, `primaryVideoBookmark`, `layers`, `audioMix`, `includeSystemAudio`, `systemAudioGain`, `inTransition`, `outTransition`, `cameraEffects`
- **`SceneTransitionKind`:** `.none`, `.crossDissolve`, `.fade`, `.slideLeft`, `.slideRight`, `.slideUp`, `.slideDown`
- **`CameraEffectConfig`:** `isDigitalZoomEnabled`, `zoom`, `panX`, `panY`, `cropTop/Bottom/Left/Right`, `isMirrored`, `brightness`, `temperature`, `tint`, `saturation`, `gamma`, `isBlackAndWhite`, `isSepiaTone`, `isBlurEnabled`, `blurAmount`, `rotationQuarterTurns`, `chromaKey`
- **`ChromaKeyConfig`:** `isEnabled`, `mode` (`.transparent` | `.blurBackground`), `keyColorHex` (opaque `#RRGGBB`), `fadeLevel`, `smoothness`, `spillSuppression`, `blurAmount`, `capOutputTo1080p30`
- **`VideoLayer`:** `id`, `name`, `sourceType` (`.camera`, `.screenShare`, `.image`, `.video`, `.text`, `.shape`), `frame`, `cropInsets: LayerCropInsets`, `zIndex`, `isVisible`, `isLocked`, `opacity`, `cornerRadius`, `rotationDegrees`, `borderWidth`, `borderColorHex`, `enterTransition`, `exitTransition`, `hotkey`, `shapeKind: LayerShapeKind` (`.rectangle` | `.circle`), `chromaKey: ChromaKeyConfig`
- **`TextOverlayStyle`:** `fontName`, `fontSize`, `textColorHex`, `backgroundColorHex`, `horizontalPadding`, `verticalPadding`, `alignment`, `isLowerThird`, `richTextRTFData`, `lineHeightMultiple`, `hasDropShadow`

---

## 8. CI/CD Build & Release Pipeline

- **Build Tooling:** `project.yml` (XcodeGen) → `CamSlamm.xcodeproj` generated dynamically in CI.
- **CI (`ci.yml`):** Runs on `macos-26` (arm64, Xcode 26.6) on every push to `main`: builds & runs `CamSlammTests` and uploads an unsigned `CamSlamm.app` preview artifact.
- **Release (`release.yml`):** Manual `workflow_dispatch` on `main`: installs signing certificate & provisioning profile, archives, exports Mac App Store `.pkg`, and uploads directly to App Store Connect.

---

## 9. Shipped Build History (Modules 0–5 & Builds 20–42)

- [x] **Modules 0–5 (Builds 1–19):** Core scaffold, multi-cam/multi-mic capture, GPU compositor, fragmented `.mov` recorder, OAuth + resumable YouTube uploader, on-device transcription + BYOK AI thumbnails, Ecamm-parity multi-window workspace, StoreKit 2 paywall.
- [x] **Builds 20–28:** Live editing while recording + Preview Mode (`⌘-esc` / `↵`); Upload Queue polish (4pt split divider, active highlight, Discard Edits guard, `Save Draft ⌘⌥S`, `Revert Changes`, 100-char Title, `Rec ... ago` formatting, YouTube illegal-text highlighter, Description/Category/Tags Presets + Default); Top Thumbnail 16:9 warning & `1280×1280` Reduce/Import As-is; `Auto-Generate AI Thumbnail ⌘⌥G` (transcript file input) & `Generate AI Thumbnail ⌘G` (1–10 reference images, 1–5 variations).
- [x] **Builds 29–30:** Non-destructive per-layer Crop Mode (on-canvas brackets/bars, `⌘⌥`-drag instant crop), Inspect inline `X/Y/W/H` arrow-steppers, and draggable live-preview `Size…` & `Crop…` modal dialogs with Aspect Lock.
- [x] **Builds 31–33:** Queue polish & `Close Window ⌘W`; 1-level Scene Folders, drag-reorder & Option-copy, default `⌘⌥1–0` & custom Scene hotkeys with conflict override; per-scene In/Out transitions (`Fade`, `Slide`) with `SS.s` preview dialog.
- [x] **Builds 34–35:** Per-mic per-profile Echo Cancellation (`VoiceProcessingIO`) + 48 kHz Bluetooth/multi-mic safe Accelerate `vDSP` Software Reference AEC (`SoftwareEchoCanceller`) with automatic routing.
- [x] **Builds 36–37:** Crop/Size modal shortcuts (`Reset ⌘R`, `Cancel - esc`, `OK ⏎`, `Clear Crop`); aligned 8-column Compositing rows with mini previews, monochrome B&W icons, gear settings & layer hotkeys; redesigned **Camera Effects** panel (Digital Zoom `Immediate | On Apply` + live drag-to-pan preview, Picture Settings, B&W, Sepia, Blur, 90° Rotate, `Apply to All Scenes`).
- [x] **Builds 38–39:** Sound Levels segmented Green/Yellow/Red master meter, square inverted `MUTE` buttons, and arrow-steppable numeric boxes; Main Panel shortcuts (`⌘[`, `⌘;`, `⌘.`, `⌘⌥.`); **Cross Dissolve** transition; **Circle/Oval** shape; drag-to-trash layer delete; inline Movie/GIF playback controls, Movie Settings scrub/transport dialog, and Movie/GIF playback hotkeys; Text Edit Gear icon.
- [x] **Builds 40–41:** Rich-text `TextOverlayStyle` (`richTextRTFData`, line height, drop shadow) + resizable floating **Text Settings** panel (multi-font family picker, per-selection styles, immediate macOS Emoji & Symbols, `Reset ⌘R` / `Apply`, unsaved edits alert); `NonEscClosablePanel` (`Esc` never closes panels); non-closable always-open Main Studio Window.
- [x] **Build 42:** **Green Screen (Chroma Key + Blur Background)** via GPU 3D LUT (`CIColorCubeWithColorSpace`) in Camera Effects & Compositing Inspect (Camera, Movie, GIF, Static Image, Desktop), with opaque Color Picker, Green/Blue presets, Eyedropper, Fade Level, Smoothness, Spill Suppression, Blur Level slider, and automatic **`1080p30` output cap**.

### Explicitly Out of Scope (Current Release)
- Live RTMP streaming, Interview Mode remote guests, transparent HTML web widgets, 3D perspective transforms, and live YouTube Chat/Comments.
