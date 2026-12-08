#!/bin/zsh
# Hand the selection to KeyNav without bringing it to the front (-g).
# Exit 1 (PopClip shows ✗) if KeyNav isn't installed.
open -g "keynav://translate?text=${POPCLIP_URLENCODED_TEXT}" || exit 1
