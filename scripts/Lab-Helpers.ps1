function Get-LabSlug {
    param(
        [Parameter(Mandatory)][guid]$SubscriptionId,
        [Parameter(Mandatory)][guid]$TenantId,
        [Parameter(Mandatory)][guid]$CallerObjectId
    )
    if ($SubscriptionId -eq [guid]::Empty -or $TenantId -eq [guid]::Empty -or $CallerObjectId -eq [guid]::Empty) {
        throw 'Slug identifiers must be non-empty GUIDs.'
    }
    $identifiers = @($SubscriptionId, $TenantId, $CallerObjectId) | ForEach-Object {
        $_.ToString('D').ToLowerInvariant()
    }
    $seed = [Text.Encoding]::UTF8.GetBytes("demo-lab:$($identifiers -join ':')")
    $hash = [Security.Cryptography.SHA256]::HashData($seed)
    return [Convert]::ToHexString($hash).ToLowerInvariant().Substring(0, 12)
}

function Get-LabCallerObjectId {
    param(
        [Parameter(Mandatory)][guid]$SubscriptionId,
        [Parameter(Mandatory)][string]$CallerType,
        [string]$CallerName
    )
    switch ($CallerType) {
        'user' { $uri = 'https://graph.microsoft.com/v1.0/me?$select=id' }
        'servicePrincipal' {
            $clientId = [guid]::Empty
            if (-not [guid]::TryParse($CallerName, [ref]$clientId) -or $clientId -eq [guid]::Empty) {
                throw 'Cannot resolve the caller client ID. Supply an explicit stable -Slug.'
            }
            $uri = "https://graph.microsoft.com/v1.0/servicePrincipals(appId='$($clientId.ToString('D'))')?`$select=id"
        }
        default { throw "Unsupported Azure CLI caller type '$CallerType'. Supply an explicit stable -Slug." }
    }
    $caller = Invoke-LabAz -Arguments @(
        'rest', '--subscription', "$SubscriptionId", '--method', 'get',
        '--uri', $uri, '--resource', 'https://graph.microsoft.com/', '-o', 'json'
    ) | ConvertFrom-Json
    $objectId = [guid]::Empty
    if (-not [guid]::TryParse([string]$caller.id, [ref]$objectId) -or $objectId -eq [guid]::Empty) {
        throw 'Caller lookup did not return a valid object ID. Supply an explicit stable -Slug.'
    }
    return $objectId
}

function Invoke-LabAz {
    param([Parameter(Mandatory)][string[]]$Arguments)
    $output = & az @Arguments --only-show-errors
    if ($LASTEXITCODE -ne 0) {
        throw "Azure CLI failed (exit $LASTEXITCODE). Review the preceding error."
    }
    return $output
}

function Get-LabRdpSource {
    param([string]$Cidr)
    if (-not $Cidr) {
        try {
            $ip = (Invoke-RestMethod -Uri 'https://api.ipify.org' -TimeoutSec 15).Trim()
        }
        catch {
            throw "Public IPv4 detection failed. Supply -RdpSourceCidr explicitly. $($_.Exception.Message)"
        }
        $Cidr = "$ip/32"
    }
    if ($Cidr -notmatch '^(\d{1,3}\.){3}\d{1,3}/([1-9]|[12]\d|3[0-2])$') {
        throw 'RDP source must be an explicit IPv4 CIDR with prefix 1-32; unrestricted access is not allowed.'
    }
    $address = $Cidr.Split('/')[0]
    if (@($address.Split('.') | Where-Object { [int]$_ -gt 255 }).Count -gt 0) {
        throw 'RDP source contains an invalid IPv4 address.'
    }
    return $Cidr
}

function Invoke-LabArmOperation {
    param(
        [Parameter(Mandatory)][string]$Uri,
        [Parameter(Mandatory)][ValidateSet('PUT', 'POST')][string]$Method,
        [Parameter(Mandatory)][string]$AccessToken,
        [string]$Body,
        [string]$ContentType = 'application/json'
    )
    if ([uri]$Uri -notmatch '^https://management\.azure\.com/') {
        throw 'ARM operations must target https://management.azure.com/.'
    }
    $headers = @{ Authorization = "Bearer $AccessToken" }
    $request = @{ Uri = $Uri; Method = $Method; Headers = $headers; TimeoutSec = 60 }
    if ($PSBoundParameters.ContainsKey('Body')) {
        $request.Body = [Text.Encoding]::UTF8.GetBytes($Body)
        $request.ContentType = $ContentType
    }
    $response = Invoke-WebRequest @request
    if ($response.StatusCode -eq 202) {
        $pollUri = [string](@($response.Headers['Location'])[0])
        if ($pollUri -notmatch '^https://management\.azure\.com/') {
            throw 'Asynchronous ARM response has no valid management.azure.com Location.'
        }
        $deadline = [DateTime]::UtcNow.AddMinutes(5)
        do {
            if ([DateTime]::UtcNow -ge $deadline) {
                throw "ARM operation timed out: $pollUri"
            }
            Start-Sleep -Seconds 5
            $response = Invoke-WebRequest -Method GET -Uri $pollUri -Headers $headers -TimeoutSec 60
        } while ($response.StatusCode -eq 202)
    }
    if ($response.StatusCode -notin @(200, 201, 204)) {
        throw "Unexpected ARM completion status: $($response.StatusCode)."
    }
}

function Get-LabGraphCollection {
    param([Parameter(Mandatory)][string]$Uri)
    $values = @()
    do {
        $page = Invoke-MgGraphRequest -Method GET -Uri $Uri -OutputType PSObject
        $values += @($page.value)
        $Uri = $page.'@odata.nextLink'
    } while ($Uri)
    return $values
}

function Grant-LabGraphRole {
    param(
        [Parameter(Mandatory)][string]$PrincipalId,
        [Parameter(Mandatory)][string]$GraphPrincipalId,
        [Parameter(Mandatory)][string]$AppRoleId
    )
    $uri = "https://graph.microsoft.com/v1.0/servicePrincipals/$PrincipalId/appRoleAssignments"
    $existing = @(Get-LabGraphCollection -Uri $uri | Where-Object {
        $_.resourceId -eq $GraphPrincipalId -and $_.appRoleId -eq $AppRoleId
    })
    if ($existing.Count -gt 0) {
        Write-Output "Organization.Read.All already granted to $PrincipalId."
        return
    }
    $body = @{
        principalId = $PrincipalId
        resourceId = $GraphPrincipalId
        appRoleId = $AppRoleId
    } | ConvertTo-Json
    Invoke-MgGraphRequest -Method POST -Uri $uri -Body $body -ContentType 'application/json' | Out-Null
    Write-Output "Organization.Read.All granted (admin consent) to $PrincipalId."
}
