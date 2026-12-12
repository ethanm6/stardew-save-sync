# Stardew Save Sync

Copies one Stardew Valley 1.6 farm between a PC and an Android phone over USB ADB.

## Requirements

- Windows 10/11 with PowerShell 5.1 (built in), or Linux with [PowerShell 7](https://learn.microsoft.com/powershell/scripting/install/installing-powershell-on-linux) (`pwsh`)
- [Android platform-tools](https://developer.android.com/studio/releases/platform-tools) (`adb`)
- USB debugging enabled and USB mode set to "File transfer"
- Stardew Valley 1.6.x on both devices
- Steam Cloud disabled for Stardew Valley on the PC (app ID `413150`)

On Linux, only the native Steam build is supported (saves in
`~/.config/StardewValley/Saves`). Proton and Steam Deck prefixes are not
handled automatically; use `-PcSaves` for those.

## Usage

1. Close Stardew Valley on both devices.
2. Connect the phone and accept the USB debugging prompt.
3. Start the program:
   - Windows: run `StardewSaveSync.bat`
   - Linux: run `./stardew-save-sync.sh` (or `pwsh ./StardewSaveSync.ps1`)

The first run asks which farm to sync (the newest PC save or the newest phone
save) and remembers it.

Menu:

- `1` Transfer the newest save
- `2` Revert the last transfer
- `3` Change the transfer farm
- `Esc` Exit

The newer copy is detected by file time, then play time. Identical copies do
nothing.

## Command line

```powershell
.\StardewSaveSync.ps1 -Mode Push     # PC -> phone
.\StardewSaveSync.ps1 -Mode Pull     # phone -> PC
.\StardewSaveSync.ps1 -Farm "Name"   # one-run farm override
```

On Linux use `./stardew-save-sync.sh` with the same arguments. `-AdbPath` and
`-PcSaves` are available for non-standard installs.

## Data and backups

Everything is stored outside the program folder:

- Windows: `%LOCALAPPDATA%\StardewSaveSync`
- Linux: `~/.local/share/StardewSaveSync` (or `$XDG_DATA_HOME`)

Contents:

- `Backups/` - last 10 backups per device
- `sync.log` - log
- `settings.json` - remembered farm
- `last-transfer.json` - used by option 2

Each transfer backs up the copy being overwritten and verifies both files with
MD5. Each device keeps its own zoom/UI settings. Other farms on either device
are never touched.

## Troubleshooting

- **No phone detected** - check the cable, enable USB debugging, pick "File
  transfer", and accept the authorization prompt.
- **Game is running** - close Stardew Valley on both devices.
- **Phone has no copy of the farm** - option 1 creates it from the PC copy.
- **"Resume where you left off"** - after a transfer, decline it so the synced
  save loads.
- **`pwsh: command not found`** - install PowerShell 7 (see Requirements).
- **`adb: command not found`** - install platform-tools (`sudo apt install adb`
  on Debian/Ubuntu) or pass `-AdbPath`.

## License

GPL-3.0-or-later. See [LICENSE](LICENSE).

Not affiliated with ConcernedApe. No game files are included.
