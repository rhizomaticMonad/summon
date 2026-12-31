<p align="center">
  <img src="assets/icon_1024.png" width="112" alt="Summon icon" />
</p>

<h1 align="center">Summon</h1>

<p align="center">
  Mid-word voice app & window switcher for macOS, built in <a href="https://github.com/anomalyco/blood">Blood</a> as a companion to <a href="https://anoma.ly/hex/">Hex</a>.
</p>

---

**Hex writes what you say. Summon brings what you name.**

Hold a key (default: **Left Option**), start saying an open app or window name, and Summon raises it before you finish the word. Say *"obs"* and Obsidian jumps to the front mid-syllable the instant it is the only remaining match in your open cohort.

Summon reuses Hex's open-source Liquid Glass HUD shader (MIT) so dictation and window switching share the same visual language. Everything runs locally on your Mac with zero cloud calls after the one-time speech model download.

## Install (Homebrew)

```bash
brew install rhizomaticmonad/tap/summon
brew services start summon
```

*(macOS 15+ on Apple Silicon. Builds locally from source using [Blood](https://github.com/anomalyco/blood), with no quarantine prompt. A notarized binary Cask template is staged at [packaging/summon.cask.rb](packaging/summon.cask.rb) for public releases.)*

On first launch, Summon walks through Microphone + Accessibility permissions in a few seconds and downloads its 98 MB streaming English model (`sherpa-onnx-nemo-streaming-fast-conformer-transducer-en-80ms-int8`) into `~/.local/share/summon/model`.

## How It Works

1. **Incremental Cohort Collapse** (`src/matcher.blood`): Every streaming ASR partial (~80ms chunks) filters your running apps, open window titles, and installed apps. The moment a prefix collapses to a single live candidate, Summon fires immediately without waiting for release.
2. **Release Fallback**: Short or ambiguous words resolve cleanly when you release your trigger key.
3. **120Hz Liquid Glass HUD**: Fixed-size `588 x 120` transparent panel driven by 240Hz critically-damped Blood springs (`src/spring.blood`) and a Metal rim shader (`host/mac_host.m`). Zero OS window resizing during animations.
4. **History & Stats**: Local switch log stored in `~/.local/share/summon/history.jsonl` with mid-word snap rate, average snap speed, top apps, and recent timeline.

## Customization

Open **Settings...** from the Summon menu bar icon:

- **Trigger Keybind**: Hold or Double-tap mode across `Left ⌥`, `Right ⌥`, `Left ⌘`, `Right ⌘`, `Left ⌃`, `Right ⌃`, `Fn`, or record any custom key combo.
- **HUD Position**: Top-center or Bottom-center.
- **Rim Style**: `Sanguine`, `Pearl`, `Prism` (inspired by [Hex](https://anoma.ly/hex/)), or `Custom` with curated swatches, a 12-step hue strip, and glow intensity controls.
- **Keep Mic Warm**: Enabled by default for instant mid-word snap. Turn off in Settings if using Bluetooth headsets such as AirPods.
- **Launch at Login**: Managed via `~/Library/LaunchAgents/com.rhizomaticmonad.summon.plist`.

## Architecture

Summon follows the same split as [Hex](https://anoma.ly/hex/):

- **Pure Blood** (`src/`): App state machine, cohort matcher, 240Hz HUD physics, JSON config/history store, stats engine, and the obsidian `pkg/ui` window (onboarding, History & Stats, Settings).
- **Thin macOS Host** (`host/`): Objective-C/C/Metal shim compiled directly by `blood build` for AppKit, Metal, AVAudioEngine, Accessibility, and `CGEventTap`, plus dynamic loading of [sherpa-onnx](https://github.com/k2-fsa/sherpa-onnx). Zero Swift runtime, zero Xcode project.

## Screenshots

<p align="center">
  <img src="assets/screenshots/history.png" width="48%" alt="Summon History and Stats" />
  <img src="assets/screenshots/settings.png" width="48%" alt="Summon Settings" />
</p>
<p align="center">
  <img src="assets/screenshots/setup.png" width="48%" alt="Summon Setup Checklist" />
</p>

## Building from Source

Requires the [Blood](https://github.com/anomalyco/blood) compiler and macOS Command Line Tools (macOS 15+ arm64). On a fresh clone, `./build.sh` automatically downloads and SHA-256-verifies `sherpa-onnx` v2.0.4 into `vendor/lib/`.

```bash
# Run unit tests, typecheck, and lint
blood test && blood check && blood lint

# Build, sign, and package into .build/Summon.app and .build/Summon-0.3.0-macos-arm64.zip
APP_BUNDLE=.build/Summon.app ./build.sh --package
```

## Privacy

- Audio is processed locally in memory while your trigger key is active and is never written to disk or sent anywhere.
- No telemetry, no accounts, no background network traffic after the one-time speech model download.
- Config and history live locally under `~/.local/share/summon/`.

## Credits

- [Hex](https://anoma.ly/hex/) ([github.com/anomalyco/hex](https://github.com/anomalyco/hex)) by Christopher Langton / Anomaly, whose open-source `hex_hud.metal` Liquid Glass HUD shader powers Summon's rim optics under the MIT license.
- [Blood](https://github.com/anomalyco/blood) for the language, compiler, and native `pkg/ui` runtime.
- [sherpa-onnx](https://github.com/k2-fsa/sherpa-onnx) for local streaming speech recognition.

## License

[MIT](LICENSE). Third-party licenses and copyright notices for reused components (including Hex, Blood, sherpa-onnx, ONNX Runtime, and the on-demand speech model) are in [THIRD_PARTY_NOTICES.md](THIRD_PARTY_NOTICES.md).
