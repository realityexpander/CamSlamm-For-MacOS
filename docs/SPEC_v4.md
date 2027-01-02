# CamSlamm — Product & Technical Specification (v4)

> **⚠️ Superseded:** This document has been superseded by [**`docs/SPEC_v5.md`**](SPEC_v5.md) (covering through **Build 77, `v0.3`**). Please refer to `SPEC_v5.md` as the current canonical specification.
> **Status:** Historical reference through **Build 77 (`v0.3`)**.
> **Supersedes:** [`docs/SPEC_v3.md`](SPEC_v3.md) (v3), [`docs/SPEC_v2.md`](SPEC_v2.md) (v2), and v1 PDF.
> **User Guide:** [`docs/USER_DOCS.html`](USER_DOCS.html) (published at `https://realityexpander.github.io/CamSlamm-For-MacOS/USER_DOCS.html`, linked from **Help → CamSlamm Help**).
> **Updated:** January 1, 2027

---

## 1. Product Overview & Business Model

- **App Name:** **CamSlamm**
- **Bundle ID / StoreKit Product ID:** `com.camslamm.app` / `com.camslamm.app.pro.monthly`
- **Goal:** Lightweight, native macOS replacement for Ecamm Live focused on multi-input video recording (16:9 Landscape & 9:16 Vertical YouTube Shorts), real-time scene switching & transitions, rich compositing overlays, green screen chroma keying, hardware & software echo cancellation, sound effects, optional on-device transcription for metadata drafting, editable BYOK AI thumbnail generation, and **manual-trigger YouTube uploading** (including scheduled future release dates) from a local queue — **with no built-in timeline video editor**.
- **100% Local Processing (Zero Backend Servers):** Capture, GPU compositing, chroma keying, echo cancellation, encoding, OAuth token handling, transcription, thumbnail resizing, and resumable YouTube uploads run directly on-device.
- **Target OS:** macOS 14.0 (Sonoma) or newer, using `#available(macOS 26.0, *)` enhancements (such as `SpeechAnalyzer`) where available.
- **Distribution:** Mac App Store & TestFlight (App Sandbox, strictly **4 entitlements**), with Mac App Store–safe **`CamSlamm → Check for Update...`** (`AppUpdateChecker`).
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
        ENC["AVAssetWriter (Fragmented .mov / .mp4, H.264 / HEVC + AAC 48kHz, 16:9 or 9:16)"]
    end

    subgraph Queue["Post-Recording Upload Queue (Persistent JSON)"]
        REC["Saved Recording Item (Draft / Discard Guard / Scheduled Release / Presets)"]
        STT["On-Device Speech (SpeechAnalyzer / SFSpeechRecognizer)"]
        DRAFT["BYOK Metadata Draft Editor (Title, Desc, Synopsis, Transcript)"]
        THUMB["BYOK AI Thumbnails (Per-Provider Prompt Hierarchy, 1-5 Variations -> 1280x720 JPEG)"]
    end

    subgraph YT["YouTube Data API v3"]
        AUTH["OAuth 2.0 + PKCE (Custom URI Scheme, Keychain per Profile)"]
        UP["Resumable Upload (URLSession.uploadTask fromFile + publishAt)"]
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
  - Supported resolutions (`VideoResolution`):
    - **`1080p30`** (`fhd1080p30`, `1920×1080` @ 30fps)
    - **`1080p60`** (`fhd1080p60`, `1920×1080` @ 60fps, default)
    - **`4K30`** (`uhd4K30`, `3840×2160` @ 30fps)
    - **`YouTube Short - 1080 x 1920 9:16 Vertical (30fps)`** (`youtubeShort1080x1920p30`)
    - **`YouTube Short - 1080 x 1920 9:16 Vertical (60fps)`** (`youtubeShort1080x1920p60`)
  - The Main Studio live preview canvas dynamically adapts its aspect ratio (`16:9` vs `9:16`) to match the active profile's `VideoResolution`.
  - When **Green Screen** is active on any visible camera or layer with `capOutputTo1080p30 == true`, `AppState.effectiveOutputResolution` automatically caps live compositing, screen capture, and recording to 1080p30 (or 9:16 1080×1920 @ 30fps for vertical Shorts).
  - Default container: **Fragmented `.mov`** (`movieFragmentInterval = 2s`) with optional `.mp4`; **H.264** (default) or **HEVC**; Rec. 709; AAC-LC 48 kHz stereo.

### B. Scenes Panel, Unique Naming, Multi-Select, Drag-to-Trash & Sticky Scene Transitions

- **Primary Source Mode per Scene:** `Blank`, `Camera`, `Screen Share`, or `Video File` (Composite).
- **1-Level Scene Folders & Drag-and-Drop:**
  - Organize scenes into collapsible `SceneFolder` groups, drag-and-drop to reorder or move into/out of folders, and **Option-drag** (showing a `+` badge) to duplicate a scene.
  - Per-row **Lock** icon on each scene; clicking Trash shows an undoable confirmation (`"Are you sure you want to delete <SCENE_NAME>?"` with `OK` as default).
- **Multi-Scene Selection & Drag-to-Trash (Undoable, No Warning):**
  - Supports multi-selection (`⌘`-click toggle, `⇧`-click range, plain click active).
  - Dragging either a single unselected scene or the selected scene(s) onto the bottom **Trash** icon highlights it red and deletes immediately without a confirmation dialog (undoable with `⌘Z`, always preserving at least 1 scene).
- **Unique Scene Naming & Inline Rename:**
  - Right-click **`Rename Scene...`** opens inline rename on the scene row with 1–128 char clamping and case-insensitive uniqueness validation (`AppState.renameScene`).
  - On conflict, shows modal alert `"Scene name exists, choose another name."` with **`OK`** and stays in inline rename mode until a unique name is entered or `Esc` cancels.
- **Scene File Menu (Bottom `doc` Menu & Right-Click Menu):**
  - **`Save Selected Scene(s) as File(s)…`** (single scene via `NSSavePanel`, or multiple scenes as individual `.camslammscene` files in a chosen folder)
  - **`Load Scene File(s)...`** (multi-file `NSOpenPanel` supporting both individual `.camslammscene` files and `.camslammscenes` collection bundles)
  - **`Save All Scenes as Files...`**
- **Scene Activation Hotkeys:**
  - Auto-assigned defaults **`⌘⌥1`…`⌘⌥9`, `⌘⌥0`** for new scenes.
  - Unset hotkey button displays compact **`⌘`** icon (assigned hotkeys display their shortcut badge, e.g. `⌥⌘1`); clicking opens the conflict-checked hotkey editor with **Override** confirmation.
