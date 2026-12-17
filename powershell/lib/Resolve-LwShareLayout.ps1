<#
.SYNOPSIS
  Resolve ISO / PreSplit / WinPE-OCs roots for the deployment share.

.DESCRIPTION
  Functions only - safe to dot-source.

  Preferred HQ / SMB layout (Image Ready at share root):

    <ShareRoot>\{Windows image build}\     (PreSplit / Image Ready packages)
    <ShareRoot>\.old
    <ShareRoot>\.requirements

  Legacy share-root folders (still supported):

    <ShareRoot>\ISO
    <ShareRoot>\PreSplit
    <ShareRoot>\WinPE-OCs          (arch cabs live in AMD64\ and ARM64\)
    <ShareRoot>\Edge

  Google Drive (HTTPS): Windows Images\Builds\{Windows image build}
  (siblings .docs, Bitraser-ISOs, Builds). SMB has no Builds\ wrapper.

  HQ default ShareRoot is \\WIN-HQ5JDEACV3S\Images\FB Image Creation, so WinPE OCs are:

    \\WIN-HQ5JDEACV3S\Images\FB Image Creation\WinPE-OCs\AMD64
    \\WIN-HQ5JDEACV3S\Images\FB Image Creation\WinPE-OCs\ARM64

  Falls back to the legacy tree for ISO / PreSplit / Edge only:

    <ShareRoot>\Remote\Staging\ISO
    <ShareRoot>\Remote\Staging\PreSplit
    <ShareRoot>\Remote\Staging\Edge

  Legacy Remote\Staging\WinPE-OCs is no longer used on HQ (folder removed).

  LocalProjectRoot (dev / Local Build Mode) still uses <LocalProjectRoot>\Staging\...

  Destage mediaSource (main.js -MediaSource, npm start only):
    local       - UUP ISO + UUP PreSplit (legacy -DestageMedia)
    share       - HQ UNC ISO / PreSplit / WinPE-OCs
    googleDrive - Image Ready package over public HTTPS onto USB during Rebuild
                  (no Drive for Desktop; no local ShareRoot cache)
  Packaged production/Dev use the same googleDrive HTTPS path when mediaSource is Drive.

  A Google Drive folder URL is never a filesystem ShareRoot.
#>

function Get-LwHqShareRoot {
    return '\\WIN-HQ5JDEACV3S\Images\FB Image Creation'
}

function Get-LwShareIgnoredDirNames {
    return @(
        '.old', '.requirements', '.docs',
        'Bitraser-ISOs', 'Bitraser',
        'Builds', 'ISO', 'PreSplit',
        'WinPE-OCs', 'WinPE-Drivers', 'WinPEUI', 'Edge', 'Remote'
    )
}

function Test-LwShareDirNameIgnored {
    param([string]$Name)
    if ([string]::IsNullOrWhiteSpace($Name)) { return $true }
    if ($Name -like '*.tmp-*') { return $true }
    foreach ($n in @(Get-LwShareIgnoredDirNames)) {
        if ($Name -ieq $n) { return $true }
    }
    if ($Name -match '^(?i)(AMD64|ARM64|Home|Pro)$') { return $true }
    return $false
}

function Resolve-LwShareBuildContainer {
    param([string]$ShareRoot)
    if ([string]::IsNullOrWhiteSpace($ShareRoot)) { return '' }
    if (-not (Test-LwSharePath -Path $ShareRoot -PathType Container)) { return '' }

    $buildsDir = Join-Path $ShareRoot 'Builds'
    if (Test-LwShareDir $buildsDir) { return $buildsDir }

    if (Test-LwSharePath -Path (Join-Path $ShareRoot 'current.json')) { return $ShareRoot }
    if (Test-LwSharePath -Path (Join-Path $ShareRoot 'version.json')) { return $ShareRoot }

    $rootIso = Join-Path $ShareRoot 'ISO'
    $rootPre = Join-Path $ShareRoot 'PreSplit'
    if ((Test-LwShareDir $rootIso) -or (Test-LwShareDir $rootPre)) { return '' }

    $hasCandidate = $false
    try {
        foreach ($d in @(Get-ChildItem -LiteralPath $ShareRoot -Directory -ErrorAction SilentlyContinue)) {
            if (Test-LwShareDirNameIgnored $d.Name) { continue }
            $hasCandidate = $true
            break
        }
    } catch { }
    if ($hasCandidate) { return $ShareRoot }
    return ''
}

