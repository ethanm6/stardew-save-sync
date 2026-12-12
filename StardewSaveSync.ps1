<#
    Stardew Save Sync
    -----------------
    Copies one Stardew Valley farm between this PC and an Android phone over USB ADB.

    Usage (from cmd/PowerShell, or via StardewSaveSync.bat on Windows):
        StardewSaveSync.ps1                       # menu; chooses the farm on first run
        StardewSaveSync.ps1 -Mode Push            # force PC -> phone
        StardewSaveSync.ps1 -Mode Pull            # force phone -> PC
        StardewSaveSync.ps1 -Farm "FarmName"      # override the remembered farm for this run

    Linux:
        ./stardew-save-sync.sh                    # same menu; needs PowerShell 7 (pwsh)

    Menu:
        1) Transfer the newest save. The newer of the two copies is detected
           automatically (file time, then play time as a tie-breaker) and copied
           over the older one. Identical copies do nothing.
        2) Revert to the last backup. Undoes the most recent successful transfer
           by restoring the copy it overwrote, from that transfer's backup.
        3) Change the transfer farm. The choice is remembered for later runs.

    Farm selection:
        The first run offers the newest PC save and the newest phone save as
        choices, then remembers the pick in settings.json. Later runs use it
        without asking. -Farm overrides it for one run without changing it.

    Runtime data:
        Backups, sync.log, last-transfer.json, settings.json, and temporary
        files are stored outside the program folder:
            Windows: %LOCALAPPDATA%\StardewSaveSync
            Linux:   ~/.local/share/StardewSaveSync (or $XDG_DATA_HOME)
        Files from the old layout are moved there automatically on the next run.

    Safety:
        * Refuses to run while Stardew Valley is open on either device.
        * Backs up the copy being overwritten (last 10 kept per side).
        * Keeps each device's own zoom/UI settings (read from its backup before overwriting).
        * Verifies both files with MD5 after every transfer.
        * Never touches the other farms in the Saves folder.

    License:
        GPL-3.0-or-later. See LICENSE. Not affiliated with ConcernedApe;
        no game files are included.
#>

[CmdletBinding()]
param(
    [ValidateSet('Push', 'Pull')]
    [string]$Mode,

    [string]$Farm = '',

    # Optional overrides (normally leave these alone).
    [string]$AdbPath = '',
    [string]$PcSaves = ''
)

$ErrorActionPreference = 'Stop'

# PowerShell 5.1 (Windows) and PowerShell 7 (Windows/Linux) are supported.
# $IsWindows/$IsLinux do not exist on 5.1, so use the runtime platform instead.
$script:IsWindowsHost = ([System.Environment]::OSVersion.Platform -eq [System.PlatformID]::Win32NT)

# Capture the optional -PcSaves override before the default below assigns the
# same script-scope variable (PowerShell parameters live in script scope too).
$pcSavesOverride = $PcSaves

$script:ToolDir = Split-Path -Parent $MyInvocation.MyCommand.Path

# Runtime data (backups, log, last-transfer record, temp files) lives outside
# the program folder so the script folder can stay clean and read-only.
if ($script:IsWindowsHost) {
    $script:DataRoot = $env:LOCALAPPDATA
    if (-not $script:DataRoot) { $script:DataRoot = $env:APPDATA }
}
else {
    $script:DataRoot = $env:XDG_DATA_HOME
    if (-not $script:DataRoot -and $env:HOME) {
        $script:DataRoot = Join-Path (Join-Path $env:HOME '.local') 'share'
    }
}
if (-not $script:DataRoot) { $script:DataRoot = $script:ToolDir }

$script:DataDir   = Join-Path $script:DataRoot 'StardewSaveSync'
$script:LogFile   = Join-Path $script:DataDir 'sync.log'
$script:BackupDir = Join-Path $script:DataDir 'Backups'
$script:TransferRecord = Join-Path $script:DataDir 'last-transfer.json'
$script:SettingsFile   = Join-Path $script:DataDir 'settings.json'
$script:TmpDir    = Join-Path $script:DataDir '_tmp'

# Native Linux saves live in the XDG config folder; Windows keeps them in
# %APPDATA%. Proton/Steam Deck prefixes are not handled - use -PcSaves for those.
if ($script:IsWindowsHost) {
    if ($env:APPDATA) {
        $script:PcSaves = Join-Path (Join-Path $env:APPDATA 'StardewValley') 'Saves'
    }
    else {
        $script:PcSaves = Join-Path (Join-Path $script:ToolDir 'StardewValley') 'Saves'
    }
}
else {
    $configHome = $env:XDG_CONFIG_HOME
    if (-not $configHome -and $env:HOME) { $configHome = Join-Path $env:HOME '.config' }
    if (-not $configHome) { $configHome = Join-Path $script:ToolDir '.config' }
    $script:PcSaves = Join-Path (Join-Path $configHome 'StardewValley') 'Saves'
}

$script:Package   = 'com.chucklefish.stardewvalley'
$script:Adb       = $null
$script:Serial    = $null
$script:AdbPathOverride = $null

if ($AdbPath) { $script:AdbPathOverride = $AdbPath }
if ($pcSavesOverride) { $script:PcSaves = $pcSavesOverride }

# ---------------------------------------------------------------------------
# Helpers
# ---------------------------------------------------------------------------

function Write-SyncLog {
    param(
        [string]$Message = '',
        [ValidateSet('INFO', 'OK', 'WARN', 'ERROR')]
        [string]$Level = 'INFO'
    )

    $line = '{0} [{1}] {2}' -f (Get-Date -Format 'yyyy-MM-dd HH:mm:ss'), $Level, $Message
    try { Add-Content -Path $script:LogFile -Value $line -Encoding UTF8 } catch { }

    switch ($Level) {
        'ERROR' { Write-Host $Message -ForegroundColor Red }
        'WARN'  { Write-Host $Message -ForegroundColor Yellow }
        'OK'    { Write-Host $Message -ForegroundColor Green }
        default { Write-Host $Message }
    }
}

