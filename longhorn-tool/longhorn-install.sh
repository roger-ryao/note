#!/bin/bash

VERSION=$1

if [[ $# -lt 1 ]]; then
    echo "Please provide the version and kubeconfig path arguments."
    echo "Usage: ./longhorn-install.sh <version> [<kubeconfig path>]"
    echo "Examples:"
    echo "  ./longhorn-install.sh v1.9.1"
    echo "  ./longhorn-install.sh v1.9.1 kubeconfig.yaml"
    exit 1
fi

if [[ $# -ne 2 ]]; then
    echo "KUBECONFIG=~/.kube/config"
    KUBECONFIG=~/.kube/config # Set the default kubeconfig path
else
    echo "KUBECONFIG=$2"
    KUBECONFIG=$2 # Use the provided kubeconfig path
fi

control_nodes=$(kubectl --kubeconfig="$KUBECONFIG" get node | awk '$3 ~ /control-?plane/ {print $1}')

for node in ${control_nodes}; do
  kubectl --kubeconfig="$KUBECONFIG" taint node ${node} node-role.kubernetes.io/control-plane:NoSchedule
done

echo "Tainted control-plane nodes:"
kubectl --kubeconfig="$KUBECONFIG" get node --show-labels | grep node-role.kubernetes.io/master=true

kubectl --kubeconfig="$KUBECONFIG" create namespace longhorn-system
longhornctl --kubeconfig="$KUBECONFIG" install preflight --enable-spdk

if [[ $VERSION == v1.8.x ]]; then
    kubectl --kubeconfig="$KUBECONFIG" apply -f longhorn-18x.yaml
elif [[ $VERSION == v1.9.x ]]; then
    kubectl --kubeconfig="$KUBECONFIG" apply -f longhorn-19x.yaml
elif [[ $VERSION == v1.10.x ]]; then
    kubectl --kubeconfig="$KUBECONFIG" apply -f longhorn-110x.yaml
elif [[ $VERSION == v1.11.x ]]; then
    kubectl --kubeconfig="$KUBECONFIG" apply -f longhorn-111x.yaml
elif [[ $VERSION == v1.12.x ]]; then
    kubectl --kubeconfig="$KUBECONFIG" apply -f longhorn-112x.yaml
elif [[ $VERSION == v1.13.x ]]; then
    kubectl --kubeconfig="$KUBECONFIG" apply -f longhorn-113x.yaml
else
    kubectl --kubeconfig="$KUBECONFIG" apply -f https://raw.githubusercontent.com/longhorn/longhorn/${VERSION}/deploy/longhorn.yaml
fi

# Check if all Longhorn components are ready
sleep 30
TIMEOUT=180 # Set the timeout to 3 minutes
echo "Waiting for Longhorn components to be ready..."
if ! kubectl --kubeconfig="$KUBECONFIG" wait --for=condition=ready pod --all -n longhorn-system --timeout=${TIMEOUT}s &> /dev/null
then
    echo "Not all Longhorn components are ready after ${TIMEOUT} seconds."
    exit 1
fi

echo "All Longhorn components are ready."


