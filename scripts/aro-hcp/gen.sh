#!/bin/bash
if [ -n "$1" ] ; then
    GEN_OUTPUT="$1"; shift
else
    echo "usage: $0 <output-dir>"
    exit 1
fi
set -e
missing=""
for var in REGION DEPLOYMENT_ENV AZURE_SUBSCRIPTION_ID AZURE_TENANT_ID AZURE_CLIENT_ID AZURE_CLIENT_SECRET; do
    [ -z "${!var}" ] && missing="${missing} ${var}"
done
if [ -n "$missing" ]; then
    echo "⚠  NON CI mode - required variables: ${missing}"
else
    echo "✓ USING CI mode"
    export USE_CI=true
fi

export ENV=${ENV:-${DEPLOYMENT_ENV}}
export ENV=${ENV:-stage}
export CREATE_CREDENTIALS=true
export NAMESPACE=${NAMESPACE:-default}
export ARO_HCP_VERSION=${ARO_HCP_VERSION:-v20261001}
# To generate manifests for the 2026-09-01-preview API, set:
# ARO_HCP_VERSION=v20260901preview ./gen.sh <output-dir>


if [ "$USE_CI" != "true" ] ; then
    if [ "$KIND_CLUSTER_NAME" == "capz-mveber-int" ] ; then
        export OICD_RESOURCE_GROUP=mveber-oidc-issuer
        export USER_ASSIGNED_IDENTITY_ASO=mveber-aso-tests
        export USER_ASSIGNED_IDENTITY_ARO=mveber-aro-tests
        export ENV=int
    fi
    
    
    if [ "$ENV" == devel ] ; then
        export AZURE_SUBSCRIPTION_NAME=${AZURE_SUBSCRIPTION_NAME:-"ARO Hosted Control Planes (EA Subscription 1)"}
        export REGION=${REGION:-westus3}
    fi

    if [ "$ENV" == int ] ; then
        export AZURE_SUBSCRIPTION_NAME=${AZURE_SUBSCRIPTION_NAME:-"ARO SRE Team - INT (EA Subscription 3)"}
        export REGION=${REGION:-uksouth}
    fi
    
    if [ "$ENV" == stage ] ; then
        export AZURE_SUBSCRIPTION_NAME=${AZURE_SUBSCRIPTION_NAME:-"ARO HCP - Misc Testing (EA Subscription)"}
        export REGION=${REGION:-uksouth}
    fi

    if [ "$ENV" == prod ] ; then
        export AZURE_SUBSCRIPTION_NAME=${AZURE_SUBSCRIPTION_NAME:-"ARO HCP E2E Hosted Clusters (EA Subscription)"}
        export REGION=${REGION:-switzerlandnorth}
    fi
    
    export AZURE_SUBSCRIPTION_ID=$(az account show --query id --output tsv     --subscription "$AZURE_SUBSCRIPTION_NAME")
    if [ -z "$AZURE_SUBSCRIPTION_ID" ]; then
        echo "No such subscription: AZURE_SUBSCRIPTION_NAME=$AZURE_SUBSCRIPTION_NAME"
        exit 1
    fi
    export AZURE_SUBSCRIPTION_NAME=$(az account show --query name --output tsv --subscription "$AZURE_SUBSCRIPTION_NAME")
    
    echo "AZURE_SUBSCRIPTION_NAME=$AZURE_SUBSCRIPTION_NAME <$AZURE_SUBSCRIPTION_ID>"
fi

export USER=${USER:-user1}
export CS_CLUSTER_NAME=${WORKLOAD_CLUSTER_NAME:-"$CS_CLUSTER_NAME"}
export CS_CLUSTER_NAME=${CS_CLUSTER_NAME:-$USER-$ENV}
export NAME_PREFIX=${NAME_PREFIX:-$CS_CLUSTER_NAME}
export RESOURCEGROUPNAME=${RESOURCEGROUPNAME:-"$CS_CLUSTER_NAME-resgroup"}
export OCP_VERSION=${OCP_VERSION:-4.20}
export OCP_VERSION_MP=${OCP_VERSION_MP:-$OCP_VERSION.17}
export REGION=${REGION:-westus3}
export MSI_REGION=${MSI_REGION:-${REGION}}
export NODEPOOL_PREFIX="w-${REGION:0:7}"
export NAME_PREFIX="${NAME_PREFIX:0:14}"



