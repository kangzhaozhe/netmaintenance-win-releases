[CmdletBinding()]
param(
    [Parameter(Mandatory = $true)]
    [string]$Version,

    [string]$DistDir = "",

    [string]$Repo = "kangzhaozhe/netmaintenance-win-releases",

    [switch]$DryRun,

    [switch]$Draft,

    [switch]$AllowUnsigned
)

Set-StrictMode -Version Latest
$ErrorActionPreference = "Stop"

function Fail {
    param([string]$Message)
    throw $Message
}

function Get-Sha256Hex {
    param([string]$Path)
    $sha = [System.Security.Cryptography.SHA256]::Create()
    $stream = [System.IO.File]::OpenRead($Path)
    try {
        $bytes = $sha.ComputeHash($stream)
    } finally {
        $stream.Dispose()
        $sha.Dispose()
    }
    return ([System.BitConverter]::ToString($bytes) -replace '-', '').ToLowerInvariant()
}

if ($Version -notmatch '^\d+\.\d+\.\d+$') {
    Fail "Version must be SemVer X.Y.Z (for example 3.0.0); got '$Version'."
}

if ([string]::IsNullOrWhiteSpace($DistDir)) {
    $DistDir = Join-Path $PSScriptRoot "..\..\dist"
}
$DistDir = [System.IO.Path]::GetFullPath($DistDir)
if (-not (Test-Path -LiteralPath $DistDir -PathType Container)) {
    Fail "Dist directory not found: $DistDir"
}

$tag = "v$Version"
$zipName = "NetMaintenanceWin-$Version.zip"
$shaName = "NetMaintenanceWin-$Version.sha256"
$metaName = "NetMaintenanceWin-$Version.update.json"
$zipPath = Join-Path $DistDir $zipName
$shaPath = Join-Path $DistDir $shaName
$metaPath = Join-Path $DistDir $metaName

foreach ($path in @($zipPath, $shaPath, $metaPath)) {
    if (-not (Test-Path -LiteralPath $path -PathType Leaf)) {
        Fail "Required release artifact not found: $path"
    }
}

$zipInfo = Get-Item -LiteralPath $zipPath
if ($zipInfo.Length -le 0) {
    Fail "Release zip is empty: $zipPath"
}
$actualHash = Get-Sha256Hex -Path $zipPath

$shaText = [System.IO.File]::ReadAllText($shaPath).Trim()
if ($shaText -notmatch '^([0-9a-fA-F]{64})\s+\*?(.+?)\s*$') {
    Fail "Invalid .sha256 format in $shaPath (expected '<hex>  <filename>')."
}
$shaListedHash = $Matches[1].ToLowerInvariant()
$shaListedName = $Matches[2].Trim()
if ($shaListedName -ne $zipName) {
    Fail "SHA256 file lists '$shaListedName' but expected '$zipName'."
}
if ($shaListedHash -ne $actualHash) {
    Fail "SHA256 mismatch for ${zipName}: file has $shaListedHash, actual is $actualHash."
}

$metaRaw = [System.IO.File]::ReadAllText($metaPath)
try {
    $meta = $metaRaw | ConvertFrom-Json
} catch {
    Fail "Failed to parse ${metaPath}: $($_.Exception.Message)"
}

$metaPropertyNames = @($meta.PSObject.Properties | ForEach-Object { $_.Name })
foreach ($field in @("version", "asset_name", "sha256", "size", "signed")) {
    if ($metaPropertyNames -notcontains $field) {
        Fail "Update metadata $metaName is missing required field '$field'."
    }
    if ($null -eq $meta.$field) {
        Fail "Update metadata $metaName field '$field' is null."
    }
}
if ([string]$meta.version -ne $Version) {
    Fail "Update metadata version '$($meta.version)' does not match -Version '$Version'."
}
if ([string]$meta.asset_name -ne $zipName) {
    Fail "Update metadata asset_name '$($meta.asset_name)' does not match '$zipName'."
}
if (([string]$meta.sha256).ToLowerInvariant() -ne $actualHash) {
    Fail "Update metadata sha256 does not match actual zip SHA256 ($actualHash)."
}
try {
    $metaSize = [int64]$meta.size
} catch {
    Fail "Update metadata size '$($meta.size)' is not an integer."
}
if ($metaSize -ne [int64]$zipInfo.Length) {
    Fail "Update metadata size $metaSize does not match actual zip size $($zipInfo.Length)."
}
if ($meta.signed -isnot [bool]) {
    Fail "Update metadata field 'signed' must be a JSON boolean."
}
if (-not $meta.signed) {
    if (-not $AllowUnsigned) {
        Fail "Update metadata reports signed=false. Production releases must be signed; pass -AllowUnsigned only for an internal test package."
    }
    Write-Warning "Publishing an UNSIGNED internal test package (signed=false). Do not distribute to production clients."
}

