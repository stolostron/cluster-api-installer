#!/usr/bin/env bash

set -Eeuo pipefail

readonly SCRIPT_DIR="$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")" && pwd)"
readonly REPO_ROOT="$(cd -- "$SCRIPT_DIR/.." && pwd)"

KIND_CLUSTER_NAME="${KIND_CLUSTER_NAME:-tls-profile-test}"
KIND_CONTEXT="${KIND_CONTEXT:-kind-${KIND_CLUSTER_NAME}}"
MCE_NAMESPACE="${MCE_NAMESPACE:-multicluster-engine}"
ASO_PR="${ASO_PR:-5879}"
ASO_REPOSITORY="${ASO_REPOSITORY:-Azure/azure-service-operator}"
ASO_CHECKOUT_DIR="${ASO_CHECKOUT_DIR:-}"
ASO_BUILD_SCRIPT="${ASO_BUILD_SCRIPT:-}"
ASO_SPEC_REFERENCE="${ASO_SPEC_REFERENCE:-}"
ASO_DEVCONTAINER_CACHE_DIR="${ASO_DEVCONTAINER_CACHE_DIR:-/var/tmp/aso-devcontainer-cache}"
BASE_CIPHER="${BASE_CIPHER:-TLS_ECDHE_RSA_WITH_AES_128_GCM_SHA256}"
DOCKER_CONFIG_JSON="${DOCKER_CONFIG_JSON:-$HOME/.docker/config.json}"
KEEP_ASO_CHECKOUT="${KEEP_ASO_CHECKOUT:-false}"
SKIP_ASO_BUILD="${SKIP_ASO_BUILD:-false}"

readonly FINAL_TLS_VERSION="VersionTLS13"
readonly INITIAL_TLS_VERSION="VersionTLS12"
readonly OPENSSL_INITIAL_CIPHER="ECDHE-RSA-AES128-GCM-SHA256"
readonly ASO_CIPHER="TLS_ECDHE_RSA_WITH_AES_256_GCM_SHA384"
readonly OPENSSL_CHANGED_CIPHER="ECDHE-RSA-AES256-GCM-SHA384"
readonly DEPLOYMENTS=(
    capi-controller-manager
    capz-controller-manager
    azureserviceoperator-controller-manager
)
readonly SERVICES=(
    capi-webhook-service
    capz-webhook-service
    azureserviceoperator-webhook-service
)
PORTS=()

TEMP_DIR=""
ASO_CHECKOUT_CREATED=false
CONFIGMAP_READY=false
ERRORS=0
PORT_FORWARD_PIDS=()

