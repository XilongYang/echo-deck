# Echo Deck

SwiftUI listening-practice / shadowing app for iOS 17+, styled after a hardware recorder: scratch the platter, loop A-B, record yourself and compare.

## Controls

| Where | What |
|---|---|
| Platter | Drag to scratch; tap the center hole to play / pause |
| Left half | Hold the upper / lower part to rewind / fast-forward (5x, 50x and muted after 5 s); tap to jump a sentence |
| Top lights | Tap to cycle the A-B loop: set A, set B, clear (max 55 s, B is set automatically) |
| `S` (upper right) | Switch original / recording |
| Grey button | Tap to open audio or `.srt` / `.lrc`; hold 1.5 s to reset everything except Azure credentials |
| ● ▶ ■ | Record, play / pause, stop (clears A-B, back to 0) |
| ＋ − | Speed 0.5×–2× |

## Notes

- Recording stays in memory only: one take, 5 minutes max. Moving the platter while recording leaves a gap going forward and overwrites going back.
- Tap a subtitle to jump, long-press to loop it. A same-named `.srt` / `.lrc` beside the audio (or in Documents) loads automatically.
- No subtitles: long-press the subtitle area to transcribe with Azure (Fast Transcription) and save an `.srt` beside the audio. Needs a Speech resource name and key (kept in the Keychain). The audio file is uploaded; recordings never are.
- Audio over 5 minutes streams through a 60 s ring buffer instead of loading whole.
- The last file, position, loop and speed are restored on launch.

## Build

```sh
brew install xcodegen
xcodegen && open EchoDeck.xcodeproj
```

Pick your Team under Signing & Capabilities and run on a device. Use a Release build for a good scratch feel.

## License

[MIT](LICENSE)
