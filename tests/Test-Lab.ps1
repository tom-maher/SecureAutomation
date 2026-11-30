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

$packageState = @{
    Saved = @(); Fail = $false; ModulePath = $null
}
function Get-Service {
    throw 'Packaging must not query local services.'
}
function Register-PSRepository {
    throw 'Packaging must not register repositories.'
}
function Unregister-PSRepository {
    throw 'Packaging must not unregister repositories.'
}
function Save-Module {
    [CmdletBinding()]
    param($Name, $RequiredVersion, $Repository, $Path, [switch]$Force)
    Assert-Lab (-not $PSBoundParameters.ContainsKey('Repository')) 'Module downloads must use PowerShell repository defaults.'
    $packageState.ModulePath = $Path
    if ($packageState.Fail) { throw 'Simulated feed failure' }
    $packageState.Saved += @{ Name = $Name; Version = $RequiredVersion }
    $module = Join-Path $Path "$Name\$RequiredVersion"
    New-Item -ItemType Directory -Path $module -Force | Out-Null
    Set-Content -LiteralPath (Join-Path $module "$Name.psd1") -Value '@{}'
}
$packagePath = Join-Path ([IO.Path]::GetTempPath()) "secureautomation-test-$([guid]::NewGuid().ToString('N')).zip"
try {
    $packageMessages = @(& "$root\scripts\New-FunctionPackage.ps1" -SourceDirectory "$root\function" -DestinationPath $packagePath 6>&1)
    $packageLog = $packageMessages -join "`n"
    Assert-Lab ($packageLog.Contains($packagePath) -and $packageLog.Contains($packageState.ModulePath)) 'Packaging logs must identify destination and module staging paths.'
    Assert-Lab ($packageLog -like '*Packaging completed*' -and $packageLog -like '*Staging cleanup finished*') 'Packaging must report completion and cleanup.'
    $package = [IO.Compression.ZipFile]::OpenRead($packagePath)
    try {
        $entries = @($package.Entries.FullName)
        Assert-Lab ($entries -contains 'host.json' -and $entries -contains 'Organization/run.ps1') 'Flex ZIP must have the function project at its root.'
        $versions = Import-PowerShellDataFile "$root\function\requirements.psd1"
        foreach ($name in $versions.Keys) {
            Assert-Lab ($entries -contains "Modules/$name/$($versions[$name])/$name.psd1") 'Flex ZIP must bundle every pinned module.'
            $saved = @($packageState.Saved | Where-Object Name -eq $name)
            Assert-Lab ($saved.Count -eq 1 -and $saved[0].Version -eq $versions[$name]) 'Packaging must request the pinned module version.'
            Assert-Lab ($packageLog.Contains("Downloading '$name' version '$($versions[$name])'") -and $packageLog.Contains("Saved '$name' version '$($versions[$name])'")) 'Packaging must report each pinned module before and after downloading.'
        }
        $hostEntry = $package.GetEntry('host.json')
        $reader = [IO.StreamReader]::new($hostEntry.Open())
        try { $hostConfig = $reader.ReadToEnd() | ConvertFrom-Json }
        finally { $reader.Dispose() }
        Assert-Lab (-not $hostConfig.managedDependency.enabled) 'Flex must not attempt managed dependency downloads.'
    }
    finally { $package.Dispose() }
    Assert-Lab (-not (Test-Path (Split-Path $packageState.ModulePath -Parent))) 'Staging content must be removed after packaging.'
    Remove-Item -LiteralPath $packagePath
    $packageState.Fail = $true
    $failureMessages = @()
    Assert-LabThrows { & "$root\scripts\New-FunctionPackage.ps1" -SourceDirectory "$root\function" -DestinationPath $packagePath -InformationVariable script:failureMessages } '*Simulated feed failure*'
    $failureLog = $failureMessages -join "`n"
    Assert-Lab ($failureLog -like '*Staging cleanup finished*' -and $failureLog -notlike '*Packaging completed*') 'Failed packaging must report cleanup without claiming completion.'
    Assert-Lab (-not (Test-Path $packagePath)) 'Feed failure must not create a deployment ZIP.'
    Assert-Lab (-not (Test-Path (Split-Path $packageState.ModulePath -Parent))) 'Failed packaging must remove staging content.'
}
finally {
    if (Test-Path -LiteralPath $packagePath) { Remove-Item -LiteralPath $packagePath }
    Remove-Item Function:\Get-Service, Function:\Register-PSRepository, Function:\Unregister-PSRepository, Function:\Save-Module
}

