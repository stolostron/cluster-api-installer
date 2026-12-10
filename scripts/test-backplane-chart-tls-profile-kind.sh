#!/usr/bin/env bash

set -Eeuo pipefail

readonly SCRIPT_DIR="$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")" && pwd)"
readonly REPO_ROOT="$(cd -- "$SCRIPT_DIR/.." && pwd)"

KIND_CLUSTER_NAME="${KIND_CLUSTER_NAME:-backplane-tls-profile}"
KUBE_CONTEXT="${KUBE_CONTEXT:-kind-${KIND_CLUSTER_NAME}}"
CREATE_KIND_CLUSTER="${CREATE_KIND_CLUSTER:-true}"
MCE_NAMESPACE="${MCE_NAMESPACE:-multicluster-engine}"
IMAGE_PULL_SECRET_B64="${IMAGE_PULL_SECRET_B64:-}"
DOCKER_CONFIG_JSON="${DOCKER_CONFIG_JSON:-$HOME/.docker/config.json}"
TEMP_DIR_BASE="${TEMP_DIR_BASE:-/var/tmp}"

ASO_IMAGE_URL="${ASO_IMAGE_URL:-quay.io/acm-d/azure-service-operator-rhel9}"
ASO_IMAGE_TAG="${ASO_IMAGE_TAG:-5.1-dev}"
CAPZ_IMAGE_URL="${CAPZ_IMAGE_URL:-quay.io/acm-d/cluster-api-provider-azure-rhel9}"
CAPZ_IMAGE_TAG="${CAPZ_IMAGE_TAG:-5.1-dev}"
CAPA_IMAGE_URL="${CAPA_IMAGE_URL:-quay.io/acm-d/cluster-api-provider-aws-rhel9}"
CAPA_IMAGE_TAG="${CAPA_IMAGE_TAG:-5.1-dev}"

readonly INITIAL_TLS_VERSION="${INITIAL_TLS_VERSION:-VersionTLS12}"
readonly INITIAL_CIPHER_SUITES="${INITIAL_CIPHER_SUITES:-TLS_ECDHE_RSA_WITH_AES_128_GCM_SHA256}"
readonly UPDATED_TLS_VERSION="${UPDATED_TLS_VERSION:-VersionTLS13}"
readonly UPDATED_CIPHER_SUITES="${UPDATED_CIPHER_SUITES:-}"
readonly PROFILE_DEPLOYMENTS=(
    capi-controller-manager
    mce-capi-webhook-config
    capz-controller-manager
    azureserviceoperator-controller-manager
)
readonly ALL_DEPLOYMENTS=(
    capi-controller-manager
    mce-capi-webhook-config
    capz-controller-manager
    azureserviceoperator-controller-manager
    capa-controller-manager
)

TEMP_DIR=""

usage() {
    cat <<'EOF'
Render the unsuffixed OCP CAPI, CAPZ, and CAPA charts, apply the Backplane
namespace/cert-manager transform, then check TLS-profile references and the
controller restarts after an ocm-tls-profile change.

Usage:
  scripts/test-backplane-chart-tls-profile-kind.sh

Environment:
  KIND_CLUSTER_NAME       Kind cluster name (default: backplane-tls-profile)
  KUBE_CONTEXT            kubectl context (default: kind-$KIND_CLUSTER_NAME)
  CREATE_KIND_CLUSTER     create the Kind cluster if missing (default: true)
  MCE_NAMESPACE           target namespace (default: multicluster-engine)
  IMAGE_PULL_SECRET_B64   base64 Docker config JSON; defaults to auths.quay.io
                          from DOCKER_CONFIG_JSON
  DOCKER_CONFIG_JSON      local Docker config path (default: ~/.docker/config.json)
  ASO_IMAGE_URL/TAG       ASO image override (default: ACM 5.1-dev image)
  CAPZ_IMAGE_URL/TAG      CAPZ image override (default: ACM 5.1-dev image)
  CAPA_IMAGE_URL/TAG      CAPA image override (default: ACM 5.1-dev image)
  TEMP_DIR_BASE           temporary files location (default: /var/tmp)

The selected cluster is left running for inspection. Every kubectl operation
uses --context=$KUBE_CONTEXT.
EOF
}

if [[ "${1:-}" == "-h" || "${1:-}" == "--help" ]]; then
    usage
    exit 0
