# Copyright (c) Microsoft Corporation.
# Licensed under the MIT License.

<#
    Self-contained MSI packaging for PowerShell.

    Upstream removed MSI support in PowerShell/PowerShell#27213 (commit 72be78e6b, first shipped in
    v7.7.0-preview.1). This module restores the removed logic (New-MSIPackage, Get-WindowsNames,
    Start-MsiBuild, Get-WixPath from tools/packaging/packaging.psm1 and assets/wix/Product.wxs) without
    depending on build.psm1 or packaging.psm1, so it keeps working against any release tag even as
    upstream continues to delete helpers.

    Instead of building from source, it repackages the official Microsoft-signed release zip
    (PowerShell-<version>-win-<arch>.zip), which contains the same files the MSI used to ship.
#>

Set-StrictMode -Version 3.0
$ErrorActionPreference = 'Stop'

$script:WixVersion = '3.14.1'
$script:WixZipUrl = 'https://github.com/wixtoolset/wix3/releases/download/wix3141rtm/wix314-binaries.zip'

function Invoke-Native {
    param(
        [Parameter(Mandatory)] [string] $FilePath,
        [string[]] $ArgumentList
    )

    Write-Verbose -Verbose "> $FilePath $($ArgumentList -join ' ')"
    & $FilePath @ArgumentList
    if ($LASTEXITCODE -ne 0) {
        throw "'$FilePath' exited with code $LASTEXITCODE"
    }
}

<#
    .SYNOPSIS
        Downloads the WiX Toolset v3 binaries (supports x86, x64 and arm64) and returns the bin folder.
#>
function Install-WixToolset {
    [CmdletBinding()]
    param(
        [string] $Destination = (Join-Path ([System.IO.Path]::GetTempPath()) "wix-$script:WixVersion")
    )

    if (Test-Path (Join-Path $Destination 'candle.exe')) {
        return $Destination
    }

    $zip = "$Destination.zip"
    Write-Verbose -Verbose "Downloading WiX $script:WixVersion from $script:WixZipUrl"
    Invoke-WebRequest -Uri $script:WixZipUrl -OutFile $zip -UseBasicParsing
    Expand-Archive -Path $zip -DestinationPath $Destination -Force
    Remove-Item $zip -Force

    if (-not (Test-Path (Join-Path $Destination 'candle.exe'))) {
        throw "WiX binaries were not found in $Destination after extraction"
    }

    return $Destination
}

<#
    .SYNOPSIS
        Computes the names and versions used by the MSI, matching the removed Get-WindowsNames,
        Get-PackageSemanticVersion, Get-PackageVersionAsMajorMinorBuildRevision -IncrementBuildNumber
        and Test-IsPreview logic so the MSI upgrades cleanly over official 7.x MSIs.
    .EXAMPLE
        Get-MsiVersionInfo -Version 7.7.0-rc.1 -Architecture x64
        # ProductVersion = 7.7.0.101, SimpleProductVersion = 7-preview, PackageName = PowerShell-7.7.0-rc.1-win-x64
#>
function Get-MsiVersionInfo {
    [CmdletBinding()]
    param(
        [Parameter(Mandatory)]
        [ValidatePattern('^\d+\.\d+\.\d+(-[0-9A-Za-z.-]+)?$')]
        [string] $Version,

        [Parameter(Mandatory)]
        [ValidateSet('x86', 'x64', 'arm64')]
        [string] $Architecture,

        [string] $ProductName = 'PowerShell'
    )

    $isPreview = $Version -like '*-*'
    $numeric = ([regex]::Match($Version, '^\d+\.\d+\.\d+')).Value

    # MSI ProductVersion is major.minor.build.revision; the revision carries the prerelease number.
    # Release candidates get +100 so that rc.N sorts after preview.N (same as upstream).
    if ($isPreview) {
        $label = $Version.Substring($numeric.Length + 1)
        $revision = ([regex]::Match($label, '\d+')).Value
        if ($revision) {
            if ($revision.Length -gt 4) { $revision = $revision.Substring(0, 4) }
            if ($label -match 'rc') { $revision = [int]$revision + 100 }
            $productVersion = "$numeric.$revision"
        } else {
            $productVersion = $numeric
        }
    } else {
        $productVersion = "$numeric.0"
    }

    $simpleProductVersion = [string]([version]$numeric).Major
    if ($isPreview) {
        $simpleProductVersion += '-preview'
    }

    [pscustomobject]@{
        ProductName            = $ProductName
        ProductSemanticVersion = $Version
        ProductVersion         = $productVersion
        ProductVersionWithName = "${ProductName}_$productVersion"
        SimpleProductVersion   = $simpleProductVersion
        IsPreview              = $isPreview
        PackageName            = "$ProductName-$Version-win-$Architecture"
    }
}

<#
    .SYNOPSIS
        Creates a PowerShell MSI from an already-built (e.g. extracted release zip) folder.
    .EXAMPLE
        New-PowerShellMsi -SourcePath .\pwsh-x64 -Version 7.7.0 -Architecture x64 -OutputDirectory .\out
