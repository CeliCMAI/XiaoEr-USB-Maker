# Builds 'XiaoEr USB-Maker.exe' from XiaoErUSBMaker.ps1  -  Power by NEKOFLY
# (run Build.bat instead of this file)
$ErrorActionPreference = 'Stop'
Set-Location $PSScriptRoot
$exe = Join-Path $PSScriptRoot 'XiaoEr USB-Maker.exe'

function Invoke-Build([hashtable]$opts, [switch]$ShowDetails) {
    if (Test-Path $exe) { Remove-Item $exe -Force }
    try {
        if ($ShowDetails) { Invoke-ps2exe @opts -Verbose 4>&1 | ForEach-Object { Write-Host $_ -ForegroundColor DarkGray } }
        else { Invoke-ps2exe @opts -ErrorAction SilentlyContinue | Out-Null }
    } catch {
        Write-Host $_.Exception.Message -ForegroundColor DarkYellow
    }
    return (Test-Path $exe)
}

try {
    if (-not (Test-Path '.\XiaoErUSBMaker.ps1')) { throw 'XiaoErUSBMaker.ps1 must be in the same folder as Build.bat.' }

    # ---- get the PS2EXE tool (first time only, needs internet)
    if (-not (Get-Module -ListAvailable -Name ps2exe)) {
        Write-Host 'Installing the PS2EXE tool (first time only, needs internet)...' -ForegroundColor Cyan
        [Net.ServicePointManager]::SecurityProtocol = [Net.SecurityProtocolType]::Tls12
        if (-not (Get-PackageProvider -ListAvailable -Name NuGet -ErrorAction SilentlyContinue)) {
            Install-PackageProvider -Name NuGet -MinimumVersion 2.8.5.201 -Scope CurrentUser -Force | Out-Null
        }
        Install-Module -Name ps2exe -Scope CurrentUser -Force -AllowClobber
    }
    Import-Module ps2exe

    $opts = @{
        inputFile    = (Join-Path $PSScriptRoot 'XiaoErUSBMaker.ps1')
        outputFile   = $exe
        noConsole    = $true
        requireAdmin = $false
        STA          = $true
        title        = 'XiaoEr USB-Maker'
        description  = 'XiaoEr USB-Maker'
        product      = 'XiaoEr USB-Maker'
        company      = 'NEKOFLY'
        copyright    = 'Power by NEKOFLY'
        version      = '2.4.1.0'
    }
    $icon = Join-Path $PSScriptRoot 'icon.ico'
    if (Test-Path $icon) { $opts.iconFile = $icon }

    Write-Host 'Building XiaoEr USB-Maker.exe...' -ForegroundColor Cyan
    $ok = Invoke-Build $opts

    if (-not $ok -and $opts.ContainsKey('iconFile')) {
        Write-Host 'Build with icon failed - trying again without the icon...' -ForegroundColor Yellow
        $opts.Remove('iconFile')
        $ok = Invoke-Build $opts
        if ($ok) { Write-Host 'Built WITHOUT the baby icon (icon.ico could not be used).' -ForegroundColor Yellow }
    }

    if (-not $ok) {
        Write-Host ''
        Write-Host 'Build failed. Details from the compiler:' -ForegroundColor Red
        Invoke-Build $opts -ShowDetails | Out-Null
        throw 'No exe was created - copy the lines above and send them to Claude.'
    }

    Write-Host ''
    Write-Host "DONE: $exe" -ForegroundColor Green
}
catch {
    Write-Host ''
    Write-Host "ERROR: $($_.Exception.Message)" -ForegroundColor Red
}
