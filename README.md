# LazyStudio 🎥✨

**Record lazily. Ship polished videos.**

An open-source, native macOS menu bar recorder for people who hate editing. Record your screen, camera, and mic in one click — then let AI cut the silences, add zooms, generate chapters, and write your YouTube title.

> Free forever. No accounts required to record. MIT licensed.

## Why

Screen Studio is beautiful but paid. OBS is powerful but complicated. Loom wants a subscription. Nothing open-source does **AI auto-editing** — that's the gap LazyStudio fills.

## Features

- 🎬 **Cinematic look, automatic** — LazyStudio hides the real cursor, records where it went, and puts the whole polish back in post: **auto-zoom into every click cluster**, a smoothed and resizable cursor with a click ripple, and your screen floating on a gradient (or your own wallpaper) with padding, rounded corners and a real drop shadow. Reframe to **9:16 / 1:1 / 4:5** by cropping around the zoom, so text stays readable on a phone. Nothing is baked until Export — the preview runs the exact composition the export does
- 🖥️ **Native & lightweight** — Swift + SwiftUI + ScreenCaptureKit, lives in your menu bar
- 🎙️ Screen + system audio + microphone in one recording (macOS 15 `SCRecordingOutput`, no virtual drivers)
- 📷 Floating circular **camera bubble** (drag it anywhere, baked into the recording)
- 🪄 **AI Polish, zero setup** — LazyStudio auto-detects your installed **Claude Code / Codex / Gemini CLI** and uses it as the editing brain. No API keys, no new accounts: your existing subscription edits your videos. Transcription runs **on-device** with Apple Speech. After each recording it cuts silences & retakes and writes a YouTube title + description next to the polished .mp4
- 🖼️ **GIF export** — the same framing, zooms and cursor, looping, for READMEs and Slack
- 📂 Recordings saved to `~/Movies/LazyStudio`; cuts and look persist in a `.lazystudio.json` next to each file, so reopening a video finds the edit exactly as you left it

## Install / Build

Requires macOS 15+ and Swift 6 (Xcode Command Line Tools are enough):

```bash
git clone https://github.com/everyai-com/lazystudio
cd lazystudio
./scripts/bundle.sh
open build/LazyStudio.app
```

Grant Screen Recording, Camera, and Microphone permissions when prompted.

## Architecture

```
Sources/LazyStudio/
├── LazyStudioApp.swift   # MenuBarExtra app shell
├── RecorderEngine.swift  # ScreenCaptureKit capture → .mp4
├── CameraOverlay.swift   # Floating AVFoundation camera bubble
├── MenuView.swift        # Menu bar UI
├── SettingsView.swift    # Recording + AI settings
├── AgentCLI.swift        # Auto-detects Claude Code / Codex / Gemini CLIs
├── Transcriber.swift     # On-device Apple Speech transcription
├── AIEditor.swift        # Transcript → agent edit plan → cut & export
├── CursorTrack.swift     # Records where the mouse went + every click
├── ZoomPlan.swift        # Click clusters → eased auto-zoom moves
├── CinematicStyle.swift  # Backdrop / framing / aspect / cursor settings
├── CinematicRenderer.swift # Core Image composition: frame, zoom, cursor
└── LookPanel.swift       # The "make it look good" editor panel
```

Export runs two passes on purpose: Core Image for the cinematic frame, then
Core Animation for burned captions. AVFoundation won't run a custom
compositor and the caption layer tool in the same composition.

The plan (inspired by Cap's Studio mode and the Screen.studio clones): record **raw video + event metadata** (cursor positions, clicks, transcript), then apply all polish non-destructively in post via an AI-generated edit decision list.

## Roadmap

- [x] On-device transcription (Apple Speech)
- [x] Agent-CLI edit plan → AVFoundation composition export (silence/retake cuts, title, description)
- [x] Auto-zoom from cursor/click events, smoothed cursor
- [x] Background & padding styling, aspect reframing, GIF export
- [x] Captions in export (5 social styles, burned or as .srt/.vtt)
- [ ] Area/window selection
- [ ] Chapters in export
- [ ] Manual zoom regions on the timeline
- [ ] Webcam bubble as a post overlay (move/resize after recording)
- [ ] Direct YouTube upload

## Inspiration & prior art

[Cap](https://github.com/CapSoftware/cap) · [QuickRecorder](https://github.com/lihaoyun6/QuickRecorder) · [Azayaka](https://github.com/Mnpn/Azayaka) · [Kap](https://github.com/wulkano/kap) · [OpenScreen](https://github.com/getopenscreen/openscreen)

## License

MIT