function Initialize-DataDir {
    # Create the per-user data folder, then move anything left beside the
    # script by an older version into it. This keeps the program folder free
    # of saves, logs, and backups (and safe to publish or place read-only).
    if (-not (Test-Path -LiteralPath $script:DataDir)) {
        New-Item -ItemType Directory -Force -Path $script:DataDir | Out-Null
    }

    $legacyNames = @('Backups', '_tmp', 'sync.log', 'sync.log.old', 'last-transfer.json')
    foreach ($name in $legacyNames) {
        $oldPath = Join-Path $script:ToolDir $name
        $newPath = Join-Path $script:DataDir $name

        if (-not (Test-Path -LiteralPath $oldPath)) { continue }
        if (Test-Path -LiteralPath $newPath) { continue }

        try {
            Move-Item -LiteralPath $oldPath -Destination $newPath -Force
        }
        catch {
            try {
                Copy-Item -LiteralPath $oldPath -Destination $newPath -Recurse -Force
                Remove-Item -LiteralPath $oldPath -Recurse -Force -ErrorAction SilentlyContinue
            }
            catch {
                Write-Host "Warning: could not move $oldPath to $newPath; leaving the old copy in place." -ForegroundColor Yellow
            }
        }
    }

    # If the last-transfer record was written by the old layout, its backup
    # folder still points at the program directory. Remap that prefix so the
    # revert option keeps working after the move.
    $recordPath = Join-Path $script:DataDir 'last-transfer.json'
    if (Test-Path -LiteralPath $recordPath) {
        try {
            $record = Get-Content -LiteralPath $recordPath -Raw -Encoding UTF8 | ConvertFrom-Json
            $sep = [IO.Path]::DirectorySeparatorChar
            $oldPrefix = $script:ToolDir.TrimEnd([char[]]@('\', '/'))
            $newPrefix = $script:DataDir.TrimEnd([char[]]@('\', '/'))
            $folder = [string]$record.BackupFolder

            if ($record -and $folder -and
                ($folder -ieq $oldPrefix -or
                 $folder.StartsWith($oldPrefix + $sep, [StringComparison]::OrdinalIgnoreCase))) {
                $record.BackupFolder = $newPrefix + $folder.Substring($oldPrefix.Length)
                $record | ConvertTo-Json | Set-Content -LiteralPath $recordPath -Encoding UTF8
            }
        }
        catch {
            Write-Host "Warning: could not update $recordPath after the move." -ForegroundColor Yellow
        }
    }
}

function Get-SavedFarm {
    # The farm chosen on the first run (or through menu option 3).
    if (-not (Test-Path -LiteralPath $script:SettingsFile)) { return $null }

    try {
        $settings = Get-Content -LiteralPath $script:SettingsFile -Raw -Encoding UTF8 | ConvertFrom-Json
        $farm = [string]$settings.Farm
        if ($farm) { return $farm.Trim() }
    }
    catch {
        Write-SyncLog "Warning: could not read $($script:SettingsFile); the farm will be chosen again." 'WARN'
    }

    return $null
}

function Save-FarmSelection {
    param([string]$FarmName)

    $settings = [pscustomobject]@{
        Farm     = $FarmName
        ChosenAt = (Get-Date).ToString('o')
    }

    try {
        $settings | ConvertTo-Json | Set-Content -LiteralPath $script:SettingsFile -Encoding UTF8
    }
    catch {
        Write-SyncLog "Warning: could not save the transfer farm: $($_.Exception.Message)" 'WARN'
    }
}

function Get-PcFarms {
    # Only complete saves (main file + SaveGameInfo) are offered.
    $farms = @()
    if (-not (Test-Path -LiteralPath $script:PcSaves)) { return @() }

    foreach ($dir in Get-ChildItem -LiteralPath $script:PcSaves -Directory -ErrorAction SilentlyContinue) {
        $name = $dir.Name
        if (-not (Test-Path -LiteralPath (Join-Path $dir.FullName $name) -PathType Leaf)) { continue }
        if (-not (Test-Path -LiteralPath (Join-Path $dir.FullName 'SaveGameInfo') -PathType Leaf)) { continue }
        $farms += $name
    }

    return @($farms)
}

function Get-PhoneFarmNames {
    param([string]$RemoteRoot)

    if (-not $RemoteRoot) { return @() }

    $result = Invoke-Adb -AdbArgs @('shell', "ls -1 '$RemoteRoot'")
    if ($result.Code -ne 0 -or $result.Output -match 'No such file') { return @() }

    $names = @()
    foreach ($line in ($result.Output -split "`r?`n")) {
        $name = $line.Trim()
        if (-not $name) { continue }
        if ($name -eq 'EMERGENCY_SAVE' -or $name -eq 'lost+found') { continue }
        $names += $name
    }

    return @($names)
}

function Get-PcFarmInfo {
    param([string[]]$Farms)

    $items = @()
    foreach ($name in $Farms) {
        $farmDir = Join-Path $script:PcSaves $name
        $main = Join-Path $farmDir $name
        $info = Join-Path $farmDir 'SaveGameInfo'
        if (-not (Test-Path -LiteralPath $main) -or -not (Test-Path -LiteralPath $info)) { continue }

        $item = Get-Item -LiteralPath $main
        $summary = Read-SaveSummary (Get-Content -LiteralPath $info -Raw -Encoding UTF8)

        $items += [pscustomobject]@{
            Farm     = $name
            Side     = 'PC'
            Time     = ([DateTimeOffset]$item.LastWriteTimeUtc).ToUnixTimeSeconds()
            PlayedMs = $summary.PlayedMs
        }
    }

    return @($items)
}

function Get-PhoneFarmInfo {
    param(
        [string]$RemoteRoot,
        [string[]]$Farms
    )

    $items = @()
    if (-not $RemoteRoot) { return @() }

    foreach ($name in $Farms) {
        $remoteFarm = "$RemoteRoot/$name"
        $time = Get-RemoteMTime "$remoteFarm/$name"
        if ($null -eq $time) { continue }

        $summary = Read-SaveSummary (Get-RemoteText "$remoteFarm/SaveGameInfo")

        $items += [pscustomobject]@{
            Farm     = $name
            Side     = 'Phone'
            Time     = [long]$time
            PlayedMs = $summary.PlayedMs
        }
    }

    return @($items)
}

function Get-NewestFarmInfo {
    param($Items)

    $best = $null
    foreach ($item in @($Items)) {
        if ($null -eq $item) { continue }

        if ($null -eq $best) { $best = $item; continue }

        if ($item.Time -gt $best.Time) { $best = $item; continue }

        if ($item.Time -eq $best.Time) {
            if ($null -ne $item.PlayedMs -and
                ($null -eq $best.PlayedMs -or $item.PlayedMs -gt $best.PlayedMs)) {
                $best = $item
            }
        }
    }

    return $best
}

function Format-PlayedMs {
    param($Ms)

    if ($null -eq $Ms) { return 'play time unknown' }
    $hours = [int][math]::Floor([double]$Ms / 3600000)
    $minutes = [int][math]::Floor(([double]$Ms % 3600000) / 60000)
    return ('play {0}h {1:D2}m' -f $hours, $minutes)
}

function Select-InitialFarm {
    param(
        [string[]]$PcFarms,
        [string]$RemoteRoot,
        [switch]$NonInteractive
    )

    $pcNewest = Get-NewestFarmInfo (Get-PcFarmInfo -Farms $PcFarms)

    $phoneNewest = $null
    $phoneNames = @(Get-PhoneFarmNames -RemoteRoot $RemoteRoot)
    if ($phoneNames.Count -gt 0) {
        # Only farms the PC also has: a phone-only farm can never be pulled,
        # and this also keeps the phone's separate farm out of the list.
        $shared = @($PcFarms | Where-Object { $phoneNames -contains $_ })
        $phoneNewest = Get-NewestFarmInfo (Get-PhoneFarmInfo -RemoteRoot $RemoteRoot -Farms $shared)
    }

    $candidates = @()
    if ($pcNewest) { $candidates += $pcNewest }
    if ($phoneNewest -and (-not $pcNewest -or $phoneNewest.Farm -ne $pcNewest.Farm)) {
        $candidates += $phoneNewest
    }

    if ($candidates.Count -eq 0) { return $null }

    if ($candidates.Count -eq 1) {
        Write-SyncLog "First run: using $($candidates[0].Farm)." 'OK'
        return $candidates[0].Farm
    }

    if ($NonInteractive) { return $null }

    Write-SyncLog ''
    Write-SyncLog 'First run: choose the save to sync from now on.'
    for ($i = 0; $i -lt $candidates.Count; $i++) {
        $c = $candidates[$i]
        Write-SyncLog ("  {0}) {1,-6} {2,-24} {3} | last saved {4}" -f ($i + 1), $c.Side, $c.Farm, (Format-PlayedMs $c.PlayedMs), (Format-Epoch $c.Time))
    }
    Write-SyncLog ''
    Write-SyncLog "Press 1-$($candidates.Count), or Esc."
    Write-SyncLog 'The choice is remembered and can be changed later with option 3.'

    while ($true) {
        $pick = Read-NumberedChoice -Max $candidates.Count
        if ($null -eq $pick) { return $null }
        if ($pick -gt 0) { return $candidates[$pick - 1].Farm }
        Write-SyncLog "Please enter a number from 1 to $($candidates.Count), or Esc." 'WARN'
    }
}

function Select-FarmInteractive {
    param(
        [string]$CurrentFarm,
        [string[]]$PcFarms,
        [string]$RemoteRoot
    )

    if ($PcFarms.Count -le 1) {
        Write-SyncLog 'Only one PC farm is available, so there is nothing to change.'
        return $null
    }

    $pcInfos = @(Get-PcFarmInfo -Farms $PcFarms)
    $phoneNames = @(Get-PhoneFarmNames -RemoteRoot $RemoteRoot)

    Write-SyncLog ''
    Write-SyncLog 'Choose the transfer farm:'
    for ($i = 0; $i -lt $pcInfos.Count; $i++) {
        $info = $pcInfos[$i]
        $phoneNote = 'no phone copy'
        if ($phoneNames -contains $info.Farm) { $phoneNote = 'phone copy present' }
        $current = ''
        if ($info.Farm -eq $CurrentFarm) { $current = '  (current)' }
        Write-SyncLog ("  {0}) {1,-24} {2} | last saved {3} | {4}{5}" -f ($i + 1), $info.Farm, (Format-PlayedMs $info.PlayedMs), (Format-Epoch $info.Time), $phoneNote, $current)
    }
    Write-SyncLog ''
    Write-SyncLog "Press 1-$($pcInfos.Count), or Esc to keep $CurrentFarm."

    while ($true) {
        $pick = Read-NumberedChoice -Max $pcInfos.Count
        if ($null -eq $pick) {
            Write-SyncLog "Keeping the current farm: $CurrentFarm"
            return $null
        }
        if ($pick -gt 0) { return $pcInfos[$pick - 1].Farm }
        Write-SyncLog "Please enter a number from 1 to $($pcInfos.Count), or Esc." 'WARN'
    }
}

function Find-Adb {
    if ($script:AdbPathOverride) { return $script:AdbPathOverride }

    if ($script:IsWindowsHost) {
        $candidates = @(
            'C:\platform-tools\adb.exe',
            (Join-Path $env:LOCALAPPDATA 'Android\Sdk\platform-tools\adb.exe')
        )

        foreach ($path in $candidates) {
            if (Test-Path -LiteralPath $path) { return $path }
        }

        $cmd = Get-Command adb.exe -ErrorAction SilentlyContinue
        if ($cmd) { return $cmd.Source }
    }
    else {
        $candidates = @()
        if ($env:HOME) {
            $candidates += (Join-Path (Join-Path $env:HOME 'Android/Sdk/platform-tools') 'adb')
        }
        $candidates += '/usr/local/bin/adb'
        $candidates += '/usr/bin/adb'

        foreach ($path in $candidates) {
            if (Test-Path -LiteralPath $path) { return $path }
        }

        $cmd = Get-Command adb -ErrorAction SilentlyContinue
        if ($cmd) { return $cmd.Source }
    }

    return $null
}

function Invoke-Adb {
    param([Parameter(Mandatory = $true)][string[]]$AdbArgs)

    $full = @()
    if ($script:Serial) { $full += @('-s', $script:Serial) }
    $full += $AdbArgs

    # adb writes expected "No such file" messages to stderr; don't let
    # $ErrorActionPreference = Stop turn those into terminating errors.
    $previousPreference = $ErrorActionPreference
    $ErrorActionPreference = 'Continue'
    try {
        $output = (& $script:Adb @full 2>&1 | ForEach-Object { "$_" }) -join "`n"
        $exitCode = $LASTEXITCODE
    }
    finally {
        $ErrorActionPreference = $previousPreference
    }

    return [pscustomobject]@{
        Output = $output.Trim()
        Code   = $exitCode
    }
}

function Connect-Device {
    $result = Invoke-Adb -AdbArgs @('devices')
    if ($result.Code -ne 0) {
        throw "adb failed to start: $($result.Output)"
    }

    $ready = @()
    $unauthorized = @()

    foreach ($line in ($result.Output -split "`r?`n")) {
        if ($line -match '^(\S+)\s+device$') {
            $ready += $Matches[1]
        }
        elseif ($line -match '^(\S+)\s+unauthorized$') {
            $unauthorized += $Matches[1]
        }
    }

    if ($ready.Count -eq 0) {
        if ($unauthorized.Count -gt 0) {
            throw "The phone is connected but not authorized. Unlock it, tap 'Allow' on the USB debugging prompt (check 'Always allow'), then run this again."
        }
        throw "No phone detected over USB. Plug in the phone, enable USB debugging, pick 'File transfer' as the USB mode, and accept the authorization prompt."
    }

    if ($ready.Count -gt 1) {
        Write-SyncLog "Multiple ADB devices found; using $($ready[0]). Disconnect the others if that is wrong." 'WARN'
    }

    $script:Serial = $ready[0]
    Write-SyncLog "Phone connected: $($script:Serial)" 'OK'
}

function Find-RemoteRoot {
    $candidates = @(
        '/sdcard/Android/data/com.chucklefish.stardewvalley/files/Saves',
        '/sdcard/Android/data/com.chucklefish.stardewvalley/files/saves',
        '/sdcard/StardewValley'
    )

    foreach ($candidate in $candidates) {
        $result = Invoke-Adb -AdbArgs @('shell', "ls -d '$candidate'")
        if ($result.Code -eq 0 -and $result.Output -match '\S' -and $result.Output -notmatch 'No such file') {
            return $candidate
        }
    }

    # Nothing exists yet: if the app's data folder is there, the Saves folder can be created.
    $parent = '/sdcard/Android/data/com.chucklefish.stardewvalley/files'
    $parentResult = Invoke-Adb -AdbArgs @('shell', "ls -d '$parent'")
    if ($parentResult.Code -eq 0 -and $parentResult.Output -notmatch 'No such file') {
        return $candidates[0]
    }

    throw "Could not find the Stardew save folder on the phone. Open Stardew Valley on the phone once (to the title screen), close it, then run this again."
}

function Get-RemoteText {
    param([string]$Path)

    $result = Invoke-Adb -AdbArgs @('shell', "cat '$Path'")
    if ($result.Code -eq 0) { return $result.Output }
    return $null
}

function Get-RemoteMTime {
    param([string]$Path)

    $epoch = 0L
    foreach ($command in @('stat -c %Y', 'toybox stat -c %Y')) {
        $result = Invoke-Adb -AdbArgs @('shell', "$command '$Path'")
        if ($result.Code -eq 0 -and [long]::TryParse($result.Output, [ref]$epoch)) {
            return $epoch
        }
    }
    return $null
}

function Get-RemoteSize {
    param([string]$Path)

    $size = 0L
    $result = Invoke-Adb -AdbArgs @('shell', "stat -c %s '$Path'")
    if ($result.Code -eq 0 -and [long]::TryParse($result.Output, [ref]$size)) {
        return $size
    }
    return $null
}

function Get-RemoteMd5 {
    param([string]$Path)

    foreach ($command in @('md5sum', 'toybox md5sum')) {
        $result = Invoke-Adb -AdbArgs @('shell', "$command '$Path'")
        if ($result.Code -eq 0 -and $result.Output -match '([0-9a-fA-F]{32})') {
            return $Matches[1].ToLower()
        }
    }
    return $null
}

function Get-LocalMd5 {
    param([string]$Path)

    if (-not (Test-Path -LiteralPath $Path)) { return $null }
    return (Get-FileHash -LiteralPath $Path -Algorithm MD5).Hash.ToLower()
}

function Read-SaveSummary {
    param([string]$Text)

    $summary = [pscustomobject]@{
        Version  = $null
        Year     = $null
        Season   = $null
        Day      = $null
        PlayedMs = $null
    }

    if ([string]::IsNullOrEmpty($Text)) { return $summary }

    if ($Text -match '<gameVersion>([^<]+)</gameVersion>') { $summary.Version = $Matches[1] }
    if ($Text -match '<millisecondsPlayed>(\d+)</millisecondsPlayed>') { $summary.PlayedMs = [long]$Matches[1] }

    return $summary
}

function Read-SaveDate {
    param([string]$Text)

    # The current date only exists in the main save, using lowercase tags.
    # SaveGameInfo's <Year>/<Season>/<DayOfMonth> are LastGiftDate entries,
    # so matching must be case-sensitive.
    $date = [pscustomobject]@{
        Year   = $null
        Season = $null
        Day    = $null
    }

    if ([string]::IsNullOrEmpty($Text)) { return $date }

    if ($Text -cmatch '<currentSeason>([^<]+)</currentSeason>') { $date.Season = $Matches[1] }
    if ($Text -cmatch '<dayOfMonth>(\d+)</dayOfMonth>')        { $date.Day = [int]$Matches[1] }
    if ($Text -cmatch '<year>(-?\d+)</year>')                  { $date.Year = [int]$Matches[1] }

    return $date
}

function Get-RemoteSaveDate {
    param([string]$RemoteSavePath)

    $date = [pscustomobject]@{
        Year   = $null
        Season = $null
        Day    = $null
    }

    # Extract just the three tags on the device instead of pulling the save.
    $command = "grep -o '<currentSeason>[^<]*</currentSeason>' '$RemoteSavePath'; " +
               "grep -o '<dayOfMonth>[^<]*</dayOfMonth>' '$RemoteSavePath'; " +
               "grep -o '<year>[^<]*</year>' '$RemoteSavePath'"
    $result = Invoke-Adb -AdbArgs @('shell', $command)
    if ($result.Code -ne 0 -or [string]::IsNullOrEmpty($result.Output)) { return $date }

    $text = $result.Output
    if ($text -cmatch '<currentSeason>([^<]+)</currentSeason>') { $date.Season = $Matches[1] }
    if ($text -cmatch '<dayOfMonth>(\d+)</dayOfMonth>')        { $date.Day = [int]$Matches[1] }
    if ($text -cmatch '<year>(-?\d+)</year>')                  { $date.Year = [int]$Matches[1] }

    return $date
}

function Format-SaveSummary {
    param($Summary)

    if (-not $Summary) { return 'date unknown' }
    if ($null -eq $Summary.Year -or -not $Summary.Season -or $null -eq $Summary.Day) {
        return 'date unknown'
    }

    $season = $Summary.Season.Substring(0, 1).ToUpper() + $Summary.Season.Substring(1)
    return ('Year {0}, {1} {2}' -f $Summary.Year, $season, $Summary.Day)
}

function Format-Epoch {
    param($Epoch)

    if ($null -eq $Epoch) { return 'unknown' }
    return ([DateTimeOffset]::FromUnixTimeSeconds([long]$Epoch)).LocalDateTime.ToString('yyyy-MM-dd HH:mm')
}

function Resolve-NewestMode {
    param(
        [bool]$PhoneExists,
        [string]$PcMd5,
        [string]$PhMd5,
        $PcMtime,
        $PhMtime,
        $PcPlayedMs,
        $PhPlayedMs
    )

    # Only the PC has a copy: send it to the phone.
    if (-not $PhoneExists) { return 'Push' }

    # Same files: there is nothing to do.
    if ($PcMd5 -and $PhMd5 -and $PcMd5 -eq $PhMd5) { return 'Same' }

    # The file write time is the primary "which save is newer" signal.
    if ($null -ne $PcMtime -and $null -ne $PhMtime) {
        $delta = [long]$PcMtime - [long]$PhMtime
        if ([Math]::Abs($delta) -gt 120) {
            if ($delta -gt 0) { return 'Push' }
            return 'Pull'
        }
    }

    # Within two minutes, fall back to total play time.
    if ($null -ne $PcPlayedMs -and $null -ne $PhPlayedMs -and $PcPlayedMs -ne $PhPlayedMs) {
        if ($PcPlayedMs -gt $PhPlayedMs) { return 'Push' }
        return 'Pull'
    }

    return 'Ambiguous'
}

function Save-TransferRecord {
    param(
        [string]$Direction,
        [string]$OverwrittenSide,
        [string]$BackupFolder
    )

    $record = [pscustomobject]@{
        Direction       = $Direction
        OverwrittenSide = $OverwrittenSide
        BackupFolder    = $BackupFolder
        CompletedAt     = (Get-Date).ToString('o')
        Farm            = $Farm
    }

    try {
        $record | ConvertTo-Json | Set-Content -LiteralPath $script:TransferRecord -Encoding UTF8
    }
    catch {
        Write-SyncLog "Warning: could not write $($script:TransferRecord): $($_.Exception.Message)" 'WARN'
    }
}

function Get-LastTransferRecord {
    # Prefer the explicit record written by the most recent successful transfer.
    if (Test-Path -LiteralPath $script:TransferRecord) {
        try {
            $record = Get-Content -LiteralPath $script:TransferRecord -Raw -Encoding UTF8 | ConvertFrom-Json
            if ($record -and $record.PSObject.Properties['OverwrittenSide'] -and $record.Farm -eq $Farm) {
                $record | Add-Member -NotePropertyName Inferred -NotePropertyValue $false -Force
                return $record
            }
        }
        catch { }

        Write-SyncLog 'Warning: the last-transfer record could not be used; using the newest backup instead.' 'WARN'
    }

    # Fall back to the newest real backup folder, ignoring "-restore" safety copies.
    $candidates = @()
    foreach ($side in @('PC', 'Phone')) {
        $root = Join-Path $script:BackupDir $side
        if (-not (Test-Path -LiteralPath $root)) { continue }

        foreach ($dir in Get-ChildItem -LiteralPath $root -Directory -ErrorAction SilentlyContinue) {
            if ($dir.Name -match 'restore') { continue }
            if (-not (Test-Path -LiteralPath (Join-Path (Join-Path $dir.FullName $Farm) $Farm))) { continue }
            $candidates += [pscustomobject]@{
                Folder = $dir.FullName
                Side   = $side
                Time   = $dir.LastWriteTimeUtc
            }
        }
    }

    if ($candidates.Count -eq 0) { return $null }

    $newest = $candidates | Sort-Object Time -Descending | Select-Object -First 1
    return [pscustomobject]@{
        Direction       = ''
        OverwrittenSide = $newest.Side
        BackupFolder    = $newest.Folder
        CompletedAt     = $newest.Time.ToString('o')
        Farm            = $Farm
        Inferred        = $true
    }
}

function ConvertTo-GameVersion {
    param([string]$Value)

    if ([string]::IsNullOrEmpty($Value)) { return $null }
    if ($Value -match '^(\d+(?:\.\d+){0,3})') {
        try { return [version]$Matches[1] } catch { return $null }
    }
    return $null
}

function Backup-PcFarm {
    param(
        [string]$FarmName,
        [string]$ExpectedMainMd5,
        [string]$ExpectedInfoMd5
    )

    $stamp = Get-Date -Format 'yyyyMMdd-HHmmss'
    $destination = Join-Path (Join-Path $script:BackupDir 'PC') $stamp
    New-Item -ItemType Directory -Force -Path $destination | Out-Null
    Copy-Item -LiteralPath (Join-Path $script:PcSaves $FarmName) -Destination $destination -Recurse -Force

    $backupFarm = Join-Path $destination $FarmName
    $backupMain = Join-Path $backupFarm $FarmName
    $backupInfo = Join-Path $backupFarm 'SaveGameInfo'

    if (-not (Test-Path -LiteralPath $backupMain) -or -not (Test-Path -LiteralPath $backupInfo)) {
        throw "Backup failed: expected files are missing in $destination. Nothing was overwritten."
    }
    if ($ExpectedMainMd5 -and (Get-LocalMd5 $backupMain) -ne $ExpectedMainMd5) {
        throw "Backup verification failed for the main save in $destination. Nothing was overwritten."
    }
    if ($ExpectedInfoMd5 -and (Get-LocalMd5 $backupInfo) -ne $ExpectedInfoMd5) {
        throw "Backup verification failed for SaveGameInfo in $destination. Nothing was overwritten."
    }

    Write-SyncLog "PC copy backed up and verified: $destination"
    return $destination
}

function Backup-PhoneFarm {
    param(
        [string]$RemoteFarm,
        [string]$FarmName,
        [string]$ExpectedMainMd5,
        [string]$ExpectedInfoMd5
    )

    $stamp = Get-Date -Format 'yyyyMMdd-HHmmss'
    $destination = Join-Path (Join-Path $script:BackupDir 'Phone') $stamp
    New-Item -ItemType Directory -Force -Path $destination | Out-Null

    $result = Invoke-Adb -AdbArgs @('pull', $RemoteFarm, $destination)
    if ($result.Code -ne 0) {
        throw "Could not back up the phone copy: $($result.Output). Nothing was overwritten."
    }

    $backupFarm = Join-Path $destination $FarmName
    $backupMain = Join-Path $backupFarm $FarmName
    $backupInfo = Join-Path $backupFarm 'SaveGameInfo'

    if (-not (Test-Path -LiteralPath $backupMain) -or -not (Test-Path -LiteralPath $backupInfo)) {
        throw "Backup failed: expected files are missing in $destination. Nothing was overwritten."
    }
    if ($ExpectedMainMd5 -and (Get-LocalMd5 $backupMain) -ne $ExpectedMainMd5) {
        throw "Backup verification failed for the main save in $destination. Nothing was overwritten."
    }
    if ($ExpectedInfoMd5 -and (Get-LocalMd5 $backupInfo) -ne $ExpectedInfoMd5) {
        throw "Backup verification failed for SaveGameInfo in $destination. Nothing was overwritten."
    }

    Write-SyncLog "Phone copy backed up and verified: $destination"
    return $destination
}

function Remove-OldBackups {
    param([string]$Side)

    $root = Join-Path $script:BackupDir $Side
    if (-not (Test-Path -LiteralPath $root)) { return }

    Get-ChildItem -LiteralPath $root -Directory |
        Sort-Object Name -Descending |
        Select-Object -Skip 10 |
        Remove-Item -Recurse -Force -ErrorAction SilentlyContinue
}

function Remove-BinExtensions {
    param([string]$Folder)

    $files = Get-ChildItem -LiteralPath $Folder -File -Filter '*.bin' -ErrorAction SilentlyContinue
    foreach ($file in $files) {
        $target = Join-Path $Folder ([IO.Path]::GetFileNameWithoutExtension($file.Name))
        if (Test-Path -LiteralPath $target) {
            Write-SyncLog "Left $($file.Name) alone because $([IO.Path]::GetFileName($target)) already exists." 'WARN'
        }
        else {
            Move-Item -LiteralPath $file.FullName -Destination $target
            Write-SyncLog "Removed .bin extension from $($file.Name)"
        }
    }
}

function Test-SameBaseVersion {
    param([version]$A, [version]$B)

    return ($A.Major -eq $B.Major -and $A.Minor -eq $B.Minor -and $A.Build -eq $B.Build)
}

function Set-SaveGameVersionTag {
    param([string]$Path, [string]$Version)

    if (-not (Test-Path -LiteralPath $Path)) { return $false }

    $text = [IO.File]::ReadAllText($Path, [Text.Encoding]::UTF8)
    $newText = [regex]::Replace($text, '<gameVersion>[^<]*</gameVersion>', "<gameVersion>$Version</gameVersion>")
    if ($newText -eq $text) { return $false }

    [IO.File]::WriteAllText($Path, $newText, (New-Object System.Text.UTF8Encoding($true)))
    return $true
}

# Display/UI settings that belong to a device's screen rather than to the farm.
# They are read from a device's save before it is overwritten and written back
# into the incoming save, so a transfer never changes the destination's zoom,
# UI scale, or window mode.
$script:DeviceOptionNames = @(
    'zoomLevel',
    'uiScale',
    'dialogueFontScale',
    'localCoopBaseZoomLevel',
    'localCoopDesiredUIScale',
    'preferredResolutionX',
    'preferredResolutionY',
    'fullscreen',
    'windowedBorderlessFullscreen',
    'zoomButtons'
)

function Get-OptionsRange {
    param([string]$Text)

    $start = $Text.IndexOf('<options>')
    if ($start -lt 0) { return $null }
    $end = $Text.IndexOf('</options>', $start)
    if ($end -lt 0) { return $null }

    return @{ Start = $start; End = $end }
}

function Get-DeviceOptions {
    param([string]$Path)

    $options = @{}
    if (-not (Test-Path -LiteralPath $Path)) { return $options }

    $text = [IO.File]::ReadAllText($Path, [Text.Encoding]::UTF8)
    $range = Get-OptionsRange $text
    if (-not $range) { return $options }

    $segment = $text.Substring($range.Start, $range.End - $range.Start)
    foreach ($name in $script:DeviceOptionNames) {
        $match = [regex]::Match($segment, "<$name>([^<]*)</$name>")
        if ($match.Success) { $options[$name] = $match.Groups[1].Value }
    }

    return $options
}

function Set-DeviceOptions {
    param([string]$Path, [hashtable]$Options)

    if (-not $Options -or $Options.Count -eq 0) { return 0 }
    if (-not (Test-Path -LiteralPath $Path)) { return 0 }

    $text = [IO.File]::ReadAllText($Path, [Text.Encoding]::UTF8)
    $range = Get-OptionsRange $text
    if (-not $range) { return 0 }

    $segment = $text.Substring($range.Start, $range.End - $range.Start)
    $original = $segment
    $applied = 0
    foreach ($name in $Options.Keys) {
        $pattern = "<$name>[^<]*</$name>"
        if (-not [regex]::IsMatch($segment, $pattern)) { continue }

        $segment = [regex]::Replace($segment, $pattern, "<$name>$($Options[$name])</$name>", 1)
        $applied++
    }

    if ($applied -eq 0) { return 0 }
    if ($segment -eq $original) { return $applied }

    $newText = $text.Substring(0, $range.Start) + $segment + $text.Substring($range.End)
    [IO.File]::WriteAllText($Path, $newText, (New-Object System.Text.UTF8Encoding($true)))
    return $applied
}

function Format-DeviceOptions {
    param([hashtable]$Options)

    if (-not $Options -or $Options.Count -eq 0) { return 'none' }

    return (($script:DeviceOptionNames |
        Where-Object { $Options.ContainsKey($_) } |
        ForEach-Object { "$_=$($Options[$_])" }) -join ', ')
}

function New-PushStaging {
    param(
        [string]$SourceFarmDir,
        [hashtable]$Options,
        [string]$FarmName
    )

    $stageDir = Join-Path $script:TmpDir ('push-' + (Get-Date -Format 'yyyyMMdd-HHmmss-fff'))
    New-Item -ItemType Directory -Force -Path $stageDir | Out-Null
    Copy-Item -LiteralPath $SourceFarmDir -Destination $stageDir -Recurse -Force

    $stageFarm = Join-Path $stageDir $FarmName
    $applied = Set-DeviceOptions -Path (Join-Path $stageFarm $FarmName) -Options $Options
    $stageOld = Join-Path $stageFarm "$($FarmName)_old"
    if (Test-Path -LiteralPath $stageOld) {
        $applied += Set-DeviceOptions -Path $stageOld -Options $Options
    }

    return [pscustomobject]@{
        Directory = $stageDir
        Farm      = $stageFarm
        Applied   = $applied
    }
}

function Test-ConsoleInput {
    try { return (-not [Console]::IsInputRedirected) }
    catch { return $false }
}

function Read-MenuChoice {
    param([string[]]$Allowed = @('1', '2'))

    # With a real console, read a single key so Esc (or q) exits immediately.
    # With redirected input, fall back to a typed line.
    if (Test-ConsoleInput) {
        try {
            Write-Host '> ' -NoNewline
            while ($true) {
                $key = [Console]::ReadKey($true)
                $char = [string]$key.KeyChar

                if ($key.Key -eq [ConsoleKey]::Escape -or $char -eq 'q' -or $char -eq 'Q') {
                    Write-Host ''
                    return 'Escape'
                }
                if ($Allowed -contains $char) {
                    Write-Host $char
                    return $char
                }
            }
        }
        catch { }
    }

    $raw = Read-Host "Enter $($Allowed -join ', ') (Esc/q = exit)"
    if ($null -eq $raw) { return $null }

    $answer = $raw.Trim().ToLowerInvariant()
    if ($answer -eq 'q' -or $answer -eq 'esc' -or $answer -eq 'escape') { return 'Escape' }
    if ($Allowed -contains $answer) { return $answer }
    return ''
}

function Read-NumberedChoice {
    # Returns a 1-based number, $null for Esc/quit/EOF, or 0 for invalid input.
    param([int]$Max = 9)

    if (Test-ConsoleInput) {
        try {
            Write-Host '> ' -NoNewline
            while ($true) {
                $key = [Console]::ReadKey($true)
                $char = [string]$key.KeyChar

                if ($key.Key -eq [ConsoleKey]::Escape -or $char -eq 'q' -or $char -eq 'Q') {
                    Write-Host ''
                    return $null
                }
                if ($char -match '^[1-9]$') {
                    $number = [int]$char
                    if ($number -le $Max) {
                        Write-Host $char
                        return $number
                    }
                }
            }
        }
        catch { }
    }

    $raw = Read-Host "Enter 1-$Max (Esc/q = exit)"
    if ($null -eq $raw) { return $null }

    $answer = $raw.Trim().ToLowerInvariant()
    if ($answer -eq 'q' -or $answer -eq 'esc' -or $answer -eq 'escape') { return $null }

    $number = 0
    if ([int]::TryParse($answer, [ref]$number) -and $number -ge 1 -and $number -le $Max) {
        return $number
    }

    return 0
}

function Read-Confirmation {
    if (Test-ConsoleInput) {
        try {
            Write-Host '> ' -NoNewline
            while ($true) {
                $key = [Console]::ReadKey($true)
                $char = [string]$key.KeyChar

                if ($key.Key -eq [ConsoleKey]::Escape) {
                    Write-Host ''
                    return $false
                }
                if ($char -eq 'y' -or $char -eq 'Y') { Write-Host 'Y'; return $true }
                if ($char -eq 'n' -or $char -eq 'N') { Write-Host 'N'; return $false }
            }
        }
        catch { }
    }

    $raw = Read-Host 'Proceed? [Y/N]'
    if ($null -eq $raw) { return $null }

    $answer = $raw.Trim().ToLowerInvariant()
    if ($answer -eq 'esc' -or $answer -eq 'escape' -or $answer -eq 'q' -or
        $answer -eq 'n' -or $answer -eq 'no') {
        return $false
    }
    return ($answer -eq 'y' -or $answer -eq 'yes')
}

function Test-PcGameRunning {
    if ($script:IsWindowsHost) {
        return [bool](Get-Process -Name 'Stardew Valley', 'StardewValley' -ErrorAction SilentlyContinue)
    }

    $pgrep = Get-Command pgrep -ErrorAction SilentlyContinue
    if (-not $pgrep) { return $false }

    # Match the process name only (not the whole command line), so an editor
    # or shell that merely has the game folder open is not mistaken for the game.
    & $pgrep.Source -x 'Stardew ?Valley' *> $null
    return ($LASTEXITCODE -eq 0)
}

# ---------------------------------------------------------------------------
# Main
# ---------------------------------------------------------------------------

try {
    Initialize-DataDir

    if (Test-Path -LiteralPath $script:LogFile) {
        $logSize = (Get-Item -LiteralPath $script:LogFile).Length
        if ($logSize -gt 1MB) {
            Move-Item -LiteralPath $script:LogFile -Destination "$($script:LogFile).old" -Force
        }
    }

    $staleTemp = $script:TmpDir
    if (Test-Path -LiteralPath $staleTemp) {
        Get-ChildItem -LiteralPath $staleTemp -Directory |
            Where-Object { $_.LastWriteTime -lt (Get-Date).AddDays(-1) } |
            Remove-Item -Recurse -Force -ErrorAction SilentlyContinue
    }

    Write-SyncLog ''
    Write-SyncLog '========================================'
    Write-SyncLog ' Stardew Save Sync'
    Write-SyncLog '========================================'

    $script:Adb = Find-Adb
    if (-not $script:Adb) {
        if ($script:IsWindowsHost) {
            throw "adb.exe was not found. Expected C:\platform-tools\adb.exe. Install Android platform-tools or edit the path in this script."
        }
        throw "adb was not found. Install Android platform-tools (for example: sudo apt install adb) or pass -AdbPath."
    }
    Write-SyncLog "Using $($script:Adb)"

    Connect-Device

    if (Test-PcGameRunning) {
        throw 'Stardew Valley is running on this PC. Save and quit the game first.'
    }

    $phonePid = (Invoke-Adb -AdbArgs @('shell', "pidof $($script:Package)")).Output
    if ($phonePid -match '\d') {
        throw 'Stardew Valley is running on the phone. Close it first.'
    }

    $phoneVersion = $null
    $packageInfo = Invoke-Adb -AdbArgs @('shell', "dumpsys package $($script:Package)")
    if ($packageInfo.Output -match 'versionName=([^\s]+)') {
        $phoneVersion = $Matches[1]
    }

    if (-not (Test-Path -LiteralPath $script:PcSaves)) {
        throw "PC saves folder not found: $($script:PcSaves)"
    }

    $pcFarms = @(Get-PcFarms)
    if ($pcFarms.Count -eq 0) {
        throw "No complete Stardew saves were found in $($script:PcSaves)."
    }

    $remoteRoot = Find-RemoteRoot

    if ($Farm) {
        Write-SyncLog "Farm (from -Farm): $Farm"
    }
    else {
        $remembered = Get-SavedFarm
        if ($remembered -and ($pcFarms -contains $remembered)) {
            $Farm = $remembered
            Write-SyncLog "Farm (remembered): $Farm"
        }
        else {
            if ($remembered) {
                Write-SyncLog "The remembered farm '$remembered' was not found on this PC." 'WARN'
            }

            $selected = Select-InitialFarm -PcFarms $pcFarms -RemoteRoot $remoteRoot -NonInteractive:([bool]$Mode)
            if (-not $selected) {
                if ($Mode) {
                    throw "No transfer farm is remembered and -Farm was not given. Available farms: $($pcFarms -join ', ')"
                }
                Write-SyncLog ''
                Write-SyncLog 'No farm was chosen - nothing was changed.' 'WARN'
                exit 0
            }

            $Farm = $selected
            Save-FarmSelection $Farm
            Write-SyncLog "Farm (saved for next time): $Farm" 'OK'
        }
    }

    $interactive = -not $Mode

    while ($true) {
        $pcFarmDir = Join-Path $script:PcSaves $Farm
        if (-not (Test-Path -LiteralPath $pcFarmDir)) {
            throw "Farm '$Farm' not found in $($script:PcSaves). Available farms: $($pcFarms -join ', ')"
        }

        $pcInfoPath = Join-Path $pcFarmDir 'SaveGameInfo'
        $pcSavePath = Join-Path $pcFarmDir $Farm
        if (-not (Test-Path -LiteralPath $pcInfoPath) -or -not (Test-Path -LiteralPath $pcSavePath)) {
            throw "The PC copy of '$Farm' is incomplete (SaveGameInfo or main save file is missing)."
        }

        $pcInfo     = Get-Item -LiteralPath $pcInfoPath
        $pcSaveItem = Get-Item -LiteralPath $pcSavePath
        $pcMtime    = ([DateTimeOffset]$pcInfo.LastWriteTimeUtc).ToUnixTimeSeconds()
        $pcSavedMtime = ([DateTimeOffset]$pcSaveItem.LastWriteTimeUtc).ToUnixTimeSeconds()
        $pcMd5Info  = Get-LocalMd5 $pcInfoPath
        $pcMd5Save  = Get-LocalMd5 $pcSavePath
        $pcSummary  = Read-SaveSummary (Get-Content -LiteralPath $pcInfoPath -Raw -Encoding UTF8)
        $pcDate     = Read-SaveDate (Get-Content -LiteralPath $pcSavePath -Raw -Encoding UTF8)
        $pcSummary.Year   = $pcDate.Year
        $pcSummary.Season = $pcDate.Season
        $pcSummary.Day    = $pcDate.Day

        $remoteFarm   = "$remoteRoot/$Farm"
        $remoteExists = $false

        $remoteCheck = Invoke-Adb -AdbArgs @('shell', "ls -d '$remoteFarm'")
        if ($remoteCheck.Code -eq 0 -and $remoteCheck.Output -match '\S' -and $remoteCheck.Output -notmatch 'No such file') {
            $remoteExists = $true
        }

        $phMtime = $null
        $phSavedMtime = $null
        $phMd5Info = $null
        $phMd5Save = $null
        $phSummary = $null
        $phSize = $null

        if ($remoteExists) {
            $phMtime   = Get-RemoteMTime "$remoteFarm/SaveGameInfo"
            $phSavedMtime = Get-RemoteMTime "$remoteFarm/$Farm"
            $phMd5Info = Get-RemoteMd5 "$remoteFarm/SaveGameInfo"
            $phMd5Save = Get-RemoteMd5 "$remoteFarm/$Farm"
            $phSize    = Get-RemoteSize "$remoteFarm/$Farm"
            $phSummary = Read-SaveSummary (Get-RemoteText "$remoteFarm/SaveGameInfo")
            $phDate    = Get-RemoteSaveDate "$remoteFarm/$Farm"
            $phSummary.Year   = $phDate.Year
            $phSummary.Season = $phDate.Season
            $phSummary.Day    = $phDate.Day
        }

        if ($null -eq $phoneVersion) {
            Write-SyncLog 'Warning: could not read the phone game version; skipping the version check.' 'WARN'
        }
        elseif ($phoneVersion) {
            Write-SyncLog "Phone game version: $phoneVersion"
        }

        if ($null -eq $pcSummary.Year -or -not $pcSummary.Season -or $null -eq $pcSummary.Day) {
            Write-SyncLog 'Warning: could not read the current date from the PC save; it will show as "date unknown".' 'WARN'
        }
        if ($remoteExists -and ($null -eq $phSummary.Year -or -not $phSummary.Season -or $null -eq $phSummary.Day)) {
            Write-SyncLog 'Warning: could not read the current date from the phone save; it will show as "date unknown".' 'WARN'
        }

        $saveVersion = ConvertTo-GameVersion $pcSummary.Version
        $appVersion  = ConvertTo-GameVersion $phoneVersion
        if ($saveVersion -and $appVersion -and $saveVersion -gt $appVersion) {
            throw "The PC save is version $($pcSummary.Version), but the phone game is $phoneVersion. Update Stardew Valley on the phone before syncing."
        }
        Write-SyncLog ''
        Write-SyncLog ("PC     : {0,-20} | {1} | {2:N2} MB" -f (Format-SaveSummary $pcSummary), (Format-Epoch $pcMtime), ($pcSaveItem.Length / 1MB))

        if ($remoteExists) {
            Write-SyncLog ("Phone  : {0,-20} | {1} | {2:N2} MB" -f (Format-SaveSummary $phSummary), (Format-Epoch $phMtime), ($phSize / 1MB))
        }
        else {
            Write-SyncLog 'Phone  : no copy of this farm yet'
        }

        if ($Mode -eq 'Pull' -and -not $remoteExists) {
            throw 'The phone has no copy of this farm, so there is nothing to pull.'
        }

        if ($interactive) {
            Write-SyncLog ''
            Write-SyncLog 'What do you want to do?'
            Write-SyncLog '  1) Transfer the newest save   (PC -> phone or phone -> PC, detected automatically)'
            Write-SyncLog '  2) Revert to the last backup   (undo the last transfer)'
            Write-SyncLog '  3) Change the transfer farm'
            Write-SyncLog ''
            Write-SyncLog 'Press 1, 2, 3, or Esc.'

            $choice = $null
            do {
                $answer = Read-MenuChoice -Allowed @('1', '2', '3')
                if ($null -eq $answer) {
                    Write-SyncLog ''
                    Write-SyncLog 'No input received - nothing was changed.' 'WARN'
                    exit 1
                }
                if ($answer -eq 'Escape') {
                    Write-SyncLog 'Cancelled - nothing was changed.'
                    exit 0
                }
                if ($answer -eq '1' -or $answer -eq '2' -or $answer -eq '3') { $choice = $answer }
                else { Write-SyncLog 'Please press 1, 2, 3, or Esc.' 'WARN' }
            } while (-not $choice)

            if ($choice -eq '3') {
                $newFarm = Select-FarmInteractive -CurrentFarm $Farm -PcFarms $pcFarms -RemoteRoot $remoteRoot
                if ($newFarm -and $newFarm -ne $Farm) {
                    $Farm = $newFarm
                    Save-FarmSelection $Farm
                    Write-SyncLog ''
                    Write-SyncLog "Transfer farm changed to: $Farm" 'OK'
                }
                elseif ($newFarm -eq $Farm) {
                    Write-SyncLog "The transfer farm is already $Farm."
                }
                continue
            }

            if ($choice -eq '2') {
                Write-SyncLog ''
                Write-SyncLog 'Revert to the last backup'
                Write-SyncLog '------------------------'

                $record = Get-LastTransferRecord
                if (-not $record) {
                    Write-SyncLog 'No transfer backup was found, so there is nothing to revert.' 'WARN'
                    exit 0
                }
                if (-not $record.OverwrittenSide -or -not $record.BackupFolder) {
                    Write-SyncLog 'The last transfer did not overwrite a copy, so there is nothing to revert.' 'WARN'
                    exit 0
                }

                $side          = [string]$record.OverwrittenSide
                if ($side -ne 'PC' -and $side -ne 'Phone') {
                    throw "The last-transfer record has an invalid side ('$side'). Nothing was changed."
                }
                $backupFolder  = [string]$record.BackupFolder
                $backupFarmDir = Join-Path $backupFolder $Farm
                $backupMain    = Join-Path $backupFarmDir $Farm
                $backupInfo    = Join-Path $backupFarmDir 'SaveGameInfo'
                if (-not (Test-Path -LiteralPath $backupMain) -or -not (Test-Path -LiteralPath $backupInfo)) {
                    throw "The last backup is incomplete: $backupFolder. Nothing was changed."
                }

                $backupItem    = Get-Item -LiteralPath $backupMain
                $backupMtime   = ([DateTimeOffset]$backupItem.LastWriteTimeUtc).ToUnixTimeSeconds()
                $backupSize    = $backupItem.Length
                $backupMd5Save = Get-LocalMd5 $backupMain
                $backupMd5Info = Get-LocalMd5 $backupInfo
                $backupSummary = Read-SaveSummary (Get-Content -LiteralPath $backupInfo -Raw -Encoding UTF8)
                $backupDate    = Read-SaveDate (Get-Content -LiteralPath $backupMain -Raw -Encoding UTF8)
                $backupSummary.Year   = $backupDate.Year
                $backupSummary.Season = $backupDate.Season
                $backupSummary.Day    = $backupDate.Day

                Write-SyncLog ''
                Write-SyncLog ("Restore: {0,-6} {1} | {2} | {3:N2} MB" -f $side, (Format-SaveSummary $backupSummary), (Format-Epoch $backupMtime), ($backupSize / 1MB))
                if ($side -eq 'PC') {
                    Write-SyncLog ("Current: PC     {0} | {1} | {2:N2} MB" -f (Format-SaveSummary $pcSummary), (Format-Epoch $pcMtime), ($pcSaveItem.Length / 1MB))
                }
                elseif ($remoteExists) {
                    Write-SyncLog ("Current: Phone  {0} | {1} | {2:N2} MB" -f (Format-SaveSummary $phSummary), (Format-Epoch $phMtime), ($phSize / 1MB))
                }
                else {
                    Write-SyncLog 'Current: Phone  (no copy)'
                }

                $note = ''
                if ($record.Inferred) { $note = '  (inferred from the newest backup)' }
                Write-SyncLog ("Backup: {0}{1}" -f $backupFolder, $note)
                Write-SyncLog 'The current copy will be backed up on the PC first.'
                Write-SyncLog 'Proceed? [Y/N]  (Esc to cancel)'

                $reply = Read-Confirmation
                if ($null -eq $reply) {
                    Write-SyncLog ''
                    Write-SyncLog 'No input received - nothing was changed.' 'WARN'
                    exit 1
                }
                if (-not $reply) {
                    Write-SyncLog ''
                    Write-SyncLog 'Cancelled - nothing was changed.'
                    exit 0
                }
                Write-SyncLog ''

                $safety = $null
                if ($side -eq 'PC') {
                    Write-SyncLog 'Reverting the PC copy from backup...'

                    $safety = Backup-PcFarm -FarmName $Farm -ExpectedMainMd5 $pcMd5Save -ExpectedInfoMd5 $pcMd5Info
                    Remove-OldBackups -Side 'PC'

                    $standardFiles = @($Farm, "$($Farm)_old", 'SaveGameInfo', 'SaveGameInfo_old')
                    foreach ($name in $standardFiles) {
                        $source = Join-Path $backupFarmDir $name
                        if (Test-Path -LiteralPath $source) {
                            Copy-Item -LiteralPath $source -Destination (Join-Path $pcFarmDir $name) -Force
                        }
                    }

                    if ((Get-LocalMd5 (Join-Path $pcFarmDir $Farm)) -ne $backupMd5Save -or
                        (Get-LocalMd5 (Join-Path $pcFarmDir 'SaveGameInfo')) -ne $backupMd5Info) {
                        throw "Verification failed after reverting the PC copy. The pre-revert state is in $safety"
                    }
                }
                else {
                    Write-SyncLog 'Reverting the phone copy from backup...'

                    if ($remoteExists) {
                        $safety = Backup-PhoneFarm -RemoteFarm $remoteFarm -FarmName $Farm -ExpectedMainMd5 $phMd5Save -ExpectedInfoMd5 $phMd5Info
                        Remove-OldBackups -Side 'Phone'
                    }
                    else {
                        $mkdir = Invoke-Adb -AdbArgs @('shell', "mkdir -p '$remoteRoot'")
                        if ($mkdir.Code -ne 0) {
                            throw "Could not create the phone Saves folder: $($mkdir.Output)"
                        }
                    }

                    $push = Invoke-Adb -AdbArgs @('push', $backupFarmDir, "$remoteRoot/")
                    if ($push.Code -ne 0) {
                        throw "adb push failed: $($push.Output)"
                    }

                    $chmod = Invoke-Adb -AdbArgs @('shell', "chmod -R 777 '$remoteFarm'")
                    if ($chmod.Code -ne 0) {
                        Write-SyncLog "Warning: chmod failed, the phone may not be able to save: $($chmod.Output)" 'WARN'
                    }

                    if ((Get-RemoteMd5 "$remoteFarm/$Farm") -ne $backupMd5Save -or
                        (Get-RemoteMd5 "$remoteFarm/SaveGameInfo") -ne $backupMd5Info) {
                        throw 'Verification failed after reverting the phone copy.'
                    }
                }

                if (Test-Path -LiteralPath $script:TransferRecord) {
                    Remove-Item -LiteralPath $script:TransferRecord -Force -ErrorAction SilentlyContinue
                }

                Write-SyncLog "Reverted the $side copy from the last backup." 'OK'
                if ($safety) {
                    Write-SyncLog "The state before this revert was saved here: $safety"
                }
                Write-SyncLog ''
                Write-SyncLog 'Done. Backups are in:'
                Write-SyncLog $script:BackupDir
                exit 0
            }

            # Option 1: work out which copy is newest and copy it over the other.
            $detected = Resolve-NewestMode `
                -PhoneExists $remoteExists `
                -PcMd5 $pcMd5Save -PhMd5 $phMd5Save `
                -PcMtime $pcSavedMtime -PhMtime $phSavedMtime `
                -PcPlayedMs $pcSummary.PlayedMs -PhPlayedMs $phSummary.PlayedMs

            if ($detected -eq 'Same') {
                Write-SyncLog ''
                Write-SyncLog 'Both copies already match (identical files) - nothing to transfer.' 'OK'
                exit 0
            }

            if ($detected -eq 'Ambiguous') {
                Write-SyncLog ''
                Write-SyncLog 'The two copies are too close to call.'
                Write-SyncLog '  1) PC is newest    (overwrite the phone)'
                Write-SyncLog '  2) Phone is newest (overwrite the PC)'
                Write-SyncLog ''
                Write-SyncLog 'Press 1, 2, or Esc.'

                $pick = $null
                do {
                    $answer = Read-MenuChoice
                    if ($null -eq $answer) {
                        Write-SyncLog ''
                        Write-SyncLog 'No input received - nothing was changed.' 'WARN'
                        exit 1
                    }
                    if ($answer -eq 'Escape') {
                        Write-SyncLog 'Cancelled - nothing was changed.'
                        exit 0
                    }
                    if ($answer -eq '1' -or $answer -eq '2') { $pick = $answer }
                    else { Write-SyncLog 'Please press 1, 2, or Esc.' 'WARN' }
                } while (-not $pick)

                if ($pick -eq '1') { $detected = 'Push' } else { $detected = 'Pull' }
            }

            $Mode = $detected
            if ($Mode -eq 'Push') {
                Write-SyncLog 'Newest save: PC - the phone copy will be updated.'
            }
            else {
                Write-SyncLog 'Newest save: Phone - the PC copy will be updated.'
            }
        }

        if ($Mode -eq 'Push' -and $remoteExists -and $phMtime -and $phMtime -gt ($pcMtime + 120)) {
            Write-SyncLog 'Warning: the phone copy is newer than the PC copy. It will be overwritten; a backup is made first.' 'WARN'
        }
        elseif ($Mode -eq 'Pull' -and $phMtime -and $pcMtime -gt ($phMtime + 120)) {
            Write-SyncLog 'Warning: the PC copy is newer than the phone copy. It will be overwritten; a backup is made first.' 'WARN'
        }

        if ($interactive) {
            Write-SyncLog ''
            if ($Mode -eq 'Push') {
                Write-SyncLog 'About to overwrite the phone copy with the PC copy.'
                Write-SyncLog ("  Source: PC     {0} | {1} | {2:N2} MB" -f (Format-SaveSummary $pcSummary), (Format-Epoch $pcMtime), ($pcSaveItem.Length / 1MB))
                if ($remoteExists) {
                    Write-SyncLog ("  Target: Phone  {0} | {1} | {2:N2} MB" -f (Format-SaveSummary $phSummary), (Format-Epoch $phMtime), ($phSize / 1MB))
                    Write-SyncLog 'The current phone copy will be backed up on the PC first.'
                }
                else {
                    Write-SyncLog '  Target: Phone  (no copy yet - nothing to back up)'
                }
            }
            else {
                Write-SyncLog 'About to overwrite the PC copy with the phone copy.'
                Write-SyncLog ("  Source: Phone  {0} | {1} | {2:N2} MB" -f (Format-SaveSummary $phSummary), (Format-Epoch $phMtime), ($phSize / 1MB))
                Write-SyncLog ("  Target: PC     {0} | {1} | {2:N2} MB" -f (Format-SaveSummary $pcSummary), (Format-Epoch $pcMtime), ($pcSaveItem.Length / 1MB))
                Write-SyncLog 'The current PC copy will be backed up on the PC first.'
            }

            Write-SyncLog 'Proceed? [Y/N]  (Esc to cancel)'
            $reply = Read-Confirmation
            if ($null -eq $reply) {
                Write-SyncLog ''
                Write-SyncLog 'No input received - nothing was changed.' 'WARN'
                exit 1
            }

            if (-not $reply) {
                Write-SyncLog ''
                Write-SyncLog 'Cancelled - nothing was changed.'
                exit 0
            }

            Write-SyncLog ''
        }

        $direction = $Mode

        if ($direction -eq 'Push') {
            Write-SyncLog ''
            Write-SyncLog 'Syncing PC -> phone...'

            $pushSource = $pcFarmDir
            $stageDir   = $null
            $phoneBackup = $null

            if ($remoteExists) {
                $phoneBackup = Backup-PhoneFarm -RemoteFarm $remoteFarm -FarmName $Farm -ExpectedMainMd5 $phMd5Save -ExpectedInfoMd5 $phMd5Info
                Remove-OldBackups -Side 'Phone'

                $phoneOptions = Get-DeviceOptions (Join-Path (Join-Path $phoneBackup $Farm) $Farm)
                if ($phoneOptions.Count -gt 0) {
                    Write-SyncLog "Keeping the phone's display settings: $(Format-DeviceOptions $phoneOptions)"

                    # Stage the PC farm so the phone's settings can be applied without
                    # touching the PC copy or relying on a second push.
                    $staged = New-PushStaging -SourceFarmDir $pcFarmDir -Options $phoneOptions -FarmName $Farm
                    $stageDir = $staged.Directory
                    if ($staged.Applied -eq 0) {
                        Write-SyncLog 'Warning: could not apply the phone display settings to the staged copy.' 'WARN'
                    }

                    $pushSource = $staged.Farm
                }
                else {
                    Write-SyncLog 'Warning: could not read the phone display settings; the PC settings will be used.' 'WARN'
                }
            }

            $mkdir = Invoke-Adb -AdbArgs @('shell', "mkdir -p '$remoteRoot'")
            if ($mkdir.Code -ne 0) {
                if ($stageDir) { Remove-Item -LiteralPath $stageDir -Recurse -Force -ErrorAction SilentlyContinue }
                throw "Could not create the phone Saves folder: $($mkdir.Output)"
            }

            $push = Invoke-Adb -AdbArgs @('push', $pushSource, "$remoteRoot/")
            if ($push.Code -ne 0) {
                if ($stageDir) { Remove-Item -LiteralPath $stageDir -Recurse -Force -ErrorAction SilentlyContinue }
                throw "adb push failed: $($push.Output)"
            }

            $chmod = Invoke-Adb -AdbArgs @('shell', "chmod -R 777 '$remoteFarm'")
            if ($chmod.Code -ne 0) {
                Write-SyncLog "Warning: chmod failed, the phone may not be able to save: $($chmod.Output)" 'WARN'
            }

            $expectedInfo = Get-LocalMd5 (Join-Path $pushSource 'SaveGameInfo')
            $expectedSave = Get-LocalMd5 (Join-Path $pushSource $Farm)
            $newMd5Info = Get-RemoteMd5 "$remoteFarm/SaveGameInfo"
            $newMd5Save = Get-RemoteMd5 "$remoteFarm/$Farm"
            if ($newMd5Info -ne $expectedInfo -or $newMd5Save -ne $expectedSave) {
                if ($stageDir) { Remove-Item -LiteralPath $stageDir -Recurse -Force -ErrorAction SilentlyContinue }
                throw 'Verification failed after pushing to the phone. The phone copy does not match the source copy.'
            }

            if ($stageDir) { Remove-Item -LiteralPath $stageDir -Recurse -Force -ErrorAction SilentlyContinue }

            $emergency = Invoke-Adb -AdbArgs @('shell', "ls '$remoteRoot/EMERGENCY_SAVE'")
            if ($emergency.Code -eq 0 -and $emergency.Output -notmatch 'No such file') {
                Write-SyncLog 'Note: the phone has an EMERGENCY_SAVE. When you launch, decline "resume where you left off" so you load the synced save.' 'WARN'
            }

            Write-SyncLog 'PC -> phone sync complete and verified.' 'OK'

            if ($phoneBackup) {
                Save-TransferRecord -Direction 'Push' -OverwrittenSide 'Phone' -BackupFolder $phoneBackup
            }
            else {
                Save-TransferRecord -Direction 'Push' -OverwrittenSide '' -BackupFolder ''
            }
        }
        else {
            Write-SyncLog ''
            Write-SyncLog 'Syncing phone -> PC...'

            $tempRoot = $script:TmpDir
            $tempDir  = Join-Path $tempRoot (Get-Date -Format 'yyyyMMdd-HHmmss-fff')
            New-Item -ItemType Directory -Force -Path $tempDir | Out-Null

            $pull = Invoke-Adb -AdbArgs @('pull', $remoteFarm, $tempDir)
            if ($pull.Code -ne 0) {
                throw "adb pull failed: $($pull.Output). Nothing was changed on the PC. Temporary files: $tempDir"
            }

            $tempFarm = Join-Path $tempDir $Farm
            if (-not (Test-Path -LiteralPath (Join-Path $tempFarm 'SaveGameInfo'))) {
                throw "The phone copy did not contain SaveGameInfo. Nothing was changed on the PC. Temporary files: $tempDir"
            }

            Remove-BinExtensions -Folder $tempFarm

            # Verify the fresh pull before touching the real save.
            $stageMd5Info = Get-LocalMd5 (Join-Path $tempFarm 'SaveGameInfo')
            $stageMd5Save = Get-LocalMd5 (Join-Path $tempFarm $Farm)
            if ($phMd5Info -and $stageMd5Info -ne $phMd5Info) {
                throw "The pulled SaveGameInfo does not match the phone copy. Nothing was changed on the PC. Temporary files: $tempDir"
            }
            if ($phMd5Save -and $stageMd5Save -ne $phMd5Save) {
                throw "The pulled main save does not match the phone copy. Nothing was changed on the PC. Temporary files: $tempDir"
            }

            # Mobile builds tag saves with a fourth version component (e.g. 1.6.15.3).
            # The PC build is 1.6.15, so rewrite the tag when the base version matches.
            $targetVersion    = $pcSummary.Version
            $phoneSaveVersion = ConvertTo-GameVersion $phSummary.Version
            $pcSaveVersion    = ConvertTo-GameVersion $targetVersion

            if ($phoneSaveVersion -and $pcSaveVersion -and $phoneSaveVersion -gt $pcSaveVersion) {
                if (-not (Test-SameBaseVersion $phoneSaveVersion $pcSaveVersion)) {
                    throw "The phone save is version $($phSummary.Version), but the PC save/game is $targetVersion. Update Stardew Valley on the PC first. Nothing was changed on the PC. Temporary files: $tempDir"
                }

                Write-SyncLog "Phone save is tagged $($phSummary.Version); rewriting the tag to $targetVersion for the PC." 'WARN'
                $changedMain = Set-SaveGameVersionTag -Path (Join-Path $tempFarm $Farm) -Version $targetVersion
                $changedInfo = Set-SaveGameVersionTag -Path (Join-Path $tempFarm 'SaveGameInfo') -Version $targetVersion
                if (-not $changedMain -or -not $changedInfo) {
                    throw "Could not rewrite the version tag (main=$changedMain, info=$changedInfo). Nothing was changed on the PC. Temporary files: $tempDir"
                }

                # The recovery save should carry the same tag or the game may refuse it.
                $null = Set-SaveGameVersionTag -Path (Join-Path $tempFarm "$($Farm)_old") -Version $targetVersion
                $null = Set-SaveGameVersionTag -Path (Join-Path $tempFarm 'SaveGameInfo_old') -Version $targetVersion
            }

            $pcBackup = Backup-PcFarm -FarmName $Farm -ExpectedMainMd5 $pcMd5Save -ExpectedInfoMd5 $pcMd5Info
            Remove-OldBackups -Side 'PC'

            # Keep the PC's own display settings; the phone's screen values must not
            # be installed here.
            $pcOptions = Get-DeviceOptions (Join-Path (Join-Path $pcBackup $Farm) $Farm)
            if ($pcOptions.Count -gt 0) {
                Write-SyncLog "Keeping the PC's display settings: $(Format-DeviceOptions $pcOptions)"
                $applied = Set-DeviceOptions -Path (Join-Path $tempFarm $Farm) -Options $pcOptions
                $tempOld = Join-Path $tempFarm "$($Farm)_old"
                if (Test-Path -LiteralPath $tempOld) {
                    $applied += Set-DeviceOptions -Path $tempOld -Options $pcOptions
                }
                if ($applied -eq 0) {
                    Write-SyncLog 'Warning: could not apply the PC display settings to the pulled copy.' 'WARN'
                }
            }
            else {
                Write-SyncLog 'Warning: could not read the PC display settings; the phone settings will be used.' 'WARN'
            }

            # Only the four standard files; leave mobile-only _SVBAK/_SVEMERG files behind.
            $standardFiles = @($Farm, "$($Farm)_old", 'SaveGameInfo', 'SaveGameInfo_old')
            foreach ($name in $standardFiles) {
                $source = Join-Path $tempFarm $name
                if (Test-Path -LiteralPath $source) {
                    Copy-Item -LiteralPath $source -Destination (Join-Path $pcFarmDir $name) -Force
                }
            }

            $expectedInfo = Get-LocalMd5 (Join-Path $tempFarm 'SaveGameInfo')
            $expectedSave = Get-LocalMd5 (Join-Path $tempFarm $Farm)
            $finalInfo    = Get-LocalMd5 (Join-Path $pcFarmDir 'SaveGameInfo')
            $finalSave    = Get-LocalMd5 (Join-Path $pcFarmDir $Farm)
            if ($finalInfo -ne $expectedInfo -or $finalSave -ne $expectedSave) {
                throw "Verification failed after installing the pulled save. A backup was taken. Temporary files: $tempDir"
            }

            Remove-Item -LiteralPath $tempDir -Recurse -Force -ErrorAction SilentlyContinue
            Write-SyncLog 'Phone -> PC sync complete and verified.' 'OK'
            Save-TransferRecord -Direction 'Pull' -OverwrittenSide 'PC' -BackupFolder $pcBackup
        }

        Write-SyncLog ''
        Write-SyncLog ''
        Write-SyncLog 'Done. Backups are in:'
        Write-SyncLog $script:BackupDir
        exit 0
    }
}
catch {
    Write-SyncLog ''
    Write-SyncLog $_.Exception.Message 'ERROR'
    exit 1
}
