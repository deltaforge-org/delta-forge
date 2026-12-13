// DeltaForge on Azure - pay per use (Azure Marketplace managed application).
//
// THIN wrapper, like the license tiers: the whole implementation lives in
// modules/platform.bicep and every other parameter passes straight through
// (single code path). What differs is how the deployment is paid for: the
// managed application plan bills the DFCU it uses through the Marketplace
// metering service (billing = marketplace). It takes no license key and never
// contacts the DeltaForge console; the control plane reports each hour's
// usage to Microsoft with its managed identity, against the managed
// application it reads from this resource group's managedBy.
//
// There are no packages: every feature is on, and the customer sets the nodes.
// maxComputeNodes is the platform bound of the worker app (Container Apps'
// maxReplicas and the default pool's maximum); the Autoscaling settings can
// lower the pool's maximum at any time, and applying this template again with
// a larger value raises the bound. marketplaceMaxDfcuPerDay is an optional
// daily spending cap.

// ----------------------------- Pass-through params --------------------------
param location string = resourceGroup().location
@minLength(3)
@maxLength(16)
param namePrefix string = 'deltaforge'

param image string = 'ghcr.io/deltaforge-org/deltaforge-server:latest'
param computeImage string = 'ghcr.io/deltaforge-org/deltaforge-compute:latest'
param guiImage string = 'ghcr.io/deltaforge-org/deltaforge-gui:latest'
@description('System Key Vault secret holding a personal access token whose one scope is fleet:scale-target; empty leaves the worker app at computeMinReplicas.')
param scaleTargetTokenSecretName string = ''
@description('Replicas the worker app keeps while nothing asks for more (also the default pool minimum).')
@minValue(0)
@maxValue(64)
param computeMinReplicas int = 1
@description('Most worker replicas: the platform bound of the worker app and the default pool maximum. Lower the pool maximum any time in the Autoscaling settings; apply the template again to raise this bound.')
@minValue(1)
@maxValue(64)
param maxComputeNodes int = 10
@description('The Azure Marketplace plan id usage is reported under, exactly as in Partner Center.')
param marketplacePlanId string = 'payg'
@description('The plan\'s metered dimension id, exactly as in Partner Center; one unit is one DFCU.')
param marketplaceDimension string = 'dfcu'
@description('DFCU the deployment may use per day, a spending cap; 0 for none.')
@minValue(0)
@maxValue(999999999)
param marketplaceMaxDfcuPerDay int = 0
@description('How the platform signs in to PostgreSQL: password, or entra (Microsoft Entra with the deployment identity; choose it on a new deployment).')
@allowed([ 'password', 'entra' ])
param catalogAuth string = 'password'

param registryServer string = ''
param registryUsername string = ''
@secure()
param registryPassword string = ''

param initImage string = 'mcr.microsoft.com/azurelinux/base/core:3.0'
param cpuCores string = '2.0'
param memory string = '4Gi'
param computeCpuCores string = '2.0'
param computeMemory string = '4Gi'

param adminEmail string = 'admin@deltaforge.local'
param engineerEmail string = 'engineer@deltaforge.local'
@secure()
param adminPassword string
@description('Password of the seeded engineer account (the Marketplace wizard generates one). On a second apply, pass the value Key Vault holds as deltaforge-engineer-password.')
@secure()
param engineerPassword string
@description('PostgreSQL administrator password (the Marketplace wizard generates one). On a second apply, pass the value Key Vault holds as deltaforge-postgres-password.')
@secure()
param pgAdminPassword string

param pgAdminUser string = 'dfadmin'
param pgSkuName string = 'Standard_B1ms'
@allowed([ 'Burstable', 'GeneralPurpose', 'MemoryOptimized' ])
param pgTier string = 'Burstable'
param pgStorageGb int = 32
param pgVersion string = '16'

@minValue(100)
@maxValue(102400)
param dataShareGb int = 100

param smtpHost string = ''
param smtpPort int = 587
param smtpUsername string = ''
@secure()
param smtpPassword string = ''
param mailFrom string = ''
param mailFromName string = 'DeltaForge'
param smtpStartTls bool = true
@allowed([ 'none', 'smtp', 'msgraph' ])
param mailProvider string = 'none'
param msgraphTenantId string = ''
param msgraphClientId string = ''
@secure()
param msgraphClientSecret string = ''

// ----------------------- Single sign-on (Microsoft Entra ID) -----------------
// Optional: an app registration made outside this template (deploy/entra-app);
// see modules/platform.bicep for each parameter.
param entraSsoClientId string = ''
param entraSsoTenantId string = tenant().tenantId
@secure()
param entraSsoClientSecret string = ''
param entraSsoAllowedTenants string = ''
param entraSsoDefaultRole string = 'DATA_ANALYST'
param entraSsoGroupMap string = ''


