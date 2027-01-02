# CamSlamm — Product & Technical Specification (v5)

> **Status:** Implemented and shipping through **Build 80 (`v0.3`)** on `main` (CI + TestFlight / App Store Connect release pipeline active).
> **Supersedes:** [`docs/SPEC_v4.md`](SPEC_v4.md) (v4), [`docs/SPEC_v3.md`](SPEC_v3.md) (v3), [`docs/SPEC_v2.md`](SPEC_v2.md) (v2), and v1 PDF. Incorporates shipped live streaming & web widget milestones from [`docs/STREAM_SPEC_v1.md`](STREAM_SPEC_v1.md).
> **User Guide:** [`docs/USER_DOCS.html`](USER_DOCS.html) (published at `https://realityexpander.github.io/CamSlamm-For-MacOS/USER_DOCS.html`, linked from **Help → CamSlamm Help**).
> **Updated:** January 2, 2027

---

## 1. Product Overview & Business Model

- **App Name:** **CamSlamm**
- **Bundle ID / StoreKit Product ID:** `com.camslamm.app` / `com.camslamm.app.pro.monthly`
- **Goal:** Lightweight, native macOS live streaming and video recording studio for YouTube creators (16:9 Landscape & 9:16 Vertical YouTube Shorts). Combines multi-camera capture, ScreenCaptureKit display/window sharing, GPU compositing, green screen chroma keying, hardware & software echo cancellation, sound effects, native RTMP/RTMPS live streaming with Adaptive Bitrate (ABR), YouTube Live chat & highlight overlays, transparent HTML/JS Web Widgets, on-device transcription for AI metadata drafting, BYOK AI thumbnails, and **manual-trigger YouTube uploading** from a local queue — **with no built-in timeline video editor**.
- **100% Local Processing (Zero CamSlamm Backend Servers):** Capture, GPU compositing, chroma keying, echo cancellation, H.264/HEVC/AAC encoding, RTMP/RTMPS streaming, OAuth token handling, transcription, thumbnail resizing, and resumable YouTube uploads run directly on-device.
- **Target OS:** macOS 14.0 (Sonoma) or newer, using `#available(macOS 26.0, *)` enhancements (such as `SpeechAnalyzer`) where available.
- **Distribution:** Mac App Store & TestFlight (App Sandbox, strictly **4 entitlements**), with Mac App Store–safe **`CamSlamm → Check for Update...`** (`AppUpdateChecker`).
- **Monetization:** `$7.99/month` auto-renewable subscription via StoreKit 2 with a **7-day free introductory trial**, then a **hard paywall**.
  - **Lapsed-subscriber policy:** Recording, live streaming, YouTube uploads, and AI generation require an active trial or subscription; lapsed users retain **read-only access** to their local recordings library and **Reveal in Finder**.
  - **Paywall compliance:** Includes a **Restore Purchases** button (`AppStore.sync()`), clear trial/renewal terms, and links to Privacy Policy and Terms of Use.
- **AI Cost Strategy:** Bring Your Own Key (**BYOK**) for Gemini / OpenAI stored locally in the macOS Keychain, keeping marginal AI and server cost per subscriber at **`$0.00`**.

---

## 2. System Architecture Overview

