# CamSlamm for YouTube Creators

**[Visit the CamSlamm website](https://realityexpander.github.io/CamSlamm-For-MacOS/index.html)** · [User guide](https://realityexpander.github.io/CamSlamm-For-MacOS/USER_DOCS.html) · [Product & technical specification v5](docs/SPEC_v5.md)

CamSlamm is a native macOS live streaming and video recording studio for YouTube videos, Shorts, and live broadcasts. Combine cameras, screen captures, microphones, web widgets, live chat, and graphics in one GPU-composited feed. Stream live to YouTube or custom RTMP/RTMPS servers, or record locally and decide when to upload from the queue.

**macOS 14 Sonoma or later** · **v0.3 (Build 77)** · **7-day free trial, then $7.99/month**

## Record or stream your first video

1. **Choose a profile.** Set the recording folder and select landscape or vertical output. Each profile keeps its own scenes, presets, stream defaults, and YouTube channel connection.
2. **Build a scene.** Start with a camera, screen share, blank canvas, or **Composite** mode (⌘⇧C). In **Compositing**, add cameras, movies, images, rich text, YouTube Live Chat, or HTML/JS Web Widgets. Use **Show in All Scenes** for persistent overlays.
3. **Check Sound Levels.** Select your microphones, designate a **Primary** mic, adjust each input, and enable system audio if you want to capture a call or demo. Mute/unmute the Master Mix (⌘⌥M) or Primary Mic (⌘⇧M) anytime—clickable mute warnings appear in the Main Window and **Live Monitor** (⌘E).
4. **Record or Go Live.** Click **Record** (⌘⌥⇧N) to record locally, or **Go Live** (⌘⌥⇧L) to stream to YouTube Live or custom RTMP/RTMPS with optional simultaneous local recording and pre-stream speed testing (⌘⌥T). Pause or resume recording with ⌘P and end recording with ⌘⌥N. To adjust layers safely during a take or stream, enter **Preview Mode** (⌘⏎), watch the published feed in **Live Monitor** (⌘E), then press ⌘⏎ to **Publish** live or ⌘-esc to revert.
5. **Review and upload.** Open the **Upload Queue** (⌘⇧U) to review local drafts, transcribe on-device, draft metadata or AI thumbnails, and choose visibility or a scheduled release date. Confirm the destination channel before clicking **Upload**.

> **Publish** in Preview Mode applies your edits to the live studio output. Only **Upload** in the queue sends a recorded video to YouTube.

## Inside the studio

- **Live Streaming & YouTube Live.** Stream over native RTMP/RTMPS with Adaptive Bitrate (ABR) that degrades gracefully on poor networks and recovers automatically. Run a quick pre-stream **Connection Speed Test** (⌘⌥T), start one-click **YouTube Live** broadcasts with live viewer counts, and bring viewer chat on screen with **Live Comments** (⌘⌥C) as a scrolling chat layer or click-to-highlight lower-third cards.
- **Live Monitor.** Keep a locked, resizable **Live Monitor** window (⌘E) showing the exact published feed being recorded or streamed while you stage edits in Preview Mode, with optional preview audio cueing to headphones.
- **Capture multiple sources.** Combine built-in and USB cameras with display or window capture, including Zoom and Google Meet. Mix multiple microphones, system sound, and movie audio without a virtual audio driver or macOS Aggregate Device.
- **Web Widgets (Ecamm Live / OBS compatible).** Add transparent HTML/JS browser overlays from remote URLs (StreamElements, Streamlabs, etc.) or local `.html` files with configurable viewport resolution, refresh rate, and custom CSS.
- **Control the mix.** Monitor through headphones, designate a Primary mic, adjust gain and mute, and enable echo cancellation per microphone. Trim sound effects, organize them into folders, and trigger them with custom shortcuts.
- **Reuse scenes.** Organize scenes in folders, assign shortcuts (displayed right-aligned in the top-left Scene selector), and import or export scene files. Preview cuts, cross dissolves, fades, and directional slides before applying them.
- **Design overlays with precision.** Multi-select layers across Current Scene and All Scenes (distinguished by solid vs. hollow green handles), place layer edges off-canvas, and align effortlessly with solid canvas-center and 50% dashed peer center/edge hint lines during drag, resize, and crop. Fine-tune coordinates in the **Size & Position** panel (with negative coordinates, Shift `1px`/`10px` nudging, **Put Center**, and aspect ratio lock), add drop shadows, preview text against a checkerboard or custom color, or use chroma key to blur or remove a background.
- **Animate and automate layers.** Give each layer separate entrance and exit transitions. Scrub through the animation at display refresh rate and save custom Bézier curves. Layer Actions can switch scenes, toggle overlays, or control recording. All floating editor panels support `Esc` to discard and `Shift-Return` to apply.

CamSlamm composites the scene in real time as you stream or record. For timeline editing, open the saved file in your preferred video editor.

## Recording & streaming formats

| Output | Frame size | Frame rate |
| --- | --- | --- |
| Landscape HD (16:9) | 1920 × 1080 | 30 or 60 fps (default) |
| Landscape 4K (16:9) | 3840 × 2160 | 30 fps |
| Vertical Shorts (9:16) | 1080 × 1920 | 30 or 60 fps |

The canvas follows the profile’s aspect ratio. If **Cap output to 1080p30 while active** is enabled for a visible green screen source, recording switches to HD at 30 fps and preserves the orientation.

Record in fragmented MOV by default or choose MP4. Video uses H.264 (default) or HEVC with Rec. 709 color and 48 kHz stereo AAC audio. Save a still frame as a PNG with ⌘⇧G.

## From local draft to YouTube

- **Prepare the listing.** Save reusable titles, descriptions, tags, and thumbnail prompts per profile, or import/export presets as text files. Edit the draft now or return to it later.
- **Transcribe on your Mac.** Generate a timestamped transcript with Apple speech recognition. CamSlamm uses SpeechAnalyzer on macOS 26 and later and SFSpeechRecognizer on earlier supported versions.
- **Optionally use Gemini or OpenAI.** Bring your own API key to draft a title, description, and synopsis (with an editable global metadata prompt) or generate thumbnail variations. Customize thumbnail prompts by provider, globally, per profile, or for one video. Review the results before uploading.
- **Upload or schedule.** Connect a YouTube channel, including a Brand Account, and start a resumable upload. For a scheduled release, CamSlamm uploads the video as private and tells YouTube when to make it public.

**Privacy.** Capture, compositing, encoding, and transcription run on your Mac. CamSlamm stores API keys, stream keys, and YouTube credentials in macOS Keychain. AI generation sends the relevant inputs to your chosen provider. Streams and uploads go directly to YouTube or your configured RTMP server.

**Subscription.** Recording, live streaming, uploading, and AI generation require an active trial or subscription. If it expires, you can still browse your local recordings and use **Reveal in Finder**.

## Build and test

CamSlamm uses Swift 6, SwiftUI, AVFoundation, ScreenCaptureKit, VideoToolbox, Network.framework, WebKit, Core Image, Metal, and StoreKit 2. XcodeGen creates the Xcode project from [project.yml](project.yml).

### Local development

On a Mac with Xcode and Homebrew installed, run these commands from the repository root.

```sh
brew install xcodegen
xcodegen generate
open CamSlamm.xcodeproj
```

Select the **CamSlamm** scheme and **My Mac** destination. Press ⌘U to run the tests or ⌘R to launch the app. Regenerate the project after changing `project.yml`.

### GitHub Actions

[CI](.github/workflows/ci.yml) runs on pushes and pull requests to `main`. It checks sandbox entitlements, runs unit tests, and builds an unsigned preview on a macOS 26 runner. Download `CamSlamm-macOS-unsigned` from a successful [CI run](https://github.com/realityexpander/CamSlamm-For-MacOS/actions/workflows/ci.yml) for up to 14 days.

<details>
<summary>App Store Connect release setup</summary>

The [release workflow](.github/workflows/release.yml) runs manually or when a tag matching `v*` is pushed. It generates the project, signs and archives the app, then uploads the package to App Store Connect.

| GitHub Actions secret | Value |
| --- | --- |
| `MAC_CERT_P12_BASE64` | Base64-encoded Mac App Store distribution certificate and private key (.p12) |
| `MAC_CERT_PASSWORD` | Password for the .p12 file |
| `PROVISIONING_PROFILE_BASE64` | Base64-encoded Mac App Store provisioning profile |
| `APPLE_TEAM_ID` | Apple Developer Team ID |
| `ASC_KEY_ID`, `ASC_ISSUER_ID`, `ASC_KEY_P8_BASE64` | App Store Connect key ID, issuer ID, and Base64-encoded .p8 private key |
| `GOOGLE_OAUTH_CLIENT_ID` | Google Cloud iOS OAuth client ID used to generate the callback URL scheme |

</details>
