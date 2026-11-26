#Requires -Version 7.4
$ErrorActionPreference = 'Stop'
$root = Split-Path $PSScriptRoot -Parent
. "$root\scripts\Lab-Helpers.ps1"

function Assert-Lab {
    param([bool]$Condition, [string]$Message)
    if (-not $Condition) { throw "FAIL: $Message" }
}
function Assert-LabThrows {
    param([scriptblock]$Action, [string]$Pattern)
    try { & $Action | Out-Null }
    catch {
        Assert-Lab ($_.Exception.Message -like $Pattern) "Unexpected error: $($_.Exception.Message)"
        return
    }
    throw 'FAIL: Expected an exception.'
}

foreach ($file in Get-ChildItem -Path $root -Recurse -File -Include '*.ps1', '*.psd1' |
    Where-Object FullName -notlike '*\.lab\*') {
    $tokens = $null
    $errors = $null
    [Management.Automation.Language.Parser]::ParseFile($file.FullName, [ref]$tokens, [ref]$errors) | Out-Null
    Assert-Lab ($errors.Count -eq 0) "PowerShell syntax in $($file.Name): $errors"
}
foreach ($file in Get-ChildItem -Path "$root\function", "$root\logic-app" -Recurse -Filter '*.json') {
    Get-Content $file.FullName -Raw | ConvertFrom-Json | Out-Null
}

$testState = @{ Requests = @(); FailGraph = $false; Grants = @(); GraphRequests = @(); FunctionResponse = $null }
function Invoke-RestMethod {
    param($Uri, $Headers, $Method, $TimeoutSec, [switch]$NoProxy)
    $testState.Requests += @{ Uri = "$Uri"; Headers = $Headers; NoProxy = $NoProxy.IsPresent }
    if ("$Uri" -like 'https://graph.microsoft.com/*') {
        if ($testState.FailGraph) { throw 'Simulated Graph 403' }
        return @{ value = @(@{ id = 'organization-id'; displayName = 'Demo' }) }
    }
    if ("$Uri" -eq 'https://api.ipify.org') { return '198.51.100.12' }
    return @{ access_token = 'test-token-never-log' }
}
Assert-Lab ((Get-LabRdpSource) -eq '198.51.100.12/32') 'Automatic RDP detection must select /32.'
Assert-LabThrows { Get-LabRdpSource '0.0.0.0/0' } '*unrestricted*'
Assert-LabThrows { Get-LabRdpSource '999.1.1.1/32' } '*invalid IPv4*'
Assert-LabThrows { Get-LabRdpSource '::1/32' } '*IPv4 CIDR*'

