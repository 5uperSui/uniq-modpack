<#
.SYNOPSIS
  Zero-install Windows Prism Launcher Pre-launch mod sync for mcmods (v1.2).
  - Handles bracketed filenames like [fabric]ctov-*.jar and PS 5.1 JSON.
  - Cleans up renamed mod IDs via manifest `replaces_files` / `replaces_ids`.
  - Guarantees players' own personal mods & shaders are NEVER touched.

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
$ProgressPreference = "SilentlyContinue"
[Net.ServicePointManager]::SecurityProtocol = [Net.SecurityProtocolType]::Tls12
Add-Type -AssemblyName System.IO.Compression.FileSystem

function Write-SyncLog([string]$Msg) {
    Write-Host "[mcmods-sync] $Msg"
}

function New-SyncWebClient {
    $wc = New-Object System.Net.WebClient
    $wc.Headers.Add("User-Agent", "mcmods-sync-ps/1.2")
    return $wc
}

function Get-Sha1Hex([string]$LiteralFile) {
    $sha1 = [System.Security.Cryptography.SHA1]::Create()
    try {
        $stream = [System.IO.File]::OpenRead($LiteralFile)
        try {
            $bytes = $sha1.ComputeHash($stream)
            return ([System.BitConverter]::ToString($bytes) -replace "-", "").ToLowerInvariant()
        } finally { $stream.Dispose() }
    } finally { $sha1.Dispose() }
}

function Replace-FileSafe([string]$Src, [string]$Dest) {
    if ([System.IO.File]::Exists($Dest)) {
        [System.IO.File]::Delete($Dest)
    }
    [System.IO.File]::Move($Src, $Dest)
}

