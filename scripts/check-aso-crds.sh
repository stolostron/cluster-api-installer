#!/bin/bash
# Verify that Azure Service Operator (ASO) CRDs required by the Azure bootstrap
# are usable right after the chart has been applied.
#
# ASO runs with --crd-management=none, so it never installs CRDs itself. At
# startup it lists the CRDs labelled app.kubernetes.io/name=azure-service-operator
# and starts controllers only for those. A CRD that is missing from the chart,
# not Established, not serving the expected version, or not labelled is
# therefore only noticed much later, when a workload uses it. This check
# reports such a problem during bootstrap instead. It reads the CRDs through
# the API only: it does not inspect or restart the ASO pod.
#
# Usage: check-aso-crds.sh <crd-name>/<version> [<crd-name>/<version> ...]
#   e.g. check-aso-crds.sh diagnosticsettings.insights.azure.com/v1api20210501preview
#
# Environment:
#   KUBE_CONTEXT           optional kubectl arguments selecting the cluster, word-split
#                          like in scripts/deploy-charts.sh (e.g. --context=kind-aso2)
#   ASO_CRD_CHECK_TIMEOUT  duration such as 60s or 2m (default: 60s), passed to every
#                          kubectl call as --request-timeout and to the Established
#                          wait of each CRD as --timeout. It bounds each API request
#                          and that wait, not the total run time: a kubectl command
#                          can take longer because kubectl may retry API discovery.
#
# Exit status: 0 when all CRDs pass, 1 when any check fails, 2 on usage errors.
set -o nounset
set -o pipefail

KUBE_CONTEXT=${KUBE_CONTEXT:-}
ASO_CRD_CHECK_TIMEOUT=${ASO_CRD_CHECK_TIMEOUT:-60s}
ASO_LABEL_KEY="app.kubernetes.io/name"
ASO_LABEL_VALUE="azure-service-operator"
# kubectl JSONPath needs the dots of the label key escaped.
ASO_LABEL_JSONPATH="{.metadata.labels.${ASO_LABEL_KEY//./\\.}}"

CRD_NAME_RE='^[a-z0-9]([-a-z0-9]*[a-z0-9])?(\.[a-z0-9]([-a-z0-9]*[a-z0-9])?)+$'
CRD_VERSION_RE='^[a-z]([-a-z0-9]*[a-z0-9])?$'
DURATION_RE='^([0-9]+(ms|s|m|h))+$'

usage() {
    echo "usage: $(basename "$0") <crd-name>/<version> [<crd-name>/<version> ...]" >&2
    exit 2
}

kc() {
    # shellcheck disable=SC2086 # KUBE_CONTEXT may hold several kubectl arguments
    kubectl $KUBE_CONTEXT "$@"
}

# fail <crd-name> <version> <reason>
fail() {
    echo "ERROR: required ASO CRD $1 (version $2): $3" >&2
    return 1
}

# check_crd <crd-name> <version>
# stdout of kubectl is parsed; its stderr (errors, but also warnings on
# success) goes to ERR_FILE and is only reported when a call fails.
check_crd() {
    local name=$1 version=$2 out served label
    local jsonpath="{.spec.versions[?(@.name==\"${version}\")].served}{\"|\"}${ASO_LABEL_JSONPATH}"

    if ! out=$(kc get crd "$name" --ignore-not-found -o name --request-timeout="$ASO_CRD_CHECK_TIMEOUT" 2>"$ERR_FILE") ; then
        fail "$name" "$version" "cannot be read from the API server: $(<"$ERR_FILE")" ; return
    fi
    if [ -z "$out" ] ; then
        fail "$name" "$version" "is missing: the CustomResourceDefinition is not installed on the management cluster" ; return
    fi

    if ! kc wait --for=condition=Established "crd/$name" --timeout="$ASO_CRD_CHECK_TIMEOUT" \
            --request-timeout="$ASO_CRD_CHECK_TIMEOUT" >/dev/null 2>"$ERR_FILE" ; then
        fail "$name" "$version" "is not Established within $ASO_CRD_CHECK_TIMEOUT: $(<"$ERR_FILE")" ; return
    fi

    if ! out=$(kc get crd "$name" -o "jsonpath=$jsonpath" --request-timeout="$ASO_CRD_CHECK_TIMEOUT" 2>"$ERR_FILE") ; then
        fail "$name" "$version" "cannot be read from the API server: $(<"$ERR_FILE")" ; return
    fi
    served=${out%%|*}
    label=${out#*|}

    if [ -z "$served" ] ; then
        fail "$name" "$version" "does not define version $version" ; return
    fi
    if [ "$served" != "true" ] ; then
        fail "$name" "$version" "version $version is not served (served=$served)" ; return
    fi
    if [ "$label" != "$ASO_LABEL_VALUE" ] ; then
        fail "$name" "$version" "is missing label $ASO_LABEL_KEY=$ASO_LABEL_VALUE (found: '${label:-<none>}'); ASO with --crd-management=none will not start a controller for it" ; return
    fi

    echo "ASO CRD $name is Established, serves $version and is labelled $ASO_LABEL_KEY=$ASO_LABEL_VALUE"
}

[ $# -gt 0 ] || usage
# A zero duration would make kubectl requests unbounded, so require a non-zero digit.
if ! [[ $ASO_CRD_CHECK_TIMEOUT =~ $DURATION_RE && $ASO_CRD_CHECK_TIMEOUT =~ [1-9] ]] ; then
    echo "ERROR: invalid ASO_CRD_CHECK_TIMEOUT '$ASO_CRD_CHECK_TIMEOUT', expected a non-zero duration such as 60s or 2m" >&2
    usage
fi
# Validate every reference before talking to the API server.
for required in "$@" ; do
    name=${required%/*}
    version=${required#*/}
    if [ "$name" = "$required" ] || ! [[ $name =~ $CRD_NAME_RE ]] || ! [[ $version =~ $CRD_VERSION_RE ]] ; then
        echo "ERROR: invalid CRD reference '$required', expected <crd-name>/<version>" >&2
        usage
    fi
done

if ! ERR_FILE=$(mktemp) ; then
    echo "ERROR: cannot create a temporary file for kubectl error output" >&2
    exit 2
fi
trap 'rm -f "$ERR_FILE"' EXIT

failed=0
for required in "$@" ; do
    check_crd "${required%/*}" "${required#*/}" || failed=$((failed + 1))
done

if [ $failed -ne 0 ] ; then
    echo "ERROR: $failed of $# required ASO CRD(s) failed the check; see the errors above" >&2
    exit 1
fi