- **Sticky Resizable Scene Transitions Panel (`SceneTransitionsSettingsWindowView`):**
  - Opened by **double-clicking any scene**, clicking the transition row icon, or right-clicking **`Set Transition...`**.
  - Resizable floating utility panel (`CamSlammWindowID.sceneTransitions`) with dynamic title bar **`Scene Transitions for <SCENE_NAME>`**.
  - Follows **sticky editing rules (Scenes Panel only)**: switching layers in Main/Compositing does not disturb it; switching scenes or closing with unapplied edits prompts **Apply** (default) / **Discard**; supports **`Revert ⌘R`**, **`Discard - esc`**, **`Apply ⇧⏎`**, and `⌘Z` undo sync.
  - Supported transitions (`SceneTransitionKind`): `None (Cut)`, **`Cross Dissolve`** (true Core Image `CIDissolveTransition`), `Fade In / Fade Out`, `Slide Left`, `Slide Right`, `Slide Up`, `Slide Down`, in **`SS.s`** format (`0.0…60.0s`, `↑`/`↓` ±0.1s, `⇧↑`/`⇧↓` ±1.0s).
  - Live resizable preview uses **`A`** and **`B`** cards displaying the active transition name, and **hides the transition progress bar for Cut transitions**.
- **Preview Mode / Publish (Live Editing While Recording):**
  - Dual-state controller (`ScenePresentationController`) stages edits to both scene layers and global layers during Preview Mode until **Publish (`↵`)** commits them live or **Cancel Edits (`⌘-esc`)** discards them.

### C. Compositing Panel (Layers), Sticky Settings Panels, Crop/Size, Rich Text & Media Playback

- **Two-Section Layer Stack:** **SHOW IN CURRENT SCENE** (`Scene.layers`) and **SHOW IN ALL SCENES** (`Profile.globalLayers`).
- **Unique Per-Type Layer Naming (1–128 Chars):**
  - Every newly created layer gets a unique numbered name per object type starting at 1 (e.g., `Rectangle 1`, `Circle 1`, `Text Overlay 1`).
  - Inline renaming enforces 1–128 characters and scene-unique names (case-insensitive); duplicates show `"Layer name exists, choose another name."` with **`OK`** and stay in rename mode.
- **Aligned Single-Line 8-Column Rows:**
  1. Grab handle (`line.3.horizontal`)
  2. Monochrome B&W object-type icon
  3. `28×18` Mini Preview (1fps live camera feed, 50% middle frame + `GIF` badge for animated GIFs, movie poster frame, scaled image, rectangle/oval color swatch, monitor/window icon for desktops)
  4. Layer Name (double-clicking any layer opens its settings panel)
  5. Inline **Play / Pause / Stop** buttons for Movie & Animated GIF layers
  6. Monochrome B&W **Lock / Unlock** icon
  7. Monochrome B&W **Gear** settings icon
  8. Monochrome B&W **Eye** visibility icon + **`⌘` Hotkey** pill
- **Canvas Interactions (Main Window):**
  - **Double-click single object:** Opens that object's settings panel (if it has one).
  - **Double-click with multiple objects selected:** Opens the **Compositing** panel.
  - **Right-click menu:** Includes **`Edit Settings...`** (single object with settings), **`Edit Crop`** / **`Finish Crop`** / **`Revert Crop`**, Cut/Copy/Duplicate, Z-order, Lock/Unlock, and destructive **`Delete`** (deletes single unselected object or all selected unlocked objects, undoable via `⌘Z`).
- **Drag-to-Trash Deletion:** Dragging any layer(s) onto the Trash icon highlights it red and deletes immediately without confirmation (undoable with `⌘Z`).
- **Unified Sticky Floating Settings Panels (All Settings Converted from Modals to Panels):**
  - Every object settings window is a resizable floating `NSPanel` with:
    - Dynamic title bar displaying the edited layer/target name (e.g. `Text Settings for Layer <LAYER_NAME>`, `Green Screen for Layer <LAYER_NAME>`, `Crop for Layer <LAYER_NAME>`, `Size & Position for Layer <LAYER_NAME>`, `Movie Settings for Layer <LAYER_NAME>`).
    - Live preview updates while editing.
    - Sticky layer lock: selecting a non-compatible layer keeps the current target active; selecting another compatible layer or closing with unapplied edits prompts **Discard / Apply** (`Apply` default).
    - Standard action footer: **`Revert ⌘R`** (restores pre-edit state, keeps panel open), **`Discard - esc`** (reverts & closes panel), **`Apply ⇧⏎`** (commits & closes panel).
    - Synchronized `⌘Z` Undo (`appState.undoRevision`).
  - **Text Settings (`TextSettingsWindowView`):** WYSIWYG `NSPopUpButton` font picker rendering each font in its own typeface + `▲`/`▼` wrap-around font stepper buttons, per-selection Size (`10…240 pt`), Bold / working Italic (native trait + `.obliqueness` fallback) / Underline / Strikethrough, Text Color, Alignment, Line Height, expanded **Drop Shadow** (Angle, Size, Offset, Intensity `0–200%`), Background Box + Opacity, and right-aligned native macOS **Emojis** button.
  - **Green Screen (`GreenScreenSettingsWindowView`):** Dual-target sticky panel supporting both **Compositing layers** (Camera PiP, Movie, GIF, Static Image, Desktop) and **Camera Effects** (`Camera effect for <CAMERA_NAME>`).
  - **Crop (`LayerCropSettingsWindowView`) & Size & Position (`LayerSizeSettingsWindowView`):** Sticky panels with Top/Left/Right/Bottom/Width/Height arrow-steppable fields, Aspect Ratio Lock, 1-click **`Clear Crop`**, and live canvas updates (complementing on-canvas Crop Mode + `⌘⌥`-drag instant crop and Inspect inline `X/Y/W/H` fields).
  - **Movie Settings (`MovieLayerSettingsWindowView`):** Sticky panel with timeline scrub slider, Rewind, Play/Pause, Stop, loop/audio flags.
- **Layer Hotkey Behavior:** Movies pause/unpause playback; Animated GIFs start/restart from frame 0; all other layers toggle visibility.

### D. Camera Effects & Green Screen (Chroma Key)

- **Per-Scene Camera Effects:** Stored in `Scene.cameraEffects[deviceID]` (falling back to `Profile.cameraEffects[deviceID]`), with an undoable **`Apply to All Scenes`** button.
- **Unified `Immediate` vs `On Apply` Staging:**
  - **`Immediate` mode:** Edits preview live on the main canvas and are made permanent on **`Apply ⇧⏎`** (or reverted with **`Revert`** / **`Reset All`**).
  - **`On Apply` mode:** Edits preview strictly inside the Camera Effects panel's live preview card (throttled for efficiency) and only update the main canvas when **`Apply ⇧⏎`** is clicked.
  - Working **`Reset All`**, **`Revert`**, and **`Apply ⇧⏎`** (`Shift-Return` shortcut) footer buttons.
- **Camera Effects Panel Sections:**
  1. **Camera Picker** (top)
  2. **Collapsible `Digital Zoom`:** Toggle, `Immediate | On Apply` segmented control, `100…400%` arrow-steppable slider/box, live 16:9 drag-to-pan preview (double-click to center).
  3. **Collapsible `Picture Settings`:** Brightness, Temperature, Tint, Saturation, Gamma (`-100…100` arrow-steppable boxes).
  4. **Collapsible `Green Screen` Summary Row:** Shows Enabled toggle, key color swatch, and **`⚙️` gear icon** that opens the shared sticky **Green Screen Settings** panel targeting `Camera effect for <CAMERA_NAME>`.
  5. **Effects & Orientation:** Black & White, Sepia Tone, Blur Effect + Amount (`0…100`), Mirror Horizontally, Rotate (`+90°`/click), and **Apply to All Scenes**.
