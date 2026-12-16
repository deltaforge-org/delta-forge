# DeltaForge on Azure (Bicep)

Turn incoming files into Delta tables in your Azure subscription. Schedule new deliveries and explore connections across those tables without maintaining a second database.

Choose how to run DeltaForge on Azure.

**1. Container Apps (recommended, and the Marketplace / one-click path).**
A control-plane app, a GUI app and a worker app that Container Apps scales on the
target the control plane publishes (docs/design/compute-single-entry-plan.md E12,
E14, after SQLFlow's `deploy/bicep/`). Every client sends its statements to the
control-plane app, which picks a worker and relays the answer; workers accept no
connection and reach the control plane themselves. This is what the
[install page](https://deltaforge.org/install) deploys (`licensed.bicep`, a thin
wrapper over `modules/platform.bicep`; one template for every license key, since
the installed key sets the tier and the control plane's autoscaler clamps the
pool to the key's node allowance. It replaced `community.bicep`,
`standard.bicep` and `professional.bicep` on 2026-12-16). See **Container Apps layout** below.

The same layout can be paid for two ways. `licensed.bicep` takes a DeltaForge
license key. `payg.bicep`, an Azure Marketplace managed application plan, takes
none: Microsoft bills the compute it uses per DFCU on the customer's Azure
invoice, every feature is included, and the customer sets the nodes and an
optional daily DFCU cap. See **Pay per use (Azure Marketplace)** below and
`docs/design/azure-marketplace-billing.md`.

**2. Minimal single container (ACI), documented below.** One platform container
that spawns a co-located compute worker alongside the control plane, a managed
PostgreSQL Flexible Server, and a file share. The smallest possible footprint for
a quick single-node run.

---

## Minimal single-container (ACI) variant

Spin up a single-node DeltaForge in minutes: one platform container, a managed
PostgreSQL Flexible Server for the catalog, and a file share for persistent
config / git workspace clones / zone storage.

```
┌──────────────────────────── resource group ────────────────────────────┐
│                                                                         │
│  Azure Container Instance            Azure Database for PostgreSQL       │
│  (platform image)                    Flexible Server                     │
│   - control plane  :3000  ───────────►  catalog DB  (TLS, sslmode=require)│
│   - co-located compute (AUTOSPAWN=1)                                    │
│   - web bridge     :3031                                                │
│        │                                                                │
│        └── /data  ──►  Storage account file share                       │
│                        (config.toml, repo clones, zone data)            │
└─────────────────────────────────────────────────────────────────────────┘
```

Why these three services (the choices carry over to the Container Apps layout,
which adds Blob for tables, a second Key Vault, and Log Analytics): a managed
**PostgreSQL Flexible Server** holds the catalog because it must outlive the
container and only the control plane opens a pool against it; a **file share**
backs `/data` because the engine needs real filesystem lock/rename semantics for
its config, git workspace clones and activation state; and the **container** ships
as one image, so there is nothing to patch or scale by hand. See **Container Apps
layout** below for the complete per-service rationale.

## Prerequisites

- `az login` to the target subscription.
- A DeltaForge license key.
- Access to the container images. The deployment supports two modes via a single
  `registryServer` parameter:
  - **Public GHCR (default).** The images `ghcr.io/deltaforge-org/deltaforge-{server,gui,compute}`
    are public, so leave `registryServer` (and username/password) empty and they
    pull anonymously. This is the Azure Marketplace path and needs no extra setup.
  - **Private ACR.** For an air-gapped subscription or a registry-allowlist policy,
    first copy the public images into your ACR with
    `deploy/azure/import-images-to-acr.sh <acr-name> <version>` (a server-side
    `az acr import`, no local Docker), then deploy with `registryServer=<acr>.azurecr.io`
    plus `registryUsername` / `registryPassword`.

## Deploy

```bash
# 1. Copy and fill in the parameters (license, passwords, registry creds)
cp deploy/azure/main.parameters.example.json deploy/azure/main.parameters.json
$EDITOR deploy/azure/main.parameters.json

# 2. Create a resource group
az group create -n rg-deltaforge -l westeurope

# 3. Deploy
az deployment group create \
  -g rg-deltaforge \
  -f deploy/azure/main.bicep \
  -p @deploy/azure/main.parameters.json

# 4. Read the console URL from the outputs
az deployment group show -g rg-deltaforge -n main \
  --query properties.outputs.consoleUrl.value -o tsv
```

First boot runs the non-interactive headless bootstrap (provisions the catalog
schema in PostgreSQL, seeds the admin/engineer accounts, activates the license).
Give it a couple of minutes, then browse to the `consoleUrl` output.

## Tear down everything

```bash
az group delete -n rg-deltaforge --yes
```

That removes the container, PostgreSQL server, storage account, and all data.

## API over HTTPS (`enableHttps`)

The DeltaForge binary serves the API over plain HTTP (TLS termination is expected
at the edge). The template fronts it with a **Caddy sidecar** in the same
container group that terminates HTTPS and reverse-proxies to the control plane on
`localhost:3000`. With `enableHttps=true` (the default) the group exposes only
`443` (HTTPS) and `80` (which 308-redirects to HTTPS); the raw `3000`/`3031`
ports are no longer public.

Certificate behaviour:

- **`customDomain` set** (recommended for production): Caddy uses public ACME
  (Let's Encrypt) for a **trusted** certificate. Point the domain's DNS at the
  container group's public IP after the first deploy.
- **`customDomain` empty** (the `*.azurecontainer.io` FQDN): public ACME would
  hit Let's Encrypt rate limits on that shared domain, so Caddy uses its
  **internal CA** instead. HTTPS is real (encrypted), but the certificate is
  self-signed, so browsers/clients warn unless they trust it (`curl -k`).

Set `enableHttps=false` only for plain-HTTP **dev** (no certificate needed); for
Azure, keep it `true`. The Caddy image is read from `caddyImage` (default Docker
Hub); mirror it into your registry to avoid Docker Hub pull limits.

## Postgres TLS / SSL

Azure PostgreSQL enforces SSL by default, and DeltaForge's connection pool
negotiates TLS from the DSN's `sslmode` (see
`delta_forge_bootstrap::provision::pool_from_dsn`). The template therefore keeps
SSL **on** and connects with `sslmode=require` out of the box. No server-side
weakening is required.

`disableDbSsl=true` exists only as an escape hatch for an **older image whose
connection pool predates TLS support** (it connects with `NoTls`). Setting it
flips the server's `require_secure_transport` OFF and switches the DSN to
`sslmode=disable`. Leave it `false` for any current image.

## Container Apps layout

`modules/platform.bicep` is the one implementation; each tier wrapper fixes only
the tier and `maxComputeNodes` (Community 1, Standard and Professional one below
their license ceiling, so a new revision's replica can start before the old one
stops).

| App | What it is |
|---|---|
| `<prefix>-server` | The control plane: one replica, the one ingress every client and worker reaches (443, managed TLS). Publishes each pool's replica target at `GET /api/v1/fleet/scale-target?pool=`; starts and stops nothing. |
| `<prefix>` | The browser GUI on its own managed-TLS FQDN; sends every query to the control plane. |
| `<prefix>-compute` | The default pool's workers: no ingress. A replica polls the control plane for work and uploads its answers over connections it opens itself. |

**Why these services.**

- **Container Apps** runs all three, and its built-in KEDA scales the worker app
  from `computeMinReplicas` to `maxComputeNodes` with a `metrics-api` rule on the
  published target, every 15 s. The target keeps every replica while any of them
  works, because Container Apps chooses which replica a lower count removes; once
  the pool is quiet it falls, and the platform takes the pool down on its own
  five-minute window. Nothing in Azure is called to scale compute.
- **PostgreSQL flexible server** holds the catalog (accounts, zones, tables, the
  node registry, licensing, metering), which must outlive any app; it is reached
  over its public endpoint guarded by firewall rules (Azure services only).
- **Storage (Blob + NFS file share):** Blob holds the Delta and Iceberg tables,
  whose on-disk log is the source of truth; the NFS share holds `/data`, which needs
  real filesystem lock and rename semantics.
- **Two Key Vaults:** one for the platform's own secrets, one for data-source
  credentials, so a leak of one never exposes the other.
- **Log Analytics** collects every container's output.
- **Managed identities, no keys:** the control-plane and GUI apps read Blob and the
  vaults with their system identities and resolve their secrets through the
  deployment identity; the worker app runs as the `<prefix>-compute` identity.

**How a worker joins (no join secret).** Each start of a replica names itself
`worker::default:<hostname>-<start id>` and proves the `<prefix>-compute`
managed identity with a token from it. The control plane admits that identity for
the default pool only (`DELTA_FORGE_POOL_IDENTITIES`, written by the template), from
this tenant only. The same identity reads and writes the storage account and the
datasources vault.

**Turning scaling on.** The scale rule needs a token that reads the target and
nothing else, which can only be made once the control plane is up:

1. As an administrator, create a personal access token whose one scope is
   `fleet:scale-target`: `POST /api/v1/account/tokens` with
   `"scopes": ["fleet:scale-target"]`.
2. Store it as a secret in the system Key Vault (output `keyVaultName`).
3. Deploy again with `scaleTargetTokenSecretName` set to the secret's name, passing the
   engineer and PostgreSQL passwords the system vault holds (see **Upgrading**).

Until then the worker app runs at `computeMinReplicas`. The control plane answers
the target while its autoscaler is on with the Platform backend, which the template
sets through `DELTA_FORGE_SCALING_BACKEND`. That setting is applied at start unless
an operator has chosen a backend since this layout: a saved configuration that names
a removed slot launcher is switched to Platform, and an Off chosen on the
Autoscaling tab is kept.

**Upgrading.** Re-apply the template with the new image tags; Container Apps rolls
each app onto a new revision, and a worker replica that is stopped finishes or hands
back its work within its drain (270 s, under a 300 s grace). Every apply passes the
engineer and PostgreSQL passwords the system vault holds: the template has no default
for them, because a generated default is a new value on every deployment and would
change the database's password under the running apps.

```bash
KV=<keyVaultName output>
az deployment group create -g <RESOURCE_GROUP> -f deploy/azure/licensed.bicep   -p computeImage=ghcr.io/deltaforge-org/deltaforge-compute:<version>      image=ghcr.io/deltaforge-org/deltaforge-server:<version>      guiImage=ghcr.io/deltaforge-org/deltaforge-gui:<version>      scaleTargetTokenSecretName=<secret> licenseKey=<key> adminPassword=<password>      engineerPassword="$(az keyvault secret show --vault-name "$KV" -n deltaforge-engineer-password --query value -o tsv)"      pgAdminPassword="$(az keyvault secret show --vault-name "$KV" -n deltaforge-postgres-password --query value -o tsv)"
```

Deploying the Marketplace offer again from the portal generates new passwords; use the
template as above to update a deployment in place.

Pin versioned image tags, and check any template change with
`az deployment group what-if` against a test resource group first. A deployment
made with the slot pool (before E14) still has its `<prefix>-compute-N` apps after
the upgrade; delete them once the worker app serves.

## Pay per use (Azure Marketplace)

`payg.bicep` passes `billing = marketplace` to `modules/platform.bicep`. The
control-plane and GUI apps then get `DELTA_FORGE_BILLING=marketplace`, the plan
id, the metered dimension and the daily cap, and each gets Reader on its own
resource group. There is no license key and no contact with the DeltaForge
console.

| Parameter | Meaning |
|---|---|
| `maxComputeNodes` (1 to 64, default 10) | The worker app's `maxReplicas` and the default pool's maximum. Lower the pool maximum any time in Autoscaling; apply the template again to raise this bound. |
| `marketplaceMaxDfcuPerDay` (default 0) | A daily spending cap in DFCU; 0 for none. |
| `marketplacePlanId`, `marketplaceDimension` | The plan and metered dimension ids exactly as in Partner Center (template defaults, set by the publisher). |

Once an hour the control plane sends the DFCU used since its last accepted
report to the Marketplace metering service, against the managed application
named by its resource group's `managedBy`. If Microsoft answers that there is
no such purchase or that it is suspended or cancelled, statements are refused
until a report is accepted again; usage that cannot be reported for 24 hours
stops them too. The deployment must run as a Marketplace managed application:
deployed into a plain resource group it refuses statements.

Package it with `package-marketplace.sh payg` (it uses
`createUiDefinition.payg.json`).

## Notes and limits

- **Why external PostgreSQL:** the embedded/managed PostgreSQL the desktop build
  ships does not initialise inside the slim server container and cannot run on an
  SMB (Azure File) volume. External PostgreSQL via `DELTA_FORGE_DB_URL` is the
  supported cloud topology. With it, `/data` holds only ordinary files, which are
  SMB-safe.
- **Public endpoint:** the container gets a public IP/FQDN and the PostgreSQL
  firewall allows Azure services only (not the public internet). Put the control
  plane behind your own ingress/TLS for anything beyond a test.
- **Scaling out:** this is a single platform node. Add compute workers later by
  running the `compute` image with `CONTROL_PLANE_URL` pointed at this node; see
  `deploy/README.md` and `deploy/kubernetes/`.
- **Password encoding:** `pgAdminPassword` is embedded in the DSN, so use
  URL-safe characters (letters and digits).

## Single sign-on (Microsoft Entra ID)

**Plan templates (the Marketplace offers).** `licensed.bicep` and `payg.bicep`
take an app registration made outside them,
because a Marketplace template carries Azure resources only (the Microsoft Graph
extension fails Microsoft's template checks, ARM-TTK "URIs Should Be Properly
Constructed"):

1. Make the registration with `deploy/entra-app` (Terraform) or `entra-app.bicep`
   deployed on its own, with the redirect URI
   `<controlPlaneApiEndpoint output>/api/v1/auth/sso/callback` (deploy first, or set
   it afterwards with `az ad app update --web-redirect-uris`), and a client secret.
2. Deploy, or apply again, with `entraSsoClientId` and `entraSsoClientSecret` (kept in
   the system Key Vault), plus `entraSsoDefaultRole`, `entraSsoGroupMap`,
   `entraSsoAllowedTenants` and `entraSsoTenantId` as needed.

The control plane sends a finished web sign-in on to the GUI app, whose address it is
given as `DELTAFORGE_WEB_GUI_URL`. The output `entraSsoClientId` names the registration.

**`containerapps.bicep`** (not a Marketplace artifact) can create and own the
registration itself:

```sh
az deployment group create -g <resource group> -f deploy/azure/containerapps.bicep \
  -p @deploy/azure/containerapps.parameters.json \
  -p provisionEntraApp=true entraAllowedGroupObjectId=<object id of the group that may sign in>
```

| Parameter | Meaning |
|---|---|
| `maxComputeNodes` (1 to 64, default 10) | The worker app's `maxReplicas` and the default pool's maximum. Lower the pool maximum any time in Autoscaling; apply the template again to raise this bound. |
| `marketplaceMaxDfcuPerDay` (default 0) | A daily spending cap in DFCU; 0 for none. |
| `marketplacePlanId`, `marketplaceDimension` | The plan and metered dimension ids exactly as in Partner Center (template defaults, set by the publisher). |

Once an hour the control plane sends the DFCU used since its last accepted
report to the Marketplace metering service, against the managed application
named by its resource group's `managedBy`. If Microsoft answers that there is
no such purchase or that it is suspended or cancelled, statements are refused
until a report is accepted again; usage that cannot be reported for 24 hours
stops them too. The deployment must run as a Marketplace managed application:
deployed into a plain resource group it refuses statements.

Package it with `package-marketplace.sh payg` (it uses
`createUiDefinition.payg.json`).

## Notes and limits

- **Why external PostgreSQL:** the embedded/managed PostgreSQL the desktop build
  ships does not initialise inside the slim server container and cannot run on an
  SMB (Azure File) volume. External PostgreSQL via `DELTA_FORGE_DB_URL` is the
  supported cloud topology. With it, `/data` holds only ordinary files, which are
  SMB-safe.
- **Public endpoint:** the container gets a public IP/FQDN and the PostgreSQL
  firewall allows Azure services only (not the public internet). Put the control
  plane behind your own ingress/TLS for anything beyond a test.
- **Scaling out:** this is a single platform node. Add compute workers later by
  running the `compute` image with `CONTROL_PLANE_URL` pointed at this node; see
  `deploy/README.md` and `deploy/kubernetes/`.
- **Password encoding:** `pgAdminPassword` is embedded in the DSN, so use
  URL-safe characters (letters and digits).

## Single sign-on (Microsoft Entra ID)

The plan templates (`licensed.bicep` and `payg.bicep`, both over
`modules/platform.bicep`) and `containerapps.bicep` can create
and own the app registration people sign in with:

```sh
az deployment group create -g <resource group> -f deploy/azure/licensed.bicep \
  -p <your parameters> \
  -p provisionEntraApp=true entraAllowedGroupObjectId=<object id of the group that may sign in>
```

In the tier templates the redirect URI is the control plane's callback
(`<controlPlaneApiEndpoint>/api/v1/auth/sso/callback`), and the control plane sends a
finished web sign-in on to the GUI app, whose address it is given as
`DELTAFORGE_WEB_GUI_URL`. The output `entraSsoClientId` names the registration.

| Parameter | Meaning |
| --- | --- |
| `provisionEntraApp` | Create the registration (`entra-app.bicep`): redirect URI, the `DeltaForge.User` app role, assignment required, and a managed identity trusted in place of a client secret. Off by default, because the deploying identity then needs directory write (Application Administrator, or Microsoft Graph `Application.ReadWrite.OwnedBy`). |
| `entraAllowedGroupObjectId` | The security group whose members may sign in. Empty leaves assignment required with nobody assigned. Assigning a group needs Microsoft Entra ID P1. |
| `entraAppDisplayName`, `entraAppUniqueName` | How the registration appears, and the key it is found by on the next deploy. |
| `entraSsoDefaultRole` | The DeltaForge role a person with no role yet starts with (`DATA_ANALYST`). |
| `entraSsoGroupMap` | Claim-to-role rules, e.g. `<group id> => ACCOUNTADMIN; roles/equals:DeltaForge.Engineer => DATA_ENGINEER`. |
| `entraSsoAllowedTenants` | Further tenants whose people may sign in, comma-separated. Makes a provisioned registration multi-tenant. |
| `entraSsoClientId`, `entraSsoClientSecret`, `entraSsoTenantId` | A registration you manage yourself, with `provisionEntraApp` off. Give it the redirect URI `{publicUrl}/api/v1/auth/sso/callback` on the Web platform. |

The outputs `entraAssignmentReminder` and `entraForeignTenantReminder` say what is left
to do by hand, and are empty when nothing is.

**Guests and second tenants.** With one tenant, an external address signs in as a B2B
guest of it and needs no consent anywhere. Naming a second tenant makes the same
address resolve to the person's own home tenant, where the app is unknown until its
admin consents and assigns the role. If external users are guests, stay single-tenant
and invite them.

`main.bicep` (the Container Instances variant) does not create a registration; use
`deploy/entra-app` for it.
