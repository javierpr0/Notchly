# Local dictation

Notchly uses Apple's [SpeechAnalyzer and SpeechTranscriber](https://developer.apple.com/documentation/speech/speechanalyzer), available on supported macOS 26+ devices. No cloud transcription or bundled ML runtime is used.

The microphone control opens an explicit language/model selector. A missing asset is downloaded only through the Download action. Apple's [AssetInventory](https://developer.apple.com/documentation/speech/assetinventory) manages installation, shared storage and locale reservations; Release removes Notchly's reservation, not necessarily the shared files immediately. A recording never triggers an asset download. Microphone authorization is requested only on Record. Audio is kept in RAM for at most 60 seconds and 24 MiB; cancellation discards it. The final transcript is editable. Insert validates the original pane and live process and flattens control/newline input, so it cannot submit a command.

The interface measures actual recording bytes and duration and transcription elapsed time. On an explicitly requested model installation it also reports elapsed time and the approximate change in available disk space. Apple does not expose individual shared asset file sizes through AssetInventory, and the storage delta can include unrelated system activity.

## Local validation (2026-12-05)

A synthetic Spanish sentence generated with the installed system voice was transcribed using the already installed Spanish SpeechTranscriber asset. The test temporarily reserved the locale and released the reservation, without downloading a model or accessing a microphone.

- Audio: 3.061 seconds.
- Buffered PCM: 269,996 bytes.
- Processing elapsed time: 0.235 seconds.
- Expected Spanish words recognized; capture and insertion policy tests passed.

The test is explicitly skipped on older macOS CI runners or if the local assets are not installed; it never downloads a model. Real download duration/storage delta and physical microphone permission remain device-dependent and require explicit interaction. The app exposes measurements when those actions are performed.
