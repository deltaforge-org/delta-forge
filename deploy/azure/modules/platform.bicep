// DeltaForge on Azure Container Apps: the one layout behind the Marketplace
// plan wrappers (licensed.bicep for every license key, payg.bicep for Azure
// billing). Each wrapper sets only `tier` and `maxComputeNodes` and
// instantiates this module; the body is never copied per plan (single code path).
//
// The layout (docs/design/compute-single-entry-plan.md E12, E14, after SQLFlow's
// deploy/bicep/):
//   - The control-plane app (`<prefix>-server`): one replica, the one ingress
//     every client and every worker reaches; PostgreSQL flexible server, Blob +
//     NFS storage, Key Vault, a VNet-integrated managed environment.
//   - The GUI app (`<prefix>`): the browser GUI on its own managed-TLS FQDN.
//   - The worker app (`<prefix>-compute`) for the default pool: no ingress. A
//     replica polls the control plane for work and uploads its answers over
//     connections it opens itself. Container Apps' KEDA `metrics-api` rule holds
//     the app at the replica target the control plane publishes
//     (GET /api/v1/fleet/scale-target); the control plane starts and stops
//     nothing and calls no Azure API for compute.
//   - Every replica joins with the worker app's own managed identity, which the
//     control plane accepts for the default pool only
//     (DELTA_FORGE_POOL_IDENTITIES): no join secret exists. The control-plane
//     and GUI apps read their secrets as Key Vault references through the
//     deployment identity (6b.5), and with catalogAuth = entra sign in to
//     PostgreSQL with it (6b.6).

// =============================== Tier / pool ================================
@description('Plan this template is packaged for (licensed, or payg for Azure Marketplace pay per use). Informational; drives resource tags only.')
param tier string

@description('Most replicas of the worker app. The control-plane app runs no compute node of its own, so it bounds the nodes the license permits (the autoscaler clamps the pool to the license); keep one in hand for the replica a new revision starts before the old one stops.')
@minValue(1)
@maxValue(64)
param maxComputeNodes int

// =============================== Core =======================================
@description('Location for all resources.')
param location string = resourceGroup().location

@description('Short prefix for resource names. Lowercase letters and digits.')
@minLength(3)
@maxLength(16)
param namePrefix string = 'deltaforge'

@description('DeltaForge Platform container image. Defaults to the published public image; override only for a private/air-gapped registry.')
param image string = 'ghcr.io/deltaforge-org/deltaforge-server:latest'

@description('DeltaForge Compute (worker) container image every replica of the worker app runs. Defaults to the published public image.')
param computeImage string = 'ghcr.io/deltaforge-org/deltaforge-compute:latest'

@description('DeltaForge GUI container image (browser GUI, HTTP-serving headless mode) for the dedicated GUI app. Defaults to the published public image.')
param guiImage string = 'ghcr.io/deltaforge-org/deltaforge-gui:latest'

@description('Deploy the client apps (GUI + worker app). Staged-deploy gate: deploy once with false (Postgres + the authoritative server only), wait for the server to finish bootstrapping the shared catalog, then deploy again with true to bring up the GUI and the workers against a seeded database. ARM dependsOn orders resource CREATION but not runtime READINESS, so this gate is what enforces pg -> server-bootstrapped -> gui/compute.')
param deployClients bool = true

@description('Name of a secret in the system Key Vault holding a personal access token whose one scope is fleet:scale-target (an administrator: POST /api/v1/account/tokens with "scopes": ["fleet:scale-target"]). The scale rule presents it to the target endpoint. Empty deploys the worker app at computeMinReplicas, unscaled, until one is added and the template applied again.')
param scaleTargetTokenSecretName string = ''
@description('Replicas the worker app keeps while nothing asks for more, so the first query does not wait for a cold start. Also the default pool\'s minimum in the control plane, so both agree.')
@minValue(0)
@maxValue(64)
param computeMinReplicas int = 1

@description('How the control plane and the GUI sign in to PostgreSQL. password: the admin password in a Key Vault reference (the default, and the only choice for a deployment made before this option, whose tables the admin owns). entra: Microsoft Entra authentication with the deployment identity; no database password is used. Choose entra on a NEW deployment.')
@allowed([ 'password', 'entra' ])
param catalogAuth string = 'password'

@description('Private registry login server (e.g. <acr>.azurecr.io). Leave empty to pull the default public images.')
param registryServer string = ''
@description('Private registry username. Only with registryPassword; leave both empty to pull by identity (grant AcrPull to the deployment identity).')
param registryUsername string = ''
@description('Private registry password / token. Leave empty to pull by managed identity (AcrPull), which keeps no registry secret.')
@secure()
param registryPassword string = ''

@description('Root init image (chowns the NFS /data mount for the non-root engine). Microsoft Container Registry, no Docker Hub rate limit.')
param initImage string = 'mcr.microsoft.com/azurelinux/base/core:3.0'

@description('vCPU for the Platform container (Consumption: 0.25-4).')
param cpuCores string = '2.0'
@description('Memory for the Platform container (e.g. 4Gi). Must pair with cpuCores.')
param memory string = '4Gi'

@description('vCPU for each worker replica (Consumption: 0.25-4).')
param computeCpuCores string = '2.0'
@description('Memory for each worker replica (e.g. 4Gi). Must pair with computeCpuCores.')
param computeMemory string = '4Gi'
@description('Most bytes the queries of one worker replica may spill to its disk together (DELTA_FORGE_SPILL_MAX_BYTES). A Consumption replica above 1 vCPU has 8 GiB of disk for everything; the default, 5 GiB, leaves room for the image and logs, because a replica whose disk fills is restarted and every query on it ends.')
param computeSpillMaxBytes string = '5368709120'

// =========================== Seeded accounts ================================
@description('Seeded admin account email.')
param adminEmail string = 'admin@deltaforge.local'
@description('Seeded engineer account email.')
param engineerEmail string = 'engineer@deltaforge.local'
@description('DeltaForge license key, required when billing = license. Get a free Community license by registering at https://console.deltaforge.org, then paste the key here. Subscription auto-provisioning is intentionally NOT used: it captures no customer identity, so registration is required so the account is known. Empty when billing = marketplace.')
@secure()
param licenseKey string = ''

@description('DeltaForge console (license service) base URL used for subscription-attested auto-provisioning when no licenseKey is supplied.')
param consoleUrl string = 'https://console.deltaforge.org'

@description('How the deployment is paid for: license (a DeltaForge license key, licenseKey) or marketplace (an Azure Marketplace managed application plan bills the DFCU it uses; no key, no contact with the DeltaForge console).')
@allowed([ 'license', 'marketplace' ])
param billing string = 'license'
@description('The Azure Marketplace plan id the usage is reported under (billing = marketplace).')
param marketplacePlanId string = ''
@description('The plan\'s metered dimension id; one unit is one DFCU (billing = marketplace).')
param marketplaceDimension string = 'dfcu'
@description('DFCU the deployment may use per day, a spending cap; 0 for none (billing = marketplace).')
@minValue(0)
@maxValue(999999999)
param marketplaceMaxDfcuPerDay int = 0

// The admin password is the buyer's own login. The engineer and PostgreSQL
// passwords are internal: the Marketplace wizard generates them (guid(); a v4
// GUID satisfies the bootstrap policy: 36 chars, a literal '4' digit, hyphen
// symbols) and both are stored in the SYSTEM Key Vault
// (deltaforge-engineer-password / deltaforge-postgres-password below). All
// three are required, with no generated default: a default of newGuid() is a
// NEW value on every deployment, so applying the template again (step 4, an
// upgrade) changed the database's password under the running apps and left
// the vault's engineer password unlike the account's, which bootstrap seeds
// once (found by scripts/platform-e2e/azure_e2e.py, 2026-12-10). A second
// apply passes the values the vault holds, as SQLFlow's template requires its
// SQL password on every apply.
@secure()
param adminPassword string
@description('Password of the seeded engineer account. On a second apply, pass the value Key Vault holds as deltaforge-engineer-password.')
@secure()
param engineerPassword string
@description('PostgreSQL administrator password. On a second apply, pass the value Key Vault holds as deltaforge-postgres-password.')
@secure()
param pgAdminPassword string

