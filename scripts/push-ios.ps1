# Pushes HEAD to the public build repo's release branch, which starts the iOS workflow (GitHub macOS runner -> TestFlight).
# -BuildOnly archives without uploading. -Watch follows the run in this window.
param([string]$Repo = "vedant-aggarwal/nora-glasses", [switch]$BuildOnly, [switch]$Watch)
$ErrorActionPreference = "Stop"
Push-Location (Resolve-Path (Join-Path $PSScriptRoot ".."))
try {
  git push -q origin HEAD:refs/heads/main
  if ($BuildOnly) {
    gh workflow run ios.yml -R $Repo --ref main -f build_only=true
  } else {
    git push -q -f origin HEAD:refs/heads/release
  }
  Start-Sleep 8
  $run = gh run list -R $Repo --workflow ios.yml -L 1 --json databaseId -q '.[0].databaseId'
  Write-Host "Started: https://github.com/$Repo/actions/runs/$run"
  if ($Watch) { gh run watch -R $Repo $run --exit-status }
} finally { Pop-Location }
