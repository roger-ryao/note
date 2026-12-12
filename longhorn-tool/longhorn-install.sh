#!/bin/bash
set -eo pipefail

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" &> /dev/null && pwd)"

usage() {
    cat <<EOF
================================================================================
  Longhorn Installation Script (longhorn-install.sh)
================================================================================

Usage:
  ./longhorn-install.sh [<version|yaml_path>] [<kubeconfig path>] [options]

Arguments:
  <version|yaml_path>       Longhorn version, branch, or local manifest YAML file.
                            Examples: 1.13.x, v1.13.x, 1.14.x, master, v1.12.1,
                            longhorn-111x.yaml, ./custom-manifest.yaml.
                            (If run without arguments in terminal, interactive wizard starts)
  [<kubeconfig path>]       Path to Kubernetes config file.
                            (Default precedence: Argument 2 > \$KUBECONFIG > ~/.kube/config)

Options:
  -r, --registry <registry> Custom image registry prefix for air-gap or private mirrors.
                            Automatically updates core components and CSI images.
                            Example: harbor.example.com/longhornio, 192.168.1.100:5000.
                            Can also be set via LH_REGISTRY environment variable.
  --deploy-backupstores     Deploy test backupstores (RustFS S3 & NFS) after Longhorn is ready,
                            and display connection endpoints and secret details.
  -b, --block-disk [<path>] Automatically enable V2 Data Engine and add a block disk to worker nodes.
                            Example: /dev/vdc, /dev/nvme0n1, /dev/xvdh, 0000:06:00.0.
                            (Prompts if path is omitted in terminal)
  --block-disk-key <key>    Disk name identifier in Longhorn node spec (default: block-disk).
  --enable-interrupt-mode   Enable data-engine-interrupt-mode-enabled (Host CPU isolation for V2).
  -h, --help                Show this help message with usage scenarios.

Common Block Disk Reference (Reference across environments, no need to memorize):
  • KVM / Libvirt (e.g. local KVM / QEMU virtual machines):
      /dev/vdc, /dev/vdd, /dev/vdb
  • AWS EC2 Nitro (m5, c5, r5, i3en instances with attached EBS/NVMe):
      /dev/nvme1n1, /dev/nvme2n1, /dev/nvme3n1
  • AWS EC2 Legacy Xen (t2, m4 instances with attached EBS):
      /dev/xvdh, /dev/xvdf, /dev/xvdg
  • GCP (Google Cloud Platform persistent/local disks):
      /dev/sdb, /dev/nvme0n2
  • Bare Metal / SPDK PCIe Passthrough (Native NVMe):
      0000:06:00.0, 0000:00:1f.0
  • Command to query unmounted block disks on a node:
      ssh <node> 'lsblk -d -o NAME,SIZE,TYPE,MOUNTPOINT'

Usage Scenarios:
  1. Interactive Wizard Mode:
     $ ./longhorn-install.sh
     Run directly to step-by-step configure version, kubeconfig, registry, backupstores, and block disk.

  2. Standard Installation:
     $ ./longhorn-install.sh 1.13.x
     $ ./longhorn-install.sh master kubeconfig.yaml

  3. E2E Test Environment with S3 & NFS Backupstores:
     $ ./longhorn-install.sh 1.13.x --deploy-backupstores
     $ ./longhorn-install.sh master --deploy-backupstores kubeconfig.yaml

  4. Longhorn V2 Data Engine / SPDK Testing (V2 Engine + Block Disk):
     $ ./longhorn-install.sh 1.13.x --block-disk /dev/vdc
     $ ./longhorn-install.sh master --deploy-backupstores --block-disk /dev/nvme0n1 --enable-interrupt-mode

  5. Private Harbor / Air-Gap Mirror Testing:
     $ ./longhorn-install.sh 1.13.x --registry harbor.example.com/longhornio
     $ LH_REGISTRY=192.168.1.100:5000 ./longhorn-install.sh master

  6. Apply Local Existing or Custom Manifest YAML:
     $ ./longhorn-install.sh ./longhorn-110x.yaml
     $ ./longhorn-install.sh ./my-manifest.yaml --deploy-backupstores
================================================================================
EOF
}