usage() {
    cat <<'EOF'
Build ASO from upstream PR #5879, install the k8s CAPI/CAPZ charts in kind,
and test webhook TLS negotiation and ConfigMap-triggered restarts.

Usage:
  scripts/test-tls-profile-kind.sh

Environment:
  KIND_CLUSTER_NAME       kind cluster name (default: tls-profile-test)
  KIND_CONTEXT            kubectl context (default: kind-$KIND_CLUSTER_NAME)
  MCE_NAMESPACE           workload namespace (default: multicluster-engine)
  ASO_PR                  upstream Azure/azure-service-operator PR (default: 5879)
  ASO_CHECKOUT_DIR        existing checkout at the PR head; otherwise clone in /var/tmp
  ASO_BUILD_SCRIPT        build-aso-controller-in-devcontainer.sh path override
  ASO_SPEC_REFERENCE      local azure-rest-api-specs checkout to reuse for the submodule
  ASO_DEVCONTAINER_CACHE_DIR build cache (default: /var/tmp/aso-devcontainer-cache)
  SKIP_ASO_BUILD         reuse an already-built SHA-tagged local image (default: false)
  ASO_IMAGE              local image tag to use with SKIP_ASO_BUILD=true
  DOCKER_CONFIG_JSON      Docker config containing auths.quay.io
  KEEP_ASO_CHECKOUT       keep an automatically-created checkout (default: false)

The script leaves the kind cluster and installed resources running. All
kubectl and Helm operations target KIND_CONTEXT explicitly.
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

for command in docker gh git helm jq kind kubectl openssl python3 timeout; do
    command -v "$command" >/dev/null 2>&1 || {
        echo "error: required command not found: $command" >&2
        exit 1
    }
done

k() {
    kubectl --context="$KIND_CONTEXT" "$@"
}

cleanup() {
    local result=$?
    trap - EXIT

    if [[ "$CONFIGMAP_READY" == true ]]; then
        echo "Restoring final TLS profile in $MCE_NAMESPACE/ocm-tls-profile"
        apply_profile "$FINAL_TLS_VERSION" "$BASE_CIPHER" || true
    fi

    stop_port_forwards

    if ((result != 0)); then
        echo "Test failed; diagnostics from context $KIND_CONTEXT:" >&2
        k get pods -n "$MCE_NAMESPACE" -o wide >&2 || true
        k get events -n "$MCE_NAMESPACE" --sort-by=.metadata.creationTimestamp >&2 | tail -n 80 || true
        for deployment in "${DEPLOYMENTS[@]}"; do
            k logs -n "$MCE_NAMESPACE" "deploy/$deployment" --tail=100 >&2 || true
        done
    fi

    if [[ "$ASO_CHECKOUT_CREATED" == true && "$KEEP_ASO_CHECKOUT" == true ]]; then
        echo "Kept ASO source checkout: $ASO_CHECKOUT_DIR"
    elif [[ -n "$TEMP_DIR" ]]; then
        rm -rf -- "$TEMP_DIR"
    fi

    exit "$result"
}
trap cleanup EXIT
TEMP_DIR="$(mktemp -d /var/tmp/tls-profile-kind.XXXXXXXX)"

apply_profile() {
    local tls_version=$1
    local cipher_suites=$2
    k create configmap ocm-tls-profile \
        -n "$MCE_NAMESPACE" \
        --from-literal="minTLSVersion=$tls_version" \
        --from-literal="cipherSuites=$cipher_suites" \
        --dry-run=client -o yaml \
        | k apply -f -
}

wait_for_deployments() {
    local deployment
    for deployment in "${DEPLOYMENTS[@]}"; do
        k rollout status "deployment/$deployment" -n "$MCE_NAMESPACE" --timeout=600s
    done
}

active_pod() {
    local deployment=$1
    local selector
    selector="$(k get deployment "$deployment" -n "$MCE_NAMESPACE" -o json \
        | jq -r '.spec.selector.matchLabels | to_entries | map("\(.key)=\(.value)") | join(",")')"
    k get pods -n "$MCE_NAMESPACE" -l "$selector" -o json \
        | jq -r '[.items[]
            | select(.metadata.deletionTimestamp == null)
            | select(.status.phase == "Running")
            | select(any(.status.conditions[]?; .type == "Ready" and .status == "True"))]
            | first | .metadata.name // empty'
}

wait_for_restarts() {
    local -n previous_pods=$1
    local deployment current changed deadline
    deadline=$((SECONDS + 600))
    while ((SECONDS < deadline)); do
        changed=true
        for deployment in "${DEPLOYMENTS[@]}"; do
            current="$(active_pod "$deployment")"
            if [[ -z "$current" || "$current" == "${previous_pods[$deployment]}" ]]; then
                changed=false
                break
            fi
        done
        if [[ "$changed" == true ]]; then
            wait_for_deployments
            for deployment in "${DEPLOYMENTS[@]}"; do
                current="$(active_pod "$deployment")"
                printf '%s restarted: %s -> %s\n' "$deployment" "${previous_pods[$deployment]}" "$current"
            done
            return 0
        fi
        sleep 2
    done
    echo "error: ConfigMap change did not replace all controller pods" >&2
    return 1
}

