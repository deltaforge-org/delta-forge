# DeltaForge on GCP (Terraform)

DeltaForge on Google Cloud, the analogue of [`deploy/azure`](../azure) and
[`deploy/aws`](../aws). One `terraform apply` provisions and bootstraps everything
with no manual steps: a public **platform VM** plus a **Cloud Run worker pool**
of compute workers that `delta-forge-scaler` holds at the target the control
plane publishes (docs/design/compute-single-entry-plan.md 4.17).

The platform VM is the only public surface (Caddy terminates HTTPS on `443`); the
workers have **no endpoint**: each polls the control plane for work over the VPC
(Direct VPC egress into the platform's subnet, `:3000` firewalled to that subnet)
and uploads its answers over connections it opens itself. Set
`compute_workers = false` to keep the workers on the platform VM instead, started
by its local applier. Storage auth is keyless throughout: the **service accounts**
reach GCS and Secret Manager via Application Default Credentials (the metadata
server), so no key is written anywhere. Entitlement is the DeltaForge **license
key**, auto-provisioned from the VM's Google-signed instance identity on first
boot; there is no GCP Marketplace metering wiring.

## Why these services

Each service answers a specific engine constraint, not a default.

**Compute Engine VMs: platform and compute.** The platform runs on a VM (not
Cloud Run) because the engine needs a stable address, a long-lived scheduler, and
a real POSIX `/data` on a persistent disk for its lock/rename file semantics and
signing keys, none of which fit Cloud Run's request-scoped model (there is a
fuller "why a VM" note further down). The **compute workers** are a Cloud Run
worker pool, Google's product for pull-based workers with no endpoint, so they
scale and fail independently of the control plane, and no worker needs a
certificate. Worker pools do not scale themselves, so `delta-forge-scaler` (a
worker pool of one instance) reads the default pool's target every 15 s and sets
the instance count: up at once, down only after the target has been lower for
five minutes. Every worker joins with the compute service account's identity
token, which the control plane admits for the default pool only
(`DELTA_FORGE_POOL_IDENTITIES`); no join secret exists. Only the platform VM,
reached by a hostname you point at its static IP, needs a certificate.

**Cloud SQL for PostgreSQL: the catalog.** The catalog (accounts, zones, table
registrations, the compute-node registry, licensing, metering) is the control
plane's source of truth and must outlive any VM. Cloud SQL gives durable storage,
enforced TLS and backups. It is reached over its public endpoint with the
platform's static IP on the **authorized-networks allow-list** (not private VPC
peering), which is why the diagram places it outside the subnet box. With
`catalog_auth = "iam"` (new deployments only) the control plane signs in as its
own service account through Cloud SQL IAM database authentication, so its
database URL carries no password; the startup script grants that database user
its privileges as `dfadmin` before the platform starts, and stops if the catalog
schema already belongs to another role.

**Cloud Storage: the tables.** Delta/Iceberg tables are object storage plus a
transaction log, and that log is the source of truth for both the file list and
the schema. GCS provides the durability and strong consistency the log protocol
needs. This is distinct from `/data`: the bucket is the lake, the persistent disk
is the engine's filesystem home.

**Secret Manager: the secrets.** The license, the generated passwords, the DB URL
and the shared node-registration secret live here and are fetched at boot by the
VMs' service accounts; they never land in instance metadata or the image.

**Service accounts: keyless auth.** The platform and compute VMs each run as their
own least-privilege service account (`storage.objectAdmin` on the bucket, read on
exactly the secrets they need, `artifactregistry.reader` to pull the image). All
storage and secret access is via ADC, so there is no service-account **key** file
anywhere. Same pattern as AWS's IAM task role and Azure's managed identity.

**Static external IP: a stable name to certify.** A reserved IP gives the platform
a fixed address to point DNS at, so `custom_domain` yields a durable Let's Encrypt
certificate that survives VM replacement.

## Prerequisites

- A GCP project and `gcloud auth application-default login` (or a Terraform
  service account) with rights to create the resources below.
