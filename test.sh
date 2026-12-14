#!/bin/bash
set -euo pipefail
cd "$(dirname "$0")"
if [[ ! -f .build/ClipShelf.iconset/icon_32x32.png ]]; then
    mkdir -p .build/ClipShelf.iconset
    Tools/compile Tools/Icon.swift -o .build/icon
    .build/icon .build/ClipShelf.iconset .build/fixture.icns
fi
Tools/compile -parse-as-library Sources/ClipShelf/Vault.swift Sources/ClipShelf/TouchUnlock.swift Sources/ClipShelf/System.swift Sources/ClipShelf/PanelLayout.swift Tests/Checks.swift -o .build/checks
.build/checks