if [ "$USE_CI" != "true" ] ; then
    if [ -n "$OICD_RESOURCE_GROUP" ] ; then
        export AZURE_ASO_TENANT_ID=$(az identity show --query tenantId --output=tsv --resource-group="${OICD_RESOURCE_GROUP}" --name="${USER_ASSIGNED_IDENTITY_ASO}" --subscription "$AZURE_SUBSCRIPTION_NAME")
        export AZURE_ASO_CLIENT_ID=$(az identity show --query clientId --output=tsv --resource-group="${OICD_RESOURCE_GROUP}" --name="${USER_ASSIGNED_IDENTITY_ASO}" --subscription "$AZURE_SUBSCRIPTION_NAME")
        export AZURE_ASO_PRINCIPAL_ID=$(az identity show --query principalId --output=tsv --resource-group="${OICD_RESOURCE_GROUP}" --name="${USER_ASSIGNED_IDENTITY_ASO}" --subscription "$AZURE_SUBSCRIPTION_NAME")
        # az role assignment create --assignee  "${AZURE_ASO_PRINCIPAL_ID}" --role Contributor --scope "/subscriptions/${AZURE_SUBSCRIPTION_ID}"
        export AZURE_TENANT_ID=$(az identity show --query tenantId --output=tsv --resource-group="${OICD_RESOURCE_GROUP}" --name="${USER_ASSIGNED_IDENTITY_ARO}" --subscription "$AZURE_SUBSCRIPTION_NAME")
        export AZURE_CLIENT_ID=$(az identity show --query clientId --output=tsv --resource-group="${OICD_RESOURCE_GROUP}" --name="${USER_ASSIGNED_IDENTITY_ARO}" --subscription "$AZURE_SUBSCRIPTION_NAME")
        export AZURE_PRINCIPAL_ID=$(az identity show --query principalId --output=tsv --resource-group="${OICD_RESOURCE_GROUP}" --name="${USER_ASSIGNED_IDENTITY_ARO}" --subscription "$AZURE_SUBSCRIPTION_NAME")
        # az role assignment create --assignee  "${AZURE_PRINCIPAL_ID}" --role Contributor --scope "/subscriptions/${AZURE_SUBSCRIPTION_ID}"
    else
        SP_JSON_FILE="sp-$AZURE_SUBSCRIPTION_ID.json"
        if [ ! -s "$SP_JSON_FILE" ] ; then
            let "randomIdentifier=$RANDOM*$RANDOM"
            servicePrincipalName="$USER-sp-$randomIdentifier"
            #roleName="Contributor"
            roleName="Custom-Owner (Block Billing and Subscription deletion)"
            echo "Creating SP for RBAC with name $servicePrincipalName, with role $roleName and in scopes /subscriptions/$AZURE_SUBSCRIPTION_ID"
            az ad sp create-for-rbac --name "$servicePrincipalName" --role "$roleName" --scopes "/subscriptions/$AZURE_SUBSCRIPTION_ID" > "$SP_JSON_FILE"
            chmod 600 "$SP_JSON_FILE"
        fi
        if [ -n "${ASSIGN_ROLE_SP}" ] ; then
            roleName="Custom-Owner (Block Billing and Subscription deletion)"
            export ASSIGN_ROLE_SP_NAME=$(jq -r .displayName "$SP_JSON_FILE")
            ASSIGN_ROLE_SP_ID=$(az ad sp list --output=json  --display-name "$ASSIGN_ROLE_SP_NAME" |jq -r '.[0].id')
            echo "assign ASSIGN_ROLE_SP_NAME=$ASSIGN_ROLE_SP_NAME to scope /subscriptions/$AZURE_SUBSCRIPTION_ID"
            az role assignment create --assignee  "${ASSIGN_ROLE_SP_ID}" --role "$roleName" --scope "/subscriptions/${AZURE_SUBSCRIPTION_ID}"
        fi
        export AZURE_TENANT_ID=$(jq -r .tenant "$SP_JSON_FILE")
        export AZURE_CLIENT_ID=$(jq -r .appId "$SP_JSON_FILE")
        export AZURE_CLIENT_SECRET=$(jq -r .password "$SP_JSON_FILE")
    fi
fi

# ASO creates the etcd encryption key through the Key Vault data plane. When the
# principal ID was not supplied with the workload identity settings, resolve it
# from the client ID so the generated RoleAssignment can grant access to this vault.
if [ -z "${AZURE_ASO_PRINCIPAL_ID:-}" ] && [ "${USE_CI:-}" != "true" ]; then
    ASO_AUTH_CLIENT_ID=${AZURE_ASO_CLIENT_ID:-${AZURE_CLIENT_ID}}
    export AZURE_ASO_PRINCIPAL_ID=$(az ad sp show --id "$ASO_AUTH_CLIENT_ID" --query id --output tsv)
