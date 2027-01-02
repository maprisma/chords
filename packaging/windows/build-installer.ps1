param(
    [string]$Version = '',
    [string]$SourceDir = '',
    [string]$OutputDir = ''
)

$ErrorActionPreference = 'Stop'

$RepoRoot = (Resolve-Path (Join-Path $PSScriptRoot '..\..')).Path
if ([string]::IsNullOrWhiteSpace($Version)) {
    $Pubspec = Join-Path $RepoRoot 'flutter_app\pubspec.yaml'
    $Match = Select-String -Path $Pubspec -Pattern '^version:\s*([^\s+#]+)' | Select-Object -First 1
    if (-not $Match) { throw "Could not determine version from $Pubspec" }
    $Version = $Match.Matches[0].Groups[1].Value
}
$UsingDefaultSource = [string]::IsNullOrWhiteSpace($SourceDir)
if ($UsingDefaultSource) {
    $SourceDir = Join-Path $RepoRoot 'flutter_app\build\windows\x64\runner\Release'
}
if ([string]::IsNullOrWhiteSpace($OutputDir)) {
    $OutputDir = $RepoRoot
}

if (-not (Test-Path -LiteralPath $SourceDir)) {
    throw "Source directory not found: $SourceDir"
}
$SourceDir = (Resolve-Path -LiteralPath $SourceDir).Path
New-Item -ItemType Directory -Force -Path $OutputDir | Out-Null
$OutputDir = (Resolve-Path -LiteralPath $OutputDir).Path

$MainExe = Join-Path $SourceDir 'maprisma_chords.exe'
if (-not (Test-Path -LiteralPath $MainExe)) {
    throw "Release executable not found: $MainExe. Build/stage the Windows release first."
}

$Metadata = Join-Path $SourceDir 'data/flutter_assets/version.json'
$InstalledVersion = (Get-Content -LiteralPath $Metadata -Raw | ConvertFrom-Json).version
if ($InstalledVersion -ne $Version) {
    throw "Bundle version $InstalledVersion differs from installer version $Version. Rebuild before packaging."
}

$Iscc = $null
$Cmd = Get-Command iscc -ErrorAction SilentlyContinue
if ($Cmd) {
    $Iscc = $Cmd.Source
} else {
    foreach ($Candidate in @(
        (Join-Path $env:LOCALAPPDATA 'Programs\Inno Setup 6\ISCC.exe'),
        (Join-Path ${env:ProgramFiles(x86)} 'Inno Setup 6\ISCC.exe'),
        (Join-Path $env:ProgramFiles 'Inno Setup 6\ISCC.exe')
    )) {
        if ($Candidate -and (Test-Path -LiteralPath $Candidate)) {
            $Iscc = $Candidate
            break
        }
    }
}
if (-not $Iscc) {
    throw "Inno Setup 6 compiler (ISCC.exe) not found. Install JRSoftware.InnoSetup."
}

$IssPath = Join-Path $PSScriptRoot 'installer.iss'
& $Iscc "/DAppVersion=$Version" "/DSourceDir=$SourceDir" "/DOutputDir=$OutputDir" $IssPath
if ($LASTEXITCODE -ne 0) {
    throw "ISCC.exe failed with exit code $LASTEXITCODE"
}

$OutName = 'Maprisma-Chords-Setup-Windows-x64.exe'
$OutExe = Join-Path $OutputDir $OutName
if (-not (Test-Path -LiteralPath $OutExe)) {
    throw "Expected installer was not created: $OutExe"
}

$Hash = (Get-FileHash -LiteralPath $OutExe -Algorithm SHA256).Hash.ToLowerInvariant()
[IO.File]::WriteAllText("$OutExe.sha256", "$Hash  $OutName`n", [Text.Encoding]::ASCII)
Write-Host "Built $OutExe ($Version) SHA-256 $Hash"
