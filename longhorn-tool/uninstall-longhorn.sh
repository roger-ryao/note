#!/bin/bash
set -e

# ─── Usage ─────────────────────────────────────────────────────────────────────

usage() {
    cat <<EOF
================================================================================
  Longhorn Uninstallation Script (uninstall-longhorn.sh)
================================================================================

Usage:
  ./uninstall-longhorn.sh <version> [<kubeconfig path>] [options]

Arguments:
  <version>             Longhorn version (e.g. 1.13.x, v1.13.x, master, v1.11.1).
  [<kubeconfig path>]   Path to Kubernetes config file (Default precedence: Argument 2 > \$KUBECONFIG > ~/.kube/config).

Options:
  --skip-clean-images   Skip node image cleanup (by default all longhornio/* images are removed).
  --force               Force cleanup: automatically removes Longhorn CRD finalizers if namespace is stuck.
  -y, --yes             Skip confirmation prompts (suitable for CI or automated scripts).
  --skip-pvc-check      Skip scanning for remaining Longhorn PVCs and Volume CRs.
  -h, --help            Show this help message.

Usage Scenarios:
  1. Standard Uninstallation (cleans Longhorn node images by default):
     $ ./uninstall-longhorn.sh 1.13.x
     $ ./uninstall-longhorn.sh master kubeconfig.yaml

  2. Automated Uninstallation + Node Image Cleanup (no prompts):
     $ ./uninstall-longhorn.sh 1.13.x -y

  3. Force Uninstallation (auto-clean stuck finalizers):
     $ ./uninstall-longhorn.sh 1.13.x --force -y

  4. Uninstall Longhorn components only, preserving node image cache:
     $ ./uninstall-longhorn.sh 1.13.x --skip-clean-images
================================================================================
EOF
}
FORCE_CLEANUP=false
ASSUME_YES=false
SKIP_PVC_CHECK=false
CLEAN_IMAGES=true
POSITIONAL_ARGS=()

for arg in "$@"; do
    case "$arg" in
        -h|--help)
            usage
            exit 0
            ;;
        -c|--clean-images)
            CLEAN_IMAGES=true
            ;;
        --force)
            FORCE_CLEANUP=true
            ;;
        --skip-clean-images)
            CLEAN_IMAGES=false
            ;;
        -y|--yes)
            ASSUME_YES=true
            ;;
        --skip-pvc-check)
            SKIP_PVC_CHECK=true
            ;;
        *)
            POSITIONAL_ARGS+=("$arg")
            ;;
    esac
done
if [[ ${#POSITIONAL_ARGS[@]} -lt 1 ]]; then
    echo "Error: Longhorn version argument is required." >&2
    usage
    exit 1
fi

VERSION="${POSITIONAL_ARGS[0]}"
KUBECONFIG="${POSITIONAL_ARGS[1]:-${KUBECONFIG:-$HOME/.kube/config}}"

if [[ "$VERSION" != "master" && ! "$VERSION" =~ ^v ]]; then
    VERSION="v${VERSION}"
fi

if [[ ! -f "$KUBECONFIG" ]]; then
    echo "Error: Kubeconfig file not found at: ${KUBECONFIG}" >&2
    exit 1
fi

if ! kubectl --kubeconfig="$KUBECONFIG" get nodes &>/dev/null; then
    echo "Error: Failed to connect to cluster with kubeconfig: ${KUBECONFIG}" >&2
    exit 1
fi
echo "Using KUBECONFIG: ${KUBECONFIG}"
# ─── Leftover PVC & Volume Check ──────────────────────────────────────────────

check_leftover_pvcs() {
    echo "Checking for remaining Longhorn volumes & PVCs..."

    # 1. Check Longhorn Volume Custom Resources (if CRD exists)
    local lh_crs=""
    if kubectl --kubeconfig="$KUBECONFIG" get crd volumes.longhorn.io &>/dev/null; then
        lh_crs=$(kubectl --kubeconfig="$KUBECONFIG" -n longhorn-system get volumes.longhorn.io --no-headers 2>/dev/null || true)
    fi

    # 2. Check StorageClasses provisioned by driver.longhorn.io
    local lh_scs
    lh_scs=$(kubectl --kubeconfig="$KUBECONFIG" get sc -o jsonpath='{range .items[?(@.provisioner=="driver.longhorn.io")]}{.metadata.name}{" "}{end}' 2>/dev/null || true)
    [[ -z "$lh_scs" ]] && lh_scs="longhorn"

    # 3. Check PVCs in all namespaces
    local matching_pvcs=""
    local all_pvcs
    all_pvcs=$(kubectl --kubeconfig="$KUBECONFIG" get pvc -A -o jsonpath='{range .items[*]}{.metadata.namespace}{"\t"}{.metadata.name}{"\t"}{.spec.storageClassName}{"\t"}{.status.phase}{"\t"}{.spec.volumeName}{"\n"}{end}' 2>/dev/null || true)

    if [[ -n "$all_pvcs" ]]; then
        while IFS=$'\t' read -r ns name sc phase vol; do
            [[ -z "$ns" ]] && continue
            for target_sc in $lh_scs; do
                if [[ "$sc" == "$target_sc" ]]; then
                    matching_pvcs="${matching_pvcs}$(printf "%-16s %-25s %-15s %-10s %s\n" "$ns" "$name" "$sc" "$phase" "$vol")"$'\n'
                    break
                fi
            done
        done <<< "$all_pvcs"
    fi

    if [[ -n "$matching_pvcs" || -n "$lh_crs" ]]; then
        echo "=========================================================="
        echo "⚠️  [WARNING] Remaining Longhorn PVC(s) or Volume(s) detected!"
        echo "=========================================================="
        if [[ -n "$matching_pvcs" ]]; then
            echo "Remaining Kubernetes PVCs:"
            printf "%-16s %-25s %-15s %-10s %s\n" "NAMESPACE" "NAME" "STORAGECLASS" "STATUS" "PV_NAME"
            echo -n "$matching_pvcs"
            echo ""
        fi
        if [[ -n "$lh_crs" ]]; then
            local cr_count
            cr_count=$(echo "$lh_crs" | grep -c . || true)
            echo "Remaining Longhorn Volume CRs in longhorn-system (${cr_count} volume(s)): "
            echo "$lh_crs" | awk '{printf "  • %-30s (state: %s, robust: %s)\n", $1, $2, $3}'
            echo ""
        fi
        echo "⚠️  Deleting Longhorn while volumes still exist will orphan these volumes"
        echo "    and may cause workloads or namespaces to be stuck indefinitely."
        echo "=========================================================="

        if [[ "$ASSUME_YES" == "false" && "$FORCE_CLEANUP" == "false" ]]; then
            read -p "Active volumes detected. Do you really wish to proceed with uninstall? (y/n) " -n 1 -r
            echo
            if [[ ! $REPLY =~ ^[Yy]$ ]]; then
                echo "Uninstall aborted by user."
                exit 1
            fi
        fi
    else
        echo "✅ No leftover Longhorn volumes or PVCs detected."
    fi
}

if [[ "$SKIP_PVC_CHECK" == "false" ]]; then
    check_leftover_pvcs
fi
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

url_exists() {
    local url="$1"
    if command -v curl &>/dev/null; then
        curl -fsI "$url" &>/dev/null
    elif command -v wget &>/dev/null; then
        wget --spider -q "$url"
    else
        return 1
    fi
}

MANIFEST_BASE_URL="https://raw.githubusercontent.com/longhorn/longhorn/${GITHUB_REF}"
if ! url_exists "${MANIFEST_BASE_URL}/deploy/longhorn.yaml"; then
    echo "Notice: Branch/Tag ${GITHUB_REF} not found on GitHub, falling back to master branch..."
    GITHUB_REF="master"
    MANIFEST_BASE_URL="https://raw.githubusercontent.com/longhorn/longhorn/${GITHUB_REF}"
fi

LONGHORN_BASE_URL="${MANIFEST_BASE_URL}"
LONGHORN_URL="${LONGHORN_BASE_URL}/deploy/longhorn.yaml"
# ─── Uninstall manifest: download + patch ──────────────────────────────────────
# uninstall/uninstall.yaml is downloaded and has component image tags patched to
# match what is running in the cluster (handles custom/hotfix tags).
# deploy/longhorn.yaml is applied directly via URL without modification.

TEMP_DIR=$(mktemp -d "${TMPDIR:-/tmp}/longhorn-uninstall-XXXXXX")
trap 'rm -rf "$TEMP_DIR"' EXIT

download_yaml() {
    local github_path="$1"
    local url="${LONGHORN_BASE_URL}/${github_path}"
    local out_file="${TEMP_DIR}/$(basename "$github_path")"

    echo "Downloading ${url} ..." >&2
    if command -v curl &>/dev/null; then
        if ! curl -fsSL "$url" -o "$out_file"; then
            echo "Error: Failed to download ${url}" >&2
            return 1
        fi
    elif command -v wget &>/dev/null; then
        if ! wget -q -O "$out_file" "$url"; then
            echo "Error: Failed to download ${url}" >&2
            return 1
        fi
    else
        echo "Error: Neither curl nor wget is available." >&2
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
    yaml_file=$(download_yaml "uninstall/uninstall.yaml") || return 1
    [[ -n "$yaml_file" && -f "$yaml_file" ]] || return 1
    patch_image_tags "$yaml_file"
    echo "$yaml_file"
}

UNINSTALL_YAML=$(prepare_uninstall_yaml) || {
    echo "Error: Failed to prepare uninstall manifest from GitHub." >&2
    exit 1
}
[[ -n "$UNINSTALL_YAML" && -f "$UNINSTALL_YAML" ]] || {
    echo "Error: Uninstall manifest file is invalid or empty." >&2
    exit 1
}
echo "Uninstall yaml saved to: ${UNINSTALL_YAML}"

if [[ "$ASSUME_YES" == "false" ]]; then
    read -p "Are you sure you want to uninstall Longhorn (${VERSION})? This action cannot be undone. (y/n) " -n 1 -r
    echo
    if [[ ! $REPLY =~ ^[Yy]$ ]]; then
        echo "Uninstall aborted."
        exit 1
    fi
fi

# ─── Set deleting-confirmation-flag (v1.4+) ────────────────────────────────────

if [[ $VERSION =~ ^v(1\.([4-9]|[1-9][0-9]+)|[2-9]\.) || $VERSION == "master" ]]; then
    if kubectl --kubeconfig="$KUBECONFIG" get crd settings.longhorn.io &>/dev/null; then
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
                setting.longhorn.io/deleting-confirmation-flag 2>/dev/null || true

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
                echo "Warning: Could not confirm deleting-confirmation-flag. Continuing uninstallation..." >&2
                break
            fi
            echo "Patch not confirmed; retrying in 5 seconds... (attempt ${retry_count}/${max_retries})"
            sleep 5
        done
    else
        echo "Notice: CRD settings.longhorn.io not found in cluster; skipping deleting-confirmation-flag."
    fi
fi

# ─── Apply uninstall job ───────────────────────────────────────────────────────

NAMESPACE="longhorn-system"
[[ $VERSION == v1.3* ]] && NAMESPACE="default"

if kubectl --kubeconfig="$KUBECONFIG" get ns "$NAMESPACE" &>/dev/null; then
    echo "Applying uninstall job in ${NAMESPACE}..."
    kubectl --kubeconfig="$KUBECONFIG" apply -f "$UNINSTALL_YAML"

    echo "Waiting for uninstall job to complete..."
    kubectl --kubeconfig="$KUBECONFIG" \
        wait --for=condition=complete job/longhorn-uninstall \
        -n "$NAMESPACE" --timeout=5m || true
else
    echo "Notice: Namespace ${NAMESPACE} does not exist; skipping uninstall job."
fi

# ─── Delete remaining resources ────────────────────────────────────────────────
# set +e: kubectl delete returns non-zero when resources are already absent,
# which is expected at this stage and should not abort the script.

set +e
kubectl --kubeconfig="$KUBECONFIG" delete -f "$LONGHORN_URL"
kubectl --kubeconfig="$KUBECONFIG" delete -f "$UNINSTALL_YAML"
set -e

# ─── Wait for namespace removal ────────────────────────────────────────────────
TIMEOUT=180  # seconds
if kubectl --kubeconfig="$KUBECONFIG" get ns longhorn-system &>/dev/null; then
    echo "Waiting for longhorn-system namespace to be deleted..."
fi

cleanup_stuck_finalizers() {
    echo "Removing finalizers from Longhorn CRDs to allow clean removal..."
    for crd in $(kubectl --kubeconfig="$KUBECONFIG" get crd -o name 2>/dev/null | grep longhorn || true); do
        echo "Stripping finalizer on ${crd}..."
        kubectl --kubeconfig="$KUBECONFIG" patch "$crd" -p '{"metadata":{"finalizers":[]}}' --type=merge 2>/dev/null || true
    done
}

while kubectl --kubeconfig="$KUBECONFIG" get ns longhorn-system &>/dev/null; do
    sleep 5
    TIMEOUT=$((TIMEOUT - 5))
    if [[ $TIMEOUT -le 0 ]]; then
        echo "⚠️  [WARNING] Timeout: longhorn-system namespace still exists (likely stuck in Terminating)." >&2
        echo "Diagnosing remaining resources in longhorn-system..."
        kubectl --kubeconfig="$KUBECONFIG" get all -n longhorn-system 2>/dev/null || true

        if [[ "$FORCE_CLEANUP" == "true" ]]; then
            echo "--force specified: executing finalizer cleanup..."
            cleanup_stuck_finalizers
            local post_force_wait=30
            while kubectl --kubeconfig="$KUBECONFIG" get ns longhorn-system &>/dev/null; do
                sleep 5
                post_force_wait=$((post_force_wait - 5))
                if [[ $post_force_wait -le 0 ]]; then
                    echo "Error: longhorn-system namespace could not be deleted even after stripping finalizers." >&2
                    exit 1
                fi
            done
            break
        else
            echo "Hint: If namespace is stuck due to CRD finalizers, re-run with --force to remove them:" >&2
            echo "  $0 ${VERSION} \"${KUBECONFIG}\" --force" >&2
            exit 1
        fi
    fi
done
echo "longhorn-system namespace deleted."
echo "Uninstall completed successfully."
# ─── Clean Node Images (Optional) ─────────────────────────────────────────────

clean_node_images() {
    local nodes
    nodes=($(kubectl --kubeconfig="$KUBECONFIG" get nodes -o jsonpath='{.items[*].metadata.name}'))
    echo "Target nodes for image cleanup (${#nodes[@]}): ${nodes[*]}"

    for node in "${nodes[@]}"; do
        echo ""
        echo ">>> [Node: ${node}] Scanning and deleting Longhorn images..."
        local pod_name="crictl-cleaner-$(head /dev/urandom | tr -dc a-z0-9 | head -c 6)"
        cat <<EOF | kubectl --kubeconfig="$KUBECONFIG" apply -f - >/dev/null 2>&1
apiVersion: v1
kind: Pod
metadata:
  name: ${pod_name}
  namespace: default
spec:
  nodeName: ${node}
  hostPID: true
  restartPolicy: Never
  tolerations:
  - operator: Exists
  containers:
  - name: exec
    image: alpine:latest
    volumeMounts:
    - name: host-root
      mountPath: /rootfs
    command:
    - nsenter
    - -t
    - "1"
    - -m
    - -u
    - -i
    - -n
    - --
    - sh
    - -c
    - |
      if command -v k3s >/dev/null 2>&1; then
          CRI="k3s crictl"
      elif [ -f /var/lib/rancher/k3s/agent/etc/crictl.yaml ]; then
          CRI="crictl --config /var/lib/rancher/k3s/agent/etc/crictl.yaml"
      elif [ -S /run/k3s/containerd/containerd.sock ]; then
          CRI="crictl --runtime-endpoint unix:///run/k3s/containerd/containerd.sock"
      else
          CRI="crictl"
      fi
      echo "Runtime CLI: \${CRI}"
      imgs=\$(\${CRI} images | grep -E 'longhornio/' | awk '{if (\$2 == "<none>") print \$3; else print \$1":"\$2}' || true)
      if [ -n "\${imgs}" ]; then
          echo "Found Longhorn images to delete:"
          for img in \${imgs}; do
              echo "  Deleting: \${img}"
              \${CRI} rmi "\${img}" 2>/dev/null || true
          done
      else
          echo "No Longhorn images found on node."
      fi
      echo "Pruning dangling images..."
      \${CRI} rmi --prune || true
      echo "Post-cleanup check:"
      remaining=\$(\${CRI} images | grep -E 'longhornio/' || true)
      if [ -z "\${remaining}" ]; then
          echo "Status: 0 Longhorn images remaining (Cleaned)."
      else
          echo "Warning: Remaining Longhorn images on node:"
          echo "\${remaining}"
      fi
    securityContext:
      privileged: true
  volumes:
  - name: host-root
    hostPath:
      path: /
EOF
        for _ in {1..40}; do
            local phase
            phase=$(kubectl --kubeconfig="$KUBECONFIG" -n default get pod "${pod_name}" -o jsonpath='{.status.phase}' 2>/dev/null || echo "Unknown")
            [[ "$phase" == "Succeeded" || "$phase" == "Failed" ]] && break
            sleep 1
        done
        kubectl --kubeconfig="$KUBECONFIG" -n default logs "${pod_name}" 2>/dev/null || true
        kubectl --kubeconfig="$KUBECONFIG" -n default delete pod "${pod_name}" --now >/dev/null 2>&1 || true
    done
}

if [[ "$CLEAN_IMAGES" == "true" ]]; then
    echo ""
    echo "=========================================================="
    echo "==> Cleaning Longhorn images from nodes..."
    echo "=========================================================="
    clean_node_images
    echo ""
    echo "✅ Image cleanup completed on all nodes."
fi