param([switch]$LiveLogin)
$ErrorActionPreference = 'Stop'

function Report([string]$Line) {
  Write-Host $Line
  Add-Content -LiteralPath $env:GITHUB_STEP_SUMMARY -Value $Line
}

function Install-Candidate([string]$Installer) {
  $p = Start-Process -FilePath $Installer -ArgumentList '/VERYSILENT','/SUPPRESSMSGBOXES','/NORESTART','/SP-' -PassThru
  if (-not $p.WaitForExit(180000) -or $p.ExitCode -ne 0) { throw 'Unsigned fixture installer failed or timed out' }
}

function Check-Daemon([string]$Stage, [string]$Revision) {
  $deadline = [DateTime]::UtcNow.AddSeconds(90)
  do {
    $service = Get-CimInstance Win32_Service -Filter "Name='LanternSvc'"
    if ($service.State -eq 'Running') {
      $serviceProcess = Get-Process -Id $service.ProcessId -ErrorAction SilentlyContinue
      $child = Get-CimInstance Win32_Process -Filter "ParentProcessID=$($service.ProcessId)" |
        Where-Object { $_.ExecutablePath -and ([IO.Path]::GetFileName($_.ExecutablePath) -in @('LanternSvc.exe','lanternd.exe')) } |
        Select-Object -First 1
      if ($serviceProcess.Path -and $child.ExecutablePath) { break }
    }
    Start-Sleep 2
  } while ([DateTime]::UtcNow -lt $deadline)
  if (-not $child.ExecutablePath -or -not $serviceProcess.Path) { throw "$Stage service/daemon did not start" }
  $distributionHash = (Get-FileHash "$env:ProgramFiles\Lantern\lanternd.exe").Hash
  foreach ($binary in @($serviceProcess.Path, $child.ExecutablePath)) {
    if ((Get-FileHash -LiteralPath $binary).Hash -ne $distributionHash) { throw "$Stage active executable differs from installed payload" }
    $version = & go version -m $binary
    if ($LASTEXITCODE -ne 0 -or ($version -join ' ') -notmatch [regex]::Escape($Revision)) { throw "$Stage unexpected embedded Radiance version" }
  }
  Report "$Stage service and daemon verified, Radiance $Revision, SHA256 $distributionHash"
  return $distributionHash
}

function Probe([string]$Stage, [string]$Dll) {
  $work = Join-Path $env:RUNNER_TEMP "scope-$Stage-data"
  New-Item -ItemType Directory -Path $work -Force | Out-Null
  $progress = Join-Path $work 'result.txt'
  $oldPath = $env:PATH
  try {
    $env:PATH = "$(Split-Path -Parent $Dll);$oldPath"
    & dart --packages=.dart_tool/package_config.json .github/scripts/windows_scoped_auth_probe.dart $Stage $Dll $work $progress *> $null
    $status = $LASTEXITCODE
  } finally { $env:PATH = $oldPath }
  if (Test-Path $progress) { Get-Content $progress | ForEach-Object { Report "$Stage $_" } }
  if ($status -ne 0) { throw "$Stage client/daemon assertions failed" }
}

$previous = @(Get-ChildItem "$env:RUNNER_TEMP\auth-upgrade-baseline" -Recurse -File -Filter '*.exe')
if ($previous.Count -ne 1) { throw 'Expected one baseline installer' }
$candidate = (Resolve-Path "$env:FULL_INSTALLER_NAME.exe").Path
$builtDll = (Resolve-Path 'build/windows/x64/runner/Release/liblantern.dll').Path
Report "Baseline Lantern a5b6ad5060d75c9a12dfe88fb388006f6575d6ba, installer SHA256 $((Get-FileHash $previous[0].FullName).Hash)"
Report "Candidate Lantern 6d18617a3374842e70cfdaa660539f7369dd7b0b, installer SHA256 $((Get-FileHash $candidate).Hash)"
Install-Candidate $previous[0].FullName
$old = Check-Daemon 'Baseline' 'de2b85ca3838'
Probe 'baseline' $builtDll

# The ordinary production installer owns service shutdown, replacement and restart.
Install-Candidate $candidate
$new = Check-Daemon 'Candidate' 'f71e1613e2d2'
if ($new -eq $old) { throw 'Unchanged daemon hash after upgrade' }
$installedDll = (Resolve-Path "$env:ProgramFiles\Lantern\liblantern.dll").Path
$dllHash = (Get-FileHash $installedDll).Hash
if ($dllHash -ne (Get-FileHash $builtDll).Hash) { throw 'Installed client differs from candidate build' }
Report "Installed candidate client DLL verified, SHA256 $dllHash"
Probe $(if ($LiveLogin) { 'live' } else { 'candidate' }) $installedDll
