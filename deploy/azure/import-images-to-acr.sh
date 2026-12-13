#!/usr/bin/env bash
#
# import-images-to-acr.sh <acr-name> [version]
#
# Copy the public DeltaForge cloud images from GHCR into a self-hosted Azure
# Container Registry (ACR). For deployments that CANNOT pull from public GHCR
# (air-gapped subscriptions, or a registry-allowlist policy that permits only a
# private ACR). The default deploy path does NOT need this: the marketplace and
# one-shot bicep templates pull the public GHCR images anonymously (registryServer
# left empty). Use this only when a private registry is required.
#
# Mechanism: `az acr import` performs a SERVER-SIDE registry-to-registry copy.
# There is NO local `docker pull`/`docker push`, so no Docker daemon is needed
# and the image bytes never transit this machine. The source images are public,
# so no GHCR credentials are required either.
#
# After import, deploy the bicep pointing at the ACR, e.g.:
#   az deployment group create -g <rg> -f deploy/azure/community.bicep -p \
#     image=<acr>.azurecr.io/deltaforge-server:<version> \
#     computeImage=<acr>.azurecr.io/deltaforge-compute:<version> \
#     guiImage=<acr>.azurecr.io/deltaforge-gui:<version> \
#     registryServer=<acr>.azurecr.io registryUsername=... registryPassword=...
#
# Usage:
#   ./import-images-to-acr.sh <acr-name> [version]
#     <acr-name>  ACR resource name WITHOUT the .azurecr.io suffix
#     version     image tag to import (default: latest). Prefer a pinned semver
#                 (e.g. 1.2.0) for a reproducible deploy.
#
# Requires: az CLI, logged in (`az login`) with Contributor (or AcrPush) on the
# target ACR. `az acr import` needs no local Docker.

set -euo pipefail

ACR="${1:-}"
VERSION="${2:-latest}"

SRC="ghcr.io/deltaforge-org"
IMAGES=(deltaforge-server deltaforge-gui deltaforge-compute)

if [ -z "$ACR" ]; then
    echo "usage: $0 <acr-name> [version]" >&2
    echo "  <acr-name>  ACR resource name without .azurecr.io" >&2
    echo "  version     image tag (default: latest; prefer a pinned semver)" >&2
    exit 1
fi

if ! command -v az >/dev/null 2>&1; then
    echo "ERROR: the Azure CLI (az) is not installed or not on PATH." >&2
    echo "  Install: https://learn.microsoft.com/cli/azure/install-azure-cli" >&2
    exit 1
fi

# Confirm the ACR is reachable with the current login BEFORE importing, so a
# bad name / missing login fails here with a clear message rather than a partial
# import (some images copied, some not).
if ! az acr show --name "$ACR" --query name -o tsv >/dev/null 2>&1; then
    echo "ERROR: ACR '$ACR' not found, or you are not logged in / lack access." >&2
    echo "  Run 'az login' and confirm the name (without .azurecr.io) and your role (Contributor or AcrPush)." >&2
    exit 1
fi

echo "Importing DeltaForge images (version: $VERSION) into ACR '$ACR'..."
echo

failed=0
for img in "${IMAGES[@]}"; do
    src="${SRC}/${img}:${VERSION}"
    dst="${img}:${VERSION}"
    echo "==> $src  ->  ${ACR}.azurecr.io/${dst}"
    # --force overwrites an existing tag so re-running to update a floating tag
    # (e.g. latest) is idempotent. A single failed import must not abort the
    # rest: report all failures at the end so the operator sees the full picture.
    if az acr import --name "$ACR" --source "$src" --image "$dst" --force 2>&1; then
        echo "    ok"
    else
        echo "    FAILED to import $src" >&2
        failed=$((failed + 1))
    fi
    echo
done

if [ "$failed" -ne 0 ]; then
    echo "ERROR: $failed of ${#IMAGES[@]} image(s) failed to import. See messages above." >&2
    echo "  Common causes: the source tag '$VERSION' does not exist on GHCR yet, or" >&2
    echo "  the images are still private (they must be public for anonymous import)." >&2
    exit 1
fi

echo "All ${#IMAGES[@]} images imported into ${ACR}.azurecr.io:"
for img in "${IMAGES[@]}"; do
    echo "  ${ACR}.azurecr.io/${img}:${VERSION}"
done
echo
echo "Deploy with registryServer=${ACR}.azurecr.io and the three image params set"
echo "to the ${ACR}.azurecr.io/* references above (see this script's header)."
