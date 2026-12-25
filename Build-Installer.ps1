# Builds the installer(s) for XiaoEr USB-Maker  -  Power by NEKOFLY
#   .\Build-Installer.ps1            -> Setup.exe (Inno Setup) AND .msi (WiX)
#   .\Build-Installer.ps1 -Type exe  -> Setup.exe only
#   .\Build-Installer.ps1 -Type msi  -> .msi only
# Output goes to .\dist
param([ValidateSet('exe','msi','both')][string]$Type = 'both')

$ErrorActionPreference = 'Stop'
Set-Location $PSScriptRoot
$Version = '3.0.0'            # keep in sync with Build.ps1 (3.0.0.0)
$exe  = Join-Path $PSScriptRoot 'XiaoEr USB-Maker.exe'
$icon = Join-Path $PSScriptRoot 'icon.ico'
$dist = Join-Path $PSScriptRoot 'dist'
New-Item -ItemType Directory -Force $dist | Out-Null

function Step($t) { Write-Host "`n== $t" -ForegroundColor Cyan }

try {
    # 1) compile the app exe with the existing Build.ps1 (PS2EXE)
    Step 'Building XiaoEr USB-Maker.exe'
    & (Join-Path $PSScriptRoot 'Build.ps1')
    if (-not (Test-Path $exe)) { throw 'XiaoEr USB-Maker.exe was not created - see Build.ps1 output above.' }

    # 2) Inno Setup  ->  Setup.exe
    if ($Type -in 'exe','both') {
        Step 'Building Setup.exe (Inno Setup)'
        $iscc = @(
            "$env:LOCALAPPDATA\Programs\Inno Setup 6\ISCC.exe",
            "${env:ProgramFiles(x86)}\Inno Setup 6\ISCC.exe",
            "$env:ProgramFiles\Inno Setup 6\ISCC.exe"
        ) | Where-Object { Test-Path $_ } | Select-Object -First 1
        if (-not $iscc) {
            Write-Host 'Inno Setup not found - installing with winget...' -ForegroundColor Yellow
            winget install --id JRSoftware.InnoSetup -e --silent --accept-package-agreements --accept-source-agreements
            $iscc = @(
                "$env:LOCALAPPDATA\Programs\Inno Setup 6\ISCC.exe",
                "${env:ProgramFiles(x86)}\Inno Setup 6\ISCC.exe",
                "$env:ProgramFiles\Inno Setup 6\ISCC.exe"
            ) | Where-Object { Test-Path $_ } | Select-Object -First 1
            if (-not $iscc) { throw 'Could not install Inno Setup. Install it from https://jrsoftware.org/isdl.php and run again.' }
        }
        & $iscc "/DAppVersion=$Version" "/DOutDir=$dist" (Join-Path $PSScriptRoot 'installer\XiaoEr-USB-Maker.iss')
        if ($LASTEXITCODE -ne 0) { throw 'Inno Setup failed.' }
    }

    # 3) WiX  ->  .msi
    if ($Type -in 'msi','both') {
        Step 'Building .msi (WiX)'
        if (-not (Get-Command wix -ErrorAction SilentlyContinue)) {
            if (-not (Get-Command dotnet -ErrorAction SilentlyContinue)) {
                Write-Host 'Installing .NET SDK with winget...' -ForegroundColor Yellow
                winget install --id Microsoft.DotNet.SDK.8 -e --silent --accept-package-agreements --accept-source-agreements
                $env:Path += ";$env:ProgramFiles\dotnet"
            }
            Write-Host 'Installing WiX tool...' -ForegroundColor Yellow
            $env:Path += ";$env:USERPROFILE\.dotnet\tools"
            # some PCs have no NuGet source configured -> pass nuget.org explicitly
            dotnet tool install --global wix --version 5.0.2 --add-source https://api.nuget.org/v3/index.json
            if ($LASTEXITCODE -ne 0) {
                dotnet tool update --global wix --version 5.0.2 --add-source https://api.nuget.org/v3/index.json
            }
            if (-not (Get-Command wix -ErrorAction SilentlyContinue)) {
                throw 'Could not install WiX. Check your internet connection, then run: dotnet tool install --global wix --version 5.0.2 --add-source https://api.nuget.org/v3/index.json'
            }
        }
        $msi = Join-Path $dist "XiaoEr-USB-Maker-$Version.msi"
        wix build (Join-Path $PSScriptRoot 'installer\Product.wxs') `
            -d "AppVersion=$Version.0" -d "ExePath=$exe" -d "IconPath=$icon" -arch x64 -o $msi
        if ($LASTEXITCODE -ne 0 -or -not (Test-Path $msi)) { throw 'WiX build failed.' }
    }

    Write-Host "`nDONE. Installers are in: $dist" -ForegroundColor Green
    Get-ChildItem $dist | ForEach-Object { Write-Host "  $($_.Name)" }
}
catch {
    Write-Host "`nERROR: $($_.Exception.Message)" -ForegroundColor Red
}