```mermaid
flowchart LR
    subgraph Capture["Capture & Media Layer"]
        CAM["Webcams (N × AVCaptureSession, 32BGRA)"]
        MIC["USB/BT Mics (AVCaptureSession + VoiceProcessingIO / Software AEC)"]
        SCK["Screen & System Audio (SCContentSharingPicker)"]
        SFX["Sound Effects Engine (AVAudioEngine + Trim/Loop/Hotkeys)"]
        VID["Video Layers (AVPlayer + AVPlayerItemVideoOutput)"]
        IMG["Image / GIF / Rich Text / Shape / Live Chat / WKWebView Web Widgets (Cached CIImage)"]
    end

    subgraph Sync["Real-Time Engine (Master Host Clock)"]
        RING["Lock-Free Audio Ring Buffers + Drift Resampler"]
        MIX["2-Pass Audio Mixer (Far-End Ref AEC, Master Gain/Mute, Primary Mic, Limiter)"]
        COMP["GPU Compositor (Core Image + Metal, 3D LUT Chroma Key, Transitions, CVPixelBufferPool)"]
    end

    subgraph Output["Live Output & Monitoring"]
        PREV["Main Studio Canvas (Editable / Preview) + Live Monitor Panel (Locked Published Feed)"]
        ENC["Local Recorder (AVAssetWriter: Fragmented .mov / .mp4, H.264 / HEVC + AAC 48kHz)"]
        RTMP["Live Streaming Engine (VTCompressionSession H.264 + AudioConverter AAC + Native RTMP/RTMPS + ABR)"]
    end

    subgraph Queue["Post-Recording Upload Queue (Persistent JSON)"]
        REC["Saved Recording Item (Draft / Discard Guard / Scheduled Release / Per-Profile Presets)"]
        STT["On-Device Speech (SpeechAnalyzer / SFSpeechRecognizer)"]
        DRAFT["BYOK Metadata Draft Editor (Title, Desc, Synopsis, Transcript, Global Prompt)"]
        THUMB["BYOK AI Thumbnails (Per-Provider Prompt Hierarchy, 1–5 Variations → 1280×720 JPEG)"]
    end

    subgraph YT["YouTube Data API v3"]
        LIVE["YouTube Live API (Broadcasts, Streams, Live Viewer Count, Live Chat Polling)"]
        UP["Resumable Upload + Scheduled Release + Thumbnail + Categories"]
    end

    CAM & SCK & VID & IMG --> COMP
    MIC & SCK & SFX & VID --> RING --> MIX
    COMP --> PREV
    COMP & MIX --> ENC
    COMP & MIX --> RTMP
    RTMP --> LIVE
    LIVE --> IMG
    ENC --> REC --> STT --> DRAFT --> UP
    REC --> THUMB --> UP
```

---

## 3. Core Functional Capabilities (v5 — Build 77)

### 3.1 Main Studio Window, Modes & Live Monitor
- **Window Title:** `CamSlamm • <PROFILE_NAME> • <RECORDING_RESOLUTION>` (e.g., `CamSlamm • Studio • 1080p 30fps`). Main window is non-closable and serves as the persistent studio workspace.
- **Top-Left Scene Selector:** Lists all profile scenes with native right-aligned `.keyboardShortcut(...)` indicators, plus a divider and **Previous Scene** (`⌘←`), **Next Scene** (`⌘→`), and **Last Used Scene** (`⌘⌫`).
- **Top-Center Source Mode Switcher** (with hover shortcut tooltips and SF Symbol icons):
  - **Blank (`⌘⇧B`, `rectangle.inset.filled`):** Solid opaque color canvas; right-click → *Set Blank Color...*.
  - **Camera (`⌘L`, `video.fill`):** Clean live camera feed; double-click opens Camera Switcher; right-click opens Camera Effects or Switcher.
  - **Screen (`⌘S`, `display`):** Clean display/window capture via `SCContentSharingPicker`.
  - **Composite (`⌘⇧C`, `square.3.layers.3d`):** Full multi-layer studio canvas with on-canvas selection, drag, resize, crop, alignment guides, and right-click context menus with shortcuts.
- **Recording Controls:**
  - Idle: **Record** (`⌘⌥⇧N`) button using default button fill so the red record circle remains crisp.
  - Recording/Paused: **Pause / Resume** (`⌘P`) button alongside a dedicated **End Recording** (`⌘⌥N`) button.
- **Preview Mode (`⌘⏎` / `⌘-esc`):** Stages edits safely without altering the live recorded/streamed output. Banner displays `PREVIEW MODE — Press ⌘⏎ to Publish Live, or ⌘-esc to revert all edits`. `⌘-esc` is intercepted at the local monitor level before menus/sheets so it always reverts cleanly.
- **Live Monitor Panel (`⌘E`, `tv`):** Floating, aspect-locked window (resizable down to `320 px` width) strictly locked to the published/live feed (`LivePreviewSurfaceController`). Shows `Previewing / Published • Not Recording / Recording / Paused` status bar, a **Cue Preview Audio to Headphones** toggle, and clickable audio mute warnings.