try {
    if (-not $ModsDir) {
        if ($env:INST_MC_DIR) {
            $ModsDir = Join-Path $env:INST_MC_DIR "mods"
        } else {
            Write-SyncLog "ERROR: Pass -ModsDir or run as a Prism Launcher Pre-launch command."
            exit 0
        }
    }

    if (-not [System.IO.Directory]::Exists($ModsDir)) {
        [System.IO.Directory]::CreateDirectory($ModsDir) | Out-Null
    }

    $StatePath = Join-Path $ModsDir ".mcmods-sync-state.json"
    $PrevSynced = @{}
    $JarCache = @{}

    if ([System.IO.File]::Exists($StatePath)) {
        try {
            $rawState = [System.IO.File]::ReadAllText($StatePath) | ConvertFrom-Json
            if ($rawState.synced_files) {
                foreach ($f in $rawState.synced_files) { $PrevSynced[[string]$f] = $true }
            }
            if ($rawState.jar_cache) {
                foreach ($p in $rawState.jar_cache.PSObject.Properties) {
                    $JarCache[$p.Name] = @{
                        sig    = [string]$p.Value.sig
                        sha1   = [string]$p.Value.sha1
                        mod_id = $p.Value.mod_id
                        env    = if ($p.Value.env) { [string]$p.Value.env } else { "*" }
                    }
                }
            }
        } catch {}
    }

    try {
        $wc = New-SyncWebClient
        try {
            $rawJson = $wc.DownloadString($Manifest)
        } finally { $wc.Dispose() }
        $data = $rawJson | ConvertFrom-Json
    } catch {
        Write-SyncLog "Could not reach manifest ($($_.Exception.Message)) -- skipping sync so Minecraft can still launch."
        exit 0
    }

    if (-not $data -or -not $data.mods) {
        Write-SyncLog "Manifest had no mods list -- skipping sync."
        exit 0
    }

    $ExcludeClient = [bool]$data.exclude_client_mods
    $Wanted = @()
    foreach ($m in $data.mods) {
        if ($m.environment -ne "server") {
            $Wanted += $m
        }
    }

    $WantedByName = @{}
    $WantedById = @{}
    $ReplacesFiles = @{}
    $ReplacesIds = @{}
    foreach ($m in $Wanted) {
        $WantedByName[[string]$m.filename] = $m
        if ($m.mod_id) { $WantedById[[string]$m.mod_id] = $m }
        if ($m.replaces_files) {
            foreach ($rf in $m.replaces_files) { $ReplacesFiles[[string]$rf] = $true }
        }
        if ($m.replaces_ids) {
            foreach ($ri in $m.replaces_ids) { $ReplacesIds[[string]$ri] = $true }
        }
    }

    function Inspect-LocalJar([System.IO.FileInfo]$File) {
        $sig = "$($File.LastWriteTimeUtc.Ticks):$($File.Length)"
        if ($JarCache.ContainsKey($File.Name) -and $JarCache[$File.Name].sig -eq $sig -and $JarCache[$File.Name].env) {
            return $JarCache[$File.Name]
        }
        $hash = Get-Sha1Hex $File.FullName
        $modId = $null
        $envVal = "*"
        try {
            $zip = [System.IO.Compression.ZipFile]::OpenRead($File.FullName)
            try {
                $entry = $zip.GetEntry("fabric.mod.json")
                if ($entry) {
                    $reader = New-Object System.IO.StreamReader($entry.Open())
                    try {
                        $meta = $reader.ReadToEnd() | ConvertFrom-Json
                        if ($meta.id) { $modId = [string]$meta.id }
                        if ($meta.environment -is [string] -and $meta.environment.Trim()) {
                            $envVal = $meta.environment.Trim().ToLowerInvariant()
                        }
                    } finally { $reader.Dispose() }
                }
            } finally { $zip.Dispose() }
        } catch {}
        $info = @{ sig = $sig; sha1 = $hash; mod_id = $modId; env = $envVal }
        $JarCache[$File.Name] = $info
        return $info
    }

    $LocalFiles = @(Get-ChildItem -LiteralPath $ModsDir -Filter "*.jar" -File)
    $LocalInfo = @{}
    foreach ($fi in $LocalFiles) {
        $LocalInfo[$fi.Name] = Inspect-LocalJar $fi
    }

    foreach ($k in @($JarCache.Keys)) {
        if (-not $LocalInfo.ContainsKey($k)) { $JarCache.Remove($k) }
    }

    $ToDownload = @()
    foreach ($m in $Wanted) {
        $fname = [string]$m.filename
        $loc = $LocalInfo[$fname]
        $expectedSha = if ($m.sha1) { ([string]$m.sha1).ToLowerInvariant() } else { "" }
        if ($loc -and $expectedSha -and $loc.sha1 -eq $expectedSha) { continue }
        $ToDownload += $m
    }

    $ToRemove = @()
    $PersonalKept = 0
    foreach ($fname in $LocalInfo.Keys) {
        if ($WantedByName.ContainsKey($fname)) { continue }
        $loc = $LocalInfo[$fname]
        $mid = $loc.mod_id
        $isReplaced = ($mid -and ($WantedById.ContainsKey($mid) -or $ReplacesIds.ContainsKey($mid))) -or $ReplacesFiles.ContainsKey($fname)
        $isDroppedServer = $PrevSynced.ContainsKey($fname) -and -not ($ExcludeClient -and $loc.env -eq "client")
        if ($isReplaced -or $isDroppedServer) {
            $ToRemove += $fname
        } else {
            $PersonalKept++
        }
    }

    if ($ToDownload.Count -eq 0 -and $ToRemove.Count -eq 0) {
        $note = if ($PersonalKept -gt 0) { " Kept $PersonalKept personal mod(s) untouched." } else { "" }
        Write-SyncLog "Already up to date ($($Wanted.Count) server mods matched).$note"
        if (-not $DryRun) {
            $outJson = @{ synced_files = @($WantedByName.Keys | Sort-Object); jar_cache = $JarCache } | ConvertTo-Json -Depth 4
            [System.IO.File]::WriteAllText($StatePath, $outJson, [System.Text.Encoding]::UTF8)
        }
        exit 0
    }

    Write-SyncLog "Syncing $($ToDownload.Count) new/updated mod(s), cleaning up $($ToRemove.Count) old jar(s)..."
    if ($DryRun) {
        foreach ($m in $ToDownload) { Write-SyncLog "  [dry-run] + $($m.filename)" }
        foreach ($f in $ToRemove) { Write-SyncLog "  [dry-run] - $f" }
        if ($PersonalKept -gt 0) { Write-SyncLog "  [dry-run] Kept $PersonalKept personal mod(s) untouched." }
        exit 0
    }

    $Errors = @()
    foreach ($m in $ToDownload) {
        $fname = [string]$m.filename
        $dest = Join-Path $ModsDir $fname
        $tmp = "$dest.part"
        try {
            if (-not $m.url) { throw "Missing download URL" }
            $wc = New-SyncWebClient
            try {
                $wc.DownloadFile(([string]$m.url), $tmp)
            } finally { $wc.Dispose() }
            $gotHash = Get-Sha1Hex $tmp
            $expectedSha = if ($m.sha1) { ([string]$m.sha1).ToLowerInvariant() } else { "" }
            if ($expectedSha -and $gotHash -ne $expectedSha) {
                throw "SHA-1 mismatch for $fname"
            }
            Replace-FileSafe $tmp $dest
            Write-SyncLog "  + $fname"
        } catch {
            if ([System.IO.File]::Exists($tmp)) {
                try { [System.IO.File]::Delete($tmp) } catch {}
            }
            $Errors += "$fname`: $($_.Exception.Message)"
            Write-SyncLog "  ! Failed $fname`: $($_.Exception.Message)"
        }
    }

    if ($Errors.Count -eq 0) {
        foreach ($f in $ToRemove) {
            $p = Join-Path $ModsDir $f
            if ([System.IO.File]::Exists($p)) {
                [System.IO.File]::Delete($p)
                Write-SyncLog "  - $f"
            }
        }
        foreach ($m in $ToDownload) {
            $p = Join-Path $ModsDir ([string]$m.filename)
            if ([System.IO.File]::Exists($p)) {
                $null = Inspect-LocalJar (New-Object System.IO.FileInfo($p))
            }
        }
        $outJson = @{ synced_files = @($WantedByName.Keys | Sort-Object); jar_cache = $JarCache } | ConvertTo-Json -Depth 4
        [System.IO.File]::WriteAllText($StatePath, $outJson, [System.Text.Encoding]::UTF8)
        $note = if ($PersonalKept -gt 0) { " Kept $PersonalKept personal mod(s) untouched." } else { "" }
        Write-SyncLog "Sync complete!$note"
    } else {
        Write-SyncLog "Sync finished with $($Errors.Count) error(s); kept old jars untouched."
    }
} catch {
    Write-SyncLog "Sync warning: $($_.Exception.Message) -- launching Minecraft anyway."
}

exit 0
