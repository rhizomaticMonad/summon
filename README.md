<p align="center">
  <img src="assets/icon_1024.png" width="112" alt="Summon icon" />
</p>

<h1 align="center">Summon</h1>

<p align="center">
  Mid-word voice app & window switcher for macOS, built in <a href="https://github.com/anomalyco/blood">Blood</a> as a companion to <a href="https://anoma.ly/hex/">Hex</a>.
</p>

---

**Hex writes what you say. Summon brings what you name, and tracks how long you stay focused.**

Hold a key (default: **Left Option**, or double-tap for hands-free), start saying an open app or window name, and Summon raises it before you finish the word. Say *"obs"* and Obsidian jumps to the front mid-syllable the instant it is the only remaining match in your open cohort.

Summon uses native macOS Liquid Glass throughout and reuses Hex's open-source Liquid Glass HUD shader (MIT) so dictation and window switching share one visual language. Everything runs locally on your Mac with zero cloud calls after the one-time speech model download.

## Install (Homebrew)

```bash
brew install rhizomaticmonad/tap/summon
brew services start summon
```

*(macOS 15+ on Apple Silicon. Builds locally from source using [Blood](https://github.com/anomalyco/blood), with no quarantine prompt. A notarized binary Cask template is staged at [packaging/summon.cask.rb](packaging/summon.cask.rb) for future releases.)*

On first launch, Summon walks through Microphone + Accessibility permissions and downloads its SHA-256 verified 98 MB streaming English model (`sherpa-onnx-nemo-streaming-fast-conformer-transducer-en-80ms-int8`) into `~/.local/share/summon/model`.

## Highlights

- **Incremental Cohort Collapse** (`src/matcher.blood`): Every streaming ASR partial (~80ms chunks) filters your running apps, open window titles, and installed apps. The moment a prefix collapses to a single candidate, Summon fires immediately without waiting for release.
- **Unified Keybind System**: One tactile keycap recorder for bare modifiers (`Alt`, `Meta`, `Control`, `Shift`, `Fn`), `F1`-`F20`, and chords, with `Either | Left | Right` side disambiguation, `Hold | Tap | Hold / 2x | 2x Tap` modes, and a customizable cancel key. Stored in portable canonical W3C key names for macOS, Windows, and Linux.
- **AirPods-Safe Microphone Routing**: Input-only CoreAudio `AUHAL` capture with `Auto (AirPods-safe)` mode routes Summon to a built-in or USB mic while Bluetooth headphones stay in full stereo A2DP, with clamshell lid-closed and Continuity Camera guards.
- **Focus Duration & Rolling Analytics** (`src/focus.blood`): Measures active focus time alongside Summon counts across `Today`, `7d`, `30d`, and `All` with calm period-over-period deltas and activity bar charts. Defaults to **Summoned Only** (stopping automatically on manual app switch, lid close, sleep, lock, screensaver, or idle), with an **All Apps** option in Settings.
- **5-State Menu Bar Icon**: Distinct `20x20` states for `Ready`, `Tracking` (subtle outer progress ring with optional compact elapsed timer), `Listening`, `Paused`, and `Attention`, with a live interactive preview inside Settings.
- **Liquid Glass HUD**: Fixed-size `588 x 120` overlay with `Top | Bottom | None` positioning, curated optical rims (`Sanguine`, `Pearl`, `Prism`, `Solar`, `Aurora`, `Cobalt`, or 10-jewel `Custom`), and `Whisper | Balanced | Luminous | Radiant` glow defaults.

## Screenshots

<p align="center">
  <img src="assets/screenshots/activity.png" width="48%" alt="Summon Activity and Focus Analytics" />
  <img src="assets/screenshots/trigger.png" width="48%" alt="Summon Trigger Keybinds and Microphone" />
</p>
<p align="center">
  <img src="assets/screenshots/appearance.png" width="48%" alt="Summon HUD Appearance and Menu Bar Icon" />
  <img src="assets/screenshots/system.png" width="48%" alt="Summon System and Permissions" />
</p>
<p align="center">
  <img src="assets/screenshots/setup.png" width="48%" alt="Summon Setup Checklist" />
</p>

## Architecture & Cross-Platform Roadmap

- **Pure Blood** (`src/`): State machine, cohort matcher, focus duration engine, rolling analytics & deltas, portable JSON/JSONL store, 240Hz HUD springs, and native Liquid Glass `pkg/ui` shell.
- **Thin Host ABI** (`host/sm_host.h` + `host/sherpa_bridge.c` + `host/mac_host.m`): Portable C ABI and `sherpa-onnx` dynamic loader ready for `#ifdef` Windows/Linux backends (`macOS` ships now in `v0.4.0`; Linux X11/Hyprland/Sway and Windows 10/11 backends are planned against the same ABI). Zero Swift runtime, zero Xcode project.

## Building from Source

Requires the [Blood](https://github.com/anomalyco/blood) compiler and macOS Command Line Tools (macOS 15+ arm64). On a fresh clone, `./build.sh` automatically downloads and SHA-256-verifies `sherpa-onnx` v2.0.4 into `vendor/lib/`.

```bash
# Run unit tests, typecheck, and lint
blood test && blood check && blood lint

# Build, sign, and package into .build/Summon.app and .build/Summon-0.4.0-macos-arm64.zip
APP_BUNDLE=.build/Summon.app ./build.sh --package
```

## Privacy

- Audio is processed locally in memory while your trigger key is active and is never written to disk or sent anywhere.
- Focus durations, summon history, and daily aggregates stay locally under `~/.local/share/summon/`.
- No telemetry, no accounts, no background network traffic after the one-time speech model download.

## Credits

- [Hex](https://anoma.ly/hex/) ([github.com/anomalyco/hex](https://github.com/anomalyco/hex)) by Christopher Langton / Anomaly, whose open-source `hex_hud.metal` Liquid Glass HUD shader powers Summon's rim optics under the MIT license.
- [Blood](https://github.com/anomalyco/blood) for the language, compiler, and native `pkg/ui` runtime.
- [sherpa-onnx](https://github.com/k2-fsa/sherpa-onnx) for local streaming speech recognition.

## License

[MIT](LICENSE). Third-party licenses and copyright notices are in [THIRD_PARTY_NOTICES.md](THIRD_PARTY_NOTICES.md).
