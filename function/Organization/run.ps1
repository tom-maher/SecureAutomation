using namespace System.Net
param($Request, $TriggerMetadata)
$ErrorActionPreference = 'Stop'
try {
    if (-not $env:UAMI_CLIENT_ID -or -not $env:IDENTITY_ENDPOINT -or -not $env:IDENTITY_HEADER) {
        throw 'Required managed identity settings are unavailable.'
    }
    $resource = [Uri]::EscapeDataString('https://graph.microsoft.com/')
    $clientId = [Uri]::EscapeDataString($env:UAMI_CLIENT_ID)
    $uri = "$($env:IDENTITY_ENDPOINT)?api-version=2019-08-01&resource=$resource&client_id=$clientId"
    $token = Invoke-RestMethod -Method GET -Uri $uri `
        -Headers @{ 'X-IDENTITY-HEADER' = $env:IDENTITY_HEADER } -TimeoutSec 30
    if (-not $token.access_token) {
        throw 'Managed identity endpoint did not return an access token.'
    }
    $organization = Invoke-RestMethod -Method GET -Uri 'https://graph.microsoft.com/v1.0/organization' `
        -Headers @{ Authorization = "Bearer $($token.access_token)" } -TimeoutSec 60
    $body = $organization | ConvertTo-Json -Depth 20
    Write-Host "User-assigned identity Graph result: $body"
    Push-OutputBinding -Name Response -Value ([HttpResponseContext]@{
        StatusCode = [HttpStatusCode]::OK
        ContentType = 'application/json'
        Body = $body
    })
}
catch {
    Write-Error -Message "Organization function failed: $($_.Exception.Message)" -ErrorAction Continue
    Push-OutputBinding -Name Response -Value ([HttpResponseContext]@{
        StatusCode = [HttpStatusCode]::InternalServerError
        ContentType = 'application/json'
        Body = '{"error":"Graph request failed. Inspect Function logs and managed identity permissions."}'
    })
}