record_pods() {
    local -n result=$1
    local deployment pod
    for deployment in "${DEPLOYMENTS[@]}"; do
        pod="$(active_pod "$deployment")"
        [[ -n "$pod" ]] || { echo "error: no ready pod for $deployment" >&2; return 1; }
        result[$deployment]="$pod"
    done
}

start_port_forwards() {
    local index service port
    PORTS=()
    for index in "${!SERVICES[@]}"; do
        service="${SERVICES[$index]}"
        port="$(python3 -c 'import socket; s=socket.socket(); s.bind(("127.0.0.1", 0)); print(s.getsockname()[1]); s.close()')"
        PORTS+=("$port")
        k port-forward -n "$MCE_NAMESPACE" "service/$service" "$port:443" \
            >"$TEMP_DIR/$service.port-forward.log" 2>&1 &
        PORT_FORWARD_PIDS+=("$!")
    done

    local attempt
    for port in "${PORTS[@]}"; do
        for attempt in {1..30}; do
            if bash -c "</dev/tcp/127.0.0.1/$port" >/dev/null 2>&1; then
                break
            fi
            sleep 1
        done
        if ! bash -c "</dev/tcp/127.0.0.1/$port" >/dev/null 2>&1; then
            echo "error: port-forward did not open localhost:$port" >&2
            return 1
        fi
    done
}

stop_port_forwards() {
    local pid
    for pid in "${PORT_FORWARD_PIDS[@]}"; do
        kill "$pid" >/dev/null 2>&1 || true
        wait "$pid" >/dev/null 2>&1 || true
    done
    PORT_FORWARD_PIDS=()
}

probe_output() {
    local service=$1
    local port=$2
    local tls_option=$3
    local cipher_option=$4
    local cipher_name=$5
    timeout 10 openssl s_client \
        -connect "127.0.0.1:$port" \
        -servername "$service.$MCE_NAMESPACE.svc" \
        "$tls_option" "$cipher_option" "$cipher_name" -brief </dev/null 2>&1 || true
}

expect_handshake() {
    local label=$1
    local service=$2
    local port=$3
    local tls_option=$4
    local cipher_option=$5
    local cipher_name=$6
    local expected=$7
    local output
    output="$(probe_output "$service" "$port" "$tls_option" "$cipher_option" "$cipher_name")"
    if grep -Fq "$expected" <<<"$output"; then
        printf 'PASS: %s negotiated %s\n' "$label" "$expected"
    else
        printf 'FAIL: %s did not negotiate %s\n%s\n' "$label" "$expected" "$output" >&2
        ERRORS=$((ERRORS + 1))
    fi
}

expect_rejected() {
    local label=$1
    local service=$2
    local port=$3
    local tls_option=$4
    local cipher_option=$5
    local cipher_name=$6
    local output
    output="$(probe_output "$service" "$port" "$tls_option" "$cipher_option" "$cipher_name")"
    if ! grep -Eq 'Protocol version:|Ciphersuite:' <<<"$output"; then
        printf 'PASS: %s was rejected\n' "$label"
    else
        printf 'FAIL: %s unexpectedly negotiated\n%s\n' "$label" "$output" >&2
        ERRORS=$((ERRORS + 1))
    fi
}

echo "Target kind cluster: $KIND_CLUSTER_NAME ($KIND_CONTEXT)"
if ! kind get clusters | grep -Fxq "$KIND_CLUSTER_NAME"; then
    echo "Creating kind cluster $KIND_CLUSTER_NAME"
    kind create cluster --name "$KIND_CLUSTER_NAME" --wait 180s
fi
k cluster-info >/dev/null

if [[ -z "$ASO_BUILD_SCRIPT" ]]; then
    for candidate in \
        "$REPO_ROOT/../build-aso-controller-in-devcontainer.sh" \
        "$REPO_ROOT/../../build-aso-controller-in-devcontainer.sh" \
        "$REPO_ROOT/../../../build-aso-controller-in-devcontainer.sh"; do
        if [[ -x "$candidate" ]]; then
            ASO_BUILD_SCRIPT="$candidate"
            break
        fi
    done
