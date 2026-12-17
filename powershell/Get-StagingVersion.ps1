#Requires -RunAsAdministrator
<#
.SYNOPSIS
  Reads ISO/WIM availability from the deployment share (ISO staging).
  HQ share does not host VERSION.json. npm start destage product version comes from
  this script's sidecar VERSION.json (live src/powershell/VERSION.json). Packaged
  changelog and update feeds use GitHub latest.json in the launcher.

.DESCRIPTION
  Registers credentials for the share, then scans Staging for WIM and ISO files.
  Does not require VERSION.json on the HQ share. A Drive folder URL is not ShareRoot.

  Also scans for pre-staged WIM and ISO files and reports build-mode availability:
    buildMode = "wim"   -  pre-staged WIM found (fastest, preferred)
    buildMode = "iso"   -  ISO found, no WIM (slower, no pre-staging needed)
    buildMode = "none"  -  neither found (not yet staged)

.OUTPUTS
  Single JSON object to stdout:
  {"version":"1.0.0","buildDate":"2026-06-18","workflowType":"AMD64",
   "wimLastModified":"2026-06-18T14:30:22Z","changelog":[...],
   "architectures":{"AMD64":{"wimBuildDate":"...","payloadHash":"","enabled":true},
                    "ARM64":{"wimBuildDate":"","payloadHash":"","enabled":false}},
   "wimAvailable":true,"isoAvailable":true,
   "isoFile":"25h2_updates_6.18(amd64).ISO","buildMode":"wim"}

  Share layout: FB Image Creation\{build} Image Ready (or Builds\{build} on Drive), legacy share-root ISO / PreSplit / WinPE-OCs, or Remote\Staging.
  HQ share does not host launcher exe or VERSION.json. Destage product version is
  this script's VERSION.json; packaged feeds use GitHub latest.json in main.js.
#>

[CmdletBinding()]
param(
    [string]$ShareRoot        = '\\WIN-HQ5JDEACV3S\Images\FB Image Creation',
    # KEEP IN SYNC: LONEWOLF_SHARE_USER / LONEWOLF_SHARE_PASSWORD env-first (see Invoke-LoneWolfBuild.ps1).
    # GATE: share staging fails closed when LONEWOLF_SHARE_PASSWORD is unset.
    [string]$ShareUser        = $(if (-not [string]::IsNullOrWhiteSpace($env:LONEWOLF_SHARE_USER)) { $env:LONEWOLF_SHARE_USER } else { 'Reflect' }),
    [string]$SharePassword    = $(if (-not [string]::IsNullOrWhiteSpace($env:LONEWOLF_SHARE_PASSWORD)) { $env:LONEWOLF_SHARE_PASSWORD } else { '' }),
    [string]$WorkflowType     = 'AMD64',
    [string]$WindowsEdition   = 'Pro',  # Home | Pro. Presplit/ISO identity; not LoneWolf vs Quick Install.
    [string]$LocalProjectRoot = '',  # When non-empty: skip share auth and read from this local path instead
    [switch]$DestageMedia,           # npm start local mediaSource: local UUP ISO + UUP PreSplit
    [ValidateSet('local', 'share', 'googleDrive', '')]
    [string]$MediaSource = ''        # npm start destage: local | share | googleDrive
)

$ErrorActionPreference = 'SilentlyContinue'

if ($ShareRoot -match '^(?i)https?://') {
    [ordered]@{
        version        = 'unknown'
        buildDate      = ''
        workflowType   = ($WorkflowType.ToUpper())
        windowsEdition = $(if ($WindowsEdition -match '^(?i)home$') { 'Home' } else { 'Pro' })
        buildMode      = 'none'
        isoAvailable   = $false
        wimAvailable   = $false
        error          = 'A Google Drive folder URL is not a Windows filesystem ShareRoot. Use local UUP or the HQ UNC share.'
    } | ConvertTo-Json -Compress -Depth 5
    return
}

