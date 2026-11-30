# Azure managed identity demo lab

An idempotent Bicep + PowerShell lab for calling
`GET https://graph.microsoft.com/v1.0/organization` without application secrets.
Defaults: UK South, Windows Server 2022, Standard_B2s, Linux Flex Consumption Functions and
Consumption Logic Apps. **Creating this lab incurs Azure charges.**

## Architecture

```mermaid
flowchart TB
    SUB[Azure subscription] --> RG[demo-lab-SLUG-rg]
    RG --> VNET[VNet 10.0.0.0/24]
    VNET --> SN[Single subnet 10.0.0.0/24 + NSG]
    SN --> VM[Windows VM Standard_B2s + public IP]
    RG --> AUT[Automation + two PowerShell runbooks]
    RG --> LA[Consumption Logic App]
    RG --> FN[PowerShell 7.6 Function + Flex Consumption plan + storage]
    RG --> MI[User-assigned managed identity]
    RG --> AI[Application Insights -log]
    AI --> LAW[Log Analytics -law]
    MI -. assigned .-> VM
    MI -. assigned .-> AUT
    MI -. assigned .-> LA
    MI -. assigned .-> FN
    VM --> GRAPH[Microsoft Graph /organization]
    AUT --> GRAPH
    LA --> GRAPH
    FN --> GRAPH
    FN --> AI
    AUT --> LAW
    LA --> LAW
```

Only the VM is inside the VNet. Automation cloud jobs, Consumption Logic Apps
and Functions use their platform networks and public outbound endpoints.
The subnet is explicitly private (no implicit default outbound access); the
VM's Standard public IP provides explicit outbound connectivity for module downloads.
The NSG allows TCP 3389 from the operator's supplied/detected CIDR; other
inbound traffic follows NSG defaults. Nothing is opened to `0.0.0.0/0`.

### Names and identity support

By default, the deployment script deterministically derives a 12-character slug:
the first 12 lowercase hexadecimal characters of SHA-256 over the UTF-8 string
`demo-lab:<subscription-guid>:<tenant-guid>:<caller-object-guid>` (all GUIDs in
lowercase, hyphenated `D` format). The same caller, tenant and subscription always
produce the same slug, regardless of location or workstation. Different callers
in one subscription get separate labs, barring a truncated-hash collision.
The script resolves the signed-in user or service principal's immutable object
ID through Microsoft Graph using the selected subscription's Azure CLI identity,
not a username or the Azure CLI application ID. Graph access failures stop
deployment; there is no subscription-only fallback. Use `Get-LabSlug` from
`scripts\Lab-Helpers.ps1` with all three IDs to calculate it without deploying.
Shared service principals count as one caller: use distinct explicit slugs to
separate their labs. Unsupported caller types also require an explicit slug.
An explicit `-Slug` overrides the default and must be 4-12 lowercase alphanumeric
characters and skips caller lookup. Retain your existing slug when updating an
already deployed lab, including labs using the earlier subscription-only default.
Resources follow `demo-lab-<slug>-<suffix>`:

| Resource | Suffix | System identity | Shared UAMI |
| --- | --- | --- | --- |
| Resource group | rg | Not supported | Not supported |
| VNet / subnet / NSG | vnet / subnet / nsg | Not supported | Not supported |
| Windows VM | vm | Yes | Yes |
| Automation account | aut | Yes | Yes |
| Consumption Logic App | lgapp | No, agreed exception | Yes |
| Function app | fnapp | Yes | Yes |
| User-assigned identity | uami | N/A: itself an identity | N/A |
| Application Insights / Log Analytics | log / law | Not needed for this lab | Not attachable in this configuration |

Consumption Logic Apps support **either** a system identity **or** a single
user identity, not both. This lab deliberately uses the lower-cost,
user-assigned-only option. Standard Logic Apps would be required for both.
Public IP, NIC, OS disk and Function hosting plan use `pip`, `nic`, `osdisk`
and `plan`. Storage names cannot contain hyphens and have a 24-character limit:
`demolab<first-four-slug-chars><deterministic-13-character-hash>`.
VM computer names are truncated to the Windows 15-character limit.
Function and storage names must be globally available; supply a different
explicit slug for a new lab if Azure reports a collision or to create additional
labs in the same subscription. Do not change the slug when updating an existing lab.

There are **four distinct managed identity service principals**: VM system,
Automation system, Function system, and shared UAMI. Each receives Reader at
the resource group and the Graph **application** role `Organization.Read.All`.
Logic Apps use that same UAMI, not a fifth principal.

