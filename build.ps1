<#
.SYNOPSIS
    Builds Extra Hands (Zig core server) and the optional Go Code Mode sidecar worker.

.EXAMPLE
    .\build.ps1
    .\build.ps1 -Optimize ReleaseFast -Test
    .\build.ps1 -SkipWorker
#>
[CmdletBinding()]
param(
    [ValidateSet("Debug", "ReleaseSafe", "ReleaseFast", "ReleaseSmall")]
    [string]$Optimize = "ReleaseSmall",

    [switch]$SkipWorker,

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
if (-not $SkipWorker) {
    Assert-Command "go"
}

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

    if (-not $SkipWorker) {
        $WorkerDir = Join-Path $Root "worker"
        Push-Location $WorkerDir
        try {
            if ($Test) {
                Write-Host "==> Running Go worker unit tests..." -ForegroundColor Cyan
                & go test ./...
                if ($LASTEXITCODE -ne 0) { throw "go test failed (exit $LASTEXITCODE)" }
            }

            Write-Host "==> Building extra-hands-worker.exe (Go CGO_ENABLED=0)..." -ForegroundColor Cyan
            $PrevCgo = $env:CGO_ENABLED
            try {
                $env:CGO_ENABLED = "0"
                $WorkerDest = Join-Path $BinDir "extra-hands-worker.exe"
                & go build -trimpath -ldflags "-s -w" -o $WorkerDest ./cmd/extra-hands-worker
                if ($LASTEXITCODE -ne 0) { throw "go build failed (exit $LASTEXITCODE)" }
            }
            finally {
                if ($null -eq $PrevCgo) {
                    Remove-Item Env:CGO_ENABLED -ErrorAction SilentlyContinue
                } else {
                    $env:CGO_ENABLED = $PrevCgo
                }
            }
        }
        finally {
            Pop-Location
        }
    }

    Write-Host "`n==> Build complete:" -ForegroundColor Green
    $Artifacts = @("extra-hands.exe")
    if (-not $SkipWorker) { $Artifacts += "extra-hands-worker.exe" }
    foreach ($Name in $Artifacts) {
        $File = Get-Item (Join-Path $BinDir $Name)
        $SizeMB = [math]::Round($File.Length / 1MB, 2)
        Write-Host ("    {0,-24} {1,10:N0} bytes ({2:N2} MB)" -f $Name, $File.Length, $SizeMB)
    }
}
finally {
    Pop-Location
}
