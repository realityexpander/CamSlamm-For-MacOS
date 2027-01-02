# CamSlamm — Live Streaming & Web Widgets Specification (v1)

> **Status:** In Progress — **Builds 72–73 Implemented** (Builds 74–75 planned)
> **Related Spec:** [`docs/SPEC_v4.md`](SPEC_v4.md)
> **Updated:** January 1, 2027

---

## 1. Product Goal

Bring **easy-to-use, broadcast-reliable live streaming** to CamSlamm with a minimal, average-user-friendly surface area—no intimidating encoder jargon by default—while leveraging CamSlamm's existing 60 fps GPU compositor (`onLiveFrame`), 48 kHz real-time audio mixer (`onMixedAudioBlock`), and per-Profile YouTube OAuth integration.

---

## 2. Core Streaming Architecture (Build 69)

### 2.1 Live Hardware Encoding Pipeline
- **Video Encoder:** Hardware-accelerated `VTCompressionSession` (H.264 / AVC, 8-bit 4:2:0, 2-second keyframe interval, low-latency CBR/ABR) fed directly in parallel from `CompositorEngine`'s `onLiveFrame` callback (strictly the **Published / Live** feed—never staged Preview Mode edits).
- **Audio Encoder:** Hardware AAC-LC (48 kHz stereo, 128–192 kbps) fed in parallel from `AudioMixerEngine`'s `onMixedAudioBlock` callback.
- **Transport (RTMP / RTMPS):** Native TLS-capable `NWConnection` RTMP/RTMPS publisher (or lightweight Swift package such as `HaishinKit`) pushing FLV-muxed H.264 + AAC to YouTube Live or any Custom RTMP destination (Twitch, Facebook, Restream, etc.).

### 2.2 Graceful Degradation & Automatic Recovery (ABR)
- Sample RTMP send-buffer backlog, RTT, and dropped-frame counters every **2 seconds**.
- **Degrade smoothly without disconnecting:**
  - Dynamically step down `VTCompressionSession` target bitrate on the fly when send-buffer backlog grows.
  - Under severe congestion, step down output framerate (e.g., 60 fps → 30 fps) while **always preserving audio quality** (audio bitrate is never starved).
- **Auto-recover:** After **15–20 seconds** of zero dropped frames and an empty send buffer, gradually step bitrate back up toward the user's target ceiling.
- **Auto-reconnect:** Automatically recover from brief Wi-Fi/network drops (up to ~60 seconds) without terminating the broadcast.

### 2.3 Simultaneous Local Recording
- **Default ON:** `"Record high-quality local copy"` checkbox enabled by default.
- Because `RecordingEngine` already consumes the same `onLiveFrame` + `onMixedAudioBlock` callbacks in parallel using hardware encoding, local co-recording adds minimal overhead and guarantees a full-resolution, full-bitrate local archive even if internet ABR temporarily degrades the live stream.

---

## 3. One-Click YouTube Live & Connection Speed Test (Build 70)

### 3.1 One-Click YouTube Live
- Reuses the active Profile's existing YouTube OAuth token (zero manual stream keys required for YouTube users).
- Uses the YouTube Live Streaming API (`liveBroadcasts.insert`, `liveStreams.insert`, `liveBroadcasts.bind`, `liveBroadcasts.transition`) to create/bind a broadcast and retrieve its RTMPS ingest URL automatically.
- Minimal setup fields: **Title**, **Privacy** (`Public` / `Unlisted` / `Private`), **Quality** (`Auto`), and **Go Live**.
- **Custom RTMP Fallback:** Optional `Server URL` + `Stream Key` mode for non-YouTube platforms.

### 3.2 Pre-Stream Connection & Quality Check
- A **5–8 second upload bandwidth & jitter probe** before going live, applying a ~65% safety headroom rule:

