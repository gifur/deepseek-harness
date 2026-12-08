[CmdletBinding()]
param(
  [Parameter()]
  [uri] $NpmRegistry,
  [Parameter()]
  [uri[]] $DownloadUrl = @(),
  [Parameter()]
  [switch] $SkipNetwork,
  [Parameter()]
  [switch] $SkipTools,
  [Parameter()]
  [switch] $Json
)

$ErrorActionPreference = 'Stop'

function Add-Check([System.Collections.Generic.List[object]] $checks, [string] $name, [string] $status, [string] $detail) {
  $checks.Add([pscustomobject]@{ name = $name; status = $status; detail = $detail })
}

function Get-CommandVersion([string] $name, [string[]] $arguments) {
  $command = Get-Command $name -ErrorAction SilentlyContinue | Select-Object -First 1
  if ($null -eq $command) { return $null }
  try {
    $output = & $command.Source @arguments 2>&1
    if ($LASTEXITCODE -ne 0) { return $null }
    return (($output | Select-Object -First 1).ToString().Trim())
  } catch {
    return $null
  }
}

function Test-MinimumVersion([string] $actual, [version] $minimum) {
  if ($actual -notmatch '(\d+\.\d+(?:\.\d+)?)') { return $false }
  try { return [version]$Matches[1] -ge $minimum } catch { return $false }
}

function Invoke-HttpGet([uri] $uri, [switch] $Range) {
  $handler = [Net.Http.HttpClientHandler]::new()
  $handler.AllowAutoRedirect = $true
  $client = [Net.Http.HttpClient]::new($handler)
  $client.Timeout = [TimeSpan]::FromSeconds(15)
  $request = [Net.Http.HttpRequestMessage]::new([Net.Http.HttpMethod]::Get, $uri)
  if ($Range) { $request.Headers.Range = [Net.Http.Headers.RangeHeaderValue]::new(0, 0) }
  try {
    $response = $client.SendAsync($request, [Net.Http.HttpCompletionOption]::ResponseContentRead).GetAwaiter().GetResult()
    return $response
  } finally {
    $request.Dispose()
    $client.Dispose()
  }
}

function Test-Download([uri] $uri) {
  try {
    $response = Invoke-HttpGet $uri -Range
    try {
      return [pscustomobject]@{
        status = if ($response.IsSuccessStatusCode) { 'PASS' } else { 'FAIL' }
        detail = "HTTP $([int]$response.StatusCode) $($response.ReasonPhrase)"
      }
    } finally { $response.Dispose() }
  } catch {
    return [pscustomobject]@{ status = 'FAIL'; detail = $_.Exception.Message }
  }
}

function Get-LockedTypeScriptVersion([string] $root) {
  $lock = Get-Content -Raw (Join-Path $root 'pnpm-lock.yaml')
  if ($lock -match '(?m)^  typescript@(\d+\.\d+\.\d+):\s*$') { return $Matches[1] }
  throw 'Could not find the locked TypeScript version in pnpm-lock.yaml.'
}

function Get-PinnedPnpmVersion([string] $root) {
  $package = Get-Content -Raw (Join-Path $root 'package.json') | ConvertFrom-Json
  if ($package.packageManager -notmatch '^pnpm@(\d+\.\d+\.\d+)$') {
    throw 'Could not find a pnpm packageManager pin in package.json.'
  }
  return $Matches[1]
}

$root = Split-Path -Parent $PSScriptRoot
$checks = [System.Collections.Generic.List[object]]::new()
$network = [System.Collections.Generic.List[object]]::new()
$exitCode = 0

if ($env:OS -ne 'Windows_NT') {
  Add-Check $checks 'Operating system' 'FAIL' 'This preflight supports Windows only.'
  $exitCode = 1
} else {
  Add-Check $checks 'Operating system' 'PASS' ([System.Runtime.InteropServices.RuntimeInformation]::OSDescription)
}