$armState = @{ Calls = @(); Responses = @(
    @{ StatusCode = 202; Headers = @{ Location = @('https://management.azure.com/operation') } },
    @{ StatusCode = 202; Headers = @{} },
    @{ StatusCode = 200; Headers = @{} }
) }
function Invoke-WebRequest {
    param($Uri, $Method, $Headers, $TimeoutSec, $Body, $ContentType)
    $armState.Calls += @{ Uri = $Uri; Method = $Method; Body = $Body }
    $response = $armState.Responses[0]
    $armState.Responses = @($armState.Responses | Select-Object -Skip 1)
    return $response
}
function Start-Sleep { param($Seconds) }
Invoke-LabArmOperation -Method PUT -Uri 'https://management.azure.com/runbook' -AccessToken 'fake-token' `
    -Body 'Write-Output "demo"' -ContentType 'text/powershell'
Assert-Lab ($armState.Calls.Count -eq 3) 'ARM upload must wait through 202 responses until completion.'
Assert-Lab ($armState.Calls[1].Method -eq 'GET') 'ARM asynchronous polling must use GET.'
Assert-Lab ([Text.Encoding]::UTF8.GetString($armState.Calls[0].Body) -eq 'Write-Output "demo"') 'Runbook upload must preserve script content.'
$armState.Responses = @(@{ StatusCode = 202; Headers = @{} })
Assert-LabThrows { Invoke-LabArmOperation -Method POST -Uri 'https://management.azure.com/publish' -AccessToken 'fake-token' } '*no valid*Location*'

$oldEndpoint = $env:IDENTITY_ENDPOINT
$oldHeader = $env:IDENTITY_HEADER
$oldClient = $env:UAMI_CLIENT_ID
try {
    $env:IDENTITY_ENDPOINT = 'http://localhost/identity'
    $env:IDENTITY_HEADER = 'test-header'
    foreach ($platform in @('VM', 'Automation')) {
        foreach ($identity in @('System', 'User')) {
            $testState.Requests = @()
            $output = & "$root\examples\Graph-Rest.ps1" -Platform $platform -Identity $identity -UserAssignedClientId 'client-123'
            $request = $testState.Requests[0]
            Assert-Lab ($testState.Requests.Count -eq 2) 'One token request and one Graph request are expected.'
            Assert-Lab ($request.Uri -like '*resource=https%3A%2F%2Fgraph.microsoft.com%2F*') 'Token audience must be Graph.'
            Assert-Lab (($request.Uri -like '*client_id=client-123*') -eq ($identity -eq 'User')) 'Identity selector must be explicit only for UAMI.'
            if ($platform -eq 'VM') {
                Assert-Lab ($request.Uri -like 'http://169.254.169.254/*') 'VM must use IMDS.'
                Assert-Lab $request.NoProxy 'VM IMDS must bypass proxy on PowerShell 7.'
            }
            else {
                Assert-Lab ($request.Headers['X-IDENTITY-HEADER'] -eq 'test-header') 'Automation must use its identity header.'
                Assert-Lab ($request.Uri -notlike '*api-version*') 'Automation endpoint must not use App Service API version.'
            }
            Assert-Lab (($output -join '') -like '*organization-id*') 'Organization result must be logged.'
            Assert-Lab (($output -join '') -notlike '*test-token-never-log*') 'Tokens must not be logged.'
        }
    }
    Assert-LabThrows { & "$root\examples\Graph-Rest.ps1" -Platform VM -Identity User } '*ClientId is required*'
    $env:IDENTITY_ENDPOINT = ''
    Assert-LabThrows { & "$root\examples\Graph-Rest.ps1" -Platform Automation } '*endpoint is unavailable*'
    $env:IDENTITY_ENDPOINT = 'http://localhost/identity'
    $testState.FailGraph = $true
    Assert-LabThrows { & "$root\examples\Graph-Rest.ps1" -Platform VM } '*Graph 403*'
    $testState.FailGraph = $false

    function Invoke-MgGraphRequest {
        param($Uri, $Method, $Body, $ContentType, $OutputType)
        $testState.GraphRequests += "$Method $Uri"
        if ($Uri -eq 'https://graph.microsoft.com/v1.0/organization') {
            if ($testState.FailGraph) { throw 'Simulated SDK Graph 403' }
            return @{ value = @(@{ id = 'organization-id' }) }
        }
        if ($Method -eq 'POST') {
            $testState.Grants += ($Body | ConvertFrom-Json)
            return
        }
        if ("$Uri" -eq 'https://graph.microsoft.com/page2') {
            return @{ value = $testState.Grants }
        }
        return @{ value = @(@{ resourceId = 'unrelated'; appRoleId = 'other' }); '@odata.nextLink' = 'https://graph.microsoft.com/page2' }
    }
    Grant-LabGraphRole -PrincipalId 'principal' -GraphPrincipalId 'graph' -AppRoleId 'organization-role' | Out-Null
    Grant-LabGraphRole -PrincipalId 'principal' -GraphPrincipalId 'graph' -AppRoleId 'organization-role' | Out-Null
    Assert-Lab ($testState.Grants.Count -eq 1) 'Repeated consent must create only one app role assignment.'
    Assert-Lab ($testState.Grants[0].resourceId -eq 'graph') 'Consent must target the Microsoft Graph service principal.'

    $sdkState = @{ Az = @(); Graph = @(); DisconnectAz = 0; DisconnectGraph = 0 }
    function Import-Module {
        [CmdletBinding()]
        param($Name)
    }
    function Disable-AzContextAutosave { param($Scope) }
    function Connect-AzAccount {
        param([switch]$Identity, $Subscription, $AccountId)
        $sdkState.Az += @{ Identity = $Identity.IsPresent; ClientId = $AccountId; Subscription = $Subscription }
    }
    function Connect-MgGraph {
        param([switch]$Identity, $ClientId, $ContextScope, [switch]$NoWelcome)
        $sdkState.Graph += @{ Identity = $Identity.IsPresent; ClientId = $ClientId }
    }
    function Invoke-AzRestMethod { param($Path, $Method) return @{ StatusCode = 200 } }
    function Disconnect-AzAccount { param($Scope) $sdkState.DisconnectAz++ }
    function Disconnect-MgGraph { $sdkState.DisconnectGraph++ }
    foreach ($identity in @('System', 'User')) {
        $output = & "$root\examples\Graph-Modules.ps1" -Identity $identity -UserAssignedClientId 'sdk-client' `
            -SubscriptionId 'subscription' -ResourceGroupName 'demo-rg'
        $az = $sdkState.Az[-1]
        $graph = $sdkState.Graph[-1]
        Assert-Lab ($az.Identity -and $graph.Identity) 'Both SDKs must use managed identity authentication.'
        Assert-Lab (($az.ClientId -eq 'sdk-client') -eq ($identity -eq 'User')) 'Az SDK must select the requested identity.'
        Assert-Lab (($graph.ClientId -eq 'sdk-client') -eq ($identity -eq 'User')) 'Graph SDK must select the requested identity.'
        Assert-Lab (($output -join '') -like '*organization-id*') 'SDK example must log Graph results.'
    }
    $testState.FailGraph = $true
    Assert-LabThrows { & "$root\examples\Graph-Modules.ps1" -SubscriptionId 'subscription' -ResourceGroupName 'demo-rg' } '*SDK Graph 403*'
    Assert-Lab ($sdkState.DisconnectAz -eq 3 -and $sdkState.DisconnectGraph -eq 3) 'SDK contexts must be disconnected on success and failure.'
    $testState.FailGraph = $false

    if (-not ('HttpResponseContext' -as [type])) {
        Add-Type 'public class HttpResponseContext { public object StatusCode; public string ContentType; public string Body; }'
    }
    function Push-OutputBinding {
        param($Name, $Value)
        $testState.FunctionResponse = $Value
    }
    $env:UAMI_CLIENT_ID = 'function-client'
    $testState.Requests = @()
    & "$root\function\Organization\run.ps1" -Request @{} -TriggerMetadata @{} 6>$null
    Assert-Lab ([int]$testState.FunctionResponse.StatusCode -eq 200) 'Function must return HTTP 200 on success.'
    Assert-Lab ($testState.Requests[0].Uri -like '*api-version=2019-08-01*client_id=function-client*') 'Function must select UAMI through App Service endpoint.'
    $result = $testState.FunctionResponse.Body | ConvertFrom-Json
    Assert-Lab ($result.value[0].id -eq 'organization-id') 'Function must return Graph response shape.'
    $testState.FailGraph = $true
    & "$root\function\Organization\run.ps1" -Request @{} -TriggerMetadata @{} 2>$null
    Assert-Lab ([int]$testState.FunctionResponse.StatusCode -eq 500) 'Function must not return success on a Graph failure.'
    Assert-Lab ($testState.FunctionResponse.Body -notlike '*test-token*') 'Failure response must not disclose token.'
}
finally {
    $env:IDENTITY_ENDPOINT = $oldEndpoint
    $env:IDENTITY_HEADER = $oldHeader
    $env:UAMI_CLIENT_ID = $oldClient
}
Write-Output 'PASS: syntax, JSON, RDP selection, ARM asynchronous completion, REST/SDK identity selection, consent idempotency/pagination and Function success/failure.'