// =============================== PostgreSQL =================================
param pgAdminUser string = 'dfadmin'
param pgSkuName string = 'Standard_B1ms'
@allowed([ 'Burstable', 'GeneralPurpose', 'MemoryOptimized' ])
param pgTier string = 'Burstable'
param pgStorageGb int = 32
param pgVersion string = '16'

// =============================== Storage ====================================
@description('Premium NFS file share size (GiB) for /data. Premium minimum is 100.')
@minValue(100)
@maxValue(102400)
param dataShareGb int = 100

// ================== Mailer (SMTP / Microsoft Entra Graph) ==================
// Provider selector. 'none' logs mail instead of sending. Back-compat: with
// provider 'none' a non-empty smtpHost still enables SMTP, so parameter files
// written before the selector existed keep deploying unchanged.
@allowed([ 'none', 'smtp', 'msgraph' ])
param mailProvider string = 'none'
param smtpHost string = ''
param smtpPort int = 587
param smtpUsername string = ''
@secure()
param smtpPassword string = ''
param mailFrom string = ''
param mailFromName string = 'DeltaForge'
param smtpStartTls bool = true
// Microsoft Entra application (Microsoft Graph sendMail, app-only). mailFrom
// must be a real mailbox in the tenant; the app registration needs the Graph
// application permission Mail.Send with admin consent.
param msgraphTenantId string = ''
param msgraphClientId string = ''
@secure()
param msgraphClientSecret string = ''

// ==================== Single sign-on (Microsoft Entra ID) ===================
// Optional and additive: with entraSsoClientId empty this deploys the
// password-only login. With it, the control plane seeds an Entra identity
// provider at boot (identity_seed in delta-forge-control).
//
// The app registration is made outside this template (deploy/entra-app, the
// Terraform module, or entra-app.bicep deployed on its own): a Marketplace
// template carries Azure resources only, and the Microsoft Graph extension
// fails Microsoft's template checks. Give the registration the redirect URI
// <controlPlaneApiEndpoint output>/api/v1/auth/sso/callback on the Web
// platform, and a client secret: Entra redeems a web client's code only with one.
@description('Application (client) id of the Entra app registration people sign in with. Empty: password sign-in only.')
param entraSsoClientId string = ''
@description('The tenant people sign in from; the subscription\'s own tenant by default.')
param entraSsoTenantId string = tenant().tenantId
@description('Client secret of that app registration, kept in the system Key Vault.')
@secure()
param entraSsoClientSecret string = ''
@description('Further Entra tenant ids allowed to sign in, comma separated (the registration must then be multi-tenant).')
param entraSsoAllowedTenants string = ''
@description('Role a person with no role yet receives at sign-in when no rule matches: DATA_ANALYST, DATA_ENGINEER, SECURITYADMIN, ACCOUNTADMIN or a role you created.')
param entraSsoDefaultRole string = 'DATA_ANALYST'
@description('Claim-to-role rules, most privileged first, e.g. \'<group id> => ACCOUNTADMIN; roles/equals:DeltaForge.Engineer => DATA_ENGINEER\'. Empty: everyone starts with the default role.')
param entraSsoGroupMap string = ''

// ============================ Derived names =================================
// Names are READABLE and deploy-scoped. The instance stem comes from the resource
// group name (e.g. 'deltaforge-t11' -> 'dft11'), so every object says at a glance
// WHICH deployment and WHAT role it is (dft11blob…, dft11nfs…, dft11kv…, dft11dskv…,
// dft11-pg-…) instead of an opaque hash. Globally-unique cross-tenant DNS names
// (storage accounts, Key Vaults, PostgreSQL) still carry a uniqueness token derived
// from uniqueString(resourceGroup().id) so two installs never collide across tenants,
// but it is trimmed to 6 chars (from 13) so the readable stem dominates. `take`
// clamps each to Azure's length limit (storage + Key Vault are 24 chars; storage
// allows no hyphens; `instance` and `uniq` are already hyphen-free + lowercased).
var suffix = uniqueString(resourceGroup().id)
var instance = toLower(replace(replace(resourceGroup().name, 'deltaforge-', 'df'), '-', ''))
var uniq = substring(suffix, 0, 6)
var pgServerName = toLower('${instance}-pg-${uniq}')
var blobStorageName = toLower(take('${instance}blob${uniq}', 24))
var nfsStorageName = toLower(take('${instance}nfs${uniq}', 24))
// Two Key Vaults, separated by purpose. SYSTEM vault (keyVaultName): DeltaForge's
// own secrets (Postgres/admin/engineer passwords, license, signing material),
// wired to the platform via AZURE_KEY_VAULT_URL. DATASOURCES vault (dsKeyVaultName):
// customer data-source connection credentials, referenced per credential-storage
// backend. Keeping them apart means a data-source secret breach never touches the
// platform's own keys, and vice versa.
// Key Vaults allow hyphens, so separate the parts for readability: dft11-kv-<hash>,
// dft11-dskv-<hash>. (Storage accounts above CANNOT: Azure permits only lowercase
// letters + digits there, so blob/nfs stay concatenated: dft11blob<hash>.)
var keyVaultName = toLower(take('${instance}-kv-${uniq}', 24))
var dsKeyVaultName = toLower(take('${instance}-dskv-${uniq}', 24))
var logWorkspaceName = '${namePrefix}-logs'
var envName = '${namePrefix}-env'
var serverAppName = '${namePrefix}-server'
var vnetName = '${namePrefix}-vnet'
var subnetName = '${namePrefix}-snet'
var envStorageName = 'data'
var blobContainerName = 'deltatables'
var databaseName = 'deltaforge'
var pgFqdn = '${pgServerName}.postgres.database.azure.com'
// With Entra sign-in the URL names the deployment identity's database principal
// and carries no password: every new connection gets a token (6b.6,
// DELTA_FORGE_DB_AUTH=entra).
var entraCatalog = catalogAuth == 'entra'
var dbDsn = entraCatalog
  ? 'postgres://${deploymentIdentityName}@${pgFqdn}:5432/${databaseName}?sslmode=require'
  : 'postgres://${pgAdminUser}:${pgAdminPassword}@${pgFqdn}:5432/${databaseName}?sslmode=require'
// Registry pull: a password when one is given, the managed identity otherwise.
var registryByIdentity = !empty(registryServer) && empty(registryPassword)
// One user-assigned identity, made before the apps, that resolves the platform
// and GUI apps' Key Vault references (so its grant exists before either app
// starts) and, with entra, signs both in to PostgreSQL as one database
// principal. The apps keep their system-assigned identities for everything
// else (storage, the datasources vault).
var deploymentIdentityName = '${namePrefix}-deployment'
// The worker app's identity (see computeIdentity).
var computeIdentityName = '${namePrefix}-compute'
// Node drain after SIGTERM, and the platform's grace above it (6.3). The target
// falls only while every replica is idle, so a scale-in stops an empty one; the
// grace matters for terminations the platform starts on its own (a revision
// change, a host move). Container Apps honours at most 600 s (S0 V0).
var computeDrainSecs = 270
var computeTerminationGraceSecs = 300
var blobZoneRoot = 'abfss://${blobContainerName}@${blobStorageName}.dfs.${environment().suffixes.storage}'
// SMTP stays host-driven for back-compat (pre-selector parameter files set
// only smtpHost); an explicit msgraph selection takes precedence. Graph is
// only wired when the full app-only credential triple is present; a partial
// config falls back to logged mail rather than a container that cannot boot.
var smtpConfigured = mailProvider != 'msgraph' && !empty(smtpHost)
var msgraphConfigured = mailProvider == 'msgraph' && !empty(msgraphTenantId) && !empty(msgraphClientId) && !empty(msgraphClientSecret)
var entraSsoConfigured = !empty(entraSsoClientId)
var entraUsesSecret = entraSsoConfigured && !empty(entraSsoClientSecret)
var roleBlobContributor = 'ba92f5b4-2d11-453d-a403-e96b0029c9fe' // Storage Blob Data Contributor
var roleKvSecretsOfficer = 'b86a8fe4-44ce-4948-aee5-eccb2c155cd7'  // Key Vault Secrets Officer (get + LIST + set + delete; the platform hosts secrets and the backend probe lists secrets)
var roleKvSecretsUser = '4633458b-17de-408a-b874-0445c86b69e6'     // Key Vault Secrets User (data-plane get/list; the deployment identity and the deploying principal)
var roleReader = 'acdd72a7-3385-48ef-bd42-f606fba81ae7'            // Reader (Azure Marketplace billing: the control planes read their resource group's managedBy)
// Azure Marketplace billing settings for the control plane and the GUI app
// (both run a control plane; the GUI's is passive and only reads the verdict).
var marketplaceBilled = billing == 'marketplace'
var billingEnv = marketplaceBilled ? [
  { name: 'DELTA_FORGE_BILLING', value: 'marketplace' }
  { name: 'DELTA_FORGE_MARKETPLACE_PLAN_ID', value: marketplacePlanId }
  { name: 'DELTA_FORGE_MARKETPLACE_DIMENSION', value: marketplaceDimension }
  { name: 'DELTA_FORGE_MARKETPLACE_MAX_DFCU_PER_DAY', value: string(marketplaceMaxDfcuPerDay) }
] : []
// ACA TLS-terminates ONLY the main ingress (443). Clients (ODBC/ADBC/CLI) and the
// workers reach the CONTROL-PLANE API over managed TLS, so the control-plane API
// (3000) is the MAIN ingress. The GUI app serves the web bridge (3031: browser SPA
// + /api/invoke). A worker's health listener is on 3031, inside its replica only.
var cpApiPort = 3000
var ingressPort = 3031
var appFqdn = '${serverAppName}.${env.properties.defaultDomain}'
var publicUrl = 'https://${appFqdn}'
// The GUI (deltaforge binary, headless mode = HTTP only) runs as its OWN container
// app so it gets its OWN managed-TLS 443 FQDN, instead of being a plain-HTTP
// additional port on the server. ACA TLS-terminates one ingress per app, so a
// dedicated app is the only way to serve the GUI over HTTPS alongside the HTTPS
// control-plane API. The deployed name is exactly the prefix (deltaforge).
var guiAppName = namePrefix
var guiFqdn = '${guiAppName}.${env.properties.defaultDomain}'
var guiPublicUrl = 'https://${guiFqdn}'