# --- Share authentication -----------------------------------------------------
function Connect-ShareCredentials {
    param([string]$ShareHost, [string]$User, [string]$Pass)
    if ([string]::IsNullOrWhiteSpace($Pass)) {
        throw 'HQ share password is not set. Set LONEWOLF_SHARE_PASSWORD before connecting to the deployment share.'
    }
    try {
        $cmdkey = Join-Path $env:SystemRoot 'System32\cmdkey.exe'
        if (Test-Path -LiteralPath $cmdkey) {
            & $cmdkey /delete:$ShareHost 2>$null | Out-Null
            & $cmdkey /add:$ShareHost /user:$User /pass:$Pass 2>&1 | Out-Null
        }
    } catch { }
}

$wfUpper = $WorkflowType.ToUpper()
$winEdition = 'Pro'
if ($WindowsEdition -match '^(?i)home$') { $winEdition = 'Home' }

$resolvedMediaSource = if ($DestageMedia) { 'local' } elseif (-not [string]::IsNullOrWhiteSpace($MediaSource)) { $MediaSource } else { '' }

if ([string]::IsNullOrWhiteSpace($LocalProjectRoot) -and $resolvedMediaSource -ne 'local' -and -not $DestageMedia -and $ShareRoot -match '^\\\\') {
    if ([string]::IsNullOrWhiteSpace($SharePassword)) {
        [ordered]@{
            version        = 'unknown'
            buildDate      = ''
            workflowType   = $wfUpper
            windowsEdition = $winEdition
            buildMode      = 'none'
            isoAvailable   = $false
            wimAvailable   = $false
            error          = 'HQ share password is not set. Set LONEWOLF_SHARE_PASSWORD.'
        } | ConvertTo-Json -Compress -Depth 5
        return
    }
    $shareHost = 'WIN-HQ5JDEACV3S'
    if ($ShareRoot -match '^\\\\([^\\]+)\\') { $shareHost = $Matches[1] }
    Connect-ShareCredentials -ShareHost $shareHost -User $ShareUser -Pass $SharePassword
}
$shareLayoutLib = Join-Path $PSScriptRoot 'lib\Resolve-LwShareLayout.ps1'
if (Test-Path -LiteralPath $shareLayoutLib) { . $shareLayoutLib }
$isoFallbackRoot = ''
if ($DestageMedia -or (-not [string]::IsNullOrWhiteSpace($resolvedMediaSource))) {
    $ms = if ($DestageMedia) { 'local' } else { $resolvedMediaSource }
    $destageLayout = Resolve-LwDestageMediaLayout -ShareRoot $ShareRoot -MediaSource $ms
    $isoRoot     = $destageLayout.IsoRoot
    $isoFallbackRoot = ''
    $preSplitRootResolved = $destageLayout.PreSplitRoot
    $shareLayout = $destageLayout
    if ($ms -eq 'local') {
        $StagingRoot = $destageLayout.UupRoot
    } else {
        $StagingRoot = $destageLayout.StagingRoot
    }
} else {
    $shareLayout = Resolve-LwShareLayout -ShareRoot $ShareRoot -LocalProjectRoot $LocalProjectRoot
    $StagingRoot = $shareLayout.StagingRoot
    $isoRoot     = $shareLayout.IsoRoot
    $preSplitRootResolved = $shareLayout.PreSplitRoot
}
# WIM stays under Staging\<ARCH>\<ARCH>.wim (legacy Remote\Staging when that tree exists).
# Join-Path rejects an empty Path (drive-missing / Drive HTTP with no Desktop mount).
$wimPath = if (-not [string]::IsNullOrWhiteSpace($StagingRoot)) {
    Join-Path $StagingRoot "$wfUpper\$wfUpper.wim"
} else {
    ''
}

$output = [ordered]@{
    version         = 'unknown'
    buildDate       = ''
    workflowType    = $wfUpper
    windowsEdition  = $winEdition
    wimLastModified = ''
    changelog       = @()
    architectures   = $null
    wimAvailable    = $false
    isoAvailable    = $false
    isoFile         = $null
    buildMode       = 'none'
    # Pre-split (Option A) staging availability for the current arch's newest ISO.
    preSplitAvailable    = $false
    preSplitMatchesIso   = $false
    preSplitImageVersion = $null
    installLcuKb        = $null
    osBuild             = $null
    preSplitMediaPackage = $false
    preSplitBootInjected = $false
    isoMissingReason     = $null
    shareLayout          = [string]$shareLayout.Layout
    isoRoot              = $isoRoot
    isoFallbackRoot      = $isoFallbackRoot
    preSplitRoot         = $preSplitRootResolved
    wpeOcRoot            = [string]$shareLayout.WpeOcRoot
    destageMedia         = [bool]$DestageMedia
    mediaSource          = [string]$resolvedMediaSource
}