fi
[[ -x "$ASO_BUILD_SCRIPT" ]] || {
    echo "error: cannot find executable build-aso-controller-in-devcontainer.sh; set ASO_BUILD_SCRIPT" >&2
    exit 1
}

ASO_PR_JSON="$(gh api "repos/$ASO_REPOSITORY/pulls/$ASO_PR")"
ASO_PR_STATE="$(jq -r '.state' <<<"$ASO_PR_JSON")"
ASO_PR_HEAD_SHA="$(jq -r '.head.sha' <<<"$ASO_PR_JSON")"
[[ "$ASO_PR_STATE" == open && "$ASO_PR_HEAD_SHA" =~ ^[0-9a-f]{40}$ ]] || {
    echo "error: $ASO_REPOSITORY PR #$ASO_PR is not open or has no valid head SHA" >&2
    exit 1
}
ASO_IMAGE="${ASO_IMAGE:-localhost/aso-pr-${ASO_PR}:${ASO_PR_HEAD_SHA:0:12}}"

if [[ "$SKIP_ASO_BUILD" == true ]]; then
    [[ "$ASO_IMAGE" == *"${ASO_PR_HEAD_SHA:0:12}"* ]] || {
        echo "error: ASO_IMAGE must include current PR head ${ASO_PR_HEAD_SHA:0:12}" >&2
        exit 1
    }
    docker image inspect "$ASO_IMAGE" >/dev/null || {
        echo "error: local ASO image is missing: $ASO_IMAGE" >&2
        exit 1
    }
    echo "Skipping build; reusing local image $ASO_IMAGE"
else
    if [[ -z "$ASO_CHECKOUT_DIR" ]]; then
        ASO_CHECKOUT_DIR="$TEMP_DIR/azure-service-operator"
        ASO_CHECKOUT_CREATED=true
        git clone --filter=blob:none --no-checkout "https://github.com/$ASO_REPOSITORY.git" "$ASO_CHECKOUT_DIR"
        git -C "$ASO_CHECKOUT_DIR" fetch origin "refs/pull/$ASO_PR/head"
        git -C "$ASO_CHECKOUT_DIR" checkout --detach FETCH_HEAD
        if [[ -z "$ASO_SPEC_REFERENCE" ]]; then
            candidate="$(cd -- "$REPO_ROOT/../../../azure-service-operator/v2/specs/azure-rest-api-specs" 2>/dev/null && pwd || true)"
            if [[ -n "$candidate" ]] && git -C "$candidate" rev-parse --git-dir >/dev/null 2>&1; then
                ASO_SPEC_REFERENCE="$candidate"
            fi
        fi
        if [[ -n "$ASO_SPEC_REFERENCE" ]]; then
            echo "Reusing local ASO specs Git objects from $ASO_SPEC_REFERENCE"
            git -C "$ASO_CHECKOUT_DIR" submodule update --init --recursive \
                --reference "$ASO_SPEC_REFERENCE" --dissociate
        else
            echo "No local ASO specs checkout found; fetching the pinned submodule revision"
            git -C "$ASO_CHECKOUT_DIR" submodule update --init --recursive --depth=1
        fi
    else
        checkout_sha="$(git -C "$ASO_CHECKOUT_DIR" rev-parse HEAD)"
        if [[ "$checkout_sha" != "$ASO_PR_HEAD_SHA" ]]; then
            echo "error: ASO_CHECKOUT_DIR is at $checkout_sha, expected PR head $ASO_PR_HEAD_SHA" >&2
            exit 1
        fi
    fi

    echo "Building local image $ASO_IMAGE with $ASO_BUILD_SCRIPT"
    (
        cd -- "$ASO_CHECKOUT_DIR"
        ASO_DEVCONTAINER_CACHE_DIR="$ASO_DEVCONTAINER_CACHE_DIR" \
            "$ASO_BUILD_SCRIPT" --published --controller-image "$ASO_IMAGE"
    )
