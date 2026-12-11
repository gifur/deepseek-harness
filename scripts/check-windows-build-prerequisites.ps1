#Requires -Version 7.2
<#
.SYNOPSIS
Check Windows prerequisites and download dependencies without installing them.
.DESCRIPTION
Copy this script beside package.json and preferably pnpm-lock.yaml. No project
scripts run. Downloads use a fresh temporary npm cache and are removed afterwards.
PASS confirms only the named probe; installation and compilation remain unverified.
Exit 0 means no probe failed (warnings/skips may remain); exit 1 means a failed probe.
.PARAMETER ProjectPath
Directory containing manifests. Defaults to the script directory, then its parent.
.PARAMETER NpmRegistry
Optional HTTP(S) registry override for this run. Otherwise npm config is inherited.
Scope-specific registry settings in .npmrc still take precedence for scoped packages.
.PARAMETER AllPackages
Download every unique lockfile package, including other platforms' optional packages.
This can transfer many gigabytes. Without it, check a build-tool/native-package sample
and every explicit tarball URL. This is not a pnpm install or an offline package store.
.PARAMETER Package
Limit downloads to package names from the lockfile, for example -Package typescript,xlsx.
.PARAMETER Desktop
Require Visual C++ and the Windows SDK; probe the pinned Electron release archive.
Other Desktop payloads, signing and installer tooling require separate qualification.
.PARAMETER DownloadUrl
Additional HTTPS downloads to probe by reading one byte with a bounded streaming GET.
.PARAMETER ReportPath
Optional JSON output file. Console output is still produced; existing files are refused.
.EXAMPLE
pwsh -NoProfile -File ./check-windows-build-prerequisites.ps1 -NpmRegistry https://npm.example.internal/ -ReportPath ./preflight.json
.EXAMPLE
pwsh -NoProfile -File ./check-windows-build-prerequisites.ps1 -AllPackages -Desktop
#>
[CmdletBinding()]
param(
  [string] $ProjectPath,
  [uri] $NpmRegistry,
  [uri[]] $DownloadUrl = @(),
  [string[]] $Package = @(),
  [switch] $AllPackages,
  [switch] $Desktop,
  [switch] $SkipNetwork,
  [switch] $SkipTools,
  [switch] $Json,
  [string] $ReportPath,
  [ValidateRange(1, 600)] [int] $TimeoutSeconds = 30,
  [ValidateRange(1, 3600)] [int] $PackageTimeoutSeconds = 180
)

$ErrorActionPreference = 'Stop'
$PSNativeCommandUseErrorActionPreference = $false
$checks = [Collections.Generic.List[object]]::new()
$network = [Collections.Generic.List[object]]::new()
$dependencies = [Collections.Generic.List[object]]::new()

function Protect-Text([string] $text) {
  $text = $text -replace '(?i)(https?://)[^\s/@]+(?::[^\s/@]*)?@', '$1[redacted]@'
  $text = $text -replace '(?i)([?&](?:token|key|sig|signature|password|auth)[^=\s]*=)[^&\s]+', '$1[redacted]'
  return ($text -replace '(?im)((?:_authToken|_auth|password|authorization)\s*[=:]\s*)[^\r\n]+', '$1[redacted]')
}

function Add-Check($list, [string] $name, [string] $status, [string] $detail) {
  $list.Add([pscustomobject]@{ name = $name; status = $status; detail = (Protect-Text $detail) })
}