### 3.2 Live Streaming, Connection Speed Test, Live Comments & Web Widgets
- **Core RTMP/RTMPS Engine (`LiveStreamingEngine`, `RTMPPublisher`, `StreamABRController`):**
  - Hardware H.264 (`VTCompressionSession`) + AAC-LC (`AudioConverter`, 48 kHz stereo) packetized into FLV tags over native `Network.framework` TCP/TLS (`rtmp://` / `rtmps://`), supporting 100% App Sandbox compliance with zero third-party C libraries.
  - **Adaptive Bitrate (ABR):** Monitors live ingest queue depth and throughput, gracefully stepping bitrate down on congestion and recovering automatically when bandwidth stabilizes.
  - **Optional Simultaneous Local Co-Recording:** Streams and records locally in parallel from the same GPU-composited pipeline.
  - **Live Health Pill:** Main Window status pill displays Live/Reconnecting state, elapsed time, bitrate, dropped frames, and live viewer count.
- **One-Click YouTube Live (`YouTubeLiveService`) & Pre-Stream Speed Test (`StreamConnectionTester`):**
  - Creates & binds YouTube Live broadcasts/streams directly via YouTube Data API v3 (`youtube.force-ssl`), transitions broadcast lifecycle (`testing` → `live` → `complete`), and polls concurrent viewer counts.
  - Custom RTMP/RTMPS destinations store stream keys securely in macOS Keychain.
  - **Test Connection (`⌘⌥T`):** Measures real upload bandwidth and recommends the optimal resolution, frame rate, and bitrate tier before going live.
- **Live Comments Panel (`LiveCommentsPanelView`, `⌘⌥C`) & Chat Overlays (`LiveChatOverlayRenderer`):**
  - Polls YouTube Live Chat (`liveChat/messages`, respecting `pollingIntervalMillis` and `nextPageToken`) including Host/Mod/Member badges, Super Chats, and Super Stickers. Supports manual YouTube Live URL / Video ID connect for custom RTMP streams.
  - GPU-cached `LiveChatOverlayRenderer` powers both a **Scrolling Live Chat Layer** (`SourceType.liveChat`) and **Click-to-Highlight Lower-Third Comment Cards** composited above all source modes.
- **Web Widget Layers (`WebWidgetLayerLoader`, `WebWidgetSettingsWindowView`):**
  - `SourceType.webWidget(WebWidgetLayerConfig)` renders transparent offscreen `WKWebView` pages compatible with Ecamm Live, OBS Browser Source, StreamElements, and custom HTML/JS widgets.
  - Supports remote `https://`/`http://` URLs and security-scoped local `.html` files (with sibling asset read access), configurable viewport resolution, 1–30 fps snapshot capture with pixel-fingerprint static caching, custom CSS injection, and `window.obsstudio` / `window.ecamm` shims.

### 3.3 Compositing, Cross-Scope Selection, Off-Canvas Bounds & Alignment Guides
- **Cross-Scope Multi-Selection:** Users can select and manipulate layers simultaneously across **Show in Current Scene** (solid green circle handles) and **Show in All Scenes** (green hollow circle handles filled with black).
  - Unmodified click selects a single layer; `Shift`-click adds/removes layers; `Esc` deselects all layers.
  - Selection handles and edges render in a pass above all layer bodies so intersecting layers never steal handle/edge drags.
  - Multi-select drag, resize, crop, and nudge transform all selected unlocked layers together. Z-order operations (`⌘[`, `⌘]`, `⌘⇧[`, `⌘⇧]`) stay within each layer's respective scope.
- **Off-Canvas Layer Placement:** Layer edges can extend freely outside the `0...1` recordable canvas during canvas drag, resize, keyboard nudge, inline inspector edits, and Size Window edits (supporting negative and >canvas pixel coordinates up to `±4×` canvas extent). `SceneCompositor` composites full coordinates and clips cleanly to `canvasRect`.
- **Alignment-Indicator Hint Lines (`LayerAlignmentGuideCalculator`):**
  - **Solid yellow lines:** Indicate alignment to the horizontal or vertical center of the recordable area (`0.5`).
  - **50% transparent dashed yellow lines:**
    - During **drag**: match centers of all other visible layers (using cropped visual bounds when cropped).
    - During **resize or crop**: match both centers and edges of all other visible layers (using cropped bounds), evaluating hints across **all** selected objects in multi-select.
- **Size & Position Window (`LayerSizeSettingsWindowView`):**
  - **Location (Top-Left)** light-colored container: top-left section label, vertically stacked `X`/`Y` pixel fields on the left (accepting negative/off-canvas values), 4-way nudge cluster on the right whose center indicator dynamically switches `1px` ↔ `10px` while holding `Shift`, and a **Put Center** rescue button directly below the nudge cluster.
  - **Size** light-colored container: `Top`, `Left`, `Bottom`, `Right`, `Width`, `Height` fields plus **Lock Aspect Ratio** checkbox inside (default `true`), maintaining exact aspect ratio across all 6 inputs.
