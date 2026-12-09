#!/bin/bash
# Build hook for the Azure kind chart. scripts/build.sh copies this file into the
# cloned cluster-api-provider-azure tree as config/hack.sh and runs it from the
# clone root before kustomize builds the chart.
#
# CAPZ's generate-aso-crds target keeps only a subset of the CRDs from its pinned
# ASO release in config/aso/crds.yaml. The kind management cluster also needs the
# CRDs in EXTRA_ASO_CRDS, so append them from that same pinned release. crds.yaml
# is already a resource of CAPZ's aso kustomize component, so the added CRDs get
# the same namespace, conversion webhook and CA injection rewrites as the CRDs
# CAPZ ships.
#
# Any failure here stops the build of all Azure charts, as scripts/build.sh runs
# with set -e.
set -euo pipefail

: "${YQ:?YQ must point to yq v4 (the top-level Makefile exports it)}"

EXTRA_ASO_CRDS=(
    diagnosticsettings.insights.azure.com
)

SCRIPT_DIR=$(dirname "$0")
CAPZ_MAKEFILE="${SCRIPT_DIR}/../Makefile"
ASO_CRDS_FILE="${SCRIPT_DIR}/aso/crds.yaml"
# yq filter for the document whose metadata.name is in the CRD_NAME environment variable.
BY_NAME='select(.metadata.name == strenv(CRD_NAME))'

die() {
    echo "hack.sh: error: $*" >&2
    exit 1
}

# Print the value assigned to a variable in the CAPZ Makefile (e.g. "ASO_VERSION := v1").
# Like make, use the last := or = assignment; the version label check below
# catches any mismatch with the CRDs CAPZ ships.
capz_make_var() {
    sed -n -E "s/^$1[[:space:]]*[:?]?=[[:space:]]*([^[:space:]#]+).*/\1/p" "${CAPZ_MAKEFILE}" | tail -n 1
}

# Print how many documents in file $2 are named $1.
crd_count() {
    CRD_NAME="$1" "${YQ}" ea "[${BY_NAME}] | length" "$2"
}

# Print the document in file $2 named $1.
crd_doc() {
    CRD_NAME="$1" "${YQ}" e "${BY_NAME}" "$2"
}

# Print the distinct app.kubernetes.io/version labels of the CRDs in a file.
crd_versions() {
    "${YQ}" e -N '.metadata.labels["app.kubernetes.io/version"]' "$1" | sort -u
}

ASO_VERSION=$(capz_make_var ASO_VERSION)
ASO_WORKSPACE=$(capz_make_var ASO_WORKSPACE)
if [ -z "${ASO_VERSION}" ] || [ -z "${ASO_WORKSPACE}" ]; then
    die "ASO_VERSION or ASO_WORKSPACE is not set in ${CAPZ_MAKEFILE}"
fi

# Do not mix CRD schemas from different ASO releases.
versions=$(crd_versions "${ASO_CRDS_FILE}")
if [ "${versions}" != "${ASO_VERSION}" ]; then
    die "${ASO_CRDS_FILE} has CRDs that are not from ASO ${ASO_VERSION}: ${versions//$'\n'/ }"
fi

# A reused clone (SKIP_CLONE=true) already has the CRDs from an earlier run.
missing=()
for name in "${EXTRA_ASO_CRDS[@]}"; do
    count=$(crd_count "${name}" "${ASO_CRDS_FILE}")
    case "${count}" in
        0) missing+=("${name}") ;;
        1) echo "hack.sh: ${name} is already in ${ASO_CRDS_FILE}" ;;
        *) die "${ASO_CRDS_FILE} has ${count} ${name} CRDs" ;;
    esac
done
if [ "${#missing[@]}" -eq 0 ]; then
    exit 0
fi

# scripts/build.sh sets TMPDIR to a relative path, so do not let mktemp use it.
WORK_DIR=$(mktemp -d /tmp/aso-crds.XXXXXX)
trap 'rm -rf "${WORK_DIR}"' EXIT
ASO_CRDS_ALL="${WORK_DIR}/crds-all.yaml"
ASO_CRD="${WORK_DIR}/crd.yaml"

# The same release asset that CAPZ's generate-aso-crds target filters.
ASO_CRDS_URL="https://github.com/${ASO_WORKSPACE}/azure-service-operator/releases/download/${ASO_VERSION}/azureserviceoperator_customresourcedefinitions_${ASO_VERSION}.yaml"
echo "hack.sh: downloading ${ASO_CRDS_URL}"
curl -fSsL --retry 3 --connect-timeout 30 --max-time 600 -o "${ASO_CRDS_ALL}" "${ASO_CRDS_URL}"

for name in "${missing[@]}"; do
    count=$(crd_count "${name}" "${ASO_CRDS_ALL}")
    if [ "${count}" != 1 ]; then
        die "expected one ${name} CRD in ASO ${ASO_VERSION}, found ${count}"
    fi
    crd_doc "${name}" "${ASO_CRDS_ALL}" > "${ASO_CRD}"
    versions=$(crd_versions "${ASO_CRD}")
    if [ "${versions}" != "${ASO_VERSION}" ]; then
        die "${name} in ASO ${ASO_VERSION} has version label '${versions}'"
    fi
    # Start the new YAML document on its own line.
    if [ -n "$(tail -c 1 "${ASO_CRDS_FILE}")" ]; then
        echo >> "${ASO_CRDS_FILE}"
    fi
    # Escape '$$' as generate-aso-crds does, so the result matches that target's output.
    { echo "---"; sed 's/\$\$/$$$$/g' "${ASO_CRD}"; } >> "${ASO_CRDS_FILE}"
    echo "hack.sh: added ${name} from ASO ${ASO_VERSION} to ${ASO_CRDS_FILE}"
done