if (-not $SkipTools) {
  $node = Get-CommandVersion 'node' @('--version')
  if ($null -eq $node) {
    Add-Check $checks 'Node.js' 'FAIL' 'Not found or could not report a version; install Node.js 24.9.0 or newer.'
    $exitCode = 1
  } elseif (Test-MinimumVersion $node ([version]'24.9.0')) {
    Add-Check $checks 'Node.js' 'PASS' "$node (minimum v24.9.0)"
  } else {
    Add-Check $checks 'Node.js' 'FAIL' "$node is below the required v24.9.0."
    $exitCode = 1
  }

  $corepack = Get-CommandVersion 'corepack' @('--version')
  Add-Check $checks 'Corepack' $(if ($null -eq $corepack) { 'WARN' } else { 'PASS' }) $(if ($null -eq $corepack) { 'Not found; install pnpm 11.28.5 by another approved method.' } else { $corepack })

  $pnpm = Get-CommandVersion 'pnpm' @('--version')
  $expectedPnpm = Get-PinnedPnpmVersion $root
  if ($pnpm -eq $expectedPnpm) {
    Add-Check $checks 'pnpm' 'PASS' "$pnpm (repository pin)"
  } else {
    Add-Check $checks 'pnpm' 'FAIL' "Found '$pnpm'; repository requires $expectedPnpm. Run corepack pnpm --version after corepack enable."
    $exitCode = 1
  }

  $git = Get-CommandVersion 'git' @('--version')
  if ($null -ne $git -and (Test-MinimumVersion $git ([version]'2.26.0'))) {
    Add-Check $checks 'Git' 'PASS' $git
  } else {
    Add-Check $checks 'Git' 'FAIL' "Found '$git'; Git 2.26 or newer is required."
    $exitCode = 1
  }

  $vswhere = Join-Path ${env:ProgramFiles(x86)} 'Microsoft Visual Studio\Installer\vswhere.exe'
  $buildTools = if (Test-Path $vswhere) {
    & $vswhere -latest -products '*' -requires Microsoft.VisualStudio.Component.VC.Tools.x86.x64 -property installationVersion 2>$null
  } else { $null }
  Add-Check $checks 'Visual C++ Build Tools' $(if ($buildTools) { 'PASS' } else { 'OPTIONAL' }) $(if ($buildTools) { "Visual Studio $buildTools" } else { 'Needed only if a native dependency must compile from source; prebuilt native packages are used otherwise.' })

  $python = Get-CommandVersion 'python' @('--version')
  Add-Check $checks 'Python' $(if ($python) { 'PASS' } else { 'OPTIONAL' }) $(if ($python) { $python } else { 'Not required for the TypeScript/Web build; needed for Python SDK work.' })
}

if (-not $SkipNetwork) {
  if ($null -ne $NpmRegistry) {
    if ($NpmRegistry.Scheme -notin @('http', 'https')) { throw 'NpmRegistry must use HTTP or HTTPS.' }
    $registry = [uri]($NpmRegistry.AbsoluteUri.TrimEnd('/') + '/')
    $version = Get-LockedTypeScriptVersion $root
    $metadataUri = [uri]::new($registry, "typescript/$version")
    try {
      $metadataResponse = Invoke-HttpGet $metadataUri
      try {
        if (-not $metadataResponse.IsSuccessStatusCode) { throw "HTTP $([int]$metadataResponse.StatusCode) $($metadataResponse.ReasonPhrase)" }
        $metadata = $metadataResponse.Content.ReadAsStringAsync().GetAwaiter().GetResult() | ConvertFrom-Json
        if (-not $metadata.dist.tarball) { throw 'Metadata response has no dist.tarball URL.' }
        $network.Add([pscustomobject]@{ name = 'npm metadata'; status = 'PASS'; detail = "$metadataUri returned TypeScript $version metadata." })
        $tarballResult = Test-Download ([uri]$metadata.dist.tarball)
        $network.Add([pscustomobject]@{ name = 'npm tarball'; status = $tarballResult.status; detail = "$($metadata.dist.tarball): $($tarballResult.detail)" })
        if ($tarballResult.status -ne 'PASS') { $exitCode = 1 }
      } finally { $metadataResponse.Dispose() }
    } catch {
      $network.Add([pscustomobject]@{ name = 'npm metadata'; status = 'FAIL'; detail = "$metadataUri`: $($_.Exception.Message)" })
      $exitCode = 1
    }
  }

  foreach ($url in $DownloadUrl) {
    if ($url.Scheme -ne 'https') { throw "DownloadUrl must use HTTPS: $url" }
    $result = Test-Download $url
    $network.Add([pscustomobject]@{ name = 'download URL'; status = $result.status; detail = "$url`: $($result.detail)" })
    if ($result.status -ne 'PASS') { $exitCode = 1 }
  }
}

$report = [pscustomobject]@{
  platform = 'Windows'
  repository = $root
  checks = @($checks)
  network = @($network)
  exitCode = $exitCode
}

if ($Json) {
  $report | ConvertTo-Json -Depth 6
} else {
  Write-Output 'DSH Windows build preflight'
  foreach ($check in $checks) { Write-Output ('{0,-26} {1,-8} {2}' -f $check.name, $check.status, $check.detail) }
  foreach ($check in $network) { Write-Output ('{0,-26} {1,-8} {2}' -f $check.name, $check.status, $check.detail) }
  Write-Output "Exit code: $exitCode"
}
exit $exitCode