- **Rich Text (`TextSettingsWindowView`, `⌘T`):** WYSIWYG font selector + wrap-around steppers, per-selection formatting, tight per-text background wrapping across multi-line text, and **Background Preview** (`Checkerboard` toggle + custom preview `Color`).
- **Layer Transitions & Custom Bézier Curves:** Separate In/Out sections, Car-on-black-stage preview with zero-lag display-refresh scrubbable progress bar, interactive 4-point Cubic-Bezier editor (with overshoot), global curve presets, and `.camslammcurve` import/export.
- **Universal Floating Panel `Esc` / `Shift-Return` Routing:** `KeyboardShortcutMonitor` routes key events to `FloatingPanelManager.handleKeyDownEvent` (and `NonEscClosablePanel.performKeyEquivalent`) before menus, text field editors, or canvas hotkeys can consume them. All floating editor panels keep handlers registered across hide/show reuse and flush/abort focused text fields cleanly on Apply (`⇧⏎`) or Discard (`esc`).

### 3.4 Audio Mixer, Primary Mic & Mute Warnings
- **Sound Levels (`⌘'`):** Multi-mic capture + system audio + movie audio + Sound Effects without virtual audio drivers. Includes per-mic hardware/software AEC and a **Primary** mic selector (one active primary input).
- **Dynamic Mute Commands & Clickable Warnings:**
  - **Camera & Sound** menu dynamically toggles **Mute / Unmute Master Mix Audio** (`⌘⌥M`) and **Mute / Unmute Primary Mic Audio** (`⌘⇧M`).
  - Both Main Window and Live Monitor display clickable warnings opening **Sound Levels**:
    - `⚠️ Primary Mic Muted (⌘⇧M)`
    - `⚠️ Master Mix Audio is Muted (⌘⌥M)`
    - `⚠️ Primary & Master Mix Audio is Muted (⌘⌥M / ⌘⇧M)` (Master Mix shortcut first when both are muted).

### 3.5 Upload Queue, On-Device Transcription & BYOK AI
- **Per-Profile Presets:** Video Title, AI Thumbnail Prompt, Tags, and Video Content Description each support unique auto-numbered presets, **Rename this preset...**, **Save to text file...**, and **Load from text file...**.
- **Video Content Description Validator:** Live YouTube illegal-character detection with yellow-highlighted warnings.
- **Transcribe & Draft Metadata (`⌘⇧T`):** Timestamped on-device speech recognition + Gemini/OpenAI metadata drafting in a resizable modal dialog with a gear button to edit the global metadata prompt (`Revert` / `Cancel` / `Apply Globally`).
- **AI Thumbnails (`⌘G` / `⌘⌥G`):** 1–5 variations rendered in a horizontal strip; clicking saves `<title>_thumb.jpg` (`1280×720`) beside the recording. Reference images allow multi-select up to 10 files with `1280×1280` auto-reduce prompts and *Reveal in Finder*.

---

## 4. Window Architecture & Standardized Keyboard Shortcuts

All displayed shortcuts follow the strict modifier order: **Command (`⌘`) → Option (`⌥`) → Shift (`⇧`) → Control (`⌃`) → Key**.