var computeAppName = '${namePrefix}-compute'

// =============================== Networking =================================
// Container Apps NFS requires a VNet-integrated environment; the subnet is
// delegated to the environment and carries a Storage service endpoint so the
// Premium NFS account can be locked to this VNet.
resource vnet 'Microsoft.Network/virtualNetworks@2025-09-01' = {
  name: vnetName
  location: location
  properties: {
    addressSpace: { addressPrefixes: [ '10.20.0.0/16' ] }
    subnets: [
      {
        name: subnetName
        properties: {
          addressPrefix: '10.20.0.0/23'
          delegations: [
            { name: 'aca', properties: { serviceName: 'Microsoft.App/environments' } }
          ]
          serviceEndpoints: [
            { service: 'Microsoft.Storage' }
          ]
        }
      }
    ]
  }
}

// =============================== PostgreSQL =================================
resource pg 'Microsoft.DBforPostgreSQL/flexibleServers@2025-08-01' = {
  name: pgServerName
  location: location
  sku: { name: pgSkuName, tier: pgTier }
  properties: {
    version: pgVersion
    administratorLogin: pgAdminUser
    administratorLoginPassword: pgAdminPassword
    storage: { storageSizeGB: pgStorageGb }
    network: { publicNetworkAccess: 'Enabled' }
    highAvailability: { mode: 'Disabled' }
    backup: { backupRetentionDays: 7, geoRedundantBackup: 'Disabled' }
    // Entra sign-in for the deployment identity (6b.6); the admin password
    // stays enabled as the break-glass login.
    authConfig: {
      activeDirectoryAuth: entraCatalog ? 'Enabled' : 'Disabled'
      passwordAuth: 'Enabled'
      tenantId: subscription().tenantId
    }
  }
}

// The deployment identity (see deploymentIdentityName). Made before any app.
resource deploymentIdentity 'Microsoft.ManagedIdentity/userAssignedIdentities@2024-11-30' = {
  name: deploymentIdentityName
  location: location
  tags: { 'deltaforge-tier': tier, 'deltaforge-role': 'deployment-identity' }
}

// The worker app's identity, made before any app: every replica joins the
// control plane with it, and reads and writes the storage account and the
// datasources vault with it. The control plane admits it for the default pool
// only (DELTA_FORGE_POOL_IDENTITIES on the control-plane app), so its principal
// id must be known when that app is configured; a user-assigned identity is.
resource computeIdentity 'Microsoft.ManagedIdentity/userAssignedIdentities@2024-11-30' = {
  name: computeIdentityName
  location: location
  tags: { 'deltaforge-tier': tier, 'deltaforge-role': 'compute-identity' }
}

// With entra the deployment identity is a database principal (an Entra
// administrator of the server), so the platform and the GUI sign in as one
// principal and own the catalog's objects together.
module pgEntraAdmin 'pg-entra-admin.bicep' = if (entraCatalog) {
  name: 'df-pg-entra-admin'
  params: {
    serverName: pg.name
    principalId: deploymentIdentity.properties.principalId
    principalName: deploymentIdentityName
    tenantId: subscription().tenantId
  }
  // Serialized after the other server operations (ServerIsBusy, see below).
  dependsOn: [ pgExtensions ]
}
// The three PG children are explicitly SERIALIZED (firewall -> database ->
// configuration). They are siblings, so ARM would otherwise create them in
// parallel, and PostgreSQL Flexible Server rejects concurrent management
// operations on one server with "ServerIsBusy: Cannot complete operation
// while server ... is busy processing another operation" (failed a t12
// provision; earlier deploys just won the timing race).
resource pgFirewallAzure 'Microsoft.DBforPostgreSQL/flexibleServers/firewallRules@2025-08-01' = {
  parent: pg
  name: 'AllowAzureServices'
  properties: { startIpAddress: '0.0.0.0', endIpAddress: '0.0.0.0' }
}
resource pgDatabase 'Microsoft.DBforPostgreSQL/flexibleServers/databases@2025-08-01' = {
  parent: pg
  name: databaseName
  properties: { charset: 'UTF8', collation: 'en_US.utf8' }
  dependsOn: [ pgFirewallAzure ]
}
resource pgExtensions 'Microsoft.DBforPostgreSQL/flexibleServers/configurations@2025-08-01' = {
  parent: pg
  name: 'azure.extensions'
  properties: { value: 'btree_gist', source: 'user-override' }
  dependsOn: [ pgDatabase ]
}

// ========================= Blob storage (table data) =======================
resource blobStorage 'Microsoft.Storage/storageAccounts@2026-04-01' = {
  name: blobStorageName
  location: location
  sku: { name: 'Standard_LRS' }
  kind: 'StorageV2'
  // isHnsEnabled = ADLS Gen2 (hierarchical namespace). DeltaForge addresses
  // tables over abfss:// and relies on real directory semantics, so the account
  // MUST be Gen2, not a flat Blob (Gen1-style) account. This flag is immutable
  // after creation, so a flat account can never be upgraded in place.
  // allowSharedKeyAccess false: the tables are reached by managed identity
  // only (the control-plane, GUI and worker identities hold roles below), so
  // no account key can read or write them.
  properties: { minimumTlsVersion: 'TLS1_2', allowBlobPublicAccess: false, isHnsEnabled: true, allowSharedKeyAccess: false }
}
resource blobService 'Microsoft.Storage/storageAccounts/blobServices@2026-04-01' = {
  parent: blobStorage
  name: 'default'
}
resource tablesContainer 'Microsoft.Storage/storageAccounts/blobServices/containers@2026-04-01' = {
  parent: blobService
  name: blobContainerName
  properties: { publicAccess: 'None' }
}

// ===================== Premium NFS storage (/data disk) =====================
// FileStorage (premium) is required for NFS shares. NFS is not encrypted in
// transit, so secure-transfer is off and the account is locked to the VNet.
resource nfsStorage 'Microsoft.Storage/storageAccounts@2026-04-01' = {
  name: nfsStorageName
  location: location
  sku: { name: 'Premium_LRS' }
  kind: 'FileStorage'
  properties: {
    supportsHttpsTrafficOnly: false
    minimumTlsVersion: 'TLS1_2'
    publicNetworkAccess: 'Enabled'
    networkAcls: {
      defaultAction: 'Deny'
      virtualNetworkRules: [
        { id: '${vnet.id}/subnets/${subnetName}', action: 'Allow' }
      ]
    }
  }
}
resource nfsFileService 'Microsoft.Storage/storageAccounts/fileServices@2026-04-01' = {
  parent: nfsStorage
  name: 'default'
}
resource nfsShare 'Microsoft.Storage/storageAccounts/fileServices/shares@2026-04-01' = {
  parent: nfsFileService
  name: envStorageName
  properties: {
    enabledProtocols: 'NFS'
    rootSquash: 'NoRootSquash'
    shareQuota: dataShareGb
  }
}