# Product version and arch enablement come from this script's VERSION.json
# (live src/powershell/VERSION.json on npm start; bundled copy when packaged).
# Image dates stay ISO/WIM last-write here (rebuild detection). Destage overlay in
# main.js fills payload version from local VERSION.json but does not overwrite ISO dates.
# Packaged changelog/update feeds use GitHub latest.json.
$output.architectures = [ordered]@{
    AMD64 = [ordered]@{ wimBuildDate = ''; payloadHash = ''; enabled = $true }
    ARM64 = [ordered]@{ wimBuildDate = ''; payloadHash = ''; enabled = $true }
}
$verManifest = Join-Path $PSScriptRoot 'VERSION.json'
if (Test-Path -LiteralPath $verManifest) {
    try {
        $vj = Get-Content -Raw -LiteralPath $verManifest | ConvertFrom-Json
        $pv = $null
        if ($vj.PSObject.Properties['payloadVersion'] -and $vj.payloadVersion) {
            $pv = [string]$vj.payloadVersion
        } elseif ($vj.version) {
            $pv = [string]$vj.version
        }
        if ($pv) {
            $output.version = $pv
            $output.payloadVersion = $pv
        }
        foreach ($archName in @('AMD64', 'ARM64')) {
            $block = $null
            if ($vj.architectures -and $vj.architectures.$archName) { $block = $vj.architectures.$archName }
            if ($block -and $null -ne $block.enabled) {
                $output.architectures[$archName].enabled = [bool]$block.enabled
            }
        }
    } catch { }
}

# --- WIM availability + last-write-time fallback -----------------------------
try {
    # Primary: new layout Staging\AMD64\AMD64.wim
    # Fallback: old layout Staging\Windows *($wfUpper).wim
    $foundWim = $null
    if (-not [string]::IsNullOrWhiteSpace($wimPath) -and (Test-Path -LiteralPath $wimPath)) {
        $foundWim = Get-Item -LiteralPath $wimPath -ErrorAction SilentlyContinue
    }
    if (-not $foundWim -and -not [string]::IsNullOrWhiteSpace($StagingRoot)) {
        $oldPattern = "Windows *($wfUpper).wim"
        $foundWim = @(Get-ChildItem -LiteralPath $StagingRoot -File -Filter '*.wim' -ErrorAction SilentlyContinue |
            Where-Object { $_.Name -like $oldPattern } |
            Sort-Object LastWriteTime -Descending) | Select-Object -First 1
    }
    if ($foundWim) {
        $output.wimAvailable = $true
        $ts  = $foundWim.LastWriteTimeUtc
        $output.wimLastModified = $ts.ToString('o')
        $wimYmd = $ts.ToString('yyyy-MM-dd')
        if ($output.architectures.Contains($wfUpper)) {
            $output.architectures[$wfUpper].wimBuildDate = $wimYmd
        }
        $output.buildDate = $wimYmd
        if ($output.version -eq 'unknown') {
            $output.version = $ts.ToString('yyyyMMdd-HHmmss')
        }
    }
} catch { }

# Shared ISO/SKU helpers (Find-LWWindowsIso, Get-LWImageVersionId, Test-LWPreSplitSet).
$splitLib = Join-Path $PSScriptRoot 'lib\Split-LWImage.ps1'
$splitLibLoaded = $false
if (Test-Path -LiteralPath $splitLib) {
    try { . $splitLib; $splitLibLoaded = $true } catch { }
}