fi

export ASO_KV_ROLE_ASSIGNMENT_DISABLE="#"
if [ -n "${AZURE_ASO_PRINCIPAL_ID:-}" ]; then
    ASO_KV_ROLE_ASSIGNMENT_DISABLE=""
else
    echo "⚠ AZURE_ASO_PRINCIPAL_ID is unset; ensure the ASO identity already has Key Vault key creation permissions"
fi
export ASO_KV_ROLE_ASSIGNMENT_DISABLE


if [ -z "$OPERATORS_UAMIS_SUFFIX" ] ; then
    OPERATORS_UAMIS_SUFFIX_FILE="${OPERATORS_UAMIS_SUFFIX_FILE:-operators-uamis-suffix.txt}"
    if [ ! -s "$OPERATORS_UAMIS_SUFFIX_FILE" ] ; then
        openssl rand -hex 3 > "$OPERATORS_UAMIS_SUFFIX_FILE"
    fi
    export OPERATORS_UAMIS_SUFFIX=$(cat "$OPERATORS_UAMIS_SUFFIX_FILE")
fi

# MSI_RESOURCEGROUPNAME selects the mode:
#   - set: use pre-existing bare-named identities from leased Boskos MSI pool (skip roles generation)
#   - unset: generate identities+roles via ASO using the per-run naming pattern
if [ -n "$MSI_RESOURCEGROUPNAME" ]; then
    export MI_CLUSTER_API_AZURE="cluster-api-azure"
    export MI_CONTROL_PLANE="control-plane"
    export MI_CLOUD_CONTROLLER_MANAGER="cloud-controller-manager"
    export MI_INGRESS="ingress"
    export MI_DISK_CSI_DRIVER="disk-csi-driver"
    export MI_FILE_CSI_DRIVER="file-csi-driver"
    export MI_IMAGE_REGISTRY="image-registry"
    export MI_CLOUD_NETWORK_CONFIG="cloud-network-config"
    export MI_KMS="kms"
    export MI_DP_DISK_CSI_DRIVER="dp-disk-csi-driver"
    export MI_DP_FILE_CSI_DRIVER="dp-file-csi-driver"
    export MI_DP_IMAGE_REGISTRY="dp-image-registry"
    export MI_SERVICE="service"
    if [ -z "${MSI_SUFFIX:-}" ]; then
        MSI_RG_TAIL="${MSI_RESOURCEGROUPNAME##*-}"
        if [[ "$MSI_RG_TAIL" =~ ^[0-9]+$ ]]; then
            export MSI_SUFFIX="$MSI_RG_TAIL"
        else
            export MSI_SUFFIX="$NAME_PREFIX"
        fi
    fi
else
    export MSI_RESOURCEGROUPNAME="$RESOURCEGROUPNAME"
    export MI_CLUSTER_API_AZURE="${USER}-${CS_CLUSTER_NAME}-cp-cluster-api-azure-${OPERATORS_UAMIS_SUFFIX}"
    export MI_CONTROL_PLANE="${USER}-${CS_CLUSTER_NAME}-cp-control-plane-${OPERATORS_UAMIS_SUFFIX}"
    export MI_CLOUD_CONTROLLER_MANAGER="${USER}-${CS_CLUSTER_NAME}-cp-cloud-controller-manager-${OPERATORS_UAMIS_SUFFIX}"
    export MI_INGRESS="${USER}-${CS_CLUSTER_NAME}-cp-ingress-${OPERATORS_UAMIS_SUFFIX}"
    export MI_DISK_CSI_DRIVER="${USER}-${CS_CLUSTER_NAME}-cp-disk-csi-driver-${OPERATORS_UAMIS_SUFFIX}"
    export MI_FILE_CSI_DRIVER="${USER}-${CS_CLUSTER_NAME}-cp-file-csi-driver-${OPERATORS_UAMIS_SUFFIX}"
    export MI_IMAGE_REGISTRY="${USER}-${CS_CLUSTER_NAME}-cp-image-registry-${OPERATORS_UAMIS_SUFFIX}"
    export MI_CLOUD_NETWORK_CONFIG="${USER}-${CS_CLUSTER_NAME}-cp-cloud-network-config-${OPERATORS_UAMIS_SUFFIX}"
    export MI_KMS="${USER}-${CS_CLUSTER_NAME}-cp-kms-${OPERATORS_UAMIS_SUFFIX}"
    export MI_DP_DISK_CSI_DRIVER="${USER}-${CS_CLUSTER_NAME}-dp-disk-csi-driver-${OPERATORS_UAMIS_SUFFIX}"
    export MI_DP_FILE_CSI_DRIVER="${USER}-${CS_CLUSTER_NAME}-dp-file-csi-driver-${OPERATORS_UAMIS_SUFFIX}"
    export MI_DP_IMAGE_REGISTRY="${USER}-${CS_CLUSTER_NAME}-dp-image-registry-${OPERATORS_UAMIS_SUFFIX}"
    export MI_SERVICE="${USER}-${CS_CLUSTER_NAME}-service-managed-identity-${OPERATORS_UAMIS_SUFFIX}"
    export MSI_SUFFIX="0"