// =============================== Key Vault ==================================
resource keyVault 'Microsoft.KeyVault/vaults@2026-02-01' = {
  name: keyVaultName
  location: location
  properties: {
    sku: { family: 'A', name: 'standard' }
    tenantId: subscription().tenantId
    enableRbacAuthorization: true
    enableSoftDelete: true
    softDeleteRetentionInDays: 7
  }
}
// Datasources Key Vault: holds customer data-source connection secrets, kept
// separate from the System vault above. Same RBAC + soft-delete posture; no
// seeded secrets (those are written when users configure connections).
resource dsKeyVault 'Microsoft.KeyVault/vaults@2026-02-01' = {
  name: dsKeyVaultName
  location: location
  properties: {
    sku: { family: 'A', name: 'standard' }
    tenantId: subscription().tenantId
    enableRbacAuthorization: true
    enableSoftDelete: true
    softDeleteRetentionInDays: 7
  }
}
resource kvPgPassword 'Microsoft.KeyVault/vaults/secrets@2026-02-01' = {
  parent: keyVault
  name: 'deltaforge-postgres-password'
  properties: { value: pgAdminPassword }
}
resource kvAdminPassword 'Microsoft.KeyVault/vaults/secrets@2026-02-01' = {
  parent: keyVault
  name: 'deltaforge-admin-password'
  properties: { value: adminPassword }
}
resource kvEngineerPassword 'Microsoft.KeyVault/vaults/secrets@2026-02-01' = {
  parent: keyVault
  name: 'deltaforge-engineer-password'
  properties: { value: engineerPassword }
}
resource kvLicense 'Microsoft.KeyVault/vaults/secrets@2026-02-01' = {
  parent: keyVault
  name: 'deltaforge-license-key'
  properties: { value: licenseKey }
}
// Every app secret lives here and reaches the apps as a Key Vault reference
// (6b.5): no secret value sits in an app's configuration.
resource kvDbUrl 'Microsoft.KeyVault/vaults/secrets@2026-02-01' = {
  parent: keyVault
  name: 'deltaforge-db-url'
  properties: { value: dbDsn }
}
resource kvSmtpPassword 'Microsoft.KeyVault/vaults/secrets@2026-02-01' = if (smtpConfigured) {
  parent: keyVault
  name: 'deltaforge-smtp-password'
  properties: { value: smtpPassword }
}
resource kvMsgraphSecret 'Microsoft.KeyVault/vaults/secrets@2026-02-01' = if (msgraphConfigured) {
  parent: keyVault
  name: 'deltaforge-msgraph-client-secret'
  properties: { value: msgraphClientSecret }
}
resource kvEntraSsoSecret 'Microsoft.KeyVault/vaults/secrets@2026-02-01' = if (entraUsesSecret) {
  parent: keyVault
  name: 'deltaforge-entra-sso-client-secret'
  properties: { value: entraSsoClientSecret }
}
resource kvRegistryPassword 'Microsoft.KeyVault/vaults/secrets@2026-02-01' = if (!empty(registryServer) && !empty(registryPassword)) {
  parent: keyVault
  name: 'deltaforge-registry-password'
  properties: { value: registryPassword }
}
// The deployment identity reads the system vault, granted before the apps
// start, so their Key Vault references resolve on the first revision.
resource deploymentIdentityKvRole 'Microsoft.Authorization/roleAssignments@2022-04-01' = {
  name: guid(keyVault.id, deploymentIdentity.id, roleKvSecretsUser)
  scope: keyVault
  properties: {
    principalId: deploymentIdentity.properties.principalId
    roleDefinitionId: subscriptionResourceId('Microsoft.Authorization/roleDefinitions', roleKvSecretsUser)
    principalType: 'ServicePrincipal'
  }
}
// The Key Vault reference of each app secret, resolved by the deployment identity.
var kvRefDbUrl = { name: 'db-url', keyVaultUrl: kvDbUrl.properties.secretUri, identity: deploymentIdentity.id }
var kvRefAdminPassword = { name: 'admin-password', keyVaultUrl: kvAdminPassword.properties.secretUri, identity: deploymentIdentity.id }
var kvRefEngineerPassword = { name: 'engineer-password', keyVaultUrl: kvEngineerPassword.properties.secretUri, identity: deploymentIdentity.id }
var kvRefLicense = { name: 'license-key', keyVaultUrl: kvLicense.properties.secretUri, identity: deploymentIdentity.id }
// Used only inside the guards that create each secret (`smtpConfigured ? [...]`).
var kvRefSmtp = { name: 'smtp-password', keyVaultUrl: smtpConfigured ? kvSmtpPassword!.properties.secretUri : '', identity: deploymentIdentity.id }
var kvRefMsgraph = { name: 'msgraph-client-secret', keyVaultUrl: msgraphConfigured ? kvMsgraphSecret!.properties.secretUri : '', identity: deploymentIdentity.id }
var kvRefEntraSso = { name: 'entra-sso-client-secret', keyVaultUrl: entraUsesSecret ? kvEntraSsoSecret!.properties.secretUri : '', identity: deploymentIdentity.id }
var kvRefRegistry = { name: 'acr-password', keyVaultUrl: (!empty(registryServer) && !empty(registryPassword)) ? kvRegistryPassword!.properties.secretUri : '', identity: deploymentIdentity.id }
// Registry credentials of the platform and GUI apps: by identity, or a password
// held in the vault.
var appRegistries = empty(registryServer) ? [] : (registryByIdentity
  ? [ { server: registryServer, identity: deploymentIdentity.id } ]
  : [ { server: registryServer, username: registryUsername, passwordSecretRef: 'acr-password' } ])
// The platform and GUI run as their system identity and carry the deployment
// identity for Key Vault references (and, with entra, PostgreSQL).
var appIdentity = {
  type: 'SystemAssigned,UserAssigned'
  userAssignedIdentities: { '${deploymentIdentity.id}': {} }
}
// The control plane's sign-in settings: where the GUI is (a web sign-in returns
// there, since this app's address serves only the API) and the Entra provider.
var signInEnv = concat(deployClients ? [
  { name: 'DELTAFORGE_WEB_GUI_URL', value: guiPublicUrl }
] : [], entraSsoConfigured ? concat([
  { name: 'DELTA_FORGE_SSO_ENTRA_CLIENT_ID', value: entraSsoClientId }
  { name: 'DELTA_FORGE_SSO_ENTRA_TENANT_ID', value: entraSsoTenantId }
  { name: 'DELTA_FORGE_SSO_ENTRA_ALLOWED_TENANTS', value: entraSsoAllowedTenants }
  { name: 'DELTA_FORGE_SSO_ENTRA_DEFAULT_ROLE', value: entraSsoDefaultRole }
  { name: 'DELTA_FORGE_SSO_ENTRA_GROUP_MAP', value: entraSsoGroupMap }
], entraUsesSecret ? [
  { name: 'DELTA_FORGE_SSO_ENTRA_CLIENT_SECRET', secretRef: 'entra-sso-client-secret' }
] : []) : [])
// Catalog sign-in env shared by the platform and the GUI.
var catalogAuthEnv = entraCatalog ? [
  { name: 'DELTA_FORGE_DB_AUTH', value: 'entra' }
  { name: 'DELTA_FORGE_DB_AUTH_CLIENT_ID', value: deploymentIdentity.properties.clientId }
] : []

// ====================== Log Analytics + environment ========================
resource logWorkspace 'Microsoft.OperationalInsights/workspaces@2026-03-01' = {
  name: logWorkspaceName
  location: location
  properties: { sku: { name: 'PerGB2018' }, retentionInDays: 30 }
}

resource env 'Microsoft.App/managedEnvironments@2026-01-01' = {
  name: envName
  location: location
  properties: {
    appLogsConfiguration: {
      destination: 'log-analytics'
      logAnalyticsConfiguration: {
        customerId: logWorkspace.properties.customerId
        sharedKey: logWorkspace.listKeys().primarySharedKey
      }
    }
    workloadProfiles: [
      { name: 'Consumption', workloadProfileType: 'Consumption' }
    ]
    vnetConfiguration: {
      infrastructureSubnetId: '${vnet.id}/subnets/${subnetName}'
      internal: false
    }
  }
}

