<#
    FirstBaseBuildIdentity.ps1  (Project LoneWolf)

    Single source of truth for "is this a dev build?" and the version numbers
    that go beside that answer. Dot-sourced by every surface that shows a DEV
    marker: the WinPE banner and deploy screen (destage = red chrome, no DEV tag), the on-device updates splash,
    the handoff splash, and the fb-im technician tool.

    WHY THIS FILE EXISTS
    The same question used to be answered four different ways. Three of them
    read the build stamp; the fourth also treated $FirstBaseBuildStatus from
    FirstBaseVersion.ps1 as a dev signal. That variable is a checked-in
    constant - it cannot know how a given stick was built - so every release
    build inherited whatever value happened to be committed and wrongly showed
    a DEV marker. Build status is a property of the BUILD, so it may only come
    from artifacts the builder stamps per build.

    THE TWO AUTHORITATIVE SIGNALS (in order)
      1. LW_VERSION.json  - written by both builders on every build. npm start
         destage stamps destage=true and channel=destage (plus legacy
         devBuild). Packaged LoneWolf Launcher Dev and production do not.
      2. .dev-build       - a key=value marker the builders write ONLY when
         destaging from npm start (-DevBuild). Present at <root>\.dev-build on
         a device (staged by TechInstall) and <root>\WUPayload\.dev-build on a
         stick.

    RELEASE-SAFE BY DEFAULT: absent or unreadable signals mean release. A destage
    stick missing its pill is cosmetic; a release device claiming DEV is the
    bug this file exists to prevent. Channel "dev" (packaged Launcher Dev) is
    NOT a destage signal.

    Must stay usable in the WinPE PowerShell 5.1 restricted runspace: no
    classes, no modules, no external calls, and it never throws.
#>

function Test-FbJsonTruthy {
    param($Value)
    if ($null -eq $Value) { return $false }
    if ($Value -eq $true -or $Value -eq 1) { return $true }
    $s = [string]$Value
    if ([string]::IsNullOrWhiteSpace($s)) { return $false }
    return ($s -match '^(true|1|yes|destage)$')
}

function Test-FbStampIsDestage {
    param($Json)
    if (-not $Json) { return $false }
    try {
        if ($Json.PSObject.Properties['destage'] -and (Test-FbJsonTruthy $Json.destage)) { return $true }
    } catch {}
    try {
        if ($Json.PSObject.Properties['channel'] -and [string]$Json.channel -eq 'destage') { return $true }
    } catch {}
    return $false
}

function Test-FbStampSkipWu {
    # destageSkipWu is destage-only (npm start:updatesfinished). Never honor it
    # on packaged Destage / production stamps.
    param($Json)
    if (-not (Test-FbStampIsDestage $Json)) { return $false }
    try {
        if ($Json.PSObject.Properties['destageSkipWu'] -and (Test-FbJsonTruthy $Json.destageSkipWu)) { return $true }
    } catch {}
    return $false
}

function Test-FbStampIsDev {
    param($Json)
    if (Test-FbStampIsDestage $Json) { return $true }
    try {
        if ($Json.PSObject.Properties['devBuild'] -and (Test-FbJsonTruthy $Json.devBuild)) { return $true }
    } catch {}
    return $false
}

function Get-FbImageVersionStampYmd {
    param([string] $ImageVersion)
    if ([string]::IsNullOrWhiteSpace($ImageVersion)) { return '' }
    if ([string]$ImageVersion -match '(\d{8})T\d{6}Z$') {
        $d = $Matches[1]
        return ('{0}-{1}-{2}' -f $d.Substring(0, 4), $d.Substring(4, 2), $d.Substring(6, 2))
    }
    return ''
}

