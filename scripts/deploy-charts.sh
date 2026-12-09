#!/bin/bash
set -e
set -o pipefail
DO_INIT_KIND=${INIT_KIND:-true}
DO_DEPLOY=${DO_DEPLOY:-true}
DO_CHECK=${DO_CHECK:-true}
SCRIPT_DIR=$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)
IMAGE_PULL_SECRET_B64=${IMAGE_PULL_SECRET_B64:-eyJhdXRocyI6e319}
# ASO CRDs (<crd-name>/<version>) that must be served once the Azure kind chart
# is applied; see scripts/check-aso-crds.sh. ASO runs with --crd-management=none,
# so it only reconciles kinds whose CRDs this chart installs. Keep the names in
# sync with CAPZ_ASO_CRDS in config-kind/cluster-api-provider-azure/hack.sh.
# An empty value falls back to the default: the check cannot be disabled.
# ASO_CRD_CHECK_TIMEOUT (default 60s), if set in the environment, is passed
# through to check-aso-crds.sh. It bounds each kubectl API request and each
# Established wait, not the total duration of the check (kubectl may retry
# API discovery).
ASO_REQUIRED_CRDS=${ASO_REQUIRED_CRDS:-diagnosticsettings.insights.azure.com/v1api20210501preview}
declare -A DEPLOYMENTS=()

[ -s ./replace-params ] && . ./replace-params

if [ "$USE_KIND" = true ] || [ "$USE_K8S" = true ] ; then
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
        NAMESPACE=${NAMESPACE:-"capi-system"}
        DEPLOYMENTS[$NAMESPACE]="${T}-controller-manager"
        if [ "$USE_KIND" != true ] && [ "$USE_K8S" != true ] ; then
            DEPLOYMENTS[$NAMESPACE]="${DEPLOYMENTS[$NAMESPACE]} mce-capi-webhook-config"
        fi
        ;;
      cluster-api-provider-azure)
        T="capz"
        NAMESPACE=${NAMESPACE:-"capz-system"}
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