fi

export VNET="$NAME_PREFIX-vnet-$OPERATORS_UAMIS_SUFFIX"
export SUBNET="$NAME_PREFIX-subnet-$OPERATORS_UAMIS_SUFFIX"
export INTEGRATION_SUBNET="$NAME_PREFIX-integration-subnet-$OPERATORS_UAMIS_SUFFIX"
export NSG="$NAME_PREFIX-nsg-$OPERATORS_UAMIS_SUFFIX"
export KV="$NAME_PREFIX-kv-$OPERATORS_UAMIS_SUFFIX"
# Settings needed for AzureClusterIdentity used by the AzureCluster
export AZURE_CLUSTER_IDENTITY_NAME="cluster-identity"
export AZURE_CLUSTER_IDENTITY_NAMESPACE="$NAMESPACE"
if [ -n "${AZURE_CLIENT_SECRET}" ] ; then
    export AZURE_CLUSTER_IDENTITY_SECRET_NAME="cluster-identity-secret"
    export AZURE_CLUSTER_IDENTITY_SECRET_NAMESPACE="$NAMESPACE"
    export AZURE_CLUSTER_IDENTITY_SECRET_BASE64=$(echo -n "$AZURE_CLIENT_SECRET"|base64)
fi

export USE_EA=${USE_EA:-true}
export EA_OIDC_USERNAME_CLAIM=${OIDC_USERNAME_CLAIM:-oid}
export EA_OIDC_GROUPS_CLAIM=${OIDC_GROUPS_CLAIM:-groups}
export EA_OIDC_PROVIDER_NAME=${CS_CLUSTER_NAME}-ea
export EA_AZURE_TENANT_ID=${AZURE_TENANT_ID}
export EA_AZURE_CLIENT_ID=${AZURE_CLIENT_ID}
export EA_DISABLE='#'
[ "$USE_EA" = true ] && EA_DISABLE=''

export CREATED_AT=$(date -u +"%Y-%m-%dT%H:%M:%SZ")
export DELETE_AFTER=$(date -u -d "+6 hours" +"%Y-%m-%dT%H:%M:%SZ")
export SWEEPER_DISABLE='#'
[ "${ARO_HCP_SWEEPER_TAGS}" = "true" ] && SWEEPER_DISABLE=''

echo ENV=$ENV - AZURE_SUBSCRIPTION_NAME=${AZURE_SUBSCRIPTION_NAME} AZURE_SUBSCRIPTION_ID=${AZURE_SUBSCRIPTION_ID}, REGION=${REGION}
echo AZURE_TENANT_ID=${AZURE_TENANT_ID}
echo AZURE_CLIENT_ID=${AZURE_CLIENT_ID} AZURE_ASO_CLIENT_ID=${AZURE_ASO_CLIENT_ID} 
mkdir -p "$GEN_OUTPUT"
if [ -n "$CREATE_CREDENTIALS" ] ; then
    if [ -n "${OICD_RESOURCE_GROUP}" ] ; then
        # credentials using WorkloadIdentity
        TEMPLATE_FILE_CRE=$(dirname $0)/credentials-wi-template.yaml
    else
        # credentials using ServicePrincipal
        TEMPLATE_FILE_CRE=$(dirname $0)/credentials-sp-template.yaml
    fi
    echo creating: "$GEN_OUTPUT/credentials.yaml"
    envsubst  < $TEMPLATE_FILE_CRE > "$GEN_OUTPUT/credentials.yaml"
    chmod 600 "$GEN_OUTPUT/credentials.yaml"
fi

if [ "$ARO_HCP_VERSION" == "v1api20251223preview" ] ; then
    # The legacy API template predates ASO's ConfigMap import fields and keeps the legacy KMS flow.
    ARO_TEMPLATE=${ARO_TEMPLATE:-'aro-template-v1api20251223preview.yaml'}
fi
ARO_TEMPLATE=${ARO_TEMPLATE:-'aro-template.yaml'}
TEMPLATE_FILE_ARO=$(dirname $0)/${ARO_TEMPLATE}
TEMPLATE_FILE_IS=$(dirname $0)/is-template.yaml


