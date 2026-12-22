---
title: "Open Recorder: native macOS screen recorder and editor"
description: "Record your screen, capture screenshots, and edit videos on macOS with Open Recorder, an open source Swift and Rust screen recording app."
---

# Open Recorder

<p align="center">
  <img src="./apps/macos/Resources/Branding/open-recorder-brand-image.png" width="220" alt="Open Recorder logo">
</p>

<p align="center">
  <img src="https://img.shields.io/badge/macOS-111827?style=for-the-badge" alt="macOS" />
  <img src="https://img.shields.io/badge/Swift%20%2B%20Rust-2563eb?style=for-the-badge" alt="Swift and Rust" />
  <img src="https://img.shields.io/badge/open%20source-Apache%202.0-2563eb?style=for-the-badge" alt="Apache 2.0 license" />
</p>

<p align="center">
  <a href="https://run.uno/?utm_source=github&amp;utm_medium=readme&amp;utm_campaign=open-recorder">
    <picture>
      <source media="(prefers-color-scheme: dark)" srcset="https://run.uno/badges/made-with-uno-card-dark.svg">
      <img alt="Made with Uno" src="https://run.uno/badges/made-with-uno-card-light.svg" width="340">
    </picture>
  </a>
</p>

Open Recorder is a native macOS app for recording your screen and taking screenshots. Capture a display, a window, or a selected area with optional microphone, system audio, and camera tracks. Edit the project on your Mac and export it as MP4, MOV, GIF, or PNG.

