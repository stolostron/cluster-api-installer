#!/bin/bash
# Hermetic tests for scripts/check-aso-crds.sh, its use in scripts/deploy-charts.sh
# and the DiagnosticSetting CRD shipped in the Azure kind chart. kubectl and helm
# are replaced by stubs on PATH, so no cluster, network access or credentials
# are needed. The chart CRD tests evaluate the check's JSONPath with the real
# kubectl offline (kubectl label --local) and are skipped if kubectl is absent.
#
# Usage: ./scripts/test-check-aso-crds.sh   (or: make test-scripts)
set -o nounset
set -o pipefail

SCRIPT_DIR=$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)
REPO_ROOT=$(dirname "$SCRIPT_DIR")
CHECK="$SCRIPT_DIR/check-aso-crds.sh"
CRD="diagnosticsettings.insights.azure.com"
VERSION="v1api20210501preview"
REQUIRED="$CRD/$VERSION"
CHART_CRD="$REPO_ROOT/charts/cluster-api-provider-azure-kind/crds/apiextensions.k8s.io_v1_customresourcedefinition_$CRD.yaml"
EXPECTED_JSONPATH="{.spec.versions[?(@.name==\"$VERSION\")].served}{\"|\"}{.metadata.labels.app\\.kubernetes\\.io/name}"
REAL_KUBECTL=$(command -v kubectl || true)

WORKDIR=$(mktemp -d)
trap 'rm -rf "$WORKDIR"' EXIT
STUB_BIN="$WORKDIR/bin"
CHART_BIN="$WORKDIR/chart-bin"
STUB_LOG="$WORKDIR/stub.log"
mkdir -p "$STUB_BIN" "$CHART_BIN"

# kubectl stub. STUB_SCENARIO selects the response for the CRDs named in
# STUB_TARGET (default: every CRD); other CRDs get the valid responses.
# STUB_WARN=1 adds a klog-style warning on stderr to every call.
cat > "$STUB_BIN/kubectl" <<'EOF'
#!/bin/bash
echo "kubectl $*" >> "$STUB_LOG"
[ -n "${STUB_WARN:-}" ] && echo 'E1209 10:00:00.000000 1 memcache.go:265] couldn'"'"'t get resource list for metrics.k8s.io/v1beta1: the server is currently unable to handle the request' >&2
args=()
while [ $# -gt 0 ] ; do
    case "$1" in
        --context=*|--namespace=*) ;;
        --context|-n|--namespace) shift ;;
        *) args+=("$1") ;;
    esac
    shift
done
set -- "${args[@]}"
crd_scenario() {
    local name=${1#crd/}
    case " ${STUB_TARGET:-$name} " in
        *" $name "*) echo "${STUB_SCENARIO:-valid}" ;;
        *) echo valid ;;
    esac
}
case "$1 ${2:-}" in
    "get namespace"|"create namespace"|"events --watch") exit 0 ;;
    "apply -f") cat > /dev/null ; exit 0 ;;
    "wait deployment/"*) exit 0 ;;
    "get crd")
        scenario=$(crd_scenario "$3")
        case " $* " in
            *" --ignore-not-found "*)
                case "$scenario" in
                    missing) exit 0 ;;
                    api-error) echo "The connection to the server 127.0.0.1:6443 was refused" >&2 ; exit 1 ;;
                    *) echo "customresourcedefinition.apiextensions.k8s.io/$3" ; exit 0 ;;
                esac ;;
            *" -o jsonpath="*)
                case "$scenario" in
                    unserved) printf 'false|azure-service-operator' ;;
                    undefined) printf '|azure-service-operator' ;;
                    unlabelled) printf 'true|' ;;
                    wrong-label) printf 'true|other-operator' ;;
                    read-error) echo "etcdserver: request timed out" >&2 ; exit 1 ;;
                    *) printf 'true|azure-service-operator' ;;
                esac
                exit 0 ;;
        esac ;;
    "wait --for=condition=Established")
        if [ "$(crd_scenario "$2")" = not-established ] ; then
            echo "error: timed out waiting for the condition on customresourcedefinitions/${2#crd/}" >&2
            exit 1
        fi
        echo "customresourcedefinition.apiextensions.k8s.io/${2#crd/} condition met"
        exit 0 ;;
