$ErrorActionPreference = 'Stop'
[Net.ServicePointManager]::SecurityProtocol = [Net.SecurityProtocolType]::Tls12
Install-PackageProvider -Name NuGet -MinimumVersion 2.8.5.201 -Force | Out-Null
$modules = @{
    'Az.Accounts' = '3.0.4'
    'Microsoft.Graph.Authentication' = '2.25.0'
}
foreach ($name in $modules.Keys) {
    if (-not (Get-Module -ListAvailable -Name $name | Where-Object Version -eq $modules[$name])) {
        Install-Module -Name $name -RequiredVersion $modules[$name] -Scope AllUsers -Repository PSGallery -Force -AllowClobber
    }
}
Write-Output 'Azure and Graph authentication modules installed.'
