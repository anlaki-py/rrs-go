<#
.SYNOPSIS
Installs the rrs binary from GitHub releases on Windows.

.DESCRIPTION
Downloads rrs-windows-amd64.exe and checksums.txt from GitHub releases,
verifies the SHA-256 checksum before placing the binary on disk, replaces the
target atomically inside the install directory, verifies the installed binary
executes, and adds the install directory to the user PATH.

Usage (PowerShell):
  irm https://raw.githubusercontent.com/anlaki-py/rrs-go/master/install.ps1 | iex

Environment overrides:
  RRS_VERSION       release tag to pin instead of the latest (e.g. v0.0.1)
  RRS_INSTALL_DIR   target directory (default: %LOCALAPPDATA%\Programs\rrs\bin)
  RRS_RELEASES_URL  release base URL (default: the upstream repository)
  RRS_NO_MODIFY_PATH  set to 1 to skip updating the user PATH
#>

& {
    Set-StrictMode -Version Latest
    $ErrorActionPreference = 'Stop'

    $Repository = 'anlaki-py/rrs-go'
    $BinaryName = 'rrs.exe'
    $AssetName = 'rrs-windows-amd64.exe'

    function Write-Log {
        param([Parameter(Mandatory = $true)][string]$Message)
        Write-Host "install.ps1: $Message"
    }

    function Write-Warn {
        param([Parameter(Mandatory = $true)][string]$Message)
        [Console]::Error.WriteLine("install.ps1: $Message")
    }

    function Fail {
        param([Parameter(Mandatory = $true)][string]$Message)
        Write-Warn "error: $Message"
        throw [System.Exception]::new("install.ps1: $Message")
    }

    function Test-IsWindowsPlatform {
        if (Get-Variable -Name IsWindows -ErrorAction SilentlyContinue) {
            return [bool]$IsWindows
        }
        return [System.Environment]::OSVersion.Platform -eq [System.PlatformID]::Win32NT
    }

    function Get-OSArchitecture {
        $arch = $null
        try {
            $runtimeInfo = [Type]::GetType('System.Runtime.InteropServices.RuntimeInformation, System.Runtime.InteropServices.RuntimeInformation', $false)
            if ($null -eq $runtimeInfo) {
                $runtimeInfo = [Type]::GetType('System.Runtime.InteropServices.RuntimeInformation', $false)
            }
            if ($null -ne $runtimeInfo) {
                $prop = $runtimeInfo.GetProperty('OSArchitecture')
                if ($null -ne $prop) {
                    $arch = [string]$prop.GetValue($null, $null)
                }
            }
        } catch {
            $arch = $null
        }

        if ([string]::IsNullOrWhiteSpace($arch)) {
            if (-not [string]::IsNullOrWhiteSpace($env:PROCESSOR_ARCHITEW6432)) {
                $arch = $env:PROCESSOR_ARCHITEW6432
            } elseif (-not [string]::IsNullOrWhiteSpace($env:PROCESSOR_ARCHITECTURE)) {
                $arch = $env:PROCESSOR_ARCHITECTURE
            }
        }

        switch ($arch.Trim().ToUpperInvariant()) {
            'AMD64' { return 'amd64' }
            'X64'   { return 'amd64' }
            'ARM64' { return 'arm64' }
            'X86'   { return '386' }
            default { return $arch }
        }
    }

    function Enable-Tls12 {
        try {
            $current = [System.Net.ServicePointManager]::SecurityProtocol
            $tls12 = [System.Net.SecurityProtocolType]::Tls12
            if (($current -band $tls12) -eq 0) {
                [System.Net.ServicePointManager]::SecurityProtocol = $current -bor $tls12
            }
            if ([Enum]::GetNames([System.Net.SecurityProtocolType]) -contains 'Tls13') {
                $tls13 = [System.Net.SecurityProtocolType]::Tls13
                if (([System.Net.ServicePointManager]::SecurityProtocol -band $tls13) -eq 0) {
                    [System.Net.ServicePointManager]::SecurityProtocol = [System.Net.ServicePointManager]::SecurityProtocol -bor $tls13
                }
            }
        } catch {
            # Modern .NET / PowerShell 7 delegates TLS selection to the OS.
        }
    }

    function Invoke-Download {
        param(
            [Parameter(Mandatory = $true)][string]$Url,
            [Parameter(Mandatory = $true)][string]$Destination
        )

        $maxAttempts = 3
        $lastError = $null
        $previousProgress = $ProgressPreference
        $ProgressPreference = 'SilentlyContinue'

        try {
            for ($attempt = 1; $attempt -le $maxAttempts; $attempt++) {
                try {
                    if (Test-Path -LiteralPath $Destination) {
                        Remove-Item -LiteralPath $Destination -Force -ErrorAction SilentlyContinue
                    }

                    $params = @{
                        Uri        = $Url
                        OutFile    = $Destination
                        TimeoutSec = 60
                        ErrorAction = 'Stop'
                    }
                    if ($PSVersionTable.PSVersion.Major -lt 6) {
                        $params['UseBasicParsing'] = $true
                    }

                    Invoke-WebRequest @params | Out-Null
                    return
                } catch {
                    $lastError = $_
                    if ($attempt -lt $maxAttempts) {
                        Start-Sleep -Seconds 2
                    }
                }
            }
        } finally {
            $ProgressPreference = $previousProgress
        }

        Fail "download failed: $Url ($($lastError.Exception.Message))"
    }

    function Get-Sha256Hex {
        param([Parameter(Mandatory = $true)][string]$Path)
        $sha = [System.Security.Cryptography.SHA256]::Create()
        $stream = [System.IO.File]::OpenRead($Path)
        try {
            $hashBytes = $sha.ComputeHash($stream)
            return ([System.BitConverter]::ToString($hashBytes) -replace '-', '').ToLowerInvariant()
        } finally {
            $stream.Dispose()
            $sha.Dispose()
        }
    }

    function Get-ExpectedChecksum {
        param(
            [Parameter(Mandatory = $true)][string]$ChecksumsPath,
            [Parameter(Mandatory = $true)][string]$Asset
        )

        $lines = [System.IO.File]::ReadAllLines($ChecksumsPath)
        $matchesFound = [System.Collections.Generic.List[string]]::new()

        foreach ($line in $lines) {
            if ([string]::IsNullOrWhiteSpace($line)) {
                continue
            }
            if ($line -match '^\s*([0-9a-fA-F]{64})\s+\*?(.+?)\s*$') {
                $hash = $Matches[1].ToLowerInvariant()
                $name = $Matches[2]
                if ($name -ceq $Asset) {
                    $matchesFound.Add($hash)
                }
            }
        }

        if ($matchesFound.Count -ne 1) {
            Fail "expected exactly one checksum entry for $Asset, found $($matchesFound.Count)"
        }

        return $matchesFound[0]
    }

    function Move-FileAtomic {
        param(
            [Parameter(Mandatory = $true)][string]$Source,
            [Parameter(Mandatory = $true)][string]$Destination
        )

        if (-not ('RrsInstallNative.Kernel32' -as [type])) {
            Add-Type -Namespace 'RrsInstallNative' -Name 'Kernel32' -MemberDefinition @'
[DllImport("kernel32.dll", SetLastError = true, CharSet = CharSet.Unicode)]
public static extern bool MoveFileExW(string lpExistingFileName, string lpNewFileName, uint dwFlags);
'@
        }

        # MOVEFILE_REPLACE_EXISTING (0x1) | MOVEFILE_WRITE_THROUGH (0x8)
        $flags = [uint32]0x9
        $maxAttempts = 4
        $win32Error = 0

        for ($attempt = 1; $attempt -le $maxAttempts; $attempt++) {
            $ok = [RrsInstallNative.Kernel32]::MoveFileExW($Source, $Destination, $flags)
            if ($ok) {
                return
            }
            $win32Error = [System.Runtime.InteropServices.Marshal]::GetLastWin32Error()
            # Retry briefly on ERROR_ACCESS_DENIED (5) or ERROR_SHARING_VIOLATION (32),
            # which Windows Defender can trigger momentarily on freshly written binaries.
            if (($win32Error -eq 5 -or $win32Error -eq 32) -and $attempt -lt $maxAttempts) {
                Start-Sleep -Milliseconds (250 * $attempt)
                continue
            }
            break
        }

        $ex = [System.ComponentModel.Win32Exception]::new($win32Error)
        if ($win32Error -eq 5 -or $win32Error -eq 32) {
            Fail "cannot replace $Destination ($($ex.Message)); close any running rrs processes and retry"
        }
        Fail "cannot move the binary into place at $Destination ($($ex.Message))"
    }

    function Trim-TrailingSeparators {
        param([Parameter(Mandatory = $true)][string]$PathValue)
        if ($PathValue -match '^[A-Za-z]:[\\/]+$') {
            return $PathValue.Substring(0, 2) + '\'
        }
        return $PathValue.TrimEnd('\', '/')
    }

    function Test-IsFullyQualifiedPath {
        param([Parameter(Mandatory = $true)][string]$PathValue)
        return ($PathValue -match '^[A-Za-z]:[\\/]') -or ($PathValue -match '^\\\\[^\\/]+[\\/][^\\/]+')
    }

    function Normalize-PathEntry {
        param([string]$Entry)
        if ([string]::IsNullOrWhiteSpace($Entry)) {
            return ''
        }
        $trimmed = $Entry.Trim().Trim('"')
        if ([string]::IsNullOrWhiteSpace($trimmed)) {
            return ''
        }
        try {
            $expanded = [System.Environment]::ExpandEnvironmentVariables($trimmed)
            $full = [System.IO.Path]::GetFullPath($expanded)
            return Trim-TrailingSeparators $full
        } catch {
            return Trim-TrailingSeparators $trimmed
        }
    }

    function Test-PathContainsDir {
        param(
            [string]$PathValue,
            [Parameter(Mandatory = $true)][string]$Directory
        )

        if ([string]::IsNullOrEmpty($PathValue)) {
            return $false
        }

        $target = Normalize-PathEntry $Directory
        foreach ($entry in ($PathValue -split ';')) {
            $normalized = Normalize-PathEntry $entry
            if ($normalized -ne '' -and $normalized.Equals($target, [System.StringComparison]::OrdinalIgnoreCase)) {
                return $true
            }
        }
        return $false
    }

    function Broadcast-EnvironmentChange {
        try {
            if (-not ('RrsInstallNative.User32' -as [type])) {
                Add-Type -Namespace 'RrsInstallNative' -Name 'User32' -MemberDefinition @'
[DllImport("user32.dll", SetLastError = true, CharSet = CharSet.Unicode)]
public static extern IntPtr SendMessageTimeoutW(
    IntPtr hWnd,
    uint Msg,
    UIntPtr wParam,
    string lParam,
    uint fuFlags,
    uint uTimeout,
    out UIntPtr lpdwResult);
'@
            }

            $HWND_BROADCAST = [IntPtr]0xffff
            $WM_SETTINGCHANGE = [uint32]0x001A
            $SMTO_ABORTIFHUNG = [uint32]0x0002
            $result = [UIntPtr]::Zero
            [void][RrsInstallNative.User32]::SendMessageTimeoutW(
                $HWND_BROADCAST,
                $WM_SETTINGCHANGE,
                [UIntPtr]::Zero,
                'Environment',
                $SMTO_ABORTIFHUNG,
                5000,
                [ref]$result
            )
        } catch {
            # Non-fatal; new terminals still read the updated registry value.
        }
    }

    function Ensure-UserPathContains {
        param([Parameter(Mandatory = $true)][string]$Directory)

        $envKey = [Microsoft.Win32.Registry]::CurrentUser.OpenSubKey('Environment', $true)
        if ($null -eq $envKey) {
            $envKey = [Microsoft.Win32.Registry]::CurrentUser.CreateSubKey('Environment')
        }

        $updatedRegistry = $false
        try {
            $rawValue = $envKey.GetValue('Path', $null, [Microsoft.Win32.RegistryValueOptions]::DoNotExpandEnvironmentNames)
            $valueKind = [Microsoft.Win32.RegistryValueKind]::ExpandString
            if ($null -ne $rawValue) {
                $existingKind = $envKey.GetValueKind('Path')
                if ($existingKind -eq [Microsoft.Win32.RegistryValueKind]::String -or
                    $existingKind -eq [Microsoft.Win32.RegistryValueKind]::ExpandString) {
                    $valueKind = $existingKind
                }
                $currentUserPath = [string]$rawValue
            } else {
                $currentUserPath = ''
            }

            if (-not (Test-PathContainsDir -PathValue $currentUserPath -Directory $Directory)) {
                $newPath = if ([string]::IsNullOrWhiteSpace($currentUserPath)) {
                    $Directory
                } else {
                    $currentUserPath.TrimEnd(';') + ';' + $Directory
                }
                $envKey.SetValue('Path', $newPath, $valueKind)
                $updatedRegistry = $true
            }
        } finally {
            $envKey.Dispose()
        }

        if ($updatedRegistry) {
            Broadcast-EnvironmentChange
            Write-Log "added $Directory to your user PATH"
        }

        if (-not (Test-PathContainsDir -PathValue $env:Path -Directory $Directory)) {
            $env:Path = if ([string]::IsNullOrWhiteSpace($env:Path)) {
                $Directory
            } else {
                $env:Path.TrimEnd(';') + ';' + $Directory
            }
        }
    }

    if (-not (Test-IsWindowsPlatform)) {
        Fail "this installer supports Windows only; on Linux use install.sh"
    }

    $arch = Get-OSArchitecture
    if ($arch -ne 'amd64') {
        Fail "unsupported architecture '$arch'; Windows builds are currently available for amd64 only"
    }

    Enable-Tls12

    $releasesUrl = if (-not [string]::IsNullOrWhiteSpace($env:RRS_RELEASES_URL)) {
        $env:RRS_RELEASES_URL.TrimEnd('/')
    } else {
        "https://github.com/$Repository/releases"
    }

    $version = $env:RRS_VERSION
    if (-not [string]::IsNullOrWhiteSpace($version)) {
        $version = $version.Trim()
        if ($version -eq '.' -or $version.Contains('..') -or $version -notmatch '^[A-Za-z0-9._-]+$') {
            Fail "RRS_VERSION '$version' does not look like a release tag such as v0.0.1"
        }
        $downloadBase = "$releasesUrl/download/$version"
        Write-Log "installing pinned version $version"
    } else {
        $downloadBase = "$releasesUrl/latest/download"
        Write-Log "installing the latest release"
    }

    if (-not [string]::IsNullOrWhiteSpace($env:RRS_INSTALL_DIR)) {
        $installDir = $env:RRS_INSTALL_DIR.Trim()
        if (-not (Test-IsFullyQualifiedPath $installDir)) {
            Fail "RRS_INSTALL_DIR must be an absolute path (got '$installDir')"
        }
        $installDir = Trim-TrailingSeparators ([System.IO.Path]::GetFullPath($installDir))
    } else {
        $localAppData = [System.Environment]::GetFolderPath([System.Environment+SpecialFolder]::LocalApplicationData)
        if ([string]::IsNullOrWhiteSpace($localAppData)) {
            $localAppData = $env:LOCALAPPDATA
        }
        if ([string]::IsNullOrWhiteSpace($localAppData)) {
            Fail "could not determine LOCALAPPDATA; set RRS_INSTALL_DIR explicitly"
        }
        $installDir = Join-Path (Join-Path (Join-Path $localAppData 'Programs') 'rrs') 'bin'
    }

    $destination = Join-Path $installDir $BinaryName
    $workDir = Join-Path ([System.IO.Path]::GetTempPath()) ("rrs-install-" + [System.Guid]::NewGuid().ToString('N'))
    $stagedPath = $null

    try {
        [void][System.IO.Directory]::CreateDirectory($workDir)

        $downloadedBinary = Join-Path $workDir $AssetName
        $checksumsPath = Join-Path $workDir 'checksums.txt'

        Write-Log "downloading $AssetName and checksums.txt"
        Invoke-Download -Url "$downloadBase/$AssetName" -Destination $downloadedBinary
        Invoke-Download -Url "$downloadBase/checksums.txt" -Destination $checksumsPath

        $fileInfo = [System.IO.FileInfo]::new($downloadedBinary)
        if (-not $fileInfo.Exists -or $fileInfo.Length -le 0) {
            Fail "the downloaded binary is empty; the release may be broken"
        }

        $expectedHash = Get-ExpectedChecksum -ChecksumsPath $checksumsPath -Asset $AssetName
        $actualHash = Get-Sha256Hex -Path $downloadedBinary
        if ($actualHash -ne $expectedHash) {
            Fail "checksum mismatch for $AssetName (expected $expectedHash, got $actualHash)"
        }
        Write-Log "checksum verified"

        $alreadyInstalled = $false
        if (Test-Path -LiteralPath $destination) {
            $existing = Get-Item -LiteralPath $destination -Force
            if ($existing.PSIsContainer) {
                Fail "cannot install over directory $destination"
            }
            $existingHash = $null
            try {
                $existingHash = Get-Sha256Hex -Path $destination
            } catch {
                $existingHash = $null
            }
            if ($existingHash -eq $actualHash) {
                Write-Log "$BinaryName is already installed at $destination with this exact version"
                $alreadyInstalled = $true
            } else {
                Write-Log "replacing the existing file at $destination"
            }
        }

        if (-not $alreadyInstalled) {
            if (-not (Test-Path -LiteralPath $installDir -PathType Container)) {
                if (Test-Path -LiteralPath $installDir) {
                    Fail "cannot create install directory $installDir because a file exists at that path"
                }
                [void][System.IO.Directory]::CreateDirectory($installDir)
                Write-Log "created $installDir"
            }

            # Stage inside the install directory so the final move is an atomic rename on the same volume.
            $stagedPath = Join-Path $installDir (".rrs." + [System.Guid]::NewGuid().ToString('N') + ".tmp")
            [System.IO.File]::Copy($downloadedBinary, $stagedPath, $true)
            Move-FileAtomic -Source $stagedPath -Destination $destination
            $stagedPath = $null

            try {
                $versionOutput = & $destination --version 2>$null
                $exitCode = $LASTEXITCODE
            } catch {
                Fail "installed $BinaryName to $destination but could not execute it to confirm the version ($($_.Exception.Message))"
            }
            $installedVersion = if ($null -ne $versionOutput) {
                (($versionOutput | ForEach-Object { [string]$_ }) -join "`n").Trim()
            } else {
                ''
            }
            if ($exitCode -ne 0 -or [string]::IsNullOrWhiteSpace($installedVersion)) {
                Fail "installed $BinaryName to $destination but could not execute it to confirm the version"
            }
            Write-Log "installed $BinaryName $installedVersion to $destination"
        }

        if ($env:RRS_NO_MODIFY_PATH -ne '1') {
            Ensure-UserPathContains -Directory $installDir
        } elseif (-not (Test-PathContainsDir -PathValue $env:Path -Directory $installDir)) {
            Write-Warn "$installDir is not in your PATH (RRS_NO_MODIFY_PATH=1)"
        }
    } finally {
        if ($null -ne $stagedPath -and (Test-Path -LiteralPath $stagedPath)) {
            Remove-Item -LiteralPath $stagedPath -Force -ErrorAction SilentlyContinue
        }
        if (Test-Path -LiteralPath $workDir) {
            Remove-Item -LiteralPath $workDir -Recurse -Force -ErrorAction SilentlyContinue
        }
    }
}