esac
echo "stub kubectl: unexpected invocation: $*" >&2
exit 99
EOF
cat > "$STUB_BIN/helm" <<'EOF'
#!/bin/bash
echo "helm $*" >> "$STUB_LOG"
echo "---"
EOF
# kubectl shim that answers from the CRD manifest in CRD_FILE as if it were
# installed and Established; JSONPath is evaluated by the real kubectl offline.
cat > "$CHART_BIN/kubectl" <<'EOF'
#!/bin/bash
echo "kubectl $*" >> "$STUB_LOG"
local_eval() { KUBECONFIG=/dev/null "$REAL_KUBECTL" label --local -f "$CRD_FILE" aso-check=1 -o "jsonpath=$1" ; }
jsonpath=""
for arg in "$@" ; do
    case "$arg" in jsonpath=*) jsonpath=${arg#jsonpath=} ;; esac
done
case "$1 ${2:-}" in
    "get crd")
        if [ -n "$jsonpath" ] ; then
            local_eval "$jsonpath"
            exit
        fi
        [ "$(local_eval '{.metadata.name}')" = "$3" ] && echo "customresourcedefinition.apiextensions.k8s.io/$3"
        exit 0 ;;
    "wait --for=condition=Established") exit 0 ;;
esac
echo "chart kubectl shim: unexpected invocation: $*" >&2
exit 99
EOF
chmod +x "$STUB_BIN/kubectl" "$STUB_BIN/helm" "$CHART_BIN/kubectl"

FAILURES=0
TESTS=0
SKIPPED=0
OUT=""
RC=0

pass() { TESTS=$((TESTS + 1)) ; echo "ok   - $1" ; }
skip() { SKIPPED=$((SKIPPED + 1)) ; echo "skip - $1" ; }
failed() {
    TESTS=$((TESTS + 1)) ; FAILURES=$((FAILURES + 1))
    echo "FAIL - $1"
    while IFS= read -r line ; do echo "       | $line" ; done <<< "$OUT"
}

# run [<VAR=value> ...] -- <command...>: runs from the repository root with a
# clean environment and the stubs first on PATH (a PATH=... argument overrides it).
run() {
    local envs=()
    while [ "$1" != "--" ] ; do envs+=("$1") ; shift ; done
    shift
    : > "$STUB_LOG"
    OUT=$(cd "$REPO_ROOT" && env -i HOME="$WORKDIR" PATH="$STUB_BIN:$PATH" STUB_LOG="$STUB_LOG" ${envs[@]+"${envs[@]}"} "$@" 2>&1)
    RC=$?
}

# expect <description> <expected-rc> [<pattern> ...]: patterns are fixed strings that must appear in the output.
expect() {
    local desc=$1 want=$2 pattern
    shift 2
    if [ "$RC" -ne "$want" ] ; then failed "$desc (exit $RC, want $want)" ; return ; fi
    for pattern in "$@" ; do
        if ! grep -qF -- "$pattern" <<< "$OUT" ; then failed "$desc (output lacks '$pattern')" ; return ; fi
    done
    pass "$desc"
}

# expect_log <description> <pattern> [present|absent]: fixed-string search in the stub log.
expect_log() {
    local desc=$1 pattern=$2 mode=${3:-present} found=absent
    grep -qF -- "$pattern" "$STUB_LOG" && found=present
    if [ "$found" = "$mode" ] ; then
        pass "$desc"
    else
        OUT=$(cat "$STUB_LOG")
        failed "$desc"
    fi
}

# expect_call <description> <line>: the stub log contains exactly this line.
expect_call() {
    if grep -qxF -- "$2" "$STUB_LOG" ; then
        pass "$1"
    else
        OUT=$(printf 'expected: %s\nlog:\n%s' "$2" "$(cat "$STUB_LOG")")
        failed "$1"
    fi
}

echo "# check-aso-crds.sh"
run STUB_SCENARIO=valid -- "$CHECK" "$REQUIRED"
expect "valid CRD passes" 0 "ASO CRD $CRD is Established, serves $VERSION"