if [ -z "$GEN_ASO" ] ; then
    echo creating: "$GEN_OUTPUT/aro.yaml"
    envsubst  < $TEMPLATE_FILE_ARO > "$GEN_OUTPUT/aro.yaml"

    TEMPLATE_FILE_ARO_IDENTITIES=$(dirname $0)/aro-template-identities.yaml
    TEMPLATE_FILE_ARO_IDENTITIES_REF=$(dirname $0)/aro-template-identities-ref.yaml
    TEMPLATE_FILE_ARO_ROLEASSIGNMENTS=$(dirname $0)/aro-template-roleassignments.yaml
    TEMPLATE_FILE_ARO_ROLEASSIGNMENTS_REF=$(dirname $0)/aro-template-roleassignments-ref.yaml
    if [ "$MSI_RESOURCEGROUPNAME" = "$RESOURCEGROUPNAME" ]; then
        echo appending identities to: "$GEN_OUTPUT/aro.yaml"
        envsubst  < $TEMPLATE_FILE_ARO_IDENTITIES >> "$GEN_OUTPUT/aro.yaml"
        echo appending role assignments to: "$GEN_OUTPUT/aro.yaml"
        envsubst  < $TEMPLATE_FILE_ARO_ROLEASSIGNMENTS >> "$GEN_OUTPUT/aro.yaml"
    else
        echo appending identity references to: "$GEN_OUTPUT/aro.yaml" "(MSI from $MSI_RESOURCEGROUPNAME)"
        envsubst  < $TEMPLATE_FILE_ARO_IDENTITIES_REF >> "$GEN_OUTPUT/aro.yaml"
        echo appending role assignment references to: "$GEN_OUTPUT/aro.yaml" "(owner.armId, MSI from $MSI_RESOURCEGROUPNAME)"
        envsubst  < $TEMPLATE_FILE_ARO_ROLEASSIGNMENTS_REF >> "$GEN_OUTPUT/aro.yaml"
    fi
else
    echo creating: "$GEN_OUTPUT/is.yaml"
    envsubst  < $TEMPLATE_FILE_IS > "$GEN_OUTPUT/is.yaml"

    TEMPLATE_FILE_IS_IDENTITIES=$(dirname $0)/is-template-identities.yaml
    TEMPLATE_FILE_IS_IDENTITIES_REF=$(dirname $0)/is-template-identities-ref.yaml
    TEMPLATE_FILE_IS_ROLEASSIGNMENTS=$(dirname $0)/is-template-roleassignments.yaml
    TEMPLATE_FILE_IS_ROLEASSIGNMENTS_REF=$(dirname $0)/is-template-roleassignments-ref.yaml
    if [ "$MSI_RESOURCEGROUPNAME" = "$RESOURCEGROUPNAME" ]; then
        echo appending identities to: "$GEN_OUTPUT/is.yaml"
        envsubst  < $TEMPLATE_FILE_IS_IDENTITIES >> "$GEN_OUTPUT/is.yaml"
        echo appending role assignments to: "$GEN_OUTPUT/is.yaml"
        envsubst  < $TEMPLATE_FILE_IS_ROLEASSIGNMENTS >> "$GEN_OUTPUT/is.yaml"
    else
        echo appending identity references to: "$GEN_OUTPUT/is.yaml" "(MSI from $MSI_RESOURCEGROUPNAME)"
        envsubst  < $TEMPLATE_FILE_IS_IDENTITIES_REF >> "$GEN_OUTPUT/is.yaml"
        echo appending role assignment references to: "$GEN_OUTPUT/is.yaml" "(owner.armId, MSI from $MSI_RESOURCEGROUPNAME)"
        envsubst  < $TEMPLATE_FILE_IS_ROLEASSIGNMENTS_REF >> "$GEN_OUTPUT/is.yaml"
    fi

    TEMPLATE_FILE_ASO=$(dirname $0)/aro-aso-template.yaml
    TEMPLATE_FILE_ASO_EA=$(dirname $0)/aro-aso-ea-template.yaml
    echo creating: "$GEN_OUTPUT/aro-aso.yaml"
    envsubst  < $TEMPLATE_FILE_ASO > "$GEN_OUTPUT/aro-aso.yaml"
    if [ "$USE_EA" == true ] ; then
        echo creating: "$GEN_OUTPUT/aro-ea.yaml"
        envsubst  < $TEMPLATE_FILE_ASO_EA > "$GEN_OUTPUT/aro-ea.yaml"
    fi
fi