fi
if (($#)); then
    echo "error: unexpected argument: $1" >&2
    usage >&2
    exit 2
fi

for command in helm jq kind kubectl yq; do
    command -v "$command" >/dev/null 2>&1 || {
        echo "error: required command not found: $command" >&2
        exit 1
    }
done

k() {
    kubectl --context="$KUBE_CONTEXT" "$@"
}

cleanup() {
    local result=$?
    trap - EXIT

    if ((result != 0)); then
        echo "Test failed; diagnostics from context $KUBE_CONTEXT:" >&2
        k get pods -n "$MCE_NAMESPACE" -o wide >&2 || true
        k get events -n "$MCE_NAMESPACE" --sort-by=.metadata.creationTimestamp | tail -n 100 >&2 || true
        for deployment in "${ALL_DEPLOYMENTS[@]}" capi-reloader; do
            k logs -n "$MCE_NAMESPACE" "deployment/$deployment" --all-containers --tail=100 >&2 || true
        done
    fi

    if [[ -n "$TEMP_DIR" ]]; then
        rm -rf -- "$TEMP_DIR"
    fi
    exit "$result"
}
trap cleanup EXIT

TEMP_DIR="$(mktemp -d "$TEMP_DIR_BASE/backplane-tls-profile.XXXXXXXX")"

if [[ "$CREATE_KIND_CLUSTER" == true ]] && ! kind get clusters | grep -Fxq "$KIND_CLUSTER_NAME"; then
    echo "Creating Kind cluster $KIND_CLUSTER_NAME"
    kind create cluster --name "$KIND_CLUSTER_NAME" --wait 180s
fi
k cluster-info >/dev/null

echo "Installing cert-manager if needed"
if ! k get deployment cert-manager -n cert-manager >/dev/null 2>&1; then
    k apply -f https://github.com/cert-manager/cert-manager/releases/download/v1.14.5/cert-manager.yaml
fi
for deployment in cert-manager cert-manager-cainjector cert-manager-webhook; do
    k rollout status "deployment/$deployment" -n cert-manager --timeout=300s
done

echo "Creating the shared namespace, TLS profile, and Quay pull secret"
k create namespace "$MCE_NAMESPACE" --dry-run=client -o yaml | k apply -f -
k create configmap ocm-tls-profile -n "$MCE_NAMESPACE" \
    --from-literal="minTLSVersion=$INITIAL_TLS_VERSION" \
    --from-literal="cipherSuites=$INITIAL_CIPHER_SUITES" \
    --dry-run=client -o yaml | k apply -f -

if [[ -n "$IMAGE_PULL_SECRET_B64" ]]; then
    printf '%s' "$IMAGE_PULL_SECRET_B64" | base64 --decode > "$TEMP_DIR/quay-docker-config.json"
    jq -e '.auths | type == "object" and length > 0' "$TEMP_DIR/quay-docker-config.json" >/dev/null
else
    [[ -r "$DOCKER_CONFIG_JSON" ]] || {
        echo "error: provide IMAGE_PULL_SECRET_B64 or a Docker config with auths.quay.io" >&2
        exit 1
    }
    jq -e '.auths["quay.io"] | type == "object"' "$DOCKER_CONFIG_JSON" >/dev/null || {
        echo "error: Docker config has no auths.quay.io entry: $DOCKER_CONFIG_JSON" >&2
        exit 1
    }
    jq '{auths: {"quay.io": .auths["quay.io"]}}' "$DOCKER_CONFIG_JSON" > "$TEMP_DIR/quay-docker-config.json"
fi
k create secret generic quay-image-pull-credentials -n "$MCE_NAMESPACE" \
    --from-file=.dockerconfigjson="$TEMP_DIR/quay-docker-config.json" \
    --type=kubernetes.io/dockerconfigjson \
    --dry-run=client -o yaml | k apply -f -

echo "Linting and rendering the unsuffixed charts"
helm lint "$REPO_ROOT/charts/cluster-api" \
    "$REPO_ROOT/charts/cluster-api-provider-azure" \
    "$REPO_ROOT/charts/cluster-api-provider-aws"

MANIFESTS="$TEMP_DIR/backplane-chart-resources.yaml"
helm template capi "$REPO_ROOT/charts/cluster-api" \
    --include-crds --namespace "$MCE_NAMESPACE" > "$MANIFESTS"
helm template capz "$REPO_ROOT/charts/cluster-api-provider-azure" \
    --include-crds --namespace "$MCE_NAMESPACE" \
    --set "aso.image.url=$ASO_IMAGE_URL" \
    --set "aso.image.tag=$ASO_IMAGE_TAG" \
    --set "manager.image.url=$CAPZ_IMAGE_URL" \
    --set "manager.image.tag=$CAPZ_IMAGE_TAG" >> "$MANIFESTS"
helm template capa "$REPO_ROOT/charts/cluster-api-provider-aws" \
    --include-crds --namespace "$MCE_NAMESPACE" \
    --set "manager.image.url=$CAPA_IMAGE_URL" \
    --set "manager.image.tag=$CAPA_IMAGE_TAG" >> "$MANIFESTS"
cat "$REPO_ROOT/scripts/testdata/tls-profile-certificates.yaml" >> "$MANIFESTS"
MCE_NAMESPACE="$MCE_NAMESPACE" "$SCRIPT_DIR/transform-backplane-chart-for-kind.sh" "$MANIFESTS"

echo "Applying transformed CAPI, CAPZ, and CAPA resources to $KUBE_CONTEXT"
k apply --server-side --force-conflicts -f "$MANIFESTS"
for deployment in "${ALL_DEPLOYMENTS[@]}"; do
    k patch deployment "$deployment" -n "$MCE_NAMESPACE" --type=merge \
        -p='{"spec":{"template":{"spec":{"imagePullSecrets":[{"name":"quay-image-pull-credentials"}]}}}}'
done
for deployment in "${ALL_DEPLOYMENTS[@]}" capi-reloader; do
    k rollout status "deployment/$deployment" -n "$MCE_NAMESPACE" --timeout=600s
done

echo "Verifying TLS-profile consumers and the deployed Reloader"
for deployment in "${PROFILE_DEPLOYMENTS[@]}"; do
    k get deployment "$deployment" -n "$MCE_NAMESPACE" -o json | jq -e '
        .metadata.annotations["configmap.reloader.stakater.com/reload"] == "ocm-tls-profile" and
        ([.spec.template.spec.containers[].env[]? | select(.name == "TLS_MIN_VERSION") | .valueFrom.configMapKeyRef] | any(.name == "ocm-tls-profile" and .key == "minTLSVersion")) and
        ([.spec.template.spec.containers[].env[]? | select(.name == "TLS_CIPHER_SUITES") | .valueFrom.configMapKeyRef] | any(.name == "ocm-tls-profile" and .key == "cipherSuites"))
    ' >/dev/null
done
k get deployment capi-reloader -n "$MCE_NAMESPACE" -o json | jq -e '
    .spec.template.spec.serviceAccountName == "capi-reloader" and
    ([.spec.template.spec.containers[] | select(.name == "reloader") | .image] | any(. == "ghcr.io/stakater/reloader:v1.4.25")) and
    ([.spec.template.spec.containers[] | select(.name == "reloader") | .args[]] | index("--reload-on-create=true") != null) and
    ([.spec.template.spec.containers[] | select(.name == "reloader") | .args[]] | index("--sync-after-restart=true") != null)
' >/dev/null
k get deployment capa-controller-manager -n "$MCE_NAMESPACE" >/dev/null

declare -A previous_pods=()
for deployment in "${PROFILE_DEPLOYMENTS[@]}"; do
    previous_pods[$deployment]=$(k get pods -n "$MCE_NAMESPACE" -l "$(k get deployment "$deployment" -n "$MCE_NAMESPACE" -o json | jq -r '.spec.selector.matchLabels | to_entries | map("\(.key)=\(.value)") | join(",")')" -o json \
        | jq -r '[.items[] | select(.metadata.deletionTimestamp == null) | select(.status.phase == "Running") | select(any(.status.conditions[]?; .type == "Ready" and .status == "True"))] | first | .metadata.uid // empty')
    [[ -n "${previous_pods[$deployment]}" ]] || {
        echo "error: no ready pod found for $deployment" >&2
        exit 1
    }
done

echo "Changing ocm-tls-profile to minTLSVersion=$UPDATED_TLS_VERSION and cipherSuites='$UPDATED_CIPHER_SUITES'"
k create configmap ocm-tls-profile -n "$MCE_NAMESPACE" \
    --from-literal="minTLSVersion=$UPDATED_TLS_VERSION" \
    --from-literal="cipherSuites=$UPDATED_CIPHER_SUITES" \
    --dry-run=client -o yaml | k apply -f -

deadline=$((SECONDS + 600))
while ((SECONDS < deadline)); do
    all_restarted=true
    for deployment in "${PROFILE_DEPLOYMENTS[@]}"; do
        selector=$(k get deployment "$deployment" -n "$MCE_NAMESPACE" -o json \
            | jq -r '.spec.selector.matchLabels | to_entries | map("\(.key)=\(.value)") | join(",")')
        current_uid=$(k get pods -n "$MCE_NAMESPACE" -l "$selector" -o json \
            | jq -r '[.items[] | select(.metadata.deletionTimestamp == null) | select(.status.phase == "Running") | select(any(.status.conditions[]?; .type == "Ready" and .status == "True"))] | first | .metadata.uid // empty')
        if [[ -z "$current_uid" || "$current_uid" == "${previous_pods[$deployment]}" ]]; then
            all_restarted=false
            break
        fi
    done
    if [[ "$all_restarted" == true ]]; then
        break
    fi
    sleep 2
done
[[ "$all_restarted" == true ]] || {
    echo "error: TLS consumers did not all restart after the ConfigMap change" >&2
    exit 1
}
for deployment in "${PROFILE_DEPLOYMENTS[@]}"; do
    k rollout status "deployment/$deployment" -n "$MCE_NAMESPACE" --timeout=600s
    echo "$deployment restarted after ocm-tls-profile changed"
done
k get configmap ocm-tls-profile -n "$MCE_NAMESPACE" -o json | jq -e \
    --arg version "$UPDATED_TLS_VERSION" --arg ciphers "$UPDATED_CIPHER_SUITES" \
    '.data.minTLSVersion == $version and .data.cipherSuites == $ciphers' >/dev/null
k rollout status deployment/capa-controller-manager -n "$MCE_NAMESPACE" --timeout=600s

echo "PASS: transformed unsuffixed CAPI, CAPZ, and CAPA charts deployed; CAPI, MCE labeling webhook, CAPZ, and ASO restarted after the TLS profile change."