## Prerequisites

- Windows deployment workstation, PowerShell 7.4+, Azure CLI with Bicep.
- Azure subscription with the following providers registered:
  `Microsoft.Compute`, `Microsoft.Network`, `Microsoft.Automation`,
  `Microsoft.ManagedIdentity`, `Microsoft.Web`, `Microsoft.Logic`,
  `Microsoft.Storage`, `Microsoft.Insights`, `Microsoft.OperationalInsights`.
  Ask the subscription administrator to register any missing providers.
- Permission to create the resource group/resources and role assignments:
  subscription Owner, or Contributor plus Role Based Access Control
  Administrator (or equivalent custom permissions).
- Regional Standard_B2s capacity and two available B-series vCPUs. UK South
  must also support the requested Automation and Linux Flex Consumption offerings.
  Functions require FC1/Flex regional quota, not Windows Consumption Y1 quota.
  Subscription policy/quota can prevent deployment even if Bicep compiles.
- For Graph grants, Privileged Role Administrator or Global Administrator
  with any required PIM activation, plus consent to delegated
  `Application.Read.All` and `AppRoleAssignment.ReadWrite.All`.
- Outbound HTTPS to Azure, Microsoft Graph and the PowerShell package feed.
  Function module bundling lets `Save-Module` use PowerShell's configured
  repository defaults without registering or selecting a repository.
  Packaging prints timestamped stages, working paths, per-module download
  progress and elapsed times, ZIP creation, and staging cleanup. Run
  `scripts\New-FunctionPackage.ps1` with `-Verbose` for detailed module download output.
  The deployment workstation must have connectivity to those feeds. The VM
  installer and Automation imports retain their existing Gallery URLs and
  require Gallery connectivity from those Azure services. The module
  examples use the minimal `Az.Accounts` and `Microsoft.Graph.Authentication`
  modules, not the large Az/Graph meta-packages.

Install the deployment-time Graph dependency explicitly:

```powershell
Install-Module Microsoft.Graph.Authentication -RequiredVersion 2.25.0 -Scope CurrentUser
az login
az bicep version
```

## Deploy

Run from this directory. Choose your subscription explicitly; scripts do not
change the Azure CLI's global default subscription.

```powershell
$subscription = '<subscription-guid>'
. .\scripts\Lab-Helpers.ps1
$account = Invoke-LabAz -Arguments @('account', 'show', '--subscription', $subscription, '-o', 'json') | ConvertFrom-Json
$caller = Get-LabCallerObjectId -SubscriptionId $subscription `
    -CallerType $account.user.type -CallerName $account.user.name
$slug = Get-LabSlug -SubscriptionId $subscription -TenantId $account.tenantId -CallerObjectId $caller
# For an existing lab, use its original slug instead of calculating a new one.
$password = Read-Host 'Windows VM administrator password' -AsSecureString

# Preview changes first. This calls Azure what-if but creates no lab resources.
.\scripts\Deploy-Lab.ps1 -SubscriptionId $subscription -Slug $slug `
    -AdminPassword $password -WhatIf

# Create/update infrastructure, upload Function code and publish both runbooks.
.\scripts\Deploy-Lab.ps1 -SubscriptionId $subscription -Slug $slug `
    -AdminPassword $password

# Grant Graph application permissions / admin consent.
.\scripts\Grant-GraphPermissions.ps1 -OutputsPath ".\.lab\$slug.outputs.json"
$lab = Get-Content ".\.lab\$slug.outputs.json" -Raw | ConvertFrom-Json
```

For a new lab, you can also omit `-Slug` from deployment: the script calculates
and prints it automatically. Interactive users must be permitted to read their
own Graph profile; service principals must be permitted to read their own
service principal object. If directory access is restricted, supply `-Slug`.

`Deploy-Lab.ps1` detects public IPv4 through `https://api.ipify.org` and permits
only that `/32` for RDP. This is the deployment workstation's proxy/VPN/NAT
egress, which might differ from the RDP client's address. Detection failures
stop deployment; there is no unrestricted fallback. Override explicitly:

```powershell
.\scripts\Deploy-Lab.ps1 -SubscriptionId $subscription -Slug $slug `
    -AdminPassword $password -RdpSourceCidr '203.0.113.10/32'