| Measured Upload Speed | Recommended Preset | Target Video Bitrate | Notes |
| :--- | :--- | :--- | :--- |
| **≥ 15 Mbps** | `4K 30fps` | 13–15 Mbps | 8-bit 4:2:0 H.264 (10-bit HDR requires Enhanced RTMP/HEVC in a future pass) |
| **8 – 15 Mbps** | `1080p 60fps` | 6–8 Mbps | Smooth high-motion HD |
| **5 – 8 Mbps** | `1080p 30fps` | 4.5–6 Mbps | Standard HD |
| **2.5 – 5 Mbps** | `720p 30fps` | 2.5–3 Mbps | Data Saver HD |
| **< 2.5 Mbps** | Warning | — | Advises user that upload bandwidth is too low for reliable streaming |

- Displays a simple **Green / Yellow / Red** readiness badge with a one-click **"Use Recommended"** button.

---

## 4. Essential Average-User UX, Panels & Menus

### 4.1 Simple Controls (Minimal Options)
- **3-choice Quality Selector:** `Auto (Recommended)`, `HD (1080p)`, `Data Saver (720p)` (advanced bitrate/keyframe knobs hidden under an optional *Advanced* disclosure).
- **Stream Health Pill:** Compact live status indicator: `LIVE • 00:12:34 • 👁 42 • ● Good` (Green / Yellow / Red).
- **Confirm Before Ending Stream:** Confirmation dialog before stopping an active broadcast to prevent accidental cutoffs.

### 4.2 New Panels & UI Entry Points
- **Main Window Bottom Bar:** Simple `Record` / `Live` mode toggle (or `Go Live` button) + Stream Health & Viewer Count pill while live.
- **Stream Setup Sheet / Popover:** Destination (YouTube Profile or Custom RTMP), Title, Privacy, Quality (`Auto`), **Test Connection**, and **Also record locally** checkbox.
- **Live Comments Panel** (`Window → Live Comments`): Real-time YouTube chat, Super Chats, and click-to-overlay toggle.
- **File / Stream Menu:**
  - `Go Live...`
  - `End Stream`
  - `Test Connection...`
  - `Show Live Comments`

---

## 5. YouTube Live Chat as a Layer Object (Build 71)

- Polls YouTube's `liveChatMessages.list` API using the active Profile's OAuth token.
- Supports two native composited overlay modes (crisp, zero browser overhead):
  1. **Scrolling Live Chat Layer:** A `VideoLayer` source rendering the live chat feed directly in the GPU compositor.
  2. **Click-to-Highlight Comment (Ecamm-style):** Clicking any comment in the **Live Comments** panel pops it onto the live canvas as a styled lower-third card; clicking again dismisses it.

---

## 6. Ecamm Live / HTML-JS Web Widget Compatibility (Build 72)

- Ecamm Live widgets (along with OBS Browser Sources, StreamElements, and Streamlabs overlays) are standard transparent-background HTML/CSS/JS web pages.
- Add a **Web Widget** layer source (`SourceType.webWidget`) backed by an offscreen transparent `WKWebView` captured into the GPU compositor:
  - Captures at 15–30 fps when animating and caches the bitmap when static.
  - Supports both remote URLs and local `.html` widget files.
  - Standard HTML/CSS/JS widgets (clocks, countdowns, alerts, tickers, custom graphics) work out of the box; optional lightweight JS shims can be added later if specific Ecamm-only hooks are needed.

---

## 7. Phased Build Roadmap & Recommended AI Effort

| Build | Scope | Recommended AI Effort |
| :--- | :--- | :--- |
| **Build 72** ✅ | **Core RTMP/RTMPS Live Streaming Engine + ABR + Local Co-Recording** (`VTCompressionSession` H.264 + AAC + RTMP/RTMPS publisher, adaptive bitrate degradation/recovery, auto-reconnect, Stream Setup UI & Custom RTMP) | **High** |
| **Build 73** ✅ | **One-Click YouTube Live + Pre-Stream Connection Speed Test** (YouTube Live Broadcast/Stream API integration, live viewer count, 5–8s upload/jitter probe with quality recommendation) | **High** |
| **Build 74** | **Live Comments Panel & YouTube Chat Overlay Layer** (Live chat polling, scrolling chat layer object, click-to-overlay comment card) | **Medium** |
| **Build 75** | **Web Widget Layer (Ecamm / OBS HTML/JS Widget Support)** (Transparent offscreen `WKWebView` layer source for remote URLs & local HTML widgets) | **Medium** |