| Category | Action | Shortcut |
| --- | --- | --- |
| **Recording** | Start Recording / Pause-Resume / End Recording | `⌘⌥⇧N` / `⌘P` / `⌘⌥N` |
| **Preview & Still** | Enter/Publish Preview Mode / Cancel Preview Edits / Save Still | `⌘⏎` / `⌘-esc` / `⌘⇧G` |
| **Streaming** | Go Live / End Stream / Test Connection | `⌘⌥⇧L` / `⌘⌥L` / `⌘⌥T` |
| **Source Modes** | Blank / Camera / Screen / Composite | `⌘⇧B` / `⌘L` / `⌘S` / `⌘⇧C` |
| **Scenes** | New / Duplicate / Lock / Prev / Next / Last Used | `⌘B` / `⌘D` / `⌘⇧L` / `⌘←` / `⌘→` / `⌘⌫` |
| **Layers** | Up / Down / Front / Back / Hide-Show / Deselect | `⌘[` / `⌘]` / `⌘⇧[` / `⌘⇧]` / `⌘⇧H` / `esc` |
| **Audio** | Mute-Unmute Master Mix / Primary Mic / Stop SFX & Actions / Pause SFX | `⌘⌥M` / `⌘⇧M` / `⌘.` / `⌘⌥.` |
| **Windows** | Scenes / Compositing / Live Monitor / Live Comments | `⌘⌥[` / `⌘⌥]` / `⌘E` / `⌘⌥C` |
| **Windows** | Sound Levels / Sound Effects / Text Settings / Camera Effects / Switcher / Queue | `⌘'` / `⌘=` / `⌘T` / `⌘;` / `⌘⇧;` / `⌘⇧U` |
| **Floating Panels** | Revert / Discard & Close / Apply & Close | `⌘R` / `esc` / `⇧⏎` |
| **Upload Queue** | Transcribe & Draft / Gen Thumbnail / Auto-Gen / Save Draft / Upload | `⌘⇧T` / `⌘G` / `⌘⌥G` / `⌘⌥S` / `⌘⏎` |

---

## 5. Technical Stack, Sandbox Entitlements & Persistence

- **Frameworks:** Swift 6 (`SWIFT_STRICT_CONCURRENCY: complete`), SwiftUI, AppKit, AVFoundation, ScreenCaptureKit, VideoToolbox, AudioToolbox, Core Image, Metal, Network.framework, WebKit, Speech, StoreKit 2, Security (Keychain).
- **App Sandbox Entitlements (strictly 4):**
  1. `com.apple.security.app-sandbox`
  2. `com.apple.security.device.camera`
  3. `com.apple.security.device.audio-input`
  4. `com.apple.security.network.client`
  *(Plus user-selected read/write file access via `NSOpenPanel`/`NSSavePanel` security-scoped bookmarks.)*
- **Persistence:** Local JSON files under `Application Support/CamSlamm/` (`JSONStore`), with `decodeIfPresent` backward-compatible decoding on all `Codable` models, plus macOS Keychain for OAuth tokens, AI API keys, and RTMP stream keys.

---

## 6. CI/CD Build & Release Pipeline

- **Project Generation:** [`project.yml`](../project.yml) (XcodeGen) — `MARKETING_VERSION: "0.3"`, `CURRENT_PROJECT_VERSION: "77"`.
- **CI Workflow ([`.github/workflows/ci.yml`](../.github/workflows/ci.yml)):** Triggers on push/PR to `main` on `macos-26` (arm64). Validates sandbox entitlements, runs full `CamSlammTests` suite (107+ tests), and uploads unsigned `CamSlamm.app` artifact.
- **Release Workflow ([`.github/workflows/release.yml`](../.github/workflows/release.yml)):** Triggered manually (`gh workflow run release.yml --ref main`) or via `v*` tags. Signs with Mac App Store distribution cert/profile, exports `.pkg`, and uploads directly to App Store Connect / TestFlight.

---

## 7. Shipped Build History Highlights (Builds 55–77)

*(For Builds 1–54, see [`docs/SPEC_v4.md`](SPEC_v4.md).)*