// NFS /data mount (durable: config + git workspace clones + engine state).
resource envStorage 'Microsoft.App/managedEnvironments/storages@2026-01-01' = {
  parent: env
  name: envStorageName
  properties: {
    nfsAzureFile: {
      server: '${nfsStorageName}.file.${environment().suffixes.storage}'
      shareName: '/${nfsStorageName}/${envStorageName}'
      accessMode: 'ReadWrite'
    }
  }
  dependsOn: [ nfsShare ]
}

// ============================ Platform container app ========================
resource app 'Microsoft.App/containerApps@2026-01-01' = {
  name: serverAppName
  location: location
  tags: { 'deltaforge-tier': tier, 'deltaforge-role': 'server' }
  identity: appIdentity
  properties: {
    managedEnvironmentId: env.id
    workloadProfileName: 'Consumption'
    configuration: {
      activeRevisionsMode: 'Single'
      ingress: {
        external: true
        targetPort: cpApiPort
        transport: 'auto'
        allowInsecure: false
        traffic: [ { latestRevision: true, weight: 100 } ]
        // ACA TLS-terminates the main ingress. The control-plane API (3000) is the
        // 443 ingress, the one entry for clients (ODBC/ADBC/CLI) and workers. The
        // browser GUI runs as its OWN app (guiApp below) with its own 443 FQDN.
      }
      registries: appRegistries
      // Every secret is a Key Vault reference resolved by the deployment
      // identity (6b.5); no value sits in the app's configuration.
      secrets: concat((!empty(registryServer) && !empty(registryPassword)) ? [ kvRefRegistry ] : [], [
        kvRefDbUrl
        kvRefAdminPassword
        kvRefEngineerPassword
      ], empty(licenseKey) ? [] : [
        // Only materialized when a key is supplied; an empty licenseKey means
        // the platform auto-provisions a Community license at boot (below), so
        // there is no license secret to mount.
        kvRefLicense
      ], smtpConfigured ? [ kvRefSmtp ] : [], msgraphConfigured ? [ kvRefMsgraph ] : [], entraUsesSecret ? [ kvRefEntraSso ] : [])
    }
    template: {
      // Root init container: NFS share roots are root-owned, so make /data
      // writable by the non-root engine (uid/gid 65532) before it starts.
      initContainers: [
        {
          name: 'fix-data-perms'
          image: initImage
          command: [ '/bin/sh', '-c', 'chown -R 65532:65532 /data && chmod 0775 /data' ]
          resources: { cpu: json('0.25'), memory: '0.5Gi' }
          volumeMounts: [ { volumeName: 'data', mountPath: '/data' } ]
        }
      ]
      containers: [
        {
          name: 'server'
          image: image
          resources: { cpu: json(cpuCores), memory: memory }
          env: concat([
            { name: 'DELTA_FORGE_DB_URL', secretRef: 'db-url' }
            { name: 'DELTA_FORGE_ADMIN_PASSWORD', secretRef: 'admin-password' }
            { name: 'DELTA_FORGE_ENGINEER_PASSWORD', secretRef: 'engineer-password' }
            { name: 'DELTA_FORGE_ADMIN_EMAIL', value: adminEmail }
            { name: 'DELTA_FORGE_ENGINEER_EMAIL', value: engineerEmail }
            { name: 'DELTA_FORGE_ACTIVATE_ON_BOOT', value: '1' }
            // Cloud/container mode: ACA guarantees a single active revision and the
            // catalog is external Postgres, so skip the exclusive single-instance
            // file lock on the (NFS) config dir. Otherwise a rolling revision update
            // deadlocks: the new replica can't acquire the lock the old still holds.
            { name: 'DELTA_FORGE_SKIP_INSTANCE_LOCK', value: '1' }
            { name: 'DELTA_FORGE_PUBLIC_URL', value: publicUrl }
            { name: 'AZURE_STORAGE_ACCOUNT_NAME', value: blobStorageName }
            // Path-less zones (and the demo CREATE ZONE statements) default
            // their storage under this root instead of the container's local
            // disk, so catalog tables persist in the bootstrapped storage
            // account. Read by delta_forge_io::app_paths::default_zone_storage_root.
            { name: 'DELTA_FORGE_DEFAULT_STORAGE_ROOT', value: blobZoneRoot }
            // ---- Post-deploy storage seed (read by api::storage_seed::seed_storage_zone) ----
            // The presence of DELTA_FORGE_SEED_STORAGE_ACCOUNT selects Azure mode:
            // the server idempotently creates a managed-identity Credential Storage
            // (over the datasources Key Vault), an azure_adls Connection to this
            // storage account + container, and a zone rooted at the abfss prefix.
            // Omitting the account (on-prem) seeds a single local zone with no path.
            // The platform's system-assigned MI is used ambiently, so no client id.
            { name: 'DELTA_FORGE_SEED_STORAGE_ACCOUNT', value: blobStorageName }
            { name: 'DELTA_FORGE_SEED_STORAGE_CONTAINER', value: blobContainerName }
            { name: 'DELTA_FORGE_SEED_DATASOURCES_KV', value: dsKeyVaultName }
            { name: 'DELTA_FORGE_SEED_CREDENTIAL_STORAGE', value: 'azsp' }
            { name: 'DELTA_FORGE_SEED_CONNECTION', value: 'objectstore' }
            { name: 'DELTA_FORGE_SEED_ZONE', value: 'objectstore' }
            // The system Key Vault, reached with the app's managed identity
            // (Key Vault Secrets Officer, kvRole below). Read by
            // AzureKeyVaultStore::from_env / RuntimeEnvironment detection.
            { name: 'AZURE_KEY_VAULT_URL', value: 'https://${keyVaultName}${environment().suffixes.keyvaultDns}' }
            // The master key that seals the catalog's stored credentials lives in
            // the system vault (credentials::sealing); this app and guiApp open
            // the same catalog, so both name the same vault.
            { name: 'DELTA_FORGE_SECRET_STORE', value: 'keyvault:https://${keyVaultName}${environment().suffixes.keyvaultDns}' }
            // Compute nodes resolve the references their tokens carry from the
            // datasources vault with their own identity; the data secrets live
            // there, never in a token (credentials::node_store).
            { name: 'DELTA_FORGE_NODE_SECRETS', value: 'keyvault:https://${dsKeyVaultName}${environment().suffixes.keyvaultDns}' }
            // ---- Scaling (read by seed_scaling_config_from_env) ----
            // The control plane publishes each pool's replica target; the worker
            // app's KEDA rule applies it. The default pool's bounds match the
            // worker app's minReplicas and maxReplicas.
            { name: 'DELTA_FORGE_SCALING_BACKEND', value: 'platform' }
            { name: 'DELTA_FORGE_SCALING_MIN_NODES', value: string(computeMinReplicas) }
            { name: 'DELTA_FORGE_SCALING_MAX_NODES', value: string(maxComputeNodes) }
            // The worker app's identity is the one the default pool admits
            // (E13, pool-bound identity): a replica proves it with a token from
            // its managed identity, and no other identity joins that pool.
            { name: 'DELTA_FORGE_POOL_IDENTITIES', value: string({ default: [ 'azure:${computeIdentity.properties.principalId}' ] }) }
            // This deployment's subscription and resource group, for the
            // subscription-attested license bootstrap below.
            { name: 'DELTA_FORGE_AZURE_SUBSCRIPTION_ID', value: subscription().subscriptionId }
            { name: 'DELTA_FORGE_AZURE_RESOURCE_GROUP', value: resourceGroup().name }
            // ---- Subscription-attested license auto-provisioning (read by
            // delta-forge-bootstrap::registration::provision_license_from_azure) ----
            // When DELTA_FORGE_LICENSE_KEY is absent (empty licenseKey param),
            // bootstrap fetches this platform's managed-identity ARM token and
            // exchanges it at DELTA_FORGE_CONSOLE_URL/v1/azure/provision, which
            // proves control of this subscription against ARM and returns a
            // Community license. Subscription id + resource group come from the
            // DELTA_FORGE_AZURE_* pair above; the tenant id is informational. No
            // effect when a licenseKey IS set.
            { name: 'DELTA_FORGE_CLOUD', value: 'azure' }
            { name: 'DELTA_FORGE_CONSOLE_URL', value: consoleUrl }
            { name: 'DELTA_FORGE_AZURE_TENANT_ID', value: subscription().tenantId }
            // Worker identities are accepted from this tenant only (6b.4).
            { name: 'DELTA_FORGE_IDENTITY_AZURE_TENANT', value: subscription().tenantId }
          ], catalogAuthEnv, billingEnv, empty(licenseKey) ? [] : [
            { name: 'DELTA_FORGE_LICENSE_KEY', secretRef: 'license-key' }
          ], smtpConfigured ? [
            { name: 'DELTA_FORGE_MAIL_PROVIDER', value: 'smtp' }
            { name: 'DELTA_FORGE_MAIL_FROM', value: empty(mailFrom) ? smtpUsername : mailFrom }
            { name: 'DELTA_FORGE_MAIL_FROM_NAME', value: mailFromName }
            { name: 'DELTA_FORGE_SMTP_HOST', value: smtpHost }
            { name: 'DELTA_FORGE_SMTP_PORT', value: string(smtpPort) }
            { name: 'DELTA_FORGE_SMTP_USERNAME', value: smtpUsername }
            { name: 'DELTA_FORGE_SMTP_STARTTLS', value: smtpStartTls ? 'true' : 'false' }
            { name: 'DELTA_FORGE_SMTP_PASSWORD', secretRef: 'smtp-password' }
          ] : [], msgraphConfigured ? [
            { name: 'DELTA_FORGE_MAIL_PROVIDER', value: 'msgraph' }
            { name: 'DELTA_FORGE_MAIL_FROM', value: mailFrom }
            { name: 'DELTA_FORGE_MAIL_FROM_NAME', value: mailFromName }
            { name: 'DELTA_FORGE_MSGRAPH_TENANT_ID', value: msgraphTenantId }
            { name: 'DELTA_FORGE_MSGRAPH_CLIENT_ID', value: msgraphClientId }
            { name: 'DELTA_FORGE_MSGRAPH_CLIENT_SECRET', secretRef: 'msgraph-client-secret' }
          ] : [], signInEnv)
          volumeMounts: [ { volumeName: 'data', mountPath: '/data' } ]
        }
      ]
      volumes: [
        { name: 'data', storageType: 'NfsAzureFile', storageName: envStorageName }
      ]
      scale: { minReplicas: 1, maxReplicas: 1 }
    }
  }
  // The deployment identity's vault grant (and, with entra, its database
  // principal) exist before the first revision resolves its references.
  dependsOn: [ pgFirewallAzure, pgDatabase, pgExtensions, tablesContainer, envStorage, deploymentIdentityKvRole, pgEntraAdmin ]
}

