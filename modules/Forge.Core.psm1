#Requires -Version 5.1
<#
    Forge.Core.psm1  -  the engine behind Win11Forge.

    Everything here uses in-box Windows tooling only (DISM cmdlets, dism.exe, reg.exe,
    bcdboot.exe, Storage cmdlets).  The one optional external tool is oscdimg.exe from the
    Windows ADK "Deployment Tools", needed only to write a bootable ISO.

    Public entry points:
        Get-ForgeEditions      -IsoPath <iso or extracted folder>
        Get-ForgeUsbDisks
        Get-ForgeLaptops                                 (laptop driver folders in drivers\)
        New-ForgeUnattend      -Options <hashtable>      (returns XML text)
        Invoke-ForgeBuild      -Options <hashtable>      (does the whole job)
        Write-ForgeIsoToUsb    -IsoPath <iso> -DiskNumber <n> [-Layout exFAT|FAT32]   (bootable USB installer)
        Set-ForgeLogger        -Logger <scriptblock>
#>

Set-StrictMode -Version 2.0
$ErrorActionPreference = 'Stop'

$script:ModuleRoot = Split-Path -Parent $PSScriptRoot
$script:Logger     = { param($m) Write-Host $m }

$script:ConfigDir = Join-Path $script:ModuleRoot 'config'
function Get-ForgeConfig([string]$Name) {
    Get-Content -Raw -Encoding UTF8 -Path (Join-Path $script:ConfigDir $Name) | ConvertFrom-Json
}

# ---------------------------------------------------------------------------------------------
#  Logging / helpers
# ---------------------------------------------------------------------------------------------
function Set-ForgeLogger {
    param([Parameter(Mandatory)][scriptblock]$Logger)
    $script:Logger = $Logger
}

function Write-ForgeLog {
    param([string]$Message)
    $line = '[{0}] {1}' -f (Get-Date -Format 'HH:mm:ss'), $Message
    & $script:Logger $line
}

function Test-ForgeAdmin {
    $id = [Security.Principal.WindowsIdentity]::GetCurrent()
    (New-Object Security.Principal.WindowsPrincipal $id).IsInRole([Security.Principal.WindowsBuiltInRole]::Administrator)
}

function Invoke-ForgeNative {
    <# Runs a native exe, streams its output to the log, throws on a bad exit code. #>
    param(
        [Parameter(Mandatory)][string]$FilePath,
        [string[]]$ArgumentList = @(),
        [int[]]$OkCodes = @(0)
    )
    Write-ForgeLog ("> {0} {1}" -f (Split-Path $FilePath -Leaf), ($ArgumentList -join ' '))
    $prev = $ErrorActionPreference
    $ErrorActionPreference = 'Continue'
    try {
        & $FilePath @ArgumentList 2>&1 | ForEach-Object {
            $t = "$_".Trim()
            # dism draws progress bars with lots of '=' - only keep the useful lines
            if ($t -and $t -notmatch '^\[=*\s*\d') { Write-ForgeLog "  $t" }
        }
        $code = $LASTEXITCODE
    } finally {
        $ErrorActionPreference = $prev
    }
    if ($OkCodes -notcontains $code) {
        throw ("{0} failed with exit code {1}" -f (Split-Path $FilePath -Leaf), $code)
    }
    return $code
}

function Find-ForgeOscdimg {
    $candidates = @(
        (Join-Path $script:ModuleRoot 'tools\oscdimg.exe'),
        "${env:ProgramFiles(x86)}\Windows Kits\10\Assessment and Deployment Kit\Deployment Tools\amd64\Oscdimg\oscdimg.exe",
        "$env:ProgramFiles\Windows Kits\10\Assessment and Deployment Kit\Deployment Tools\amd64\Oscdimg\oscdimg.exe"
    )
    foreach ($c in $candidates) { if ($c -and (Test-Path $c)) { return $c } }
    $cmd = Get-Command oscdimg.exe -ErrorAction SilentlyContinue
    if ($cmd) { return $cmd.Source }
    return $null
}

function Get-ForgeHostLocale {
    <# Sensible first-boot defaults copied from the PC running the tool. #>
    $lang = 'en-US'; $kbd = '0409:00000409'; $tz = 'UTC'
    try { $lang = (Get-Culture).Name } catch {}
    try {
        $tip = (Get-WinUserLanguageList)[0].InputMethodTips[0]
        if ($tip) { $kbd = $tip }
    } catch {}
    try { $tz = (Get-TimeZone).Id } catch {}
    [pscustomobject]@{ Locale = $lang; Keyboard = $kbd; TimeZone = $tz }
}