- **Green Screen Engine (`ChromaKeyConfig`):**
  - GPU-accelerated 3D color cube LUT (`CIColorCubeWithColorSpace`) in YCbCr chroma space with **`Transparent | Blur Background`** mode, opaque-only Key Color picker, Green (`#00B140`) & Blue (`#0047BB`) presets, macOS Eyedropper (`NSColorSampler`), Fade Level, Smoothness, Spill Suppression, Blur Level slider, and optional **`Cap output to 1080p30 while active`**.

### E. Per-YouTube-Channel Profiles, Upload Queue, Scheduled Releases & Editable BYOK AI

- **Profiles & OAuth 2.0 (4-Entitlement Sandbox):**
  - Each `Profile` maps to one YouTube channel (including Brand Accounts) using `ASWebAuthenticationSession` + PKCE (`S256`) with reversed iOS Client ID custom URI scheme (`com.googleusercontent.apps.<CLIENT_ID>:/oauth2redirect`), Keychain token storage keyed by `profile.id`, and per-profile Presets.
  - New profiles default to **`"Profile X"`** (never `"Channel X"`).
  - **Preferences → Profiles tab** displays a rich single-line summary under each profile name: `[YouTube icon] <CHANNEL_NAME> • # scenes • Resolution • Recording folder path`.
- **Upload Queue & Draft Workflow:**
  - Stopping a recording creates a persistent `.draft` item (no automatic upload). Narrow 4pt split divider, persistent dim highlight on the active item, `"Discard Edits?"` guard (retaining transcripts, generated thumbnails, and presets), **`Save Draft` (`⌘⌥S`)** (defers file rename until saved), **`Revert Changes`**, `Rec MM min SS sec ago` timestamps, 100-char Video Title counter, live YouTube illegal-text Description highlighter (`chars`), and Presets + Default checkboxes for Description, Category, Tags, and Thumbnail Prompt.
  - **Scheduled Release Date (`YouTubePrivacyStatus.scheduled`):**
    - Selecting **"Release at Future Date"** in the Privacy picker reveals a scheduling block directly below Privacy with a **Calendar date picker**, **Time picker**, and arrow-steppable **`Days / Hours / Minutes from now`** numeric offset fields (minimum 1 minute, valid future dates only).
    - Uploads send `status.privacyStatus = "private"` along with ISO-8601 UTC `status.publishAt` to YouTube Data API v3.
  - **Multi-Line Resize Grip (`VerticalResizableBox` / `ResizablePlainTextEditor`):** All multi-line text editors (AI Thumbnail Prompt, Video Description, AI Draft editors, Prompt Script editor) include a bottom-right drag-to-resize grip.
- **On-Device Transcription, AI Draft Editor & Editable Auto-Thumbnail Prompts (BYOK):**
  - Top header order: **`✨ Thumbnail & Auto-AI ⚙️`** to the left of the AI Key selector.
  - **AI Processing Progress Icons:** Incomplete (`circle`) / Working (spinner) / Completed (`checkmark.circle.fill` green) status indicators to the left of both **`Transcribe & Draft Metadata ⌘T`** and **`Auto-Generate AI Thumbnail ⌘⌥G`**.
  - **AI Metadata Draft Editor (`AIMetadataDraftEditorSheet`):** Opened via **`⚙️`** to the right of **`Transcribe & Draft Metadata ⌘T`**. Displays editable fields with char counters and **Save File… / Load File…** (with char-limit validation) for:
    - **Video Title** (`Set as Video Title`)
    - **Video Description** (`Set as Video Description`)
    - **Video Synopsis** (`Add Synopsis to AI Thumbnail Prompt` — appends, does not replace)
    - **Transcription** (larger resizable text box)
  - **Per-Provider Editable Auto-Generate AI Thumbnail Prompt Scripts (`AutoThumbnailPromptEditorSheet`):**
    - Both Gemini and OpenAI start from the same built-in default (`AIThumbnailGenerator.defaultAutoThumbnailPromptScript`), and each provider can be customized independently at 4 levels:
      **`This Video Override` → `Profile Default` → `Global Default` (`UserDefaults`) → `Built-in App Default`**.
    - Opened via **`⚙️`** to the right of **`Auto-Generate AI Thumbnail ⌘⌥G`** in Queue (`allowThisVideoOnly: true`) or to the right of each **`Get Key`** button in **Preferences → AI & Thumbnails** (`allowThisVideoOnly: false`, hiding `"Apply to This Video Only..."` and removing `"(but not this one)"` from confirmation alerts).
    - Buttons: `Apply to This Video Only...` (Queue only, OK applies & closes), `Apply to Future Videos in Profile...` (OK applies & keeps open), `Apply to All Future Videos Globally...` (OK applies & keeps open), `Reset to Default`, `Revert`, `Cancel`.
  - **Top Thumbnail Box & Manual Prompt Mode (`Generate AI Thumbnail ⌘G`):**
    - 16:9 aspect-ratio warning, `> 1280×1280` Reduce / Import As-is (`_reduced` saved alongside video), hover path display, right-click `Remove Image` & `Reveal in Finder…`, movie `HH:MM:SS:ff` frame picker, 1–10 numbered reference images, and 1–5 generated variations.

---

## 4. Window Architecture & Menu Layout

### Main Studio Window (Single Instance, Always Open & Non-Closable)
- Declared as single-instance `Window("CamSlamm", id: CamSlammWindowID.main)` with `CommandGroup(replacing: .newItem) {}` so **`New CamSlamm Window` is removed** from the File menu.
- `.closable` is removed from its `styleMask`; `⌘W` never closes it.
- Dynamic title bar: **`CamSlamm • <PROFILE_NAME>`**.
- **Top Left:** Active **Scene Selector** dropdown.
- **Top Center:** Primary **Source Mode** segmented control (`Blank`, `Camera`, `Screen`, `Composite`).
- **Top Right:** Toolbar buttons — **Scenes (`⌘[`)**, **Sound Levels (`⌘=`)**, **Sound Effects (`⌘'`)**, **Compositing (`⌘]`)**, **Camera Switcher (`⇧⌘;`)**, **Camera Effects (`⌘;`)**, **Upload Queue (`⇧⌘U`)**, and **Preferences (`⌘,`)**.
- **Center:** Dynamic 16:9 / 9:16 live composited preview canvas with drag/resize/crop handles, snap guides, double-click settings, and right-click context menu (including **`Delete`**).
- **Bottom Bar:** **Record / Pause**, timer, **Profiles** pop-up (`New Profile...` → `Profile X`, `Save Profile to file...`, `Open Profile from file...`, `Manage Profiles & YouTube...`), Upload Queue badge, and **Preview Mode / Cancel Edits (`⌘-esc`) / Publish (`↵`)**.