// ============================ GUI app (deltaforge) =========================
// The browser GUI as an INDEPENDENT container app on its OWN managed-TLS 443
// FQDN. It runs the same image as a PASSIVE control plane (no scheduler /
// autoscaler / executor -- the platform app is the single active manager) and its
// 443 ingress targets the web bridge port, so the SPA + /api/invoke are served
// over HTTPS. It shares the same Postgres + Key Vault + storage as the platform,
// so auth and catalog browsing work from the same state, and it sends every
// query to the control-plane app. No NFS volume: the GUI is passive, its durable state
// lives in Postgres / Blob / Key Vault, and /data is container-local scratch.
resource guiApp 'Microsoft.App/containerApps@2026-01-01' = if (deployClients) {
  name: guiAppName
  location: location
  tags: { 'deltaforge-tier': tier, 'deltaforge-role': 'gui' }
  identity: appIdentity
  properties: {
    managedEnvironmentId: env.id
    workloadProfileName: 'Consumption'
    configuration: {
      activeRevisionsMode: 'Single'
      ingress: {
        external: true
        targetPort: ingressPort
        transport: 'auto'
        allowInsecure: false
        traffic: [ { latestRevision: true, weight: 100 } ]
      }
      registries: appRegistries
      secrets: concat((!empty(registryServer) && !empty(registryPassword)) ? [ kvRefRegistry ] : [], [
        kvRefDbUrl
        kvRefAdminPassword
        kvRefEngineerPassword
      ], empty(licenseKey) ? [] : [
        // Passive GUI: only mounts a license secret when one is supplied. With
        // auto-provisioning (empty licenseKey) the GUI simply runs Unlicensed /
        // Community (resource-gated, all features), which matches the tier the
        // platform provisions; the authoritative platform enforces entitlement.
        kvRefLicense
      ], smtpConfigured ? [ kvRefSmtp ] : [], msgraphConfigured ? [ kvRefMsgraph ] : [])
    }
    template: {
      containers: [
        {
          name: 'gui'
          image: guiImage
          resources: { cpu: json(cpuCores), memory: memory }
          env: concat([
            { name: 'DELTA_FORGE_DB_URL', secretRef: 'db-url' }
            { name: 'DELTA_FORGE_ADMIN_PASSWORD', secretRef: 'admin-password' }
            { name: 'DELTA_FORGE_ENGINEER_PASSWORD', secretRef: 'engineer-password' }
            { name: 'DELTA_FORGE_ADMIN_EMAIL', value: adminEmail }
            { name: 'DELTA_FORGE_ENGINEER_EMAIL', value: engineerEmail }
            // Passive: this app never manages nodes; the platform app is the single
            // active control plane (scheduler / autoscaler / executor). The GUI
            // only serves the GUI + a read-mostly catalog API over the shared DB.
            { name: 'DELTA_FORGE_PASSIVE_CONTROL_PLANE', value: '1' }
            { name: 'DELTA_FORGE_ACTIVATE_ON_BOOT', value: '0' }
            { name: 'DELTA_FORGE_COMPUTE_AUTOSPAWN', value: '0' }
            // The GUI's own public address (links in mail and sign-in redirects).
            { name: 'DELTA_FORGE_PUBLIC_URL', value: guiPublicUrl }
            // Thin-client mode: the GUI proxies every /api/invoke op (auth,
            // catalog, query recommend+forward) to the SERVER's control plane,
            // not its own. The server is the single control plane that receives
            // node heartbeats, so its load balancer is the only one that can
            // route queries. Without this the GUI's own control plane sees zero
            // healthy nodes and queries fail with 503 no_healthy_nodes.
            { name: 'DELTA_FORGE_CONTROL_PLANE_URL', value: 'https://${appFqdn}/api/v1' }
            { name: 'AZURE_STORAGE_ACCOUNT_NAME', value: blobStorageName }
            { name: 'DELTA_FORGE_DEFAULT_STORAGE_ROOT', value: blobZoneRoot }
            { name: 'AZURE_KEY_VAULT_URL', value: 'https://${keyVaultName}${environment().suffixes.keyvaultDns}' }
            // The same master key as the server app (credentials::sealing).
            { name: 'DELTA_FORGE_SECRET_STORE', value: 'keyvault:https://${keyVaultName}${environment().suffixes.keyvaultDns}' }
            // The same node secret store as the server app (credentials::node_store).
            { name: 'DELTA_FORGE_NODE_SECRETS', value: 'keyvault:https://${dsKeyVaultName}${environment().suffixes.keyvaultDns}' }
          ], catalogAuthEnv, billingEnv, empty(licenseKey) ? [] : [
            { name: 'DELTA_FORGE_LICENSE_KEY', secretRef: 'license-key' }
          ], smtpConfigured ? [
            { name: 'DELTA_FORGE_MAIL_PROVIDER', value: 'smtp' }
            { name: 'DELTA_FORGE_MAIL_FROM', value: empty(mailFrom) ? smtpUsername : mailFrom }
            { name: 'DELTA_FORGE_MAIL_FROM_NAME', value: mailFromName }
            { name: 'DELTA_FORGE_SMTP_HOST', value: smtpHost }
            { name: 'DELTA_FORGE_SMTP_PORT', value: string(smtpPort) }
            { name: 'DELTA_FORGE_SMTP_USERNAME', value: smtpUsername }
            { name: 'DELTA_FORGE_SMTP_STARTTLS', value: smtpStartTls ? 'true' : 'false' }
            { name: 'DELTA_FORGE_SMTP_PASSWORD', secretRef: 'smtp-password' }
          ] : [], msgraphConfigured ? [
            { name: 'DELTA_FORGE_MAIL_PROVIDER', value: 'msgraph' }
            { name: 'DELTA_FORGE_MAIL_FROM', value: mailFrom }
            { name: 'DELTA_FORGE_MAIL_FROM_NAME', value: mailFromName }
            { name: 'DELTA_FORGE_MSGRAPH_TENANT_ID', value: msgraphTenantId }
            { name: 'DELTA_FORGE_MSGRAPH_CLIENT_ID', value: msgraphClientId }
            { name: 'DELTA_FORGE_MSGRAPH_CLIENT_SECRET', secretRef: 'msgraph-client-secret' }
          ] : [])
        }
      ]
      scale: { minReplicas: 1, maxReplicas: 1 }
    }
  }
  // Start after the platform has bootstrapped the catalog (seeded users/schema in
  // the shared Postgres), so the passive GUI never races the initial seed.
  dependsOn: [ app, pgDatabase, pgExtensions, deploymentIdentityKvRole ]
}