```

Use a real address, not the documentation address above. `-Location` defaults
to `uksouth`; `-AdminUsername` defaults to `labadmin`; `-SkipVmModules` disables
the VM Custom Script Extension if you prefer manual module installation.
Temporary password parameters are ACL-restricted to the current Windows user
and removed in `finally`. No password is written to outputs or source control.
ARM treats `adminPassword` as secure. Function host storage keys remain
platform app settings (not Graph credentials); they are not emitted as outputs.

Deployment outputs are saved in ignored `.lab\<slug>.outputs.json`. Treat
tenant IDs and organization results as lab data and do not publish them.
The Logic App starts **disabled**, so it cannot repeatedly fail before consent.
The Function and runbooks are on-demand; the deployment does not execute them.

### Flex Consumption hosting

The Function uses Linux **FC1 / FlexConsumption**, PowerShell **7.6**, 2048 MB
instances, a maximum scale-out of 40 instances and no always-ready instances.
This follows the working exported Flex template rather than the previous
Windows **Y1 / Dynamic** configuration. FC1 and Y1 are different hosting/quota
models; successful FC1 deployment does not resolve a Y1 quota discrepancy.

Flex stores deployment packages in the private `function-packages` blob
container in the lab storage account. `functionAppConfig` specifies the runtime,
deployment storage and scaling. Legacy `WEBSITE_RUN_FROM_PACKAGE`,
`WEBSITE_CONTENT*` and `FUNCTIONS_WORKER_RUNTIME` settings are not used.
The deployment connection string is an app setting and is never an output.
The two managed identities and existing Reader/Graph permissions are unchanged.

Before creating/updating Azure resources, the deployment builds a ZIP with
`host.json` at its root and modules in `Modules\<name>\<version>`. It downloads
the versions listed in `function\requirements.psd1` from the proxy feed using
a temporary PowerShellGet repository, then removes the repository and staging
files. PowerShellGet (`Register-PSRepository`, `Save-Module`) must be available
locally. A download failure stops deployment rather than uploading incomplete
code. What-if does not download modules or create a package.

Use an up-to-date Azure CLI: `az functionapp deployment source config-zip`
routes Flex code packages through OneDeploy. Remote build is explicitly disabled
because the package already includes its PowerShell modules.

**Existing Y1 deployments:** switching Windows Consumption to Linux Flex is
not an in-place plan/SKU update. If the earlier preflight failed before the
plan/app were created, rerun with the same slug. If a Y1 plan or Windows Function
app already exists, stop and plan its explicit replacement before deploying
this template; replacement changes the Function's system principal, so rerun
Graph consent afterward. This script never deletes existing resources to migrate.

### Out-of-band admin consent

Assigning the Graph app role to a managed identity **is the admin-consent
operation**. There is no separate app-registration permission request or
browser admin-consent URL for these managed identities.

If consent/login fails, or the caller cannot create app role assignments,
the script reports errors and instructions instead of claiming completion.
Send the outputs file and this lab to an authorized tenant administrator.
They install the Graph authentication module, activate their privileged role,
then run:

```powershell
.\scripts\Grant-GraphPermissions.ps1 -OutputsPath '.\.lab\a19f23bc.outputs.json'
```

The script connects to the exact tenant, discovers the Graph service principal
by its well-known application ID, selects the enabled application role,
paginates existing assignments, and creates only missing grants. It retries
bounded 404/429/503 responses for replication/throttling. Successful grants
are preserved when another grant fails. Rerun after addressing any error.
New permissions can take time to propagate, particularly cached managed
identity tokens; a 403 immediately after consent is not proof of a bad grant.

## Run the examples

### VM: modules (goal 3a) and native IMDS REST (goal 3b)

RDP to `vmPublicIp` from the permitted network using the supplied VM credentials.
Copy the two scripts in [examples](examples) to the VM. The extension installs
the pinned modules in Windows PowerShell 5.1's **AllUsers** module path.
Open Windows PowerShell 5.1; if using PowerShell 7 instead, install the modules
into that edition's module path first.

```powershell
# Substitute values from the deployment outputs.
$subscription = '<subscription-guid>'
$rg = 'demo-lab-a19f23bc-rg'
$clientId = '<uamiClientId>'

.\Graph-Modules.ps1 -Identity System -SubscriptionId $subscription -ResourceGroupName $rg
.\Graph-Modules.ps1 -Identity User -UserAssignedClientId $clientId `
    -SubscriptionId $subscription -ResourceGroupName $rg
.\Graph-Rest.ps1 -Platform VM -Identity System
.\Graph-Rest.ps1 -Platform VM -Identity User -UserAssignedClientId $clientId
```

