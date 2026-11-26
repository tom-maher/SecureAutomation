[CmdletBinding()]
param(
    [ValidateSet('System', 'User')]
    [string]$Identity = 'System',
    [string]$UserAssignedClientId,
    [Parameter(Mandatory)]
    [string]$SubscriptionId,
    [Parameter(Mandatory)]
    [string]$ResourceGroupName
)
$ErrorActionPreference = 'Stop'
if ($Identity -eq 'User' -and -not $UserAssignedClientId) {
    throw 'UserAssignedClientId is required for a user-assigned identity.'
}
Import-Module Az.Accounts -ErrorAction Stop
Import-Module Microsoft.Graph.Authentication -ErrorAction Stop
Disable-AzContextAutosave -Scope Process | Out-Null
$azParameters = @{ Identity = $true; Subscription = $SubscriptionId }
$graphParameters = @{ Identity = $true; ContextScope = 'Process'; NoWelcome = $true }
if ($Identity -eq 'User') {
    $azParameters.AccountId = $UserAssignedClientId
    $graphParameters.ClientId = $UserAssignedClientId
}
Connect-AzAccount @azParameters | Out-Null
try {
    # Exercise the resource-group Reader grant without requiring Az.Resources.
    $resource = Invoke-AzRestMethod -Path "/subscriptions/$SubscriptionId/resourceGroups/${ResourceGroupName}?api-version=2022-09-01" -Method GET
    if ($resource.StatusCode -ne 200) {
        throw "Resource group read failed with HTTP $($resource.StatusCode)."
    }
    Write-Output "Azure Reader check succeeded using $Identity identity."
    Connect-MgGraph @graphParameters | Out-Null
    try {
        $organization = Invoke-MgGraphRequest -Method GET -Uri 'https://graph.microsoft.com/v1.0/organization'
        Write-Output "$Identity identity Graph result:"
        Write-Output ($organization | ConvertTo-Json -Depth 20)
    }
    finally {
        Disconnect-MgGraph | Out-Null
    }
}
finally {
    Disconnect-AzAccount -Scope Process | Out-Null
}
