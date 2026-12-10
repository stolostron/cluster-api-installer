#!/bin/bash
set -e
set -o pipefail
GENERATED_MOCK_CLIENT_CA_CERT_FILE=""
GENERATED_MOCK_CLIENT_CA_KEY_FILE=""
GENERATED_PROXY_CA_CERT_FILE=""
GENERATED_MANIFEST_FILE=""
cleanup_mock_client_ca() {
    [ -z "$GENERATED_MOCK_CLIENT_CA_CERT_FILE" ] || rm -f -- "$GENERATED_MOCK_CLIENT_CA_CERT_FILE"
    [ -z "$GENERATED_MOCK_CLIENT_CA_KEY_FILE" ] || rm -f -- "$GENERATED_MOCK_CLIENT_CA_KEY_FILE"
    [ -z "$GENERATED_PROXY_CA_CERT_FILE" ] || rm -f -- "$GENERATED_PROXY_CA_CERT_FILE"
    [ -z "$GENERATED_MANIFEST_FILE" ] || rm -f -- "$GENERATED_MANIFEST_FILE"
}
trap cleanup_mock_client_ca EXIT
DO_INIT_KIND=${INIT_KIND:-true}
DO_DEPLOY=${DO_DEPLOY:-true}
DO_CHECK=${DO_CHECK:-true}
SCRIPT_DIR=$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)
IMAGE_PULL_SECRET_B64=${IMAGE_PULL_SECRET_B64:-eyJhdXRocyI6e319}
declare -A DEPLOYMENTS=()

[ -s ./replace-params ] && . ./replace-params

if [ "$USE_KIND" = true -o "$USE_K8S" = true ] ; then
    [ "$USE_KIND" = true ] && CHART_SUFFIX="-kind"
    [ "$USE_K8S" = true ] && CHART_SUFFIX="-k8s"
    if [ -n "$USE_KUBECONFIG" ] ; then
        export KUBE_CONFIG="$USE_KUBECONFIG"
    else
        KIND_CLUSTER_NAME=${KIND_CLUSTER_NAME:-aso2}
        KUBE_CONTEXT="--context=kind-$KIND_CLUSTER_NAME"
        echo "setting: KUBE_CONTEXT=$KUBE_CONTEXT"
        if [ "$DO_INIT_KIND" = true ] ; then
            echo "checking if the cluster exists: KIND_CLUSTER_NAME=$KIND_CLUSTER_NAME"
            ${SCRIPT_DIR}/setup-kind-cluster.sh
        fi
    fi
else
    OCP_CONTEXT=${OCP_CONTEXT:-crc-admin}
    KUBE_CONTEXT="--context=$OCP_CONTEXT"
    echo "setting: KUBE_CONTEXT=$KUBE_CONTEXT"
fi

