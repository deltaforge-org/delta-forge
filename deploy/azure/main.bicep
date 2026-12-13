// DeltaForge on Azure: single Platform node, fully self-contained.
//
// This template IS the deployment interface: every knob a buyer needs is a
// parameter here. It provisions, wires, and bootstraps DeltaForge with no manual
// steps:
//   - Azure Database for PostgreSQL Flexible Server   -> the catalog (TLS on)
//   - Azure Storage: a file share (/data: config + git workspace clones) and a
//     blob container (Delta/zone table data, the durable "scratch" the engine
//     writes to in cloud, since container/SMB filesystems can't do Delta commits)
//   - Azure Key Vault                                 -> generated secrets
//   - Azure Container Instance (the Platform binary, headless) with a
//     system-assigned managed identity that reads Blob + Key Vault
//   - Optional Caddy sidecar terminating HTTPS in front of the web console
//
// The Platform serves its web console (the canonical config UI) on the same
// origin as the API; SQL via CLI/VS Code/ODBC/ADBC is the secondary path.
// Secrets are generated here and stored in Key Vault; non-secret settings are
// plain parameters. Auto-bootstrap from these values means no interactive setup.

// ─────────────────────────────── Core ───────────────────────────────────────
@description('Location for all resources.')
param location string = resourceGroup().location

@description('Short prefix for resource names. Lowercase letters and digits.')
@minLength(3)
@maxLength(16)
param namePrefix string = 'deltaforge'

@description('DeltaForge Platform container image.')
param image string = 'ghcr.io/deltaforge-org/deltaforge-server:latest'

@description('Registry login server for a private image (e.g. ghcr.io or <acr>.azurecr.io). Empty for a public image.')
param registryServer string = ''
@description('Registry username (private image).')
param registryUsername string = ''
@description('Registry password / token (private image).')
@secure()
param registryPassword string = ''

@description('vCPU for the Platform container.')
param cpuCores int = 3
@description('Memory (GiB) for the Platform container.')
param memoryGb int = 8

// ─────────────────────────── Seeded accounts ────────────────────────────────
@description('Seeded admin account email.')
param adminEmail string = 'admin@deltaforge.local'
@description('Seeded engineer account email.')
param engineerEmail string = 'engineer@deltaforge.local'
@description('DeltaForge license key.')
@secure()
param licenseKey string

// Supplied on every apply and stored in Key Vault. No generated default: a
// default of newGuid() is a new value on every deployment, so applying the
// template again changed the passwords under the running container
// (modules/platform.bicep says how this was found). A GUID satisfies the
// admin and engineer policy (12+ characters, a digit, a symbol); the
// PostgreSQL password goes into the database URL, so letters, digits and
// hyphens only.
@description('Admin password: 12+ characters with a digit and a symbol. On a second apply, the value Key Vault holds as deltaforge-admin-password.')
@secure()
param adminPassword string
@description('Engineer password: 12+ characters with a digit and a symbol. On a second apply, the value Key Vault holds as deltaforge-engineer-password.')
@secure()
param engineerPassword string
@description('PostgreSQL administrator password: letters, digits and hyphens. On a second apply, the value Key Vault holds as postgres-admin-password.')
@secure()
param pgAdminPassword string

// ───────────────────────────── PostgreSQL ───────────────────────────────────
@description('PostgreSQL administrator login.')
param pgAdminUser string = 'dfadmin'
@description('PostgreSQL compute SKU.')
param pgSkuName string = 'Standard_B1ms'
@description('PostgreSQL compute tier.')
@allowed([ 'Burstable', 'GeneralPurpose', 'MemoryOptimized' ])
param pgTier string = 'Burstable'
@description('PostgreSQL storage (GiB).')
param pgStorageGb int = 32
@description('PostgreSQL major version.')
param pgVersion string = '16'

// ───────────────────────────── Storage ──────────────────────────────────────
@description('File share size (GiB) for /data (config + git workspace clones).')
param dataShareGb int = 100