function Compare-FbImageBuildDateYmd {
    param(
        [string] $Left = '',
        [string] $Right = ''
    )
    $l = ''
    $r = ''
    if ($Left -match '^(\d{4}-\d{2}-\d{2})') { $l = $Matches[1] }
    if ($Right -match '^(\d{4}-\d{2}-\d{2})') { $r = $Matches[1] }
    if (-not $l -and -not $r) { return 0 }
    if (-not $l) { return -1 }
    if (-not $r) { return 1 }
    try {
        $ld = [datetime]::ParseExact($l, 'yyyy-MM-dd', $null)
        $rd = [datetime]::ParseExact($r, 'yyyy-MM-dd', $null)
        return [Math]::Sign(($ld - $rd).TotalDays)
    } catch { return [string]::CompareOrdinal($l, $r) }
}

function Resolve-FbCanonicalImageBuildDateYmd {
    param(
        [string] $ExplicitBuildDate = '',
        [string] $ImageVersion = '',
        [string] $UpdatedUtc = ''
    )
    $explicitYmd = ''
    if ($ExplicitBuildDate -match '^(\d{4}-\d{2}-\d{2})') { $explicitYmd = $Matches[1] }
    $stampYmd = Get-FbImageVersionStampYmd -ImageVersion $ImageVersion
    $updYmd = ''
    if (-not [string]::IsNullOrWhiteSpace($UpdatedUtc)) {
        if ($UpdatedUtc -match '^(\d{4}-\d{2}-\d{2})') { $updYmd = $Matches[1] }
        else {
            try {
                $dt = [datetime]::Parse([string]$UpdatedUtc, $null, [System.Globalization.DateTimeStyles]::RoundtripKind)
                $updYmd = $dt.ToUniversalTime().ToString('yyyy-MM-dd')
            } catch {}
        }
    }
    if ($stampYmd -and $updYmd) {
        try {
            $stampDay = [datetime]::ParseExact($stampYmd, 'yyyy-MM-dd', $null)
            $updDay = [datetime]::ParseExact($updYmd, 'yyyy-MM-dd', $null)
            if ($stampDay -lt $updDay.AddDays(-2)) { $stampYmd = $updYmd }
        } catch {}
    }
    if ($explicitYmd -and $stampYmd) {
        if ((Compare-FbImageBuildDateYmd -Left $stampYmd -Right $explicitYmd) -gt 0) { return $stampYmd }
        return $explicitYmd
    }
    if ($explicitYmd) { return $explicitYmd }
    if ($stampYmd) { return $stampYmd }
    if ($updYmd) { return $updYmd }
    return ''
}