fi
echo "ASO PR #$ASO_PR head: $ASO_PR_HEAD_SHA"
kind load docker-image --name "$KIND_CLUSTER_NAME" "$ASO_IMAGE"

echo "Installing cert-manager"
k apply -f https://github.com/cert-manager/cert-manager/releases/download/v1.14.5/cert-manager.yaml
for deployment in cert-manager cert-manager-cainjector cert-manager-webhook; do
    k rollout status "deployment/$deployment" -n cert-manager --timeout=300s
done

k create namespace "$MCE_NAMESPACE" --dry-run=client -o yaml | k apply -f -
apply_profile "$INITIAL_TLS_VERSION" "$BASE_CIPHER"
CONFIGMAP_READY=true

if [[ ! -r "$DOCKER_CONFIG_JSON" ]]; then
    echo "error: Docker config not readable: $DOCKER_CONFIG_JSON (needs auths.quay.io)" >&2
    exit 1
fi
jq -e '.auths["quay.io"] | type == "object"' "$DOCKER_CONFIG_JSON" >/dev/null || {
    echo "error: Docker config has no auths.quay.io entry: $DOCKER_CONFIG_JSON" >&2
    exit 1
}
umask 077
jq '{auths: {"quay.io": .auths["quay.io"]}}' "$DOCKER_CONFIG_JSON" >"$TEMP_DIR/quay-docker-config.json"
k create secret generic quay-image-pull-credentials -n "$MCE_NAMESPACE" \
    --from-file=.dockerconfigjson="$TEMP_DIR/quay-docker-config.json" \
    --type=kubernetes.io/dockerconfigjson --dry-run=client -o yaml | k apply -f -

echo "Installing CAPI and CAPZ k8s charts"
helm upgrade --install --kube-context "$KIND_CONTEXT" capi "$REPO_ROOT/charts/cluster-api-k8s" \
    --namespace "$MCE_NAMESPACE" --create-namespace --wait --timeout 10m
echo "Waiting for the CAPI chart's Reloader deployment"
k rollout status deployment/capi-reloader -n "$MCE_NAMESPACE" --timeout=600s
k get deployment capi-reloader -n "$MCE_NAMESPACE" -o json | jq -e '
    .spec.template.spec.serviceAccountName == "capi-reloader" and
    ([.spec.template.spec.containers[] | select(.name == "reloader") | .image] | any(. == "ghcr.io/stakater/reloader:v1.4.25"))
' >/dev/null
helm template --kube-context "$KIND_CONTEXT" capz "$REPO_ROOT/charts/cluster-api-provider-azure-k8s" \
    --include-crds --namespace "$MCE_NAMESPACE" \
    --set "aso.image.url=${ASO_IMAGE%:*}" \
    --set "aso.image.tag=${ASO_IMAGE##*:}" \
    --set manager.image.url=quay.io/acm-d/cluster-api-provider-azure-rhel9 \
    | k apply --server-side --force-conflicts -f -

for service_account in capi-manager capz-manager azureserviceoperator-default; do
    k patch serviceaccount "$service_account" -n "$MCE_NAMESPACE" --type=merge \
        -p='{"imagePullSecrets":[{"name":"quay-image-pull-credentials"}]}'
done
k patch deployment azureserviceoperator-controller-manager -n "$MCE_NAMESPACE" --type=strategic \
    -p='{"spec":{"template":{"spec":{"containers":[{"name":"manager","imagePullPolicy":"IfNotPresent"}]}}}}'
k rollout restart deployment/capi-controller-manager -n "$MCE_NAMESPACE"
k rollout restart deployment/capz-controller-manager -n "$MCE_NAMESPACE"
wait_for_deployments

