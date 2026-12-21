<#
.SYNOPSIS
    Builds Extra Hands (single pure-Zig binary including the embedded Code Mode worker).

.EXAMPLE
    .\build.ps1
    .\build.ps1 -Optimize ReleaseFast -Test
#>
[CmdletBinding()]
param(
    [ValidateSet("Debug", "ReleaseSafe", "ReleaseFast", "ReleaseSmall")]
    [string]$Optimize = "ReleaseSmall",

    [switch]$Test
)

$ErrorActionPreference = "Stop"
$Root = $PSScriptRoot
$BinDir = Join-Path $Root "bin"
New-Item -ItemType Directory -Force -Path $BinDir | Out-Null

function Assert-Command([string]$Name) {
    if (-not (Get-Command $Name -ErrorAction SilentlyContinue)) {
        throw "Required tool not found on PATH: $Name"
    }
}

Assert-Command "zig"

Push-Location $Root
try {
    if ($Test) {
        Write-Host "==> Running Zig unit tests..." -ForegroundColor Cyan
        & zig build test
        if ($LASTEXITCODE -ne 0) { throw "zig build test failed (exit $LASTEXITCODE)" }
    }

    Write-Host "==> Building extra-hands.exe (Zig $Optimize)..." -ForegroundColor Cyan
    & zig build "-Doptimize=$Optimize"
    if ($LASTEXITCODE -ne 0) { throw "zig build failed (exit $LASTEXITCODE)" }

    $ZigOut = Join-Path $Root "zig-out\bin\extra-hands.exe"
    $ZigDest = Join-Path $BinDir "extra-hands.exe"
    Copy-Item -Force -Path $ZigOut -Destination $ZigDest

    Write-Host "`n==> Build complete:" -ForegroundColor Green
    $File = Get-Item $ZigDest
    $SizeMB = [math]::Round($File.Length / 1MB, 2)
    Write-Host ("    {0,-24} {1,10:N0} bytes ({2:N2} MB)" -f "extra-hands.exe", $File.Length, $SizeMB)
}
finally {
    Pop-Location
}