run STUB_SCENARIO=missing -- "$CHECK" "$REQUIRED"
expect "missing CRD fails" 1 "ERROR: required ASO CRD $CRD (version $VERSION): is missing" "1 of 1 required ASO CRD(s) failed"
expect_log "missing CRD stops before the Established wait" "kubectl wait" absent

run STUB_SCENARIO=not-established -- "$CHECK" "$REQUIRED"
expect "not Established CRD fails" 1 "ERROR: required ASO CRD $CRD (version $VERSION): is not Established within 60s" "timed out waiting"

run STUB_SCENARIO=unserved -- "$CHECK" "$REQUIRED"
expect "unserved version fails" 1 "ERROR: required ASO CRD $CRD (version $VERSION): version $VERSION is not served (served=false)"

run STUB_SCENARIO=undefined -- "$CHECK" "$REQUIRED"
expect "undefined version fails" 1 "ERROR: required ASO CRD $CRD (version $VERSION): does not define version $VERSION"

run STUB_SCENARIO=unlabelled -- "$CHECK" "$REQUIRED"
expect "unlabelled CRD fails" 1 "ERROR: required ASO CRD $CRD (version $VERSION): is missing label app.kubernetes.io/name=azure-service-operator (found: '<none>')"

run STUB_SCENARIO=wrong-label -- "$CHECK" "$REQUIRED"
expect "CRD with another app label fails" 1 "is missing label app.kubernetes.io/name=azure-service-operator (found: 'other-operator')"

run STUB_SCENARIO=api-error -- "$CHECK" "$REQUIRED"
expect "API error is reported as such, not as missing" 1 "ERROR: required ASO CRD $CRD (version $VERSION): cannot be read from the API server: The connection to the server"

run STUB_SCENARIO=read-error -- "$CHECK" "$REQUIRED"
expect "API error after the Established wait is reported" 1 "cannot be read from the API server: etcdserver: request timed out"

run STUB_SCENARIO=valid STUB_WARN=1 -- "$CHECK" "$REQUIRED"
expect "kubectl warnings on stderr do not break a valid CRD" 0 "ASO CRD $CRD is Established, serves $VERSION"

run STUB_SCENARIO=missing STUB_WARN=1 -- "$CHECK" "$REQUIRED"
expect "kubectl warnings on stderr do not hide a missing CRD" 1 "ERROR: required ASO CRD $CRD (version $VERSION): is missing"

run STUB_SCENARIO=missing STUB_TARGET=second.example.azure.com -- "$CHECK" "$REQUIRED" second.example.azure.com/v1
expect "every CRD is checked and only the failing one is reported" 1 "ASO CRD $CRD is Established" "ERROR: required ASO CRD second.example.azure.com (version v1): is missing" "1 of 2 required ASO CRD(s) failed"

run STUB_SCENARIO=valid KUBE_CONTEXT=--context=kind-test ASO_CRD_CHECK_TIMEOUT=7s -- "$CHECK" "$REQUIRED"
expect "valid CRD passes with context and timeout set" 0
expect_call "existence read uses the context and is bounded" "kubectl --context=kind-test get crd $CRD --ignore-not-found -o name --request-timeout=7s"
expect_call "Established wait uses the context and is bounded" "kubectl --context=kind-test wait --for=condition=Established crd/$CRD --timeout=7s --request-timeout=7s"
expect_call "served/label read uses the expected JSONPath and is bounded" "kubectl --context=kind-test get crd $CRD -o jsonpath=$EXPECTED_JSONPATH --request-timeout=7s"

run STUB_SCENARIO=valid "KUBE_CONTEXT=--context kind-test" -- "$CHECK" "$REQUIRED"
expect "multi-word KUBE_CONTEXT passes" 0
expect_call "multi-word KUBE_CONTEXT is word-split like deploy-charts.sh" "kubectl --context kind-test get crd $CRD --ignore-not-found -o name --request-timeout=60s"

