# KeyNav Translate for PopClip

Adds a **Translate** button to [PopClip](https://www.popclip.app). It sends the selected text to KeyNav, which shows the translation card at the mouse:

- one word: your StarDict dictionaries
- a short phrase: Google Translate (MyMemory as a backup)
- a sentence or paragraph: OpenAI

KeyNav must be installed and running. Set up dictionaries and the OpenAI key in **KeyNav Settings → Translate**.

## Install

Double-click `KeyNavTranslate.popclipext` in Finder, then confirm in PopClip.

PopClip warns that the extension is unsigned and runs a shell script. The whole script is one line in `translate.sh`:

```zsh
open -g "keynav://translate?text=${POPCLIP_URLENCODED_TEXT}"
```

`-g` opens the link without bringing KeyNav to the front, so the app you're reading keeps focus.

If PopClip refuses to load an unsigned extension, run this in Terminal, then quit and reopen PopClip:

```bash
defaults write com.pilotmoon.popclip LoadUnsignedExtensions -bool YES
```

## Without PopClip

Any tool can trigger the same translation by opening a URL:

```bash
open -g "keynav://translate?text=hello%20world"
```