CUSTOM_REGISTRY="${LH_REGISTRY:-}"
DEPLOY_BACKUPSTORES=false
BLOCK_DISK_PATH=""
BLOCK_DISK_KEY="block-disk"
ENABLE_INTERRUPT_MODE=false
POSITIONAL_ARGS=()

while [[ $# -gt 0 ]]; do
    case "$1" in
        -h|--help)
            usage
            exit 0
            ;;
        -r|--registry)
            if [[ $# -lt 2 || "$2" =~ ^- ]]; then
                echo "Error: --registry requires a value." >&2
                exit 1
            fi
            CUSTOM_REGISTRY="$2"
            shift 2
            ;;
        --registry=*)
            CUSTOM_REGISTRY="${1#*=}"
            shift
            ;;
        --deploy-backupstores|--backupstores)
            DEPLOY_BACKUPSTORES=true
            shift
            ;;
        -b|--block-disk)
            if [[ $# -ge 2 && ! "$2" =~ ^- ]]; then
                BLOCK_DISK_PATH="$2"
                shift 2
            else
                BLOCK_DISK_PATH="prompt"
                shift
            fi
            ;;
        --block-disk=*)
            BLOCK_DISK_PATH="${1#*=}"
            shift
            ;;
        --block-disk-key)
            if [[ $# -lt 2 || "$2" =~ ^- ]]; then
                echo "Error: --block-disk-key requires a value." >&2
                exit 1
            fi
            BLOCK_DISK_KEY="$2"
            shift 2
            ;;
        --block-disk-key=*)
            BLOCK_DISK_KEY="${1#*=}"
            shift
            ;;
        --enable-interrupt-mode)
            ENABLE_INTERRUPT_MODE=true
            shift
            ;;
        *)
            POSITIONAL_ARGS+=("$1")
            shift
            ;;
    esac
done

prompt_for_block_disk() {
    echo "" >&2
    echo "==========================================================" >&2
    echo "  Longhorn V2 Block Disk Selection Menu" >&2
    echo "==========================================================" >&2
    echo "  1) /dev/vdc       [KVM / Libvirt / VM 2nd disk]" >&2
    echo "  2) /dev/vdd       [KVM / Libvirt / VM 3rd disk]" >&2
    echo "  3) /dev/nvme1n1   [AWS EC2 Nitro 2nd NVMe disk]" >&2
    echo "  4) /dev/nvme2n1   [AWS EC2 Nitro 3rd NVMe disk]" >&2
    echo "  5) /dev/xvdh      [AWS EC2 Xen attached EBS disk]" >&2
    echo "  6) /dev/sdb       [GCP / Azure non-root partition disk]" >&2
    echo "  7) 0000:06:00.0   [PCIe Address - SPDK Native Passthrough]" >&2
    echo "  8) Custom path    [Enter manual block device path]" >&2
    echo "----------------------------------------------------------" >&2
    local choice
    read -rp "Select disk option [1-8, default: 1 (/dev/vdc)]: " choice
    choice="${choice:-1}"

    case "$choice" in
        1) echo "/dev/vdc" ;;
        2) echo "/dev/vdd" ;;
        3) echo "/dev/nvme1n1" ;;
        4) echo "/dev/nvme2n1" ;;
        5) echo "/dev/xvdh" ;;
        6) echo "/dev/sdb" ;;
        7) echo "0000:06:00.0" ;;
        8|*)
            local custom_path
            read -rp "Enter block device path (e.g. /dev/vde): " custom_path
            echo "$custom_path"
            ;;
    esac
}

