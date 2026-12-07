#Requires -RunAsAdministrator
<#
.SYNOPSIS
  Pre-process install media into an Image Ready package (destage producer).

.DESCRIPTION
  Builds a full bootable media package under PreSplit\<set>\:
    1. Pre-split install.wim into install*.swm and mirror the rest of the ISO/media tree
    2. Export startnet / WinPeUi-injected boot.wim into the same set\sources

  Target layout comes from -MediaSource:
    googleDrive - local UUP staging root (upload PreSplit to the shared Drive folder separately)
    share       - HQ share ISO\ + PreSplit\ (same package shape as Drive)

  Pass -SourceDir for a SkipISO / UUP convert folder (sources\install.wim|esd);
  that path is forwarded to Stage-PreSplitImage and used for boot.wim export
  without mounting an ISO. When -SourceDir is empty, IsoPath / Find-LWWindowsIso
  behave as before.

  USB Rebuild can copy the package without remounting the ISO.
#>

[CmdletBinding()]
param(
    [Parameter(Mandatory)]
    [ValidateSet('AMD64', 'ARM64')]
    [string] $WorkflowType,

    [ValidateSet('Home', 'Pro')]
    [string] $WindowsEdition = 'Pro',

    [string] $ShareRoot = '',
    [string] $IsoPath = '',
    [string] $SourceDir = '',
    [string] $AppResourcesPath = '',
    [ValidateSet('local', 'share', 'googleDrive', '')]
    [string] $MediaSource = 'googleDrive',
    [switch] $Force,
    # Forwarded to Stage-PreSplitImage (avoid %TEMP% when UI export work root is set).
    [string] $ScratchRoot = '',
    # Parent of AMD64\ / ARM64\ (Drive WinPE-OCs cache). Wins over HQ / ADK.
    [string] $WpeOcRoot = '',
    # Retail line slug (25h2, 24h2, win12). Forwarded so the set folder is not always 25h2.
    [string] $ReleaseSlug = ''
)

$ErrorActionPreference = 'Stop'
$here = $PSScriptRoot
$stagePs = Join-Path $here 'Stage-PreSplitImage.ps1'
$buildPs = Join-Path $here 'Invoke-LoneWolfBuild.ps1'
$layoutLib = Join-Path $here 'lib\Resolve-LwShareLayout.ps1'
$splitLib = Join-Path $here 'lib\Split-LWImage.ps1'
if (Test-Path -LiteralPath $layoutLib) { . $layoutLib }
if (Test-Path -LiteralPath $splitLib) { . $splitLib }

function Emit-StageDrive {
    param([hashtable]$Data)
    [Console]::Out.WriteLine(($Data | ConvertTo-Json -Compress -Depth 4))
}

function ConvertTo-LwNativeArgument {
    param([AllowEmptyString()][string]$Value)
    if ($null -eq $Value) { $Value = '' }
    # Windows PowerShell 5.1 drops quotes when calling native exe. Embed them so
    # paths like "C:\...\Project Keyes\export\25h2" stay one argument.
    if ($Value -match '[\s"]') {
        return '"' + ($Value.Replace('"', '\"')) + '"'
    }
    return $Value
}

