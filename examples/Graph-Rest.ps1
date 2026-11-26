[CmdletBinding()]
param(
    [Parameter(Mandatory)]
    [ValidateSet('VM', 'Automation')]
    [string]$Platform,
    [ValidateSet('System', 'User')]
    [string]$Identity = 'System',
    [string]$UserAssignedClientId
)
$ErrorActionPreference = 'Stop'
if ($Identity -eq 'User' -and -not $UserAssignedClientId) {
    throw 'UserAssignedClientId is required for a user-assigned identity.'
}
$resource = [Uri]::EscapeDataString('https://graph.microsoft.com/')
$selector = ''
if ($Identity -eq 'User') {
    $selector = '&client_id=' + [Uri]::EscapeDataString($UserAssignedClientId)
}
if ($Platform -eq 'VM') {
    $uri = "http://169.254.169.254/metadata/identity/oauth2/token?api-version=2018-02-01&resource=$resource$selector"
    $headers = @{ Metadata = 'true' }
}
else {
    if (-not $env:IDENTITY_ENDPOINT -or -not $env:IDENTITY_HEADER) {
        throw 'Run this example inside an Azure Automation cloud job; its identity endpoint is unavailable.'
    }
    $uri = "$($env:IDENTITY_ENDPOINT)?resource=$resource$selector"
    $headers = @{ Metadata = 'true'; 'X-IDENTITY-HEADER' = $env:IDENTITY_HEADER }
}
$request = @{ Uri = $uri; Headers = $headers; Method = 'GET'; TimeoutSec = 30 }
if ($Platform -eq 'VM' -and $PSVersionTable.PSVersion.Major -ge 7) {
    $request.NoProxy = $true
}
$token = Invoke-RestMethod @request
if (-not $token.access_token) {
    throw 'Managed identity endpoint did not return an access token.'
}
$organization = Invoke-RestMethod -Method GET -Uri 'https://graph.microsoft.com/v1.0/organization' `
    -Headers @{ Authorization = "Bearer $($token.access_token)" } -TimeoutSec 60
Write-Output "$Platform / $Identity identity Graph result:"
Write-Output ($organization | ConvertTo-Json -Depth 20)
