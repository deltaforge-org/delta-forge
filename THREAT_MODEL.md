# DeltaForge threat model

We threat-model DeltaForge with the four questions of the
[Threat Modeling Manifesto](https://www.threatmodelingmanifesto.org/): what are we working on, what can go wrong,
what are we going to do about it, and did we do a good enough job. We follow the
[OWASP threat modeling process](https://owasp.org/www-community/Threat_Modeling_Process), sort threats by STRIDE
plus privacy, and draw the model in [OWASP Threat Dragon](https://owasp.org/www-project-threat-dragon/). The model
is kept with the code and reviewed with every release, and whenever a listener, an API, a trust boundary, an
identity type, a new kind of outgoing request or a deployment target is added. The detailed register of threats is
internal.

To report a vulnerability, see [SECURITY.md](SECURITY.md).

## Components, data flows and trust boundaries

![DeltaForge: components, data flows and trust boundaries](docs/security/threat-model-overview.png)

Drawn by OWASP Threat Dragon, also as [SVG](docs/security/threat-model-overview.svg). The desktop install runs the
same parts on one machine. Build and release (TB8) is not part of the running system, so the diagram does not draw
it.

## How each trust boundary is guarded

| Boundary | What crosses it | How it is guarded |
| --- | --- | --- |
| TB1 Network to the platform | Sign-in, sessions, statements, console commands | Every route but sign-in needs authentication; TLS; browser security headers |
| TB2 Control plane to compute nodes | Work, permission tokens, results | A compute node accepts no connection: it polls the control plane. One admission handshake; a key per node; every request and answer signed both ways; tokens and results sealed |
| TB3 Compute nodes to customer data and the internet | Table data, federated rows, API and model calls | Credentials by reference: a node resolves each one itself, with its managed identity or from the control plane for the work it is running, and narrows a storage key to a short-lived credential; local-path policy; egress guard |
| TB4 Control plane to its stores | Catalog rows, secrets | Only the control plane opens the catalog; every stored secret sealed under a master key kept outside the catalog; workload identity |
| TB5 Other processes on a person's machine | Sign-in, MCP daemon, desktop database | Owner-only files, a key between the MCP proxy and daemon, a random database password, loopback binds |
| TB6 Assistants to the MCP server | Tool calls | Every call runs as the signed-in person; a device session never holds administrator rights |
| TB7 External services | OpenID Connect, Git, mail, licensing | TLS, PKCE, scoped credentials |
| TB8 Build and release | Binaries, images, manifests | Pinned CI actions, signed artifacts, dependency advisory checks |

Table data stays in the customer's own object storage. The customer owns the security of its cloud accounts,
identity provider, storage, Git hosting and source databases; the cloud templates give DeltaForge's own parts
least-privilege identities in them. The settings that harden a deployment (TLS, outgoing requests, tables on a
node's disk, where the sealing key is kept) are in [deploy/README.md](deploy/README.md).

Vulnerabilities are fixed in the latest release and published as security advisories once the fix is available.