# ---------------------------------------------------------------------------------------------
#  Source media
# ---------------------------------------------------------------------------------------------
function Mount-ForgeSource {
    <# Accepts an .iso (mounted read-only) or an already-extracted folder. Returns media root. #>
    param([Parameter(Mandatory)][string]$IsoPath)
    if (Test-Path $IsoPath -PathType Container) { return (Resolve-Path $IsoPath).Path.TrimEnd('\') }
    if (-not (Test-Path $IsoPath)) { throw "Source not found: $IsoPath" }

    $img = Get-DiskImage -ImagePath $IsoPath
    if (-not $img.Attached) {
        Write-ForgeLog "Mounting $IsoPath"
        $img = Mount-DiskImage -ImagePath $IsoPath -Access ReadOnly -StorageType ISO -PassThru
    }
    $vol = $null
    for ($i = 0; $i -lt 20 -and -not $vol; $i++) {
        $vol = $img | Get-Volume -ErrorAction SilentlyContinue | Where-Object DriveLetter | Select-Object -First 1
        if (-not $vol) { Start-Sleep -Milliseconds 500 }
    }
    if (-not $vol) { throw "Mounted the ISO but Windows gave it no drive letter." }
    return ('{0}:' -f $vol.DriveLetter)
}

function Dismount-ForgeSource {
    param([string]$IsoPath)
    if ($IsoPath -and (Test-Path $IsoPath -PathType Leaf)) {
        try { Dismount-DiskImage -ImagePath $IsoPath | Out-Null } catch {}
    }
}

function Get-ForgeInstallImage {
    param([Parameter(Mandatory)][string]$MediaRoot)
    foreach ($n in 'install.wim', 'install.esd') {
        $p = Join-Path $MediaRoot "sources\$n"
        if (Test-Path $p) { return $p }
    }
    if (Test-Path (Join-Path $MediaRoot 'sources\install.swm')) {
        throw "Split install.swm images are not supported. Use the original Microsoft ISO."
    }
    throw "No sources\install.wim or install.esd found. Is this a Windows 11 ISO?"
}

function Get-ForgeEditions {
    param([Parameter(Mandatory)][string]$IsoPath)
    $root = Mount-ForgeSource -IsoPath $IsoPath
    $img  = Get-ForgeInstallImage -MediaRoot $root
    Get-WindowsImage -ImagePath $img | ForEach-Object {
        $d = Get-WindowsImage -ImagePath $img -Index $_.ImageIndex
        [pscustomobject]@{
            Index     = $d.ImageIndex
            Name      = $d.ImageName
            EditionId = $d.EditionId
            Version   = $d.Version
            Language  = @($d.Languages)[0]
            Arch      = $d.Architecture
            SizeGB    = [math]::Round($d.ImageSize / 1GB, 1)
        }
    }
}

function Get-ForgeUsbDisks {
    <# Only USB disks (flash drives, external SSDs), never the disk Windows is running from. #>
    Get-Disk | Where-Object { $_.BusType -eq 'USB' -and -not $_.IsBoot -and -not $_.IsSystem -and $_.Size -gt 0 } |
        ForEach-Object {
            [pscustomobject]@{
                Number = $_.Number
                Name   = $_.FriendlyName
                Size   = [uint64]$_.Size
                SizeGB = [math]::Round($_.Size / 1GB, 1)
                Label  = ('Disk {0}: {1} ({2} GB)' -f $_.Number, $_.FriendlyName, [math]::Round($_.Size / 1GB, 1))
            }
        }
}

# ---------------------------------------------------------------------------------------------
#  Offline registry
# ---------------------------------------------------------------------------------------------
function Test-ForgeWhen {
    param([string]$When, [hashtable]$Options)
    switch ($When) {
        'always'   { return $true }
        'ads'      { return [bool]$Options.RemoveAds }
        'bypass'   { return [bool]$Options.BypassHardware }
        'wtg'      { return $Options.Mode -eq 'WTG' }
        'portable' { return ($Options.Mode -eq 'WTG' -and [bool]$Options.PortableMode) }
        default    { return $false }
    }
}

function Get-ForgeTweaks {
    <# Registry changes from config\tweaks.json that apply to these options. #>
    param([hashtable]$Options)
    $cfg = Get-ForgeConfig 'tweaks.json'
    foreach ($t in $cfg.set) {
        if (Test-ForgeWhen $t.when $Options) {
            [pscustomobject]@{ Hive = $t.hive; Key = $t.key; Name = $t.name; Value = $t.value; Type = 'REG_DWORD' }
        }
    }
}

function Get-ForgeDeleteKeys {
    param([hashtable]$Options)
    $cfg = Get-ForgeConfig 'tweaks.json'
    @($cfg.delete | Where-Object { $_.hive -eq 'SOFT' -and (Test-ForgeWhen $_.when $Options) } | ForEach-Object { $_.key })
}

function Invoke-ForgeOfflineRegistry {
    param(
        [Parameter(Mandatory)][string]$MountDir,
        [Parameter(Mandatory)][object[]]$Tweaks,
        [string[]]$DeleteKeys = @()
    )
    $hives = [ordered]@{
        SOFT = Join-Path $MountDir 'Windows\System32\config\SOFTWARE'
        SYS  = Join-Path $MountDir 'Windows\System32\config\SYSTEM'
        USER = Join-Path $MountDir 'Users\Default\NTUSER.DAT'
    }
    $reg = "$env:SystemRoot\System32\reg.exe"
    # reg.exe writes to stderr for harmless cases (e.g. deleting a key that is not there);
    # under 'Stop' Windows PowerShell 5.1 would turn that into a terminating error.
    $ErrorActionPreference = 'Continue'
    $loaded = @()
    try {
        foreach ($h in $hives.Keys) {
            if (-not ($Tweaks | Where-Object Hive -eq $h) -and -not ($h -eq 'SOFT' -and $DeleteKeys)) { continue }
            if (-not (Test-Path $hives[$h])) { Write-ForgeLog "  (hive $h not present, skipped)"; continue }
            & $reg load "HKLM\FORGE_$h" $hives[$h] | Out-Null
            if ($LASTEXITCODE -ne 0) { throw "Could not load offline hive $($hives[$h])" }
            $loaded += $h
        }
        foreach ($tw in $Tweaks) {
            if ($loaded -notcontains $tw.Hive) { continue }
            $path = "HKLM\FORGE_$($tw.Hive)\$($tw.Key)"
            & $reg add $path /v $tw.Name /t $tw.Type /d $tw.Value /f | Out-Null
            if ($LASTEXITCODE -ne 0) { Write-ForgeLog "  warning: could not set $path\$($tw.Name)" }
        }
        foreach ($k in $DeleteKeys) {
            if ($loaded -contains 'SOFT') { & $reg delete "HKLM\FORGE_SOFT\$k" /f 2>$null | Out-Null }
        }
        Write-ForgeLog ("  applied {0} registry settings" -f @($Tweaks).Count)
    } finally {
        [GC]::Collect(); [GC]::WaitForPendingFinalizers()
        foreach ($h in $loaded) {
            for ($i = 0; $i -lt 5; $i++) {
                & $reg unload "HKLM\FORGE_$h" 2>$null | Out-Null
                if ($LASTEXITCODE -eq 0) { break }
                Start-Sleep -Seconds 1
            }
        }
    }
}

# ---------------------------------------------------------------------------------------------
#  Answer file - this is what makes the first boot go straight to the desktop
# ---------------------------------------------------------------------------------------------
function Expand-ForgeTemplate {
    <# Keeps or drops <!--#IF NAME--> ... <!--#ENDIF NAME--> blocks, then fills {{TOKENS}}. #>
    param([string]$Text, [hashtable]$Flags, [hashtable]$Tokens)
    $rx = '(?s)<!--#IF (\w+)-->\r?\n?(.*?)<!--#ENDIF \1-->\r?\n?'
    while ($Text -match $rx) {
        $Text = [regex]::Replace($Text, $rx, {
            param($m)
            if ($Flags[$m.Groups[1].Value]) { $m.Groups[2].Value } else { '' }
        })
    }
    foreach ($k in $Tokens.Keys) { $Text = $Text.Replace("{{$k}}", [string]$Tokens[$k]) }
    return $Text
}

function New-ForgeUnattend {
    <#
      Options used: UserName, Password, ComputerName, Locale, Keyboard, TimeZone, EditionId,
                    AutoLogon, WipeDisk0, BypassHardware, Mode ('ISO' or 'WTG')
    #>
    param([Parameter(Mandatory)][hashtable]$Options)
    $keys = (Get-ForgeConfig 'editions.json').genericKeys
    $key  = $null
    if ($Options.EditionId -and ($keys.PSObject.Properties.Name -contains [string]$Options.EditionId)) {
        $key = $keys.([string]$Options.EditionId)
    }
    $esc = { param($s) [Security.SecurityElement]::Escape([string]$s) }
    $pc  = if ([string]::IsNullOrWhiteSpace($Options.ComputerName)) { '*' } else { & $esc $Options.ComputerName }
    $flags = @{
        ISO       = ($Options.Mode -eq 'ISO')
        WIPE      = [bool]$Options.WipeDisk0
        KEY       = [bool]$key
        BYPASS    = [bool]$Options.BypassHardware
        AUTOLOGON = [bool]$Options.AutoLogon
    }
    $flags.RUNSYNC = $flags.BYPASS -or $flags.WIPE
    $tokens = @{
        LOCALE = & $esc $Options.Locale;  KEYBOARD = & $esc $Options.Keyboard; TIMEZONE = & $esc $Options.TimeZone
        USER   = & $esc $Options.UserName; PASSWORD = & $esc $Options.Password; COMPUTERNAME = $pc
        PRODUCTKEY = $key
    }
    $tpl = Get-Content -Raw -Encoding UTF8 -Path (Join-Path $script:ConfigDir 'unattend.template.xml')
    return (Expand-ForgeTemplate -Text $tpl -Flags $flags -Tokens $tokens)
}

# ---------------------------------------------------------------------------------------------
#  Image servicing steps
# ---------------------------------------------------------------------------------------------
function Remove-ForgeApps {
    param([string]$MountDir, [string[]]$Patterns)
    if (-not $Patterns) { Write-ForgeLog "No apps selected for removal."; return }
    $pkgs = Get-AppxProvisionedPackage -Path $MountDir
    $removed = 0
    foreach ($p in $pkgs) {
        foreach ($pat in $Patterns) {
            if ($p.DisplayName -like $pat) {
                try {
                    Remove-AppxProvisionedPackage -Path $MountDir -PackageName $p.PackageName | Out-Null
                    Write-ForgeLog "  removed $($p.DisplayName)"
                    $removed++
                } catch { Write-ForgeLog "  could not remove $($p.DisplayName): $($_.Exception.Message)" }
                break
            }
        }
    }
    Write-ForgeLog "Removed $removed provisioned apps."
}

function Add-ForgeDrivers {
    <# Installs drivers into the offline image's driver store (DISM), the way OEMs preinstall them.
       -SkipRst leaves out Intel RST/VMD (iaStor*.inf), for packs added on top of the build's one RST version. #>
    param([string]$MountDir, [string[]]$DriverDirs, [switch]$SkipRst)
    foreach ($d in $DriverDirs) {
        if (-not $d -or -not (Test-Path -LiteralPath $d)) { continue }
        $infs = @(Get-ChildItem -LiteralPath $d -Filter *.inf -Recurse -File -ErrorAction SilentlyContinue)
        if ($infs.Count -eq 0) { Write-ForgeLog "  no .inf files in $d (extract .exe/.zip driver packs first)"; continue }
        $rst = @()
        if ($SkipRst) { $rst = @($infs | Where-Object { $_.Name -match '^iastor\w*\.inf$' }) }
        if ($rst.Count) {
            Write-ForgeLog "  left out this pack's own Intel RST/VMD driver ($((@($rst | ForEach-Object Name)) -join ', ')): the build already has one, and two versions make the disk show up only some of the time"
            $keep = @($infs | Where-Object { $_.Name -notmatch '^iastor\w*\.inf$' })
            Write-ForgeLog "  adding $($keep.Count) driver(s) from $d"
            foreach ($inf in $keep) {
                try { Add-WindowsDriver -Path $MountDir -Driver $inf.FullName -ErrorAction Stop | Out-Null }
                catch { Write-ForgeLog "    skipped $($inf.Name)" }
            }
            continue
        }
        Write-ForgeLog "  adding $($infs.Count) driver(s) from $d"
        try {
            Add-WindowsDriver -Path $MountDir -Driver $d -Recurse -ErrorAction Stop | Out-Null
        } catch {
            # One bad .inf should not sink the build: retry one by one
            Write-ForgeLog "  bulk add failed ($($_.Exception.Message)); adding one by one"
            Get-ChildItem -Path $d -Filter *.inf -Recurse | ForEach-Object {
                try { Add-WindowsDriver -Path $MountDir -Driver $_.FullName -ErrorAction Stop | Out-Null }
                catch { Write-ForgeLog "    skipped $($_.Name)" }
            }
        }
    }
}

function Add-ForgeUpdates {
    param([string]$MountDir, [string]$UpdatesDir)
    if (-not $UpdatesDir -or -not (Test-Path $UpdatesDir)) { return }
    $files = Get-ChildItem -Path $UpdatesDir -Include *.msu, *.cab -Recurse | Sort-Object Name
    foreach ($f in $files) {
        Write-ForgeLog "  integrating update $($f.Name)"
        try { Add-WindowsPackage -Path $MountDir -PackagePath $f.FullName -ErrorAction Stop | Out-Null }
        catch { Write-ForgeLog "  update failed: $($_.Exception.Message)" }
    }
}

function Copy-ForgeFirstLogon {
    param([string]$MountDir, [hashtable]$Options, [string[]]$AppPatterns)
    $dst = Join-Path $MountDir 'Windows\Setup\Scripts'
    New-Item -ItemType Directory -Path $dst -Force | Out-Null
    Copy-Item -Path (Join-Path $script:ModuleRoot 'scripts\firstlogon.ps1') -Destination $dst -Force
    $cfg = [ordered]@{
        UserName         = $Options.UserName
        PermanentAutoLogon = [bool]$Options.AutoLogon
        DisableHibernate = ($Options.Mode -eq 'WTG')
        AppPatterns      = $AppPatterns
    }
    # No password in this file - autologon already holds it.
    $cfg | ConvertTo-Json | Set-Content -Path (Join-Path $dst 'firstlogon.json') -Encoding UTF8
}

# ---------------------------------------------------------------------------------------------
#  Laptop driver folders (drivers\<laptop>\laptop.json + the vendor's driver pack)
# ---------------------------------------------------------------------------------------------
$script:DriversDir = Join-Path $script:ModuleRoot 'drivers'

function Get-ForgeLaptopInfo([string]$Folder) {
    $leaf = Split-Path -Leaf $Folder
    $h = @{ id = $leaf; path = $Folder; name = $leaf; IntelRstPackage = ''; exeSigner = ''; page = '' }
    $f = Join-Path $Folder 'laptop.json'
    if (Test-Path -LiteralPath $f) {
        try { $j = Get-Content -Raw -Encoding UTF8 -LiteralPath $f | ConvertFrom-Json }
        catch { throw "$f is not valid JSON: $($_.Exception.Message)" }
        foreach ($k in 'name', 'IntelRstPackage', 'exeSigner') {
            if ($j.PSObject.Properties[$k] -and $j.$k) { $h[$k] = [string]$j.$k }
        }
        if ($j.PSObject.Properties['downloads']) {
            $pg = @($j.downloads | Where-Object { $_.PSObject.Properties['page'] -and $_.page })
            if ($pg.Count) { $h.page = [string]$pg[0].page }
        }
    }
    return $h
}

function Get-ForgeLaptops {
    <# Each subfolder of drivers\ with a laptop.json (folders starting with _ are templates). #>
    $out = @()
    if (Test-Path $script:DriversDir) {
        foreach ($d in @(Get-ChildItem -LiteralPath $script:DriversDir -Directory | Sort-Object Name)) {
            if ($d.Name -match '^[_.]') { continue }
            if (Test-Path -LiteralPath (Join-Path $d.FullName 'laptop.json')) { $out += , (Get-ForgeLaptopInfo $d.FullName) }
        }
    }
    return $out
}

function Find-ForgeLaptop([string]$Want) {
    <# A laptop by folder name, by display name, or by a path to any driver folder. #>
    if (-not $Want) { return $null }
    $all = @(Get-ForgeLaptops)
    foreach ($l in $all) { if ($Want -eq $l.id -or $Want -eq $l.name) { return $l } }
    if (Test-Path -LiteralPath $Want -PathType Container) { return Get-ForgeLaptopInfo (Resolve-Path -LiteralPath $Want).Path }
    $names = (@($all | ForEach-Object { $_.id }) -join ', ')
    if (-not $names) { $names = 'none yet' }
    throw "Laptop '$Want' not found in drivers\. Available: $names"
}

function Get-ForgeLaptopDriverDirs {
    <# Folders holding a laptop's extracted drivers: the laptop folder itself when it has .inf files, plus each .exe/.zip
       pack in it, unpacked once into the work folder. An .exe is only unpacked if it carries a valid signature from the
       laptop.json exeSigner (e.g. Lenovo); it is run with the Inno Setup extract switches Lenovo documents for its packs. #>
    param([hashtable]$Laptop, [string]$WorkDir)
    $folder = $Laptop.path
    $dirs = @()
    if (@(Get-ChildItem -LiteralPath $folder -Filter *.inf -Recurse -File -ErrorAction SilentlyContinue).Count) { $dirs += $folder }
    $packs = @(Get-ChildItem -LiteralPath $folder -File | Where-Object { $_.Extension -in @('.exe', '.zip') } | Sort-Object Name)
    foreach ($p in $packs) {
        $stamp = '{0}:{1}' -f $p.Length, $p.LastWriteTimeUtc.Ticks
        $dest  = Join-Path $WorkDir ('laptops\{0}\{1}' -f $Laptop.id, ($p.BaseName -replace '[^\w.-]', '_'))
        $mark  = Join-Path $dest '.win11forge-extracted'
        if (-not ((Test-Path -LiteralPath $mark) -and ((Get-Content -Raw -LiteralPath $mark).Trim() -eq $stamp))) {
            if (Test-Path -LiteralPath $dest) { Remove-Item -LiteralPath $dest -Recurse -Force }
            New-Item -ItemType Directory -Path $dest -Force | Out-Null
            Write-ForgeLog "  unpacking $($p.Name)"
            if ($p.Extension -eq '.zip') {
                Expand-Archive -LiteralPath $p.FullName -DestinationPath $dest -Force
            } else {
                if (-not $Laptop.exeSigner) {
                    throw "$($p.Name): this laptop's laptop.json has no exeSigner, so Win11Forge will not run the .exe. Extract it yourself and put the folder in $folder."
                }
                $sig = Get-AuthenticodeSignature -LiteralPath $p.FullName
                if ($sig.Status -ne 'Valid' -or -not $sig.SignerCertificate -or $sig.SignerCertificate.Subject -notlike "*$($Laptop.exeSigner)*") {
                    throw "$($p.Name) is not validly signed by $($Laptop.exeSigner) (signature: $($sig.Status)). Not running it."
                }
                $proc = Start-Process -FilePath $p.FullName -ArgumentList @('/VERYSILENT', '/SUPPRESSMSGBOXES', '/NORESTART', "/DIR=`"$dest`"", '/EXTRACT=YES') -Wait -PassThru
                if ($proc.ExitCode -ne 0) { throw "$($p.Name) failed to unpack (exit code $($proc.ExitCode)). Extract it yourself and put the folder in $folder." }
            }
            Set-Content -LiteralPath $mark -Value $stamp -NoNewline
        }
        if (@(Get-ChildItem -LiteralPath $dest -Filter *.inf -Recurse -File -ErrorAction SilentlyContinue).Count -eq 0) {
            Write-ForgeLog "  $($p.Name): no drivers (.inf) inside, skipped"
            continue
        }
        $dirs += $dest
    }
    if (-not $dirs) {
        $from = if ($Laptop.page) { " from $($Laptop.page)" } else { '' }
        throw "The $($Laptop.name) folder has no drivers yet ($folder).`nDownload the driver pack into it$from (the .exe as it comes, or extracted folders)."
    }
    return $dirs
}

function Get-ForgeDriverDirs {
    param([hashtable]$Options, [string]$WorkDir)
    $dirs = @()
    if ($Options.DriverDirs) { $dirs += @($Options.DriverDirs | Where-Object { $_ }) }
    if ($Options.IncludeHostDrivers) {
        $hostDir = Join-Path $WorkDir 'host-drivers'
        if (-not (Test-Path $hostDir)) {
            Write-ForgeLog "Exporting this PC's third-party drivers..."
            New-Item -ItemType Directory -Path $hostDir -Force | Out-Null
            Export-WindowsDriver -Online -Destination $hostDir | Out-Null
        }
        $dirs += $hostDir
    }
    if ($Options['IncludeIntelRst']) { $dirs += @(Get-ForgeIntelRst -WorkDir $WorkDir -Want ([string]$Options['IntelRstPackage'])) }
    return $dirs
}

function Select-ForgeIntelRst {
    <# The one Intel RST package a build uses: the one whose id (or version) is $Want, else the default one. #>
    param($Packages, [string]$Want)
    if ($Want) {
        $p = @($Packages | Where-Object { $_.id -eq $Want -or $_.version -eq $Want }) | Select-Object -First 1
        if (-not $p) { throw "IntelRstPackage '$Want' is not in config\intel-rst.json. Use one of: $((@($Packages | ForEach-Object { $_.id })) -join ', ')" }
        return $p
    }
    $d = @($Packages | Where-Object { $_.PSObject.Properties['default'] -and $_.default }) | Select-Object -First 1
    if ($d) { return $d }
    return @($Packages)[0]
}

function Get-ForgeInfSourceFiles([string]$Text) {
    <# File names an .inf needs beside it: [SourceDisksFiles] and [SourceDisksFiles.amd64], lower case. #>
    $names = @(); $on = $false
    foreach ($raw in ($Text -split "`r?`n")) {
        $line = ($raw -split ';', 2)[0].Trim()
        if ($line.StartsWith('[')) { $on = $line -match '^\[\s*SourceDisksFiles(\.amd64)?\s*\]$' }
        elseif ($on -and $line) {
            $name = ($line -split '=', 2)[0].Trim().Trim('"')
            if ($name) { $names += $name.ToLower() }
        }
    }
    return @($names | Sort-Object -Unique)
}

function Get-ForgeIntelRst {
    <#
      Intel RST/VMD storage driver for Windows Setup. Takes ONE package from config\intel-rst.json (IntelRstPackage,
      or the default): the versions share the iaStorVD driver name, and Microsoft warns that mixing versions of one
      driver on install media makes Setup load whichever it meets first and mark the others bad. Downloads Intel's
      official SetupRST.exe (or uses a copy in tools\intel-rst), checks its SHA-256, and takes the complete iaStorVD
      driver (the .inf and every file it lists) out of one zip archive embedded in it. The installer is never run.
      Returns the driver folder.
    #>
    param([string]$WorkDir, [string]$Want)
    $p    = Select-ForgeIntelRst -Packages (Get-ForgeConfig 'intel-rst.json').packages -Want $Want
    $dest = Join-Path $WorkDir "intel-rst\$($p.version)\driver"
    # .complete marks a folder extracted by the current code. Older .one-zip folders lack files the .inf needs.
    if ((Test-Path (Join-Path $dest '.complete')) -and @(Get-ChildItem $dest -Filter *.inf).Count) {
        Write-ForgeLog "  Intel RST/VMD $($p.version) ($($p.name)): cached"
        return $dest
    }
    Add-Type -AssemblyName System.IO.Compression
    $sha = [Security.Cryptography.SHA256]::Create()
    $bytes = $null
    $localDir = Join-Path $script:ModuleRoot 'tools\intel-rst'
    if (Test-Path $localDir) {
        foreach ($f in @(Get-ChildItem -Path $localDir -Filter *.exe -File)) {
            $b = [IO.File]::ReadAllBytes($f.FullName)
            if ((-join ($sha.ComputeHash($b) | ForEach-Object { $_.ToString('x2') })) -eq $p.sha256) {
                Write-ForgeLog "  Intel RST/VMD $($p.version): using $($f.FullName)"
                $bytes = $b; break
            }
        }
    }
    if (-not $bytes) {
        Write-ForgeLog "  downloading Intel RST/VMD $($p.version) ($($p.name)) from $($p.url)"
        try {
            [Net.ServicePointManager]::SecurityProtocol = [Net.ServicePointManager]::SecurityProtocol -bor [Net.SecurityProtocolType]::Tls12
            $wc = New-Object Net.WebClient
            $wc.Headers.Add('User-Agent', 'Mozilla/5.0 (Win11Forge)')
            $bytes = $wc.DownloadData($p.url)
        } catch {
            throw "Could not download the Intel RST/VMD driver $($p.version): $($_.Exception.Message)`nDownload SetupRST.exe from $($p.page) into tools\intel-rst\, or turn the Intel RST/VMD option off."
        }
        $got = -join ($sha.ComputeHash($bytes) | ForEach-Object { $_.ToString('x2') })
        if ($got -ne $p.sha256) { throw "Intel RST/VMD $($p.version): SHA-256 mismatch (got $got, expected $($p.sha256)). Not using it." }
    }
    if (Test-Path $dest) { Remove-Item $dest -Recurse -Force }
    # Find each embedded zip from its end-of-central-directory record. Latin-1 maps bytes 1:1 to chars.
    # All files come from ONE zip folder: the one holding iaStorVD.inf, taken whole and only when it has every file the
    # .inf's [SourceDisksFiles] lists (the 18.x .inf also copies iaStorAfs.sys, RstMwService.exe and others; leaving
    # them out made Windows Setup fail with 0x80070002). A signed set is never mixed.
    $text = [Text.Encoding]::GetEncoding(28591).GetString($bytes)
    $eocd = 'PK' + [char]5 + [char]6
    $n = 0; $pos = 0
    while ($n -eq 0 -and ($e = $text.IndexOf($eocd, $pos, [StringComparison]::Ordinal)) -ge 0) {
        $pos = $e + 4
        if ($e + 22 -gt $bytes.Length) { continue }
        $cdSize = [BitConverter]::ToUInt32($bytes, $e + 12)
        $cdOff  = [BitConverter]::ToUInt32($bytes, $e + 16)
        $clen   = [BitConverter]::ToUInt16($bytes, $e + 20)
        $start  = [int64]$e - $cdSize - $cdOff
        if ($start -lt 0 -or $text.Substring([int]$start, 4) -ne ('PK' + [char]3 + [char]4)) { continue }
        try {
            $ms  = [IO.MemoryStream]::new($bytes, [int]$start, [int]($e + 22 + $clen - $start), $false)
            $zip = [IO.Compression.ZipArchive]::new($ms, [IO.Compression.ZipArchiveMode]::Read)
        } catch { continue }
        # iaStorVD.inf, or iaStorVD21.inf from 21.x on (not the iaStorHsa* extension .infs)
        foreach ($infEntry in @($zip.Entries | Where-Object { $_.Name -match '^iaStorVD\d*\.inf$' })) {
            if ($n) { break }
            $folder = $infEntry.FullName.Substring(0, $infEntry.FullName.Length - $infEntry.Name.Length)
            $files = @($zip.Entries | Where-Object { $_.Name -and $_.FullName.StartsWith($folder) -and $_.FullName.Substring($folder.Length) -notmatch '/' })
            if (@($files | Where-Object { $_.Name -match '^iaStorVD\d*\.inf$' }).Count -ne 1) { continue }   # one driver version only
            $have = @($files | ForEach-Object { $_.Name.ToLower() })
            $rd = New-Object IO.StreamReader($infEntry.Open(), [Text.Encoding]::Default, $true)   # honours the UTF-16 BOM
            try { $infText = $rd.ReadToEnd() } finally { $rd.Dispose() }
            $need = @(Get-ForgeInfSourceFiles $infText)
            $cats = @([regex]::Matches($infText, '(?im)^\s*CatalogFile(?:\.\w+)?\s*=\s*([^;\r\n]+)') | ForEach-Object { $_.Groups[1].Value.Trim().Trim('"').ToLower() })
            $missing = @(($need + $cats) | Where-Object { $have -notcontains $_ })
            if (-not $need.Count -or -not $cats.Count -or $missing.Count) { continue }
            New-Item -ItemType Directory -Path $dest -Force | Out-Null
            foreach ($w in $files) {
                $src = $w.Open(); $dst = [IO.File]::Create((Join-Path $dest $w.Name))
                try { $src.CopyTo($dst) } finally { $dst.Dispose(); $src.Dispose() }
                $n++
            }
        }
        $zip.Dispose()
    }
    if ($n -eq 0) { throw "Intel RST/VMD $($p.version): no complete iaStorVD driver (the .inf and every file it lists) found inside SetupRST.exe." }
    Set-Content -Path (Join-Path $dest '.complete') -Value $p.version
    Write-ForgeLog "  Intel RST/VMD $($p.version) ($($p.name)): $n file(s) extracted"
    return $dest
}

function Clear-ForgeStaleMounts {
    Get-WindowsImage -Mounted -ErrorAction SilentlyContinue | Where-Object { $_.Path -like '*-forge*' } | ForEach-Object {
        Write-ForgeLog "Discarding stale mount $($_.Path)"
        try { Dismount-WindowsImage -Path $_.Path -Discard | Out-Null } catch {}
    }
    try { Clear-WindowsCorruptMountPoint | Out-Null } catch {}
}

# ---------------------------------------------------------------------------------------------
#  Outputs
# ---------------------------------------------------------------------------------------------
function Update-ForgeBootWim {
    <# Adds drivers to Windows Setup so it can see NVMe drives behind Intel VMD/RST, USB3 hubs, etc. #>
    param([string]$BootWim, [string]$WorkDir, [string[]]$DriverDirs)
    if (-not $DriverDirs) { return }
    attrib -r $BootWim
    $mnt = Join-Path $WorkDir 'mount-boot-forge'
    if (Test-Path $mnt) { Remove-Item $mnt -Recurse -Force }
    New-Item -ItemType Directory -Path $mnt -Force | Out-Null
    $count = @(Get-WindowsImage -ImagePath $BootWim).Count
    $index = if ($count -ge 2) { 2 } else { 1 }   # index 2 = Windows Setup
    Write-ForgeLog "Adding drivers to Windows Setup (boot.wim index $index)"
    Mount-WindowsImage -ImagePath $BootWim -Index $index -Path $mnt | Out-Null
    try {
        Add-ForgeDrivers -MountDir $mnt -DriverDirs $DriverDirs
        Dismount-WindowsImage -Path $mnt -Save | Out-Null
    } catch {
        Dismount-WindowsImage -Path $mnt -Discard | Out-Null
        throw
    }
}

function New-ForgeIso {
    param([hashtable]$Options, [string]$MediaRoot, [string]$WorkDir, [string]$FinalImage, [string[]]$DriverDirs)
    $osc = Find-ForgeOscdimg
    if (-not $osc) {
        throw "oscdimg.exe not found. Install the Windows ADK 'Deployment Tools' (button in the app, or: winget install Microsoft.WindowsADK) or drop oscdimg.exe into the tools folder."
    }
    $isoDir = Join-Path $WorkDir 'iso'
    if (Test-Path $isoDir) { Remove-Item $isoDir -Recurse -Force }
    Write-ForgeLog "Copying installer files"
    Invoke-ForgeNative -FilePath "$env:SystemRoot\System32\robocopy.exe" `
        -ArgumentList @($MediaRoot, $isoDir, '/E', '/XF', 'install.wim', 'install.esd', '/NFL', '/NDL', '/NJH', '/NJS', '/NP', '/R:1', '/W:1') `
        -OkCodes @(0, 1, 2, 3, 4, 5, 6, 7) | Out-Null
    attrib -r "$isoDir\*.*" /s /d | Out-Null

    $ext = [IO.Path]::GetExtension($FinalImage)
    Move-Item -Path $FinalImage -Destination (Join-Path $isoDir "sources\install$ext") -Force

    Update-ForgeBootWim -BootWim (Join-Path $isoDir 'sources\boot.wim') -WorkDir $WorkDir -DriverDirs $DriverDirs

    if ($Options.WipeDisk0) {   # finds the internal disk for the answer file's wipe step
        New-Item -ItemType Directory -Path (Join-Path $isoDir 'Win11Forge') -Force | Out-Null
        Copy-Item -Path (Join-Path $script:ModuleRoot 'scripts\pick-disk.cmd') -Destination (Join-Path $isoDir 'Win11Forge\pick-disk.cmd') -Force
    }
    $xml = New-ForgeUnattend -Options $Options
    Set-Content -Path (Join-Path $isoDir 'autounattend.xml') -Value $xml -Encoding UTF8

    $etfs = Join-Path $isoDir 'boot\etfsboot.com'
    $efi  = Join-Path $isoDir 'efi\microsoft\boot\efisys_noprompt.bin'   # no "press any key" prompt
    if (-not (Test-Path $efi)) { $efi = Join-Path $isoDir 'efi\microsoft\boot\efisys.bin' }
    $out = $Options.OutputIso
    $outDir = Split-Path $out -Parent
    if ($outDir) { New-Item -ItemType Directory -Path $outDir -Force | Out-Null }
    if (Test-Path $out) { Remove-Item $out -Force }

    $label = 'WIN11_FORGE'
    if (Test-Path $etfs) {
        $boot = "-bootdata:2#p0,e,b$etfs#pEF,e,b$efi"
    } else {
        $boot = "-bootdata:1#pEF,e,b$efi"
    }
    Write-ForgeLog "Writing ISO $out"
    Invoke-ForgeNative -FilePath $osc -ArgumentList @('-m', '-o', '-u2', '-udfver102', "-l$label", $boot, $isoDir, $out) | Out-Null
    Remove-Item $isoDir -Recurse -Force -ErrorAction SilentlyContinue
    Write-ForgeLog ("ISO ready: {0} ({1:N1} GB)" -f $out, ((Get-Item $out).Length / 1GB))
}

function New-ForgeWindowsToGo {
    param([hashtable]$Options, [string]$WorkDir, [string]$Image)
    $n = [int]$Options.DiskNumber
    $disk = Get-Disk -Number $n
    if ($disk.IsBoot -or $disk.IsSystem) { throw "Disk $n is the disk this PC is running from. Refusing." }
    if ($disk.BusType -ne 'USB' -and -not $Options.AllowNonUsb) { throw "Disk $n is not a USB disk. Refusing." }
    if ($disk.Size -lt 32GB) { throw "Disk $n is smaller than 32 GB - too small for Windows 11." }

    Write-ForgeLog ("Wiping disk {0}: {1} ({2:N0} GB)" -f $n, $disk.FriendlyName, ($disk.Size / 1GB))
    if ($disk.IsOffline)  { Set-Disk -Number $n -IsOffline $false }
    if ($disk.IsReadOnly) { Set-Disk -Number $n -IsReadOnly $false }
    if ($disk.PartitionStyle -ne 'RAW') { Clear-Disk -Number $n -RemoveData -RemoveOEM -Confirm:$false }

    # MBR + FAT32 system partition boots on both UEFI and legacy BIOS laptops and works on
    # "removable" flash drives as well as external SSDs.
    Initialize-Disk -Number $n -PartitionStyle MBR
    $sys = New-Partition -DiskNumber $n -Size 350MB -IsActive -AssignDriveLetter
    Format-Volume -Partition $sys -FileSystem FAT32 -NewFileSystemLabel 'SYSTEM' -Confirm:$false | Out-Null
    $win = New-Partition -DiskNumber $n -UseMaximumSize -AssignDriveLetter
    Format-Volume -Partition $win -FileSystem NTFS -NewFileSystemLabel 'Windows' -Confirm:$false | Out-Null
    $sys = Get-Partition -DiskNumber $n -PartitionNumber $sys.PartitionNumber
    $win = Get-Partition -DiskNumber $n -PartitionNumber $win.PartitionNumber
    $S = "$($sys.DriveLetter):"; $W = "$($win.DriveLetter):"
    if ($S -eq ':' -or $W -eq ':') { throw "Windows did not assign drive letters to the new partitions." }

    Write-ForgeLog "Applying Windows to $W (this is the long part on a flash drive)"
    $applyArgs = @('/Apply-Image', "/ImageFile:$Image", '/Index:1', "/ApplyDir:$W\")
    if ($Options.CompactOS) { $applyArgs += '/Compact' }
    Invoke-ForgeNative -FilePath "$env:SystemRoot\System32\dism.exe" -ArgumentList $applyArgs | Out-Null

    $panther = Join-Path $W 'Windows\Panther'
    New-Item -ItemType Directory -Path $panther -Force | Out-Null
    Set-Content -Path (Join-Path $panther 'unattend.xml') -Value (New-ForgeUnattend -Options $Options) -Encoding UTF8

    Write-ForgeLog "Writing boot files"
    Invoke-ForgeNative -FilePath "$env:SystemRoot\System32\bcdboot.exe" -ArgumentList @("$W\Windows", '/s', $S, '/f', 'ALL') | Out-Null

    # Hide the system partition letter again
    try { Remove-PartitionAccessPath -DiskNumber $n -PartitionNumber $sys.PartitionNumber -AccessPath "$S\" } catch {}
    Write-ForgeLog "Windows To Go drive is ready. Boot the laptop from USB (F12/F9/Esc boot menu)."
}

# ---------------------------------------------------------------------------------------------
#  Write a finished ISO to a USB stick
# ---------------------------------------------------------------------------------------------
function Write-ForgeIsoToUsb {
    <#
      Erases a USB drive and makes it a bootable Windows installer from an ISO.
      -Layout exFAT (default): a small FAT32 boot partition (boot files + sources\boot.wim) and an exFAT
        partition with the whole ISO, install.wim unsplit, filling the rest of the drive (takes files over
        4 GB). The firmware boots Microsoft's signed bootloader from FAT32, so Secure Boot stays on; Windows
        Setup then finds sources\install.wim on the exFAT partition by itself.
      -Layout FAT32: one FAT32 partition with the ISO's files; a >4 GB install image is split into
        install.swm parts.
      MBR (GPT on drives over 2 TB). bootsect adds legacy BIOS boot on MBR.
    #>
    param(
        [Parameter(Mandatory)][string]$IsoPath,
        [Parameter(Mandatory)][int]$DiskNumber,
        [ValidateSet('exFAT', 'FAT32')][string]$Layout = 'exFAT',
        [switch]$AllowNonUsb
    )
    if (-not (Test-ForgeAdmin)) { throw "Run Win11Forge as Administrator." }
    if (-not (Test-Path $IsoPath -PathType Leaf)) { throw "ISO not found: $IsoPath" }
    $iso  = (Resolve-Path $IsoPath).Path
    $n    = $DiskNumber
    $disk = Get-Disk -Number $n
    if ($disk.IsBoot -or $disk.IsSystem) { throw "Disk $n is the disk this PC is running from. Refusing." }
    if ($disk.BusType -ne 'USB' -and -not $AllowNonUsb) { throw "Disk $n is not a USB drive. Refusing." }
    $isoPart = $null
    try { $isoPart = Get-Partition -DriveLetter ($iso.Substring(0, 1)) -ErrorAction Stop } catch {}
    if ($isoPart -and $isoPart.DiskNumber -eq $n) { throw "The ISO is stored on disk $n itself. Copy it somewhere else first." }
    $exfat = $Layout -eq 'exFAT'
    $sw = [Diagnostics.Stopwatch]::StartNew()

    try {
        $root = Mount-ForgeSource -IsoPath $iso
        $files = @(Get-ChildItem -LiteralPath "$root\" -Recurse -File -Force)
        $total = [uint64]0; foreach ($f in $files) { $total += $f.Length }
        # Boot partition of the exFAT layout: everything outside \sources plus \sources\boot.wim.
        $bootBytes = [uint64]0
        foreach ($f in $files) {
            $rel = $f.FullName.Substring($root.Length).TrimStart('\')
            if ($rel -notlike 'sources\*' -or $rel -eq 'sources\boot.wim') { $bootBytes += $f.Length }
        }
        $bootMB = [uint64][math]::Max(1024, [math]::Ceiling($bootBytes * 1.1 / 1MB) + 128)
        $need = if ($exfat) { $total + ($bootMB + 66) * 1MB } else { $total + 64MB }
        if ($disk.Size -lt $need) {
            throw ("Disk {0} is too small ({1:N1} GB) for this ISO (needs {2:N1} GB)." -f $n, ($disk.Size / 1GB), ($need / 1GB))
        }

        Write-ForgeLog ("Step 1/3  Erasing disk {0}: {1} ({2:N0} GB), {3} layout" -f $n, $disk.FriendlyName, ($disk.Size / 1GB), $Layout)
        if ($disk.IsOffline)  { Set-Disk -Number $n -IsOffline $false }
        if ($disk.IsReadOnly) { Set-Disk -Number $n -IsReadOnly $false }
        if ($disk.PartitionStyle -ne 'RAW') { Clear-Disk -Number $n -RemoveData -RemoveOEM -Confirm:$false }
        $gpt = $exfat -and $disk.Size -ge 2TB  # MBR cannot address past 2 TiB
        Initialize-Disk -Number $n -PartitionStyle $(if ($gpt) { 'GPT' } else { 'MBR' })
        if ($exfat) {
            $bootP = if ($gpt) { New-Partition -DiskNumber $n -Size ($bootMB * 1MB) -AssignDriveLetter }
                     else      { New-Partition -DiskNumber $n -Size ($bootMB * 1MB) -IsActive -AssignDriveLetter }
            Format-Volume -Partition $bootP -FileSystem FAT32 -NewFileSystemLabel 'FORGEBOOT' -Confirm:$false | Out-Null
            $dataP = New-Partition -DiskNumber $n -UseMaximumSize -AssignDriveLetter
            Format-Volume -Partition $dataP -FileSystem exFAT -NewFileSystemLabel 'WIN11FORGE' -Confirm:$false | Out-Null
            $dataP = Get-Partition -DiskNumber $n -PartitionNumber $dataP.PartitionNumber
            if (-not $dataP.DriveLetter) { throw "Windows did not give the exFAT partition a drive letter." }
            $D = "$($dataP.DriveLetter):"
        } else {
            # Windows will not format FAT32 bigger than 32 GB; a Windows installer needs far less than that.
            $free = [uint64](Get-Disk -Number $n).LargestFreeExtent
            $bootP = New-Partition -DiskNumber $n -Size ([math]::Min($free, [uint64]32000MB)) -IsActive -AssignDriveLetter
            Format-Volume -Partition $bootP -FileSystem FAT32 -NewFileSystemLabel 'WIN11FORGE' -Confirm:$false | Out-Null
        }
        $bootP = Get-Partition -DiskNumber $n -PartitionNumber $bootP.PartitionNumber
        if (-not $bootP.DriveLetter) { throw "Windows did not give the new USB partition a drive letter." }
        $U = "$($bootP.DriveLetter):"

        $rc = "$env:SystemRoot\System32\robocopy.exe"
        $rcOpts = @('/A-:R', '/NFL', '/NDL', '/NJH', '/NJS', '/NP', '/R:2', '/W:2')
        $rcOk = @(0, 1, 2, 3, 4, 5, 6, 7)
        if ($exfat) {
            Write-ForgeLog "Step 2/3  Copying boot files to $U (FAT32)"
            Invoke-ForgeNative -FilePath $rc -ArgumentList (@("$root\", "$U\", '/E', '/XD', "$root\sources") + $rcOpts) -OkCodes $rcOk | Out-Null
            New-Item -ItemType Directory -Path "$U\sources" -Force | Out-Null
            Copy-Item -LiteralPath "$root\sources\boot.wim" -Destination "$U\sources\boot.wim" -Force
            Write-ForgeLog ("Copying the whole installer ({0:N1} GB) to {1} (exFAT, install.wim not split)" -f ($total / 1GB), $D)
            # A Win11Forge ISO stores a big image as install.swm parts (ISO9660 4 GB limit); exFAT does not need
            # them, so they are joined back into one sources\install.wim.
            $swm = @(Get-ChildItem -LiteralPath "$root\sources" -Filter 'install*.swm' -File -ErrorAction SilentlyContinue)
            Invoke-ForgeNative -FilePath $rc -ArgumentList (@("$root\", "$D\", '/E', '/XF', 'install*.swm') + $rcOpts) -OkCodes $rcOk | Out-Null
            if ($swm.Count) {
                Write-ForgeLog "Joining $($swm.Count) install.swm parts back into one install.wim"
                $idx = @(1)
                try { $idx = @(Get-WindowsImage -ImagePath "$root\sources\install.swm" -ErrorAction Stop | ForEach-Object { $_.ImageIndex }) } catch {}
                foreach ($i in $idx) {
                    Invoke-ForgeNative -FilePath "$env:SystemRoot\System32\dism.exe" -ArgumentList @('/Export-Image',
                        "/SourceImageFile:$root\sources\install.swm", "/SWMFile:$root\sources\install*.swm", "/SourceIndex:$i",
                        "/DestinationImageFile:$D\sources\install.wim", '/Compress:max', '/CheckIntegrity') | Out-Null
                }
            }
        } else {
            Write-ForgeLog "Step 2/3  Copying Windows installer files to $U"
            Invoke-ForgeNative -FilePath $rc -ArgumentList (@("$root\", "$U\", '/E', '/XF', 'install.wim', 'install.esd') + $rcOpts) -OkCodes $rcOk | Out-Null
            $img = $null
            foreach ($x in 'install.wim', 'install.esd') { if (Test-Path "$root\sources\$x") { $img = Get-Item "$root\sources\$x"; break } }
            if ($img) {
                if ($img.Length -lt 4GB) {
                    Write-ForgeLog ("Copying {0} ({1:N1} GB)" -f $img.Name, ($img.Length / 1GB))
                    Copy-Item -Path $img.FullName -Destination "$U\sources\$($img.Name)" -Force
                } else {
                    Write-ForgeLog "$($img.Name) is over 4 GB, splitting it into install.swm parts for FAT32"
                    $wim = $img.FullName
                    $tmp = $null
                    if ($img.Extension -eq '.esd') {  # .esd cannot be split directly
                        $tmp = Join-Path $env:TEMP 'forge-usb-install.wim'
                        if (Test-Path $tmp) { Remove-Item $tmp -Force }
                        Invoke-ForgeNative -FilePath "$env:SystemRoot\System32\dism.exe" -ArgumentList @('/Export-Image', "/SourceImageFile:$wim", '/SourceIndex:1', "/DestinationImageFile:$tmp", '/Compress:max') | Out-Null
                        $wim = $tmp
                    }
                    Invoke-ForgeNative -FilePath "$env:SystemRoot\System32\dism.exe" -ArgumentList @('/Split-Image', "/ImageFile:$wim", "/SWMFile:$U\sources\install.swm", '/FileSize:3800') | Out-Null
                    if ($tmp) { Remove-Item $tmp -Force -ErrorAction SilentlyContinue }
                }
            }
        }
        # Legacy BIOS boot code on MBR (UEFI boots from \efi\boot\bootx64.efi without it)
        $bootsect = "$root\boot\bootsect.exe"
        if (-not $gpt -and (Test-Path $bootsect)) {
            try { Invoke-ForgeNative -FilePath $bootsect -ArgumentList @('/nt60', $U, '/force', '/mbr') | Out-Null }
            catch { Write-ForgeLog "  (bootsect failed; the drive still boots on UEFI laptops)" }
        }
    } finally {
        Dismount-ForgeSource -IsoPath $iso
    }

    Write-ForgeLog "Step 3/3  Flushing data to the drive (do not unplug)"
    try { Write-VolumeCache -DriveLetter $bootP.DriveLetter } catch {}
    if ($exfat) {
        try { Write-VolumeCache -DriveLetter $dataP.DriveLetter } catch {}
        $freeGB = ((Get-Volume -DriveLetter $dataP.DriveLetter).SizeRemaining / 1GB)
        Write-ForgeLog ("USB drive is ready (disk {0}). {1} (WIN11FORGE, exFAT) has {2:N0} GB free for your own files, including files over 4 GB." -f $n, $D, $freeGB)
    } else {
        Write-ForgeLog "USB drive is ready: $U (disk $n)."
    }
    Write-ForgeLog "Boot the laptop from it (F12 / F9 / Esc boot menu)."
    Write-ForgeLog ("Done in {0:N0} minutes." -f $sw.Elapsed.TotalMinutes)
}

# ---------------------------------------------------------------------------------------------
#  The whole pipeline
# ---------------------------------------------------------------------------------------------
function Invoke-ForgeBuild {
    <#
      Options:
        IsoPath, ImageIndex, Mode ('ISO'|'WTG'), WorkDir,
        RemoveApps (string[] patterns), RemoveAds, CleanupImage, UseEsd,
        DriverDirs (string[]), Laptop (drivers\ folder name), IncludeHostDrivers, IncludeIntelRst, IntelRstPackage, UpdatesDir,
        UserName, Password, ComputerName, Locale, Keyboard, TimeZone, AutoLogon, BypassHardware,
        ISO:  OutputIso, WipeDisk0
        WTG:  DiskNumber, CompactOS, PortableMode
    #>
    param([Parameter(Mandatory)][hashtable]$Options)

    if (-not (Test-ForgeAdmin)) { throw "Run Win11Forge as Administrator." }
    if ([string]::IsNullOrWhiteSpace($Options.UserName)) { throw "A user name is required." }
    if ($Options.UserName -match '[\\/\[\]:;|=,+*?<>"@]') { throw "User name has characters Windows does not allow." }
    if ($Options.UserName -in @('Administrator', 'Guest', 'DefaultAccount', 'WDAGUtilityAccount')) { throw "Pick a different user name; '$($Options.UserName)' is reserved." }
    if ($null -eq $Options.Password) { $Options.Password = '' }
    if ($null -eq $Options.RemoveApps) {
        $Options.RemoveApps = @((Get-ForgeConfig 'apps.json').apps | Where-Object { $_.remove } | ForEach-Object { $_.match })
    }
    if (-not $Options.ImageIndex) { throw "Pick a Windows edition." }
    $laptop = Find-ForgeLaptop ([string]$Options['Laptop'])   # fail early on a wrong name
    if ($laptop -and $laptop.IntelRstPackage -and -not $Options['IntelRstPackage']) { $Options.IntelRstPackage = $laptop.IntelRstPackage }

    $work = $Options.WorkDir
    if (-not $work) { $work = Join-Path $env:SystemDrive 'Win11Forge-work' }
    New-Item -ItemType Directory -Path $work -Force | Out-Null
    $drive = (Get-Item $work).PSDrive
    if ($drive -and $drive.Free -lt 25GB) {
        throw ("Work folder drive needs about 25 GB free (has {0:N0} GB)." -f ($drive.Free / 1GB))
    }

    $sw = [Diagnostics.Stopwatch]::StartNew()
    $mountDir = Join-Path $work 'mount-forge'
    $tmpWim   = Join-Path $work 'stage.wim'
    $dism     = "$env:SystemRoot\System32\dism.exe"
    $mounted  = $false

    Clear-ForgeStaleMounts
    try {
        $root = Mount-ForgeSource -IsoPath $Options.IsoPath
        $src  = Get-ForgeInstallImage -MediaRoot $root
        $info = Get-WindowsImage -ImagePath $src -Index $Options.ImageIndex
        $Options.EditionId = $info.EditionId
        Write-ForgeLog ("Source: {0}  build {1}  ({2})" -f $info.ImageName, $info.Version, $info.EditionId)
        if ($info.Architecture -ne 9) { Write-ForgeLog "Warning: image is not x64; the answer file targets amd64." }

        # 1. Pull the chosen edition out on its own (also converts .esd to .wim)
        if (Test-Path $tmpWim) { Remove-Item $tmpWim -Force }
        Write-ForgeLog "Step 1/6  Extracting edition"
        Invoke-ForgeNative -FilePath $dism -ArgumentList @('/Export-Image', "/SourceImageFile:$src", "/SourceIndex:$($Options.ImageIndex)", "/DestinationImageFile:$tmpWim", '/Compress:max', '/CheckIntegrity') | Out-Null

        # 2. Mount
        Write-ForgeLog "Step 2/6  Mounting image"
        if (Test-Path $mountDir) { Remove-Item $mountDir -Recurse -Force }
        New-Item -ItemType Directory -Path $mountDir -Force | Out-Null
        Mount-WindowsImage -ImagePath $tmpWim -Index 1 -Path $mountDir | Out-Null
        $mounted = $true

        # 3. Debloat
        Write-ForgeLog "Step 3/6  Removing bloat apps"
        Remove-ForgeApps -MountDir $mountDir -Patterns $Options.RemoveApps
        Write-ForgeLog "Applying registry settings (ads, OOBE, power)"
        $deleteKeys = Get-ForgeDeleteKeys -Options $Options
        Invoke-ForgeOfflineRegistry -MountDir $mountDir -Tweaks (Get-ForgeTweaks -Options $Options) -DeleteKeys $deleteKeys

        # 4. Drivers + updates
        Write-ForgeLog "Step 4/6  Drivers and updates"
        $driverDirs = Get-ForgeDriverDirs -Options $Options -WorkDir $work
        Add-ForgeDrivers -MountDir $mountDir -DriverDirs $driverDirs
        if ($laptop) {
            # Installed into Windows only, not into Setup's boot.wim (Setup only needs the storage driver).
            Write-ForgeLog "Laptop: $($laptop.name)"
            $laptopDirs = @(Get-ForgeLaptopDriverDirs -Laptop $laptop -WorkDir $work)
            Add-ForgeDrivers -MountDir $mountDir -DriverDirs $laptopDirs -SkipRst:([bool]$Options['IncludeIntelRst'])
        }
        Add-ForgeUpdates -MountDir $mountDir -UpdatesDir $Options.UpdatesDir
        Copy-ForgeFirstLogon -MountDir $mountDir -Options $Options -AppPatterns $Options.RemoveApps

        # 5. Shrink + save
        if ($Options.CleanupImage) {
            Write-ForgeLog "Step 5/6  Cleaning component store (slow, saves space)"
            Invoke-ForgeNative -FilePath $dism -ArgumentList @("/Image:$mountDir", '/Cleanup-Image', '/StartComponentCleanup', '/ResetBase') -OkCodes @(0, 3010) | Out-Null
        } else {
            Write-ForgeLog "Step 5/6  (component cleanup skipped)"
        }
        Write-ForgeLog "Saving image"
        Dismount-WindowsImage -Path $mountDir -Save | Out-Null
        $mounted = $false

        $ext   = if ($Options.Mode -eq 'ISO' -and $Options.UseEsd) { '.esd' } else { '.wim' }
        $comp  = if ($ext -eq '.esd') { 'recovery' } else { 'max' }
        $final = Join-Path $work "final$ext"
        if (Test-Path $final) { Remove-Item $final -Force }
        Write-ForgeLog "Re-compressing image ($comp)"
        Invoke-ForgeNative -FilePath $dism -ArgumentList @('/Export-Image', "/SourceImageFile:$tmpWim", '/SourceIndex:1', "/DestinationImageFile:$final", "/Compress:$comp") | Out-Null
        Remove-Item $tmpWim -Force -ErrorAction SilentlyContinue
        Write-ForgeLog ("Image size now {0:N2} GB" -f ((Get-Item $final).Length / 1GB))

        # 6. Output
        Write-ForgeLog "Step 6/6  Writing output"
        if ($Options.Mode -eq 'ISO') {
            New-ForgeIso -Options $Options -MediaRoot $root -WorkDir $work -FinalImage $final -DriverDirs $driverDirs
        } elseif ($Options.Mode -eq 'WTG') {
            New-ForgeWindowsToGo -Options $Options -WorkDir $work -Image $final
            if (-not $Options.KeepImage) { Remove-Item $final -Force -ErrorAction SilentlyContinue }
        } else {
            throw "Unknown mode '$($Options.Mode)'"
        }
        Write-ForgeLog ("Done in {0:N0} minutes." -f $sw.Elapsed.TotalMinutes)
    } finally {
        if ($mounted) {
            Write-ForgeLog "Discarding mounted image after error"
            try { Dismount-WindowsImage -Path $mountDir -Discard | Out-Null } catch {}
        }
        Dismount-ForgeSource -IsoPath $Options.IsoPath
    }
}

Export-ModuleMember -Function Set-ForgeLogger, Write-ForgeLog, Test-ForgeAdmin, Find-ForgeOscdimg, Get-ForgeHostLocale,
    Get-ForgeEditions, Get-ForgeUsbDisks, New-ForgeUnattend, Expand-ForgeTemplate, Get-ForgeTweaks, Invoke-ForgeBuild,
    Dismount-ForgeSource, Write-ForgeIsoToUsb, Get-ForgeLaptops, Find-ForgeLaptop
