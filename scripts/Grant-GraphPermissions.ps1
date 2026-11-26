#Requires -Version 7.4
[CmdletBinding()]
param(
    [Parameter(Mandatory)]
    [string]$OutputsPath
)
$ErrorActionPreference = 'Stop'
. "$PSScriptRoot\Lab-Helpers.ps1"
Import-Module Microsoft.Graph.Authentication -ErrorAction Stop
$lab = Get-Content -LiteralPath $OutputsPath -Raw | ConvertFrom-Json
if (-not $lab.tenantId -or -not $lab.identities -or @($lab.identities).Count -ne 4) {
    throw 'Expected deployment outputs containing a tenant and four managed identities.'
}
$guidValue = [guid]::Empty
foreach ($identity in $lab.identities) {
    if (-not [guid]::TryParse($identity.principalId, [ref]$guidValue)) {
        throw "Invalid principal ID for $($identity.name)."
    }
}
$guidValue = [guid]::Empty
if (-not [guid]::TryParse($lab.tenantId, [ref]$guidValue)) {
    throw 'Invalid tenant ID in deployment outputs.'
}
$guidance = "Ask a Privileged Role Administrator or Global Administrator in tenant $($lab.tenantId) to activate their role, install Microsoft.Graph.Authentication and rerun this script with '$OutputsPath'. Assigning the Microsoft Graph app role IS admin consent; a managed identity has no app-registration consent URL."
try {
    Connect-MgGraph -TenantId $lab.tenantId -Scopes 'Application.Read.All', 'AppRoleAssignment.ReadWrite.All' `
        -ContextScope Process -NoWelcome | Out-Null
}
catch {
    throw "Graph sign-in/consent failed. $guidance Original error: $($_.Exception.Message)"
}
try {
    $uri = "https://graph.microsoft.com/v1.0/servicePrincipals?`$filter=appId%20eq%20'00000003-0000-0000-c000-000000000000'"
    $graph = @(Get-LabGraphCollection -Uri $uri)
    if ($graph.Count -ne 1) { throw 'Expected exactly one Microsoft Graph service principal.' }
    $roles = @($graph[0].appRoles | Where-Object {
        $_.value -eq 'Organization.Read.All' -and $_.isEnabled -and $_.allowedMemberTypes -contains 'Application'
    })
    if ($roles.Count -ne 1) { throw 'Microsoft Graph Organization.Read.All application role was not found.' }
    $failed = @()
    foreach ($identity in $lab.identities) {
        for ($attempt = 1; $attempt -le 6; $attempt++) {
            try {
                Grant-LabGraphRole -PrincipalId $identity.principalId -GraphPrincipalId $graph[0].id -AppRoleId $roles[0].id
                break
            }
            catch {
                $status = $_.Exception.Response.StatusCode
                if ([int]$status -in @(404, 429, 503) -and $attempt -lt 6) {
                    Write-Warning "Graph is not ready for $($identity.name) (HTTP $status); retrying."
                    Start-Sleep -Seconds (5 * $attempt)
                    continue
                }
                Write-Warning "Grant failed for $($identity.name) [$($identity.principalId)]: $($_.Exception.Message)"
                $failed += $identity.name
                break
            }
        }
    }
    if ($failed.Count -gt 0) {
        throw "Graph grants incomplete for: $($failed -join ', '). $guidance Rerunning preserves successful grants."
    }
    Write-Output 'All four managed identities have Organization.Read.All. Allow time for token/permission caches to refresh.'
}
finally {
    Disconnect-MgGraph | Out-Null
}