- [x] **Builds 55–58 (`v0.1.1`):** Layer Transitions overhaul (Car-on-black-stage preview, 4-point Custom Cubic-Bezier Curve Editor with overshoot, global curve presets & `.camslammcurve` files, zero-lag display-refresh scrubbable progress bar, dirty-state prompt guards).
- [x] **Build 59 (`v0.1.1`):** Compositor frame-rate & caching optimizations (eliminated redundant per-frame layer re-rendering when unchanged).
- [x] **Builds 60–62 (`v0.1.1`):** Queue per-profile presets (Rename, Save/Load text files, auto-numbering), resizable AI metadata/thumbnail dialogs, timestamped transcription & global metadata prompt editor, updated Gemini free-tier model default, menu & right-click shortcut polish (`⌘T`, `⌘⇧T`, `⌘⇧H`, `⌘[`/`⌘]`, `⌘⇧[`/`⌘⇧]`).
- [x] **Build 63 (`v0.1.1`):** App-wide keyboard shortcut sequence standardization (`⌘` → `⌥` → `⇧` → `⌃` → Key) and default button fill on Record button.
- [x] **Build 64 (`v0.1.1`):** Text Settings **Background Preview** (`Checkerboard` toggle + custom preview color).
- [x] **Build 65 (`v0.2`):** Handle/edge click priority over intersecting layers, synchronized multi-object resize/crop/nudge, Size Window Location X/Y + 4-way nudge cluster, accessibility focus ring cleanup.
- [x] **Builds 66–67 (`v0.2`):** **Live Monitor** floating panel (aspect-locked down to 320 px, Preview Audio Cue to headphones), tight per-text background wrapping, dedicated **End Recording** (`⌘⌥N`) & **Pause** (`⌘P`) controls, Preview Mode `⌘-esc` fix.
- [x] **Build 68 (`v0.2`):** Exclusive single-click layer selection, `Esc` deselect all layers, Main Window title bar with resolution (`CamSlamm • <Profile> • <Resolution>`).
- [x] **Builds 69–70 (`v0.2`):** Cross-scope multi-selection with differentiated solid green (Current Scene) vs. hollow green/black (All Scenes) handles, Primary Mic selector & muted warnings, top-left Scene menu shortcuts + Prev/Next/Last Used, Scene hotkey Cancel/`esc`.
- [x] **Build 71 (`v0.2`):** Added `Source → Composite Mode` (`⌘⇧C`) and renamed `Window → Live Monitor Window` (`⌘E`).
- [x] **Build 72 (`v0.2`):** Core native RTMP/RTMPS Live Streaming Engine (`LiveStreamingEngine`, `RTMPPublisher`, `StreamABRController`, co-recording, Stream Setup sheet, Health Pill, `Stream` menu).
- [x] **Build 73 (`v0.2`):** One-click YouTube Live API (`YouTubeLiveService`), live viewer count pill, and Pre-Stream Connection Speed Test (`StreamConnectionTester`, `⌘⌥T`).
- [x] **Build 74 (`v0.2`):** **Live Comments** panel (`⌘⌥C`), YouTube Live Chat polling, GPU-cached `LiveChatOverlayRenderer` (Scrolling Chat Layer + Click-to-Highlight lower-third cards).
- [x] **Build 75 (`v0.2`):** Transparent `WKWebView` **Web Widget** layer (`WebWidgetLayerLoader`, `WebWidgetSettingsWindowView`, Ecamm Live / OBS HTML-JS compatibility).
- [x] **Build 76 (`v0.3`):** Bumped `MARKETING_VERSION` to `0.3`; right-aligned native shortcuts in Scene pop-up; SF Symbol icons across Source, Window, and Camera & Sound menus; dynamic **Mute/Unmute Master Mix Audio** (`⌘⌥M`) and **Primary Mic Audio** (`⌘⇧M`); clickable mute warnings in Main Window & Live Monitor.
- [x] **Build 77 (`v0.3`):** Off-canvas layer placement (negative/out-of-bounds coordinates), `LayerAlignmentGuideCalculator` (solid canvas-center + 50% dashed peer center/edge hint lines for drag, resize, crop & multi-select), Size Window overhaul (`Location (Top-Left)`, vertical X/Y, live Shift `1px`/`10px` nudge indicator, **Put Center**, wrapped **Size** section with default-on **Lock Aspect Ratio** across all 6 fields), and universal floating panel `Esc`/`Shift-Return` routing.
- [x] **Build 78 (`v0.3`):** Accessibility focus ring polish & Queue gear icon — cleared initial first responder on appear in Preferences, Upload Queue, AI Metadata Drafts / Auto-Thumbnail sheets, and Main Window so focus rings stay hidden until the first `Tab` press; removed `.focusEffectDisabled()` from Main Window's Top-Left Scene menu, Top-Center mode tabs, and Top-Right toolbar buttons so `Tab` highlights all Main Window buttons; replaced emoji `⚙️` icons next to **Thumbnail & Auto-AI** with plain monochrome SF Symbol `gearshape`.
- [x] **Build 79 (`v0.3`):** Shareable Scene Folders, Auto-Linking & Bidirectional Finder Drag-and-Drop — added portable `originalFileName`/`relativeSubfolder`/`localFileName` and Finder-linked `SoundEffectFolder` metadata (`decodeIfPresent`); added `SceneMediaSharingService` & **Scene → Export Shareable Scene Folder…** (with **Include Full Movie Files** checkbox defaulting on; unchecked exports native macOS Finder Aliases); auto-links Images, GIFs, Movies (including Aliases), and local HTML Web Widgets at top-level and 1 subfolder deep on scene open (with sandbox folder-access prompt when needed); and added bidirectional Finder drag-and-drop for Sound Effects (file/folder copies) and Compositing layers (copies for Images/GIFs/Web Widgets, native Finder Aliases for Movies, plus `.html` Web Widget drop import).
- [x] **Build 80 (`v0.3`):** Missing Media Overlays, Smart Sibling Relink & Recheck Media Links — added cached `MediaLinkHealthSnapshot` & `SceneMediaSharingService.inspectMediaLinkHealth` / `relinkProfileMedia`; Main Window displays centered `⚠️ Missing Media: <FILE_NAME.EXT>` + `Locate Movie...` / `Locate Image...` / `Locate GIF...` / `Locate Web Widget...` overlays on broken layers; Sound Effects displays `⚠️ Missing sound: <FILE_NAME.EXT>` + `Locate Sound...` and `⚠️ Missing sound folder: <FOLDER_NAME>` + `Locate Sound Folder...`; locating any missing file triggers **Smart Sibling Relink** across the same folder and 1 subfolder deep; and added **File → Recheck Media Links** plus conditional bottom-bar **Recheck Media Links** buttons in both **Compositing** and **Sound Effects**.