function Invoke-LwNestedPowerShellFile {
    param(
        [Parameter(Mandatory)][string]$ScriptPath,
        [string[]]$Arguments
    )
    $cmd = New-Object System.Collections.Generic.List[string]
    foreach ($a in @('-NoProfile', '-NonInteractive', '-ExecutionPolicy', 'Bypass', '-File', $ScriptPath)) {
        [void]$cmd.Add((ConvertTo-LwNativeArgument $a))
    }
    foreach ($a in @($Arguments)) {
        if ($null -eq $a) { continue }
        [void]$cmd.Add((ConvertTo-LwNativeArgument ([string]$a)))
    }
    # Windows PowerShell 5.1 drops LASTEXITCODE after a native command is piped.
    # Start the child and return Process.ExitCode. Stream lines as they arrive.
    $psi = New-Object System.Diagnostics.ProcessStartInfo
    $psi.FileName = Join-Path $env:SystemRoot 'System32\WindowsPowerShell\v1.0\powershell.exe'
    $psi.Arguments = ($cmd -join ' ')
    $psi.UseShellExecute = $false
    $psi.RedirectStandardOutput = $true
    $psi.RedirectStandardError = $true
    $psi.CreateNoWindow = $true
    $psi.StandardOutputEncoding = [System.Text.UTF8Encoding]::new($false)
    $psi.StandardErrorEncoding = [System.Text.UTF8Encoding]::new($false)
    $proc = New-Object System.Diagnostics.Process
    $proc.StartInfo = $psi
    # PowerShell scriptblocks on OutputDataReceived run off-runspace and can
    # tear down the host. Pump each stream from its own runspace instead.
    $null = $proc.Start()
    $pump = {
        param($reader, [bool] $IsError)
        try {
            while ($null -ne ($line = $reader.ReadLine())) {
                if ($IsError) { [Console]::Error.WriteLine($line) }
                else { [Console]::Out.WriteLine($line) }
            }
        } catch { }
    }
    $rsOut = [runspacefactory]::CreateRunspace()
    $rsErr = [runspacefactory]::CreateRunspace()
    $rsOut.Open()
    $rsErr.Open()
    $psOut = [powershell]::Create()
    $psErr = [powershell]::Create()
    $psOut.Runspace = $rsOut
    $psErr.Runspace = $rsErr
    [void]$psOut.AddScript($pump).AddArgument($proc.StandardOutput).AddArgument($false)
    [void]$psErr.AddScript($pump).AddArgument($proc.StandardError).AddArgument($true)
    $hOut = $psOut.BeginInvoke()
    $hErr = $psErr.BeginInvoke()
    try {
        $null = $proc.WaitForExit()
        try { $psOut.EndInvoke($hOut) } catch { }
        try { $psErr.EndInvoke($hErr) } catch { }
        $code = $proc.ExitCode
    } finally {
        $psOut.Dispose()
        $psErr.Dispose()
        $rsOut.Dispose()
        $rsErr.Dispose()
        $proc.Dispose()
    }
    if ($null -eq $code) { return 1 }
    return [int]$code
}

$ms = if ([string]::IsNullOrWhiteSpace($MediaSource)) { 'googleDrive' } else { $MediaSource }
if ($ms -eq 'local') { $ms = 'googleDrive' }

$stagingRoot = $ShareRoot
$usedLocalStagingRoot = $false
if ($ms -eq 'share') {
    if ([string]::IsNullOrWhiteSpace($stagingRoot) -and (Get-Command -Name Get-LwHqShareRoot -ErrorAction SilentlyContinue)) {
        $stagingRoot = Get-LwHqShareRoot
    }
    if ([string]::IsNullOrWhiteSpace($stagingRoot)) {
        Emit-StageDrive @{ event = 'error'; disk = -1; message = 'HQ share root not found for Image Ready share staging.' }
        exit 1
    }
} else {
    # googleDrive packages are written under local UUP (or an explicit ShareRoot that
    # already looks like staging). Drive for Desktop is not used.
    if (-not [string]::IsNullOrWhiteSpace($stagingRoot) -and (Get-Command -Name Test-LwLooksLikeStagingRoot -ErrorAction SilentlyContinue) -and
        (Test-LwLooksLikeStagingRoot -Path $stagingRoot)) {
        $usedLocalStagingRoot = $true
    } elseif ([string]::IsNullOrWhiteSpace($stagingRoot) -or -not (Test-Path -LiteralPath $stagingRoot)) {
        if (Get-Command -Name Get-LwDestageUupLayout -ErrorAction SilentlyContinue) {
            $stagingRoot = [string](Get-LwDestageUupLayout).Root
        }
    }
    if ([string]::IsNullOrWhiteSpace($stagingRoot) -or -not (Test-Path -LiteralPath $stagingRoot)) {
        Emit-StageDrive @{ event = 'error'; disk = -1; message = 'Staging root not found. Pass -ShareRoot to local UUP (e.g. C:\Repos\Windows_Installation\UUP\25h2).' }
        exit 1
    }
}

