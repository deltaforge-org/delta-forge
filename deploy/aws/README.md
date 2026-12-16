# DeltaForge on AWS (CloudFormation)

Turn files in S3 into Delta tables and give your team a shared web console for queries and scheduled loads. One CloudFormation stack sets up a single DeltaForge node in your AWS account.

![DeltaForge on AWS: a Network Load Balancer fronts an ECS Fargate task running Caddy and the platform, with RDS PostgreSQL in the VPC and S3, Secrets Manager and an IAM task role alongside](deltaforge-aws-architecture.svg)

The Platform serves its web console on the same origin as the API. Storage auth
is keyless: the ECS **task role** grants S3 access and the engine picks it up via
the default credential chain (`AmazonS3Builder::from_env`), so no access keys are
stored anywhere. Entitlement is the DeltaForge **license key** (DeltaForge meters
itself); there is no AWS Marketplace metering wiring.

## Why these services

Nothing here is incidental. Each service is doing a job the engine actually needs,
and in most cases the obvious cheaper alternative breaks something specific.

**RDS for PostgreSQL: the catalog.** The catalog is the control plane's source of
truth: accounts, zones, table registrations, the compute-node registry, licensing
and metering. It has to outlive any individual container, and only the control
plane ever opens a pool against it. A Fargate task is cattle, so the catalog
cannot live inside it; a managed instance gives durable storage, enforced TLS and
automated backups without an operator babysitting a database. `DeletionPolicy:
Snapshot` means deleting the stack leaves a final snapshot behind rather than
silently destroying your metadata.

**S3: the tables.** Delta and Iceberg tables *are* object storage plus a
transaction log, and that on-disk log is the source of truth for both the file
list and the schema. S3 gives the durability and the strong read-after-write
consistency the log protocol depends on. The bucket is `DeletionPolicy: Retain`,
so tearing down the stack never takes your data with it.

**EFS: `/data`.** The engine needs a real POSIX filesystem for its config, its
cloned git workspaces, its instance/activation state and its signing keys, and it
relies on lock and atomic-rename semantics that object storage does not provide.
A Fargate task's own filesystem is ephemeral, so `/data` would be lost on every
restart. EFS is the piece that makes the task restartable without losing identity.
(This is why S3 cannot serve both roles: it is the lake, not a filesystem.)

**ECS Fargate: the compute.** The platform ships as one container image, so there
is no reason to own, patch or scale a fleet of EC2 hosts. Fargate also attaches an
IAM **task role** directly to the running container, which is what makes the
keyless story below work.

**Network Load Balancer (L4): the front door.** The NLB is deliberately layer 4:
it hands the raw TCP connection to Caddy inside the task, so TLS is terminated by
the thing that owns the certificate rather than by AWS. That keeps one code path
for HTTPS across every cloud, and it leaves the long-lived Arrow result stream
untouched by an L7 proxy that would want to buffer it.

**Secrets Manager: the secrets.** The license key, the seeded passwords and the
database URL are injected into the task at start from Secrets Manager. They are
never baked into the image, the template, or plaintext task environment.

**IAM task role: keyless auth.** The task assumes a role to reach S3 and Secrets
Manager, so there is no access key anywhere in the deployment: nothing to rotate,
nothing to leak in an env dump. This is the same pattern as Azure's managed
identity and GCP's service account.

**Caddy (sidecar): TLS and one origin.** Caddy terminates HTTPS and path-splits
the single public origin between the control plane on `:3000` (the REST API and
the device-login page) and the web bridge on `:3031` (the console SPA, the binary
query stream, `/api/invoke`). Without that split the browser's own `/api/v1` calls
land on the SPA and the console breaks.

## Prerequisites

- An AWS account and the AWS CLI configured (`aws configure`).
- A DeltaForge license key.
- The platform image somewhere ECS can pull it: push to **ECR** (recommended) or
  use a public image. For a private non-ECR registry (e.g. ghcr.io) create a
  Secrets Manager secret holding `{"username":"...","password":"..."}` and pass
  its ARN as `RegistryCredentialsArn`.

## Deploy

```bash
aws cloudformation deploy \
  --stack-name deltaforge \
  --template-file deploy/aws/cloudformation/deltaforge-platform.yaml \
  --capabilities CAPABILITY_IAM \
  --parameter-overrides \
      Image=<acct>.dkr.ecr.<region>.amazonaws.com/deltaforge-server:latest \
      LicenseKey=<deltaforge-license-key> \
      AdminEmail=admin@yourcompany.com \
      AdminPassword=<min-12-chars> \
      EngineerEmail=engineer@yourcompany.com \
      EngineerPassword=<min-12-chars> \
      PgAdminPassword=<min-12-chars>

# Read the console URL
aws cloudformation describe-stacks --stack-name deltaforge \
  --query "Stacks[0].Outputs[?OutputKey=='ConsoleUrl'].OutputValue" --output text
```

First boot runs the non-interactive headless bootstrap (provisions the catalog
schema in PostgreSQL, seeds the admin/engineer accounts, activates the license).
Give it a couple of minutes, then browse to `ConsoleUrl`.

### HTTPS / SSL (`EnableHttps`, default true): read this before you connect a client

A Caddy sidecar terminates TLS in front of the console (mirrors the Azure
template). With `EnableHttps=true` the load balancer exposes 443 and 80; the raw
3000/3031 ports are not public.

