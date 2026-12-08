$ErrorActionPreference = 'Stop'

$scriptPath = Join-Path $PSScriptRoot 'check-windows-build-prerequisites.ps1'

function Assert-Condition([bool] $condition, [string] $message) {
  if (-not $condition) { throw $message }
}

function Invoke-Check([hashtable] $parameters) {
  $output = & $scriptPath @parameters 2>&1
  return [pscustomobject]@{ ExitCode = $LASTEXITCODE; Output = ($output -join "`n") }
}

$tokens = $null
$parseErrors = $null
$null = [Management.Automation.Language.Parser]::ParseFile($scriptPath, [ref]$tokens, [ref]$parseErrors)
Assert-Condition ($parseErrors.Count -eq 0) "PowerShell parse errors: $($parseErrors -join '; ')"

$withoutNetwork = Invoke-Check @{ SkipNetwork = $true; Json = $true }
Assert-Condition ($withoutNetwork.ExitCode -eq 0) "Offline preflight failed: $($withoutNetwork.Output)"
$report = $withoutNetwork.Output | ConvertFrom-Json
Assert-Condition ($report.platform -eq 'Windows') 'The report must identify Windows as its platform.'
Assert-Condition ($report.checks.Count -gt 0) 'The report must include environment checks.'
Assert-Condition (@($report.network).Count -eq 0) 'No network checks should run when no URLs are provided.'
Assert-Condition ($report.checks.name -contains 'Node.js') 'The report must inspect Node.js.'
Assert-Condition ($report.checks.name -contains 'pnpm') 'The report must inspect pnpm.'

$address = [Net.Sockets.TcpListener]::new([Net.IPAddress]::Loopback, 0)
$address.Start()
try {
  $port = ([Net.IPEndPoint]$address.LocalEndpoint).Port
} finally {
  $address.Stop()
}
$rejectedHttp = $false
try {
  $null = Invoke-Check @{ SkipTools = $true; DownloadUrl = [uri]"http://127.0.0.1:$port/probe"; Json = $true }
} catch { $rejectedHttp = $_.Exception.Message -like '*DownloadUrl must use HTTPS*' }
Assert-Condition $rejectedHttp 'HTTP URLs must be rejected because resource probes require HTTPS.'

$httpRegistry = Invoke-Check @{ SkipTools = $true; NpmRegistry = [uri]"http://127.0.0.1:$port/"; Json = $true }
Assert-Condition ($httpRegistry.Output -notlike '*NpmRegistry must use HTTPS*') 'HTTP npm registries must be accepted for internal mirrors.'
Assert-Condition ($httpRegistry.Output -like '*npm metadata*') 'An HTTP npm registry should still produce a metadata result.'

Write-Output 'check-windows-build-prerequisites: tests passed'