// ─────────────────── Mailer (SMTP / Microsoft Entra Graph) ──────────────────
// Optional. mailProvider selects the outbound path: 'smtp' relays via a mail
// server, 'msgraph' sends through the Microsoft Graph API with an Entra
// application (app-only Mail.Send), 'none' logs mail. Back-compat: provider
// 'none' with a non-empty smtpHost still enables SMTP so pre-selector
// parameter files keep working. All adjustable post-deploy from the console.
@description('Outbound mail provider: none (log only), smtp, or msgraph (Microsoft Entra application via Graph).')
@allowed([ 'none', 'smtp', 'msgraph' ])
param mailProvider string = 'none'
@description('SMTP server host. Leave empty to skip mailer configuration.')
param smtpHost string = ''
@description('SMTP port.')
param smtpPort int = 587
@description('SMTP username.')
param smtpUsername string = ''
@description('SMTP password.')
@secure()
param smtpPassword string = ''
@description('From address for outbound mail.')
param mailFrom string = ''
@description('From display name for outbound mail.')
param mailFromName string = 'DeltaForge'
@description('Use STARTTLS for SMTP.')
param smtpStartTls bool = true
@description('Entra directory (tenant) ID for the Graph mail application.')
param msgraphTenantId string = ''
@description('Entra application (client) ID for the Graph mail application.')
param msgraphClientId string = ''
@description('Client secret for the Graph mail application.')
@secure()
param msgraphClientSecret string = ''

// ───────────────────────────── HTTPS front ──────────────────────────────────
@description('Front the console/API with a Caddy sidecar that terminates HTTPS. Keep true for cloud; false for plain HTTP only.')
param enableHttps bool = true
@description('Custom domain for a trusted Let\'s Encrypt certificate. Point its DNS at the container IP after first deploy. Empty = the *.azurecontainer.io FQDN (Caddy internal cert; browser warning).')
param customDomain string = ''
@description('Caddy image for the TLS sidecar.')
param caddyImage string = 'caddy:2.8-alpine'

@description('Escape hatch for pre-TLS images only: disable Postgres SSL enforcement and connect with sslmode=disable.')
param disableDbSsl bool = false

@description('Short random salt (3 chars) mixed into resource names so a redeploy never collides with a soft-deleted Key Vault (or any globally-unique resource) left behind by a prior deploy of the same name. A fresh value is generated per deployment; override it to pin names for an idempotent redeploy.')
param nameSalt string = substring(newGuid(), 0, 3)

// ─────────────────────────── Derived names ──────────────────────────────────
// The salt is PREPENDED to the deterministic uniqueString so it survives the
// 24-char take() truncation on the storage account and Key Vault names. Those
// two names are globally unique and the vault name is soft-delete reserved, so
// the salt is what lets a fresh deploy avoid the prior run's lingering names.
var suffix = toLower('${nameSalt}${uniqueString(resourceGroup().id)}')
var pgServerName = toLower('${namePrefix}-pg-${suffix}')
var storageName = toLower(take(replace('${namePrefix}${suffix}', '-', ''), 24))
var keyVaultName = toLower(take('${namePrefix}kv${suffix}', 24))
var shareName = 'data'
var caddyShareName = 'caddy'
var blobContainerName = 'deltatables'
var databaseName = 'deltaforge'
var dnsLabel = toLower('${namePrefix}-${suffix}')
var containerName = '${namePrefix}-platform'
var pgFqdn = '${pgServerName}.postgres.database.azure.com'
var fqdn = '${dnsLabel}.${location}.azurecontainer.io'
var caddyDomain = empty(customDomain) ? fqdn : customDomain
// Path-split Caddy config, NOT a single catch-all to :3031. The control plane
// on :3000 owns the /api/v1 REST API AND the RFC 8628 /device login page; the
// web bridge on :3031 owns the SPA, its assets, and /api/invoke. Routing every
// path to :3031 sends the browser's direct /api/v1 calls (Connected Devices,
// Compute admin) and a remote MCP server's device-login flow to the SPA, which
// answers 200 text/html and breaks JSON parsing / login. So /api/v1/* and
// /device[/*] go to :3000, everything else to :3031. Fed to `caddy run
// --config -` over stdin (empty global block when using ACME, local_certs on
// the bare *.azurecontainer.io domain).
var caddyGlobal = empty(customDomain) ? '\tlocal_certs\n' : ''
var caddyfileContent = '{\n${caddyGlobal}}\n${caddyDomain} {\n\t@cp path /api/v1/* /device /device/*\n\thandle @cp {\n\t\treverse_proxy localhost:3000\n\t}\n\thandle {\n\t\treverse_proxy localhost:3031\n\t}\n}\n'
var sslMode = disableDbSsl ? 'disable' : 'require'
var dbUrl = 'postgres://${pgAdminUser}:${pgAdminPassword}@${pgFqdn}:5432/${databaseName}?sslmode=${sslMode}'
var blobZoneRoot = 'abfss://${blobContainerName}@${storageName}.dfs.${environment().suffixes.storage}'
var publicUrl = enableHttps ? 'https://${caddyDomain}' : 'http://${fqdn}:3031'
var usePrivateRegistry = !empty(registryServer)
var smtpConfigured = mailProvider != 'msgraph' && !empty(smtpHost)
var msgraphConfigured = mailProvider == 'msgraph' && !empty(msgraphTenantId) && !empty(msgraphClientId) && !empty(msgraphClientSecret)
// Built-in role IDs.
var roleBlobContributor = 'ba92f5b4-2d11-453d-a403-e96b0029c9fe' // Storage Blob Data Contributor
var roleKvSecretsUser = '4633458b-17de-408a-b874-0445c86b69e6'  // Key Vault Secrets User
// Public ports: HTTPS (+ ACME) when fronted by Caddy; else console (3031) + control plane (3000).
var groupPorts = enableHttps ? [
  { protocol: 'TCP', port: 443 }
  { protocol: 'TCP', port: 80 }
] : [
  { protocol: 'TCP', port: 3031 }
  { protocol: 'TCP', port: 3000 }
]

