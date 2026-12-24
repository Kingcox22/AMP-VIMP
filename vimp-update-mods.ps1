# Installs and updates the server's mods from resources.vimp.app. AMP runs this as the last step of Update, while the
# server is off. -Mods is AMP's Mods setting: names, or links to a mod's page, separated by commas or spaces.
# The mods in it are started by server/mods.cfg, which this writes. server/mods.json holds the settings to put into
# a mod's config.lua after each install or update.
param([Parameter(Mandatory = $true)][string]$Base, [string]$Mods = '', [string]$Hub = 'https://resources.vimp.app')
$ErrorActionPreference = 'Stop'
$ProgressPreference = 'SilentlyContinue'
[Net.ServicePointManager]::SecurityProtocol = [Net.SecurityProtocolType]::Tls12
Add-Type -AssemblyName System.IO.Compression.FileSystem

$Server = Join-Path $Base 'server'
$Resources = Join-Path $Server 'resources'
$Backups = Join-Path $Server 'mod-backups'
$StateFile = Join-Path $Server 'mods-state.json'
$Tmp = Join-Path $Base 'mods_tmp'

# '0.3.5-beta.6' -> comparable text; a release sorts after its betas, and 2.0.0-vimp.2 after 2.0.0-vimp.1.
function Key([string]$v) {
    $p = $v.TrimStart('v').Split('-', 2)
    $k = (($p[0].Split('.') + @('0', '0', '0'))[0..2] | ForEach-Object { ('' + $_).PadLeft(6, '0') }) -join '.'
    if ($p.Count -eq 1) { return $k + '~' }
    return $k + '-' + ((($p[1]) -split '[.]' | ForEach-Object { if ($_ -match '^\d+$') { $_.PadLeft(6, '0') } else { $_ } }) -join '.')
}
function Newer([string]$a, [string]$b) { return [string]::CompareOrdinal((Key $a), (Key $b)) -gt 0 }
function Installed([string]$dir) {
    $m = [regex]::Match([IO.File]::ReadAllText((Join-Path $dir 'fxmanifest.lua')), "(?m)^\s*version\s*\(?\s*['""]([^'""]+)['""]")
    if ($m.Success) { return $m.Groups[1].Value }
    return $null
}
function ConfigHash([string]$dir) {
    $f = Join-Path $dir 'config.lua'
    if (Test-Path $f) { return (Get-FileHash -Algorithm SHA256 $f).Hash }
    return ''
}

$Settings = @{}
$ListFile = Join-Path $Server 'mods.json'
if (Test-Path $ListFile) {
    ([IO.File]::ReadAllText($ListFile) | ConvertFrom-Json).mods.PSObject.Properties | ForEach-Object { $Settings[$_.Name] = $_.Value }
}
$State = @{}
if (Test-Path $StateFile) {
    ([IO.File]::ReadAllText($StateFile) | ConvertFrom-Json).PSObject.Properties | ForEach-Object { $State[$_.Name] = $_.Value }
}
$ServerVersion = $null
$VersionFile = Join-Path $Base 'vimp-version.txt'
if (Test-Path $VersionFile) { $ServerVersion = [IO.File]::ReadAllText($VersionFile).Trim() }

$Catalog = @{}
(Invoke-RestMethod -UseBasicParsing -Uri ($Hub + '/api/catalog')).resources | ForEach-Object { $Catalog[$_.name] = $_ }
if (Test-Path $Tmp) { Remove-Item -Recurse -Force $Tmp }
New-Item -ItemType Directory $Tmp | Out-Null

