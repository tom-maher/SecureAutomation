#Requires -Version 7.4
[CmdletBinding()]
param(
    [Parameter(Mandatory)]
    [string]$SourceDirectory,
    [Parameter(Mandatory)]
    [string]$DestinationPath
)
$ErrorActionPreference = 'Stop'
function Write-PackageStatus {
    param([string]$Message)
    Write-Host "[$(Get-Date -Format 'HH:mm:ss')] Function package: $Message"
}

$timer = [Diagnostics.Stopwatch]::StartNew()
Write-PackageStatus "Resolving source '$SourceDirectory' and destination '$DestinationPath'."
$SourceDirectory = (Resolve-Path -LiteralPath $SourceDirectory).Path
$DestinationPath = [IO.Path]::GetFullPath($DestinationPath)
Write-PackageStatus "Reading module requirements from '$(Join-Path $SourceDirectory 'requirements.psd1')'."
$versions = Import-PowerShellDataFile -LiteralPath (Join-Path $SourceDirectory 'requirements.psd1')
$stage = Join-Path ([IO.Path]::GetTempPath()) "secureautomation-function-$([guid]::NewGuid().ToString('N'))"
Write-PackageStatus "Creating staging directory '$stage'."
New-Item -ItemType Directory -Path $stage | Out-Null
try {
    Write-PackageStatus "Copying function files from '$SourceDirectory' to '$stage'."
    Copy-Item -Path (Join-Path $SourceDirectory '*') -Destination $stage -Recurse
    $modulePath = Join-Path $stage 'Modules'
    New-Item -ItemType Directory -Path $modulePath -Force | Out-Null
    Write-PackageStatus "Saving $($versions.Count) pinned modules to '$modulePath' using PowerShell repository defaults. Downloads may take several minutes; use -Verbose for detailed download output."
    $moduleIndex = 0
    foreach ($name in $versions.Keys) {
        $moduleIndex++
        $moduleTimer = [Diagnostics.Stopwatch]::StartNew()
        Write-PackageStatus "[$moduleIndex/$($versions.Count)] Downloading '$name' version '$($versions[$name])' and its dependencies."
        Save-Module -Name $name -RequiredVersion $versions[$name] -Path $modulePath -Force
        Write-PackageStatus "[$moduleIndex/$($versions.Count)] Saved '$name' version '$($versions[$name])' in $([math]::Round($moduleTimer.Elapsed.TotalSeconds, 1)) seconds."
    }
    if (Test-Path -LiteralPath $DestinationPath) {
        Write-PackageStatus "Removing existing ZIP '$DestinationPath'."
        Remove-Item -LiteralPath $DestinationPath
    }
    Write-PackageStatus "Creating ZIP '$DestinationPath' from '$stage'."
    [IO.Compression.ZipFile]::CreateFromDirectory($stage, $DestinationPath)
    Write-PackageStatus "ZIP created at '$DestinationPath' ($((Get-Item -LiteralPath $DestinationPath).Length) bytes)."
}
finally {
    Write-PackageStatus "Removing staging directory '$stage'."
    Remove-Item -LiteralPath $stage -Recurse -Force
    Write-PackageStatus 'Staging cleanup finished.'
}
Write-PackageStatus "Packaging completed in $([math]::Round($timer.Elapsed.TotalSeconds, 1)) seconds. Package: '$DestinationPath'."