// ============================ Worker app (default pool) =====================
// After SQLFlow's deploy/bicep/worker.bicep: no ingress (a node has no inbound
// surface), scaled 0..maxComputeNodes by Container Apps' built-in KEDA
// metrics-api rule on the replica target the control plane publishes
// (GET /api/v1/fleet/scale-target). The target holds every replica while any of
// them works, because Container Apps chooses which replica a lower count
// removes; once the pool is quiet it falls, and the platform takes it down on
// its own five-minute window, which a template cannot set (nor the HPA's 10 %
// tolerance: at ten replicas and more a step of one can wait for the next).
//
// No NODE_ID: each start of a replica names itself
// worker::default:<its hostname>-<a start id>, so every start is a node of its
// own (E13, L3).
resource computeApp 'Microsoft.App/containerApps@2026-01-01' = if (deployClients) {
  name: computeAppName
  location: location
  tags: { 'deltaforge-tier': tier, 'deltaforge-role': 'compute' }
  // The compute identity: the node's join, its storage and its datasources
  // vault access (AZURE_CLIENT_ID below names it). The deployment identity:
  // resolves the Key Vault references below before the first revision starts.
  identity: {
    type: 'UserAssigned'
    userAssignedIdentities: {
      '${computeIdentity.id}': {}
      '${deploymentIdentity.id}': {}
    }
  }
  properties: {
    managedEnvironmentId: env.id
    workloadProfileName: 'Consumption'
    configuration: {
      activeRevisionsMode: 'Single'
      registries: appRegistries
      secrets: concat((!empty(registryServer) && !empty(registryPassword)) ? [ kvRefRegistry ] : [],
        empty(scaleTargetTokenSecretName) ? [] : [
          { name: 'scale-target-token', keyVaultUrl: '${keyVault.properties.vaultUri}secrets/${scaleTargetTokenSecretName}', identity: deploymentIdentity.id }
        ])
    }
    template: {
      // Above the node's own drain (DELTA_FORGE_DRAIN_SECS): a replica the
      // platform stops finishes or hands back its work first (6.3).
      terminationGracePeriodSeconds: computeTerminationGraceSecs
      containers: [
        {
          name: 'compute'
          image: computeImage
          resources: { cpu: json(computeCpuCores), memory: computeMemory }
          env: [
            { name: 'CONTROL_PLANE_URL', value: '${publicUrl}/api/v1' }
            { name: 'DELTA_FORGE_POOL', value: 'default' }
            // Joins with the compute identity's token, over the control plane's
            // https address only.
            { name: 'DELTA_FORGE_NODE_IDENTITY_PLATFORM', value: 'azure' }
            { name: 'AZURE_CLIENT_ID', value: computeIdentity.properties.clientId }
            // The node resolves the references its tokens carry from the
            // datasources vault with this identity (read only, computeDsKvRole).
            { name: 'DELTA_FORGE_NODE_SECRETS', value: 'keyvault:https://${dsKeyVaultName}${environment().suffixes.keyvaultDns}' }
            { name: 'DELTA_FORGE_DRAIN_SECS', value: string(computeDrainSecs) }
            // The node's health listener; nothing else is served there.
            { name: 'BIND_HOST', value: '0.0.0.0' }
            { name: 'BIND_PORT', value: string(ingressPort) }
            // The compute image creates its nonroot user with --no-create-home and
            // sets no HOME, so anything the worker resolves under the per-user
            // data dir (the debug-trace file) would land on an unwritable path.
            // /tmp is always writable, and a replica keeps nothing.
            { name: 'HOME', value: '/tmp' }
            // Storage: the same account and default zone root as the control
            // plane, through the compute identity (no secrets).
            { name: 'AZURE_STORAGE_ACCOUNT_NAME', value: blobStorageName }
            { name: 'DELTA_FORGE_DEFAULT_STORAGE_ROOT', value: blobZoneRoot }
            // Query spill stays inside the replica's 8 GiB disk: a folder of its
            // own, capped below what the disk holds (plan 0.3c).
            { name: 'DELTA_FORGE_SPILL_DIR', value: '/tmp/delta-forge-spill' }
            { name: 'DELTA_FORGE_SPILL_MAX_BYTES', value: computeSpillMaxBytes }
          ]
          probes: [
            {
              type: 'Liveness'
              httpGet: { path: '/health', port: ingressPort }
              periodSeconds: 10
              failureThreshold: 3
            }
            {
              type: 'Startup'
              httpGet: { path: '/health', port: ingressPort }
              periodSeconds: 5
              failureThreshold: 24
            }
          ]
        }
      ]
      scale: {
        minReplicas: computeMinReplicas
        // Without the scale token there is no rule, so nothing moves the
        // worker app off its minimum: the maximum is held there too (at
        // least 1, the platform's floor) rather than offering KEDA a range
        // with no trigger, which it reported as ScaledObjectCheckFailed
        // ("no triggers defined") every few minutes. Step 4 adds the rule
        // and the range.
        maxReplicas: empty(scaleTargetTokenSecretName) ? max(computeMinReplicas, 1) : maxComputeNodes
        // SQLFlow's values: the pool goes to zero 60 s after the target last
        // asked for a replica, and the rule reads the target every 15 s.
        cooldownPeriod: 60
        pollingInterval: 15
        rules: empty(scaleTargetTokenSecretName) ? [] : [
          {
            name: 'replica-target'
            custom: {
              type: 'metrics-api'
              metadata: {
                url: '${publicUrl}/api/v1/fleet/scale-target?pool=default'
                valueLocation: 'replicas'
                targetValue: '1'
                authMode: 'bearer'
              }
              auth: [ { secretRef: 'scale-target-token', triggerParameter: 'token' } ]
            }
          }
        ]
      }
    }
  }
  // The control plane admits the compute identity from its first revision, and
  // the deployment identity resolves the scale token before this one starts.
  dependsOn: [ app, deploymentIdentityKvRole ]
}

