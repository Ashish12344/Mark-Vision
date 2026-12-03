$ErrorActionPreference = 'Stop'
Set-Location $PSScriptRoot
Write-Host 'Mark Vision - personal local test gateway' -ForegroundColor Cyan
Write-Host 'The key stays on this laptop and is sent only to the OpenAI API over HTTPS.'
Write-Host 'Use only your own trusted home network. Phone-to-PC test traffic is not encrypted.'
$default = Join-Path $env:USERPROFILE 'Downloads\openaiapikey.txt'
$choice = Read-Host 'Enter your API key FILE path, or press Enter to use Downloads\openaiapikey.txt'
if ([string]::IsNullOrWhiteSpace($choice)) { $choice = $default }
if (!(Test-Path -LiteralPath $choice -PathType Leaf)) { throw 'API key file not found.' }
$permission = Read-Host 'Type YES to load that file locally and allow billable OpenAI test requests'
if ($permission -cne 'YES') { Write-Host 'Cancelled.'; exit }
$key = [IO.File]::ReadAllText($choice).Trim()
if ($key -notmatch '^sk-[A-Za-z0-9_-]+$') { throw 'Unrecognized key format. File should contain only the API key.' }
$env:OPENAI_API_KEY = $key
$key = $null
$random = New-Object byte[] 32
$rng = [Security.Cryptography.RandomNumberGenerator]::Create()
$rng.GetBytes($random)
$rng.Dispose()
$env:MARK_GATEWAY_TOKEN = [Convert]::ToBase64String($random)
$env:MARK_HOST = '127.0.0.1'
$env:MARK_PORT = '18790'
$env:MARK_MODEL = 'gpt-6.1-terra'
$local = Read-Host 'Use same trusted private home Wi-Fi for phone testing? Type YES, or press Enter for PC-only test'
if ($local -ceq 'YES') {
  Get-NetIPAddress -AddressFamily IPv4 | Where-Object { $_.IPAddress -match '^(192\.168\.|10\.|172\.(1[6-9]|2[0-9]|3[01])\.)' } | Select-Object InterfaceAlias,IPAddress | Format-Table
  $address = Read-Host 'Enter your laptop private Wi-Fi IPv4 address from the list'
  if ($address -notmatch '^(192\.168\.|10\.|172\.(1[6-9]|2[0-9]|3[01])\.)' -or !(Get-NetIPAddress -AddressFamily IPv4 -IPAddress $address -ErrorAction SilentlyContinue)) { throw 'Not a local private IP.' }
  $env:MARK_HOST = $address
}
Write-Host "Host: $env:MARK_HOST    Port: $env:MARK_PORT"
Write-Host "Gateway token (paste into Mark Vision Settings only): $env:MARK_GATEWAY_TOKEN"
Write-Host 'Press Ctrl+C to stop. No port forwarding; do not allow access from public networks.'
try { node mark-gateway.mjs } finally {
  Remove-Item Env:OPENAI_API_KEY,Env:MARK_GATEWAY_TOKEN -ErrorAction SilentlyContinue
}