# --- ISO availability: Staging\ISO\ (home/pro in filename); legacy ISO\<SKU>\ ----
$foundIso = $null
try {
    if ($splitLibLoaded -and (Get-Command -Name Find-LWWindowsIso -ErrorAction SilentlyContinue)) {
        $isoFindStaging = if ($DestageMedia -or $resolvedMediaSource -eq 'local') { $isoRoot } else { $StagingRoot }
        $isoFind = @{ StagingRoot = $isoFindStaging; IsoRoot = $isoRoot; Arch = $wfUpper; Edition = $winEdition }
        $foundIso = Find-LWWindowsIso @isoFind
    }
    if ($foundIso) {
        $output.isoAvailable = $true
        $output.isoFile      = $foundIso.Name
        $isoYmd = $foundIso.LastWriteTimeUtc.ToString('yyyy-MM-dd')
        $output.isoLastWrite = $foundIso.LastWriteTimeUtc.ToString('o')
        $output.buildDate = $isoYmd
        if ($output.architectures.Contains($wfUpper)) {
            $output.architectures[$wfUpper].wimBuildDate = $isoYmd
        }
    } elseif ($winEdition -eq 'Home' -and $resolvedMediaSource -ne 'googleDrive') {
        $isoHint = $isoRoot
        $output.isoMissingReason = "No Windows Home ISO for $wfUpper in $isoHint. Place a *($wfUpper)*.iso with home in the name under ISO\ (do not use the Pro image)."
    }
} catch { }