- Terraform >= 1.5.
- Optionally a DeltaForge license key. Leave `license_key` empty to auto-provision
  a Community license from the VM's Google-signed instance identity on first boot;
  set a key only to pin a purchased/higher tier.
- The platform and compute images somewhere the VMs can pull them: Artifact
  Registry (recommended; grant the service accounts `artifactregistry.reader`), a
  public image, or a private registry via `registry_credentials`. Set `image`
  (platform) and `compute_image` (workers); `scaler_image` is the scaler's.

## Deploy

```bash
cd deploy/gcp/terraform
cp terraform.tfvars.example terraform.tfvars
$EDITOR terraform.tfvars         # project_id, images, compute bounds (license optional)

terraform init
terraform apply

terraform output console_url
```

Scaling needs a token that can only be made once the control plane is up: as an
administrator create a personal access token whose one scope is
`fleet:scale-target` (`POST /api/v1/account/tokens` with
`"scopes": ["fleet:scale-target"]`), set `scale_target_token` to it, and apply
again. Until then no scaler runs and the workers keep `compute_min_nodes`.

First boot installs Docker, mounts the data disk, fetches secrets, and runs the
platform container, which then runs the non-interactive headless bootstrap
(catalog schema, seeded accounts, license activation). Give it a few minutes
(the VM also does a one-time `apt-get install`), then browse to `console_url`.
Auto-generated passwords are in the `admin_password` / `engineer_password`
outputs (`terraform output -raw admin_password`) and in Secret Manager.

### HTTPS (`enable_https`, default true)

A Caddy sidecar terminates TLS (mirrors the Azure/AWS templates).

- **`custom_domain` set**: Caddy uses public ACME (Let's Encrypt) for a trusted
  cert. After the first apply, point the domain's DNS **A record** at the
  `instance_ip` output.
- **`custom_domain` empty**: Caddy uses its internal CA against the static IP.
  HTTPS is real but self-signed, so clients warn unless they trust it (`curl -k`).

## Tear down

```bash
terraform destroy
```

The GCS bucket has `force_destroy = false`, so a non-empty bucket blocks destroy;
empty it (or flip the flag) for a full wipe.

## Why a VM (and not Cloud Run)

The VM mirrors the Azure ACI model exactly: a stable IP, two containers, and a
real POSIX `/data` on a persistent disk for the engine's instance/activation
state and signing keys. **Cloud Run** is a valid alternative (managed TLS, no
Caddy, native Secret Manager + Cloud SQL integration) and is also Marketplace-
eligible, but its request-scoped model and the GCS-FUSE `/data` mount are a worse
fit for the always-on scheduler and the engine's lock/rename file semantics. The
workers need neither, which is why they run on Cloud Run.

## GCP Marketplace

GCP Marketplace accepts **Terraform** (and Deployment Manager) as a deployment
method, so this module is the deployment artifact directly: `variables.tf` is the
launch form. No marketplace **metering** is wired (entitlement is the license
key), so this is a "bring your own license" listing, not a metered offer.

## Notes / knobs

- `machine_type` defaults to `e2-standard-4` and `db_tier` to `db-custom-1-3840`.
  `compute_min_nodes` and `compute_max_nodes` default to 1 and 2 (Community
  allows up to 2); `compute_cpu` and `compute_memory` size each worker.
- `compute_spill_max_bytes` (default 1 GiB) caps what one worker's queries may
  spill together. A Cloud Run instance has no disk, so spill is held in the
  instance's memory; raise the cap only together with `compute_memory`.
- Browser access needs `custom_domain` (a hostname): a bare IP cannot be given a
  trusted certificate, because TLS SNI carries host names, not IP addresses. Point
  the domain's DNS A record at the `instance_ip` output.
- SSH is reachable only via Identity-Aware Proxy (`35.235.240.0/20`), not the
  public internet.
- The bucket URL (`tables_bucket_zone_root`, `gs://...`) is what you use when
  creating a zone in the console; it is an output, not baked into the engine.