The module example connects both Az and Graph using the selected identity,
reads the resource group to exercise Reader, then calls `/organization`.
The native example uses `169.254.169.254` with `Metadata: true` and the Graph
resource audience; `client_id` selects UAMI. Do not proxy IMDS: PowerShell 7
uses `-NoProxy`; on Windows PowerShell 5.1 ensure proxy bypass for that address.
Both examples emit complete result JSON via `Write-Output` and fail explicitly.
They never print tokens.

### Automation: modules (goal 3c) and native endpoint REST (goal 3d)

Two standalone sources serve both VM and Automation to avoid duplicating
authentication logic: [Graph-Modules.ps1](examples/Graph-Modules.ps1) and
[Graph-Rest.ps1](examples/Graph-Rest.ps1). Deployment publishes them as
`Graph-Modules` and `Graph-Rest` **PowerShell 5.1 cloud-job runbooks**.
It imports pinned Az.Accounts and Microsoft.Graph.Authentication modules.
Before executing, check **Shared Resources > Modules**: both must be Available
(ARM completion is not a substitute for checking asynchronous module import).
If imports fail, inspect their provisioning errors and retry the deployment.

In the portal, open each runbook and select **Start**:

| Runbook | Parameters for system identity | Parameters for user identity |
| --- | --- | --- |
| Graph-Modules | Identity=System, SubscriptionId, ResourceGroupName | Identity=User, UserAssignedClientId, SubscriptionId, ResourceGroupName |
| Graph-Rest | Platform=Automation, Identity=System | Platform=Automation, Identity=User, UserAssignedClientId |

Read **Jobs > job > Output / Errors**. Job streams and job logs also flow to
the Log Analytics workspace through diagnostic settings.
Automation cloud jobs **do not expose the VM IMDS endpoint**. Their equivalent
is `$env:IDENTITY_ENDPOINT` with `X-IDENTITY-HEADER` and `Metadata: true`.
The REST script intentionally uses that supported endpoint for Automation.
This is not a Hybrid Runbook Worker deployment.

### Logic App: UAMI HTTP action (goal 3e)

The deployed [workflow definition](logic-app/workflow.json) uses the built-in
HTTP action with `ManagedServiceIdentity`, the UAMI **resource ID** (not client
ID), and the Graph audience. No connector secret or API connection is required.

After all grants succeed, enable it:

```powershell
$workflowId = "/subscriptions/$subscription/resourceGroups/$($lab.resourceGroupName)/providers/Microsoft.Logic/workflows/$($lab.logicAppName)"
az rest --subscription $subscription --method post `
    --uri "https://management.azure.com$workflowId/enable?api-version=2019-05-01"