---

## 8. Agent Handover Guide

- **Workflow:** Always follow **"plan then execute"** — inspect files, present a concise plan with recommended effort, wait for explicit approval (e.g. `"Start Build 78"`), increment `CURRENT_PROJECT_VERSION` in [`project.yml`](../project.yml), add unit tests in [`CamSlammTests/Module5WorkspaceTests.swift`](../CamSlammTests/Module5WorkspaceTests.swift), push to `main`, and verify GitHub Actions CI green (`gh run watch <id> -i 15 --exit-status`). Only trigger `release.yml` when explicitly asked.
- **Key Source Files:**
  - [`CamSlamm/App/CamSlammApp.swift`](../CamSlamm/App/CamSlammApp.swift) — App scenes, File/Edit/Scene/Source/Camera & Sound/Stream/Window/Help menus
  - [`CamSlamm/App/AppState.swift`](../CamSlamm/App/AppState.swift) — Central `@Observable @MainActor` state, undo, scenes, layers, audio, recording, streaming, queue
  - [`CamSlamm/App/FloatingPanelManager.swift`](../CamSlamm/App/FloatingPanelManager.swift) — `NonEscClosablePanel`, `handleKeyDownEvent`, floating panel lifecycle
  - [`CamSlamm/Models/CamSlammModels.swift`](../CamSlamm/Models/CamSlammModels.swift) — `Codable` models (always use `decodeIfPresent`) and `LayerGeometryMath`
  - [`CamSlamm/UI/MainStudioWindowView.swift`](../CamSlamm/UI/MainStudioWindowView.swift) — Main window, `LiveCanvasView`, `LayerResizeMath`, `LayerCropMath`, `LayerAlignmentGuideCalculator`
  - [`CamSlamm/UI/AuxiliaryWindows.swift`](../CamSlamm/UI/AuxiliaryWindows.swift) — All floating panels (`LayerSizeSettingsWindowView`, `TextSettingsWindowView`, `SoundLevelsWindowView`, `LayerTransitionsSettingsWindowView`, etc.)
  - [`CamSlamm/UI/WebWidgetSettingsWindowView.swift`](../CamSlamm/UI/WebWidgetSettingsWindowView.swift) & [`CamSlamm/Services/Streaming/`](../CamSlamm/Services/Streaming/) — Live streaming, RTMP/RTMPS, ABR, YouTube Live, speed test, Live Comments, Web Widgets
  - [`CamSlamm/Services/Workspace/KeyboardShortcutMonitor.swift`](../CamSlamm/Services/Workspace/KeyboardShortcutMonitor.swift) — Local AppKit key monitor & floating panel priority routing
- **Swift 6 Strict Concurrency Checklist:**
  - Mark any XCTest touching `@MainActor` types with `@MainActor`.
  - Use concrete `Color.` types in ternary `.foregroundStyle(...)`.
  - Wrap `NSEvent.addLocalMonitorForEvents` SwiftUI `@State` mutations in `MainActor.assumeIsolated { ... }`.
  - If a macOS GitHub Actions runner hits a 15-minute 0-step queue timeout, rerun via `gh run rerun <id> --failed`.