// ====================== Managed-identity role grants ========================
// Azure Marketplace billing: each control plane reads its own resource group's
// managedBy to learn the managed application it reports usage against.
resource marketplaceReaderRole 'Microsoft.Authorization/roleAssignments@2022-04-01' = if (marketplaceBilled) {
  name: guid(resourceGroup().id, app.id, roleReader)
  properties: {
    principalId: app.identity.principalId
    roleDefinitionId: subscriptionResourceId('Microsoft.Authorization/roleDefinitions', roleReader)
    principalType: 'ServicePrincipal'
  }
}
resource guiMarketplaceReaderRole 'Microsoft.Authorization/roleAssignments@2022-04-01' = if (marketplaceBilled && deployClients) {
  name: guid(resourceGroup().id, guiApp.id, roleReader)
  properties: {
    principalId: guiApp.identity.principalId
    roleDefinitionId: subscriptionResourceId('Microsoft.Authorization/roleDefinitions', roleReader)
    principalType: 'ServicePrincipal'
  }
}
resource blobRole 'Microsoft.Authorization/roleAssignments@2022-04-01' = {
  name: guid(blobStorage.id, app.id, roleBlobContributor)
  scope: blobStorage
  properties: {
    principalId: app.identity.principalId
    roleDefinitionId: subscriptionResourceId('Microsoft.Authorization/roleDefinitions', roleBlobContributor)
    principalType: 'ServicePrincipal'
  }
}
// The compute identity reads and writes catalog tables over managed identity,
// as the control plane does, and reads and writes the DATASOURCES vault: a node
// that creates a managed-identity backend store writes the connection's
// sensitive material there and reads it back. NOT granted on the SYSTEM vault.
resource computeBlobRole 'Microsoft.Authorization/roleAssignments@2022-04-01' = {
  name: guid(blobStorage.id, computeIdentity.id, roleBlobContributor)
  scope: blobStorage
  properties: {
    principalId: computeIdentity.properties.principalId
    roleDefinitionId: subscriptionResourceId('Microsoft.Authorization/roleDefinitions', roleBlobContributor)
    principalType: 'ServicePrincipal'
  }
}
// Compute only reads the datasources vault: it resolves the references its
// tokens carry (credentials::node_store). Secrets User, not Officer. A
// deployment made before 2026-12-12 also holds the old Officer assignment
// (another name); remove it once (deploy/README.md, "Storage credentials on
// compute nodes").
resource computeDsKvRole 'Microsoft.Authorization/roleAssignments@2022-04-01' = {
  name: guid(dsKeyVault.id, computeIdentity.id, roleKvSecretsUser)
  scope: dsKeyVault
  properties: {
    principalId: computeIdentity.properties.principalId
    roleDefinitionId: subscriptionResourceId('Microsoft.Authorization/roleDefinitions', roleKvSecretsUser)
    principalType: 'ServicePrincipal'
  }
}
resource kvRole 'Microsoft.Authorization/roleAssignments@2022-04-01' = {
  name: guid(keyVault.id, app.id, roleKvSecretsOfficer)
  scope: keyVault
  properties: {
    principalId: app.identity.principalId
    roleDefinitionId: subscriptionResourceId('Microsoft.Authorization/roleDefinitions', roleKvSecretsOfficer)
    principalType: 'ServicePrincipal'
  }
}
// Platform MI also manages secrets in the Datasources vault (read + write), so
// connection credentials resolve over managed identity with no static secret.
resource dsKvRole 'Microsoft.Authorization/roleAssignments@2022-04-01' = {
  name: guid(dsKeyVault.id, app.id, roleKvSecretsOfficer)
  scope: dsKeyVault
  properties: {
    principalId: app.identity.principalId
    roleDefinitionId: subscriptionResourceId('Microsoft.Authorization/roleDefinitions', roleKvSecretsOfficer)
    principalType: 'ServicePrincipal'
  }
}
// The license bootstrap's one Azure read (6b.5, least privilege): with no
// licenseKey the control plane proves control of this subscription by reading
// its own resource group with its identity. Nothing about compute needs Azure
// access: the worker app is scaled by its own rule.
resource licenseAttestationRole 'Microsoft.Authorization/roleDefinitions@2022-04-01' = {
  name: guid(resourceGroup().id, 'deltaforge-license-attestation')
  properties: {
    roleName: 'DeltaForge license attestation ${uniqueString(resourceGroup().id)}'
    description: 'Reads the one resource group a DeltaForge deployment runs in.'
    type: 'customRole'
    assignableScopes: [ resourceGroup().id ]
    permissions: [
      {
        actions: [ 'Microsoft.Resources/subscriptions/resourceGroups/read' ]
      }
    ]
  }
}
resource licenseAttestationAssignment 'Microsoft.Authorization/roleAssignments@2022-04-01' = {
  name: guid(resourceGroup().id, app.id, 'deltaforge-license-attestation')
  scope: resourceGroup()
  properties: {
    principalId: app.identity.principalId
    roleDefinitionId: licenseAttestationRole.id
    principalType: 'ServicePrincipal'
  }
}
// GUI identity: read/write the storage account and BOTH Key Vaults over
// managed identity (same passwordless path as the platform), so catalog browsing
// and secret-backed datasource access work from the GUI.
resource guiBlobRole 'Microsoft.Authorization/roleAssignments@2022-04-01' = if (deployClients) {
  name: guid(blobStorage.id, guiApp.id, roleBlobContributor)
  scope: blobStorage
  properties: {
    principalId: guiApp.identity.principalId
    roleDefinitionId: subscriptionResourceId('Microsoft.Authorization/roleDefinitions', roleBlobContributor)
    principalType: 'ServicePrincipal'
  }
}
resource guiKvRole 'Microsoft.Authorization/roleAssignments@2022-04-01' = if (deployClients) {
  name: guid(keyVault.id, guiApp.id, roleKvSecretsOfficer)
  scope: keyVault
  properties: {
    principalId: guiApp.identity.principalId
    roleDefinitionId: subscriptionResourceId('Microsoft.Authorization/roleDefinitions', roleKvSecretsOfficer)
    principalType: 'ServicePrincipal'
  }
}
resource guiDsKvRole 'Microsoft.Authorization/roleAssignments@2022-04-01' = if (deployClients) {
  name: guid(dsKeyVault.id, guiApp.id, roleKvSecretsOfficer)
  scope: dsKeyVault
  properties: {
    principalId: guiApp.identity.principalId
    roleDefinitionId: subscriptionResourceId('Microsoft.Authorization/roleDefinitions', roleKvSecretsOfficer)
    principalType: 'ServicePrincipal'
  }
}
// The DEPLOYING principal (for a Marketplace deploy: the buyer) gets data-plane
// read and write on the SYSTEM vault so the quick-start outputs work out of the
// box: step3 reads the generated engineer/postgres passwords the wizard no
// longer collects, and step4 stores the fleet:scale-target token there.
// RBAC-mode vaults grant no data-plane access implicitly: even a subscription
// Owner gets ForbiddenByRbac on getSecret without a data-plane role (verified
// live 2026-07-20 on a fresh Standard deployment), and Secrets User reads only,
// so step4's setSecret needs Secrets Officer. principalType is intentionally
// omitted: the deployer may be a user (portal deploy) or a service principal
// (pipeline deploy).
resource deployerKvRole 'Microsoft.Authorization/roleAssignments@2022-04-01' = {
  name: guid(keyVault.id, deployer().objectId, roleKvSecretsOfficer)
  scope: keyVault
  properties: {
    principalId: deployer().objectId
    roleDefinitionId: subscriptionResourceId('Microsoft.Authorization/roleDefinitions', roleKvSecretsOfficer)
  }
}

// =============================== Outputs ====================================
// Buyer-facing quick start. The portal's post-deploy Outputs blade is the only
// surface a solution template gets after "deployment complete", so every URL
// the buyer needs and the immediate next steps are spelled out here. The
// step-N prefixes keep them in reading order even when the blade sorts
// alphabetically. No secret values: passwords are named by their Key Vault
// secret, never echoed.
output step1_LoginToDeltaForge string = 'Open ${guiPublicUrl} and sign in with the admin email and password you supplied during deployment.'
output step2_ConnectToolsAndDrivers string = 'Point the ODBC/ADBC drivers, the CLI, and BI tools at the control plane API: https://${appFqdn} (health check: https://${appFqdn}/api/v1/health).'
output step3_RetrieveGeneratedCredentials string = 'The generated engineer and PostgreSQL passwords are stored in Key Vault ${keyVaultName} as secrets deltaforge-engineer-password and deltaforge-postgres-password. Pass both again (engineerPassword, pgAdminPassword) whenever you apply this template again, so they stay as they are.'
output step4_EnableScaling string = 'The worker app keeps ${computeMinReplicas} replica(s) until it is scaled: as an administrator create a personal access token with the one scope fleet:scale-target, store it in Key Vault ${keyVaultName}, and deploy again with scaleTargetTokenSecretName set to that secret\'s name, passing engineerPassword and pgAdminPassword from that vault (step 3).'
output step5_RunYourFirstQuery string = 'Explore the built-in demo gallery in the GUI to load sample data.'
output tier string = tier
output maxComputeNodes int = maxComputeNodes
output guiEndpoint string = guiPublicUrl
output guiFqdn string = guiFqdn
output appFqdn string = appFqdn
output controlPlaneApiEndpoint string = 'https://${appFqdn}'
output postgresFqdn string = pgFqdn
output keyVaultName string = keyVaultName
output datasourcesKeyVaultName string = dsKeyVaultName
output blobZoneRoot string = blobZoneRoot
output computeApp string = computeAppName
// The Entra app registration people sign in with, or empty.
output entraSsoClientId string = entraSsoClientId