// ───────────────────────────── PostgreSQL ───────────────────────────────────
resource pg 'Microsoft.DBforPostgreSQL/flexibleServers@2025-08-01' = {
  // Fresh-name-per-deploy is intentional (nameSalt) so a redeploy dodges any
  // soft-deleted resource of the prior name; stable-identifier lint N/A here.
  #disable-next-line use-stable-resource-identifiers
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
  }
}

resource pgFirewallAzure 'Microsoft.DBforPostgreSQL/flexibleServers/firewallRules@2025-08-01' = {
  parent: pg
  name: 'AllowAzureServices'
  properties: { startIpAddress: '0.0.0.0', endIpAddress: '0.0.0.0' }
}

resource pgDatabase 'Microsoft.DBforPostgreSQL/flexibleServers/databases@2025-08-01' = {
  parent: pg
  name: databaseName
  properties: { charset: 'UTF8', collation: 'en_US.utf8' }
}

// btree_gist is created by the first bootstrap migration; Azure blocks unlisted
// extensions, so allow-list it here. Dynamic parameter (no restart).
resource pgExtensions 'Microsoft.DBforPostgreSQL/flexibleServers/configurations@2025-08-01' = {
  parent: pg
  name: 'azure.extensions'
  properties: { value: 'btree_gist', source: 'user-override' }
}

resource pgSslParam 'Microsoft.DBforPostgreSQL/flexibleServers/configurations@2025-08-01' = if (disableDbSsl) {
  parent: pg
  name: 'require_secure_transport'
  properties: { value: 'off', source: 'user-override' }
}

// ───────────────────────────── Storage ──────────────────────────────────────
resource storage 'Microsoft.Storage/storageAccounts@2026-04-01' = {
  // Fresh-name-per-deploy is intentional (nameSalt); stable-identifier lint N/A.
  // BCP334: storageName is always >= 16 chars (3-char salt + 13-char uniqueString)
  // before take(,24), so the minLength-3 target can never be underfilled.
  #disable-next-line use-stable-resource-identifiers BCP334
  name: storageName
  location: location
  sku: { name: 'Standard_LRS' }
  kind: 'StorageV2'
  properties: { minimumTlsVersion: 'TLS1_2', allowBlobPublicAccess: false }
}

resource fileService 'Microsoft.Storage/storageAccounts/fileServices@2026-04-01' = {
  parent: storage
  name: 'default'
}
resource share 'Microsoft.Storage/storageAccounts/fileServices/shares@2026-04-01' = {
  parent: fileService
  name: shareName
  properties: { shareQuota: dataShareGb }
}
resource caddyShare 'Microsoft.Storage/storageAccounts/fileServices/shares@2026-04-01' = if (enableHttps) {
  parent: fileService
  name: caddyShareName
  properties: { shareQuota: 1 }
}

resource blobService 'Microsoft.Storage/storageAccounts/blobServices@2026-04-01' = {
  parent: storage
  name: 'default'
}
// Delta/zone table data. Container/SMB filesystems can't do Delta's atomic
// commit; Blob (object store) can, and it's durable across restarts.
resource tablesContainer 'Microsoft.Storage/storageAccounts/blobServices/containers@2026-04-01' = {
  parent: blobService
  name: blobContainerName
  properties: { publicAccess: 'None' }
}