Add-Type -AssemblyName System.IO.Compression.FileSystem
$archive = [System.IO.Compression.ZipFile]::OpenRead($zipPath)
try {
    $entryNames = @($archive.Entries | ForEach-Object { $_.FullName -replace '\\', '/' })
    foreach ($name in $entryNames) {
        if ($name -match '(^|/)\.\.(/|$)' -or $name -match '^[/\\]' -or $name -match '^[A-Za-z]:') {
            Fail "Unsafe path in release zip: '$name'."
        }
    }
    $manifestEntry = $archive.Entries | Where-Object { ($_.FullName -replace '\\', '/') -eq 'manifest.json' } | Select-Object -First 1
    if ($null -eq $manifestEntry) {
        Fail "Release zip is missing root manifest.json."
    }
    if (@($entryNames | Where-Object { $_ -like 'App/*' }).Count -eq 0) {
        Fail "Release zip is missing App/ payload."
    }
    $reader = New-Object System.IO.StreamReader($manifestEntry.Open(), [System.Text.Encoding]::UTF8)
    try {
        $zipManifestText = $reader.ReadToEnd()
    } finally {
        $reader.Dispose()
    }
    try {
        $zipManifest = $zipManifestText | ConvertFrom-Json
    } catch {
        Fail "Failed to parse manifest.json inside ${zipName}: $($_.Exception.Message)"
    }
    if ([string]$zipManifest.version -ne $Version) {
        Fail "Zip manifest.json version '$($zipManifest.version)' does not match '$Version'."
    }
    if ($zipManifest.signed -isnot [bool] -or $zipManifest.signed -ne $meta.signed) {
        Fail "Zip manifest.json signed flag does not match update metadata signed=$($meta.signed)."
    }
    foreach ($entry in @($zipManifest.files)) {
        if ($null -eq $entry -or [string]::IsNullOrWhiteSpace([string]$entry.path)) {
            Fail "Zip manifest.json contains an entry without a path."
        }
        $relPath = ([string]$entry.path) -replace '\\', '/'
        if ($entryNames -notcontains $relPath) {
            Fail "Zip manifest.json lists missing file '$relPath'."
        }
    }
} finally {
    $archive.Dispose()
}

$manifestAsset = $null
$manifestCandidates = @(
    (Join-Path $DistDir "manifest.json"),
    (Join-Path (Join-Path $DistDir "NetMaintenanceWin-$Version") "manifest.json")
)
foreach ($candidate in $manifestCandidates) {
    if (Test-Path -LiteralPath $candidate -PathType Leaf) {
        $manifestAsset = $candidate
        break
    }
}
if ($null -ne $manifestAsset) {
    try {
        $standaloneManifest = [System.IO.File]::ReadAllText($manifestAsset) | ConvertFrom-Json
    } catch {
        Fail "Failed to parse optional manifest ${manifestAsset}: $($_.Exception.Message)"
    }
    if ([string]$standaloneManifest.version -ne $Version) {
        Fail "Optional manifest $manifestAsset has version '$($standaloneManifest.version)', expected '$Version'."
    }
    if ($standaloneManifest.signed -isnot [bool] -or $standaloneManifest.signed -ne $meta.signed) {
        Fail "Optional manifest $manifestAsset signed flag does not match update metadata."
    }
}

$assetPaths = @($zipPath, $shaPath, $metaPath)
if ($null -ne $manifestAsset) {
    $assetPaths += $manifestAsset
}

$notesFile = Join-Path (Split-Path -Parent $PSScriptRoot) "release-notes\$tag.md"
$releaseArgs = @(
    "release", "create", $tag,
    "--repo", $Repo,
    "--title", $tag
)
if ($Draft) {
    $releaseArgs += "--draft"
} else {
    $releaseArgs += "--latest"
}
if (Test-Path -LiteralPath $notesFile -PathType Leaf) {
    $releaseArgs += @("--notes-file", $notesFile)
} else {
    $releaseArgs += @("--notes", "网维专家 Win 客户端 $Version")
}
$releaseArgs += $assetPaths

Write-Host "Verified release artifacts:"
Write-Host "  repository : $Repo"
Write-Host "  tag        : $tag"
Write-Host "  zip        : $zipPath ($($zipInfo.Length) bytes)"
Write-Host "  sha256     : $actualHash"
Write-Host "  signed     : $($meta.signed)"
if ($null -ne $manifestAsset) {
    Write-Host "  manifest   : $manifestAsset"
} else {
    Write-Host "  manifest   : (embedded in zip only)"
}

if ($DryRun) {
    Write-Host "[dry-run] Local artifact verification passed; no GitHub changes made."
    Write-Host ("[dry-run] gh " + ($releaseArgs -join " "))
    exit 0
}

$ghCommand = Get-Command gh -ErrorAction SilentlyContinue
if ($null -eq $ghCommand) {
    Fail "GitHub CLI 'gh' was not found in PATH. Install it and run 'gh auth login'."
}

$previousEap = $ErrorActionPreference
$ErrorActionPreference = "Continue"
try {
    $authOutput = & gh auth status 2>&1 | Out-String
    $authExit = $LASTEXITCODE
} finally {
    $ErrorActionPreference = $previousEap
}
if ($authExit -ne 0) {
    Fail "gh is not authenticated (run 'gh auth login'): $authOutput"
}

$previousEap = $ErrorActionPreference
$ErrorActionPreference = "Continue"
try {
    $viewOutput = & gh release view $tag --repo $Repo 2>&1 | Out-String
    $viewExit = $LASTEXITCODE
} finally {
    $ErrorActionPreference = $previousEap
}
if ($viewExit -eq 0) {
    Fail "Release $tag already exists in $Repo. Refusing to overwrite; bump -Version or delete the existing release manually."
}

Write-Host ("Running: gh " + ($releaseArgs -join " "))
& gh @releaseArgs
if ($LASTEXITCODE -ne 0) {
    Fail "gh release create failed with exit code $LASTEXITCODE."
}

Write-Host "Release created: https://github.com/$Repo/releases/tag/$tag"
if ($Draft) {
    Write-Host "Release is a DRAFT; publish it from the GitHub UI when ready."
}