# The wanted mods, each after the ones it needs
$Wanted = New-Object Collections.Generic.List[string]
function Want([string]$name, [int]$depth) {
    if ($Wanted.Contains($name) -or $depth -gt 10) { return }
    $c = $Catalog[$name]
    if ($c) { $name = $c.name; foreach ($d in $c.dependencies) { if ($d) { Want ([string]$d) ($depth + 1) } } }
    if (-not $Wanted.Contains($name)) { $Wanted.Add($name) }
}
foreach ($m in ($Mods -split '[,;\s]+')) {
    $n = $m.Trim().TrimEnd('/')
    if ($n -match '/') { $n = $n.Substring($n.LastIndexOf('/') + 1) }
    if ($n) { Want $n 0 }
}
$All = New-Object Collections.Generic.List[string]
foreach ($n in $Wanted) { $All.Add($n) }
foreach ($n in ($Settings.Keys | Sort-Object)) { if (-not $All.Contains($n)) { $All.Add($n) } }

$Stamp = Get-Date -Format 'yyyyMMdd-HHmmss'
$DbSaved = $false
$Failed = 0

foreach ($name in $All) {
    $mod = $Settings[$name]; $dir = Join-Path $Resources $name; $old = $null
    try {
        if ($name -notmatch '^[A-Za-z0-9_-]+$') { throw 'not a valid mod name' }
        $there = Test-Path (Join-Path $dir 'fxmanifest.lua')
        if (-not $there -and -not $Wanted.Contains($name)) { continue }
        if (-not $there -and (Test-Path $dir)) { throw 'a folder with that name exists but is not a mod' }
        if ($there -and $mod.pin) { Write-Output "Mods: $name is pinned, skipped"; continue }
        $new = $Catalog[$name]
        if (-not $new) {
            if (-not $there) { throw 'there is no mod with that name on resources.vimp.app (check the spelling)' }
            Write-Output "Mods: $name is your own (not on the site), left as it is"; continue
        }
        if ($new.kind -and $new.kind -ne 'server') { throw 'it is for a player, not a server: install it in the VI:MP launcher' }
        $have = $null
        if ($there) {
            $have = Installed $dir
            if (-not $have) {
                if ($Wanted.Contains($name)) { Write-Output "Mods: $name has no version in its fxmanifest.lua, left as it is" }
                continue
            }
            $hash = ConfigHash $dir
            if (-not $State.ContainsKey($name)) { $State[$name] = $hash }
            if (-not (Newer $new.version $have)) { Write-Output "Mods: $name $have is up to date"; continue }
        }
        if ($new.minVimp -and $ServerVersion -and (Newer $new.minVimp $ServerVersion)) {
            if (-not $there) { throw "it needs VI:MP $($new.minVimp), this server is $ServerVersion" }
            Write-Output "Mods: $name $($new.version) needs VI:MP $($new.minVimp), kept $have"; continue
        }
        if ($there -and $State[$name] -ne $hash) {
            Write-Output "Mods: $name ${have}: config.lua was changed by hand, so $($new.version) was NOT installed. Update it by hand, or add the change to mods.json"
            continue
        }

        # Download and check
        $zip = Join-Path $Tmp ($name + '.zip')
        Invoke-WebRequest -UseBasicParsing -Uri ($Hub + $new.url) -OutFile $zip
        if ((Get-FileHash -Algorithm SHA256 $zip).Hash -ne $new.sha256) { throw 'the download does not match its checksum' }
        $z = [IO.Compression.ZipFile]::OpenRead($zip)
        try {
            foreach ($e in $z.Entries) {
                if (-not $e.FullName.StartsWith($name + '/') -or $e.FullName -match '(^|/)\.\.(/|$)|\\|:') { throw "unexpected file in the zip: $($e.FullName)" }
            }
        } finally { $z.Dispose() }
        $out = Join-Path $Tmp ('x-' + $name)
        [IO.Compression.ZipFile]::ExtractToDirectory($zip, $out)
        $fresh = Join-Path $out $name
        if (-not (Test-Path (Join-Path $fresh 'fxmanifest.lua'))) { throw 'the zip has no fxmanifest.lua' }

        # Put your settings into the new config.lua; if one no longer fits, keep the old version
        if ($mod.edits) {
            $cfg = Join-Path $fresh 'config.lua'
            $text = [IO.File]::ReadAllText($cfg)
            foreach ($e in $mod.edits) {
                $rx = New-Object Text.RegularExpressions.Regex($e.find)
                if ($rx.Matches($text).Count -ne 1) { throw "the setting '$($e.about)' no longer fits version $($new.version)" }
                $with = [string]$e.replace
                $text = $rx.Replace($text, [Text.RegularExpressions.MatchEvaluator] { param($m) $with.Replace('{match}', $m.Value) })
            }
            [IO.File]::WriteAllText($cfg, $text, (New-Object Text.UTF8Encoding($false)))
        }

        # Swap, keeping the old folder and the database
        New-Item -ItemType Directory -Force $Backups | Out-Null
        if (-not $DbSaved) {
            Get-ChildItem $Server -Filter 'vimp.db*' | ForEach-Object { Copy-Item $_.FullName (Join-Path $Backups ("$Stamp-" + $_.Name)) }
            $DbSaved = $true
        }
        if ($there) {
            $old = Join-Path $Backups "$Stamp-$name-$have"
            Move-Item $dir $old
        }
        Move-Item $fresh $dir
        $State[$name] = ConfigHash $dir
        if ($there) { Write-Output "Mods: $name updated $have -> $($new.version)" } else { Write-Output "Mods: $name $($new.version) installed" }
    } catch {
        $Failed++
        if ($old -and (Test-Path $old)) {
            if (Test-Path $dir) { Remove-Item -Recurse -Force $dir }
            Move-Item $old $dir
        }
        Write-Output "Mods: $name FAILED: $($_.Exception.Message)"
    }
}