### Menus
- **`CamSlamm` Menu:** Includes **`Check for Update...`** (`AppUpdateChecker`, queries iTunes Lookup API + TestFlight receipt detection, opens Mac App Store / TestFlight safely).
- **`File` Menu:** Recording controls, Preview Mode, Save Still Photo, Upload Queue, **`New Profile...`** (`Profile X`), **`Choose Profile...`** (opens Preferences → Profiles), **`Save Profile to file...`**, **`Open Profile from file...`**, and **`Close Window` (`⌘W`)**.

### Floating Utility Panels (`FloatingPanelManager` + `NonEscClosablePanel`)
- All floating panels subclass `NSPanel`: **`Esc` never closes panels** (only `⌘W` or close button; sticky settings panels intercept `Esc` for `Discard - esc`), and **right-clicking inside any panel raises it to the front**.
- Registered floating panel IDs (`CamSlammWindowID`):
  - `scenes`, `overlays`, `soundLevels`, `soundEffects`, `cameraSwitcher`, `cameraEffects`
  - Sticky settings panels: `textSettings`, `greenScreen`, `cropSettings`, `sizeSettings`, `movieSettings`, `sceneTransitions`
- **Window Layout** save/restore + **Move All Windows To** + **Hide Window Controls** (hold `fn` or `⌃⌥H`).

---

## 5. Keyboard Shortcuts (Verified Conflict-Free as of Build 51)

Implemented via SwiftUI `.commands { }`, `KeyboardShortcutMonitor`, `NonEscClosablePanel.onKeyDown`, and validated by `AppState.builtInHotkeyConflictDescription`.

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

### Edit Menu & Sticky Settings Panels
| Action | Shortcut |
|---|---|
| Undo / Redo *(syncs open sticky settings panels)* | `⌘Z` / `⇧⌘Z` |
| Cut / Copy / Paste / Select All | `⌘X` / `⌘C` / `⌘V` / `⌘A` |
| Paste as Overlay / Settings / Text Style | `⇧⌘V` / `⌥⌘V` / `⌃⇧⌘V` |
| Search Active Window | `⌘F` |
| Overlay Bigger / Smaller | `⇧⌘=` / `⌘-` |
| Nudge Selected Layer (1% canvas) | `⇧` + Arrow Keys |
| Sticky Settings Panels (Text, Green Screen, Crop, Size, Movie, Scene Transitions) | `Revert ⌘R` / `Discard - esc` / `Apply ⇧⏎` |
| Camera Effects Panel Apply | `Apply ⇧⏎` |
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
| Scenes / Compositing / Sound Levels / Sound Effects | `⌘[` / `⌘]` / `⌘=` / `⌘'` |
| Camera Effects / Camera Switcher | `⌘;` / `⇧⌘;` |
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
  - `profiles.json` — Profiles, scenes, folders, layers, camera effects, chroma key, presets, per-provider auto-thumbnail prompts, echo cancellation preferences, sound effects
  - `upload_queue.json` — Persistent `UploadQueueItem` array (including `scheduledPublishAt`, `aiDraft*`, `customAutoThumbnailPrompts`, and resumable session URIs)
  - `thumbnails/` — Cached `1280×720` JPEG thumbnails
  - `UserDefaults` — Global per-provider Auto-Generate AI Thumbnail prompt defaults (`com.camslamm.globalAutoThumbnailPrompts.v1`), saved window layouts, panel frames
  - Keychain (`com.camslamm.app`) — Per-profile OAuth tokens + BYOK API keys (`gemini_api_key`, `openai_api_key`)

---

## 7. Current Swift Data Models (v4 — Build 54)

All persisted models implement backward-compatible `Codable` (`decodeIfPresent` defaults) so older user profiles load without migration loss. Canonical source: [`CamSlamm/Models/CamSlammModels.swift`](../CamSlamm/Models/CamSlammModels.swift).

- **`VideoResolution`:** `.fhd1080p30`, `.fhd1080p60`, `.uhd4K30`, `.youtubeShort1080x1920p30`, `.youtubeShort1080x1920p60` (note: display label is `.rawValue`, not `.displayName`)
- **`Profile`:** `resolution`, `codec`, `container`, `scenes`, `sceneFolders`, `globalLayers`, `cameraEffects`, `microphoneEchoCancellation`, `soundEffectFolders`, `soundEffects`, `outputFolderBookmark`, `youtubeChannel`, `autoTranscribeAfterRecording`, `autoGenerateThumbnailAfterTranscription`, `preferredAIProvider`, `videoDescriptionPresets`, `videoTagsPresets`, `thumbnailPromptPresets`, `autoThumbnailPrompts: [String: String]` + default preset IDs
- **`Scene`:** `id`, `name`, `isLocked`, `folderID`, `hotkey`, `sourceMode`, `primaryCameraDeviceIDs`, `primaryVideoBookmark`, `layers`, `audioMix`, `includeSystemAudio`, `systemAudioGain`, `inTransition`, `outTransition`, `cameraEffects`, `blankColorHex` (default `"#000000"`)
- **`SceneTransitionKind`:** `.none`, `.crossDissolve`, `.fade`, `.slideLeft`, `.slideRight`, `.slideUp`, `.slideDown`
- **`CameraEffectConfig`:** `isDigitalZoomEnabled`, `zoom`, `panX`, `panY`, `cropTop/Bottom/Left/Right`, `isMirrored`, `brightness`, `temperature`, `tint`, `saturation`, `gamma`, `isBlackAndWhite`, `isSepiaTone`, `isBlurEnabled`, `blurAmount`, `rotationQuarterTurns`, `chromaKey`
- **`ChromaKeyConfig`:** `isEnabled`, `mode` (`.transparent` | `.blurBackground`), `keyColorHex` (opaque `#RRGGBB`), `fadeLevel`, `smoothness`, `spillSuppression`, `blurAmount`, `capOutputTo1080p30`
- **`LayerDropShadowConfig`:** `isEnabled`, `colorHex` (opaque `#RRGGBB`), `angle` (`0…360°`), `blurRadius` (`0…100px`), `offset` (`0…100px`), `intensity` (`0…200%`)
- **`VideoLayer`:** `id`, `name`, `sourceType` (`.camera`, `.screenShare`, `.image`, `.video`, `.text`, `.shape`), `frame`, `cropInsets: LayerCropInsets`, `zIndex`, `isVisible`, `isLocked`, `opacity`, `cornerRadius`, `rotationDegrees`, `borderWidth`, `borderColorHex`, `enterTransition`, `exitTransition`, `hotkey`, `shapeKind: LayerShapeKind` (`.rectangle` | `.circle`), `chromaKey: ChromaKeyConfig`, `dropShadow: LayerDropShadowConfig`
- **`TextOverlayStyle`:** `fontName`, `fontSize`, `textColorHex`, `backgroundColorHex`, `horizontalPadding`, `verticalPadding`, `alignment`, `isLowerThird`, `richTextRTFData`, `lineHeightMultiple`, `hasDropShadow`, `dropShadowAngle`, `dropShadowBlurRadius`, `dropShadowOffset`, `dropShadowIntensity`
- **`UploadQueueItem`:** includes `privacyStatus` (`.private`, `.unlisted`, `.public`, `.scheduled`), `scheduledPublishAt: Date?`, `transcript`, `aiDraftTitle`, `aiDraftDescription`, `aiDraftSynopsis`, `customAutoThumbnailPrompts: [String: String]?`