# Use a child PowerShell for .cmd/.ps1 shims; JSON arguments never become shell syntax.
# Kill the owned process tree on timeout and await exit before disposing its handles.
function Invoke-Tool([string] $name, [string[]] $arguments, [int] $seconds = $TimeoutSeconds) {
  $command = Get-Command $name -ErrorAction SilentlyContinue | Select-Object -First 1
  if ($null -eq $command) { return [pscustomobject]@{ code = -1; text = "$name was not found on PATH." } }
  $payload = @{ path = $command.Source; arguments = @($arguments) } | ConvertTo-Json -Compress
  $encoded = [Convert]::ToBase64String([Text.Encoding]::UTF8.GetBytes($payload))
  $childCode = "`$p = [Text.Encoding]::UTF8.GetString([Convert]::FromBase64String('$encoded')) | ConvertFrom-Json; & `$p.path @(`$p.arguments); if (`$null -ne `$LASTEXITCODE) { exit `$LASTEXITCODE }"
  $info = [Diagnostics.ProcessStartInfo]::new((Join-Path $PSHOME 'pwsh.exe'))
  $info.UseShellExecute = $false
  $info.CreateNoWindow = $true
  $info.RedirectStandardOutput = $true
  $info.RedirectStandardError = $true
  $info.WorkingDirectory = $root
  foreach ($arg in @('-NoProfile', '-NonInteractive', '-EncodedCommand', [Convert]::ToBase64String([Text.Encoding]::Unicode.GetBytes($childCode)))) {
    $info.ArgumentList.Add($arg)
  }
  # Version checks must not let Corepack or pnpm bootstrap a missing package manager.
  $info.Environment['COREPACK_ENABLE_NETWORK'] = '0'
  $info.Environment['COREPACK_ENABLE_DOWNLOAD_PROMPT'] = '0'
  $info.Environment['npm_config_manage_package_manager_versions'] = 'false'
  $process = [Diagnostics.Process]::new()
  $process.StartInfo = $info
  try {
    $null = $process.Start()
    $stdout = $process.StandardOutput.ReadToEndAsync()
    $stderr = $process.StandardError.ReadToEndAsync()
    if (-not $process.WaitForExit($seconds * 1000)) {
      $process.Kill($true)
      $process.WaitForExit()
      return [pscustomobject]@{ code = -2; text = "Timed out after $seconds seconds; check proxy, DNS, TLS certificates or registry authentication."; errorText = '' }
    }
    return [pscustomobject]@{ code = $process.ExitCode; text = $stdout.GetAwaiter().GetResult().Trim(); errorText = $stderr.GetAwaiter().GetResult().Trim() }
  } catch {
    return [pscustomobject]@{ code = -1; text = $_.Exception.Message; errorText = '' }
  } finally { $process.Dispose() }
}

function Test-NodeRange([string] $actual, [string] $range) {
  if ($actual -notmatch '^v?(\d+\.\d+\.\d+)$') { throw "Cannot compare Node version '$actual'. Stable Node is required." }
  $version = [version]$Matches[1]
  foreach ($clause in ($range -split '\s*\|\|\s*')) {
    if ($clause -notmatch '^(\^|>=)?(\d+\.\d+\.\d+)$') {
      throw "Unsupported Node engine expression '$range'; inspect engines.node manually. This script supports ^x.y.z and >=x.y.z alternatives."
    }
    $operator = $Matches[1]
    $minimum = [version]$Matches[2]
    if ($operator -eq '^' -and $version -ge $minimum -and $version.Major -eq $minimum.Major) { return $true }
    if ($operator -eq '>=' -and $version -ge $minimum) { return $true }
    if ($operator -eq '' -and $version -eq $minimum) { return $true }
  }
  return $false
}