run -- "$CHECK"
expect "no arguments is a usage error" 2 "usage:"
for bad in "$CRD" "$CRD/" "/$VERSION" "$CRD/$VERSION/extra" "$CRD/v1\"x" "Upper.example.com/v1" ; do
    run -- "$CHECK" "$bad"
    expect "malformed reference '$bad' is a usage error" 2 "invalid CRD reference"
done
run STUB_SCENARIO=valid -- "$CHECK" "$REQUIRED" not-a-ref
expect "references are validated before any API call" 2 "invalid CRD reference 'not-a-ref'"
expect_log "no kubectl call precedes the usage error" "kubectl" absent
run ASO_CRD_CHECK_TIMEOUT=60 -- "$CHECK" "$REQUIRED"
expect "a timeout without unit is a usage error" 2 "invalid ASO_CRD_CHECK_TIMEOUT '60'"
expect_log "no kubectl call precedes the timeout error" "kubectl" absent
run ASO_CRD_CHECK_TIMEOUT=0s -- "$CHECK" "$REQUIRED"
expect "a zero timeout (unbounded for kubectl) is a usage error" 2 "invalid ASO_CRD_CHECK_TIMEOUT '0s'"
run STUB_SCENARIO=valid TMPDIR="$WORKDIR/does-not-exist" -- "$CHECK" "$REQUIRED"
expect "a temporary file failure is reported as such" 2 "cannot create a temporary file"
expect_log "no kubectl call without a temporary file" "kubectl" absent

echo "# Azure kind chart CRD (real kubectl JSONPath)"
if [ -z "$REAL_KUBECTL" ] ; then
    skip "kubectl not found: chart CRD tests"
elif [ ! -f "$CHART_CRD" ] ; then
    OUT="missing file: $CHART_CRD" ; failed "the Azure kind chart ships the $CRD CRD"
else
    CHART_ENV=(PATH="$CHART_BIN:$PATH" REAL_KUBECTL="$REAL_KUBECTL")
    run "${CHART_ENV[@]}" CRD_FILE="$CHART_CRD" -- "$CHECK" "$REQUIRED"
    expect "the Azure kind chart CRD is labelled for ASO and serves $VERSION" 0 "ASO CRD $CRD is Established, serves $VERSION"
    grep -v '^    app.kubernetes.io/name: azure-service-operator$' "$CHART_CRD" > "$WORKDIR/unlabelled-crd.yaml"
    run "${CHART_ENV[@]}" CRD_FILE="$WORKDIR/unlabelled-crd.yaml" -- "$CHECK" "$REQUIRED"
    expect "the chart CRD without the ASO label is rejected" 1 "is missing label app.kubernetes.io/name=azure-service-operator (found: '<none>')"
    awk '!done && /^    served: true$/ { sub(/true/, "false") ; done = 1 } { print }' "$CHART_CRD" > "$WORKDIR/unserved-crd.yaml"
    run "${CHART_ENV[@]}" CRD_FILE="$WORKDIR/unserved-crd.yaml" -- "$CHECK" "$REQUIRED"
    expect "the chart CRD with $VERSION not served is rejected" 1 "version $VERSION is not served (served=false)"
fi

echo "# deploy-charts.sh"
BASE_ENV=(USE_KUBECONFIG="$WORKDIR/kubeconfig" INIT_KIND=false DO_DEPLOY=true DO_CHECK=false)
KIND_ENV=(USE_KIND=true "${BASE_ENV[@]}")
AZURE_KIND_APPLY="kubectl -n capz-system apply -f - --server-side --force-conflicts"

run "${KIND_ENV[@]}" STUB_SCENARIO=valid -- ./scripts/deploy-charts.sh cluster-api-provider-azure
expect "kind Azure deploy passes with DO_CHECK=false" 0 "CHECK ASO CRDs: $REQUIRED" "ASO CRD $CRD is Established"
expect_log "the Azure kind chart is rendered" "helm template charts/cluster-api-provider-azure-kind"
expect_log "the CRD check runs after the Azure kind chart is applied" "wait --for=condition=Established crd/$CRD"