# --- Pre-split staging availability ----------------------------------------
# Identity = arch + Windows version (ISO slug) + Home/Pro. LoneWolf and Quick
# Install share the same set. Match staged sets by source name+size (staging-UTC
# folder stamps are not recomputed from ISO LastWriteTime).
$preSplitRoot = $preSplitRootResolved
try {
    if ($splitLibLoaded) {
        $skipPreSplitScan = $resolvedMediaSource -eq 'googleDrive' -and [string]::IsNullOrWhiteSpace($preSplitRootResolved)
        if (-not $skipPreSplitScan) {
        $preSplitRoot = $preSplitRootResolved
        if ($DestageMedia -or $resolvedMediaSource -eq 'local') {
            # Destage local: UUP PreSplit only — never share PreSplit.
            if ([string]::IsNullOrWhiteSpace($preSplitRoot) -or $preSplitRoot -match '^\\\\') {
                $preSplitRoot = (Get-LwDestageUupLayout).PreSplitRoot
            }
        } elseif ([string]::IsNullOrWhiteSpace($preSplitRoot) -and -not [string]::IsNullOrWhiteSpace($StagingRoot)) {
            $preSplitRoot = Join-Path $StagingRoot 'PreSplit'
        }
        $psIso = $null
        if ($foundIso -and (Test-Path -LiteralPath $foundIso.FullName)) {
            $psIso = $foundIso
        } elseif ($output.isoFile) {
            $isoSearchStaging = if ($DestageMedia -or $resolvedMediaSource -eq 'local') { $isoRoot } else { $StagingRoot }
            $isoSearchDirs = @(Get-LWIsoSearchDirs -StagingRoot $isoSearchStaging -IsoRoot $isoRoot -Edition $winEdition)
            foreach ($dir in $isoSearchDirs) {
                $p = Join-Path $dir $output.isoFile
                if (Test-Path -LiteralPath $p) { $psIso = Get-Item -LiteralPath $p; break }
            }
        }
        $cands = @(Get-LWPreSplitCandidateDirs -PreSplitRoot $preSplitRoot -Arch $wfUpper -Edition $winEdition)

        foreach ($setDir in $cands) {
            $chk = Test-LWPreSplitSet -SetDir $setDir
            if (-not $chk.Valid) { continue }
            $manEd = $null
            try {
                if ($chk.Manifest.PSObject.Properties['windowsEdition'] -and $chk.Manifest.windowsEdition) {
                    $manEd = [string]$chk.Manifest.windowsEdition
                } elseif ($chk.Manifest.PSObject.Properties['edition'] -and $chk.Manifest.edition) {
                    $manEd = [string]$chk.Manifest.edition
                }
            } catch { }
            if ($manEd) {
                $manNorm = if ($manEd -match '^(?i)home$') { 'Home' } else { 'Pro' }
                if ($manNorm -ne $winEdition) { continue }
            } elseif ($winEdition -ne 'Pro') {
                continue
            }
            $manArch = $null
            try {
                if ($chk.Manifest.PSObject.Properties['arch'] -and $chk.Manifest.arch) {
                    $manArch = Get-LWBareArch ([string]$chk.Manifest.arch)
                }
            } catch { }
            if ($manArch -and $manArch -ne (Get-LWBareArch $wfUpper)) { continue }
            $setLeaf = Split-Path -Leaf $setDir
            if (-not (Test-LWPreSplitFolderMatches -FolderName $setLeaf -Arch $wfUpper -Edition $winEdition)) { continue }
            if (-not $output.preSplitAvailable) {
                $output.preSplitAvailable    = $true
                $output.preSplitImageVersion = [string]$chk.Manifest.imageVersion
            }
            if ($psIso) {
                $match = $false
                if (Get-Command -Name Test-LWPreSplitSourceMatchesIso -ErrorAction SilentlyContinue) {
                    $match = [bool](Test-LWPreSplitSourceMatchesIso -Manifest $chk.Manifest -Iso $psIso)
                } else {
                    $src = $chk.Manifest.source
                    $match = $src -and
                             ([string]$src.isoName -eq $psIso.Name) -and
                             ([long]$src.isoSizeBytes -eq [long]$psIso.Length)
                }
                if ($match) {
                    $output.preSplitMatchesIso   = $true
                    $output.preSplitImageVersion = [string]$chk.Manifest.imageVersion
                    if (Get-Command -Name Test-LwPreSplitMediaPackage -ErrorAction SilentlyContinue) {
                        $output.preSplitMediaPackage = [bool](Test-LwPreSplitMediaPackage -SetDir $setDir)
                    }
                    if (Get-Command -Name Test-LwPreSplitBootInjected -ErrorAction SilentlyContinue) {
                        $output.preSplitBootInjected = [bool](Test-LwPreSplitBootInjected -SetDir $setDir)
                    }
                    $wantMediaPkg = ($resolvedMediaSource -eq 'googleDrive' -or $resolvedMediaSource -eq 'share' -or $resolvedMediaSource -eq 'local')
                    if ($wantMediaPkg -and -not $output.preSplitMediaPackage) {
                        $output.preSplitMatchesIso = $false
                    } elseif ($wantMediaPkg -and $output.preSplitMediaPackage) {
                        # Soft Image Ready: media package is enough for the chip / Rebuild path.
                        # preSplitBootInjected stays honest (sentinel only) so UI can show inject state.
                        $output.preSplitMatchesIso = $true
                    }
                    break
                }
            }
            # Image Ready (share or googleDrive): full ISO tree under PreSplit\<set>\ - no .iso required.
            $wantMediaPkg = ($resolvedMediaSource -eq 'googleDrive' -or $resolvedMediaSource -eq 'share' -or $resolvedMediaSource -eq 'local')
            if ($wantMediaPkg -and -not $output.preSplitMatchesIso -and
                (Get-Command -Name Test-LwPreSplitMediaPackage -ErrorAction SilentlyContinue)) {
                if (Test-LwPreSplitMediaPackage -SetDir $setDir) {
                    if (-not $output.preSplitAvailable) {
                        $output.preSplitAvailable    = $true
                        $output.preSplitImageVersion = [string]$chk.Manifest.imageVersion
                    }
                    $output.preSplitMediaPackage = $true
                    if (Get-Command -Name Test-LwPreSplitBootInjected -ErrorAction SilentlyContinue) {
                        $output.preSplitBootInjected = [bool](Test-LwPreSplitBootInjected -SetDir $setDir)
                    }
                    # Soft Image Ready: full media package (ISO tree + swm + boot.wim).
                    # Sentinel is optional for package readiness; bootInjected stays honest.
                    if ($output.preSplitMediaPackage) {
                        $output.preSplitMatchesIso = $true
                        break
                    }
                }
            }
        }
        }
    }
} catch { }