- **`CustomDomain` set**: Caddy obtains a real **Let's Encrypt** certificate over
  ACME. After the first deploy, point the domain's DNS (a CNAME) at the
  `LoadBalancerDns` output. **This is the only configuration that is fit for
  anything beyond a smoke test.**
- **`CustomDomain` empty**: Caddy falls back to its own internal CA against the
  `LoadBalancerDns` hostname. The TLS is genuine, but the certificate is
  **self-signed and trusted by nobody**.

**What "self-signed" actually costs you.** It is not just a browser interstitial
you can click through:

- Browsers warn on every visit.
- `curl` fails unless you pass `-k`.
- **ODBC, JDBC, ADBC and Power BI generally refuse outright.** BI drivers validate
  the chain and mostly offer no "trust anyway" switch, so the drivers are the first
  thing to break, and they break with an opaque handshake error rather than a
  clear "untrusted certificate" message.

So: **set `CustomDomain` if anything other than a browser will connect.** A stack
without it is fine for a five-minute look at the console and a poor idea for
anything you intend to query.

**Why a certificate needs a hostname (and an IP will not do).** Caddy selects the
certificate from the TLS **SNI** field, and SNI carries host *names* only, and
the spec has no way to put a bare IP address in it. Front this deployment on a raw IP
and the handshake has nothing to match, so it fails outright rather than merely
warning. That is exactly why this template fronts the task with the NLB's DNS name
instead of an address, and why `CustomDomain` (a name you control, with a real
cert) is the supported production shape. The same physics applies on the other two
clouds; on GCP the module takes a `custom_domain` for the identical reason.

**Where TLS starts and stops.** TLS is terminated at Caddy inside the task. Between
the load balancer and Caddy the connection is raw TCP (the NLB is layer 4 and does
not decrypt), and inside the task Caddy reaches the platform over `localhost`.
Nothing unencrypted crosses the public internet.

## Tear down

```bash
aws cloudformation delete-stack --stack-name deltaforge
```

The S3 tables bucket and the RDS final snapshot are retained (`DeletionPolicy:
Retain`/`Snapshot`) so data is not lost on stack delete; remove them manually if
you want a full wipe.

## Scaled compute workers (`deltaforge-platform-workers.yaml`)

`deltaforge-platform.yaml` runs one platform task. For compute that scales,
deploy `deltaforge-platform-workers.yaml` instead
(docs/design/compute-single-entry-plan.md 4.17). It adds:

- **One ECS service of workers** (`<prefix>-compute`) with no load balancer: a
  worker polls the control plane for work and uploads its answers over
  connections it opens itself, and accepts none. Every worker runs as the task
  role `<prefix>-compute` and joins with it (a signed `sts:GetCallerIdentity`);
  the control plane admits that role for the default pool only
  (`DELTA_FORGE_POOL_IDENTITIES`). No join secret exists.
- **`delta-forge-scaler`** (`<prefix>-scaler`, one small task): reads the
  default pool's target from `GET /api/v1/fleet/scale-target` every 15 s and sets
  the worker service's desired count, up at once and down only after the target
  has been lower for five minutes; with no current target it changes nothing.
  Its role may describe and update the worker service and nothing else. ECS
  chooses which task stops on a lower count; the target never falls while any
  worker holds work, so the task it stops is idle.

It keeps everything the single-node template has: the master secret that seals
the catalog's stored credentials (`<prefix>/secret-store-key` in Secrets Manager,
generated at create and kept when the stack is deleted, because a database
snapshot's credentials open only with it), the optional mailer and the optional
Cognito single sign-on (`SsoCognito*`).

Workers and the scaler reach the control plane over plain HTTP on an
internal-only load balancer inside the VPC, because the public endpoint is
self-signed until `CustomDomain` is set.

Turning scaling on needs a token that can only be made once the control plane is
up: as an administrator create a personal access token whose one scope is
`fleet:scale-target` (`POST /api/v1/account/tokens` with
`"scopes": ["fleet:scale-target"]`), store it as a Secrets Manager secret, and
update the stack with `ScaleTargetTokenSecretArn` set to its ARN. Until then no
scaler runs and the worker service keeps one task. `ComputeMaxNodes` should be at
most the license's node ceiling minus one, because a new deployment of the worker
service starts a task before it stops an old one.

## AWS Marketplace

This template is the deployment artifact for an AWS Marketplace **CloudFormation**
delivery: the `Parameters` block is the launch form. List the platform image as a
container product (ECR) or reference a public image, and attach this template.
No marketplace **metering** is wired (entitlement is the license key), so this is
a "bring your own license" listing, not a metered/transactable SaaS offer.

## Notes / knobs

- `TaskCpu`/`TaskMemory` must be a valid Fargate pairing (default 4096 / 8192).
- `DbInstanceClass` defaults to `db.t3.small`; raise for real workloads.
- `CatalogAuth=iam` (new stacks only; the default is `password`) signs the
  control plane in to RDS with its task role (RDS IAM authentication) as the
  database user `dfplatform`, so the catalog URL carries no password. A
  `catalog-init` container creates that user as `dfadmin` before the platform
  starts; it refuses, and the platform does not start, when the catalog schema
  already belongs to another role, as it does in a stack created with
  `password`.
- The Fargate task gets a public IP for image pull + egress; inbound is only via
  the load balancer security group.
- The bucket URL (`TablesBucketZoneRoot`, `s3://...`) is what you use when
  creating a zone in the console; it is an output, not baked into the engine.