// ───────────────────────────── Key Vault ────────────────────────────────────
resource keyVault 'Microsoft.KeyVault/vaults@2026-02-01' = {
  // Fresh-name-per-deploy is intentional (nameSalt) so a redeploy never hits the
  // soft-deleted vault of the prior name; stable-identifier lint N/A here.
  #disable-next-line use-stable-resource-identifiers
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

resource kvPgPassword 'Microsoft.KeyVault/vaults/secrets@2026-02-01' = {
  parent: keyVault
  name: 'postgres-admin-password'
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
resource kvSmtpPassword 'Microsoft.KeyVault/vaults/secrets@2026-02-01' = if (smtpConfigured) {
  parent: keyVault
  name: 'smtp-password'
  properties: { value: smtpPassword }
}
resource kvMsgraphClientSecret 'Microsoft.KeyVault/vaults/secrets@2026-02-01' = if (msgraphConfigured) {
  parent: keyVault
  name: 'msgraph-client-secret'
  properties: { value: msgraphClientSecret }
}

// ───────────────────────── Container instance ───────────────────────────────
resource aci 'Microsoft.ContainerInstance/containerGroups@2025-09-01' = {
  name: containerName
  location: location
  identity: { type: 'SystemAssigned' }
  properties: {
    osType: 'Linux'
    restartPolicy: 'OnFailure'
    imageRegistryCredentials: usePrivateRegistry ? [
      { server: registryServer, username: registryUsername, password: registryPassword }
    ] : []
    ipAddress: {
      type: 'Public'
      dnsNameLabel: dnsLabel
      ports: groupPorts
    }
    volumes: concat([
      {
        name: 'data'
        azureFile: {
          shareName: shareName
          storageAccountName: storage.name
          storageAccountKey: storage.listKeys().keys[0].value
        }
      }
    ], enableHttps ? [
      {
        name: 'caddy'
        azureFile: {
          shareName: caddyShareName
          storageAccountName: storage.name
          storageAccountKey: storage.listKeys().keys[0].value
        }
      }
    ] : [])
    containers: concat([
      {
        name: containerName
        properties: {
          image: image
          resources: { requests: { cpu: cpuCores, memoryInGB: memoryGb } }
          ports: [
            { protocol: 'TCP', port: 3000 }
            { protocol: 'TCP', port: 3031 }
          ]
          volumeMounts: [ { name: 'data', mountPath: '/data' } ]
          environmentVariables: concat([
            { name: 'DELTA_FORGE_DB_URL', secureValue: dbUrl }
            { name: 'DELTA_FORGE_ADMIN_EMAIL', value: adminEmail }
            { name: 'DELTA_FORGE_ENGINEER_EMAIL', value: engineerEmail }
            { name: 'DELTA_FORGE_ACTIVATE_ON_BOOT', value: '1' }
            // Single-container variant: the platform no longer embeds a compute
            // node, so spawn + auto-approve a co-located delta-forge-compute child
            // (bundled side-by-side in the image). The slot-pool template instead
            // runs compute as a separate, autoscaled container and leaves this off.
            { name: 'DELTA_FORGE_COMPUTE_AUTOSPAWN', value: '1' }
            { name: 'DELTA_FORGE_PUBLIC_URL', value: publicUrl }
            { name: 'AZURE_STORAGE_ACCOUNT_NAME', value: storageName }
            { name: 'DELTA_FORGE_ADMIN_PASSWORD', secureValue: adminPassword }
            { name: 'DELTA_FORGE_ENGINEER_PASSWORD', secureValue: engineerPassword }
            { name: 'DELTA_FORGE_LICENSE_KEY', secureValue: licenseKey }
          ], smtpConfigured ? [
            { name: 'DELTA_FORGE_MAIL_PROVIDER', value: 'smtp' }
            { name: 'DELTA_FORGE_MAIL_FROM', value: empty(mailFrom) ? smtpUsername : mailFrom }
            { name: 'DELTA_FORGE_MAIL_FROM_NAME', value: mailFromName }
            { name: 'DELTA_FORGE_SMTP_HOST', value: smtpHost }
            { name: 'DELTA_FORGE_SMTP_PORT', value: string(smtpPort) }
            { name: 'DELTA_FORGE_SMTP_USERNAME', value: smtpUsername }
            { name: 'DELTA_FORGE_SMTP_STARTTLS', value: smtpStartTls ? 'true' : 'false' }
            { name: 'DELTA_FORGE_SMTP_PASSWORD', secureValue: smtpPassword }
          ] : [], msgraphConfigured ? [
            { name: 'DELTA_FORGE_MAIL_PROVIDER', value: 'msgraph' }
            { name: 'DELTA_FORGE_MAIL_FROM', value: mailFrom }
            { name: 'DELTA_FORGE_MAIL_FROM_NAME', value: mailFromName }
            { name: 'DELTA_FORGE_MSGRAPH_TENANT_ID', value: msgraphTenantId }
            { name: 'DELTA_FORGE_MSGRAPH_CLIENT_ID', value: msgraphClientId }
            { name: 'DELTA_FORGE_MSGRAPH_CLIENT_SECRET', secureValue: msgraphClientSecret }
          ] : [])
        }
      }
    ], enableHttps ? [
      {
        name: 'caddy'
        properties: {
          image: caddyImage
          // Real HTTPS for the console. Custom domain -> trusted Let's Encrypt;
          // bare *.azurecontainer.io -> Caddy internal cert (avoids LE rate limits
          // on the shared domain). Path-splits /api/v1 + /device to :3000, the
          // rest to :3031 (see caddyfileContent above); the config is passed on
          // stdin so no file needs to be baked into the image.
          environmentVariables: [
            { name: 'CADDYFILE', value: caddyfileContent }
          ]
          command: [
            'sh', '-c', 'printf "%s" "$CADDYFILE" | caddy run --config - --adapter caddyfile'
          ]
          resources: { requests: { cpu: 1, memoryInGB: 1 } }
          ports: [
            { protocol: 'TCP', port: 443 }
            { protocol: 'TCP', port: 80 }
          ]
          volumeMounts: [ { name: 'caddy', mountPath: '/data' } ]
        }
      }
    ] : [])
  }
  dependsOn: enableHttps ? [
    pgFirewallAzure, pgDatabase, pgExtensions, share, caddyShare, tablesContainer
  ] : [
    pgFirewallAzure, pgDatabase, pgExtensions, share, tablesContainer
  ]
}

// ───────────────────── Managed-identity role grants ─────────────────────────
// The Platform's identity reads Delta data from Blob and secrets from Key Vault.
resource blobRole 'Microsoft.Authorization/roleAssignments@2022-04-01' = {
  name: guid(storage.id, aci.id, roleBlobContributor)
  scope: storage
  properties: {
    principalId: aci.identity.principalId
    roleDefinitionId: subscriptionResourceId('Microsoft.Authorization/roleDefinitions', roleBlobContributor)
    principalType: 'ServicePrincipal'
  }
}
resource kvRole 'Microsoft.Authorization/roleAssignments@2022-04-01' = {
  name: guid(keyVault.id, aci.id, roleKvSecretsUser)
  scope: keyVault
  properties: {
    principalId: aci.identity.principalId
    roleDefinitionId: subscriptionResourceId('Microsoft.Authorization/roleDefinitions', roleKvSecretsUser)
    principalType: 'ServicePrincipal'
  }
}
// The deploying principal gets data-plane read on the vault so the step3
// quick-start output (fetch generated passwords) works out of the box; RBAC
// vaults grant no data-plane access implicitly, even to a subscription Owner.
resource deployerKvRole 'Microsoft.Authorization/roleAssignments@2022-04-01' = {
  name: guid(keyVault.id, deployer().objectId, roleKvSecretsUser)
  scope: keyVault
  properties: {
    principalId: deployer().objectId
    roleDefinitionId: subscriptionResourceId('Microsoft.Authorization/roleDefinitions', roleKvSecretsUser)
  }
}

// ───────────────────────────── Outputs ──────────────────────────────────────
// Buyer-facing quick start (single-container ACI variant: GUI and API share
// one URL). Step-N prefixes keep reading order when the blade sorts
// alphabetically; no secret values are echoed.
output step1_LoginToDeltaForge string = 'Open ${publicUrl} and sign in with the admin email and password you supplied during deployment.'
output step2_ConnectToolsAndDrivers string = 'Point the ODBC/ADBC drivers, the CLI, and BI tools at ${publicUrl} (health check: ${publicUrl}/api/v1/health).'
output step3_RetrieveGeneratedCredentials string = 'The engineer and PostgreSQL passwords are stored in Key Vault ${keyVaultName} as secrets deltaforge-engineer-password and postgres-admin-password; pass them again whenever you apply this template again.'
output step4_RunYourFirstQuery string = 'Explore the built-in demo gallery in the GUI to load sample data and run your first queries.'
output consoleUrl string = publicUrl
output postgresFqdn string = pgFqdn
output keyVaultName string = keyVaultName
output blobZoneRoot string = blobZoneRoot
output httpsEnabled bool = enableHttps
output servedDomain string = caddyDomain