---

## 8. CI/CD Build & Release Pipeline

- **Build Tooling:** [`project.yml`](../project.yml) (XcodeGen) → `CamSlamm.xcodeproj` generated dynamically in CI. Current version: `MARKETING_VERSION: "0.1.1"`, `CURRENT_PROJECT_VERSION: "54"`.
- **CI ([`.github/workflows/ci.yml`](../.github/workflows/ci.yml)):** Runs on `macos-26` (arm64, Xcode 26.6) on every push to `main`: builds & runs `CamSlammTests` and uploads an unsigned `CamSlamm.app` preview artifact.
- **Release ([`.github/workflows/release.yml`](../.github/workflows/release.yml)):** Manual `workflow_dispatch` on `main` (`gh workflow run release.yml --ref main`): installs signing certificate & provisioning profile, archives, exports Mac App Store `.pkg`, and uploads directly to App Store Connect.

---

## 9. Shipped Build History (Builds 1–54)

- [x] **Builds 1–19 (Modules 0–5):** Core scaffold, multi-cam/multi-mic capture, GPU compositor, fragmented `.mov` recorder, OAuth + resumable YouTube uploader, on-device transcription + BYOK AI thumbnails, Ecamm-parity multi-window workspace, StoreKit 2 paywall.
- [x] **Builds 20–30:** Live editing while recording + Preview Mode (`⌘-esc` / `↵`); Upload Queue overhaul (4pt divider, Discard Edits guard, `Save Draft ⌘⌥S`, `Revert Changes`, Presets, 16:9 / `1280×1280` thumbnail guards, Auto-Generate vs Manual AI thumbnails); Non-destructive Crop Mode (`⌘⌥`-drag) + Inspect `X/Y/W/H` steppers.
- [x] **Builds 31–42:** `Close Window ⌘W`; 1-level Scene Folders & Option-copy; Scene hotkeys (`⌘⌥1–0`) & In/Out transitions (`Cross Dissolve`, `Fade`, `Slide`); Hardware (`VoiceProcessingIO`) + 48 kHz Bluetooth/multi-mic safe Accelerate `vDSP` Software AEC (`SoftwareEchoCanceller`); aligned 8-column Compositing rows with mini previews & monochrome icons; Camera Effects panel; Sound Levels segmented meter & square `MUTE` buttons; Circle/Oval shape; drag-to-trash layers; Movie/GIF playback controls & hotkeys; Rich Text panel; `NonEscClosablePanel`; GPU 3D LUT Green Screen + `1080p30` cap.
- [x] **Build 43:** Canvas `Edit Settings...` & single/multi double-click; Compositing row double-click; WYSIWYG font picker + `▲`/`▼` wrap-around steppers; Italic fix (`.obliqueness` fallback); expanded Drop Shadow (Angle, Size, Offset, Intensity `0–200%`); sticky Text Settings panel (`Revert ⌘R` / `Discard` / `Apply ⇧⏎`); Green Screen button fix.
- [x] **Build 44:** Text Settings `Discard - esc`, dynamic title `Text Settings for Layer <LAYER_NAME>`, synchronized `⌘Z` undo (`undoRevision`); unique per-type layer names (1–128 chars) + duplicate rename modal alert staying in rename mode; Green Screen floating panel; right-click raises floating panel; Main Window title `CamSlamm • <PROFILE_NAME>`.
- [x] **Build 45:** Converted Crop, Size & Position, and Movie Settings to sticky floating panels; dual-target Layer vs Camera Effect mode in Green Screen panel; Camera Effects unified `Immediate` vs `On Apply` staging + `Reset All` / `Revert` / `Apply ⇧⏎`; 9:16 Vertical YouTube Short (`1080×1920` 30fps & 60fps) + dynamic Live Canvas aspect ratio.
- [x] **Build 46:** Queue Scheduled Release Date (`YouTubePrivacyStatus.scheduled` + `publishAt` + Calendar/Time/Offset UI); `✨ Thumbnail & Auto-AI ⚙️` header; reusable bottom-right Resize Grip multi-line editors; AI processing status icons; `AIMetadataDraftEditorSheet` with Save/Load File & char limits.
- [x] **Build 47:** Editable per-provider (`Gemini` & `OpenAI`) Auto-Generate AI Thumbnail prompt scripts with 4-level hierarchy (**This Video → Profile → Global → App Default**) + Queue & Preferences `⚙️` entry points.
- [x] **Build 48:** Main Window canvas right-click **`Delete`**; Scenes Panel `⌘` hotkey icon, multi-scene selection (`⌘`/`⇧`) + undoable drag-to-trash, updated Save/Load scene file menus, right-click unique **`Rename Scene...`**, double-click to open sticky resizable **`SceneTransitionsSettingsWindowView`** (`A`/`B` preview, hidden progress bar on Cut).
- [x] **Build 49:** Preferences → AI & Thumbnails prompt editor confirmation copy polish (removed `"(but not this one)"`).
- [x] **Build 50:** Mac App Store & TestFlight–safe **`CamSlamm → Check for Update...`** (`AppUpdateChecker` + iTunes Lookup API).
- [x] **Build 51:** Single-instance Main Studio `Window` (removed `"New CamSlamm Window"`); default new profile name **`"Profile X"`**; File menu **`Choose Profile...`** + `Save Profile to file...` / `Open Profile from file...`; Preferences Profiles tab rich summary row.
- [x] **Build 52:** `Save Still Photo Frame...` appends sanitized profile name (`CamSlamm_Frame_<Profile_Name>.png`); silent background update check on launch (alerts only when an update is available).
- [x] **Build 53:** Top-middle **Camera** & **Screen** tab icons; clean **Blank / Camera / Screen** views hiding both scene & global layers with dark grey outer letterbox across all 4 modes; Blank right-click **`Set Blank Color...`** (opaque macOS color picker modal + `Scene.blankColorHex`); Camera double-click Switcher & right-click `Show Camera Effects` / `Show Switcher`; Screen right-click `Choose different screen or window...` / `Stop sharing screen / window`.
- [x] **Build 54:** Universal GPU **Drop Shadow** (`LayerDropShadowConfig`) on all non-text composite layers + Compositing Inspect row + sticky **`LayerDropShadowSettingsWindowView`** panel (`CamSlammWindowID.dropShadowSettings`, keeping text drop shadow in Text Settings); single-file HTML user guide [`docs/USER_DOCS.html`](USER_DOCS.html) linked from **Help → CamSlamm Help**.
- [x] **Build 55:** Sticky **`LayerTransitionsSettingsWindowView`** panel (`CamSlammWindowID.layerTransitions`) + Compositing row `app.translucent` icon, 6 Newton-Raphson cubic-bezier curves (`Linear`, `Ease`, `Ease-Out`, `Ease-In`, `Ease-In-Out`, `Overshoot (Back)` with unclamped Slide overshoot and clamped Fade opacity), `SS.ss` duration field, independent blue-square `car.fill` on black stage live previews, and `LayerAnimationTracker` completion callbacks.
- [x] **Build 56:** Custom `TransitionEasing.custom(CubicBezierCurve)` (`Custom - Cubic-Bezier (A, B, C, D)`), interactive 2-handle **`CubicBezierCurveEditorSheet`** (gear button next to Transition Curve menu, overshoot/anticipation graph + 4 numeric inputs + live Car preview), global named **`TransitionCurvePreset`** persistence (`Save / Rename / Delete`), and portable `.camslammcurve` file import/export.
- [x] **Build 57:** UUID-safe **`LayerActionConfig`** on `VideoLayer`, Compositing row `dock.arrow.down.rectangle` icon + sticky **`LayerActionsSettingsWindowView`** panel (`CamSlammWindowID.layerActions`, `Transition missing.` warning banner), canvas Option-click (without selecting), runtime triggers (Option-Click, Scene Opened/Exited after transitions, End of In/Out Transition, End of Movie/GIF Playback), 8-hop loop protection, and global **`⌘.`** Stop All Actions, Transitions & Recent Sound Effect.
- [x] **Build 58:** Zero-lag scrubbable **`TransitionScrubProgressBar`** synced directly to display refresh rate in both Layer Transitions (In/Out & Custom Curve Editor) and Scene Transitions panels; `FloatingPanelManager.isPanelVisible(_:)`, `didBecomeKeyNotification` handler re-registration, `Unapplied edits` header indicator, and deferred main-actor Apply/Discard prompting when switching layers in Layer Transitions & Layer Actions.
- [x] **Build 59 (Experimental Performance & Compositing FPS Optimization):** Zero-copy `IOSurface` → `CALayer` preview surface (**`LivePreviewSurfaceController`** + **`LivePreviewLayerView`**, eliminating 60fps `CIContext.createCGImage` GPU→CPU readbacks and 60fps SwiftUI `LiveCanvasView`/`OverlayHandleBox` diffing, plus window-occlusion frame skipping); `autoreleasepool` per 60fps render tick; single shared Metal `CIContext` (`SharedCompositorContext`) across live & preview compositors; pre-rasterized static layer bitmap cache (`.text`, `.shape`, static `.image` with baked crop, corner radius, border, rotation, chroma key & drop shadow) + bounded caches for rounded-rect masks, borders, and circle shapes; dirty-tracked idle GPU skipping for static compositions with cached `CVPixelBuffer` reuse during static recording (`CompositorPerformanceMetrics`).
- [x] **Build 60:** App Menus & Main Window Layer Context Menu overhaul — Edit menu dynamic `Finish Crop`/`Finish Size`, `Make Layer Larger`/`Smaller`, Composite-mode singular/plural `Move Layer(s) Up/Down` (`⌘[`/`⌘]`), `Send Layer(s) to Front/Back` (`⇧⌘[`/`⇧⌘]`), and `Hide/Show Layer(s)` (`⇧⌘H`, works on locked layers, preserving macOS `⌘H`); Scene menu explicit `... to File...` / `... from File...` labels; `Camera & Sound` menu with `Show Sound Effects` & `Show Sound Levels`; Window menu shortcuts (`Scenes` `⌥⌘[`, `Compositing` `⌥⌘]`, `Sound Levels` `⌘'`, `Sound Effects` `⌘=`, `Text Settings` `⌘T`; Upload Queue `Transcribe & Draft Metadata` moved to `⇧⌘T`); Main Window right-click menu adds `Edit Layer`, `Edit Settings`, `Edit Size`, `Paste`, `Hide Layer` (`⇧⌘H`), `Send Layer to Front/Back`, and displays keyboard shortcuts on all items.
- [x] **Build 61:** Upload Queue per-Profile presets across all 4 sections (**`Video Title`**, **`AI Thumbnail Prompt`** migrated from global storage, **`Tags`**, and **`Video Content Description`**) — added **`Rename this preset...`**, **`Save to text file...`**, **`Load from text file...`**, case-insensitive section uniqueness validation, and collision-free auto-naming (`"Video Title X"`, `"AI Thumbnail Prompt X"`, `"Tags X"`, `"Video Content Description X"`).
- [x] **Build 62:** Resizable **`AI Generated Metadata Drafts`** and **`Auto-Generate AI Thumbnail Prompt`** modals (`ResizableSheetWindowAccessor`); timestamped (`[MM:SS]` / `[HH:MM:SS]`) on-device transcription in [`AppleSpeechTranscriptionService`](../CamSlamm/Services/AI/TranscriptionService.swift); gear button next to **`AI Generated Metadata Drafts`** opening the resizable global **`AIMetadataPromptEditorSheet`** (with warning banner, `Reset to App Default`, `Revert`, `Cancel`, `Apply Globally`); replaced deprecated `gemini-2.5-flash` with **`gemini-3.5-flash-lite`** + automatic HTTP 404 free-tier model fallback (`gemini-2.5-flash-lite`, `gemini-2.0-flash`) and upgraded chapter-timestamp metadata prompt.
- [x] **Build 63:** Standardized keyboard shortcut display sequence (**`⌘` → `⌥` → `⇧` → `⌃` → Key**) across `SoundEffectHotkey.displayString`, toolbar tooltips, buttons, badges, and [`docs/USER_DOCS.html`](USER_DOCS.html); updated Main Window **Record/Stop** button to default `.bordered` style (so the red record dot stays crisp) with inline **`⌘⌥⇧N`** shortcut and **Pause/Resume** button with inline **`⌘P`** shortcut.
- [x] **Build 64:** Text Edit Panel (`TextSettingsWindowView`) — added right-aligned **`Background Preview:`** label, **`Checkerboard`** checkbox (Photoshop-style white & light-grey tiled `Canvas` backdrop), and **`Background`** color picker on Row 2 of the formatting bar; persisted via `@AppStorage` (`TextEditorBackdropPreferences`) as editor-only preview controls (auto-unchecking Checkerboard when a solid Background color is picked).
- [x] **Build 65:** Main Window Composite Canvas — two-pass Z-ordering (`OverlayBodyBox` + `OverlaySelectionHandlesView`) so selection handles and edges always take priority over intersecting objects when `Shift` is not held; `Shift`-click toggles individual object selection (`AppState.handleCanvasLayerClick`); cleared toolbar focus highlighting (`.focusEffectDisabled()` + `makeFirstResponder(nil)` on canvas interaction); synchronized multi-object body drag, handle/edge resize (`LayerResizeMath.resizedFrames`), crop (`LayerCropMath.croppedInsetsMap`), and arrow-key nudge (`AppState.nudgeSelectedOverlay`). Size Panel (`LayerSizeSettingsWindowView`) — added **Location (Upper-Left)** `X` & `Y` fields (`LayerGeometryMath.translatingLocation`) and a 4-way nudge button cluster (1 px click, `Shift`-click ×10 via `LayerGeometryMath.nudgingLocation`).
- [x] **Build 66:** Text Settings Panel (`TextSettingsWindowView` / `TightBackgroundTextView`) — renamed Row 2 background preview picker label to **`Color`** and rendered the layer's background box tightly around single-line or multi-line text (`layoutManager.usedRect`) instead of filling the entire editor box. Preview Mode — fixed **`⌘-esc`** cancel (removed duplicate view-level shortcut collision, hardened `KeyboardShortcutMonitor`, and restored `previewPreProfilesSnapshot` in `cancelPreviewMode`) and updated banner text to `PREVIEW MODE — Press ⌘⏎ to Publish Live, or ⌘-esc to revert all edits`. Recording Controls & Menus — split **`Start Recording`** (`⌘⌥⇧N`) and **`End Recording`** (`⌘⌥N`); while recording, Main Window shows **`Pause`/`Resume`** (`⌘P`) + **`End Recording`** (`⌘⌥N`).
- [x] **Build 67:** **Live Monitor Panel (`LiveMonitorWindowView`)** — zero-copy `IOSurface` floating panel (`CamSlammWindowID.liveMonitor`) strictly locked to the Published/Live recording feed (`onLiveFrame`), resizable down to **320 pt** width with exact aspect-ratio locking (`LiveMonitorPanelGeometry` + `FloatingPanelManager.windowWillResize`); top bar showing **`Previewing` / `Published` • `Not Recording` / `Recording` / `Paused`** with status icons and a **`Cue Preview audio to headphones`** checkbox routing staged Preview-only audio sources to headphones via `AudioMixerEngine.setPreviewAudioRouting` without ever entering the recorded live mix; added SF Symbols **`tv`** button left of **`Queue`** in Main Window and **`Live Monitor`** in the **`Window`** menu.
- [x] **Build 68:** Main Window layer selection & title bar — single unmodified click deselects all other layers and selects only the clicked layer (`handleCanvasLayerClick`, while preserving multi-selection on body drag and keeping two-pass handle/edge priority); unmodified **`esc`** deselects all selected layers (`CanvasHotkeyAction.deselectAllLayers`); Main Window title bar now displays `CamSlamm • <PROFILE_NAME> • <RECORDING_RESOLUTION>` (e.g., `CamSlamm • Man Free World • 1080p 30fps`) via `VideoResolution.titleDisplayString`.
- [x] **Build 69:** Preview `⌘-esc` fix (always-registered `Cancel Preview Edits` menu item + MainActor dispatch in `KeyboardShortcutMonitor`); Main Window top-center Source Mode tabs (`Blank`/`Camera`/`Screen`/`Composite`) with per-tab shortcut tooltips; top-left Scene pop-up showing assigned scene hotkeys plus **`Previous Scene`** (`⌘←`), **`Next Scene`** (`⌘→`), and **`Last Scene Used`** (`⌘⌫`); **`Window → Live Monitor`** assigned **`⌘⇧E`** (and updated Main Window `tv` tooltip); **`SceneHotkeySheet`** `Cancel` button (`esc`) reverting edits; exclusive **`Primary`** mic button in **Sound Levels** (`Scene.primaryMicrophoneDeviceID`) with **`⚠️ Primary Mic Muted`** warnings next to the Main Window recording timer and on a dark pill at the bottom of **Live Monitor**.
- [x] **Build 70:** Cross-scope multi-selection (`AppState.selectedLayerScopesByID` + `selectedScopedLayersInDisplayOrder`) — users can now multi-select layers simultaneously across **Show in Current Scene** (`.scene`) and **Show in All Scenes** (`.global`) with synchronized drag, resize, crop, nudge, hide/show, duplicate, and delete, while Z-order commands (`Send to Front/Back`, `Move Up/Down`) stay within each layer's respective section; differentiated Main Window selection handles: **solid green circles** for Current Scene layers and **green hollow circles filled with black** for All Scenes layers.
- [x] **Build 71:** App Menus & tooltips — added **`Source → Composite Mode`** (`⌘⇧C`, updated top-center `Composite` tab tooltip); renamed **`Window → Live Monitor`** to **`Live Monitor Window`** with **`⌘E`** (updated Main Window `tv` tooltip and built-in shortcut table).
- [x] **Build 72:** Core RTMP/RTMPS Live Streaming Engine + Adaptive Bitrate (ABR) + Simultaneous Local Co-Recording — hardware `VTCompressionSession` H.264 encoder (on-the-fly bitrate updates, 2s keyframes, no B-frames) + hardware `AudioConverter` AAC-LC 48 kHz stereo encoder fed in parallel from `onLiveFrame` and `onMixedAudioBlock`; native `Network.framework` RTMP/RTMPS publisher with AMF0 codec, FLV muxer, chunk framing, RTT/send-buffer telemetry, and 12-attempt (~60s) auto-reconnect; 2-second ABR controller (`StreamABRController`) with smooth bitrate/FPS degradation (never starving audio) and auto-recovery; per-Profile `StreamConfig` + Keychain Stream Key storage; `StreamSetupSheetView` (platform presets, 3-choice Quality selector, default-ON local co-recording, optional collapsed Advanced bitrates), Main Window `Go Live` button / **Stream Health Pill** / `End Stream` confirmation dialog, and **`Stream`** menu (`Go Live...` `⌘⌥⇧L`, `End Stream...` `⌘⌥L`).
- [x] **Build 73:** One-Click YouTube Live + Pre-Stream Connection Speed Test — `YouTubeLiveService` (`liveBroadcasts.insert` + `liveStreams.insert` + `liveBroadcasts.bind` + `liveBroadcasts.transition` + 10s `videos?part=liveStreamingDetails` live viewer count polling + `https://www.googleapis.com/auth/youtube` OAuth scope + friendly 403 error guidance); `StreamConnectionTester` (5–8 s RTT/jitter & upload bandwidth probe applying the ~65% safety headroom table with Green/Yellow/Red readiness badge and one-click **"Use Recommended"** preset application); `StreamSetupSheetView` **YouTube Live (One-Click)** vs **RTMP / Custom** mode switcher; Main Window **Stream Health Pill** live viewer count (`👁 N`) + one-click **Open Live Broadcast on YouTube** button; and **`Stream → Test Connection...`** (`⌘⌥T`).
- [x] **Build 74:** Live Comments Panel & YouTube Chat Overlay Layer — `YouTubeLiveService.fetchLiveChatMessages` (polling `liveChat/messages` respecting `pollingIntervalMillis` & `nextPageToken`, supporting regular messages, Host/Mod/Member badges, Super Chats & Super Stickers, plus manual YouTube Live URL / Video ID connect for Custom RTMP streams); native GPU-cached `LiveChatOverlayRenderer` supporting both a **Scrolling Live Chat Layer** (`SourceType.liveChat(LiveChatLayerConfig)`) and **Ecamm-style Click-to-Highlight Comment Cards** composited directly above the live feed across all source modes; floating **`LiveCommentsPanelView`** (`Window → Live Comments Window` `⌘⌥C`, `Stream → Show Live Comments`, plus Compositing panel `+ Live Chat` toolbar/context menu & sample test comments).
- [x] **Build 75:** Web Widget Layer (Ecamm Live / OBS HTML-JS Widget Support) — `SourceType.webWidget(WebWidgetLayerConfig)` backed by offscreen transparent `WKWebView` capture (`WebWidgetLayerLoader`) supporting both remote HTTPS/HTTP URLs and security-scoped local `.html` widget files (with sibling asset read access), throttled 1–30 fps snapshot capture with fast pixel-fingerprint static caching, optional custom CSS, and `window.obsstudio` / `window.ecamm` compatibility shims; floating **`WebWidgetSettingsWindowView`** (`CamSlammWindowID.webWidgetSettings`) and Compositing panel **`+ Web Widget`** toolbar & context menu actions.
- [x] **Build 76 (`v0.3`):** Menu Icons, Audio Mute Warnings & Scene Pop-Up Polish — bumped `MARKETING_VERSION` to `0.3`; converted top-left Scene selector pop-up items (`MainStudioWindowView.sceneMenuButton`) to native right-aligned `.keyboardShortcut(...)` entries; added `square.3.layers.3d` icon to top-center **Composite** tab; added SF Symbol icons across **Source** (`rectangle.inset.filled`, `video.fill`, `display`, `square.3.layers.3d`), **Window** (`rectangle.stack`, `square.3.layers.3d`, `waveform`, `music.note.list`, `character.textbox`, `tv`), and **Camera & Sound** (`video.fill`, `camera.filters`, `pip`, `music.note.list`, `waveform`); renamed **Show Sound Effects/Levels Window**; added dynamic **Mute/Unmute Master Mix Audio** (`⌘⌥M`) and **Mute/Unmute Primary Mic Audio** (`⌘⇧M`); and updated clickable mute warnings in both Main Window and Live Monitor (`⚠️ Primary Mic Muted (⌘⇧M)`, `⚠️ Master Mix Audio is Muted (⌘⌥M)`, `⚠️ Primary & Master Mix Audio is Muted (⌘⌥M / ⌘⇧M)`) to open **Sound Levels** on click.
- [x] **Build 77 (`v0.3`):** Off-Canvas Layer Bounds, Alignment Hint Lines, Size Window Overhaul & Floating Panel `Esc`/`Shift-Return` — removed `0...1` canvas edge clamping across drag, resize, nudge, and `LayerGeometryMath` (allowing negative/off-canvas pixel coordinates); added `LayerAlignmentGuideCalculator` rendering solid yellow canvas-center guides plus 50% transparent dashed peer center/edge guides (cropped-rect and multi-select aware) during drag, resize, and crop; overhauled `LayerSizeSettingsWindowView` with top-left **Location (Top-Left)** label, vertical `X`/`Y` stack on the left, right-side nudge cluster switching `1px`↔`10px` live when Shift is held, **Put Center** rescue button below the nudge cluster, matching light-colored **Size** container with **Lock Aspect Ratio** inside (default `true`) enforced across all 6 inputs (`Top`, `Left`, `Bottom`, `Right`, `Width`, `Height`); and fixed `Esc` (Discard) & `Shift-Return` (Apply) across all floating editor panels via `FloatingPanelManager.handleKeyDownEvent` priority routing in `KeyboardShortcutMonitor`, `NonEscClosablePanel.performKeyEquivalent`, text-field commit/abort guards, and persistent panel handler registration across hide/show reuse.