function Read-Dependencies([string] $lockPath, $manifest) {
  if (-not (Test-Path -LiteralPath $lockPath)) {
    $status = 'WARN'
    if ($AllPackages) { $status = 'FAIL' }
    Add-Check $checks 'Lockfile' $status 'pnpm-lock.yaml missing; package.json only covers direct external dependencies, and ranges are not exact versions.'
    foreach ($section in @('dependencies', 'devDependencies', 'optionalDependencies')) {
      foreach ($entry in $manifest.$section.PSObject.Properties) {
        if ($entry.Value -match '^(workspace:|link:|file:)') { continue }
        $spec = "$($entry.Name)@$($entry.Value)"
        if ($entry.Value -match '^https?://') { $spec = $entry.Value }
        $dependencies.Add([pscustomobject]@{ name = $entry.Name; spec = $spec; integrity = $null })
      }
    }
    return
  }
  $lines = Get-Content -LiteralPath $lockPath
  if ($lines[0] -notmatch "^lockfileVersion: ['`"]?9\.0['`"]?$") { throw 'Only pnpm lockfileVersion 9.0 is supported; use a matching script or inspect the lockfile manually.' }
  $inside = $false
  $entry = $null
  foreach ($line in $lines) {
    if ($line -eq 'packages:') { $inside = $true; continue }
    if (-not $inside) { continue }
    if ($line -match '^\S') { break }
    if ($line -match '^  (\S.+):\s*$') {
      $key = $Matches[1].Trim("'", '"')
      if ($key -notmatch '^(.+)@(.+)$') { throw "Unsupported lockfile package identity: $key" }
      $entry = [pscustomobject]@{ name = $Matches[1]; spec = $key; integrity = $null }
      $version = $Matches[2]
      if ($version -match '^https?://') { $entry.spec = $version }
      elseif ($version -notmatch '^\d+\.\d+\.\d+(?:[-+][\w.+-]+)?$') { throw "Unsupported lockfile package identity: $key" }
      $dependencies.Add($entry)
    }
    if ($null -ne $entry -and $line -match '\btarball:\s*([^,}\s]+)') {
      $tarball = $Matches[1].Trim("'", '"')
      if ($tarball -notmatch '^https?://') { throw "Unsupported relative tarball URL for $($entry.name): $tarball" }
      $entry.spec = $tarball
    }
    if ($null -ne $entry -and $line -match '\bintegrity:\s*([^,}\s]+)') { $entry.integrity = $Matches[1].Trim("'", '"') }
  }
  if ($dependencies.Count -eq 0) { throw 'No package records found in pnpm-lock.yaml; refusing an empty dependency check.' }
  Add-Check $checks 'Lockfile' 'PASS' "Read $($dependencies.Count) package records from $lockPath."
}

function Test-Download([uri] $uri, [string] $name) {
  if (-not $uri.IsAbsoluteUri -or $uri.Scheme -notin @('https', 'http')) {
    Add-Check $network $name 'FAIL' 'Download URL must be absolute HTTP(S).'
    return
  }
  $handler = [Net.Http.HttpClientHandler]::new()
  $client = [Net.Http.HttpClient]::new($handler)
  $deadline = [Threading.CancellationTokenSource]::new([TimeSpan]::FromSeconds($TimeoutSeconds))
  $request = [Net.Http.HttpRequestMessage]::new([Net.Http.HttpMethod]::Get, $uri)
  $request.Headers.Range = [Net.Http.Headers.RangeHeaderValue]::new(0, 0)
  $response = $null
  $stream = $null
  try {
    $response = $client.SendAsync($request, [Net.Http.HttpCompletionOption]::ResponseHeadersRead, $deadline.Token).GetAwaiter().GetResult()
    $null = $response.EnsureSuccessStatusCode()
    $stream = $response.Content.ReadAsStreamAsync($deadline.Token).GetAwaiter().GetResult()
    $buffer = [byte[]]::new(1)
    $read = $stream.ReadAsync($buffer, 0, 1, $deadline.Token).GetAwaiter().GetResult()
    if ($read -ne 1) { throw 'Empty response body.' }
    Add-Check $network $name 'PASS' "$uri -> $($response.RequestMessage.RequestUri); HTTP $([int]$response.StatusCode), first byte received (full archive not verified)."
  } catch {
    Add-Check $network $name 'FAIL' "$uri : $($_.Exception.Message) Direct HTTP uses PowerShell/.NET trust and proxy settings, which can differ from npm."
  } finally {
    if ($null -ne $stream) { $stream.Dispose() }
    if ($null -ne $response) { $response.Dispose() }
    $request.Dispose()
    $client.Dispose()
    $handler.Dispose()
    $deadline.Dispose()
  }
}

$root = $PSScriptRoot
$registry = $null
$selected = @()
try {
  if ($ProjectPath) { $root = (Resolve-Path -LiteralPath $ProjectPath).Path }
  elseif (-not (Test-Path -LiteralPath (Join-Path $root 'package.json'))) { $root = Split-Path -Parent $root }
  $manifest = Get-Content -Raw -LiteralPath (Join-Path $root 'package.json') | ConvertFrom-Json
  if (-not $manifest.engines.node -or $manifest.packageManager -notmatch '^pnpm@(\d+\.\d+\.\d+)(?:\+.*)?$') {
    throw 'package.json must declare engines.node and a pnpm@x.y.z packageManager pin.'
  }
  $pnpmVersion = $Matches[1]
  Add-Check $checks 'Operating system' 'PASS' ([Runtime.InteropServices.RuntimeInformation]::OSDescription)
  if (-not $IsWindows) { Add-Check $checks 'Windows support' 'FAIL' 'Run this preflight under native Windows PowerShell 7.2+.' }
  Add-Check $checks 'PowerShell' 'PASS' "$($PSVersionTable.PSVersion)"
  Read-Dependencies (Join-Path $root 'pnpm-lock.yaml') $manifest
  $dependencies = @($dependencies | Sort-Object spec -Unique)
  $sample = @('typescript', 'pnpm', 'tsx', 'tsdown', 'vite', 'esbuild', 'electron', 'electron-builder', 'node-pty', 'koffi', 'sharp', 'node-api-headers', '@deepseek-ai/libreoffice-kit', '@deepseek-ai/libreoffice-kit-win32-x64')
  $selected = @($dependencies | Where-Object {
    if ($Package.Count -gt 0) { $_.name -in $Package -or $_.spec -in $Package }
    else { $AllPackages -or $_.name -in $sample -or $_.name -match '(win32|windows).*(x64|arm64)|^@types/node$' -or $_.spec -match '^https?://' }
  })
  if ($Package.Count -gt 0) {
    $missingPackages = @($Package | Where-Object { $_ -notin $selected.name -and $_ -notin $selected.spec })
    if ($missingPackages.Count -gt 0) { Add-Check $checks 'Package filter' 'FAIL' "Not found in the lockfile: $($missingPackages -join ', ')" }
  }
  if ($selected.Count -eq 0) { $selected = @($dependencies | Select-Object -First 5) }

  if (-not $SkipTools) {
    $node = Invoke-Tool 'node' @('--version')
    $validNode = $false
    if ($node.code -eq 0) { $validNode = Test-NodeRange $node.text $manifest.engines.node }
    $status = 'FAIL'
    if ($validNode) { $status = 'PASS' }
    Add-Check $checks 'Node.js' $status "$($node.text); required: $($manifest.engines.node)"
    if ($validNode) {
      $feature = Invoke-Tool 'node' @('-p', 'JSON.stringify({arch:process.arch,typescript:process.features.typescript})')
      $features = $null
      if ($feature.code -eq 0) { $features = $feature.text | ConvertFrom-Json }
      $status = 'FAIL'
      if ($features.typescript) { $status = 'PASS' }
      Add-Check $checks 'Node TypeScript support' $status "$($feature.text); remove --no-experimental-strip-types from NODE_OPTIONS if disabled."
      Add-Check $checks 'Node architecture' 'INFO' "$($features.arch); matches the native packages needed by this Node process."
    }
    foreach ($tool in @('npm', 'pnpm', 'git')) {
      $found = Invoke-Tool $tool @('--version')
      $status = 'PASS'
      if ($found.code -ne 0 -or ($tool -eq 'pnpm' -and $found.text -ne $pnpmVersion)) { $status = 'FAIL' }
      if ($tool -eq 'git' -and $found.text -match '(\d+\.\d+\.\d+)' -and [version]$Matches[1] -lt [version]'2.26.0') { $status = 'FAIL' }
      Add-Check $checks $tool $status "$($found.text)$(if ($tool -eq 'pnpm') { "; required: $pnpmVersion. Install this exact version through an approved source." })"
    }
    $vs = $null
    if (${env:ProgramFiles(x86)}) {
      $vswhere = Join-Path ${env:ProgramFiles(x86)} 'Microsoft Visual Studio/Installer/vswhere.exe'
      if (Test-Path -LiteralPath $vswhere) {
        $found = Invoke-Tool $vswhere @('-latest', '-products', '*', '-requires', 'Microsoft.VisualStudio.Component.VC.Tools.x86.x64', '-property', 'installationPath')
        if ($found.code -eq 0 -and $found.text) { $vs = $found.text }
      }
    }
    $optionalStatus = 'OPTIONAL'
    if ($Desktop) { $optionalStatus = 'FAIL' }
    $status = $optionalStatus
    if ($vs -and (Test-Path -LiteralPath (Join-Path $vs 'VC/Auxiliary/Build/vcvarsall.bat'))) { $status = 'PASS' }
    Add-Check $checks 'Visual C++ Build Tools' $status "$vs; x86/x64 C++ tools are needed for Desktop native addons or source fallback; detection does not compile a program."
    $sdk = @()
    if (${env:ProgramFiles(x86)}) {
      $sdkRoot = Join-Path ${env:ProgramFiles(x86)} 'Windows Kits/10/Include'
      if (Test-Path -LiteralPath $sdkRoot) { $sdk = @(Get-ChildItem -LiteralPath $sdkRoot -Directory | Where-Object { Test-Path -LiteralPath (Join-Path $_.FullName 'um/Windows.h') }) }
    }
    $status = $optionalStatus
    if ($sdk.Count -gt 0) { $status = 'PASS' }
    Add-Check $checks 'Windows SDK headers' $status "$($sdk.Name -join ', '); Desktop also needs SDK libraries and a working MSVC developer environment."
    $python = Invoke-Tool 'python' @('--version')
    $status = 'OPTIONAL'
    if ($python.code -eq 0) { $status = 'PASS' }
    Add-Check $checks 'Python' $status "$($python.text); needed for Python SDK work and some native source builds."
    $drive = Get-PSDrive -Name ([IO.Path]::GetPathRoot($root).TrimEnd('\').TrimEnd(':')) -ErrorAction SilentlyContinue
    if ($null -ne $drive.Free) { Add-Check $checks 'Available disk' 'INFO' "$([math]::Round($drive.Free / 1GB, 1)) GiB free; dependency archives, extraction and build outputs need additional space." }
  }

  Add-Check $checks 'Build qualification' 'WARN' 'Installation, native compilation and pnpm run build have not run. After probes pass, validate a full checkout with pnpm install --frozen-lockfile and pnpm run build.'
  if (-not $AllPackages) { Add-Check $checks 'Download coverage' 'WARN' "Sample selects $($selected.Count)/$($dependencies.Count) locked packages. Use -AllPackages to download every record (including other platforms)." }
  if ($SkipNetwork) {
    Add-Check $checks 'Network coverage' 'SKIP' 'Network probes disabled; download access is unverified.'
  } else {
    $npmConfig = Invoke-Tool 'npm' @('config', 'list', '--json')
    if ($npmConfig.code -ne 0) { throw "Cannot read npm configuration: $($npmConfig.text) $($npmConfig.errorText)" }
    $config = $npmConfig.text | ConvertFrom-Json
    $registry = $config.registry
    if ($null -ne $NpmRegistry) { $registry = $NpmRegistry.AbsoluteUri }
    $registryUri = [uri]$registry
    if (-not $registryUri.IsAbsoluteUri -or $registryUri.Scheme -notin @('http', 'https')) { throw 'NpmRegistry must be an absolute HTTP(S) URL.' }
    Add-Check $checks 'npm registry' 'INFO' $registry
    foreach ($entry in $config.PSObject.Properties | Where-Object { $_.Name -match '^@.+:registry$|^(proxy|https-proxy|cafile|strict-ssl|offline)$' }) {
      Add-Check $checks "npm $($entry.Name)" 'INFO' "$($entry.Value)"
    }
    foreach ($key in @('HTTP_PROXY', 'HTTPS_PROXY', 'NO_PROXY', 'NODE_EXTRA_CA_CERTS', 'ELECTRON_MIRROR', 'ELECTRON_CUSTOM_DIR', 'ELECTRON_CUSTOM_FILENAME')) {
      $value = [Environment]::GetEnvironmentVariable($key)
      if ($value) { Add-Check $checks $key 'INFO' $value }
    }
    if ($config.'strict-ssl' -eq $false -or $env:NODE_TLS_REJECT_UNAUTHORIZED -eq '0') {
      Add-Check $checks 'TLS verification' 'WARN' 'TLS verification is disabled in npm or Node. A passing probe does not confirm certificate trust; configure your internal CA.'
    }
    $scratch = New-Item -ItemType Directory -Path (Join-Path ([IO.Path]::GetTempPath()) "dsh-preflight-$([guid]::NewGuid())")
    try {
      $common = @("--registry=$registry", "--cache=$(Join-Path $scratch.FullName 'cache')", '--prefer-online', '--offline=false', '--ignore-scripts', '--audit=false', '--fund=false', '--fetch-retries=0', "--fetch-timeout=$($TimeoutSeconds * 1000)")
      $index = 0
      foreach ($dependency in $selected) {
        $index++
        if (-not $Json) { Write-Host "[$index/$($selected.Count)] Downloading $(Protect-Text $dependency.spec)" }
        $destination = New-Item -ItemType Directory -Path (Join-Path $scratch.FullName "package-$index")
        $scopedRegistry = @()
        if ($dependency.name -match '^(@[^/]+)/' -and $null -ne $NpmRegistry) { $scopedRegistry = @("--$($Matches[1]):registry=$registry") }
        $download = Invoke-Tool 'npm' (@('pack', $dependency.spec, '--json', "--pack-destination=$($destination.FullName)") + $common + $scopedRegistry) $PackageTimeoutSeconds
        if ($download.code -ne 0) {
          Add-Check $network $dependency.spec 'FAIL' "$($download.text) $($download.errorText)"
        } else {
          try {
            $parsed = $download.text | ConvertFrom-Json
            $packed = @($parsed.PSObject.Properties | Where-Object { $null -ne $_.Value.filename } | ForEach-Object Value)
            if ($null -ne $parsed.filename) { $packed = @($parsed) }
            if ($packed.Count -ne 1 -or -not $packed[0].filename -or -not (Test-Path -LiteralPath (Join-Path $destination.FullName $packed[0].filename))) { throw 'npm pack did not produce exactly one archive.' }
            if ($dependency.integrity -and $packed[0].integrity -ne $dependency.integrity) { throw 'Downloaded archive integrity differs from pnpm-lock.yaml.' }
            Add-Check $network $dependency.spec 'PASS' "Downloaded full archive: $($packed[0].size) bytes; integrity $($packed[0].integrity)."
          } catch { Add-Check $network $dependency.spec 'FAIL' "Cannot verify npm pack output: $($_.Exception.Message)" }
        }
      }
    } finally {
      $resolved = [IO.Path]::GetFullPath($scratch.FullName)
      if (-not $resolved.StartsWith([IO.Path]::GetTempPath(), [StringComparison]::OrdinalIgnoreCase) -or -not $scratch.Name.StartsWith('dsh-preflight-')) {
        throw "Refusing cleanup outside the owned temporary directory: $resolved"
      }
      Remove-Item -LiteralPath $resolved -Recurse -Force
    }
    foreach ($url in $DownloadUrl) {
      if ($url.Scheme -ne 'https') { Add-Check $network 'Additional download' 'FAIL' "$url : download URLs must use HTTPS." }
      else { Test-Download $url 'Additional download' }
    }
    if ($Desktop) {
      $electron = @($dependencies | Where-Object { $_.name -eq 'electron' })
      if ($electron.Count -ne 1 -or $electron[0].spec -notmatch '^electron@(\d+\.\d+\.\d+)$') {
        Add-Check $network 'Electron archive' 'FAIL' 'Need one exact electron version from pnpm-lock.yaml.'
      } elseif ($env:ELECTRON_MIRROR -or $env:ELECTRON_CUSTOM_DIR -or $env:ELECTRON_CUSTOM_FILENAME) {
        Add-Check $network 'Electron archive' 'WARN' 'Custom Electron mirror settings detected. Supply its exact release archive with -DownloadUrl; automatic upstream probing is skipped.'
      } else {
        $electronVersion = $Matches[1]
        $architecture = Invoke-Tool 'node' @('-p', 'process.arch')
        if ($architecture.code -ne 0) { Add-Check $network 'Electron archive' 'FAIL' 'Cannot determine Node architecture.' }
        else { Test-Download ([uri]"https://github.com/electron/electron/releases/download/v$electronVersion/electron-v$electronVersion-win32-$($architecture.text).zip") 'Electron archive' }
      }
      Add-Check $checks 'Desktop payload coverage' 'WARN' 'Node/Python runtimes, wheels, installer helpers, signing and runtime download caches are not covered. Use exact -DownloadUrl inputs and qualify the intended Desktop packaging command separately.'
    }
  }
} catch { Add-Check $checks 'Preflight' 'FAIL' $_.Exception.Message }

$exitCode = 0
if (@($checks | Where-Object status -eq 'FAIL').Count -gt 0 -or @($network | Where-Object status -eq 'FAIL').Count -gt 0) { $exitCode = 1 }
$nodeRequirement = $null
if ($null -ne $manifest) { $nodeRequirement = $manifest.engines.node }
$report = [pscustomobject]@{
  platform = 'Windows'; repository = $root; timestamp = [DateTimeOffset]::Now.ToString('o')
  requirements = @{ node = $nodeRequirement; pnpm = $pnpmVersion }
  registry = (Protect-Text $registry)
  packageSelection = @{ total = @($dependencies).Count; selected = $selected.Count; allPackages = [bool]$AllPackages; filter = @($Package) }
  dependencies = @($selected | ForEach-Object { @{ name = $_.name; spec = (Protect-Text $_.spec) } })
  checks = @($checks); network = @($network); buildVerified = $false; exitCode = $exitCode
}
$serialized = $report | ConvertTo-Json -Depth 8
if ($ReportPath) {
  try {
    $file = [IO.File]::Open([IO.Path]::GetFullPath($ReportPath), [IO.FileMode]::CreateNew, [IO.FileAccess]::Write)
    try {
      $bytes = [Text.Encoding]::UTF8.GetBytes($serialized + "`n")
      $file.Write($bytes)
    } finally { $file.Dispose() }
  } catch {
    Add-Check $checks 'Report file' 'FAIL' "Cannot create $ReportPath : $($_.Exception.Message)"
    $exitCode = 1
    $report.exitCode = 1
    $report.checks = @($checks)
    $serialized = $report | ConvertTo-Json -Depth 8
  }
}
if ($Json) { Write-Output $serialized }
else {
  Write-Output "DSH Windows build preflight: $root"
  foreach ($check in @($checks) + @($network)) { Write-Output ('{0,-8} {1}: {2}' -f $check.status, $check.name, $check.detail) }
  Write-Output "Exit code: $exitCode (0 = no failed probe; warnings and skipped checks can remain). Build verified: false."
}
exit $exitCode
