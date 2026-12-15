<#
.SYNOPSIS
  Zero-install Windows Prism Launcher Pre-launch mod sync for mcmods.

.EXAMPLE
  powershell -ExecutionPolicy Bypass -File "sync_mods.ps1" -Manifest "https://raw.githubusercontent.com/USER/REPO/main/manifest.json"
#>
param(
    [Parameter(Mandatory = $true)]
    [string]$Manifest,

    [string]$ModsDir = "",

    [switch]$DryRun
)

$ErrorActionPreference = "Stop"
[Net.ServicePointManager]::SecurityProtocol = [Net.SecurityProtocolType]::Tls12
Add-Type -AssemblyName System.IO.Compression.FileSystem

function Write-SyncLog([string]$Msg) {
    Write-Host "[mcmods-sync] $Msg"
}

if (-not $ModsDir) {
    if ($env:INST_MC_DIR) {
        $ModsDir = Join-Path $env:INST_MC_DIR "mods"
    } else {
        Write-SyncLog "ERROR: Pass -ModsDir or run as a Prism Launcher Pre-launch command."
        exit 0
    }
}

if (-not (Test-Path $ModsDir)) {
    New-Item -ItemType Directory -Path $ModsDir -Force | Out-Null
}

$StatePath = Join-Path $ModsDir ".mcmods-sync-state.json"
$PrevSynced = @{}
$JarCache = @{}

if (Test-Path $StatePath) {
    try {
        $rawState = Get-Content -Raw -Path $StatePath | ConvertFrom-Json
        if ($rawState.synced_files) {
            foreach ($f in $rawState.synced_files) { $PrevSynced[$f] = $true }
        }
        if ($rawState.jar_cache) {
            foreach ($p in $rawState.jar_cache.PSObject.Properties) {
                $JarCache[$p.Name] = @{
                    sig    = [string]$p.Value.sig
                    sha1   = [string]$p.Value.sha1
                    mod_id = $p.Value.mod_id
                }
            }
        }
    } catch {}
}

try {
    $data = Invoke-RestMethod -Uri $Manifest -TimeoutSec 6 -Headers @{ "User-Agent" = "mcmods-sync-ps/1.0" }
} catch {
    Write-SyncLog "Could not reach manifest ($($_.Exception.Message)) -- skipping sync so Minecraft can still launch."
    exit 0
}

$Wanted = @()
foreach ($m in $data.mods) {
    if ($m.environment -ne "server") {
        $Wanted += $m
    }
}

$WantedByName = @{}
$WantedById = @{}
foreach ($m in $Wanted) {
    $WantedByName[$m.filename] = $m
    if ($m.mod_id) { $WantedById[$m.mod_id] = $m }
}

function Inspect-LocalJar([System.IO.FileInfo]$File) {
    $sig = "$($File.LastWriteTimeUtc.Ticks):$($File.Length)"
    if ($JarCache.ContainsKey($File.Name) -and $JarCache[$File.Name].sig -eq $sig) {
        return $JarCache[$File.Name]
    }
    $hash = (Get-FileHash -Path $File.FullName -Algorithm SHA1).Hash.ToLowerInvariant()
    $modId = $null
    try {
        $zip = [System.IO.Compression.ZipFile]::OpenRead($File.FullName)
        try {
            $entry = $zip.GetEntry("fabric.mod.json")
            if ($entry) {
                $reader = New-Object System.IO.StreamReader($entry.Open())
                try {
                    $meta = $reader.ReadToEnd() | ConvertFrom-Json
                    if ($meta.id) { $modId = [string]$meta.id }
                } finally { $reader.Dispose() }
            }
        } finally { $zip.Dispose() }
    } catch {}
    $info = @{ sig = $sig; sha1 = $hash; mod_id = $modId }
    $JarCache[$File.Name] = $info
    return $info
}

$LocalFiles = Get-ChildItem -Path $ModsDir -Filter "*.jar" -File
$LocalInfo = @{}
foreach ($fi in $LocalFiles) {
    $LocalInfo[$fi.Name] = Inspect-LocalJar $fi
}

# Prune stale cache keys
foreach ($k in @($JarCache.Keys)) {
    if (-not $LocalInfo.ContainsKey($k)) { $JarCache.Remove($k) }
}

$ToDownload = @()
foreach ($m in $Wanted) {
    $loc = $LocalInfo[$m.filename]
    if ($loc -and $loc.sha1 -eq ([string]$m.sha1).ToLowerInvariant()) { continue }
    $ToDownload += $m
}

$ToRemove = @()
foreach ($fname in $LocalInfo.Keys) {
    if ($WantedByName.ContainsKey($fname)) { continue }
    $mid = $LocalInfo[$fname].mod_id
    if (($mid -and $WantedById.ContainsKey($mid)) -or $PrevSynced.ContainsKey($fname)) {
        $ToRemove += $fname
    }
}

if ($ToDownload.Count -eq 0 -and $ToRemove.Count -eq 0) {
    Write-SyncLog "Already up to date ($($Wanted.Count) server mods matched)."
    if (-not $DryRun) {
        @{ synced_files = @($WantedByName.Keys | Sort-Object); jar_cache = $JarCache } |
            ConvertTo-Json -Depth 4 | Set-Content -Path $StatePath -Encoding UTF8
    }
    exit 0
}

Write-SyncLog "Syncing $($ToDownload.Count) new/updated mod(s), cleaning up $($ToRemove.Count) old jar(s)..."
if ($DryRun) {
    foreach ($m in $ToDownload) { Write-SyncLog "  [dry-run] + $($m.filename)" }
    foreach ($f in $ToRemove) { Write-SyncLog "  [dry-run] - $f" }
    exit 0
}

$Errors = @()
foreach ($m in $ToDownload) {
    $dest = Join-Path $ModsDir $m.filename
    $tmp = "$dest.part"
    try {
        Invoke-WebRequest -Uri $m.url -OutFile $tmp -TimeoutSec 90 -UseBasicParsing -Headers @{ "User-Agent" = "mcmods-sync-ps/1.0" }
        $gotHash = (Get-FileHash -Path $tmp -Algorithm SHA1).Hash.ToLowerInvariant()
        if ($m.sha1 -and $gotHash -ne ([string]$m.sha1).ToLowerInvariant()) {
            throw "SHA-1 mismatch for $($m.filename)"
        }
        Move-Item -Path $tmp -Destination $dest -Force
        Write-SyncLog "  + $($m.filename)"
    } catch {
        if (Test-Path $tmp) { Remove-Item -Path $tmp -Force -ErrorAction SilentlyContinue }
        $Errors += "$($m.filename): $($_.Exception.Message)"
        Write-SyncLog "  ! Failed $($m.filename): $($_.Exception.Message)"
    }
}

if ($Errors.Count -eq 0) {
    foreach ($f in $ToRemove) {
        $p = Join-Path $ModsDir $f
        if (Test-Path $p) {
            Remove-Item -Path $p -Force
            Write-SyncLog "  - $f"
        }
    }
    foreach ($m in $ToDownload) {
        $fi = Get-Item -Path (Join-Path $ModsDir $m.filename) -ErrorAction SilentlyContinue
        if ($fi) { $null = Inspect-LocalJar $fi }
    }
    @{ synced_files = @($WantedByName.Keys | Sort-Object); jar_cache = $JarCache } |
        ConvertTo-Json -Depth 4 | Set-Content -Path $StatePath -Encoding UTF8
    Write-SyncLog "Sync complete!"
} else {
    Write-SyncLog "Sync finished with $($Errors.Count) error(s); kept old jars untouched."
}

exit 0