function set_namespace_and_t {
    DEPLOYMENTS=()
    NAMESPACE=""
    HELM_RELEASE_NAME=""
    if [ "$USE_K8S" = true ] ; then
        NAMESPACE="multicluster-engine"
    fi
    case "$PROJECT" in
      cluster-api)
        T="capi"
        if [ "$USE_KIND" = true ]; then
            NAMESPACE=${NAMESPACE:-"capi-system"}
        else
            NAMESPACE="multicluster-engine"
        fi
        DEPLOYMENTS[$NAMESPACE]="${T}-controller-manager"
        if [ "$USE_KIND" != true -a "$USE_K8S" != true ] ; then
            DEPLOYMENTS[$NAMESPACE]="${DEPLOYMENTS[$NAMESPACE]} mce-capi-webhook-config"
        fi
        ;;
      cluster-api-provider-azure)
        T="capz"
        if [ "$USE_KIND" = true ]; then
            NAMESPACE=${NAMESPACE:-"capz-system"}
        else
            NAMESPACE="multicluster-engine"
        fi
        DEPLOYMENTS[$NAMESPACE]="${T}-controller-manager azureserviceoperator-controller-manager"
        ;;
      cluster-api-provider-aws)
        T="capa"
        NAMESPACE=${NAMESPACE:-"capa-system"}
        DEPLOYMENTS[$NAMESPACE]="${T}-controller-manager"
        ;;
      cluster-api-provider-metal3)
        T="capm3"
        NAMESPACE=${NAMESPACE:-"capm3-system"}
        DEPLOYMENTS[$NAMESPACE]="mce-${T}-controller-manager"
        ;;
      cluster-api-provider-openshift-assisted)
        T="capoa"
        DEPLOYMENTS['capoa-bootstrap-system']="capoa-bootstrap-controller-manager"
        DEPLOYMENTS['capoa-controlplane-system']="capoa-controlplane-controller-manager"
        NAMESPACE=${NAMESPACE:-"capoa-controlplane-system capoa-bootstrap-system"}
        DEPLOYMENTS[$NAMESPACE]="capoa-bootstrap-controller-manager capoa-controlplane-controller-manager"
        ;;
      aro-mockup-proxy)
        T="aro-mockup-proxy"
        HELM_RELEASE_NAME="aro-mockup-proxy"
        NAMESPACE=${NAMESPACE:-"capz-system"}
        DEPLOYMENTS[$NAMESPACE]="${T}"
        ;;
    esac
}

function ensure_tls_profile_configmap {
    local namespace="$1"
    local source_namespace="$namespace"
    if [ "$USE_KIND" != true ]; then
        source_namespace="multicluster-engine"
    fi

    if ! kubectl $KUBE_CONTEXT get namespace "$source_namespace" >/dev/null 2>&1; then
        if [ "$USE_K8S" = true ]; then
            echo "ERROR: MCE target namespace $source_namespace does not exist"
            return 1
        fi
        kubectl $KUBE_CONTEXT create namespace "$source_namespace"
    fi

    if ! kubectl $KUBE_CONTEXT -n "$source_namespace" get configmap ocm-tls-profile >/dev/null 2>&1; then
        if [ "$USE_K8S" = true ]; then
            echo "ERROR: Backplane Operator must create ocm-tls-profile in $source_namespace"
            return 1
        fi
        echo "Creating the local ocm-tls-profile source in $source_namespace"
        kubectl $KUBE_CONTEXT -n "$source_namespace" create configmap ocm-tls-profile \
            --from-literal="minTLSVersion=${TLS_MIN_VERSION:-VersionTLS13}" \
            --from-literal="cipherSuites=${TLS_CIPHER_SUITES:-}" \
            --dry-run=client -o yaml | kubectl $KUBE_CONTEXT -n "$source_namespace" apply -f -
    fi

    if [ "$namespace" != "$source_namespace" ]; then
        echo "ERROR: chart workloads use namespace $namespace, but ocm-tls-profile is in $source_namespace"
        return 1
    fi
    local min_tls_version
    min_tls_version=$(kubectl $KUBE_CONTEXT -n "$source_namespace" get configmap ocm-tls-profile -o jsonpath='{.data.minTLSVersion}')
    if [ -z "$min_tls_version" ]; then
        echo "ERROR: ocm-tls-profile in $source_namespace has no minTLSVersion key"
        return 1
    fi

    echo "Using ocm-tls-profile in $source_namespace"
}

# CAPI owns the shared Reloader used by CAPZ/ASO TLS-profile annotations.
# Keep it in the install set and before providers (the sorted chart list does this).
CHARTS=$(echo cluster-api $*|tr ' ' '\n'|sort -u|tr '\n' ' ')

case " $CHARTS " in
    *" cluster-api-provider-azure "*)
        if [ ! -f "charts/cluster-api$CHART_SUFFIX/Chart.yaml" ]; then
            echo "ERROR: CAPZ uses the shared Reloader from charts/cluster-api$CHART_SUFFIX; include that chart before installing CAPZ"
            exit 1
        fi
        ;;