function Resolve-LwBitraserIsoRoot {
    param([string]$ShareRoot = '')
    $root = if (-not [string]::IsNullOrWhiteSpace($ShareRoot)) { $ShareRoot } else { Get-LwHqShareRoot }
    foreach ($rel in @('Bitraser-ISOs', 'Bitraser', 'Remote\Staging\Bitraser')) {
        $p = Join-Path $root $rel
        if (Test-LwShareDir $p) { return $p }
    }
    return (Join-Path $root 'Bitraser-ISOs')
}

function Get-LwHqWpeOcRoot {
    return (Join-Path (Get-LwHqShareRoot) 'WinPE-OCs')
}

function Test-LwUncRootQuick {
    # Test-Path on an unreachable UNC can block for minutes. Probe the share root
    # once (4s) and remember the result for every later path on that share.
    param([string]$Path)
    if ($Path -notmatch '^\\\\([^\\]+)\\([^\\]+)') { return $true }
    if (-not $script:LwUncRootOk) { $script:LwUncRootOk = @{} }
    $key = ($Matches[1] + '\' + $Matches[2]).ToUpperInvariant()
    if ($script:LwUncRootOk.ContainsKey($key)) { return [bool]$script:LwUncRootOk[$key] }
    $root = '\\' + $Matches[1] + '\' + $Matches[2]
    $ok = $false
    $job = $null
    try {
        $job = Start-Job -ScriptBlock { param($p) Test-Path -LiteralPath $p } -ArgumentList $root
        if (Wait-Job -Job $job -Timeout 4) {
            $ok = [bool](Receive-Job -Job $job)
        } else {
            Stop-Job -Job $job -Force -ErrorAction SilentlyContinue
        }
    } catch {
        $ok = $false
    } finally {
        if ($job) { Remove-Job -Job $job -Force -ErrorAction SilentlyContinue }
    }
    $script:LwUncRootOk[$key] = $ok
    return $ok
}

function Test-LwSharePath {
    param(
        [string]$Path,
        [ValidateSet('Any', 'Container', 'Leaf')]
        [string]$PathType = 'Any'
    )
    if ([string]::IsNullOrWhiteSpace($Path)) { return $false }
    try {
        if ($Path -match '^\\\\' -and -not (Test-LwUncRootQuick -Path $Path)) { return $false }
        $tp = @{ LiteralPath = $Path; ErrorAction = 'SilentlyContinue' }
        if ($PathType -eq 'Container') { $tp.PathType = 'Container' }
        elseif ($PathType -eq 'Leaf') { $tp.PathType = 'Leaf' }
        return [bool](Test-Path @tp)
    } catch {
        return $false
    }
}

function Test-LwShareDir {
    param([string]$Path)
    return Test-LwSharePath -Path $Path
}

function Test-LwShareRootIsFilesystem {
    param([string]$Path)
    if ([string]::IsNullOrWhiteSpace($Path)) { return $false }
    if ($Path -match '^(?i)https?://') { return $false }
    return $true
}

function Test-LwLooksLikeStagingRoot {
    param([string]$Path)
    if (-not (Test-LwShareRootIsFilesystem $Path)) { return $false }
    if (-not (Test-LwSharePath -Path $Path -PathType Container)) { return $false }
    foreach ($n in @('ISO', 'PreSplit', 'WinPE-OCs', 'Edge', 'Builds')) {
        if (Test-LwSharePath -Path (Join-Path $Path $n)) { return $true }
    }
    # Flat Image Ready container: current.json + set folders (no PreSplit\ wrapper).
    if (Test-LwSharePath -Path (Join-Path $Path 'current.json')) { return $true }
    if (Test-LwSharePath -Path (Join-Path $Path 'version.json')) { return $true }
    if (-not [string]::IsNullOrWhiteSpace((Resolve-LwShareBuildContainer -ShareRoot $Path))) { return $true }
    return $false
}

function Resolve-LwGoogleDriveDesktopRoot {
    # Drive for Desktop is unused. Image Ready media is public HTTPS only.
    param(
        [string]$EnvRoot = $env:LONEWOLF_DRIVE_ROOT,
        [string]$HomeDir = $env:USERPROFILE
    )
    return $null
}

function Resolve-LwDevShareRoot {
    param([string]$ShareRoot = '')
    if (Test-LwLooksLikeStagingRoot $ShareRoot) {
        return [pscustomobject]@{ Kind = 'explicit'; ShareRoot = $ShareRoot }
    }
    if ($ShareRoot -match '^(?i)https?://') {
        return [pscustomobject]@{
            Kind       = 'rejected-url'
            ShareRoot  = $null
            Reason     = 'A Google Drive folder URL is not a Windows filesystem ShareRoot. Use local UUP or the HQ UNC share.'
        }
    }
    return [pscustomobject]@{
        Kind      = 'hq-unc'
        ShareRoot = (Get-LwHqShareRoot)
    }
}

function Test-LwWpeOcRootHasArch {
    param([string]$OcRoot)
    if (-not (Test-LwShareDir $OcRoot)) { return $false }
    foreach ($a in @('AMD64', 'ARM64')) {
        if (Test-LwSharePath -Path (Join-Path $OcRoot $a)) { return $true }
    }
    # Flat ADK-style root (WinPE_OCs with cabs at the top level).
    if (Test-LwSharePath -Path (Join-Path $OcRoot 'WinPE-PowerShell.cab')) { return $true }
    return $false
}

function Get-LwAdkWpeOcArchRoot {
    <#
    .SYNOPSIS
      Local ADK WinPE_OCs folder for one arch (offline fallback when HQ is down).
      Returns e.g. ...\Windows Preinstallation Environment\amd64\WinPE_OCs
    #>
    param([string]$Arch = 'AMD64')
    $archKey = if ($Arch -match '(?i)ARM64') { 'arm64' } else { 'amd64' }
    $pf86 = ${env:ProgramFiles(x86)}
    if ([string]::IsNullOrWhiteSpace($pf86)) { $pf86 = 'C:\Program Files (x86)' }
    $p = Join-Path $pf86 (
        "Windows Kits\10\Assessment and Deployment Kit\Windows Preinstallation Environment\$archKey\WinPE_OCs"
    )
    if (Test-Path -LiteralPath $p) { return $p }
    return ''
}

function Resolve-LwWpeOcRoot {
    <#
    .SYNOPSIS
      Pick WinPE-OCs root (parent of AMD64\ / ARM64\, or flat ADK-style). Prefer
      share-root, then HQ. Empty UUP\WinPE-OCs does not win. Local UUP staging
      roots never invent a missing WinPE-OCs path — return HQ so callers can
      ADK-fallback per arch.
    #>
    param(
        [string]$ShareRoot = '',
        [string]$LocalOcRoot = ''
    )
    if (Test-LwWpeOcRootHasArch $LocalOcRoot) { return $LocalOcRoot }
    if (-not [string]::IsNullOrWhiteSpace($ShareRoot)) {
        $rootOc = Join-Path $ShareRoot 'WinPE-OCs'
        if (Test-LwWpeOcRootHasArch $rootOc) { return $rootOc }
    }
    $hqOc = Get-LwHqWpeOcRoot
    if (Test-LwWpeOcRootHasArch $hqOc) { return $hqOc }
    if (Test-LwShareDir $hqOc) { return $hqOc }
    # Local UUP / Drive staging: OCs are not under this tree. Do not invent
    # <UUP>\WinPE-OCs when HQ is offline — ADK arch fallback handles inject.
    if (-not [string]::IsNullOrWhiteSpace($ShareRoot) -and (Test-LwLooksLikeStagingRoot $ShareRoot)) {
        return $hqOc
    }
    if (-not [string]::IsNullOrWhiteSpace($ShareRoot)) {
        return (Join-Path $ShareRoot 'WinPE-OCs')
    }
    return $hqOc
}

function Resolve-LwShareLayout {
    param(
        [string]$ShareRoot = '',
        [string]$LocalProjectRoot = ''
    )

    if (-not [string]::IsNullOrWhiteSpace($LocalProjectRoot)) {
        $staging = Join-Path $LocalProjectRoot 'Staging'
        return [pscustomobject]@{
            Layout       = 'local'
            StagingRoot  = $staging
            IsoRoot      = Join-Path $staging 'ISO'
            PreSplitRoot = Join-Path $staging 'PreSplit'
            WpeOcRoot    = Join-Path $staging 'WinPE-OCs'
            EdgeRoot     = Join-Path $staging 'Edge'
        }
    }

    if ($ShareRoot -match '^(?i)https?://') {
        return [pscustomobject]@{
            Layout       = 'rejected-url'
            StagingRoot  = ''
            IsoRoot      = ''
            PreSplitRoot = ''
            WpeOcRoot    = ''
            EdgeRoot     = ''
        }
    }

    # Join-Path rejects an empty -Path (DriveHttpDirect / missing Desktop ShareRoot).
    if ([string]::IsNullOrWhiteSpace($ShareRoot)) {
        return [pscustomobject]@{
            Layout       = 'empty-share'
            StagingRoot  = ''
            IsoRoot      = ''
            PreSplitRoot = ''
            WpeOcRoot    = ''
            EdgeRoot     = ''
        }
    }

    $legacyStaging = Join-Path $ShareRoot 'Remote\Staging'
    $rootIso = Join-Path $ShareRoot 'ISO'
    $rootPre = Join-Path $ShareRoot 'PreSplit'
    $rootOc  = Join-Path $ShareRoot 'WinPE-OCs'
    $rootEdge = Join-Path $ShareRoot 'Edge'
    $legacyIso = Join-Path $legacyStaging 'ISO'
    $legacyPre = Join-Path $legacyStaging 'PreSplit'
    $legacyEdge = Join-Path $legacyStaging 'Edge'
    $useRoot = (Test-LwShareDir $rootIso) -or (Test-LwShareDir $rootPre) -or (Test-LwShareDir $rootOc) -or (Test-LwShareDir $rootEdge)
    $wpeOcRoot = Resolve-LwWpeOcRoot -ShareRoot $ShareRoot
    $flatPackageRoot = Test-LwSharePath -Path (Join-Path $ShareRoot 'current.json')

    if ($useRoot) {
        return [pscustomobject]@{
            Layout       = 'share-root'
            StagingRoot  = $(if (Test-LwShareDir $legacyStaging) { $legacyStaging } else { $ShareRoot })
            IsoRoot      = $(if (Test-LwShareDir $rootIso) { $rootIso } else { $legacyIso })
            PreSplitRoot = $(if (Test-LwShareDir $rootPre) { $rootPre } else { $legacyPre })
            WpeOcRoot    = $wpeOcRoot
            EdgeRoot     = $(if (Test-LwShareDir $rootEdge) { $rootEdge } else { (Join-Path $legacyStaging 'Edge') })
        }
    }

    $buildContainer = Resolve-LwShareBuildContainer -ShareRoot $ShareRoot
    if (-not [string]::IsNullOrWhiteSpace($buildContainer)) {
        $layoutName = if ($buildContainer -ieq $ShareRoot) { 'share-builds-flat' } else { 'share-builds' }
        return [pscustomobject]@{
            Layout       = $layoutName
            StagingRoot  = $ShareRoot
            IsoRoot      = $(if (Test-LwShareDir $rootIso) { $rootIso } else { $buildContainer })
            PreSplitRoot = $buildContainer
            WpeOcRoot    = $wpeOcRoot
            EdgeRoot     = $(if (Test-LwShareDir $rootEdge) { $rootEdge } else { '' })
        }
    }

    # Image Ready packages + current.json at the root (no PreSplit\ wrapper).
    if ($flatPackageRoot) {
        return [pscustomobject]@{
            Layout       = 'drive-package-root'
            StagingRoot  = $ShareRoot
            IsoRoot      = $(if (Test-LwShareDir $rootIso) { $rootIso } else { $ShareRoot })
            PreSplitRoot = $ShareRoot
            WpeOcRoot    = $wpeOcRoot
            EdgeRoot     = $(if (Test-LwShareDir $rootEdge) { $rootEdge } else { '' })
        }
    }

    return [pscustomobject]@{
        Layout       = 'legacy-staging'
        StagingRoot  = $legacyStaging
        IsoRoot      = $legacyIso
        PreSplitRoot = $legacyPre
        WpeOcRoot    = $wpeOcRoot
        EdgeRoot     = $legacyEdge
    }
}

function Get-LwDestageUupRoot {
    return 'C:\Repos\Windows_Installation\UUP\25h2'
}

function Get-LwDestageUupLayout {
    $root = Get-LwDestageUupRoot
    return [pscustomobject]@{
        Root         = $root
        IsoRoot      = Join-Path $root 'ISO'
        PreSplitRoot = Join-Path $root 'PreSplit'
        WinPeUiRoot  = Join-Path $root 'WinPEUI'
    }
}

# Destage (npm start) media: ISO and PreSplit are local UUP only (no share ISO).
# WinPE-OCs come from Images\FB Image Creation\WinPE-OCs\{AMD64|ARM64} (HQ preferred).
function Resolve-LwDestageMediaLayout {
    param(
        [string]$ShareRoot = '',
        [ValidateSet('local', 'share', 'googleDrive', '')]
        [string]$MediaSource = 'local'
    )
    $ms = if ([string]::IsNullOrWhiteSpace($MediaSource)) { 'local' } else { $MediaSource.ToLowerInvariant() }
    if ($ms -eq 'googledrive') { $ms = 'googleDrive' }

    if ($ms -eq 'share') {
        $hq = Get-LwHqShareRoot
        $share = Resolve-LwShareLayout -ShareRoot $hq
        $wpeOcRoot = Resolve-LwWpeOcRoot -ShareRoot $hq -LocalOcRoot $share.WpeOcRoot
        return [pscustomobject]@{
            Layout          = 'destage-share'
            StagingRoot     = $share.StagingRoot
            IsoRoot         = $share.IsoRoot
            IsoFallbackRoot = ''
            PreSplitRoot    = $share.PreSplitRoot
            WpeOcRoot       = $wpeOcRoot
            UupRoot         = ''
            ShareLayout     = [string]$share.Layout
            MediaSource     = 'share'
            # Same Image Ready package shape as Google Drive (injected boot.wim under PreSplit).
            BootInjectRoot  = $share.PreSplitRoot
        }
    }

    if ($ms -eq 'googleDrive') {
        # Producer: explicit ShareRoot that looks like staging (local UUP). Never Desktop.
        # Consumer (HTTPS): empty ShareRoot → drive-missing; launcher probes Drive over HTTP.
        $drive = $ShareRoot
        $hqRoot = Get-LwHqShareRoot
        if (-not [string]::IsNullOrWhiteSpace($drive) -and $hqRoot -and
            ($drive.TrimEnd('\') -ieq $hqRoot.TrimEnd('\'))) {
            $drive = ''
        }
        if ([string]::IsNullOrWhiteSpace($drive) -or -not (Test-LwLooksLikeStagingRoot $drive)) {
            return [pscustomobject]@{
                Layout          = 'destage-drive-http'
                StagingRoot     = ''
                IsoRoot         = ''
                IsoFallbackRoot = ''
                PreSplitRoot    = ''
                WpeOcRoot       = (Resolve-LwWpeOcRoot -ShareRoot (Get-LwHqShareRoot) -LocalOcRoot '')
                UupRoot         = ''
                ShareLayout     = 'drive-http'
                MediaSource     = 'googleDrive'
                BootInjectRoot  = ''
            }
        }
        $share = Resolve-LwShareLayout -ShareRoot $drive
        $wpeOcRoot = Resolve-LwWpeOcRoot -ShareRoot (Get-LwHqShareRoot) -LocalOcRoot ''
        return [pscustomobject]@{
            Layout          = 'destage-drive-uup'
            StagingRoot     = $share.StagingRoot
            IsoRoot         = $share.IsoRoot
            IsoFallbackRoot = ''
            PreSplitRoot    = $share.PreSplitRoot
            WpeOcRoot       = $wpeOcRoot
            UupRoot         = $drive
            ShareLayout     = [string]$share.Layout
            MediaSource     = 'googleDrive'
            BootInjectRoot  = $share.PreSplitRoot
        }
    }

    $uup = Get-LwDestageUupLayout
    $share = Resolve-LwShareLayout -ShareRoot $ShareRoot
    # Local UUP has no WinPE-OCs; use HQ Images\...\WinPE-OCs\{AMD64|ARM64}.
    $wpeOcRoot = Resolve-LwWpeOcRoot -ShareRoot (Get-LwHqShareRoot) -LocalOcRoot ''
    return [pscustomobject]@{
        Layout          = 'destage-uup'
        StagingRoot     = $share.StagingRoot
        IsoRoot         = $uup.IsoRoot
        IsoFallbackRoot = ''
        PreSplitRoot    = $uup.PreSplitRoot
        WpeOcRoot       = $wpeOcRoot
        UupRoot         = $uup.Root
        ShareLayout     = [string]$share.Layout
        MediaSource     = 'local'
        BootInjectRoot  = ''
    }
}

# PreSplit\<set>\sources\boot.wim from Stage-GoogleDriveMedia.ps1 (preferred).
# Legacy: BootInject\<ARCH>\<home|pro>\sources\boot.wim.
function Resolve-LwBootInjectSourcesDir {
    param(
        [string]$BootInjectRoot,
        [string]$Arch,
        [string]$Edition = 'Pro'
    )
    if ([string]::IsNullOrWhiteSpace($BootInjectRoot)) { return '' }
    $archKey = if ($Arch -match '(?i)ARM64|Snapdragon') { 'ARM64' } else { 'AMD64' }
    $ed = if ($Edition -match '^(?i)home$') { 'Home' } else { 'Pro' }
    if (Get-Command -Name Get-LWPreSplitCandidateDirs -ErrorAction SilentlyContinue) {
        foreach ($setDir in @(Get-LWPreSplitCandidateDirs -PreSplitRoot $BootInjectRoot -Arch $archKey -Edition $ed)) {
            $sources = Join-Path $setDir 'sources'
            if (Test-LwSharePath -Path (Join-Path $sources 'boot.wim')) { return $sources }
        }
    }
    $editionFolder = $Edition.ToLowerInvariant()
    $legacySources = Join-Path (Join-Path (Join-Path $BootInjectRoot $archKey) $editionFolder) 'sources'
    if (Test-LwSharePath -Path (Join-Path $legacySources 'boot.wim')) { return $legacySources }
    return ''
}

function Test-LwBootInjectSentinelCurrent {
    param(
        [Parameter(Mandatory)][string]$SourcesDir,
        [Parameter(Mandatory)][string]$StartnetPath,
        [string]$DriverDir = '',
        [string]$WinPeUiExePath = ''
    )
    $bootWim = Join-Path $SourcesDir 'boot.wim'
    $sentinel = Join-Path $SourcesDir 'boot.wim.lw-injected'
    if (-not ((Test-Path -LiteralPath $bootWim) -and (Test-Path -LiteralPath $sentinel))) { return $false }
    if (-not (Get-Command -Name Get-LwBootWimInjectSentinel -ErrorAction SilentlyContinue)) { return $false }
    if (-not (Test-Path -LiteralPath $StartnetPath)) { return $false }
    $currentHash = Get-LwBootWimInjectSentinel -StartnetPath $StartnetPath -DriverDir $DriverDir -WinPeUiExePath $WinPeUiExePath
    $cachedHash = (Get-Content -LiteralPath $sentinel -Raw -ErrorAction SilentlyContinue).Trim()
    if (-not $currentHash -or -not $cachedHash -or $currentHash -ne $cachedHash) { return $false }
    if ((Get-Item -LiteralPath $sentinel).LastWriteTime -lt (Get-Item -LiteralPath $bootWim).LastWriteTime) { return $false }
    return $true
}

function Initialize-LwDestageUupDirs {
    $uup = Get-LwDestageUupLayout
    foreach ($p in @($uup.Root, $uup.IsoRoot, $uup.PreSplitRoot)) {
        if (-not (Test-Path -LiteralPath $p)) {
            New-Item -ItemType Directory -Force -Path $p | Out-Null
        }
    }
    return $uup
}