$destageLayout = Resolve-LwDestageMediaLayout -ShareRoot $stagingRoot -MediaSource $ms
if ([string]::IsNullOrWhiteSpace($destageLayout.PreSplitRoot) -or [string]::IsNullOrWhiteSpace($destageLayout.IsoRoot)) {
    Emit-StageDrive @{ event = 'error'; disk = -1; message = "Staging layout incomplete under '$stagingRoot' (need ISO\ and PreSplit\)." }
    exit 1
}

$wfUpper = $WorkflowType.ToUpper()
$winEdition = if ($WindowsEdition -match '^(?i)home$') { 'Home' } else { 'Pro' }

$isoItem = $null
$useSourceDir = $false
if (-not [string]::IsNullOrWhiteSpace($SourceDir)) {
    if (-not (Test-Path -LiteralPath $SourceDir)) {
        Emit-StageDrive @{ event = 'error'; disk = -1; message = "SourceDir not found: $SourceDir" }
        exit 1
    }
    $srcDirItem = Get-Item -LiteralPath $SourceDir
    if (-not $srcDirItem.PSIsContainer) {
        Emit-StageDrive @{ event = 'error'; disk = -1; message = "SourceDir is not a directory: $SourceDir" }
        exit 1
    }
    $srcRoot = $srcDirItem.FullName.TrimEnd('\') + '\'
    $srcWim = Join-Path $srcRoot 'sources\install.wim'
    $srcEsd = Join-Path $srcRoot 'sources\install.esd'
    if (-not (Test-Path -LiteralPath $srcWim) -and -not (Test-Path -LiteralPath $srcEsd)) {
        Emit-StageDrive @{ event = 'error'; disk = -1; message = "SourceDir '$($srcDirItem.FullName)' has no sources\install.wim or sources\install.esd" }
        exit 1
    }
    $isoItem = $srcDirItem
    $useSourceDir = $true
} elseif (-not [string]::IsNullOrWhiteSpace($IsoPath)) {
    if (-not (Test-Path -LiteralPath $IsoPath)) {
        Emit-StageDrive @{ event = 'error'; disk = -1; message = "IsoPath not found: $IsoPath" }
        exit 1
    }
    $isoItem = Get-Item -LiteralPath $IsoPath
} elseif (Get-Command -Name Find-LWWindowsIso -ErrorAction SilentlyContinue) {
    $isoItem = Find-LWWindowsIso -StagingRoot $destageLayout.StagingRoot -IsoRoot $destageLayout.IsoRoot -Arch $wfUpper -Edition $winEdition
}
if (-not $isoItem) {
    Emit-StageDrive @{ event = 'error'; disk = -1; message = "No matching $winEdition ISO for $wfUpper under '$($destageLayout.IsoRoot)'" }
    exit 1
}

# Preview only — Stage-PreSplitImage mints its own UTC stamp. Resolve the real
# set folder AFTER stage before exporting boot.wim into it.
$previewVersion = $null
if (-not $Force -and (Get-Command -Name Get-LWPreSplitCandidateDirs -ErrorAction SilentlyContinue) -and
    (Get-Command -Name Test-LWPreSplitSourceMatchesIso -ErrorAction SilentlyContinue)) {
    foreach ($cand in @(Get-LWPreSplitCandidateDirs -PreSplitRoot $destageLayout.PreSplitRoot -Arch $wfUpper -Edition $winEdition)) {
        $chk = Test-LWPreSplitSet -SetDir $cand
        if ($chk.Valid -and (Test-LWPreSplitSourceMatchesIso -Manifest $chk.Manifest -Iso $isoItem)) {
            $previewVersion = [string]$chk.Manifest.imageVersion
            if (-not $previewVersion) { $previewVersion = [string](Split-Path -Leaf $cand) }
            break
        }
    }
}
if (-not $previewVersion) {
    $previewVersion = Get-LWImageVersionId -Iso $isoItem -Edition $winEdition -StampUtc ([datetime]::UtcNow)
}

Emit-StageDrive @{
    event            = 'init'
    disk             = 0
    shareRoot        = $stagingRoot
    preSplitRoot     = $destageLayout.PreSplitRoot
    preSplitSetDir   = (Join-Path $destageLayout.PreSplitRoot $previewVersion)
    workflowType     = $WorkflowType
    windowsEdition   = $WindowsEdition
    producer         = 'Stage-GoogleDriveMedia'
    mediaSource      = $ms
    localStagingRoot = $usedLocalStagingRoot
    sourceDir        = $(if ($useSourceDir) { $isoItem.FullName } else { '' })
}

Emit-StageDrive @{ event = 'phase'; disk = 0; phase = 'stage-drive-presplit' }

$preArgs = @(
    '-WorkflowType', $WorkflowType,
    '-WindowsEdition', $WindowsEdition,
    '-ShareRoot', $stagingRoot,
    '-MediaSource', $ms
)
if ($AppResourcesPath) { $preArgs += '-AppResourcesPath', $AppResourcesPath }
if ($useSourceDir) { $preArgs += '-SourceDir', $isoItem.FullName }
elseif ($IsoPath) { $preArgs += '-IsoPath', $IsoPath }
if ($Force) { $preArgs += '-Force' }
if (-not [string]::IsNullOrWhiteSpace($ScratchRoot)) { $preArgs += '-ScratchRoot', $ScratchRoot }
if (-not [string]::IsNullOrWhiteSpace($ReleaseSlug)) { $preArgs += '-ReleaseSlug', $ReleaseSlug }

$preExit = Invoke-LwNestedPowerShellFile -ScriptPath $stagePs -Arguments $preArgs
if ($preExit -ne 0) {
    Emit-StageDrive @{ event = 'error'; disk = -1; message = "Pre-split staging failed (exit $preExit)" }
    exit $preExit
}

# Resolve the set Stage-PreSplitImage actually wrote (current.json / candidates).
$preSplitSetDir = $null
$imageVersion = $null
$skuKey = '{0}-{1}' -f $wfUpper, $winEdition
$currentJson = Join-Path $destageLayout.PreSplitRoot 'current.json'
if (Test-Path -LiteralPath $currentJson) {
    try {
        $curDoc = Get-Content -Raw -LiteralPath $currentJson | ConvertFrom-Json
        $leaf = $null
        if ($curDoc.PSObject.Properties[$skuKey]) {
            $entry = $curDoc.$skuKey
            if ($entry -is [string]) { $leaf = [string]$entry }
            elseif ($entry -and $entry.PSObject.Properties['imageVersion']) { $leaf = [string]$entry.imageVersion }
        } elseif ($curDoc.PSObject.Properties['skus'] -and $curDoc.skus.PSObject.Properties[$skuKey]) {
            $entry = $curDoc.skus.$skuKey
            if ($entry -and $entry.PSObject.Properties['imageVersion']) { $leaf = [string]$entry.imageVersion }
        }
        if ($leaf) {
            $cand = Join-Path $destageLayout.PreSplitRoot $leaf
            if (Test-Path -LiteralPath $cand) {
                $preSplitSetDir = $cand
                $imageVersion = $leaf
            }
        }
    } catch {}
}
if (-not $preSplitSetDir -and (Get-Command -Name Get-LWPreSplitCandidateDirs -ErrorAction SilentlyContinue)) {
    foreach ($cand in @(Get-LWPreSplitCandidateDirs -PreSplitRoot $destageLayout.PreSplitRoot -Arch $wfUpper -Edition $winEdition)) {
        $chk = Test-LWPreSplitSet -SetDir $cand
        if (-not $chk.Valid) { continue }
        if ($useSourceDir -and (Get-Command -Name Test-LWPreSplitSourceMatchesIso -ErrorAction SilentlyContinue)) {
            if (-not (Test-LWPreSplitSourceMatchesIso -Manifest $chk.Manifest -Iso $isoItem)) { continue }
        }
        $preSplitSetDir = $cand
        $imageVersion = [string]$chk.Manifest.imageVersion
        if (-not $imageVersion) { $imageVersion = [string](Split-Path -Leaf $cand) }
        break
    }
}
if (-not $preSplitSetDir) {
    Emit-StageDrive @{ event = 'error'; disk = -1; message = "Pre-split finished but no Image Ready set found under '$($destageLayout.PreSplitRoot)' for $skuKey" }
    exit 1
}

Emit-StageDrive @{
    event          = 'log'
    disk           = 0
    message        = ("Resolved Image Ready set for boot.wim export: " + $preSplitSetDir)
    preSplitSetDir = $preSplitSetDir
}

Emit-StageDrive @{ event = 'phase'; disk = 0; phase = 'stage-drive-bootwim' }

$bootArgs = @(
    '-WorkflowType', $WorkflowType,
    '-DiskNumbers', '0',
    '-WindowsEdition', $WindowsEdition,
    '-ShareRoot', $stagingRoot,
    '-MediaSource', $ms,
    '-ExportStagedBootWimSetDir', $preSplitSetDir
)
# Local UUP ShareRoot has no WinPE-OCs. Explicit Drive cache wins; else HQ / layout.
$wpeOcForExport = ''
if (-not [string]::IsNullOrWhiteSpace($WpeOcRoot)) {
    $wpeOcForExport = $WpeOcRoot
}
if ([string]::IsNullOrWhiteSpace($wpeOcForExport) -and $destageLayout -and $destageLayout.PSObject.Properties['WpeOcRoot'] -and $destageLayout.WpeOcRoot) {
    $wpeOcForExport = [string]$destageLayout.WpeOcRoot
}
if ([string]::IsNullOrWhiteSpace($wpeOcForExport) -and (Get-Command -Name Resolve-LwWpeOcRoot -ErrorAction SilentlyContinue)) {
    $wpeOcForExport = [string](Resolve-LwWpeOcRoot -ShareRoot (Get-LwHqShareRoot) -LocalOcRoot '')
}
if (-not [string]::IsNullOrWhiteSpace($wpeOcForExport)) {
    $bootArgs += '-WpeOcRoot', $wpeOcForExport
}
$appRes = $AppResourcesPath
if ([string]::IsNullOrWhiteSpace($appRes)) {
    # Destage: src\ (parent of powershell\). Packaged: pass -AppResourcesPath from main.
    $appRes = [string](Split-Path -Parent $here)
}
if (-not [string]::IsNullOrWhiteSpace($appRes)) {
    $bootArgs += '-AppResourcesPath', $appRes
}
if ($useSourceDir) { $bootArgs += '-StagingIsoPath', $isoItem.FullName }
elseif ($IsoPath) { $bootArgs += '-StagingIsoPath', $IsoPath }
else { $bootArgs += '-StagingIsoPath', $isoItem.FullName }

$bootExit = Invoke-LwNestedPowerShellFile -ScriptPath $buildPs -Arguments $bootArgs
if ($bootExit -ne 0) {
    Emit-StageDrive @{ event = 'error'; disk = -1; message = "boot.wim export failed (exit $bootExit)" }
    exit $bootExit
}

$bootWimOut = Join-Path $preSplitSetDir 'sources\boot.wim'
$swmHit = @(Get-ChildItem -LiteralPath (Join-Path $preSplitSetDir 'sources') -Filter 'install*.swm' -File -ErrorAction SilentlyContinue)
if (-not (Test-Path -LiteralPath $bootWimOut) -or $swmHit.Count -lt 1) {
    Emit-StageDrive @{
        event   = 'error'
        disk    = -1
        message = "Image Ready package incomplete at $preSplitSetDir (need sources\boot.wim and install*.swm)"
    }
    exit 1
}
if (-not (Get-Command -Name Test-LwPreSplitBootInjected -ErrorAction SilentlyContinue) -or
    -not (Test-LwPreSplitBootInjected -SetDir $preSplitSetDir)) {
    Emit-StageDrive @{
        event   = 'error'
        disk    = -1
        message = "Image Ready package at $preSplitSetDir missing sources\boot.wim.lw-injected after boot.wim export. USB Rebuild would re-run DISM; refusing incomplete stage."
    }
    exit 1
}

$doneWhere = if ($ms -eq 'share') {
    'HQ share PreSplit (Image Ready package)'
} elseif ($usedLocalStagingRoot) {
    'local PreSplit (Image Ready package)'
} else {
    'Drive PreSplit'
}
Emit-StageDrive @{
    event          = 'done'
    disk           = 0
    success        = $true
    preSplitSetDir = $preSplitSetDir
    imageVersion   = $imageVersion
    message        = "Image Ready staging complete ($doneWhere set $imageVersion)"
}
exit 0
