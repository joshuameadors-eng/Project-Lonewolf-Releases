# FirstBase splash screen controller (view-model helpers for Show-UpdateProgress).
# Owns Seal/eject copy and Image/Payload marker formatting. The WPF splash remains the view.

function Test-FbSplashSealEjectPhase {
    param([string]$Phase = '')
    $p = if ([string]::IsNullOrWhiteSpace($Phase)) { '' } else { $Phase.Trim() }
    return [bool]($p -match '(?i)^(Sealing|sealing|gate-fail-restart)$')
}

function Get-FbSplashSealEjectCopy {
    param(
        [string]$Phase = 'Sealing',
        [string]$Message = ''
    )
    $copy = [pscustomobject]@{
        Eyebrow = 'SEAL'
        Title   = 'Sealing'
        Detail  = 'You can leave this device. Windows setup opens next.'
        Status  = 'Sealing'
    }
    $msg = [string]$Message
    if ($msg -match '(?i)firmware|uefi|/fw') {
        $copy.Detail = 'You can leave this device. Firmware setup opens next.'
    } elseif ($msg -match '(?i)sysprep|oobe|windows setup') {
        $copy.Detail = 'You can leave this device. Windows setup opens next.'
    }
    if ($Phase -match '(?i)^gate-fail-restart$') {
        $copy.Eyebrow = 'SEAL'
        $copy.Title = 'Sealing'
        $copy.Detail = 'You can leave this device. Windows setup opens next.'
    }
    return $copy
}

function Format-FbSplashIdentityMarker {
    param(
        $Identity = $null,
        [string]$FallbackPayload = '',
        [string]$FallbackImageDate = ''
    )
    $imgDate = ''
    $payVer = ''
    if ($Identity) {
        try { $imgDate = [string]$Identity.ImageBuildDate } catch { $imgDate = '' }
        try { $payVer = [string]$Identity.Script } catch { $payVer = '' }
        if ([string]::IsNullOrWhiteSpace($imgDate)) {
            try {
                $iv = [string]$Identity.ImageVersion
                if ($iv -and (Get-Command -Name Get-FbImageVersionStampYmd -ErrorAction SilentlyContinue)) {
                    $imgDate = [string](Get-FbImageVersionStampYmd -ImageVersion $iv)
                } elseif ($iv -match '(\d{8})T\d{6}Z$') {
                    $d = $Matches[1]
                    $imgDate = ('{0}-{1}-{2}' -f $d.Substring(0, 4), $d.Substring(4, 2), $d.Substring(6, 2))
                }
            } catch { $imgDate = '' }
        }
    }
    if ([string]::IsNullOrWhiteSpace($imgDate) -and -not [string]::IsNullOrWhiteSpace($FallbackImageDate)) {
        $imgDate = [string]$FallbackImageDate
    }
    if ([string]::IsNullOrWhiteSpace($payVer) -and -not [string]::IsNullOrWhiteSpace($FallbackPayload)) {
        $payVer = [string]$FallbackPayload
    }
    $imgDate = if ($imgDate) { $imgDate.Trim() } else { '' }
    $payVer = if ($payVer) { $payVer.Trim() } else { '' }
    [pscustomobject]@{
        ImageDate       = $imgDate
        PayloadVersion  = $payVer
        HasContent      = [bool]((-not [string]::IsNullOrWhiteSpace($imgDate)) -or (-not [string]::IsNullOrWhiteSpace($payVer)))
        ImageLine       = $(if ($imgDate) { ('IMAGE  {0}' -f $imgDate) } else { '' })
        PayloadLine     = $(if ($payVer) { ('PAYLOAD  {0}' -f $payVer) } else { '' })
    }
}