# Rebuild identity: remote version.json (or current.json) is SoT for available
# Windows image versioning. Heals UUP ISO LastWrite stamps (2024-04-01) using
# staging updatedUtc. Stick LW_VERSION.json is compared to preSplitImageVersion.
$remoteSku = $null
$remoteRoot = $preSplitRootResolved
if (-not [string]::IsNullOrWhiteSpace($preSplitRoot)) { $remoteRoot = $preSplitRoot }
elseif (-not [string]::IsNullOrWhiteSpace($output.preSplitRoot)) { $remoteRoot = [string]$output.preSplitRoot }
if ($splitLibLoaded -and (Get-Command -Name Read-LWRemoteVersionSku -ErrorAction SilentlyContinue) -and
    -not [string]::IsNullOrWhiteSpace($remoteRoot)) {
    try {
        $remoteSku = Read-LWRemoteVersionSku -PreSplitRoot $remoteRoot -Arch $wfUpper -Edition $winEdition
    } catch { }
}
if ($remoteSku -and $remoteSku.imageVersion) {
    $output.preSplitImageVersion = [string]$remoteSku.imageVersion
    if ($remoteSku.installLcuKb) { $output.installLcuKb = [string]$remoteSku.installLcuKb }
    if ($remoteSku.osBuild) { $output.osBuild = [string]$remoteSku.osBuild }
    if ((-not $output.installLcuKb) -and $output.preSplitImageVersion -and $remoteRoot) {
        $manPath = Join-Path (Join-Path $remoteRoot ([string]$output.preSplitImageVersion)) 'presplit-manifest.json'
        if (Test-Path -LiteralPath $manPath) {
            try {
                $man = Get-Content -Raw -LiteralPath $manPath -ErrorAction Stop | ConvertFrom-Json -ErrorAction Stop
                if ($man.PSObject.Properties['installLcuKb'] -and $man.installLcuKb) { $output.installLcuKb = [string]$man.installLcuKb }
                if ($man.PSObject.Properties['osBuild'] -and $man.osBuild) { $output.osBuild = [string]$man.osBuild }
            } catch { }
        }
    }
    if ($remoteSku.imageBuildDate) {
        $output.buildDate = [string]$remoteSku.imageBuildDate
        if ($output.architectures.Contains($wfUpper)) {
            $output.architectures[$wfUpper].wimBuildDate = [string]$remoteSku.imageBuildDate
        }
    }
    $output.remoteVersionSource = [string]$remoteSku.source
} elseif ($output.preSplitImageVersion -and (Get-Command -Name Get-LWCanonicalImageBuildDateYmd -ErrorAction SilentlyContinue)) {
    $ivYmd = [string](Get-LWCanonicalImageBuildDateYmd -ImageVersion ([string]$output.preSplitImageVersion))
    if ($ivYmd) {
        $output.buildDate = $ivYmd
        if ($output.architectures.Contains($wfUpper)) {
            $output.architectures[$wfUpper].wimBuildDate = $ivYmd
        }
    }
} elseif ($output.preSplitImageVersion -and (Get-Command -Name Get-LWImageVersionBuildDateYmd -ErrorAction SilentlyContinue)) {
    $ivYmd = [string](Get-LWImageVersionBuildDateYmd -ImageVersion ([string]$output.preSplitImageVersion))
    if ($ivYmd) {
        $output.buildDate = $ivYmd
        if ($output.architectures.Contains($wfUpper)) {
            $output.architectures[$wfUpper].wimBuildDate = $ivYmd
        }
    }
}

# --- Build mode (WIM preferred over ISO) ------------------------------------
# Home is ISO-only unless Image Ready package on share/Drive (no SKU-aware staged WIM).
# Soft Image Ready (share + Drive): media package alone; inject runs on Rebuild if needed.
$mediaPkgImageReady = ($resolvedMediaSource -eq 'googleDrive' -or $resolvedMediaSource -eq 'share' -or $resolvedMediaSource -eq 'local') -and
    $output.preSplitMediaPackage
if ($winEdition -eq 'Home' -and -not $output.isoAvailable -and -not $mediaPkgImageReady) {
    $output.buildMode = 'none'
} elseif ($mediaPkgImageReady) {
    $output.buildMode = 'wim'
} else {
    $output.buildMode = if ($output.wimAvailable) { 'wim' } elseif ($output.isoAvailable) { 'iso' } else { 'none' }
}
if ($mediaPkgImageReady) {
    $output.Remove('isoMissingReason')
}

# Remove null isoFile key if no ISO found (keeps JSON tidy)
if (-not $output.isoFile) { $output.Remove('isoFile') }
if (-not $output.isoMissingReason) { $output.Remove('isoMissingReason') }

$output | ConvertTo-Json -Compress -Depth 5