$slugInputs = @{
    SubscriptionId = '11111111-2222-3333-4444-555555555555'
    TenantId = 'aaaaaaaa-bbbb-cccc-dddd-eeeeeeeeeeee'
    CallerObjectId = '12345678-1234-1234-1234-123456789abc'
}
$slug = Get-LabSlug @slugInputs
Assert-Lab ($slug -ceq '8b9bbd7d2c6c') 'Slug must match the stable caller-scoped SHA-256 test vector.'
Assert-Lab ($slug -ceq (Get-LabSlug @slugInputs)) 'Repeated calls must preserve the slug.'
foreach ($key in @('SubscriptionId', 'TenantId', 'CallerObjectId')) {
    $equivalent = $slugInputs.Clone()
    $equivalent[$key] = "{$($equivalent[$key].ToUpperInvariant())}"
    Assert-Lab ($slug -ceq (Get-LabSlug @equivalent)) 'Equivalent GUID formats and casing must produce the same slug.'
    $different = $slugInputs.Clone()
    $different[$key] = 'abcdefab-cdef-abcd-efab-cdefabcdefab'
    Assert-Lab ($slug -cne (Get-LabSlug @different)) "Different $key values must produce different slugs."
    $different[$key] = [guid]::Empty
    Assert-LabThrows { Get-LabSlug @different } '*non-empty GUIDs*'
}

$callerState = @{ Arguments = @(); Response = @{ id = $slugInputs.CallerObjectId }; ExitCode = 0 }
$oldExitCode = $global:LASTEXITCODE
function az {
    $callerState.Arguments = @($args)
    $global:LASTEXITCODE = $callerState.ExitCode
    if ($args[0] -eq 'account') {
        return $callerState.Account | ConvertTo-Json
    }
    $callerState.Response | ConvertTo-Json
}
try {
    $caller = Get-LabCallerObjectId -SubscriptionId $slugInputs.SubscriptionId -CallerType user
    Assert-Lab ($caller -eq [guid]$slugInputs.CallerObjectId) 'User lookup must return the object ID.'
    Assert-Lab ($callerState.Arguments -contains 'https://graph.microsoft.com/v1.0/me?$select=id') 'User lookup must query the signed-in user.'
    Assert-Lab ($callerState.Arguments -contains $slugInputs.SubscriptionId) 'Caller lookup must use the selected subscription.'
    $clientId = 'abcdefab-cdef-abcd-efab-cdefabcdefab'
    $caller = Get-LabCallerObjectId -SubscriptionId $slugInputs.SubscriptionId -CallerType servicePrincipal -CallerName $clientId
    Assert-Lab ($caller -eq [guid]$slugInputs.CallerObjectId) 'Service principal lookup must return object ID, not client ID.'
    Assert-Lab ($callerState.Arguments -contains "https://graph.microsoft.com/v1.0/servicePrincipals(appId='$clientId')?`$select=id") 'Service principal lookup must select the caller application.'
    foreach ($id in @($null, 'not-a-guid', [guid]::Empty.ToString())) {
        $callerState.Response = @{ id = $id }
        Assert-LabThrows { Get-LabCallerObjectId -SubscriptionId $slugInputs.SubscriptionId -CallerType user } '*valid object ID*'
    }
    Assert-LabThrows { Get-LabCallerObjectId -SubscriptionId $slugInputs.SubscriptionId -CallerType servicePrincipal -CallerName 'systemAssignedIdentity' } '*explicit stable -Slug*'
    Assert-LabThrows { Get-LabCallerObjectId -SubscriptionId $slugInputs.SubscriptionId -CallerType unknown } '*Unsupported*'
    $callerState.ExitCode = 1
    Assert-LabThrows { Get-LabCallerObjectId -SubscriptionId $slugInputs.SubscriptionId -CallerType user } '*Azure CLI failed*'

    $callerState.ExitCode = 0
    $callerState.Response = @{ id = $slugInputs.CallerObjectId }
    $callerState.Account = @{ tenantId = $slugInputs.TenantId; user = @{ type = 'user'; name = 'test-user' } }
    foreach ($explicit in @($false, $true)) {
        $deployInputs = @{
            SubscriptionId = $slugInputs.SubscriptionId
            AdminPassword = ConvertTo-SecureString 'test-only-password' -AsPlainText -Force
            RdpSourceCidr = '0.0.0.0/0'
            WhatIf = $true
        }
        $expectedSlug = $slug
        if ($explicit) {
            $deployInputs.Slug = 'existing123'
            $expectedSlug = $deployInputs.Slug
            $callerState.Account.user.type = 'unsupported'
        }
        $messages = @()
        try {
            & "$root\scripts\Deploy-Lab.ps1" @deployInputs 6>&1 | ForEach-Object { $messages += "$_" }
            throw 'FAIL: Deployment must stop at invalid RDP CIDR before creating local files or Azure resources.'
        }
        catch {
            Assert-Lab ($_.Exception.Message -like '*unrestricted*') "Unexpected deployment error: $($_.Exception.Message)"
        }
        Assert-Lab ($messages -contains "Lab slug: $expectedSlug") 'Deployment must use the calculated or explicitly supplied slug.'
        $expectedCommand = if ($explicit) { 'account' } else { 'rest' }
        Assert-Lab ($callerState.Arguments[0] -eq $expectedCommand) 'Only default slugs should require caller lookup.'
    }
}
finally {
    Remove-Item Function:\az
    $global:LASTEXITCODE = $oldExitCode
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
Write-Output 'PASS: syntax, JSON, Flex module packaging/cleanup, deterministic slug, RDP selection, ARM asynchronous completion, REST/SDK identity selection, consent idempotency/pagination and Function success/failure.'