# mods.cfg starts the wanted mods; server.cfg runs it. What server.cfg already starts is left to it.
$Cfg = Join-Path $Server 'server.cfg'
if (Test-Path $Cfg) {
    $text = [IO.File]::ReadAllText($Cfg)
    $lines = @('# Written by AMP on each Update, from Configuration > VIMP > Mods. Changes made here are lost.')
    foreach ($n in $Wanted) {
        if (-not (Test-Path (Join-Path (Join-Path $Resources $n) 'fxmanifest.lua'))) { continue }
        if ($text -match ('(?m)^\s*(ensure|start)\s+"?' + [regex]::Escape($n) + '"?\s*(#.*)?$')) { continue }
        $lines += "ensure $n"
    }
    [IO.File]::WriteAllText((Join-Path $Server 'mods.cfg'), (($lines -join "`n") + "`n"), (New-Object Text.UTF8Encoding($false)))
    if ($text -notmatch '(?m)^\s*exec\s+"?mods\.cfg"?') {
        [IO.File]::WriteAllText($Cfg, ($text.TrimEnd() + "`n`n# The mods chosen in AMP (Configuration > VIMP > Mods)`nexec mods.cfg`n"), (New-Object Text.UTF8Encoding($false)))
        Write-Output 'Mods: added "exec mods.cfg" to server.cfg'
    }
    foreach ($pair in @(@('bm_appearance', 'vimp-persist'), @('bm_appearance', 'vimp-appearance'), @('vimp-trainer', 'vimp-timeweather'))) {
        if ($Wanted.Contains($pair[0]) -and $Wanted.Contains($pair[1])) { Write-Output "Mods: WARNING, $($pair[0]) and $($pair[1]) clash: use only one of them" }
    }
}

[IO.File]::WriteAllText($StateFile, ($State | ConvertTo-Json), (New-Object Text.UTF8Encoding($false)))
Remove-Item -Recurse -Force $Tmp
# Keep the backups of the last 5 updates
if (Test-Path $Backups) {
    $keep = Get-ChildItem $Backups | ForEach-Object { $_.Name.Substring(0, [Math]::Min(15, $_.Name.Length)) } | Sort-Object -Unique -Descending | Select-Object -First 5
    Get-ChildItem $Backups | Where-Object { $_.Name -match '^\d{8}-\d{6}-' -and $keep -notcontains $_.Name.Substring(0, 15) } | Remove-Item -Recurse -Force
}
if ($Failed) { Write-Output "Mods: finished, $Failed failed (see above)" } else { Write-Output 'Mods: finished' }
exit 0