**[Download for macOS](https://github.com/imbhargav5/open-recorder/releases/latest)** · [First recording](#make-your-first-recording) · [Keyboard shortcuts](#keyboard-shortcuts) · [Troubleshooting](#troubleshooting) · [Build from source](#build-from-source)

<p align="center">
  <img src="./open-recorder-ui.png" alt="Open Recorder Editor UI" width="100%">
</p>

## Features

- [Record a demo](#make-your-first-recording) with a teleprompter, then [switch camera layouts](#camera-layouts-and-transitions) as you present.
- [Follow clicks with automatic zoom](#automatic-zoom), blur private information, and [generate captions locally](#local-captions-alpha).
- [Style a screenshot](#screenshot-editor) for documentation or animate it for a short walkthrough.
- [Reopen saved projects](#projects-and-file-locations) to revise an edit or [export another format](#export).

## Install on macOS

Open Recorder requires **macOS 15 Sequoia or later** and supports Apple silicon and Intel Macs.

1. Open the [latest GitHub release](https://github.com/imbhargav5/open-recorder/releases/latest) and expand **Assets**.
2. Download `open-recorder-macos-universal.dmg` for either processor. For a smaller, processor-specific download, choose `open-recorder-macos-arm64.dmg` for Apple silicon or `open-recorder-macos-x64.dmg` for Intel. You can check your processor in **Apple menu → About This Mac**.
3. Open the disk image, drag **Open Recorder** into **Applications**, and launch it from there.

### macOS permissions

First-run setup guides you through screen recording access. To revisit it, open **Settings → System → Review Permissions** in Open Recorder.

| Permission | When to grant it |
| --- | --- |
| Screen Recording | Required to capture the screen, windows, or areas. Relaunch Open Recorder after granting access. |
| Microphone | When you want to record your voice or another input device. |
| Camera | When you want a facecam track. |
| Accessibility | Optional for shortcut support and additional cursor details. |

## Make your first recording

1. Click the Open Recorder icon in the macOS menu bar and choose **New Recording**. The floating control strip (HUD) stays hidden at launch. You can bring it back with **Show Recorder**.
2. Click **Choose Source**. Pick **Screens** for an entire display, **Windows** for one app window, or **Area** to drag a rectangle on any display.
3. Select the inputs you need. For a narrated demo, enable the microphone. Enable system audio separately if viewers should hear the app. Turn on the camera if you want to change its layout in the editor.
4. Press **Record**. Press **Esc** during the countdown to cancel and return to setup.
5. Click **Stop** on the HUD or press **⌥⇧R**. Open Recorder saves the capture and opens the editor.
6. For a first export, choose **Export → MP4**, select **1080p** and **30 FPS**, and start the export. When rendering finishes, choose where to save the file.

**Reading from a script?** Open **Teleprompter script** on the HUD before you start. You can show or hide the script while recording. It stays out of the captured video.

**Need an exact area?** Enable **Settings → General → Capture → Adjust selected area before capture**. Drag the corner handles to resize, use the arrow keys to move the selection (Shift moves ten pixels), and press Return to confirm. See the [capture source guide](recording/capture-sources.mdx) for multi-display and full-screen behavior.

### Keyboard shortcuts

These are the default global shortcuts while Open Recorder is running. Hold **Option + Shift** (⌥⇧) with the key shown.

| Capture target | Take a screenshot | Open recording setup |
| --- | --- | --- |
| Display under the pointer | ⌥⇧3 | ⌥⇧5 |
| Area you select | ⌥⇧4 | ⌥⇧6 |
| Front window of the active app | ⌥⇧7 | ⌥⇧8 |

**⌥⇧R** opens the recorder, starts a ready recording, cancels the countdown, or stops an active recording. Customize them in **Settings → Shortcuts** or see the [full shortcut reference](reference/keyboard-shortcuts.mdx).

## Editor capabilities

### Video editor

| Task | How to do it |
| --- | --- |
| Cut a pause or speed up a slow step | Scrub or step through frames, split at the playhead, then delete the unwanted clip or set its speed from 1× to 2×. Merge adjacent clips to remove a split. |
| Frame the recording | In **Appearance**, pick a [background](editing/backgrounds.mdx), crop, and canvas aspect ratio. **Fit and center** keeps the full crop visible. **Trim to fill** fills the canvas by trimming the edges. Adjust padding, shadow, blur, corners, and inset styling. |
| Guide attention | Change cursor size, smoothing, style, and visibility, or loop the cursor motion. Add a zoom on the timeline and adjust its depth and focus. |
| Hide sensitive details | Add a timed blur over the relevant area, then resize its timeline clip to cover the entire interval. Review the exported frames before sharing. |
| Add narration | In **Audio**, record a voiceover while the video plays. Drag the voiceover clip to align it with the action. **Enhance voice** reduces background noise locally. |

#### Automatic zoom

Enable **Create zooms automatically** to use recorded clicks and pointer movement to frame interactions. **Maximum zoom** defaults to 2×. A limit of 1× disables automatic magnification. Use **Regenerate automatic zooms** on the timeline to rebuild the zooms while keeping manual and edited regions. Imported videos without pointer data still support manual zooms. See [how automatic zoom works](docs/automatic-zoom.md).

#### Camera layouts and transitions

Use **Change Camera…** on the HUD to select a built-in or external camera, Continuity Camera, or Desk View before recording. With a camera track, you can switch from a camera-only introduction to a screen demo without cutting the screen recording.

1. Choose **Camera only** at the start. Move the playhead to the start of the demo and use the layout menu beside the timeline clock to switch to **Overlay**, **Split screen**, **Stacked split**, **Screen + small camera**, or **Screen only**.
2. Select a camera segment to change its settings. Position the overlay on a 3×3 grid, adjust its size and border, or set a split panel's width, side, gap, and padding. **Fit** keeps the full screen visible. **Cover** fills the panel. Enable **Keep face centered** to follow the speaker.
3. Drag a segment edge to move the shared boundary. Choose **Start New Camera Segment Here** to change settings while keeping the same layout.
4. In **Layout transition**, set the incoming transition's duration (0–2 seconds), easing or spring bounce, blur, and fade. Reset restores the 0.42-second default. Right-click a segment to copy a transition to another segment or to all transitions. Save a named preset to reuse it across projects.

See the [camera layout guide](editing/camera-layouts.mdx) for segment controls and examples.

#### Local captions (alpha)

1. In **Captions → Local AI setup**, download the multilingual Whisper base model (148 MB). The download is a one-time setup for that app variant.
2. Choose a language or **Auto detect**, then select **Generate captions**. Transcription runs on your Mac. Ollama is optional for punctuation and capitalization cleanup.
3. Click a timestamp to review the audio, correct the text and timing, then choose a style and position. To cut footage by selecting words, open **Transcript**.
4. Check **Include captions** when exporting to burn the text into the video. You can reopen and edit saved captions without running Ollama.

See [local caption setup](docs/captions.md) for model storage, cleanup, and troubleshooting.

### Screenshot editor

Choose **New Screenshot** from the menu bar or press **⌥⇧4** and drag over the area you want. Under **Settings → General → Capture**, set **After taking a screenshot** to **Open editor**, **Copy to clipboard**, or **Save to screenshots folder**. All three options save the original locally.

In the editor, use the background picker, then adjust the padding, corners, and shadows of the image and background separately. The project saves your styling for later edits.

| Action | Shortcut | Result |
| --- | --- | --- |
| **Save PNG** | ⌘S | Save the composed PNG beside the original screenshot. |
| **Save PNG As…** | ⇧⌘S | Choose the filename and destination. |
| **Copy PNG** | ⌘C | Copy the composition to the clipboard and keep editing. |

To animate a screenshot, open **Scene → Motion**, choose **Animate**, and select a motion preset or adjust the **Start** and **End** poses. Preview the movement, then choose **Export Animation…** to save a movie or GIF.

### Export

Choose **Export** in the editor toolbar. The rendered output includes your crop, styling, timeline edits, cursor effects, zooms, and camera layout.

| Format | Useful for | Options |
| --- | --- | --- |
| MP4 | Sharing a narrated demo | 480p, 720p, 1080p, or 4K at 15, 24, 30, or 60 FPS. Low, Medium, or High quality. |
| MOV | A QuickTime movie for further editing | Same resolutions and frame rates as MP4. |
| GIF | A short silent walkthrough | Medium (480 px), Large (720 px), or Original at 15, 20, 25, or 30 FPS. Loop continuously or play once. |
| PNG | Documentation and still images | Save or copy the composed screenshot. |

Movie resolution presets scale the **short edge**. For example, a 16:9 video at 1080p is 1920 × 1080, while a 9:16 video is 1080 × 1920. If you cancel the save panel after rendering, click **Save Again** to choose a destination without rendering twice.

## Projects and file locations

Open **Show Projects** (⌘1) to return to a capture, or use **⌘O** to open a project file. The app autosaves edits into a `.openrecorder` document that refers to the original media. **Keep the source files with your backups.** The project document alone cannot recreate the recording.

| Data | Default location |
| --- | --- |
| Original recordings | `~/Movies/Open Recorder/` |
| Original screenshots | `~/Pictures/Open Recorder/` |
| Project documents and library index | `~/Library/Application Support/Open Recorder/Projects/` |
| Downloaded speech model | `~/Library/Application Support/Open Recorder/CaptionModels/` |

Open **Settings → General → Folders** to find your captures and projects. In Finder, press **⇧⌘G** and paste a path to open it. When backing up a project, include any separate camera or audio files and custom backgrounds. Keep their original paths intact so the editor can find them. To share a finished capture, send the exported file.

## Troubleshooting

| Symptom | What to check |
| --- | --- |
| The app is running but there are no controls | Use the menu bar icon and choose **Show Recorder**, or press **⌥⇧R** while idle. |
| Capture stays blocked after permission was granted | Confirm access for the app variant you launched in **System Settings → Privacy & Security → Screen & System Audio Recording**, then quit and reopen it. |
| A project shows **Media missing** | Restore the source media to its original location and reopen the project. |
| Export reports **Source video frame is unavailable** | Check that the source plays and that custom backgrounds are accessible. Retry with the background set to **None** and frame effects disabled to isolate rendering problems. |
| Automatic zoom produces no regions | Check that **Maximum zoom** is above 1× and that the recording contains pointer activity. Add a manual zoom if the source lacks pointer data. |
| The local service is unavailable | Open **Settings → System → Check Service**. For a development build, rebuild the app bundle with `make dev-macos` to include the service. |

See the [FAQ](reference/faq.mdx) or [report an issue](https://github.com/imbhargav5/open-recorder/issues/new/choose) with your macOS version, app version, capture source, and steps to reproduce.

## Build from source

### Prerequisites

- macOS 15 or later and Xcode command line tools with Swift 6.2 or later
- Rust 1.93 or later with Cargo
- Git, Make, and Python 3 for the build and bundle verification scripts
- CMake for packaging the bundled Whisper transcription helper, including development builds
- Node.js and the `pnpm` version pinned in [package.json](package.json) for repository setup and the Next.js landing page

### Run the development app

```bash
git clone https://github.com/imbhargav5/open-recorder.git
cd open-recorder
pnpm run setup
make dev-macos
```

Setup installs the locked root and landing page dependencies and fetches Rust crates. The first app build also fetches Swift dependencies and a pinned copy of whisper.cpp. Packaging builds the speech helper. You can download the speech model later from **Captions**.

`make dev-macos` builds, installs, and launches `/Applications/Open Recorder Dev.app`. It prefers a development signing certificate and falls back to ad-hoc signing with a stable bundle requirement. Set `OPEN_RECORDER_INSTALL_DIR` to choose a different install directory.

**Development and production share the default media and project folders.** Their bundle IDs (`dev.openrecorder.app.dev` and `dev.openrecorder.app`) give them separate preferences and permission grants. Use a copy of a project when testing changes to how edits are saved, or use [Nightly](#nightly-builds) for a separate library.

### Build and test commands

Run these commands from the repository root. The [Makefile](Makefile) and [package scripts](package.json) define the available targets.

| Command | What it does |
| --- | --- |
| `make build-macos` or `pnpm build` | Compile the debug Rust service and Swift executable without packaging or launching. |
| `make dev-macos` or `pnpm dev` | Package, install, and launch the development app. |
| `make package-macos-dev` | Create `release/Open Recorder Dev.app` without installing it. |
| `make package-macos` | Create the release build at `release/Open Recorder.app` without installing it. |
| `make test-macos` or `pnpm test` | Run the Rust and Swift debug test suites. |
| `make test-macos-release` | Run the Rust and Swift suites with release optimizations. |
| `make clean-macos` | Clean Cargo and Swift package build outputs. |
| `pnpm dev:landing` | Start the Next.js development server. |
| `pnpm lint:landing` and `pnpm build:landing` | Lint and build the landing page. |

For changes to the build or release scripts, run the script checks used by [CI](.github/workflows/test.yml).

```bash
python3 scripts/tests/test_macos_notarization.py
node --test scripts/*.test.mjs
```

### Optional caption tooling

Run `make build-captions` to build only the local speech helper. If CMake is outside your `PATH`, set `CMAKE_COMMAND` to its executable path. For development with local text cleanup, `make setup-local-ai` also sets up Ollama, pulls a text model, and downloads the Whisper base model. See [caption development and tests](docs/captions.md).

## Repository layout

The Swift app captures and renders media. It calls a bundled Rust executable to manage local files and project metadata. The landing page runs independently of the desktop app.

| Where | What to look for |
| --- | --- |
| [macOS app](apps/macos/Sources/OpenRecorderMac) | SwiftUI and AppKit windows, capture controls, playback, timeline, and export rendering. See the [Swift tests](apps/macos/Tests/OpenRecorderMacTests). |
| [Rust service](apps/rust-service/src/main.rs) | Request dispatch, storage paths, project documents, index recovery, and service tests. |
| [Landing page](apps/landing) | Next.js site with its own package manifest and lockfile. |
| [Recording](recording), [editing](editing), and [reference](reference) | User guides organized by [Mintlify navigation](docs.json), alongside the [overview](index.mdx) and [changelog](changelog.mdx). |
| [Engineering notes](docs) | Automatic zoom, caption setup, [export benchmarking](docs/export-benchmarking.md), and the app update feed. |
| [Scripts](scripts) and [workflows](.github/workflows) | Packaging, signing, notarization, CI, and releases. |

## Rust service protocol

To test the service independently of the app, build it from the repository root and send a health request.

```bash
cargo build --locked --manifest-path apps/rust-service/Cargo.toml
service=apps/rust-service/target/debug/open-recorder-service
printf '%s\n' '{"id":1,"method":"health","params":{}}' | "$service"
```

In JSON-lines mode, each input line contains one request. The service writes one response per line and exits when standard input closes. A successful health response echoes `id`, sets `ok` to `true`, and includes the service name, version, and platform in `result`. Check `ok` for errors, including when using one-shot mode.

To create any missing default storage directories and print their paths, run the following in the same shell.

```bash
"$service" --oneshot paths '{}'
```

| Purpose | Methods |
| --- | --- |
| Inspect the service and storage | `health`, `paths` |
| Load health, paths, and the project list together on startup | `backendSnapshot` |
| Prepare and register captures | `prepareRecordingFile`, `registerRecording`, `registerScreenshot` |
| Manage the project library | `saveProject`, `updateProject`, `listProjects`, `loadProject`, `forgetProject` |
| Track recent screenshots | `rememberScreenshot`, `listScreenshots` |
| Copy an existing file from `sourcePath` to `targetPath` | `exportRecording` |

For changes to how edits appear in exported frames, start with the [Swift video renderer](apps/macos/Sources/OpenRecorderMac/VideoExportOptions.swift). The Rust export method only copies files.

## Nightly builds

Nightly is a separate app for testing a branch alongside the installed release. It uses the bundle ID `dev.openrecorder.app.nightly` and its own `OpenRecorderNightly` folders under Application Support, Movies, and Pictures. It starts with an empty library, separate permissions, and global shortcuts disabled. Choose nonconflicting shortcuts in Settings if you run both apps.

Nightly has no automatic updates or default project-file association. Use its **Open** command to open an existing project. Opening the same file in two apps edits the same project. Each variant excludes itself from capture and can record the other variant.

### Download a signed nightly app from GitHub

1. Open [Build Nightly macOS App](https://github.com/imbhargav5/open-recorder/actions/workflows/nightly.yml). If you have workflow permissions, select **Run workflow** and choose a remote branch. Only committed changes on that branch are included.
2. In the completed run's **Artifacts** section, download `OpenRecorderNightly-arm64-…` for Apple silicon or `OpenRecorderNightly-x64-…` for Intel.
3. Extract the artifact, then extract the app ZIP inside it. Quit any running nightly instance and move `OpenRecorderNightly.app` to Applications.

The manual workflow uses the repository's signing and notarization credentials. Artifacts include the stapled app, build metadata, and ZIP checksum and are retained for 30 days. Running it leaves GitHub releases and the production appcast unchanged.

### Signed local nightly app (optional)

`make run-macos-nightly` builds, Developer ID signs, notarizes, staples, installs,
and launches `/Applications/OpenRecorderNightly.app`. Use
`make package-macos-nightly` to produce only the bundle, or
`make install-macos-nightly` to install without launching. Each invocation builds
from the current checkout, including local changes, using an optimized release build.
Quit nightly before replacing its installed bundle.

Complete the following steps once on your Mac.

1. Import your **Developer ID Application** certificate **and private key** into
   Keychain Access (a `.p12` export from the signing Mac, or create a Developer ID
   certificate through your Apple Developer account). An Apple Development
   certificate is insufficient for this workflow.
2. Confirm it appears in `security find-identity -v -p codesigning`.
3. Run `xcrun notarytool store-credentials OpenRecorderNightly` and follow its
   interactive prompts for your Apple ID, team ID, and app-specific password.
   Credentials stay in Keychain. Do not commit or paste them into source files.
4. Run `make run-macos-nightly`.

If multiple Developer ID identities exist, select the intended certificate with
`CODE_SIGN_IDENTITY`. A non-default signing keychain can be selected with
`OPEN_RECORDER_SIGNING_KEYCHAIN`. Select a different notarization profile with
`OPEN_RECORDER_NOTARY_PROFILE`. Nightly refuses missing signing credentials and
never falls back to ad-hoc signing. Installation happens only after signature,
notarization ticket, and Gatekeeper checks pass. Notarization requires internet.

## Contributing

Read the [contribution guidelines](CONTRIBUTING.md) before opening a pull request. For localization changes, follow the [translation guide](TRANSLATION_GUIDE.md). Include the checks you ran and, for visible changes, a screenshot or short recording.

## Contributors

[View the current contributor graph.](https://github.com/imbhargav5/open-recorder/graphs/contributors)

Thanks to everyone who has contributed to Open Recorder. The historical acknowledgements below use the [All Contributors emoji key](https://allcontributors.org/docs/en/emoji-key); the contributor graph above is the current record.

<details>
<summary>View historical acknowledgements</summary>

<!-- ALL-CONTRIBUTORS-LIST:START - Do not remove or modify this section -->
<!-- prettier-ignore-start -->
<!-- markdownlint-disable -->
<table>
  <tbody>
    <tr>
      <td align="center" valign="top" width="14.28%"><a href="https://github.com/imbhargav5"><img src="https://avatars.githubusercontent.com/u/2936644?v=4?s=100" width="100px;" alt="Bhargav Ponnapalli"/><br /><sub><b>Bhargav Ponnapalli</b></sub></a><br /><a href="https://github.com/imbhargav5/open-recorder/commits?author=imbhargav5" title="Code">💻</a> <a href="#maintenance-imbhargav5" title="Maintenance">🚧</a> <a href="#design-imbhargav5" title="Design">🎨</a> <a href="https://github.com/imbhargav5/open-recorder/commits?author=imbhargav5" title="Documentation">📖</a></td>
      <td align="center" valign="top" width="14.28%"><a href="https://github.com/Arushi-Gupta13"><img src="https://avatars.githubusercontent.com/u/114179213?v=4?s=100" width="100px;" alt="Arushi Gupta"/><br /><sub><b>Arushi Gupta</b></sub></a><br /><a href="https://github.com/imbhargav5/open-recorder/commits?author=Arushi-Gupta13" title="Code">💻</a> <a href="#maintenance-Arushi-Gupta13" title="Maintenance">🚧</a> <a href="#design-Arushi-Gupta13" title="Design">🎨</a> <a href="https://github.com/imbhargav5/open-recorder/commits?author=Arushi-Gupta13" title="Documentation">📖</a></td>
      <td align="center" valign="top" width="14.28%"><a href="https://github.com/siddharthvaddem"><img src="https://avatars.githubusercontent.com/u/70214527?v=4?s=100" width="100px;" alt="Siddharth Vaddem"/><br /><sub><b>Siddharth Vaddem</b></sub></a><br /><a href="https://github.com/imbhargav5/open-recorder/commits?author=siddharthvaddem" title="Code">💻</a></td>
      <td align="center" valign="top" width="14.28%"><a href="https://github.com/psiddharthdesign"><img src="https://avatars.githubusercontent.com/u/107192927?v=4?s=100" width="100px;" alt="Siddharth Ponnapalli"/><br /><sub><b>Siddharth Ponnapalli</b></sub></a><br /><a href="https://github.com/imbhargav5/open-recorder/commits?author=psiddharthdesign" title="Code">💻</a> <a href="#design-psiddharthdesign" title="Design">🎨</a></td>
      <td align="center" valign="top" width="14.28%"><a href="https://github.com/ilGianfri"><img src="https://avatars.githubusercontent.com/u/5341363?v=4?s=100" width="100px;" alt="Alessandro Spisso"/><br /><sub><b>Alessandro Spisso</b></sub></a><br /><a href="https://github.com/imbhargav5/open-recorder/commits?author=ilGianfri" title="Code">💻</a></td>
      <td align="center" valign="top" width="14.28%"><a href="https://github.com/KoopaCode"><img src="https://avatars.githubusercontent.com/u/115321970?v=4?s=100" width="100px;" alt="Andrew P. Harper"/><br /><sub><b>Andrew P. Harper</b></sub></a><br /><a href="https://github.com/imbhargav5/open-recorder/commits?author=KoopaCode" title="Code">💻</a></td>
      <td align="center" valign="top" width="14.28%"><a href="https://github.com/ateendra24"><img src="https://avatars.githubusercontent.com/u/88495030?v=4?s=100" width="100px;" alt="AP Solanki"/><br /><sub><b>AP Solanki</b></sub></a><br /><a href="https://github.com/imbhargav5/open-recorder/commits?author=ateendra24" title="Code">💻</a></td>
    </tr>
    <tr>
      <td align="center" valign="top" width="14.28%"><a href="https://github.com/JustinBenito"><img src="https://avatars.githubusercontent.com/u/83128918?v=4?s=100" width="100px;" alt="Justin Benito B"/><br /><sub><b>Justin Benito B</b></sub></a><br /><a href="https://github.com/imbhargav5/open-recorder/commits?author=JustinBenito" title="Code">💻</a></td>
      <td align="center" valign="top" width="14.28%"><a href="https://github.com/nikhilsolanki1403"><img src="https://avatars.githubusercontent.com/u/108502573?v=4?s=100" width="100px;" alt="Nikhil Solanki"/><br /><sub><b>Nikhil Solanki</b></sub></a><br /><a href="https://github.com/imbhargav5/open-recorder/commits?author=nikhilsolanki1403" title="Code">💻</a></td>
      <td align="center" valign="top" width="14.28%"><a href="https://github.com/windholyghost"><img src="https://avatars.githubusercontent.com/u/746067?v=4?s=100" width="100px;" alt="Felipe Novaes F Rocha"/><br /><sub><b>Felipe Novaes F Rocha</b></sub></a><br /><a href="https://github.com/imbhargav5/open-recorder/commits?author=windholyghost" title="Code">💻</a></td>
      <td align="center" valign="top" width="14.28%"><a href="https://github.com/noorsoltan40"><img src="https://avatars.githubusercontent.com/u/104130097?v=4?s=100" width="100px;" alt="NureddinSoltan"/><br /><sub><b>NureddinSoltan</b></sub></a><br /><a href="https://github.com/imbhargav5/open-recorder/commits?author=noorsoltan40" title="Code">💻</a></td>
      <td align="center" valign="top" width="14.28%"><a href="https://github.com/marcgabe15"><img src="https://avatars.githubusercontent.com/u/11833580?v=4?s=100" width="100px;" alt="Marc Diaz"/><br /><sub><b>Marc Diaz</b></sub></a><br /><a href="https://github.com/imbhargav5/open-recorder/commits?author=marcgabe15" title="Code">💻</a></td>
      <td align="center" valign="top" width="14.28%"><a href="https://github.com/idris-gadi"><img src="https://avatars.githubusercontent.com/u/73919102?v=4?s=100" width="100px;" alt="Idris Gadi"/><br /><sub><b>Idris Gadi</b></sub></a><br /><a href="https://github.com/imbhargav5/open-recorder/commits?author=idris-gadi" title="Code">💻</a></td>
      <td align="center" valign="top" width="14.28%"><a href="https://github.com/suenyiyang"><img src="https://avatars.githubusercontent.com/u/13210344?v=4?s=100" width="100px;" alt="Yiyang Suen"/><br /><sub><b>Yiyang Suen</b></sub></a><br /><a href="https://github.com/imbhargav5/open-recorder/commits?author=suenyiyang" title="Code">💻</a></td>
    </tr>
    <tr>
      <td align="center" valign="top" width="14.28%"><a href="https://github.com/LauZzL"><img src="https://avatars.githubusercontent.com/u/38743187?v=4?s=100" width="100px;" alt="LauZzL"/><br /><sub><b>LauZzL</b></sub></a><br /><a href="https://github.com/imbhargav5/open-recorder/commits?author=LauZzL" title="Code">💻</a></td>
      <td align="center" valign="top" width="14.28%"><a href="https://github.com/FlyingThaCat"><img src="https://avatars.githubusercontent.com/u/95353217?v=4?s=100" width="100px;" alt="john"/><br /><sub><b>john</b></sub></a><br /><a href="https://github.com/imbhargav5/open-recorder/commits?author=FlyingThaCat" title="Code">💻</a></td>
      <td align="center" valign="top" width="14.28%"><a href="https://github.com/dankestmirror"><img src="https://avatars.githubusercontent.com/u/49257000?v=4?s=100" width="100px;" alt="Kilian"/><br /><sub><b>Kilian</b></sub></a><br /><a href="https://github.com/imbhargav5/open-recorder/commits?author=dankestmirror" title="Code">💻</a></td>
      <td align="center" valign="top" width="14.28%"><a href="https://github.com/webadderall"><img src="https://avatars.githubusercontent.com/u/131426131?v=4?s=100" width="100px;" alt="webadderall"/><br /><sub><b>webadderall</b></sub></a><br /><a href="https://github.com/imbhargav5/open-recorder/commits?author=webadderall" title="Code">💻</a></td>
    </tr>
  </tbody>
</table>

<!-- markdownlint-restore -->
<!-- prettier-ignore-end -->

<!-- ALL-CONTRIBUTORS-LIST:END -->

</details>

## License

Open Recorder is licensed under the [Apache License 2.0](LICENSE). See the MIT notices for [OpenScreen](licenses/LICENSE-OpenScreen) and [RECORDLY](licenses/LICENSE-RECORDLY).