esac

if [ "$ARO_NULL_PROVISIONING" = "true" ] ; then
    CHARTS="$CHARTS aro-mockup-proxy"
fi

if [ "$DO_DEPLOY" = true ] ; then
    for PROJECT in $CHARTS ; do
        CHART="charts/$PROJECT$CHART_SUFFIX"
        [ -f $CHART/Chart.yaml ] || {
            echo "!!!!!!!!! SKIP DEPLOY: $CHART "
            continue
        }
        set_namespace_and_t
        CLIENT_CERTIFICATE_SIGNER_ARG=""
        echo ========= deploy: $CHART "using context: $KUBE_CONTEXT"
        echo "        PROJECT: $PROJECT"
        echo "      NAMESPACE: $NAMESPACE"
        kubectl $KUBE_CONTEXT get namespace "$NAMESPACE" >/dev/null 2>&1 || kubectl $KUBE_CONTEXT create namespace "$NAMESPACE" 
        if [ "$USE_KIND" != true ] && [ "$USE_K8S" != true ] \
            && { [ "$PROJECT" = "cluster-api" ] || [ "$PROJECT" = "cluster-api-provider-azure" ]; }; then
            ensure_tls_profile_configmap "$NAMESPACE"
        fi
        # Create prerequisites for aro-mockup-proxy
        if [ "$PROJECT" = "aro-mockup-proxy" ] && [ -z "${DEV_ENDPOINT:-}" ] ; then
            KUBECONFIG_FILE=${MOCK_KUBECONFIG_FILE:-"${SCRIPT_DIR}/../aro-mockup-proxy/workload-kubeconfig.yaml"}
            GENERATE_WORKLOAD_KUBECONFIG=false
            MOCK_CLIENT_CA_CERT_FILE=${MOCK_CLIENT_CA_CERT_FILE:-}
            MOCK_CLIENT_CA_KEY_FILE=${MOCK_CLIENT_CA_KEY_FILE:-}
            if [ "${ARO_NULL_PROVISIONING:-}" = "true" ] ; then
                WORKLOAD_KIND_NAME="${KIND_CLUSTER_NAME:-aso2}-workload"
                if [ -z "${MOCK_KUBECONFIG_FILE:-}" ] ; then
                    KUBECONFIG_FILE="${TMPDIR:-/var/tmp}/aro-mock-workload-${WORKLOAD_KIND_NAME}.yaml"
                    GENERATE_WORKLOAD_KUBECONFIG=true
                elif [ ! -f "$KUBECONFIG_FILE" ] ; then
                    GENERATE_WORKLOAD_KUBECONFIG=true
                fi
            fi
            if [ "$GENERATE_WORKLOAD_KUBECONFIG" = true ] ; then
                echo "  Creating Kind workload cluster '$WORKLOAD_KIND_NAME' for null-provisioning mode"
                KIND_CLUSTER_NAME="$WORKLOAD_KIND_NAME" ${SCRIPT_DIR}/setup-kind-cluster.sh
                kind get kubeconfig --name "$WORKLOAD_KIND_NAME" \
                    | sed "s|https://127.0.0.1:[0-9]*|https://${WORKLOAD_KIND_NAME}-control-plane:6443|" \
                    > "$KUBECONFIG_FILE"
                echo "  Workload kubeconfig written to $KUBECONFIG_FILE"

            fi
            if [ "${ARO_NULL_PROVISIONING:-}" = "true" ] \
                && [ -z "$MOCK_CLIENT_CA_CERT_FILE" ] && [ -z "$MOCK_CLIENT_CA_KEY_FILE" ] ; then
                KIND_CONTAINER_RUNTIME=${KIND_EXPERIMENTAL_PROVIDER:-}
                if [ -z "$KIND_CONTAINER_RUNTIME" ] ; then
                    if command -v docker >/dev/null 2>&1 ; then
                        KIND_CONTAINER_RUNTIME=docker
                    elif command -v podman >/dev/null 2>&1 ; then
                        KIND_CONTAINER_RUNTIME=podman
                    else
                        echo "ERROR: docker or podman is required to configure the mock CSR signer"
                        exit 1
                    fi
                fi
                if ! command -v "$KIND_CONTAINER_RUNTIME" >/dev/null 2>&1 ; then
                    echo "ERROR: Kind container runtime '$KIND_CONTAINER_RUNTIME' is not installed"
                    exit 1
                fi
                GENERATED_MOCK_CLIENT_CA_CERT_FILE=$(mktemp "${TMPDIR:-/var/tmp}/aro-mock-client-ca-${WORKLOAD_KIND_NAME}.XXXXXX.crt")
                GENERATED_MOCK_CLIENT_CA_KEY_FILE=$(mktemp "${TMPDIR:-/var/tmp}/aro-mock-client-ca-${WORKLOAD_KIND_NAME}.XXXXXX.key")
                "$KIND_CONTAINER_RUNTIME" exec "${WORKLOAD_KIND_NAME}-control-plane" cat /etc/kubernetes/pki/ca.crt > "$GENERATED_MOCK_CLIENT_CA_CERT_FILE"
                "$KIND_CONTAINER_RUNTIME" exec "${WORKLOAD_KIND_NAME}-control-plane" cat /etc/kubernetes/pki/ca.key > "$GENERATED_MOCK_CLIENT_CA_KEY_FILE"
                chmod 600 "$GENERATED_MOCK_CLIENT_CA_KEY_FILE"
                MOCK_CLIENT_CA_CERT_FILE="$GENERATED_MOCK_CLIENT_CA_CERT_FILE"
                MOCK_CLIENT_CA_KEY_FILE="$GENERATED_MOCK_CLIENT_CA_KEY_FILE"
            fi
            if [ -f "$KUBECONFIG_FILE" ] ; then
                echo "  Creating mockup-proxy-kubeconfig secret from $KUBECONFIG_FILE"
                MOCKUP_PROXY_SECRET_ARGS=(--from-file=workload-kubeconfig.yaml="$KUBECONFIG_FILE")
                if [ -n "$MOCK_CLIENT_CA_CERT_FILE" ] || [ -n "$MOCK_CLIENT_CA_KEY_FILE" ] ; then
                    if [ -z "$MOCK_CLIENT_CA_CERT_FILE" ] || [ -z "$MOCK_CLIENT_CA_KEY_FILE" ] \
                        || [ ! -f "$MOCK_CLIENT_CA_CERT_FILE" ] || [ ! -f "$MOCK_CLIENT_CA_KEY_FILE" ] ; then
                        echo "ERROR: MOCK_CLIENT_CA_CERT_FILE and MOCK_CLIENT_CA_KEY_FILE must both name existing files"
                        exit 1
                    fi
                    MOCKUP_PROXY_SECRET_ARGS+=(--from-file=client-ca.crt="$MOCK_CLIENT_CA_CERT_FILE")
                    MOCKUP_PROXY_SECRET_ARGS+=(--from-file=client-ca.key="$MOCK_CLIENT_CA_KEY_FILE")
                    CLIENT_CERTIFICATE_SIGNER_ARG="--set clientCertificateSigner.enabled=true"
                fi
                kubectl $KUBE_CONTEXT -n "$NAMESPACE" create secret generic mockup-proxy-kubeconfig \
                    "${MOCKUP_PROXY_SECRET_ARGS[@]}" \
                    --dry-run=client -o yaml | kubectl $KUBE_CONTEXT -n "$NAMESPACE" apply -f -
            else
                echo "  WARNING: kubeconfig file not found at $KUBECONFIG_FILE, requestAdminCredential will fail"
            fi
        fi
        # Pass DEV_ENDPOINT to aro-mockup-proxy chart when set
        DEV_ENDPOINT_ARG=""
        if [ "$PROJECT" = "aro-mockup-proxy" -a -n "$DEV_ENDPOINT" ] ; then
            DEV_ENDPOINT_ARG="--set config.devEndpoint=$DEV_ENDPOINT --set kubeconfig.secretName="
            echo "  DEV_ENDPOINT: $DEV_ENDPOINT (hcpOpenShiftCluster requests will be forwarded)"
        fi
        echo "      HELM ARGS: --set Release.Namespace=$NAMESPACE" ${helm_add_args_a[$T]} $DEV_ENDPOINT_ARG $CLIENT_CERTIFICATE_SIGNER_ARG
        HELM_NAME_ARG=""
        [ -n "$HELM_RELEASE_NAME" ] && HELM_NAME_ARG="--name-template=$HELM_RELEASE_NAME"
        if [ -z "$CHART_SUFFIX" ]; then
            # The unsuffixed charts are Backplane inputs. Apply the same namespace
            # mapping here so the shared TLS profile and workloads land together.
            GENERATED_MANIFEST_FILE=$(mktemp /var/tmp/deploy-charts-manifests.XXXXXXXX.yaml)
            helm template $HELM_NAME_ARG $CHART --include-crds --namespace "$NAMESPACE" \
                --set imagePullSecret=${IMAGE_PULL_SECRET_B64} \
                --set "Release.Namespace=$NAMESPACE" \
                ${helm_add_args_a[$T]} $DEV_ENDPOINT_ARG $CLIENT_CERTIFICATE_SIGNER_ARG > "$GENERATED_MANIFEST_FILE"
            MCE_NAMESPACE="$NAMESPACE" "$SCRIPT_DIR/transform-backplane-chart-for-kind.py" \
                --namespace-only "$GENERATED_MANIFEST_FILE"
            kubectl $KUBE_CONTEXT -n "$NAMESPACE" apply -f "$GENERATED_MANIFEST_FILE" --server-side --force-conflicts
            rm -f -- "$GENERATED_MANIFEST_FILE"
            GENERATED_MANIFEST_FILE=""
        else
            helm template $HELM_NAME_ARG $CHART --include-crds --namespace "$NAMESPACE" \
                --set imagePullSecret=${IMAGE_PULL_SECRET_B64} \
                --set "Release.Namespace=$NAMESPACE" \
                ${helm_add_args_a[$T]} $DEV_ENDPOINT_ARG $CLIENT_CERTIFICATE_SIGNER_ARG|kubectl $KUBE_CONTEXT -n "$NAMESPACE" apply -f - --server-side --force-conflicts
        fi
        # Wait for cert-manager to issue the TLS certificate before proceeding
        if [ "$PROJECT" = "aro-mockup-proxy" ] && [ -z "${DEV_ENDPOINT:-}" ] ; then
            echo "  Waiting for TLS secret aro-mockup-proxy-tls to be created by cert-manager..."
            for i in $(seq 1 60); do
                if kubectl $KUBE_CONTEXT -n "$NAMESPACE" get secret aro-mockup-proxy-tls >/dev/null 2>&1; then
                    echo "  TLS secret ready"
                    break
                fi
                [ $i -eq 60 ] && echo "  WARNING: TLS secret not ready after 60s, continuing anyway"
                sleep 1
            done
        fi
        echo
    done
