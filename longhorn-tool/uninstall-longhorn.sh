#!/bin/bash
set -e

# ─── Usage ─────────────────────────────────────────────────────────────────────

usage() {
    echo "Usage: ./uninstall-longhorn.sh <version> [<kubeconfig path>]"
    echo ""
    echo "Examples:"
    echo "  ./uninstall-longhorn.sh v1.11.1"
    echo "  ./uninstall-longhorn.sh v1.11.1 kubeconfig.yaml"
    echo "  ./uninstall-longhorn.sh v1.11.x"
    echo "  ./uninstall-longhorn.sh v1.11.x kubeconfig.yaml"
    echo "  ./uninstall-longhorn.sh master"
    echo "  ./uninstall-longhorn.sh master kubeconfig.yaml"
}

if [[ $# -lt 1 ]]; then
    echo "Error: Longhorn version argument is required."
    usage
    exit 1
fi

VERSION=$1

if [[ $# -ne 2 ]]; then
    KUBECONFIG=~/.kube/config
else
    KUBECONFIG=$2
fi
echo "KUBECONFIG=${KUBECONFIG}"

# ─── Version helpers ───────────────────────────────────────────────────────────

# Returns the GitHub ref (tag or branch) to use for manifest URLs.
#
#   v1.11.1          → v1.11.1   exact release tag, used verbatim
#   v1.11.x          → v1.11.x   wildcard branch, used verbatim
#   v1.11.2-dev-xxx  → v1.11.x   pre-release build → resolved to parent branch
#   master           → master
version_to_github_ref() {
    local version="$1"
    if [[ $version =~ ^v[0-9]+\.[0-9]+\.[0-9]+$ ]]; then
        # Exact release tag (e.g. v1.11.1) — use the tag URL directly
        echo "$version"
    elif [[ $version =~ ^(v[0-9]+\.[0-9]+)\.[0-9]+- ]]; then
        # Pre-release build (e.g. v1.11.2-dev-xxx) — fall back to the .x branch
        echo "${BASH_REMATCH[1]}.x"
    else
        # Wildcard branch (v1.11.x) or master — pass through unchanged
        echo "$version"
    fi
}

# ─── Manifest URLs ─────────────────────────────────────────────────────────────

GITHUB_REF=$(version_to_github_ref "$VERSION")
LONGHORN_BASE_URL="https://raw.githubusercontent.com/longhorn/longhorn/${GITHUB_REF}"
LONGHORN_URL="${LONGHORN_BASE_URL}/deploy/longhorn.yaml"

# ─── Uninstall manifest: download + patch ──────────────────────────────────────
# uninstall/uninstall.yaml is downloaded and has component image tags patched to
# match what is running in the cluster (handles custom/hotfix tags).
# deploy/longhorn.yaml is applied directly via URL without modification.

TEMP_DIR=$(mktemp -d "${TMPDIR:-/tmp}/longhorn-uninstall-XXXXXX")
trap 'rm -rf "$TEMP_DIR"' EXIT

# Downloads a manifest from GitHub into $TEMP_DIR and prints its path.
download_yaml() {
    local github_path="$1"
    local url="${LONGHORN_BASE_URL}/${github_path}"
    local out_file="${TEMP_DIR}/$(basename "$github_path")"

    echo "Downloading ${url} ..." >&2
    if ! wget -q -O "$out_file" "$url"; then
        echo "Error: Failed to download ${url}" >&2
        return 1
    fi
    echo "$out_file"
}

# Patches Longhorn component image tags in a YAML file to match the tag
# currently running in the cluster.  Handles both bare and docker.io/ refs.
patch_image_tags() {
    local yaml_file="$1"

    local running_image
    running_image=$(kubectl --kubeconfig="$KUBECONFIG" -n longhorn-system \
        get daemonset longhorn-manager \
        -o jsonpath='{.spec.template.spec.containers[0].image}' 2>/dev/null || true)

    # Skip if image is missing, uses a digest (@sha256:...), or has no tag
    if [[ -z "$running_image" || "$running_image" == *@* || "$running_image" != *:* ]]; then
        echo "Warning: Could not detect running image tag; using yaml as-is." >&2
        return 0
    fi

    local running_tag="${running_image##*:}"
    echo "Patching yaml image tags to: ${running_tag}" >&2

    local lh_images=(
        "longhornio/longhorn-ui"
        "longhornio/longhorn-manager"
        "longhornio/longhorn-engine"
        "longhornio/longhorn-instance-manager"
        "longhornio/longhorn-share-manager"
        "longhornio/backing-image-manager"
    )

    local img escaped_img
    for img in "${lh_images[@]}"; do
        escaped_img="${img//\//\\/}"
        sed -E -i "s|((docker\\.io/)?${escaped_img}):[^ \"]+|\\1:${running_tag}|g" "$yaml_file"
    done
}

# Downloads the uninstall manifest and patches its component image tags.
prepare_uninstall_yaml() {
    local yaml_file
    yaml_file=$(download_yaml "uninstall/uninstall.yaml")
    patch_image_tags "$yaml_file"
    echo "$yaml_file"
}

UNINSTALL_YAML=$(prepare_uninstall_yaml)
echo "Uninstall yaml saved to: ${UNINSTALL_YAML}"

# ─── Confirmation ──────────────────────────────────────────────────────────────

read -p "Are you sure you want to uninstall Longhorn? This action cannot be undone. (y/n) " -n 1 -r
echo
if [[ ! $REPLY =~ ^[Yy]$ ]]; then
    echo "Uninstall aborted."
    exit 1
fi

# ─── Set deleting-confirmation-flag (v1.4+) ────────────────────────────────────

if [[ $VERSION == v1.[4-9]* || $VERSION == v1.1[0-9]* || $VERSION == master ]]; then
    retry_count=0
    max_retries=2
    while true; do
        current_value=$(kubectl --kubeconfig="$KUBECONFIG" -n longhorn-system \
            get setting.longhorn.io/deleting-confirmation-flag \
            -o jsonpath='{.value}' 2>/dev/null || true)

        if [[ "$current_value" == "true" ]]; then
            echo "deleting-confirmation-flag is already true, skipping patch."
            break
        fi

        echo "deleting-confirmation-flag is '${current_value}', patching to true..."
        kubectl --kubeconfig="$KUBECONFIG" -n longhorn-system \
            patch -p '{"value": "true"}' --type=merge \
            setting.longhorn.io/deleting-confirmation-flag

        # Re-read to confirm the patch was actually applied
        current_value=$(kubectl --kubeconfig="$KUBECONFIG" -n longhorn-system \
            get setting.longhorn.io/deleting-confirmation-flag \
            -o jsonpath='{.value}' 2>/dev/null || true)

        if [[ "$current_value" == "true" ]]; then
            echo "Set deleting-confirmation-flag to true."
            break
        fi

        retry_count=$((retry_count + 1))
        if [[ $retry_count -gt $max_retries ]]; then
            echo "Error: Failed to set deleting-confirmation-flag after ${retry_count} retries."
            exit 1
        fi
        echo "Patch not confirmed; retrying in 30 seconds... (attempt ${retry_count}/${max_retries})"
        sleep 30
    done
fi

# ─── Apply uninstall job ───────────────────────────────────────────────────────

kubectl --kubeconfig="$KUBECONFIG" apply -f "$UNINSTALL_YAML"

# The uninstall job lives in different namespaces depending on the version
NAMESPACE="longhorn-system"
[[ $VERSION == v1.3* ]] && NAMESPACE="default"

kubectl --kubeconfig="$KUBECONFIG" \
    wait --for=condition=complete job/longhorn-uninstall \
    -n "$NAMESPACE" --timeout=5m

# ─── Delete remaining resources ────────────────────────────────────────────────
# set +e: kubectl delete returns non-zero when resources are already absent,
# which is expected at this stage and should not abort the script.

set +e
kubectl --kubeconfig="$KUBECONFIG" delete -f "$LONGHORN_URL"
kubectl --kubeconfig="$KUBECONFIG" delete -f "$UNINSTALL_YAML"
set -e

# ─── Wait for namespace removal ────────────────────────────────────────────────

TIMEOUT=180  # seconds
echo "Waiting for longhorn-system namespace to be deleted..."

while kubectl --kubeconfig="$KUBECONFIG" get ns longhorn-system &>/dev/null; do
    sleep 5
    TIMEOUT=$((TIMEOUT - 5))
    if [[ $TIMEOUT -lt 0 ]]; then
        echo "Error: Timeout — longhorn-system namespace still exists."
        exit 1
    fi
done

echo "longhorn-system namespace deleted."
echo "Uninstall completed successfully."

# for crd in $(kubectl get crd -o name | grep longhorn); do kubectl patch $crd -p '{"metadata":{"finalizers":[]}}' --type=merge; done;