### Explicitly Out of Scope (Current Release)
- Interview Mode remote guests and 3D perspective transforms.

---

## 10. Agent Handover Guide (For Next Antigravity Agent)

- **User Workflow:** The user follows a strict **"plan then execute"** flow:
  1. When given a feature list, **inspect the relevant files first and present a concise build plan without editing code** (splitting into multiple builds if large).
  2. **Always recommend a model & effort level** (e.g. `Neon / Claude Sonnet`, `Low / Medium / High`) when proposing a build.
  3. Wait for explicit approval (e.g., `"Start Build 52"`) before modifying code.
  4. Increment `CURRENT_PROJECT_VERSION` in [`project.yml`](../project.yml) for each build, add unit tests in [`CamSlammTests/Module5WorkspaceTests.swift`](../CamSlammTests/Module5WorkspaceTests.swift), commit & push to `main`, and **watch GitHub Actions CI (`gh run watch <id> -i 15 --exit-status`) until green** before reporting completion.
  5. Only trigger App Store Connect release (`gh workflow run release.yml --ref main`) when explicitly requested.
- **Key Source Files:**
  - [`CamSlamm/App/CamSlammApp.swift`](../CamSlamm/App/CamSlammApp.swift) — App scenes (`Window`), File/Edit/CamSlamm menus
  - [`CamSlamm/App/AppState.swift`](../CamSlamm/App/AppState.swift) — Central `@Observable @MainActor` state, undo snapshots (`undoRevision`), scene/layer/profile/queue actions
  - [`CamSlamm/App/FloatingPanelManager.swift`](../CamSlamm/App/FloatingPanelManager.swift) — `NonEscClosablePanel` & floating panel lifecycle (`showPanel`, `setPanelTitle`, `setShouldCloseHandler`, `setKeyDownHandler`)
  - [`CamSlamm/Models/CamSlammModels.swift`](../CamSlamm/Models/CamSlammModels.swift) — All `Codable` models (always use `decodeIfPresent` for new properties!)
  - [`CamSlamm/UI/MainStudioWindowView.swift`](../CamSlamm/UI/MainStudioWindowView.swift) — Main window toolbar, live canvas, crop/resize handles, canvas context menu, bottom profiles menu
  - [`CamSlamm/UI/LivePreviewLayerView.swift`](../CamSlamm/UI/LivePreviewLayerView.swift) — Zero-copy `IOSurface` `CALayer` preview surface & `LivePreviewSurfaceController`
  - [`CamSlamm/UI/AuxiliaryWindows.swift`](../CamSlamm/UI/AuxiliaryWindows.swift) — Scenes, Compositing, Sound Levels, Sound Effects, Camera Switcher, Camera Effects, and all sticky floating settings panels
  - [`CamSlamm/UI/UploadQueueAndPreferencesViews.swift`](../CamSlamm/UI/UploadQueueAndPreferencesViews.swift) — Upload Queue, AI Draft Editor, Auto-Thumbnail Prompt Editor, Preferences, Profile Info
  - [`CamSlamm/Services/AppUpdateChecker.swift`](../CamSlamm/Services/AppUpdateChecker.swift) — Mac App Store / TestFlight update checker
  - [`CamSlamm/Services/AI/AIThumbnailGenerator.swift`](../CamSlamm/Services/AI/AIThumbnailGenerator.swift) — Gemini & OpenAI thumbnail generation & `defaultAutoThumbnailPromptScript`
- **Build & Swift 6 Strict Concurrency Gotchas (Important when running on a Linux VM without local `xcodebuild`):**
  - Mark any XCTest touching `@MainActor` types (`AppState`, `FloatingPanelManager`, `AppUpdateChecker`) with `@MainActor`.
  - In SwiftUI `.foregroundStyle(cond ? ... : ...)`, always use matching concrete types (e.g. `Color.primary : Color.orange`, never `.primary : .orange` which causes opaque `ForEach` inference errors).
  - `VideoResolution` uses `.rawValue` for its display string (not `.displayName`).
  - If a macOS GitHub Actions runner hits a 15-minute queue timeout (`conclusion: cancelled`, `steps: []`), simply re-run via `gh run rerun <id> --failed`.
