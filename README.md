



# KeyNav

https://github.com/user-attachments/assets/31c37c24-f05f-4ca0-b6c5-0ab15cdcc1ca

![KeyNav window mode across three monitors: visible windows get a letter label; hidden and minimized windows appear as labeled thumbnails on the main screen](docs/demo.png)

Keyboard (and mouse) navigation for macOS windows and controls.

KeyNav is a small menu bar app. Press a shortcut and every window on the current Space gets a big letter label. Type the letter to jump to that window. Press another shortcut and every clickable control in the active window gets a label. Type it to click.

- **Window mode** (default `⌥Space`)
  - Windows you can see get a label right on top of them.
  - Windows that are covered, minimized or hidden appear as thumbnails in a strip at the bottom of the main screen, each with its own label.
  - Picking a window brings it to the front, puts the keyboard focus back where you left it (or on its first text field), and moves the mouse pointer to the window's center.
- **Element mode** (default `⌥F`)
  - Labels buttons, links, text fields, checkboxes, tabs, list rows and more in the frontmost window.
  - Typing a label clicks that control. Text fields get keyboard focus instead.
- **Mouse control**
  - Hold the middle button to open the window picker.
  - Scroll to highlight a window, then middle-click to switch to it, all without touching the keyboard.
- **Translate** (default `⌥T`)
  - Translates the selected text in any app, in a small card next to it.
  - Single words come from your own StarDict dictionaries, short phrases from Google Translate, and sentences from OpenAI.
  - Also available as a [PopClip](https://www.popclip.app) button.
- **Voice typing** (hold `Space`)
  - Hold Space and talk, then release: the text goes into the focused text field.
  - Transcribed on your Mac with Whisper. English, Chinese and a mix of both.
  - Press `Tab` while talking to open a review window. Clean up, rewrite or translate the text, check its wording, then insert it, copy it or save it to Apple Notes.
- **TradingView watchlist** (default `⌥W`)
  - Opens your TradingView page full screen, logged in, with promo popups closed automatically.

It's built on the macOS Accessibility API, works on multiple monitors, and works while a non-Latin input method (such as Pinyin) is active.

## Requirements

- macOS 14 (Sonoma) or later.
- Xcode or the Xcode Command Line Tools (Swift 5.10+).
- [CMake](https://cmake.org) (`brew install cmake`), used once to build llama.cpp and whisper.cpp.
- A free **Apple Development** signing certificate. A paid developer account is *not* needed (see [Building](#building)).

## Building

```bash
git clone git@github.com:alxwang/keyNav.git
cd keyNav
./build.sh install     # builds, signs, copies to /Applications and launches
```

`./build.sh` on its own builds `build/KeyNav.app` without installing it. Run `swift test` to run the unit tests.

The first build also downloads and compiles [llama.cpp](https://github.com/ggml-org/llama.cpp) and [whisper.cpp](https://github.com/ggml-org/whisper.cpp) (pinned versions, Metal enabled) into `Vendor/`, which takes a few minutes. Later builds skip this. The scripts are `Scripts/build-llama.sh` and `Scripts/build-whisper.sh`.

### Signing certificate (one-time)

macOS ties the Accessibility and Screen Recording permissions to the app's code signature. An ad-hoc signed app gets a new signature on every build, so you would have to grant the permissions again each time. `build.sh` therefore signs with your **Apple Development** certificate, which stays the same across builds.

To get the certificate for free:

1. Open Xcode → **Settings → Accounts**, then add your Apple ID.
2. Select the "(Personal Team)" entry → **Manage Certificates…** → **+** → **Apple Development**.

`build.sh` finds that certificate automatically. If you have more than one, choose one explicitly:

```bash
security find-identity -v -p codesigning           # list identities
KEYNAV_SIGN_IDENTITY=<hash> ./build.sh install
```

## First launch: permissions

KeyNav shows a setup window on first launch. It needs two permissions, both under **System Settings → Privacy & Security**:

| Permission | Why |
|---|---|
| **Microphone** (for voice typing) | Records while you hold Space. Audio never leaves your Mac. |
| **Automation → Notes** (optional) | Asked the first time you save to Notes from the review window. |
| **Location** (optional) | Asked the first time the review window opens. Puts the district and city in note titles. Without it, titles have only the date and time. |
| **Accessibility** (required) | Reads windows and controls, clicks them, and catches the global shortcuts. |
| **Screen Recording** (optional) | Captures thumbnails of hidden or covered windows. Without it, the strip shows app icons instead. |

After granting Screen Recording, quit and reopen KeyNav from the menu bar icon.

## Usage

### Window mode: `⌥Space`

| Action | What it does |
|---|---|
| Type a label | Switch to that window |
| `Return` | Switch to the window highlighted with the mouse wheel (see below) |

### Mouse

You can switch windows with the mouse alone:

1. **Hold the middle button** (the wheel button) for about 0.4 s. The window picker opens, and you can let go.
2. **Scroll the wheel** to move a highlight from label to label, looping at either end. The highlighted label gets bigger with inverted colors, and its window (or thumbnail) gets an outline. On a trackpad, two-finger scroll; one step is about 40 points of scrolling.
3. **Middle-click** to switch to the highlighted window.

| Mouse action | When | What it does |
|---|---|---|
| Hold middle button ~0.4 s | Any time | Opens window mode |
| Quick middle click | Any time | Works as usual (for example, opens a link in a new tab), just a moment later |
| Middle-button drag | Any time | Works as usual (for example, panning) |
| Scroll | Window mode | Moves the highlight. The app underneath doesn't scroll. |
| Middle click | Window mode | Switches to the highlighted window |
| Left or right click | Either mode | Closes the labels. The click still reaches the app. |

The labels never take focus or catch the mouse. Clicks go through them, and buttons that only show on hover stay visible under the labels. To turn the middle-button gesture off, go to **Settings → General → Hold the middle mouse button to show windows**.

### Element mode: `⌥F`

![Element mode on a GitHub page: every button, link, tab and file row has a one- or two-letter label](docs/demo-elements.png)

| Action | What it does |
|---|---|
| Type a label | Click that control (text fields get keyboard focus instead) |
| Hold `⇧` on the last letter | Right-click |
| Hold `⌘` on the last letter | ⌘-click (for example, open a link in a new tab) |
| Hold `⌥` on the last letter | Click, then label the window again for the next click |
| `Tab` | Switch between *important* controls (the default) and *all* controls |

By default, element mode labels only the important controls. It leaves out things nested inside a clickable row or link, unnamed decorative buttons, duplicate links, and labels that would overlap. Press `Tab` to see everything.

### In both modes

| Key | What it does |
|---|---|
| `⌫` | Remove the last typed letter |
| `Esc`, the shortcut again, or any click | Close the labels |
| Hold `Space` | Hide the labels while held, to see what's underneath |

Labels use home-row letters first (`a s d f j k l …`). When there are more items than letters, some labels get two letters, and no label is ever the start of another.

### Translate: `⌥T`

Select text in any app and press `⌥T`. KeyNav picks the translator by the size of the selection:

| Selection | Translated by |
|---|---|
| One word (up to 4 Chinese characters) | Your StarDict dictionaries, offline. Inflected forms are found too ("running" finds "run"). Words no dictionary has go to Google. |
| A short phrase (up to 6 words, no sentence punctuation) | Google Translate's free web endpoint, with MyMemory as a backup |
| A sentence or paragraph | OpenAI, streamed as it's written |

English is translated into Simplified Chinese, and Chinese into English. `Esc` or a click elsewhere closes the card, and **Copy** copies the result.

KeyNav reads the selection through Accessibility. For apps that don't share it (often Chrome), it sends `⌘C` and puts the clipboard back afterwards.

Set it up in **Settings → Translate**:

- **Dictionaries:** put StarDict dictionaries (`.ifo`, `.idx`, `.dict.dz`) in `~/Library/Application Support/KeyNav/Dictionaries`, or choose another folder. Each dictionary has its own on/off switch. No dictionaries ship with KeyNav.
- **Sentences and paragraphs:** choose **OpenAI** or a **local model**.
  - OpenAI: paste an API key, which is stored in the macOS Keychain, then pick a model from the list your key can use. Reasoning models are asked for the lowest reasoning effort, to keep them fast.
  - Local: click **Download** to get [Hunyuan-MT-7B](https://huggingface.co/tencent/Hunyuan-MT-7B), Tencent's translation model (4.6 GB GGUF). It runs inside KeyNav on the GPU through llama.cpp: free, offline and private. It loads on first use and unloads after 5 idle minutes.

**PopClip:** double-click `PopClip/KeyNavTranslate.popclipext` to add a Translate button to PopClip. See [PopClip/README.md](PopClip/README.md). Other tools can use the same URL: `open -g "keynav://translate?text=hello"`.

### Voice typing: hold `Space`

1. Hold `Space` for about 0.6 s. A translucent bar appears at the bottom of the screen and starts recording.
2. Keep holding and talk. The bar shows what it has heard so far.
3. Release `Space`. After 0.3 s, the text is pasted into the focused text field. If no text field is focused, it goes onto the clipboard instead. Press `Space` again within those 0.3 s to keep talking. `Esc` cancels.

A short `Space` press still types a space (on release), fast typing keeps its order, and Space-drag (panning in design apps) still works.

Speech is transcribed on your Mac by [whisper.cpp](https://github.com/ggml-org/whisper.cpp) on the GPU. In **Settings → Voice**, download a model (large-v3-turbo q5_0, 574 MB, is recommended), choose the spoken language (automatic, Chinese with English words, English or Chinese), and set how long to hold Space. KeyNav asks for microphone access the first time.

#### Quick mode and review mode

Press `Tab` while talking to switch between two modes. The bar shows the current mode.

- **⚡ Quick** (default): the bar is see-through. Releasing `Space` inserts the text as you said it.
- **▣ Review**: the bar turns solid. Releasing `Space` opens the review window. The window stays open until you choose what to do with the text.

In the review window you can edit the text directly. Every button has a shortcut:

| Key | What it does |
|---|---|
| `⌘0` | The text as said (or as translated) |
| `⌘1` | Light cleanup: removes filler words and false starts, and fixes punctuation. Keeps your wording. |
| `⌘2` | Rewrite: clear, well-ordered written text. Keeps every point, your terms and your tone. |
| `⌘T` | Translate (Chinese ⇄ English). Press again to go back. After translating, `⌘1` and `⌘2` work on the translation. |
| `⌘↩` | Insert into the text field you were dictating into |
| `⇧⌘C` | Copy to the clipboard |
| `⌘N` | Save as a new note in Apple Notes, titled with the date, time and place, for example `2026-12-08 15:42 · District, City` |
| `Esc` | Close |
| Hold `Space` | Dictate more. It is added to the end. |
| `⌘=` / `⌘−` | Bigger or smaller. `⌥⌘0` returns to the automatic size. |

Each version is kept, so you can switch between them to compare.

Cleanup, rewrite and the wording check use a local Qwen3.5 model (9B recommended, 5.7 GB; 4B is faster). Download it in **Settings → Voice**. Translation uses the local Hunyuan-MT model if you chose it in **Settings → Translate**, and the web translator otherwise.

**Wording check:** each time the text changes, the local model looks for unfair stereotypes, misleading or unsupported claims, and unfinished work described as done. Anything it finds is listed under the text with a suggested alternative. It never changes the text. Ordinary generalizations, analogies, metaphors and humor are not flagged. You can turn it off in **Settings → Voice**. A small model can miss things or flag things wrongly, so treat it as a second look, not a verdict.

**Size:** the bar and the review window are drawn larger on an external monitor than on the built-in screen. They assume an external monitor is read from about 5 feet and the laptop screen from about 2 feet. The size is worked out from each display's physical size, and it changes when you drag the window to another screen. `⌘=` and `⌘−` adjust it, remembered separately for the built-in screen and for external monitors.

### TradingView watchlist: `⌥W`

`⌥W` opens [TradingView](https://www.tradingview.com/chart/) full screen in a dark panel. Log in once inside it and it stays logged in; open the watchlist in the right sidebar and TradingView remembers it.

| Key | What it does |
|---|---|
| `⌥W` while closed | Open the panel |
| `⌥W` while open, or `⌘R` | Reload the page |
| `Esc` | Close the panel |

While closed, the page is paused and uses no CPU or network; if it was closed for more than 30 seconds, it reloads on open so prices are current. Popups that appear inside the page on their own (promos, banners) are closed automatically; popups you open yourself are left alone. You can turn that off and change the page in **Settings → General**.

## Settings

Open **Settings…** from the menu bar icon. You can change:

- **General**: the shortcuts (click and press a new combination), launch at login, label letters, the middle-button gesture, the TradingView page and popup closing, and pause.
- **Appearance**: label size, colors and opacity.
- **Behavior**: focus restore, cursor movement, which kinds of controls get labels, important-only labeling, the label limit, and Chromium browser IDs.
- **Thumbnails**: size, whether minimized and hidden windows are included, and the snapshot cache.
- **Translate**: the shortcut, the dictionary folder with a switch per dictionary, OpenAI or the local model for sentences, and the OpenAI key and model.
- **Voice**: hold-to-dictate on or off, the hold time, the spoken language, the Whisper model, the cleanup model, and the wording check.
- **Exclusions**: apps to leave out of window mode, element mode, or both.
- **Permissions** and **About**: permission status, and settings export, import and reset.

## Tips and limitations

- **Shortcuts do nothing:** while a password field is focused, macOS turns on *Secure Input*, which blocks global shortcuts. The menu bar menu shows a warning when this happens.
- **Shortcut conflicts:** a shortcut you choose replaces the same combination in every app. For example, `⌃Tab` stops switching tabs in browsers and editors.
- **Chromium and Electron apps** (Chrome, VS Code, Slack and others) are asked to turn on their accessibility tree when you first label them, so the first scan can take a moment.
- **Other Spaces:** only windows on the current Space are shown.
- **Screenshots:** `⌘⇧3`, `⌘⇧4` and `⌘⇧5` work while labels are shown, and the labels stay on screen. While a screenshot is in progress, every key goes to macOS (for example, `Space` switches `⌘⇧4` to window capture), and clicks don't close the labels. The labels take the keyboard back when you release the mouse after `⌘⇧4`, after 20 seconds or the first `Esc` with `⌘⇧5`, and right away with `⌘⇧3`.

## How it works

The full design is in [design.md](design.md). In short:

- Window positions and stacking order come from `CGWindowListCopyWindowInfo`.
- A window counts as visible if a large enough part of it isn't covered by other windows.
- Thumbnails are captured with ScreenCaptureKit.
- Controls are found by walking the window's Accessibility tree.
- A single event tap handles the shortcuts and overlay keys, so the target app keeps keyboard focus the whole time.

```
Sources/KeyNav/
├── App/        app delegate, menu bar, permissions, onboarding
├── Core/       event tap, mode state machine, label generator, AX helpers
├── Windows/    window list, visibility analysis, thumbnails, activation
├── Elements/   accessibility-tree scanner, clicking
├── Translate/  selection reading, StarDict reader, web, OpenAI and local (llama.cpp) translators, result card
├── Voice/      recording, whisper.cpp transcription, dictation bar, review window, cleanup and
│               wording check (local Qwen3.5), Apple Notes, per-screen UI size
├── Watchlist/  TradingView panel and in-page popup closer
├── Overlay/    label and thumbnail drawing
└── Settings/   settings model and SwiftUI settings window
```

## License

[MIT](LICENSE)
