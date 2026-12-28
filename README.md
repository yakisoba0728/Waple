# Waple

[![CI](https://github.com/yakisoba0728/Waple/actions/workflows/ci.yml/badge.svg)](https://github.com/yakisoba0728/Waple/actions/workflows/ci.yml)
[![License: MIT](https://img.shields.io/badge/License-MIT-blue.svg)](LICENSE)
![Platform: macOS 14+](https://img.shields.io/badge/Platform-macOS%2014%2B%20(Apple%20Silicon)-lightgrey)

A macOS reimplementation of [Wallpaper Engine](https://www.wallpaperengine.io/). Waple plays the
Wallpaper Engine workshop projects you already have on disk — `scene.pkg`, video and web — as a
native desktop wallpaper.

Waple reads the original scene data and renders it with Metal. Its shader translator converts GLSL
to Metal Shading Language for GPU effects, particles, 3D meshes, puppet warp and audio response.
You can also drop a standalone image or video onto the Library window.

> **Unofficial project.** Not affiliated with Valve, Steam or Wallpaper Engine; Wallpaper Engine is a
> trademark of its respective owner. Waple bypasses no authentication and no ownership check: scene,
> video and web playback runs on files already present on your disk, workshop browsing uses the Steam
> Web API with *your own* API key, and workshop downloads shell out to *your own* `steamcmd` using
> *your own* cached Steam session (Waple never stores your Steam password).

## Wallpaper type support

| Type | Playback | Notes |
| --- | --- | --- |
| Scene | ✅ Native Metal renderer | Packaged and unpacked projects. See the [scene feature matrix](#scene-renderer-feature-matrix). |
| MP4, MOV, M4V | ✅ AVFoundation | Playback depends on codec support. |
| WebM, MKV, AVI | 🟡 Local conversion | Raw files and project folders are accepted. Playback needs local `ffmpeg` for MKV and AVI. Without it, Waple tries WebKit for WebM. |
| Web | 🟡 Restricted WKWebView | An interaction panel supports keyboard and mouse input. Storage resets on remount. Local file properties use the Waple asset scheme. |
| JPEG, PNG, HEIC/HEIF, TIFF, BMP, WebP, GIF | ✅ Still images | ImageIO displays the first frame, including for animated files. |
| Preset | 🟡 Inherits the base type | Install the base wallpaper first. Nested presets can use resources from different folders. Missing bases and cyclic references cannot play. |
| Windows application | ❌ No playback | Waple can list the project metadata. It does not execute Windows programs. |

Importing a video adds it to the library. Waple keeps the previous wallpaper on screen until the
replacement video produces its first frame or the new web page finishes loading. If preparation
fails, the previous wallpaper stays selected.

## Scene renderer feature matrix

The table describes the supported paths. Effects and scripts can still differ from Wallpaper Engine.

| Area | Coverage and limits |
| --- | --- |
| GLSL → MSL | Includes, combos, function macros, arrays, structs and expression-level vector conversions. Individual shaders can still fail to translate or compile. |
| Textures and color | Packed `.tex`, LZ4, DXT1/3/5, RG88, R8, mip chains, sprite sheets and conditional variants. **Scene color grading** adjusts brightness, contrast, saturation and hue and samples a 3D LUT from `materials/lut/` in the active project or shared assets. |
| Particles | Sphere and box emission, bursts, child systems, sprites, sprite trails, ropes and history-based rope trails in 2D and 3D. Support for individual operators varies. |
| Layers and scripts | Keyframes, property scripts, composition layers, 32 color blend modes, runtime layer creation and removal, and scripted model buffers. Scene scripts require permission. |
| 3D scenes | Cameras and camera paths, fog, billboards, meshes, parent transforms, skinning and point-light shadows. Alpha-to-coverage uses multisampling where supported and falls back to a single-sample cutout under resource limits. |
| Puppet warp | `MDLV0013` meshes, bones, mirrored animation and CPU skinning. |
| Text | CoreText fonts and layout, tiled rendering for large text, scripted text changes in 2D and 3D, and optional distance fields. Complex effects and color glyphs can use bitmap rendering. |
| Audio | Audio-reactive effects, embedded sounds and stereo panning with distance attenuation. Spatial sound is an approximation. |
| Pointer input | Parallax, `g_PointerPosition` and click, down, up and move callbacks. |
| Bloom | HDR extraction and downsampling with scatter. LDR uses an extract, blur and composite pass. |

The [renderer verification notes](docs/audit-render-followup.md) list supported script operations,
capture limits, fallbacks and tests. The [audit tracker](docs/audit-followup-2026-12-28.md) also
separates automated checks from tasks that require hardware or user accounts.

Open **Wallpaper Permissions** in a wallpaper’s Library inspector to enable its scene scripts or to
share audio spectrum and Now Playing information with its web content. Both permissions start off.
Web scripts loaded from remote sites can receive data shared with their wallpaper. Enabled native
scene scripts run inside Waple, so a stalled script can make the app unresponsive. Enable them only
for wallpapers you trust. If a wallpaper used a file or folder outside its own directory before
this update, select it again in the inspector to grant that wallpaper access.

Web pages may load HTTPS subresources. Waple provides a per-page worker for some local service
worker operations, including messages, explicit same-origin GET requests and an in-memory cache.
Registration ends when the page closes. Background sync and push messages are unavailable.

## Language

The UI ships in **English and Korean**. macOS picks it from your system language; the app follows
your preference automatically. Korean is the source language — English strings live in
`Resources/en.lproj/Localizable.strings`.

## Requirements

| | Requirement | Notes |
| --- | --- | --- |
| OS | macOS 14 or later, Apple Silicon | The screensaver bundle targets macOS 13+; Intel is untested |
| Build | Xcode 26 / Swift 6.3+ | Zero external package dependencies. `Package.swift` declares `swift-tools-version:5.9`, but that governs the manifest API only — CI builds on Swift 6.3.2 and development on 6.4; older toolchains (Xcode 16 / Swift 6.0 and earlier) are not verified and have failed to type-check this codebase in the past |
| Optional | `ffmpeg` (`brew install ffmpeg`) | Converts WebM, MKV and AVI from standalone imports and projects |
| Optional | `steamcmd` + a Steam Web API key | Workshop browse/download tab only. The API key is stored in the Keychain; the download uses your own cached `steamcmd` session |
| Optional | Wallpaper Engine shared base assets | The app includes a copy. You can select a different asset folder. |

### Shared base assets

Many scenes reference shared textures and shader headers such as `shaders/common.h`. The packaged
app includes `WEAssets` and checks for that header during packaging. To use assets from a different
Wallpaper Engine installation, choose its `assets` folder in Settings. See [NOTICE](NOTICE) for
provenance and the distribution review status.

## Install

Download `Waple.dmg` from [Releases](https://github.com/yakisoba0728/Waple/releases), open it
and drag `Waple.app` into `/Applications`. Check the release notes for the signing status.
The release workflow supports Developer ID signing and notarization when configured.
Local builds use an ad hoc signature by default.

**From source:**

```bash
swift run Waple                 # run as a menu-bar utility
swift test                      # synthetic tests plus available real-scene fixtures
swift build -c release          # release build
bash scripts/package-app.sh     # build Waple.app (bundling the .saver screensaver) + Waple.dmg
```

Packaging verifies every bundled asset against the inventory and hashes linked from `NOTICE`.
It checks launch and shutdown in English and Korean using disposable home directories.
A separate AppKit host loads the screen saver and displays a temporary test image.
Set `WAPLE_PACKAGE_OUTPUT_DIR` to place the app and DMG in a separate directory.
On a headless builder, `WAPLE_SKIP_SMOKE=1` keeps the resource checks and skips the GUI checks.

**Working on the code?** Read [AGENTS.md](AGENTS.md) first — module map, what the corpus-gated
tests do and do not verify, and the traps this codebase actually fell into. It is written for both
human contributors and AI agents. Documentation index: [docs/README.md](docs/README.md).

## Desktop integration

| Feature | What it does |
| --- | --- |
| Library main window | SwiftUI with system appearance. Grid browser, search and filters (type/tag/rating/favourite), folder organisation, detail panel (property editing, rating, removal), Now Playing bar, per-display assignment screen |
| Discover / Workshop tab | Four Steam Workshop discover rails (trending, latest, most subscribed, top rated) plus search and an infinite-scroll browser, `steamcmd` download progress UI, tile ratings, API key kept in the Keychain |
| Playlists | Assign a named playlist per display. Choose interval, time-of-day, day-of-week or **At login only**, and select a preset per item. The login mode advances once when macOS starts Waple as a login item. Pinned displays keep their assigned wallpaper. |
| Multi-display | Assign individual wallpapers, extend across displays or clone one project. Clones correct playback drift for video and scene clocks. Web pages and screen-specific script state remain independent. |
| Power and audio | Configure per-display sound, pause, mute or release resources under playback rules, and optionally pause on screen lock or account switch. The coverage threshold is separate from macOS hiding the wallpaper window. |
| Still wallpaper | Capture a video frame, scene, web page or image per display. Automatic sync skips displays where Waple cannot preserve the original. On macOS 26 and later Waple leaves lock-screen selection to macOS. |
| Screen saver | Loops a muted native video and follows fit and speed changes. Waple backs up the previous selection before switching. **Allow still images in the screen saver** optionally stores a single image, scene or web frame when video is unavailable. That frame can include personal information visible on the page. Without a new frame or movie, the saver can reuse the last video. |

**Allow apps in this login session to control playback** is off by default. When enabled, Waple
accepts the distributed notification `kr.yaki.waple.playback.request` with a string object.
Use `pause`/`resume`, `stop`/`start` or `mute`/`unmute` to set or clear each request independently.
The `clear` command and disabling this setting both release all external requests. Other apps in
the same session can send these unauthenticated commands. Manual pause and playback rules still apply.

See the [hardware checklist](docs/handoff-2026-08-27c.md#5-남은-작업-원장) for physical monitors,
live audio, sleep and idle-power measurements.

## Project layout

```
Sources/
  WapleCore/     Scene parser, .tex/.mdl decoders, GLSL transpiler, particle simulator (pure, testable)
  WapleRender/   Metal renderer, shaders, texture decode, audio/video/web renderers
  WapleLibrary/  Workshop folder scan/import, library/favourites/folders/playlist persistence
  Waple/         Menu-bar app + native SwiftUI main window (DesignSystem, Shell, Surfaces),
                 desktop window, screensaver control
  WapleCompatCore/ Compatibility scan, snapshot capture/compare and profiling — as a library, so
                 tests can depend on it (the CLI itself is a thin argument-parsing shell)
  WapleCompat/   CLI entry point for the above (main.swift only)
  WaplePolicy/   Wallpaper Engine playback policy model (playbackfocus/…/pausevram). Foundation
                 only, no dependencies — builds on Linux, which is where its spec lane runs
  WapleSaver/    Screensaver .saver bundle source (Objective-C — compiled directly by package-app.sh)
  WapleSnapshot/ Snapshot manifest schema and diff metrics (pure Foundation, unit-verifiable)
Tests/           7 targets (synthetic units + real-corpus ground truth). The test-count floor
                 lives in .github/workflows/ci.yml `Skip / execution census` — the one canon
scripts/         package-app.sh (app/screensaver bundle), window-id.swift (capture ID/bounds lookup),
                 make-icon.sh / make-icon.swift (app .icns), Waple.icns (generated)
```

## How changes are verified

Use `swift test` for the synthetic tests and available real assets. Tests needing Workshop projects
or external assets skip when their fixtures are missing. See [AGENTS.md](AGENTS.md) for
`WAPLE_REAL_PKGS` and `WAPLE_BASE_ASSETS`. The app's distribution fixture checks the 19 example
projects in the Wallpaper Engine 2.8.42 `projects/defaultprojects` directory. Set
`WAPLE_DEFAULT_PROJECTS` to that folder to run it independently of a Workshop library.
Set `WE_ROOT` to the installation directory containing `assets` and `projects` to exercise the
installed model, project metadata and scene mount checks as well. These inputs are separate from
the Workshop projects required to reproduce the historical snapshot baseline. The CI test count
includes skipped tests.

The compatibility CLI distinguishes static checks from render or playback results. New captures
and profiles disable scene scripts by default. Enable `--scripts` only for trusted scenes and use
the same setting when comparing with an existing baseline. Add `--require-complete` to fail the
comparison if required captures are missing. See the [CLI verification notes](docs/audit-compat-followup.md).

## License

MIT — see [LICENSE](LICENSE). Third-party notices and trademark attribution are in [NOTICE](NOTICE).
