#Requires -Version 7.4
[CmdletBinding()]
param(
    [Parameter(Mandatory)]
    [guid]$SubscriptionId,
    [ValidatePattern('^[a-z0-9]{4,12}$')]
    [string]$Slug,
    [string]$Location = 'uksouth',
    [string]$AdminUsername = 'labadmin',
    [Parameter(Mandatory)]
    [securestring]$AdminPassword,
    [string]$RdpSourceCidr,
    [switch]$SkipVmModules,
    [switch]$WhatIf
)
$ErrorActionPreference = 'Stop'
. "$PSScriptRoot\Lab-Helpers.ps1"
$root = Split-Path $PSScriptRoot -Parent
$account = Invoke-LabAz -Arguments @('account', 'show', '--subscription', "$SubscriptionId", '-o', 'json') | ConvertFrom-Json
if (-not $account.tenantId) {
    throw 'Sign in using az login before deploying.'
}
if (-not $PSBoundParameters.ContainsKey('Slug')) {
    $callerObjectId = Get-LabCallerObjectId -SubscriptionId $SubscriptionId `
        -CallerType $account.user.type -CallerName $account.user.name
    $Slug = Get-LabSlug -SubscriptionId $SubscriptionId -TenantId $account.tenantId -CallerObjectId $callerObjectId
}
Write-Host "Lab slug: $Slug"
$rdp = Get-LabRdpSource -Cidr $RdpSourceCidr
Write-Host "RDP will be permitted from $rdp. Detection reflects your proxy/VPN egress; override if necessary."
$stateDirectory = Join-Path $root '.lab'
New-Item -ItemType Directory -Path $stateDirectory -Force | Out-Null
$parameterFile = Join-Path $stateDirectory "parameters-$([guid]::NewGuid().ToString('N')).json"
$zip = Join-Path $stateDirectory "function-$Slug.zip"
try {
    # Restrict the temporary password-bearing file to the current Windows user.
    New-Item -ItemType File -Path $parameterFile | Out-Null
    $acl = Get-Acl $parameterFile
    $acl.SetAccessRuleProtection($true, $false)
    $sid = [Security.Principal.WindowsIdentity]::GetCurrent().User
    $rule = [Security.AccessControl.FileSystemAccessRule]::new($sid, 'FullControl', 'Allow')
    $acl.AddAccessRule($rule)
    Set-Acl -Path $parameterFile -AclObject $acl
    $password = [Net.NetworkCredential]::new('', $AdminPassword).Password
    @{
        '$schema' = 'https://schema.management.azure.com/schemas/2019-04-01/deploymentParameters.json#'
        contentVersion = '1.0.0.0'
        parameters = @{
            slug = @{ value = $Slug }
            location = @{ value = $Location }
            adminUsername = @{ value = $AdminUsername }
            adminPassword = @{ value = $password }
            rdpSourceCidr = @{ value = $rdp }
            installVmModules = @{ value = -not $SkipVmModules.IsPresent }
        }
    } | ConvertTo-Json -Depth 10 | Set-Content -Path $parameterFile -Encoding utf8
    $password = $null
    $operation = if ($WhatIf) { 'what-if' } else { 'create' }
    $arguments = @(
        'deployment', 'sub', $operation,
        '--subscription', "$SubscriptionId",
        '--name', "demo-lab-$Slug",
        '--location', $Location,
        '--template-file', "$root\infra\main.bicep",
        '--parameters', "@$parameterFile"
    )
    if ($WhatIf) {
        Invoke-LabAz -Arguments $arguments
        return
    }
    & "$PSScriptRoot\New-FunctionPackage.ps1" -SourceDirectory "$root\function" -DestinationPath $zip
    $result = Invoke-LabAz -Arguments ($arguments + @('-o', 'json')) | ConvertFrom-Json
    $lab = $result.properties.outputs.lab.value
    if (-not $lab.resourceGroupName) {
        throw 'Deployment did not return the expected lab outputs.'
    }
    $outputsPath = Join-Path $stateDirectory "$Slug.outputs.json"
    $lab | ConvertTo-Json -Depth 10 | Set-Content $outputsPath -Encoding utf8

    Invoke-LabAz -Arguments @(
        'functionapp', 'deployment', 'source', 'config-zip',
        '--subscription', "$SubscriptionId", '--resource-group', $lab.resourceGroupName,
        '--name', $lab.functionAppName, '--src', $zip, '--build-remote', 'false', '-o', 'none'
    )

    $base = "https://management.azure.com/subscriptions/$SubscriptionId/resourceGroups/$($lab.resourceGroupName)/providers/Microsoft.Automation/automationAccounts/$($lab.automationAccountName)"
    $armToken = Invoke-LabAz -Arguments @(
        'account', 'get-access-token', '--subscription', "$SubscriptionId",
        '--resource', 'https://management.azure.com/', '-o', 'json'
    ) | ConvertFrom-Json
    foreach ($name in @('Graph-Modules', 'Graph-Rest')) {
        $uri = "$base/runbooks/${name}?api-version=2023-11-01"
        $bodyFile = Join-Path $stateDirectory "$name-$Slug.json"
        try {
            @{
                location = $Location
                properties = @{
                    runbookType = 'PowerShell'
                    draft = @{}
                    logProgress = $false
                    logVerbose = $false
                    description = 'Managed identity organization demo (Windows PowerShell 5.1 cloud job).'
                }
            } | ConvertTo-Json -Depth 10 | Set-Content $bodyFile -Encoding utf8
            Invoke-LabAz -Arguments @('rest', '--subscription', "$SubscriptionId", '--method', 'put',
                '--uri', $uri, '--body', "@$bodyFile", '-o', 'none')
            Invoke-LabArmOperation -Method PUT -AccessToken $armToken.accessToken `
                -Uri "$base/runbooks/$name/draft/content?api-version=2023-11-01" `
                -ContentType 'text/powershell' -Body (Get-Content "$root\examples\$name.ps1" -Raw)
            Invoke-LabArmOperation -Method POST -AccessToken $armToken.accessToken `
                -Uri "$base/runbooks/$name/publish?api-version=2023-11-01"
            $published = Invoke-LabAz -Arguments @('rest', '--subscription', "$SubscriptionId",
                '--method', 'get', '--uri', $uri, '-o', 'json') | ConvertFrom-Json
            if ($published.properties.state -ne 'Published') {
                throw "Runbook $name did not reach Published state."
            }
        }
        finally {
            if (Test-Path $bodyFile) { Remove-Item -LiteralPath $bodyFile }
        }
    }
    Write-Host "Infrastructure and code deployed. Outputs: $outputsPath"
    Write-Host 'Next: run Grant-GraphPermissions.ps1. Logic App remains disabled until consent is granted.'
}
finally {
    $armToken = $null
    if (Test-Path $parameterFile) { Remove-Item -LiteralPath $parameterFile }
    if (Test-Path $zip) { Remove-Item -LiteralPath $zip }
}