```

In the portal choose **Run Trigger > Daily** to run immediately.
Once enabled it also runs daily. **Run history > Get_Organization** shows the
Graph response; **Log_Result** records the result as a Compose output.
HTTP failures terminate the run as Failed, rather than masquerading as success.
WorkflowRuntime diagnostics flow to the workspace, but **diagnostic logs do
not necessarily contain full action bodies**; use run history for the JSON.

### Function App: UAMI native REST (goal 3f)

[Organization/run.ps1](function/Organization/run.ps1) requests a token from
the App Service identity endpoint using `UAMI_CLIENT_ID`, calls Graph,
logs JSON using `Write-Host`, and returns the Graph body as JSON. Failure
logs an error and returns HTTP 500 with a generic error response.
The HTTP trigger requires a Function key; it is not anonymous.

Use **Functions > Organization > Get Function URL** in the portal, then:

```powershell
# Avoid putting keys in URLs, command history, source control or logs.
$key = Read-Host 'Function key' -AsSecureString
$plainKey = [Net.NetworkCredential]::new('', $key).Password
try {
    Invoke-RestMethod -Uri $lab.functionUrl -Headers @{ 'x-functions-key' = $plainKey }
}
finally { $plainKey = $null }
```

Flex does not support PowerShell managed dependencies. Deployment bundles the
same minimal Azure and Graph modules from the proxy feed; startup performs no
Gallery module downloads. `requirements.psd1` is the packaging version manifest,
and `host.json` explicitly disables managed dependencies.
The REST handler itself does not need Graph SDK modules. `profile.ps1` disables
inherited Azure contexts. Function host telemetry uses the UAMI through
`APPLICATIONINSIGHTS_AUTHENTICATION_STRING`; local/key ingestion is disabled
on Application Insights. The UAMI receives **Monitoring Metrics Publisher**
on Application Insights, which permits **all telemetry**, not just metrics.
This is not arbitrary Log Analytics custom-table ingestion: that would require
a Data Collection Rule and additional data-plane configuration/permissions.
Automation/Logic diagnostic settings are Azure platform ingestion, not UAMI writes.
VM output stays in its console unless you redirect it or add an agent.

## Verification

Offline checks (no resource creation or tenant access):

```powershell
az bicep build --file .\infra\main.bicep --stdout > $null
pwsh -NoProfile -File .\tests\Test-Lab.ps1
```

The test script parses PowerShell/JSON and mocks HTTP to check all four REST
identity/platform combinations, audience and identity selection, RDP detection
and rejection, paginated consent idempotency, and Function success/failure.
It also verifies that asynchronous Automation operations are awaited.
Module-example tests check both SDK identity selectors and context cleanup.
Packaging tests check ZIP root layout, pinned module versions, proxy selection
and repository/staging cleanup on both success and download failure.
Offline checks do **not** certify Azure quota, regional availability,
module import completion, token issuance or actual Graph permissions.
Bicep compilation and the offline test suite passed during implementation.
Live Azure/Entra deployment and proxy-feed downloads were not performed during
the Flex migration. Package behavior is tested with mocked module downloads.
Verify proxy connectivity on the deployment workstation and Gallery connectivity
from the VM/Automation services before relying on module installation.
TLS verification is not bypassed.

After deploying, verify:

1. VM, Automation and Function each show system + shared user identity;
   Logic App shows the shared user identity.
2. Resource-group IAM shows four Reader grants and Application Insights IAM
   shows UAMI Monitoring Metrics Publisher.
3. All four managed-identity enterprise applications show consented
   Organization.Read.All application permission.
4. Each VM/runbook identity combination returns JSON with a `value` array
   containing tenant organization data.
5. Logic App run succeeds and Function returns HTTP 200 with the same shape.
6. Function traces appear in Application Insights; in the backing workspace:

   ```kusto
   AppTraces
   | where TimeGenerated > ago(1h)
   | where Message has "identity Graph result"
   | project TimeGenerated, Message
   ```

7. Rerun deployment with the **same slug, subscription, location and password**,
   then rerun consent. Resource names/identity principal IDs remain stable;
   grants are not duplicated. Changing the RDP parameter updates its rule.

Bicep uses incremental resource creation/update and deterministic role-assignment
GUIDs. Runbook PUT/publish and Function ZIP deployment replace code, not
resources. Concurrent deployment of the same lab is not supported; serialize
deployments and consent scripts. Partial failures are recoverable by rerunning.
The VM extension normally does not rerun unless its settings/source change.
Deleting/recreating individual identities changes principal IDs; avoid doing
that as an update mechanism and remove stale grants if recovering manually.

## Costs and cleanup

The VM, OS disk and public IP incur ongoing charges; deallocating the VM stops
compute charges but not disk/IP charges. Functions, Logic Apps, Automation,
storage and telemetry incur usage charges. Workspace retention is 30 days with
a 1 GB/day cap; this can stop ingestion and is **not a complete spending cap**.
Organization data is intentionally logged; use a demo tenant and appropriate
workspace/run-history access and retention.

When finished, deliberately remove only this lab's resource group:

```powershell
az group delete --subscription $subscription --name $lab.resourceGroupName --yes
```

This removes the lab and its managed identities. No script automatically
deletes resources or creates Entra users/app registrations.

## Microsoft references

- [Managed identity support and Logic Apps limits](https://learn.microsoft.com/azure/logic-apps/logic-apps-limits-and-config#managed-identity-limits)
- [Graph PowerShell managed identity authentication](https://learn.microsoft.com/powershell/microsoftgraph/authentication-commands)
- [Assign Microsoft Graph application roles to managed identities](https://learn.microsoft.com/entra/identity-platform/multi-service-web-app-access-microsoft-graph-as-app#grant-access-to-microsoft-graph)
- [Automation user identity and native token endpoint](https://learn.microsoft.com/azure/automation/add-user-assigned-identity)
- [Logic Apps managed identity HTTP authentication](https://learn.microsoft.com/azure/logic-apps/authenticate-with-managed-identity)
- [Functions PowerShell dependency management](https://learn.microsoft.com/azure/azure-functions/functions-reference-powershell#dependency-management)
- [Flex Consumption configuration and code deployment](https://learn.microsoft.com/azure/azure-functions/flex-consumption-how-to?pivots=programming-language-powershell)
- [Application Insights Entra authentication and RBAC](https://learn.microsoft.com/azure/azure-monitor/app/azure-ad-authentication)