run "${KIND_ENV[@]}" STUB_SCENARIO=missing -- ./scripts/deploy-charts.sh cluster-api-provider-azure
expect "kind Azure deploy fails with DO_CHECK=false when the CRD is missing" 1 "ERROR: required ASO CRD $CRD (version $VERSION): is missing"
# helm and kubectl of the apply pipeline run concurrently, so only kubectl calls are ordered.
if [ "$(grep '^kubectl ' "$STUB_LOG" | tail -2)" = "$AZURE_KIND_APPLY
kubectl get crd $CRD --ignore-not-found -o name --request-timeout=60s" ] ; then
    pass "the script stops at the check that directly follows the Azure apply"
else
    OUT=$(cat "$STUB_LOG") ; failed "the script stops at the check that directly follows the Azure apply"
fi

for scenario in not-established unserved unlabelled api-error ; do
    run "${KIND_ENV[@]}" STUB_SCENARIO=$scenario -- ./scripts/deploy-charts.sh cluster-api-provider-azure
    expect "kind Azure deploy fails for a $scenario CRD" 1 "ERROR: required ASO CRD $CRD (version $VERSION)"
done

run "${KIND_ENV[@]}" STUB_SCENARIO=missing STUB_TARGET=second.example.azure.com "ASO_REQUIRED_CRDS=$REQUIRED second.example.azure.com/v1" -- ./scripts/deploy-charts.sh cluster-api-provider-azure
expect "ASO_REQUIRED_CRDS can list several CRDs" 1 "ASO CRD $CRD is Established" "ERROR: required ASO CRD second.example.azure.com (version v1): is missing"

run "${KIND_ENV[@]}" STUB_SCENARIO=missing ASO_REQUIRED_CRDS= -- ./scripts/deploy-charts.sh cluster-api-provider-azure
expect "an empty ASO_REQUIRED_CRDS falls back to the default check" 1 "ERROR: required ASO CRD $CRD (version $VERSION): is missing"

run USE_K8S=true "${BASE_ENV[@]}" STUB_SCENARIO=missing -- ./scripts/deploy-charts.sh cluster-api-provider-azure
expect "k8s Azure deploy does not run the kind-only check" 0
expect_log "the k8s Azure chart is applied" "kubectl -n multicluster-engine apply -f -"
expect_log "no CRD check for the k8s chart" "get crd" absent

run OCP_CONTEXT=ocp-test DO_DEPLOY=true DO_CHECK=false STUB_SCENARIO=missing -- ./scripts/deploy-charts.sh cluster-api-provider-azure
expect "OpenShift Azure deploy does not run the kind-only check" 0
expect_log "the OpenShift Azure chart is applied" "kubectl --context=ocp-test -n capz-system apply -f -"
expect_log "no CRD check for the OpenShift chart" "get crd" absent

run USE_KIND=true USE_KUBECONFIG="$WORKDIR/kubeconfig" INIT_KIND=false DO_DEPLOY=false DO_CHECK=true STUB_SCENARIO=missing -- ./scripts/deploy-charts.sh cluster-api-provider-azure
expect "controller wait only (DO_DEPLOY=false) does not run the check" 0
expect_log "the controller wait ran" "wait deployment/azureserviceoperator-controller-manager"
expect_log "no CRD check without a deploy" "get crd" absent

run "${KIND_ENV[@]}" STUB_SCENARIO=missing -- ./scripts/deploy-charts.sh
expect "kind deploy without the Azure chart does not run the check" 0
expect_log "the CAPI kind chart is applied" "kubectl -n capi-system apply -f -"
expect_log "no CRD check without the Azure chart" "get crd" absent

run USE_KIND=true KIND_CLUSTER_NAME=ci INIT_KIND=false DO_DEPLOY=true DO_CHECK=false STUB_SCENARIO=valid -- ./scripts/deploy-charts.sh cluster-api-provider-azure
expect "kind Azure deploy with a kind context passes" 0
expect_call "the kind context is passed to the CRD check" "kubectl --context=kind-ci wait --for=condition=Established crd/$CRD --timeout=60s --request-timeout=60s"

echo "# $TESTS tests, $FAILURES failures, $SKIPPED skipped"
[ "$FAILURES" -eq 0 ]
