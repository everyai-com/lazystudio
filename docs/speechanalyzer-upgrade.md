# SpeechAnalyzer compatibility note

`Transcriber` already uses Apple's SpeechAnalyzer on macOS 26 when it is built
with a Swift 6.2-or-newer toolchain. It installs the required on-device asset,
collects word-level audio ranges, and falls back to `SFSpeechRecognizer` on
macOS 15–25 or whenever the modern analyzer fails.

The deployment target intentionally remains macOS 15. Before changing either
transcription path, verify both of these cases:

1. A macOS 26 build downloads the model on first use and returns timestamped
   words for a technical-vocabulary recording.
2. A macOS 15-compatible build uses on-device legacy recognition and never
   silently uploads recording audio for server transcription.

The implementation lives in `Sources/LazyStudio/Transcriber.swift`.
