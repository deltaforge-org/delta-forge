# DeltaForge threat model

How DeltaForge is threat-modeled: what the system is, where its trust boundaries are, what can go wrong, what we
do about it, and how we keep the model current. It follows the four questions of the
[Threat Modeling Manifesto](https://www.threatmodelingmanifesto.org/) and the
[OWASP threat modeling process](https://owasp.org/www-community/Threat_Modeling_Process), with threats sorted by
STRIPED (STRIDE plus Privacy), the categories of the Equinor AppSec threat modeling cheat sheet.

This document describes the current release and is updated with every release. To report a vulnerability, see
[SECURITY.md](SECURITY.md).

## 1. What we are working on

DeltaForge runs SQL, pipelines and graph queries over Delta Lake and Iceberg tables that stay in the customer's
own object storage.

- **Control plane.** The one address every client knows. It signs people in (passwords, single sign-on through
  OpenID Connect, a device grant shared by the editor, the command line and the MCP server), keeps the catalog in
  PostgreSQL, builds a permission token for each statement and relays the statement to a compute node.
- **Web bridge and console.** The console in a browser; the bridge runs each of its commands as the person whose
  session it carries.
- **Compute nodes.** Run statements and pipelines. A node accepts no connection from a client: it opens a signed
  long poll to the control plane, runs the work it is given in a session built from that statement's permission
  token, reads and writes the customer's tables, and returns the answer over a sealed upload.
- **Clients.** Desktop app, command line, VS Code extension, MCP server for AI assistants, ODBC and ADBC drivers
  for BI tools.
- **Deployments.** A desktop install runs all of it on one machine; the cloud templates (Azure, AWS, Google Cloud)
  run it as managed containers with a managed PostgreSQL, a secret store and HTTPS ingress.

### Data flow and trust boundaries

```mermaid
flowchart LR
  subgraph TB1["TB1 Internet or LAN"]
    U["People"]
    BI["BI tools"]
    AS["AI assistants"]
    CI["CI workflows"]
  end
  subgraph TB5["TB5 A person's machine"]
    VS["VS Code / CLI"]
    MCP["MCP proxy and daemon"]
    CF[("Shared sign-in file")]
  end
  subgraph P["DeltaForge platform"]
    WB["Web bridge and console"]
    CP["Control plane"]
    subgraph TB4["TB4 Platform stores"]
      DB[("Catalog database")]
      SS[("Secret store")]
    end
    subgraph TB2["TB2 Compute nodes, no inbound listener"]
      CN["Compute node"]
    end
  end
  subgraph TB3["TB3 Customer data and egress"]
    OS[("Object storage")]
    SDB[("Source databases")]
    API["External APIs, AI providers"]
  end
  subgraph TB7["TB7 External services"]
    IDP["Identity provider"]
    GIT["Git hosting"]
  end
  U -->|HTTPS| WB -->|as the person| CP
  BI -->|statements| CP
  VS --> CP
  AS --> MCP -->|as the person| CP
  MCP --- CF
  CI -->|OIDC or key| CP
  CP --> DB
  CP -->|by reference| SS
  CN -->|signed poll, sealed upload| CP
  CN --> OS
  CN --> SDB
  CN -->|egress guard| API
  CP --> IDP
  CP --> GIT
```

| Boundary | What crosses it | How it is guarded |
| --- | --- | --- |
| TB1 Network to the platform | Sign-in, sessions, statements, console commands | Authentication on every route but sign-in; TLS; browser security headers |
| TB2 Control plane to compute nodes | Work, permission tokens, results | Admission handshake; a key per node; every request and answer signed both ways; tokens and results sealed |
| TB3 Nodes to customer data and the internet | Table data, federated rows, API and model calls | Credentials only from the sealed token; local-path policy; egress guard |
| TB4 Control plane to its stores | Catalog rows, secrets | Only the control plane opens the catalog; secrets kept by reference; workload identity |
| TB5 Other processes on a person's machine | Sign-in, MCP daemon, desktop database | Owner-only files, a key between MCP proxy and daemon, a random database password, loopback binds |
| TB6 Assistants to the MCP server | Tool calls | Every call runs as the signed-in person; a device session never holds administrator rights |
| TB7 External services | OpenID Connect, Git, mail, licensing | TLS, PKCE, scoped credentials |
| TB8 Build and release | Binaries, images, manifests | Pinned CI actions, signed artifacts, dependency advisory checks |

### What we protect

Customer table data and federated source data; the catalog (people, roles, grants, lineage, runs); data
credentials (storage keys, vault entries, API and AI provider keys); identity material (password hashes, session
tokens, personal access tokens, device grants); platform keys (the token-signing key, per-node keys, enrollment
tokens, TLS keys, managed identities); workspace code; release artifacts and signing keys; availability; and
personal data in tables and in audit logs.

### Who we defend against

An unauthenticated attacker on the network; a signed-in person with low privilege; the author of workspace
content or an external trigger caller; an attacker in control of one compute node; another account or process on
a person's machine; malicious files, API responses or table values; supply chain attackers; a reader of catalog
backups; a malicious web page in a person's browser; and a prompt-injected AI assistant.

## 2. What can go wrong, and what we do about it

| Category | Threat | Controls |
| --- | --- | --- |
| Spoofing | Password guessing and credential stuffing | Argon2id hashes; sign-in throttling and lockout; single sign-on, with password sign-in switchable off |
| Spoofing | Replay of a stolen session | Short-lived access tokens with renewal; tokens never placed in URLs; tokens stored only as SHA-256 digests; TLS |
| Spoofing | A machine joins as a compute node | One admission handshake with enrollment, launch, machine or cloud workload identity evidence; a key per node agreed by ECDH (P-256) and never sent; revocation; rate limits |
| Spoofing | A local process poses as the MCP proxy or daemon | A mutual HMAC-SHA256 handshake over a per-person key kept owner-only, before any MCP traffic |
| Spoofing | Another account uses the desktop's managed database | A random password per install, kept owner-only |
| Tampering | Work, tokens or results altered in transit | Requests and answers signed over method, path, body digest, key epoch and request id, with a replay window; results sealed segment by segment with AES-256-GCM |
| Tampering | Table files changed outside DeltaForge | The table's own Delta or Iceberg log is the authority for its files and schema; the customer's storage access control protects the files |
| Tampering | A compromised build dependency or CI action | CI actions pinned to commits; weekly dependency advisory checks; signed releases (GPG, Authenticode, Apple notarization, cosign) |
| Repudiation | Denying an action or a data access | Activity and audit logs; per-table usage records; run history; records of every external trigger request |
| Information disclosure | Server-side request forgery to cloud metadata or internal services | Egress guard on every request a statement can aim: the URL, every address its name resolves to and every redirect; link-local and metadata addresses never reachable; private addresses only when the operator opens them |
| Information disclosure | A table that names a file on a compute node | Local-path policy when a location is registered and when it enters a permission token: DeltaForge's own files, account credentials, process and secret file systems are refused |
| Information disclosure | Credentials read by the wrong node | Permission tokens sealed with AES-256-GCM to one node, bound to node, key epoch and subject; secret sections sealed again |
| Information disclosure | Secrets at rest | OS keychain or cloud key vault, by reference; random signing key; Argon2id passwords; digests for tokens |
| Information disclosure | Data crossing between people on one node | No person's state outlives a request; one session per request from that request's token |
| Information disclosure | Clickjacking, content sniffing, referrer leaks | `X-Content-Type-Options`, `X-Frame-Options` and `frame-ancestors 'none'`, `Referrer-Policy: no-referrer`, HSTS over TLS |
| Information disclosure | Script in table values or charts in the console | React output escaping; charts rendered as images |
| Information disclosure | Traffic read on the network | TLS on the control plane and the web bridge, or a TLS ingress; a security posture report names any plain listener reachable off the machine |
| Denial of service | Connection and handshake floods | Handshake timeouts and caps |
| Denial of service | Heavy statements | Memory budgets per process, one request per session, fleet bounds |
| Denial of service | Runaway API ingestion | Rate limits, timeouts and response size caps per endpoint |
| Elevation of privilege | Administrator functions | Administrator rights only for ACCOUNTADMIN and SECURITYADMIN; a personal access token holds only what its owner holds now |
| Elevation of privilege | Commands that act on the server's own machine | Allowed only to administrators |
| Elevation of privilege | Data beyond a person's grants | Grants on zones, schemas and tables, enforced through the permission token for every statement; row and column security |
| Privacy | Personal data seen unmasked | Grants, row and column security, pseudonymisation at query time |
| Privacy | Data sent to AI providers | Only to providers the customer registers; the egress guard limits where requests go |

Some risks are accepted by design, each with its reason:

- A person who is talked into approving an attacker's device code signs that device in; the approval needs a
  sign-in, the device never holds administrator rights, and devices are listed and revoked by their owner.
- Write access to a workspace's Git repository is a deployment right: pipelines run that code. Protect the branch
  DeltaForge follows.
- What a person may read, their AI assistant may read through the MCP server.
- Administrators are trusted with the deployment, including its audit records; the Azure and AWS templates also
  send the platform's logs to the cloud's log service (Log Analytics, CloudWatch).

## 3. Hardening a deployment

| Setting | Where | Effect |
| --- | --- | --- |
| `DELTA_FORGE_TLS_CERT`, `DELTA_FORGE_TLS_KEY` | Control plane, web bridge, standalone compute nodes | Serve HTTPS; a renewed certificate is picked up without a restart. Or terminate TLS at an ingress, as the cloud templates do |
| `DELTA_FORGE_EGRESS_ALLOW` | Where statements run | Opens private hosts or networks (IPs, CIDR ranges, host names, `*.suffix`) to statements' HTTP requests, for internal APIs or a local model server. Link-local and metadata addresses stay closed |
| `DELTA_FORGE_LOCAL_PATHS` | Control plane | Confines tables on a node's own disk to the folders listed |
| Single sign-on only | Control plane settings | Turn password sign-in off once single sign-on works |
| Security posture report | Administrators | Shows every access path, plain listeners reachable off the machine and how each compute node proved its identity |

The customer owns the security of its cloud accounts, identity provider, storage, Git hosting and source
databases; the templates give DeltaForge's own parts least-privilege identities in them.

## 4. Did we do a good enough job

Every threat in the model has a strategy (mitigate, eliminate, transfer or accept) and a named control or a
recorded reason. The model is kept with the code and reviewed:

- with every release;
- when a listener, an API family, a trust boundary, an identity type, a new kind of outgoing request or a new
  deployment target is added;
- after every security incident or reported vulnerability;
- when a dependency advisory affects DeltaForge.

Vulnerabilities are fixed in the latest release and published as security advisories once the fix is available.