function Get-FbDeployIdentityProbeRoots {
    param([string] $ScriptRoot)
    $ordered = New-Object System.Collections.Generic.List[string]
    if ([string]::IsNullOrWhiteSpace($ScriptRoot)) { return @() }
    $deploy = ([string]$ScriptRoot).TrimEnd('\')
    $payload = ''
    try { $payload = [string](Split-Path -Path $deploy -Parent) } catch {}
    $payload = $payload.TrimEnd('\')
    $vol = ''
    if ($payload) {
        try { $vol = [string](Split-Path -Path $payload -Parent) } catch {}
        $vol = $vol.TrimEnd('\')
    }
    $add = {
        param($p)
        if ([string]::IsNullOrWhiteSpace($p)) { return }
        $p = ([string]$p).TrimEnd('\')
        if ($p -match '^X:\\?$' -and $deploy -notmatch '^X:\\') { return }
        foreach ($existing in $ordered) {
            if ($existing -eq $p) { return }
        }
        [void]$ordered.Add($p)
    }
    $insertFirst = {
        param($p)
        if ([string]::IsNullOrWhiteSpace($p)) { return }
        $p = ([string]$p).TrimEnd('\')
        if ($p -match '^X:\\?$' -and $deploy -notmatch '^X:\\') { return }
        for ($i = 0; $i -lt $ordered.Count; $i++) {
            if ($ordered[$i] -eq $p) { return }
        }
        [void]$ordered.Insert(0, $p)
    }
    if ($payload -match '(?i)\\FirstBase$') {
        & $insertFirst $payload
        if ($vol) { & $add $vol }
    } else {
        if ($payload) {
            & $add $payload
            $nested = Join-Path $payload 'FirstBase'
            if (Test-Path -LiteralPath (Join-Path $nested 'LW_VERSION.json')) {
                & $insertFirst $nested
            } elseif (Test-Path -LiteralPath (Join-Path $nested 'WUPayload')) {
                & $insertFirst $nested
            }
        }
        if ($vol -and $vol -ne $payload) { & $add $vol }
    }
    return $ordered.ToArray()
}

function Get-FbLwVersionStampPathCandidates {
    param([string[]] $Roots)
    $paths = New-Object System.Collections.Generic.List[string]
    foreach ($root in @($Roots)) {
        if ([string]::IsNullOrWhiteSpace($root)) { continue }
        $root = ([string]$root).TrimEnd('\')
        foreach ($rel in @('FirstBase\LW_VERSION.json', 'LW_VERSION.json')) {
            $p = Join-Path $root $rel
            if (-not (Test-Path -LiteralPath $p)) { continue }
            $dup = $false
            foreach ($existing in $paths) {
                if ($existing -eq $p) { $dup = $true; break }
            }
            if (-not $dup) { [void]$paths.Add($p) }
        }
    }
    return $paths.ToArray()
}

function Merge-FbIdentityFromInstallManifest {
    param(
        $Info,
        [string[]] $VolRoots
    )
    if (-not $Info) { return }
    $bestDate = [string]$Info.ImageBuildDate
    if ($bestDate -match '^(\d{4}-\d{2}-\d{2})') { $bestDate = $Matches[1] } else { $bestDate = '' }
    $bestIv = [string]$Info.ImageVersion
    $bestEd = [string]$Info.WindowsEdition
    # Destage moves the set manifest off the volume root into FirstBase\.
    # A copy may also sit beside install*.swm under sources\. Read every
    # location; the newest canonical date wins over a stale LW_VERSION imageBuildDate.
    $manifestRels = @(
        'FirstBase\presplit-manifest.json',
        'presplit-manifest.json',
        'sources\presplit-manifest.json'
    )
    foreach ($root in @($VolRoots)) {
        if ([string]::IsNullOrWhiteSpace($root)) { continue }
        $root = ([string]$root).TrimEnd('\')
        foreach ($rel in $manifestRels) {
        $manPath = Join-Path $root $rel
        if (-not (Test-Path -LiteralPath $manPath)) { continue }
        try {
            $mj = Get-Content -LiteralPath $manPath -Raw -ErrorAction Stop | ConvertFrom-Json -ErrorAction Stop
        } catch { continue }
        $iv = ''
        $ed = ''
        $upd = ''
        try {
            if ($mj.PSObject.Properties['imageVersion'] -and $mj.imageVersion) { $iv = [string]$mj.imageVersion }
        } catch {}
        try {
            if ($mj.PSObject.Properties['windowsEdition'] -and $mj.windowsEdition) { $ed = [string]$mj.windowsEdition }
            elseif ($mj.PSObject.Properties['edition'] -and $mj.edition) { $ed = [string]$mj.edition }
        } catch {}
        try {
            if ($mj.PSObject.Properties['updatedUtc'] -and $mj.updatedUtc) { $upd = [string]$mj.updatedUtc }
            elseif ($mj.PSObject.Properties['imageBuildDate'] -and $mj.imageBuildDate) { $upd = [string]$mj.imageBuildDate }
        } catch {}
        $explicit = ''
        try {
            if ($mj.PSObject.Properties['imageBuildDate'] -and $mj.imageBuildDate) { $explicit = [string]$mj.imageBuildDate }
        } catch {}
        $candDate = Resolve-FbCanonicalImageBuildDateYmd -ExplicitBuildDate $explicit -ImageVersion $iv -UpdatedUtc $upd
        if (-not $candDate) { continue }
        if ((Compare-FbImageBuildDateYmd -Left $candDate -Right $bestDate) -gt 0) {
            $bestDate = $candDate
            if ($iv) { $bestIv = $iv }
            if ($ed) { $bestEd = $ed }
        } elseif (-not $bestDate) {
            $bestDate = $candDate
            if ($iv) { $bestIv = $iv }
            if ($ed) { $bestEd = $ed }
        }
        }
    }
    if ($bestDate) { $Info.ImageBuildDate = $bestDate }
    if ($bestIv) { $Info.ImageVersion = $bestIv }
    if ($bestEd) { $Info.WindowsEdition = $bestEd }
}

function Get-FbIdentityProp {
    param(
        $Identity,
        [string] $Name
    )
    if ($null -eq $Identity) { return '' }
    try {
        if ($Identity -is [System.Collections.IDictionary]) {
            if ($Identity.Contains($Name)) { return [string]$Identity[$Name] }
        }
        $prop = $Identity.PSObject.Properties[$Name]
        if ($prop) { return [string]$prop.Value }
    } catch {}
    return ''
}

function Format-FbWindowsImageBadge {
    param($Identity)
    if (-not $Identity) { return '' }
    $ed = Get-FbIdentityProp -Identity $Identity -Name 'WindowsEdition'
    $iv = Get-FbIdentityProp -Identity $Identity -Name 'ImageVersion'
    $explicit = Get-FbIdentityProp -Identity $Identity -Name 'ImageBuildDate'
    $ymd = Resolve-FbCanonicalImageBuildDateYmd -ExplicitBuildDate $explicit -ImageVersion $iv
    if (-not $ymd) { $ymd = Get-FbImageVersionStampYmd -ImageVersion $iv }
    $parts = @()
    if ($ed) { $parts += $ed }
    if ($ymd) { $parts += $ymd }
    if ($parts.Count -gt 0) { return ($parts -join ' | ') }
    return ''
}

function Get-FbBuildIdentity {
    <#
        -PayloadRoot : one or more directories to probe, most authoritative
                       first. Callers pass whatever they know:
                         WinPE banner / deploy UI - parent of Deploy\, then the volume root
                         on-device splashes       - C:\Windows\Setup\FirstBase
                         fb-im                    - stick payload root, then the device root
    #>
    param([string[]] $PayloadRoot)

    $info = [ordered]@{
        Dev           = $false
        Destage       = $false
        DestageSkipWu = $false
        Channel       = ''
        Launcher      = ''
        Script        = ''
        ShareLauncher = ''
        ShareScript   = ''
        ImageBuildDate = ''
        ImageVersion   = ''
        InstallLcuKb   = ''
        OsBuild        = ''
        WindowsEdition = ''
        Source        = ''   # which signal decided Dev; '' when none was found
    }

    $roots = @()
    foreach ($r in @($PayloadRoot)) {
        if ([string]::IsNullOrWhiteSpace($r)) { continue }
        $roots += ([string]$r).TrimEnd('\')
    }
    if ($roots.Count -eq 0) { return $info }

    # --- Signal 1: LW_VERSION.json -------------------------------------------
    # Probe FirstBase\LW_VERSION.json and volume-root stamps on every root.
    # Dev/script fields come from the first readable stamp; image fields prefer
    # the newest canonical build day so a legacy root stamp cannot mask a
    # December stick when imageVersion already carries a newer folder stamp.
    $stampPaths = Get-FbLwVersionStampPathCandidates -Roots $roots
    $stampApplied = $false
    $bestImageDate = ''
    $bestImageVersion = ''
    $bestWindowsEdition = ''
    foreach ($stamp in $stampPaths) {
        try {
            $j = Get-Content -LiteralPath $stamp -Raw -ErrorAction Stop | ConvertFrom-Json
        } catch { continue }

        if (-not $stampApplied) {
            $isDestage = Test-FbStampIsDestage $j
            if ($isDestage) {
                $info.Destage = $true
                $info.Channel = 'destage'
                if (Test-FbStampSkipWu $j) { $info.DestageSkipWu = $true }
            } elseif ($j.PSObject.Properties['channel'] -and $j.channel) {
                $info.Channel = [string]$j.channel
            }
            if (Test-FbStampIsDev $j) {
                $info.Dev = $true
                $info.Source = 'LW_VERSION.json'
            }
            $lvProp = $j.PSObject.Properties['launcherVersion']
            if ($lvProp -and $lvProp.Value) { $info.Launcher = [string]$lvProp.Value }
            $pvProp = $j.PSObject.Properties['payloadVersion']
            $svProp = $j.PSObject.Properties['scriptVersion']
            $vProp = $j.PSObject.Properties['version']
            if ($pvProp -and $pvProp.Value) { $info.Script = [string]$pvProp.Value }
            elseif ($svProp -and $svProp.Value) { $info.Script = [string]$svProp.Value }
            elseif ($vProp -and $vProp.Value) { $info.Script = [string]$vProp.Value }
            $slProp = $j.PSObject.Properties['shareLauncherVersion']
            $ssProp = $j.PSObject.Properties['shareScriptVersion']
            if ($slProp -and $slProp.Value) { $info.ShareLauncher = [string]$slProp.Value }
            if ($ssProp -and $ssProp.Value) { $info.ShareScript = [string]$ssProp.Value }
            try {
                if ($j.PSObject.Properties['installLcuKb'] -and $j.installLcuKb) {
                    $info.InstallLcuKb = [string]$j.installLcuKb
                }
            } catch {}
            try {
                if ($j.PSObject.Properties['osBuild'] -and $j.osBuild) {
                    $info.OsBuild = [string]$j.osBuild
                }
            } catch {}
            $stampApplied = $true
        }

        $iv = ''
        $ed = ''
        $explicit = ''
        try {
            if ($j.PSObject.Properties['imageVersion'] -and $j.imageVersion) { $iv = [string]$j.imageVersion }
        } catch {}
        try {
            if ($j.PSObject.Properties['windowsEdition'] -and $j.windowsEdition) { $ed = [string]$j.windowsEdition }
            elseif ($j.PSObject.Properties['edition'] -and $j.edition) { $ed = [string]$j.edition }
        } catch {}
        foreach ($dateKey in @('imageBuildDate', 'buildDate', 'wimBuildDate')) {
            try {
                $dp = $j.PSObject.Properties[$dateKey]
                if ($dp -and $dp.Value) {
                    $explicit = [string]$dp.Value
                    break
                }
            } catch {}
        }
        $candDate = Resolve-FbCanonicalImageBuildDateYmd -ExplicitBuildDate $explicit -ImageVersion $iv
        if (-not $candDate) { continue }
        if ((Compare-FbImageBuildDateYmd -Left $candDate -Right $bestImageDate) -gt 0) {
            $bestImageDate = $candDate
            if ($iv) { $bestImageVersion = $iv }
            if ($ed) { $bestWindowsEdition = $ed }
        } elseif (-not $bestImageDate) {
            $bestImageDate = $candDate
            if ($iv) { $bestImageVersion = $iv }
            if ($ed) { $bestWindowsEdition = $ed }
        }
    }
    if ($bestImageDate) { $info.ImageBuildDate = $bestImageDate }
    if ($bestImageVersion) { $info.ImageVersion = $bestImageVersion }
    if ($bestWindowsEdition) { $info.WindowsEdition = $bestWindowsEdition }
    if ([string]::IsNullOrWhiteSpace($info.ImageBuildDate) -and $info.ImageVersion) {
        $info.ImageBuildDate = Get-FbImageVersionStampYmd -ImageVersion ([string]$info.ImageVersion)
    }
    Merge-FbIdentityFromInstallManifest -Info $info -VolRoots $roots

    # --- Signal 2: .dev-build marker -----------------------------------------
    # Only dev builds carry it, so its mere presence is the answer. Checked even
    # when a stamp was found, because a WIN-INSTALL stick can ship the marker
    # without a devBuild flag in the stamp.
    if (-not $info.Dev) {
        foreach ($root in $roots) {
            foreach ($rel in @('.dev-build', 'WUPayload\.dev-build')) {
                $marker = Join-Path $root $rel
                if (-not (Test-Path -LiteralPath $marker)) { continue }
                $info.Dev = $true
                $info.Destage = $true
                if (-not $info.Channel) { $info.Channel = 'destage' }
                $info.Source = $rel
                # The marker also carries versions, useful when no stamp was found.
                if (-not $info.Launcher -or -not $info.Script) {
                    try {
                        foreach ($line in (Get-Content -LiteralPath $marker -ErrorAction Stop)) {
                            $kv = ([string]$line).Split('=', 2)
                            if ($kv.Count -ne 2) { continue }
                            switch ($kv[0].Trim()) {
                                'launcherVersion'      { if (-not $info.Launcher)      { $info.Launcher      = $kv[1].Trim() } }
                                'payloadVersion'       { if (-not $info.Script)        { $info.Script        = $kv[1].Trim() } }
                                'scriptVersion'        { if (-not $info.Script)        { $info.Script        = $kv[1].Trim() } }
                                'shareLauncherVersion' { if (-not $info.ShareLauncher) { $info.ShareLauncher = $kv[1].Trim() } }
                                'shareScriptVersion'   { if (-not $info.ShareScript)   { $info.ShareScript   = $kv[1].Trim() } }
                                'channel'              { if (-not $info.Channel)       { $info.Channel       = $kv[1].Trim() } }
                                'destageSkipWu'        {
                                    if ((Test-FbJsonTruthy $kv[1].Trim()) -and $info.Destage) {
                                        $info.DestageSkipWu = $true
                                    }
                                }
                            }
                        }
                    } catch {}
                }
                break
            }
            if ($info.Dev) { break }
        }
    }

    # pscustomobject so callers can use .PSObject.Properties / note-property
    # access. OrderedDictionary keys are NOT exposed as PSObject properties —
    # that left the WinPE "Windows image" badge stuck on "—".
    return [pscustomobject]$info
}

function Get-FbBuildIdentityForScript {
    <#
        Convenience wrapper for the common case: resolve identity relative to a
        script's own location. -ScriptRoot is the caller's $PSScriptRoot.

        -Layout Deploy : the caller lives in <payload>\Deploy\, so the payload
                         root is its parent and the volume root its grandparent
                         (a legacy flat stick collapses those two).
        -Layout Payload: the caller lives in the payload root itself - the
                         device's C:\Windows\Setup\FirstBase, or WUPayload\ on a
                         stick.
    #>
    param(
        [string] $ScriptRoot,
        [ValidateSet('Deploy', 'Payload')]
        [string] $Layout = 'Payload'
    )

    if ([string]::IsNullOrWhiteSpace($ScriptRoot)) { return (Get-FbBuildIdentity -PayloadRoot @()) }

    if ($Layout -eq 'Deploy') {
        $roots = Get-FbDeployIdentityProbeRoots -ScriptRoot $ScriptRoot
        return (Get-FbBuildIdentity -PayloadRoot $roots)
    }

    $roots = @(([string]$ScriptRoot).TrimEnd('\'))
    try {
        $parent = Split-Path -Path $ScriptRoot -Parent
        if ($parent) { $roots += ([string]$parent).TrimEnd('\') }
    } catch {}

    return (Get-FbBuildIdentity -PayloadRoot $roots)
}

$script:FbSuperLogEnabled = $null
$script:FbSuperLogPath = $null

function Test-FbSuperLogEnabled {
    if ($null -ne $script:FbSuperLogEnabled) { return [bool]$script:FbSuperLogEnabled }
    $enabled = $false
    try {
        # Authoritative gate: LW_VERSION.json must stamp destage/channel=destage.
        # A stale .dev-build alone must not arm SuperLog on a release stick.
        $lwCandidates = New-Object System.Collections.Generic.List[string]
        if ($PSScriptRoot) {
            [void]$lwCandidates.Add((Join-Path $PSScriptRoot 'LW_VERSION.json'))
            try {
                $parent = Split-Path -Path $PSScriptRoot -Parent
                if ($parent) { [void]$lwCandidates.Add((Join-Path $parent 'LW_VERSION.json')) }
            } catch {}
        }
        [void]$lwCandidates.Add('C:\Windows\Setup\FirstBase\LW_VERSION.json')
        $sawLw = $false
        foreach ($lw in @($lwCandidates)) {
            if ([string]::IsNullOrWhiteSpace($lw) -or -not (Test-Path -LiteralPath $lw)) { continue }
            $sawLw = $true
            try {
                $j = Get-Content -LiteralPath $lw -Raw -ErrorAction Stop | ConvertFrom-Json
                if (Test-FbStampIsDestage $j) { $enabled = $true }
                else { $enabled = $false }
                break
            } catch {
                $enabled = $false
            }
        }
        if (-not $sawLw) {
            # No stamp file: only arm when a destage .dev-build marker is present.
            foreach ($marker in @(
                    'C:\Windows\Setup\FirstBase\.dev-build',
                    'C:\Windows\Setup\FirstBase\WUPayload\.dev-build'
                )) {
                if (-not (Test-Path -LiteralPath $marker)) { continue }
                try {
                    $body = Get-Content -LiteralPath $marker -Raw -ErrorAction Stop
                    if ($body -match '(?im)^\s*destage\s*=\s*(1|true|yes)\s*$' -or $body -match '(?im)^\s*channel\s*=\s*destage\s*$') {
                        $enabled = $true
                    }
                } catch {}
                break
            }
        }
    } catch {
        $enabled = $false
    }
    $script:FbSuperLogEnabled = $enabled
    return [bool]$enabled
}

function Write-FbSuperLog {
    param(
        [string]$Message = '',
        [string]$Category = 'general',
        [hashtable]$Data = $null,
        [string]$Level = 'INFO'
    )
    try {
        if (-not (Test-FbSuperLogEnabled)) { return }
        $dir = 'C:\Windows\Setup\FirstBase\Logs\Super'
        if (-not (Test-Path -LiteralPath $dir)) {
            New-Item -ItemType Directory -Path $dir -Force -ErrorAction SilentlyContinue | Out-Null
        }
        $rid = ''
        try { if ($script:FbRunId) { $rid = [string]$script:FbRunId } } catch {}
        if ([string]::IsNullOrWhiteSpace($script:FbSuperLogPath)) {
            $safe = ($rid -replace '[^\w\-]', '_')
            if ([string]::IsNullOrWhiteSpace($safe)) { $safe = ('p{0}' -f $PID) }
            $script:FbSuperLogPath = Join-Path $dir ('super-{0}.jsonl' -f $safe)
        }
        $rec = [ordered]@{
            ts       = [DateTimeOffset]::Now.ToString('o')
            level    = $Level
            category = $Category
            runId    = $(if ([string]::IsNullOrWhiteSpace($rid)) { 'unset' } else { $rid })
            pid      = $PID
            message  = $Message
        }
        if ($Data -and $Data.Count -gt 0) {
            $dataObj = [ordered]@{}
            foreach ($k in @($Data.Keys)) {
                $dataObj[[string]$k] = $Data[$k]
            }
            $rec['data'] = [pscustomobject]$dataObj
        }
        $json = ($rec | ConvertTo-Json -Compress -Depth 6)
        [System.IO.File]::AppendAllText($script:FbSuperLogPath, ($json + [Environment]::NewLine), [System.Text.UTF8Encoding]::new($false))
    } catch {}
}

function Clear-FbSuperLogs {
    $removed = 0
    $superDir = 'C:\Windows\Setup\FirstBase\Logs\Super'
    if (Test-Path -LiteralPath $superDir) {
        Get-ChildItem -LiteralPath $superDir -Force -File -ErrorAction SilentlyContinue | ForEach-Object {
            try {
                Remove-Item -LiteralPath $_.FullName -Force -ErrorAction Stop
                $removed++
            } catch {}
        }
    }
    $logDir = 'C:\Windows\Setup\FirstBase\Logs'
    if (Test-Path -LiteralPath $logDir) {
        Get-ChildItem -LiteralPath $logDir -File -ErrorAction SilentlyContinue | Where-Object {
            $_.Name -like 'super-*.log' -or $_.Name -like 'super-*.jsonl'
        } | ForEach-Object {
            try {
                Remove-Item -LiteralPath $_.FullName -Force -ErrorAction Stop
                $removed++
            } catch {}
        }
    }
    return $removed
}