# shellcheck disable=SC2048 # chart names may be passed as one space-separated word
CHARTS=$(echo cluster-api $*|tr ' ' '\n'|sort -u|tr '\n' ' ')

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
        echo ========= deploy: $CHART "using context: $KUBE_CONTEXT"
        echo "        PROJECT: $PROJECT"
        echo "      NAMESPACE: $NAMESPACE"
        kubectl $KUBE_CONTEXT get namespace "$NAMESPACE" >/dev/null 2>&1 || kubectl $KUBE_CONTEXT create namespace "$NAMESPACE" 
        # Create prerequisites for aro-mockup-proxy
        if [ "$PROJECT" = "aro-mockup-proxy" ] && [ -z "${DEV_ENDPOINT:-}" ] ; then
            KUBECONFIG_FILE=${MOCK_KUBECONFIG_FILE:-"${SCRIPT_DIR}/../aro-mockup-proxy/workload-kubeconfig.yaml"}
            if [ ! -f "$KUBECONFIG_FILE" ] && [ "$ARO_NULL_PROVISIONING" = "true" ] ; then
                WORKLOAD_KIND_NAME="${KIND_CLUSTER_NAME:-aso2}-workload"
                echo "  Creating Kind workload cluster '$WORKLOAD_KIND_NAME' for null-provisioning mode"
                KIND_CLUSTER_NAME="$WORKLOAD_KIND_NAME" ${SCRIPT_DIR}/setup-kind-cluster.sh
                kind get kubeconfig --name "$WORKLOAD_KIND_NAME" \
                    | sed "s|https://127.0.0.1:[0-9]*|https://${WORKLOAD_KIND_NAME}-control-plane:6443|" \
                    > "$KUBECONFIG_FILE"
                echo "  Workload kubeconfig written to $KUBECONFIG_FILE"
            fi
            if [ -f "$KUBECONFIG_FILE" ] ; then
                echo "  Creating mockup-proxy-kubeconfig secret from $KUBECONFIG_FILE"
                kubectl $KUBE_CONTEXT -n "$NAMESPACE" create secret generic mockup-proxy-kubeconfig \
                    --from-file=workload-kubeconfig.yaml="$KUBECONFIG_FILE" \
                    --dry-run=client -o yaml | kubectl $KUBE_CONTEXT -n "$NAMESPACE" apply -f -
            else
                echo "  WARNING: kubeconfig file not found at $KUBECONFIG_FILE, requestAdminCredential will fail"
            fi
        fi
        # Pass DEV_ENDPOINT to aro-mockup-proxy chart when set
        DEV_ENDPOINT_ARG=""
        if [ "$PROJECT" = "aro-mockup-proxy" ] && [ -n "$DEV_ENDPOINT" ] ; then
            DEV_ENDPOINT_ARG="--set config.devEndpoint=$DEV_ENDPOINT --set kubeconfig.secretName="
            echo "  DEV_ENDPOINT: $DEV_ENDPOINT (hcpOpenShiftCluster requests will be forwarded)"
        fi
        # shellcheck disable=SC2154 # helm_add_args_a is defined in ./replace-params
        echo "      HELM ARGS: --set Release.Namespace=$NAMESPACE" ${helm_add_args_a[$T]} $DEV_ENDPOINT_ARG
        HELM_NAME_ARG=""
        [ -n "$HELM_RELEASE_NAME" ] && HELM_NAME_ARG="--name-template=$HELM_RELEASE_NAME"
        helm template $HELM_NAME_ARG $CHART --include-crds --namespace "$NAMESPACE" \
            --set imagePullSecret=${IMAGE_PULL_SECRET_B64} \
            --set "Release.Namespace=$NAMESPACE" \
            ${helm_add_args_a[$T]} $DEV_ENDPOINT_ARG|kubectl $KUBE_CONTEXT -n "$NAMESPACE" apply -f - --server-side --force-conflicts
        # Fail the bootstrap now, independently of DO_CHECK, if ASO CRDs required
        # by the Azure kind chart consumers are missing or unusable.
        # ASO (--crd-management=none) discovers labelled CRDs at process startup.
        # The check verifies through the API that each CRD is present, Established,
        # serves the version and carries the ASO label. It is designed for a fresh
        # bootstrap, where the CRDs are applied before the ASO Deployment. It does
        # not restart an already-running ASO pod or prove that such a pod has
        # refreshed its controllers.
        if [ "$PROJECT" = "cluster-api-provider-azure" ] && [ "$CHART_SUFFIX" = "-kind" ] ; then
            echo "      CHECK ASO CRDs: $ASO_REQUIRED_CRDS"
            # shellcheck disable=SC2086 # ASO_REQUIRED_CRDS is a space-separated list
            KUBE_CONTEXT="$KUBE_CONTEXT" "${SCRIPT_DIR}/check-aso-crds.sh" $ASO_REQUIRED_CRDS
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
                trap 'kill "$CH_PID" 2>/dev/null || true' EXIT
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

    # Get the mockup proxy service endpoint (in capz-system namespace)
    MOCKUP_PROXY_SERVICE="aro-mockup-proxy.capz-system.svc.cluster.local:8443"
    echo "Mockup proxy service: $MOCKUP_PROXY_SERVICE"

    # Configure Azure Service Operator to use the mockup proxy
    # ASO reads these env vars from the aso-controller-settings secret via valueFrom,
    # so we patch the secret rather than the deployment to avoid value/valueFrom conflicts
    if echo "$CHARTS" | grep -q "cluster-api-provider-azure"; then
        echo "Patching aso-controller-settings secret to use mockup proxy..."

        kubectl $KUBE_CONTEXT -n capz-system patch secret aso-controller-settings \
            --type merge -p "{\"stringData\":{\"AZURE_RESOURCE_MANAGER_ENDPOINT\":\"https://$MOCKUP_PROXY_SERVICE\",\"AZURE_RESOURCE_MANAGER_AUDIENCE\":\"https://management.azure.com/\"}}" \
            || echo "Warning: Failed to patch aso-controller-settings secret"

        # Patch ASO deployment to trust the mockup proxy CA certificate and restart
        # Skip if already patched (idempotent)
        if ! kubectl $KUBE_CONTEXT -n capz-system get deployment azureserviceoperator-controller-manager -o jsonpath='{.spec.template.spec.volumes[*].name}' | grep -q mockup-proxy-ca; then
            echo "Patching ASO deployment to trust mockup proxy CA..."
            kubectl $KUBE_CONTEXT -n capz-system patch deployment azureserviceoperator-controller-manager --type=json -p='[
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
        if ! kubectl $KUBE_CONTEXT -n capz-system get deployment capz-controller-manager -o jsonpath='{.spec.template.spec.volumes[*].name}' | grep -q mockup-proxy-ca; then
            echo "Patching CAPZ deployment to use mockup proxy..."
            kubectl $KUBE_CONTEXT -n capz-system patch deployment capz-controller-manager --type=json -p='[
              {"op":"add","path":"/spec/template/spec/volumes/-","value":{"name":"mockup-proxy-ca","secret":{"secretName":"aro-mockup-proxy-tls","items":[{"key":"ca.crt","path":"ca.crt"}]}}},
              {"op":"add","path":"/spec/template/spec/containers/0/volumeMounts/-","value":{"name":"mockup-proxy-ca","mountPath":"/etc/ssl/certs/aro-mockup-proxy-ca.crt","subPath":"ca.crt","readOnly":true}},
              {"op":"add","path":"/spec/template/spec/containers/0/env/-","value":{"name":"SSL_CERT_FILE","value":"/etc/ssl/certs/aro-mockup-proxy-ca.crt"}},
              {"op":"add","path":"/spec/template/spec/containers/0/env/-","value":{"name":"AZURE_RESOURCE_MANAGER_ENDPOINT","value":"https://'"$MOCKUP_PROXY_SERVICE"'"}}
            ]'
        else
            echo "CAPZ deployment already patched with mockup proxy CA, skipping"
        fi
        echo "✓ CAPZ controller configured to use mockup proxy"
    fi

    echo "========= ARO null-provisioning mode configured ========="
fi