#>
function New-PowerShellMsi {
    [CmdletBinding()]
    param(
        # Folder containing pwsh.exe and the rest of the PowerShell files
        [Parameter(Mandatory)]
        [ValidateScript({ Test-Path (Join-Path $_ 'pwsh.exe') })]
        [string] $SourcePath,

        [Parameter(Mandatory)]
        [string] $Version,

        [Parameter(Mandatory)]
        [ValidateSet('x86', 'x64', 'arm64')]
        [string] $Architecture,

        [Parameter(Mandatory)]
        [string] $OutputDirectory,

        # Folder with the PowerShell repo's assets\*.ico files
        [Parameter(Mandatory)]
        [ValidateScript({ Test-Path (Join-Path $_ 'Powershell_black.ico') })]
        [string] $IconsPath,

        [string] $WixBinPath = (Install-WixToolset)
    )

    $info = Get-MsiVersionInfo -Version $Version -Architecture $Architecture
    $info | Format-List | Out-String | Write-Verbose -Verbose

    $wixAssets = Join-Path $PSScriptRoot 'wix'
    $work = Join-Path ([System.IO.Path]::GetTempPath()) "msi-$($info.PackageName)"
    Remove-Item $work -Recurse -Force -ErrorAction SilentlyContinue

    # Product.wxs references icons and bitmaps relative to the current directory as assets\... and
    # assets\wix\..., so lay out a working directory that mirrors the old repo layout.
    $workAssets = Join-Path $work 'assets'
    $null = New-Item -ItemType Directory -Path (Join-Path $workAssets 'wix') -Force
    Copy-Item (Join-Path $IconsPath '*.ico') $workAssets
    Copy-Item (Join-Path $wixAssets '*.png') (Join-Path $workAssets 'wix')

    # Staging folder that becomes the installed payload (same as the old New-StagingFolder + assets copy).
    $staging = Join-Path $work 'staging'
    Copy-Item -Path $SourcePath -Destination $staging -Recurse
    $null = New-Item -ItemType Directory -Path (Join-Path $staging 'assets') -Force
    Copy-Item (Join-Path $IconsPath '*.ico') (Join-Path $staging 'assets')

    # The "Enable Microsoft Update" installer option runs this script; it was dropped from the build
    # output in the same upstream change, so add it back.
    if (-not (Test-Path (Join-Path $staging 'RegisterMicrosoftUpdate.ps1'))) {
        Copy-Item (Join-Path $PSScriptRoot 'RegisterMicrosoftUpdate.ps1') $staging
    }

    $fileArchitecture, $progFilesDir = switch ($Architecture) {
        'x64'   { 'amd64', 'ProgramFiles64Folder' }
        'x86'   { 'x86',   'ProgramFilesFolder' }
        'arm64' { 'arm64', 'ProgramFiles64Folder' }
    }

    $defines = [ordered]@{
        IsPreview              = $info.IsPreview
        ProductSourcePath      = $staging
        ProductName            = $info.ProductName
        ProductVersion         = $info.ProductVersion
        SimpleProductVersion   = $info.SimpleProductVersion
        ProductSemanticVersion = $info.ProductSemanticVersion
        ProductVersionWithName = $info.ProductVersionWithName
        ProductProgFilesDir    = $progFilesDir
        FileArchitecture       = $fileArchitecture
    }
    $defineArgs = foreach ($key in $defines.Keys) { "-d$key=$($defines[$key])" }

    $heat = Join-Path $WixBinPath 'heat.exe'
    $candle = Join-Path $WixBinPath 'candle.exe'
    $light = Join-Path $WixBinPath 'light.exe'

    $fragment = Join-Path $work 'Fragment.wxs'
    $objDir = Join-Path $work 'obj'
    $null = New-Item -ItemType Directory -Path $objDir -Force
    $null = New-Item -ItemType Directory -Path $OutputDirectory -Force
    $msiPath = Join-Path (Resolve-Path $OutputDirectory) "$($info.PackageName).msi"
    $pdbPath = Join-Path $work "$($info.PackageName).wixpdb"
    $extArgs = '-ext', 'WixUIExtension', '-ext', 'WixUtilExtension'

    Push-Location $work
    try {
        Write-Verbose -Verbose 'Harvesting files (heat)...'
        Invoke-Native $heat @('dir', $staging, '-dr', 'VersionFolder', '-cg', 'ApplicationFiles', '-ag', '-sfrag', '-srd', '-scom', '-sreg', '-out', $fragment, '-var', 'var.ProductSourcePath', '-v')

        Write-Verbose -Verbose 'Compiling (candle)...'
        Invoke-Native $candle (@((Join-Path $wixAssets 'Product.wxs'), $fragment, '-out', "$objDir\", '-arch', $Architecture, '-v') + $extArgs + $defineArgs)

        Write-Verbose -Verbose 'Linking (light)...'
        # ICE61: same-version upgrades are allowed; ICE57: per-user shortcut; ICE40: REINSTALLMODE is set.
        $objects = Get-ChildItem $objDir -Filter *.wixobj | ForEach-Object FullName
        Invoke-Native $light (@('-sice:ICE61', '-sice:ICE40', '-sice:ICE57', '-out', $msiPath, '-pdbout', $pdbPath) + $objects + $extArgs)
    }
    finally {
        Pop-Location
    }

    if (-not (Test-Path $msiPath)) {
        throw "Failed to create $msiPath"
    }

    Write-Verbose -Verbose "Created $msiPath"
    return $msiPath
}

Export-ModuleMember -Function Install-WixToolset, Get-MsiVersionInfo, New-PowerShellMsi
