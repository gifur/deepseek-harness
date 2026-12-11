$ErrorActionPreference = 'Stop'
$scriptPath = Join-Path $PSScriptRoot 'check-windows-build-prerequisites.ps1'

function Assert-Condition([bool] $condition, [string] $message) {
  if (-not $condition) { throw $message }
}

$fixture = New-Item -ItemType Directory -Path (Join-Path ([IO.Path]::GetTempPath()) "dsh-preflight-test-$([guid]::NewGuid())")
try {
  # A copied script must work with manifests alone, without the checkout or node_modules.
  Copy-Item -LiteralPath $scriptPath -Destination $fixture.FullName
  '{"packageManager":"pnpm@11.28.5","engines":{"node":"^24.22.3 || >=26.13.1"},"devDependencies":{"typescript":"^6.0.3"}}' |
    Set-Content -LiteralPath (Join-Path $fixture.FullName 'package.json')
  @"
lockfileVersion: '9.0'
packages:
  '@scope/sample@1.2.3':
    resolution: {integrity: sha512-example}
  typescript@6.0.3:
    resolution: {integrity: sha512-example}
    peerDependencies:
      fixture: '*'
  typescript@7.1.0-beta:
    resolution: {integrity: sha512-example}
  xlsx@https://downloads.example.invalid/xlsx.tgz:
    resolution: {tarball: https://downloads.example.invalid/xlsx.tgz}
snapshots:
  typescript@6.0.3: {}
"@ | Set-Content -LiteralPath (Join-Path $fixture.FullName 'pnpm-lock.yaml')
  $copied = Join-Path $fixture.FullName (Split-Path -Leaf $scriptPath)
  $raw = & (Join-Path $PSHOME 'pwsh.exe') -NoProfile -File $copied -SkipNetwork -SkipTools -AllPackages -Json
  Assert-Condition ($LASTEXITCODE -eq 0) "Manifest-only preflight failed: $raw"
  $report = ($raw -join "`n") | ConvertFrom-Json
  Assert-Condition ($report.repository -eq $fixture.FullName) 'The script must find package.json beside itself.'
  Assert-Condition ($report.requirements.node -eq '^24.22.3 || >=26.13.1') 'Node requirements must come from the supplied manifest.'
  Assert-Condition ($report.dependencies.Count -eq 4) 'Lockfile records must include scopes, prereleases and direct URLs without snapshot duplicates.'
  Assert-Condition ($report.dependencies.spec -contains '@scope/sample@1.2.3') 'Scoped package identities must survive parsing.'
  Assert-Condition ($report.dependencies.spec -contains 'https://downloads.example.invalid/xlsx.tgz') 'Direct tarballs must keep their original URL.'
  Assert-Condition (@($report.network).Count -eq 0) 'SkipNetwork must not probe any URL.'
  Assert-Condition ($report.buildVerified -eq $false) 'Preflight must not claim that a build ran.'

  $raw = & (Join-Path $PSHOME 'pwsh.exe') -NoProfile -File $copied -SkipNetwork -SkipTools -AllPackages -Json
  Assert-Condition ($LASTEXITCODE -eq 0) 'AllPackages inventory should work offline.'
  $report = ($raw -join "`n") | ConvertFrom-Json
  Assert-Condition ($report.packageSelection.selected -eq 4) 'AllPackages must select every unique locked record.'

  $raw = & (Join-Path $PSHOME 'pwsh.exe') -NoProfile -File $copied -SkipNetwork -SkipTools -Package typescript -Json
  Assert-Condition ($LASTEXITCODE -eq 0) 'A named package filter should work offline.'
  $report = ($raw -join "`n") | ConvertFrom-Json
  Assert-Condition ($report.packageSelection.selected -eq 2) 'A package filter must retain all locked versions of that package.'
  Assert-Condition ($report.packageSelection.filter -contains 'typescript') 'The report must identify the requested package filter.'

  $raw = & (Join-Path $PSHOME 'pwsh.exe') -NoProfile -File $copied -SkipNetwork -SkipTools -Package missing-package -Json
  Assert-Condition ($LASTEXITCODE -ne 0) 'A package filter absent from the lockfile must fail.'

  Remove-Item -LiteralPath (Join-Path $fixture.FullName 'pnpm-lock.yaml')
  $raw = & (Join-Path $PSHOME 'pwsh.exe') -NoProfile -File $copied -SkipNetwork -SkipTools -Json
  Assert-Condition ($LASTEXITCODE -eq 0) 'package.json-only inventory should remain usable.'
  $report = ($raw -join "`n") | ConvertFrom-Json
  Assert-Condition ($report.checks.status -contains 'WARN') 'Missing lockfile must report incomplete coverage.'
  Assert-Condition ($report.dependencies.spec -contains 'typescript@^6.0.3') 'Manifest fallback must preserve version ranges.'

  $raw = & (Join-Path $PSHOME 'pwsh.exe') -NoProfile -File $copied -SkipNetwork -SkipTools -AllPackages -Json
  Assert-Condition ($LASTEXITCODE -ne 0) 'AllPackages must fail rather than claim complete coverage without a lockfile.'
  Write-Output 'check-windows-build-prerequisites: manifest-only tests passed'
} finally {
  $resolved = [IO.Path]::GetFullPath($fixture.FullName)
  if ($resolved.StartsWith([IO.Path]::GetTempPath(), [StringComparison]::OrdinalIgnoreCase) -and $fixture.Name.StartsWith('dsh-preflight-test-')) {
    Remove-Item -LiteralPath $resolved -Recurse -Force
  }
}