for deployment in "${DEPLOYMENTS[@]}"; do
    k get deployment "$deployment" -n "$MCE_NAMESPACE" -o json | jq -e '
        .metadata.annotations["configmap.reloader.stakater.com/reload"] == "ocm-tls-profile" and
        ([.spec.template.spec.containers[]? | (.env // [])[]? | select(.name == "TLS_MIN_VERSION") | .valueFrom.configMapKeyRef?]
            | any(.name == "ocm-tls-profile" and .key == "minTLSVersion")) and
        ([.spec.template.spec.containers[]? | (.env // [])[]? | select(.name == "TLS_CIPHER_SUITES") | .valueFrom.configMapKeyRef?]
            | any(.name == "ocm-tls-profile" and .key == "cipherSuites"))
    ' >/dev/null
done
k get deployment azureserviceoperator-controller-manager -n "$MCE_NAMESPACE" -o json \
    | jq -e --arg image "$ASO_IMAGE" '.spec.template.spec.containers[] | select(.name == "manager") | .image == $image' >/dev/null
echo "All deployments reference ocm-tls-profile; ASO uses image built from PR #$ASO_PR."

declare -A old_pods=()
record_pods old_pods
start_port_forwards

echo "Checking configured TLS 1.2 cipher: $BASE_CIPHER"
for index in "${!SERVICES[@]}"; do
    expect_handshake "${SERVICES[$index]} TLS 1.2 allow-list" "${SERVICES[$index]}" "${PORTS[$index]}" \
        -tls1_2 -cipher "$OPENSSL_INITIAL_CIPHER" "Ciphersuite: $OPENSSL_INITIAL_CIPHER"
    expect_rejected "${SERVICES[$index]} unconfigured TLS 1.2 cipher" "${SERVICES[$index]}" "${PORTS[$index]}" \
        -tls1_2 -cipher "$OPENSSL_CHANGED_CIPHER"
done

echo "Changing the ConfigMap cipher suite to $ASO_CIPHER"
record_pods old_pods
apply_profile "$INITIAL_TLS_VERSION" "$ASO_CIPHER"
wait_for_restarts old_pods
stop_port_forwards
start_port_forwards

echo "Checking that the changed cipher suite is active"
for index in "${!SERVICES[@]}"; do
    expect_handshake "${SERVICES[$index]} changed TLS 1.2 cipher" "${SERVICES[$index]}" "${PORTS[$index]}" \
        -tls1_2 -cipher "$OPENSSL_CHANGED_CIPHER" "Ciphersuite: $OPENSSL_CHANGED_CIPHER"
    expect_rejected "${SERVICES[$index]} old TLS 1.2 cipher" "${SERVICES[$index]}" "${PORTS[$index]}" \
        -tls1_2 -cipher "$OPENSSL_INITIAL_CIPHER"
done

echo "Raising minimum TLS to 1.3 and restoring $BASE_CIPHER"
record_pods old_pods
apply_profile "$FINAL_TLS_VERSION" "$BASE_CIPHER"
wait_for_restarts old_pods
stop_port_forwards
start_port_forwards

echo "Checking the TLS 1.3 minimum"
for index in "${!SERVICES[@]}"; do
    expect_handshake "${SERVICES[$index]} TLS 1.3" "${SERVICES[$index]}" "${PORTS[$index]}" \
        -tls1_3 -ciphersuites TLS_AES_128_GCM_SHA256 "Protocol version: TLSv1.3"
    expect_rejected "${SERVICES[$index]} TLS 1.2 after minimum increase" "${SERVICES[$index]}" "${PORTS[$index]}" \
        -tls1_2 -cipher "$OPENSSL_INITIAL_CIPHER"
done

if ((ERRORS)); then
    echo "TLS profile test completed with $ERRORS failed assertions." >&2
    exit 1
fi
echo "TLS profile test passed for CAPI, CAPZ, and ASO (PR #$ASO_PR at $ASO_PR_HEAD_SHA)."