if [[ ${#POSITIONAL_ARGS[@]} -lt 1 ]]; then
    if [[ -t 0 ]]; then
        echo "=========================================================="
        echo "  Longhorn Installation Wizard"
        echo "=========================================================="
        echo ""

        # 1. Version
        echo "Enter Longhorn version, branch, or local manifest YAML path"
        echo "Common options: 1.13.x, 1.14.x, master, v1.12.1 or /path/to/longhorn.yaml"
        read -rp "Longhorn version/path [default: master]: " INPUT_VERSION
        INPUT_VERSION="${INPUT_VERSION:-master}"

        # 2. Kubeconfig
        DEFAULT_KC="${KUBECONFIG:-$HOME/.kube/config}"
        read -rp "Kubeconfig path [default: ${DEFAULT_KC}]: " USER_KC
        KUBECONFIG="${USER_KC:-$DEFAULT_KC}"

        # 3. Custom Registry
        if [[ -z "$CUSTOM_REGISTRY" ]]; then
            read -rp "Use custom private image registry (e.g. Harbor)? [y/N]: " USE_REG
            if [[ "${USE_REG,,}" == "y" ]]; then
                read -rp "Enter registry prefix (e.g. harbor.example.com/longhornio): " CUSTOM_REGISTRY
            fi
        fi

        # 4. Deploy Backupstores
        if [[ "$DEPLOY_BACKUPSTORES" == "false" ]]; then
            read -rp "Deploy test backupstores (RustFS S3 & NFS)? [Y/n]: " ASK_BS
            [[ "${ASK_BS,,}" != "n" ]] && DEPLOY_BACKUPSTORES=true
        fi

        # 5. Block Disk
        if [[ -z "$BLOCK_DISK_PATH" ]]; then
            read -rp "Enable V2 Data Engine and add Block Disk? [y/N]: " ASK_BD
            if [[ "${ASK_BD,,}" == "y" ]]; then
                BLOCK_DISK_PATH=$(prompt_for_block_disk)
                read -rp "Enable Host CPU isolation (data-engine-interrupt-mode-enabled)? [y/N]: " ASK_INTR
                [[ "${ASK_INTR,,}" == "y" ]] && ENABLE_INTERRUPT_MODE=true
            fi
        fi

        echo ""
        echo "----------------- Configuration Preview -----------------"
        echo "  Target version/source: ${INPUT_VERSION}"
        echo "  Kubeconfig           : ${KUBECONFIG}"
        echo "  Image Registry       : ${CUSTOM_REGISTRY:-Docker Hub (Official default)}"
        echo "  Deploy Backupstores  : $([[ "$DEPLOY_BACKUPSTORES" == "true" ]] && echo "Yes (RustFS S3 + NFS)" || echo "No")"
        echo "  V2 Block Disk        : $([[ -n "$BLOCK_DISK_PATH" ]] && echo "Yes (${BLOCK_DISK_PATH})" || echo "Disabled")"
        if [[ "$ENABLE_INTERRUPT_MODE" == "true" ]]; then
            echo "  Host CPU Isolation   : Enabled"
        fi
        echo "---------------------------------------------------------"
        read -rp "Proceed with installation? [Y/n]: " CONFIRM_INSTALL
        if [[ "${CONFIRM_INSTALL,,}" == "n" ]]; then
            echo "Installation aborted."
            exit 0
        fi
        echo ""
    else
        echo "Error: Version or manifest path is required in non-interactive mode." >&2
        usage
        exit 1
    fi
else
    INPUT_VERSION="${POSITIONAL_ARGS[0]}"
    KUBECONFIG="${POSITIONAL_ARGS[1]:-${KUBECONFIG:-$HOME/.kube/config}}"
fi

if [[ "$BLOCK_DISK_PATH" == "prompt" ]]; then
    if [[ -t 0 ]]; then
        BLOCK_DISK_PATH=$(prompt_for_block_disk)
    else
        echo "Error: --block-disk specified without a path in non-interactive shell." >&2
        exit 1
    fi
fi

if [[ ! -f "$KUBECONFIG" ]]; then
    echo "Error: Kubeconfig file not found at: ${KUBECONFIG}" >&2
    exit 1
fi

# ─── Cluster Node Check & Taint Control-Plane ─────────────────────────────────

if ! kubectl --kubeconfig="$KUBECONFIG" get nodes &>/dev/null; then
    echo "Error: Failed to connect to cluster with kubeconfig: ${KUBECONFIG}" >&2
    exit 1
fi

total_nodes=$(kubectl --kubeconfig="$KUBECONFIG" get nodes --no-headers | wc -l)

worker_nodes=$(kubectl --kubeconfig="$KUBECONFIG" get nodes \
    -l '!node-role.kubernetes.io/control-plane,!node-role.kubernetes.io/master' \
    --no-headers 2>/dev/null | wc -l)

if [[ "$worker_nodes" -eq 0 ]]; then
    echo "⚠️  [WARNING] Cluster has no dedicated worker nodes (${total_nodes} node(s) total). Skipping taint on control-plane to allow Longhorn scheduling."
else
    # Find control-plane nodes
    control_nodes=$(kubectl --kubeconfig="$KUBECONFIG" get nodes \
        -l 'node-role.kubernetes.io/control-plane' -o jsonpath='{.items[*].metadata.name}' 2>/dev/null || true)
    if [[ -z "$control_nodes" ]]; then
        control_nodes=$(kubectl --kubeconfig="$KUBECONFIG" get nodes \
            -l 'node-role.kubernetes.io/master' -o jsonpath='{.items[*].metadata.name}' 2>/dev/null || true)
    fi
    if [[ -z "$control_nodes" ]]; then
        control_nodes=$(kubectl --kubeconfig="$KUBECONFIG" get nodes --no-headers 2>/dev/null | awk '$3 ~ /control-?plane|master/ {print $1}')
    fi

    if [[ -n "$control_nodes" ]]; then
        for node in ${control_nodes}; do
            echo "Tainting control-plane node: ${node} with NoSchedule..."
            kubectl --kubeconfig="$KUBECONFIG" taint node "${node}" node-role.kubernetes.io/control-plane:NoSchedule --overwrite 2>/dev/null || true
        done
        echo "Current control-plane node taints:"
        kubectl --kubeconfig="$KUBECONFIG" get nodes ${control_nodes} -o custom-columns=NAME:.metadata.name,TAINTS:.spec.taints 2>/dev/null || true
    else
        echo "No control-plane nodes identified to taint."
    fi
fi
# ─── Preflight & SPDK Check ───────────────────────────────────────────────────

if ! kubectl --kubeconfig="$KUBECONFIG" get namespace longhorn-system &>/dev/null; then
    kubectl --kubeconfig="$KUBECONFIG" create namespace longhorn-system
fi

if command -v longhornctl &>/dev/null; then
    echo "Running longhornctl preflight check with SPDK enabled..."
    if ! longhornctl --kubeconfig="$KUBECONFIG" install preflight --enable-spdk; then
        echo "⚠️  [WARNING] longhornctl preflight check failed with SPDK enabled." >&2
        echo "⚠️  [WARNING] Environment may lack HugePages, UIO/VFIO drivers, or SPDK prerequisites." >&2
        echo "⚠️  [WARNING] Continuing installation as requested, but V2 data engine may not be usable." >&2
    else
        echo "✅ Preflight check passed."
    fi
else
    echo "⚠️  [WARNING] longhornctl not found in PATH; skipping preflight check." >&2
fi

# ─── Locate or Prepare Longhorn Manifest ──────────────────────────────────────

patch_longhorn_images() {
    local yaml_file="$1"
    local target_tag="$2"
    local custom_reg="${3:-}"

    local lh_images=(
        "longhorn-ui"
        "longhorn-manager"
        "longhorn-engine"
        "longhorn-instance-manager"
        "longhorn-share-manager"
        "backing-image-manager"
    )

    if [[ -n "$custom_reg" ]]; then
        local clean_reg="${custom_reg%/}"
        local reg_prefix
        if [[ "$clean_reg" =~ /longhornio$ || "$clean_reg" == "longhornio" ]]; then
            reg_prefix="$clean_reg"
        else
            reg_prefix="${clean_reg}/longhornio"
        fi

        echo "Patching image registry to [${reg_prefix}] and component tag to [${target_tag}] in ${yaml_file}..."

        # 1. Update registry prefix for all longhornio images (including CSI & support-bundle)
        sed -E -i "s|([\"' ])(docker\\.io/)?longhornio/|\\1${reg_prefix}/|g" "$yaml_file"

        # 2. Update component tags if target_tag is provided
        if [[ -n "$target_tag" ]]; then
            local escaped_prefix="${reg_prefix//\//\\/}"
            for img in "${lh_images[@]}"; do
                sed -E -i "s|(${escaped_prefix}/${img}):[^ \"'\n]+|\\1:${target_tag}|g" "$yaml_file"
            done
        fi
    else
        echo "Patching Longhorn component images to tag: ${target_tag} in ${yaml_file}..."
        if [[ -n "$target_tag" ]]; then
            for img in "${lh_images[@]}"; do
                sed -E -i "s|((docker\\.io/)?longhornio/${img}):[^ \"'\n]+|\\1:${target_tag}|g" "$yaml_file"
            done
        fi
    fi
    local url="$1"
    local out="$2"
    if command -v curl &>/dev/null; then
        curl -fsSL "$url" -o "$out"
    elif command -v wget &>/dev/null; then
        wget -q -O "$out" "$url"
    else
        echo "Error: Neither curl nor wget is available to download manifests." >&2
        return 1
    fi
}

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

YAML_TO_APPLY=""

if [[ -f "$INPUT_VERSION" ]]; then
    YAML_TO_APPLY="$INPUT_VERSION"
    echo "Using specified manifest file: ${YAML_TO_APPLY}"
else
    # Normalize version string
    VERSION="$INPUT_VERSION"
    if [[ "$VERSION" != "master" && ! "$VERSION" =~ ^v ]]; then
        NORM_VERSION="v${VERSION}"
    else
        NORM_VERSION="${VERSION}"
    fi

    # Determine target image tag
    if [[ "$NORM_VERSION" =~ ^v[0-9]+\.[0-9]+\.x$ ]]; then
        TARGET_TAG="${NORM_VERSION}-head"
    elif [[ "$NORM_VERSION" == "master" ]]; then
        TARGET_TAG="master-head"
    else
        TARGET_TAG="${NORM_VERSION}"
    fi

    COMPACT_VER=$(echo "$NORM_VERSION" | sed -E 's/^v//; s/\.//g')

    # Look for existing local files in SCRIPT_DIR or current directory
    CANDIDATES=(
        "${SCRIPT_DIR}/longhorn-${COMPACT_VER}.yaml"
        "${SCRIPT_DIR}/longhorn-${NORM_VERSION}.yaml"
        "${SCRIPT_DIR}/longhorn-${TARGET_TAG}.yaml"
        "${SCRIPT_DIR}/longhorn-${VERSION}.yaml"
        "longhorn-${COMPACT_VER}.yaml"
        "longhorn-${NORM_VERSION}.yaml"
        "longhorn-${TARGET_TAG}.yaml"
    )

    for cand in "${CANDIDATES[@]}"; do
        if [[ -f "$cand" ]]; then
            YAML_TO_APPLY="$cand"
            echo "Found matching local manifest: ${YAML_TO_APPLY}"
            break
        fi
    done

    # If no local manifest exists, download and patch dynamically
    if [[ -z "$YAML_TO_APPLY" ]]; then
        echo "No local manifest found for ${INPUT_VERSION}. Downloading and generating manifest..."

        # Determine GitHub branch / ref
        if [[ "$NORM_VERSION" =~ ^(v[0-9]+\.[0-9]+)\.[0-9]+- ]]; then
            # dev build -> base branch
            GITHUB_REF="${BASH_REMATCH[1]}.x"
        elif [[ "$NORM_VERSION" =~ ^v[0-9]+\.[0-9]+\.x$ || "$NORM_VERSION" == "master" ]]; then
            GITHUB_REF="${NORM_VERSION}"
        else
            GITHUB_REF="${NORM_VERSION}"
        fi

        MANIFEST_URL="https://raw.githubusercontent.com/longhorn/longhorn/${GITHUB_REF}/deploy/longhorn.yaml"
        if ! url_exists "$MANIFEST_URL"; then
            if [[ "$NORM_VERSION" =~ \.x$ || "$NORM_VERSION" =~ - || "$NORM_VERSION" == "master" ]]; then
                echo "Notice: Branch ${GITHUB_REF} not found at ${MANIFEST_URL}."
                echo "Falling back to master branch manifest template..."
                GITHUB_REF="master"
                MANIFEST_URL="https://raw.githubusercontent.com/longhorn/longhorn/${GITHUB_REF}/deploy/longhorn.yaml"
            else
                echo "Error: Release tag ${NORM_VERSION} not found on GitHub (${MANIFEST_URL})." >&2
                exit 1
            fi
        fi

        TEMP_MANIFEST=$(mktemp "${TMPDIR:-/tmp}/longhorn-manifest-XXXXXX.yaml")
        echo "Downloading: ${MANIFEST_URL} ..."
        if ! download_file "$MANIFEST_URL" "$TEMP_MANIFEST"; then
            echo "Error: Failed to download manifest from ${MANIFEST_URL}" >&2
            rm -f "$TEMP_MANIFEST"
            exit 1
        fi

        DOWNLOAD_PATH="${SCRIPT_DIR}/longhorn-${COMPACT_VER}.yaml"
        mv "$TEMP_MANIFEST" "$DOWNLOAD_PATH"

        # If version is wildcard/branch/dev or custom registry is set, patch image tags
        if [[ "$NORM_VERSION" =~ \.x$ || "$NORM_VERSION" == "master" || "$NORM_VERSION" =~ - || -n "$CUSTOM_REGISTRY" ]]; then
            patch_longhorn_images "$DOWNLOAD_PATH" "$TARGET_TAG" "$CUSTOM_REGISTRY"
        fi

        YAML_TO_APPLY="$DOWNLOAD_PATH"
        echo "Generated manifest: ${YAML_TO_APPLY}"
    fi
fi

# If a custom registry is requested for a pre-existing manifest file, make a patched copy
if [[ -n "$CUSTOM_REGISTRY" && "$YAML_TO_APPLY" != *"-registry.yaml" && "$YAML_TO_APPLY" != "$DOWNLOAD_PATH" ]]; then
    CUSTOM_YAML_PATH="${SCRIPT_DIR}/longhorn-${COMPACT_VER:-custom}-registry.yaml"
    echo "Applying custom registry [${CUSTOM_REGISTRY}] to copy: ${CUSTOM_YAML_PATH}"
    cp "$YAML_TO_APPLY" "$CUSTOM_YAML_PATH"
    patch_longhorn_images "$CUSTOM_YAML_PATH" "${TARGET_TAG:-}" "$CUSTOM_REGISTRY"
    YAML_TO_APPLY="$CUSTOM_YAML_PATH"
fi
# ─── Apply Manifest ───────────────────────────────────────────────────────────

echo "Applying Longhorn manifest: ${YAML_TO_APPLY} ..."
apply_retries=3
apply_count=0
while true; do
    if kubectl --kubeconfig="$KUBECONFIG" apply -f "$YAML_TO_APPLY"; then
        break
    fi
    apply_count=$((apply_count + 1))
    if [[ $apply_count -ge $apply_retries ]]; then
        echo "Error: Failed to apply Longhorn manifest after ${apply_retries} attempts." >&2
        exit 1
    fi
    echo "⚠️  [WARNING] kubectl apply failed (possible network / HTTP2 connection drop). Retrying in 5s (attempt ${apply_count}/${apply_retries})..."
    sleep 5
done

# ─── Wait for Components ──────────────────────────────────────────────────────

TIMEOUT=300
echo "Waiting for Longhorn components to be ready (timeout: ${TIMEOUT}s)..."
sleep 15

ROLLOUT_SUCCESS=true
if ! kubectl --kubeconfig="$KUBECONFIG" -n longhorn-system rollout status daemonset/longhorn-manager --timeout=${TIMEOUT}s; then
    ROLLOUT_SUCCESS=false
fi

if ! kubectl --kubeconfig="$KUBECONFIG" -n longhorn-system rollout status deployment/longhorn-driver-deployer --timeout=${TIMEOUT}s; then
    ROLLOUT_SUCCESS=false
fi

if [[ "$ROLLOUT_SUCCESS" == "false" ]]; then
    echo "⚠️  [WARNING] Rollout did not complete cleanly within timeout. Checking pod status:"
    kubectl --kubeconfig="$KUBECONFIG" -n longhorn-system get pods -o wide
    exit 1
fi

echo "=========================================================="
echo "✅ All critical Longhorn components are ready!"
echo "=========================================================="

# ─── Deploy Backupstores (Optional) ───────────────────────────────────────────

if [[ "$DEPLOY_BACKUPSTORES" == "true" ]]; then
    echo ""
    echo "==> Deploying backupstores (RustFS S3 & NFS)..."
    RUSTFS_URL="https://raw.githubusercontent.com/longhorn/longhorn-tests/master/manager/integration/deploy/backupstores/rustfs-backupstore.yaml"
    NFS_URL="https://raw.githubusercontent.com/longhorn/longhorn-tests/master/manager/integration/deploy/backupstores/nfs-backupstore.yaml"

    echo "Applying RustFS (S3) backupstore..."
    kubectl --kubeconfig="$KUBECONFIG" apply -f "$RUSTFS_URL"

    echo "Applying NFS backupstore..."
    kubectl --kubeconfig="$KUBECONFIG" apply -f "$NFS_URL"

    echo "Waiting for backupstore deployments to roll out..."
    kubectl --kubeconfig="$KUBECONFIG" -n default rollout status deployment/longhorn-test-rustfs --timeout=90s 2>/dev/null || true
    kubectl --kubeconfig="$KUBECONFIG" -n default rollout status deployment/longhorn-test-nfs --timeout=90s 2>/dev/null || true

    echo ""
    echo "==> Configuring Longhorn BackupTargets..."

    # 1. Set default BackupTarget to RustFS (S3)
    echo "  1) Configuring default BackupTarget -> RustFS (S3)..."
    kubectl --kubeconfig="$KUBECONFIG" -n longhorn-system patch settings.longhorn.io backup-target-credential-secret \
        --type=merge -p '{"value": "rustfs-secret"}' 2>/dev/null || true
    kubectl --kubeconfig="$KUBECONFIG" -n longhorn-system patch settings.longhorn.io backup-target \
        --type=merge -p '{"value": "s3://backupbucket@us-east-1/"}' 2>/dev/null || true

    if kubectl --kubeconfig="$KUBECONFIG" get crd backuptargets.longhorn.io &>/dev/null; then
        # Wait up to 30s for default backuptarget to be created by longhorn-manager
        bt_wait=0
        while ! kubectl --kubeconfig="$KUBECONFIG" -n longhorn-system get backuptarget default &>/dev/null; do
            sleep 2
            bt_wait=$((bt_wait + 2))
            [[ $bt_wait -ge 30 ]] && break
        done

        kubectl --kubeconfig="$KUBECONFIG" -n longhorn-system patch backuptarget default \
            --type=merge -p '{
              "spec": {
                "backupTargetURL": "s3://backupbucket@us-east-1/",
                "credentialSecret": "rustfs-secret",
                "pollInterval": "30s"
              }
            }' 2>/dev/null || true

        # 2. Add extra BackupTarget for NFS
        echo "  2) Adding additional BackupTarget [nfs-backupstore] -> NFS..."
        cat <<EOF | kubectl --kubeconfig="$KUBECONFIG" apply -f -
apiVersion: longhorn.io/v1beta2
kind: BackupTarget
metadata:
  name: nfs-backupstore
  namespace: longhorn-system
spec:
  backupTargetURL: "nfs://longhorn-test-nfs-svc.default:/opt/backupstore"
  credentialSecret: ""
  pollInterval: "30s"
EOF
    fi

    # Verify backup targets status
    echo "Waiting for BackupTargets to sync (5s)..."
    sleep 5
    echo ""
    echo "Current Longhorn BackupTargets:"
    if kubectl --kubeconfig="$KUBECONFIG" get crd backuptargets.longhorn.io &>/dev/null; then
        kubectl --kubeconfig="$KUBECONFIG" -n longhorn-system get backuptargets -o custom-columns=NAME:.metadata.name,URL:.spec.backupTargetURL,CREDENTIAL:.spec.credentialSecret,AVAILABLE:.status.available 2>/dev/null || true
    else
        kubectl --kubeconfig="$KUBECONFIG" -n longhorn-system get settings.longhorn.io backup-target backup-target-credential-secret 2>/dev/null || true
    fi

    echo ""
    echo "✅ Backupstores deployed and configured successfully:"
    echo "   • default (RustFS S3) : s3://backupbucket@us-east-1/ (Secret: rustfs-secret)"
    echo "   • nfs-backupstore (NFS): nfs://longhorn-test-nfs-svc.default:/opt/backupstore"
fi

if [[ -n "$BLOCK_DISK_PATH" ]]; then
    echo ""
    echo "=========================================================="
    echo "==> Setting up Longhorn V2 Data Engine & Block Disk"
    echo "    Disk Path: ${BLOCK_DISK_PATH}"
    echo "    Disk Key : ${BLOCK_DISK_KEY}"
    echo "=========================================================="

    echo "Enabling v2-data-engine setting in Longhorn..."
    kubectl --kubeconfig="$KUBECONFIG" -n longhorn-system patch settings.longhorn.io v2-data-engine \
        --type=merge -p '{"value": "true"}'

    if [[ "$ENABLE_INTERRUPT_MODE" == "true" ]]; then
        echo "Enabling data-engine-interrupt-mode-enabled (v2)..."
        kubectl --kubeconfig="$KUBECONFIG" -n longhorn-system patch settings.longhorn.io data-engine-interrupt-mode-enabled \
            --type=merge -p '{"value": "{\"v2\":\"true\"}"}'
    fi

    echo "Waiting a few seconds for Longhorn node disk controllers to initialize..."
    sleep 5

    echo "Resolving target nodes for block disk..."
    if [[ "$total_nodes" -le 1 ]]; then
        TARGET_NODES=$(kubectl --kubeconfig="$KUBECONFIG" get nodes -o jsonpath='{.items[*].metadata.name}')
    else
        TARGET_NODES=$(kubectl --kubeconfig="$KUBECONFIG" get nodes \
            -l '!node-role.kubernetes.io/control-plane,!node-role.kubernetes.io/master' \
            -o jsonpath='{.items[*].metadata.name}' 2>/dev/null || true)
        if [[ -z "$TARGET_NODES" ]]; then
            TARGET_NODES=$(kubectl --kubeconfig="$KUBECONFIG" get nodes -o jsonpath='{.items[*].metadata.name}')
        fi
    fi

    PATCH_BLOCK_JSON=$(cat <<EOF
{
  "spec": {
    "disks": {
      "${BLOCK_DISK_KEY}": {
        "allowScheduling": true,
        "diskType": "block",
        "path": "${BLOCK_DISK_PATH}"
      }
    }
  }
}
EOF
)

    for node in $TARGET_NODES; do
        echo "Waiting for nodes.longhorn.io [${node}] CR to exist..."
        wait_c=0
        while ! kubectl --kubeconfig="$KUBECONFIG" -n longhorn-system get nodes.longhorn.io "$node" &>/dev/null; do
            sleep 2
            wait_c=$((wait_c + 2))
            if [[ $wait_c -ge 60 ]]; then
                echo "⚠️  [WARNING] Timeout waiting for nodes.longhorn.io ${node}; attempting patch anyway."
                break
            fi
        done

        echo "Patching block disk on node: ${node} ..."
        patch_retries=10
        patch_count=0
        while true; do
            if kubectl --kubeconfig="$KUBECONFIG" -n longhorn-system patch nodes.longhorn.io "$node" \
                --type=merge -p "$PATCH_BLOCK_JSON" 2>/dev/null; then
                echo "    Successfully patched block disk on ${node}."
                break
            fi
            patch_count=$((patch_count + 1))
            if [[ $patch_count -ge $patch_retries ]]; then
                echo "Error: Failed to patch block disk on ${node} after ${patch_retries} attempts." >&2
                kubectl --kubeconfig="$KUBECONFIG" -n longhorn-system patch nodes.longhorn.io "$node" \
                    --type=merge -p "$PATCH_BLOCK_JSON"
                exit 1
            fi
            echo "    Node ${node} disks are syncing; retrying in 3s (attempt ${patch_count}/${patch_retries})..."
            sleep 3
        done
    done

    echo ""
    echo "Block disk configuration completed. Current disks on nodes:"
    for node in $TARGET_NODES; do
        echo "Node: ${node}"
        kubectl --kubeconfig="$KUBECONFIG" -n longhorn-system get nodes.longhorn.io "$node" \
            -o jsonpath='{range .spec.disks.*}{"  • Path: "}{.path}{", Type: "}{.diskType}{", AllowScheduling: "}{.allowScheduling}{"\n"}{end}' 2>/dev/null || true
    done
fi

echo ""
echo "UI Access Hint:"
echo "  kubectl --kubeconfig=\"$KUBECONFIG\" -n longhorn-system port-forward svc/longhorn-frontend 8080:http"
echo "  Open http://localhost:8080"
echo "=========================================================="