fi


if [ "$DO_CHECK" = true ] ; then
    for PROJECT in $CHARTS ; do
        CHART="charts/$PROJECT$CHART_SUFFIX"
        [ -f $CHART/Chart.yaml ] || continue
        set_namespace_and_t
        for i in $NAMESPACE; do
            for D in ${DEPLOYMENTS[$i]} ; do
                echo "Waiting for $D controller (in $i namespace):"
                kubectl $KUBE_CONTEXT events -n "$i" --watch &
                CH_PID=$!
                trap "kill $CH_PID 2>/dev/null || true" EXIT
                kubectl $KUBE_CONTEXT -n "$i" wait deployment/${D} --for condition=Available=True  --timeout=10m
                kill $CH_PID 2>/dev/null || true
                echo
            done
        done
    done
fi

# Configure ARO null-provisioning mode
if [ "$ARO_NULL_PROVISIONING" = "true" ] && echo "$CHARTS" | grep -q "aro-mockup-proxy"; then
    echo "========= Configuring ARO null-provisioning mode ========="

    AZURE_NAMESPACE="multicluster-engine"
    PROXY_NAMESPACE="capz-system"
    if [ "$USE_KIND" = true ]; then
        AZURE_NAMESPACE="capz-system"
    elif [ "$USE_K8S" = true ]; then
        PROXY_NAMESPACE="multicluster-engine"
    fi

    # The mockup proxy and its certificate may live separately from the shared controllers.
    MOCKUP_PROXY_SERVICE="aro-mockup-proxy.${PROXY_NAMESPACE}.svc.cluster.local:8443"
    echo "Mockup proxy service: $MOCKUP_PROXY_SERVICE"

    # Configure Azure Service Operator to use the mockup proxy
    # ASO reads these env vars from the aso-controller-settings secret via valueFrom,
    # so we patch the secret rather than the deployment to avoid value/valueFrom conflicts
    if echo "$CHARTS" | grep -q "cluster-api-provider-azure"; then
        # Pod volumes cannot reference Secrets across namespaces. Copy only the public
        # CA certificate into the controller namespace; do not copy the proxy private key.
        GENERATED_PROXY_CA_CERT_FILE="$(mktemp /var/tmp/aro-mockup-proxy-ca.XXXXXXXX)"
        kubectl $KUBE_CONTEXT -n "$PROXY_NAMESPACE" get secret aro-mockup-proxy-tls \
            -o jsonpath='{.data.ca\.crt}' | base64 --decode > "$GENERATED_PROXY_CA_CERT_FILE"
        if [ ! -s "$GENERATED_PROXY_CA_CERT_FILE" ]; then
            echo "ERROR: aro-mockup-proxy-tls in $PROXY_NAMESPACE has no ca.crt" >&2
            exit 1
        fi
        PROXY_CA_SHA256=$(sha256sum "$GENERATED_PROXY_CA_CERT_FILE" | awk '{print $1}')
        if [ "$PROXY_NAMESPACE" != "$AZURE_NAMESPACE" ]; then
            kubectl $KUBE_CONTEXT -n "$AZURE_NAMESPACE" create secret generic aro-mockup-proxy-tls \
                --from-file="ca.crt=$GENERATED_PROXY_CA_CERT_FILE" \
                --dry-run=client -o yaml | kubectl $KUBE_CONTEXT -n "$AZURE_NAMESPACE" apply -f -
        fi

        echo "Patching aso-controller-settings secret to use mockup proxy..."

        kubectl $KUBE_CONTEXT -n "$AZURE_NAMESPACE" patch secret aso-controller-settings \
            --type merge -p "{\"stringData\":{\"AZURE_RESOURCE_MANAGER_ENDPOINT\":\"https://$MOCKUP_PROXY_SERVICE\",\"AZURE_RESOURCE_MANAGER_AUDIENCE\":\"https://management.azure.com/\"}}" \
            || echo "Warning: Failed to patch aso-controller-settings secret"

        # Patch ASO deployment to trust the mockup proxy CA certificate and restart
        # Skip if already patched (idempotent)
        if ! kubectl $KUBE_CONTEXT -n "$AZURE_NAMESPACE" get deployment azureserviceoperator-controller-manager -o jsonpath='{.spec.template.spec.volumes[*].name}' | grep -q mockup-proxy-ca; then
            echo "Patching ASO deployment to trust mockup proxy CA..."
            kubectl $KUBE_CONTEXT -n "$AZURE_NAMESPACE" patch deployment azureserviceoperator-controller-manager --type=json -p='[
              {"op":"add","path":"/spec/template/spec/volumes/-","value":{"name":"mockup-proxy-ca","secret":{"secretName":"aro-mockup-proxy-tls","items":[{"key":"ca.crt","path":"ca.crt"}]}}},
              {"op":"add","path":"/spec/template/spec/containers/0/volumeMounts/-","value":{"name":"mockup-proxy-ca","mountPath":"/etc/ssl/certs/aro-mockup-proxy-ca.crt","subPath":"ca.crt","readOnly":true}},
              {"op":"add","path":"/spec/template/spec/containers/0/env/-","value":{"name":"SSL_CERT_FILE","value":"/etc/ssl/certs/aro-mockup-proxy-ca.crt"}}
            ]'
        else
            echo "ASO deployment already patched with mockup proxy CA, skipping"
        fi

        echo "✓ Azure Service Operator configured to use mockup proxy"
        echo "  ARM endpoint: https://$MOCKUP_PROXY_SERVICE"

        # Configure CAPZ controller to route ARM calls through the mockup proxy
        # CAPZ reads AZURE_RESOURCE_MANAGER_ENDPOINT to override the default ARM endpoint
        if ! kubectl $KUBE_CONTEXT -n "$AZURE_NAMESPACE" get deployment capz-controller-manager -o jsonpath='{.spec.template.spec.volumes[*].name}' | grep -q mockup-proxy-ca; then
            echo "Patching CAPZ deployment to use mockup proxy..."
            kubectl $KUBE_CONTEXT -n "$AZURE_NAMESPACE" patch deployment capz-controller-manager --type=json -p='[
              {"op":"add","path":"/spec/template/spec/volumes/-","value":{"name":"mockup-proxy-ca","secret":{"secretName":"aro-mockup-proxy-tls","items":[{"key":"ca.crt","path":"ca.crt"}]}}},
              {"op":"add","path":"/spec/template/spec/containers/0/volumeMounts/-","value":{"name":"mockup-proxy-ca","mountPath":"/etc/ssl/certs/aro-mockup-proxy-ca.crt","subPath":"ca.crt","readOnly":true}},
              {"op":"add","path":"/spec/template/spec/containers/0/env/-","value":{"name":"SSL_CERT_FILE","value":"/etc/ssl/certs/aro-mockup-proxy-ca.crt"}},
              {"op":"add","path":"/spec/template/spec/containers/0/env/-","value":{"name":"AZURE_RESOURCE_MANAGER_ENDPOINT","value":"https://'"$MOCKUP_PROXY_SERVICE"'"}}
            ]'
        else
            echo "CAPZ deployment already patched with mockup proxy CA, skipping"
        fi

        for deployment in azureserviceoperator-controller-manager capz-controller-manager; do
            previous_ca_sha256=$(kubectl $KUBE_CONTEXT -n "$AZURE_NAMESPACE" get deployment "$deployment" \
                -o jsonpath='{.spec.template.metadata.annotations.aro-mockup-proxy-ca-sha256}' 2>/dev/null || true)
            if [ "$previous_ca_sha256" != "$PROXY_CA_SHA256" ]; then
                echo "Updating proxy CA checksum on $deployment to trigger a rollout"
                kubectl $KUBE_CONTEXT -n "$AZURE_NAMESPACE" patch deployment "$deployment" --type=merge \
                    -p="{\"spec\":{\"template\":{\"metadata\":{\"annotations\":{\"aro-mockup-proxy-ca-sha256\":\"$PROXY_CA_SHA256\"}}}}}"
                kubectl $KUBE_CONTEXT -n "$AZURE_NAMESPACE" rollout status "deployment/$deployment" --timeout=600s
            fi
        done
        echo "✓ CAPZ controller configured to use mockup proxy"
    fi

    echo "========= ARO null-provisioning mode configured ========="
fi