// ----------------------------- Plan constants -------------------------------
var tier = 'payg'

// ----------------------------- Single implementation ------------------------
// Customer usage attribution (Azure Marketplace tracking). Partner Center
// normally injects this pid resource into a marketplace package automatically,
// but it REFUSES when the template already contains its own
// Microsoft.Resources/deployments (the platform module below compiles to one)
// and rejects the package with "utilizes resources of type
// Microsoft.Resources/deployments for purposes other than customer usage
// attribution". So the tracking resource is declared explicitly: an empty
// nested deployment whose NAME is the offer's Customer usage attribution ID
// exactly as shown on the plan's Technical configuration page in Partner
// Center. It deploys nothing.
#disable-next-line no-deployments-resources
resource partnerCenterAttribution 'Microsoft.Resources/deployments@2025-04-01' = {
  name: 'pid-b8a7e106-fdb2-4bc5-8baf-5b0b18009c18-partnercenter'
  properties: {
    mode: 'Incremental'
    template: {
      '$schema': 'https://schema.management.azure.com/schemas/2019-04-01/deploymentTemplate.json#'
      contentVersion: '1.0.0.0'
      resources: []
    }
  }
}

module pool 'modules/platform.bicep' = {
  name: 'df-platform-${tier}'
  params: {
    tier: tier
    maxComputeNodes: maxComputeNodes
    location: location
    namePrefix: namePrefix
    image: image
    computeImage: computeImage
    guiImage: guiImage
    scaleTargetTokenSecretName: scaleTargetTokenSecretName
    computeMinReplicas: computeMinReplicas
    catalogAuth: catalogAuth
    registryServer: registryServer
    registryUsername: registryUsername
    registryPassword: registryPassword
    initImage: initImage
    cpuCores: cpuCores
    memory: memory
    computeCpuCores: computeCpuCores
    computeMemory: computeMemory
    adminEmail: adminEmail
    engineerEmail: engineerEmail
    billing: 'marketplace'
    marketplacePlanId: marketplacePlanId
    marketplaceDimension: marketplaceDimension
    marketplaceMaxDfcuPerDay: marketplaceMaxDfcuPerDay
    adminPassword: adminPassword
    engineerPassword: engineerPassword
    pgAdminPassword: pgAdminPassword
    pgAdminUser: pgAdminUser
    pgSkuName: pgSkuName
    pgTier: pgTier
    pgStorageGb: pgStorageGb
    pgVersion: pgVersion
    dataShareGb: dataShareGb
    smtpHost: smtpHost
    smtpPort: smtpPort
    smtpUsername: smtpUsername
    smtpPassword: smtpPassword
    mailFrom: mailFrom
    mailFromName: mailFromName
    smtpStartTls: smtpStartTls
    mailProvider: mailProvider
    msgraphTenantId: msgraphTenantId
    msgraphClientId: msgraphClientId
    msgraphClientSecret: msgraphClientSecret
    entraSsoClientId: entraSsoClientId
    entraSsoTenantId: entraSsoTenantId
    entraSsoClientSecret: entraSsoClientSecret
    entraSsoAllowedTenants: entraSsoAllowedTenants
    entraSsoDefaultRole: entraSsoDefaultRole
    entraSsoGroupMap: entraSsoGroupMap
  }
}

// ----------------------------- Outputs (forwarded) --------------------------
output step1_LoginToDeltaForge string = pool.outputs.step1_LoginToDeltaForge
output step2_ConnectToolsAndDrivers string = pool.outputs.step2_ConnectToolsAndDrivers
output step3_RetrieveGeneratedCredentials string = pool.outputs.step3_RetrieveGeneratedCredentials
output step4_EnableScaling string = pool.outputs.step4_EnableScaling
output step5_RunYourFirstQuery string = pool.outputs.step5_RunYourFirstQuery
output tier string = pool.outputs.tier
output maxComputeNodes int = pool.outputs.maxComputeNodes
output entraSsoClientId string = pool.outputs.entraSsoClientId
output guiEndpoint string = pool.outputs.guiEndpoint
output appFqdn string = pool.outputs.appFqdn
output controlPlaneApiEndpoint string = pool.outputs.controlPlaneApiEndpoint
output postgresFqdn string = pool.outputs.postgresFqdn
output keyVaultName string = pool.outputs.keyVaultName
output datasourcesKeyVaultName string = pool.outputs.datasourcesKeyVaultName
output blobZoneRoot string = pool.outputs.blobZoneRoot
output computeApp string = pool.outputs.computeApp
