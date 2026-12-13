# Security policy

## Reporting a vulnerability

Please report a suspected vulnerability in DeltaForge privately, not in a public issue:

- Email **<security@deltaforge.org>**, or
- use the contact form at <https://deltaforge.org/contact>.

Include what you can of:

- the product and version (the command line's `--version`, the desktop app's About page, or the container image tag);
- the component (control plane, web console, compute node, desktop app, CLI, MCP server, VS Code extension,
  ODBC or ADBC driver, cloud template);
- the steps to reproduce, and what an attacker gains;
- whether you have seen it exploited.

We acknowledge every report, keep you informed while we work on it, and credit you in the advisory if you wish.
Please give us the chance to release a fix before you disclose. Fixed vulnerabilities are published as GitHub
security advisories on this repository and in the release notes.

Our coordinated disclosure policy is at <https://deltaforge.org/security>, and our
[security.txt](https://deltaforge.org/.well-known/security.txt) follows RFC 9116.

## Supported versions

Security fixes are made for the latest release. Upgrade to the latest release to receive them.

## Verifying a release

Every release on this repository publishes a `SHA256SUMS` file, and each file beside it, with a detached
signature (`.sig`) made with the DeltaForge release key ([deltaforge-pubkey.asc](deltaforge-pubkey.asc)):

```bash
gpg --import deltaforge-pubkey.asc
gpg --verify SHA256SUMS.sig SHA256SUMS
sha256sum --check --ignore-missing SHA256SUMS
```

Windows installers are Authenticode-signed, macOS packages are signed and notarized by Apple, and container
images are signed with cosign.

## How DeltaForge is threat-modeled

[THREAT_MODEL.md](THREAT_MODEL.md) describes the system, its trust boundaries, the threats we design against and
the controls that answer them, and the settings an operator uses to harden a deployment.
