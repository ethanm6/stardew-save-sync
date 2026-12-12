#!/usr/bin/env bash
# Stardew Save Sync launcher for the native Linux build.
set -euo pipefail
cd "$(dirname "$0")"

if ! command -v pwsh >/dev/null 2>&1; then
    echo "PowerShell 7 (pwsh) is required on Linux:" >&2
    echo "  https://learn.microsoft.com/powershell/scripting/install/installing-powershell-on-linux" >&2
    exit 1
fi

exec pwsh -NoProfile -File ./StardewSaveSync.ps1 "$@"
