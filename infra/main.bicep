targetScope = 'subscription'

@minLength(4)
@maxLength(12)
@description('Stable lowercase alphanumeric slug. Reuse it for every deployment of this lab.')
param slug string
param location string = 'uksouth'
param adminUsername string = 'labadmin'
@secure()
param adminPassword string
@description('Explicit IPv4 CIDR permitted to connect to TCP 3389.')
param rdpSourceCidr string
param installVmModules bool = true

resource rg 'Microsoft.Resources/resourceGroups@2024-03-01' = {
  name: 'demo-lab-${slug}-rg'
  location: location
  tags: {
    purpose: 'managed-identity-lab'
    slug: slug
  }
}

module lab './resources.bicep' = {
  name: 'demo-lab-${slug}-resources'
  scope: rg
  params: {
    slug: slug
    location: location
    adminUsername: adminUsername
    adminPassword: adminPassword
    rdpSourceCidr: rdpSourceCidr
    installVmModules: installVmModules
  }
}

output lab object = lab.outputs.lab
