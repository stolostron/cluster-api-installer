# Provisioning ARO using CAPZ and ASO

The necessary infrastructure for deploying an ARO-HCP cluster can be provisioned using a declarative approach with [Azure Service Operator v2](https://azure.github.io/azure-service-operator/)
as part of the Cluster API Provider for Azure. In the following steps, we will create the required Azure resources,
including a Resource Group, Network Security Group, Virtual Network (VNet), Subnet, Key Vault, User Assigned Managed Identities, and Role Assignments.


## Prerequisites

We expect the following:

* Docker or Podman with `kind` cluster is being used OR Openshift cluster v4.18 or Later  
* The following tools are installed:  
  * `az` CLI (or a `sp.json` file is already created), see [Install the Azure CLI](https://learn.microsoft.com/en-us/cli/azure/install-azure-cli?view=azure-cli-latest)
  * `oc` - see [OpenShift CLI (oc)](https://docs.redhat.com/en/documentation/openshift_container_platform/4.18/html/cli_tools/openshift-cli-oc)
  * `helm` – also required for setting up the infrastructure using the declarative approach
  * `clusterctl` - see [The clusterctl CLI tool](https://cluster-api-aws.sigs.k8s.io/getting-started#install-clusterctl)
* Ensure you have access to the RH Azure tenant:
  * **RH account**: You need to have a Red Hat account to access the Red Hat Azure tenant (`redhat0.onmicrosoft.com`) where personal DEV environments are created
  * **Subscription access**: You need access to the `ARO Hosted Control Planes (EA Subscription 1)` subscription in the Red Hat Azure tenant. Consult the [ARO HCP onboarding guide](https://docs.google.com/document/d/1KUZSLknIkSd6usFPe_OcEYWJyW6mFeotc2lIsLgE3JA/)
  * `az login` with your Red Hat account
* It's not possible to use `az cli` with Python 3.14, see a possible fix - https://github.com/RadekCap/CAPZTests/blob/main/docs/FEDORA-43-AZURE-CLI.md

## ARO HCP API version

The ARO HCP resources embedded in CAPZ manifests use the `2026-10-01`
ARM API through the ASO Kubernetes API version
`redhatopenshift.azure.com/v20261001`:

```yaml
apiVersion: redhatopenshift.azure.com/v20261001
kind: HcpOpenShiftCluster
```

This applies to `HcpOpenShiftCluster`, `HcpOpenShiftClustersNodePool`, and
`HcpOpenShiftClustersExternalAuth`. The CAPI resources (`Cluster`,
`AROCluster`, `AROControlPlane`, and `AROMachinePool`) continue to use their
normal `v1beta2` API versions.

When `properties.etcd.dataEncryption` is configured, the new API requires
`keyManagementMode: CustomerManaged`. The `properties.ingress.type` and
`properties.cryptoRestrictions` fields are also available for configuring the
cluster. Node pool managed-disk `properties.platform.osDisk.sizeGiB` values
must be between 64 and 4095.

The generated manifests use `v20261001` by default. Current CRDs serve
`v20260901preview` and `v20261001`; they no longer serve
`v1api20251223preview`. Migrate resources on that legacy API while using a
release that still serves it, following the [legacy migration guide](aro-hcp-api-v1api20260901preview-migration.md),
then use the [migration guide to `v20261001`](aro-hcp-api-v20260901preview-to-v20261001-migration.md).

## etcd KMS key management

The default ARO-HCP deployment template provisions the etcd KMS key through ASO's `VaultKey` resource and imports its name and version into the HCP resource from a ConfigMap. The ASO-managed flow requires the key to allow `encrypt` and `decrypt`. For existing deployments and keys, follow the [VaultKey migration guide](aro-hcp-vaultkey-kms-migration.md).

## Provisioning ARO

1. Check out the deployment:
```
git clone -b main https://github.com/stolostron/cluster-api-installer.git cluster-api-installer
cd cluster-api-installer
```

2. The next command will prepare an instance of a kind cluster (with cert manager, CAPI, CAPZ and ASO):
```
KIND_CLUSTER_NAME=capz-stage ./scripts/deploy-charts-kind-capz.sh
```
Please keep the `USER` value shorter than 5 characters and `KIND_CLUSTER_NAME` shorter than 10 characters.

3. Edit the variables in the script (if needed): ./scripts/aro-hcp/gen.sh
```
export USER=${USER:-user1}
export CS_CLUSTER_NAME=${CS_CLUSTER_NAME:-$USER-$ENV}
export NAME_PREFIX=${NAME_PREFIX:-$CS_CLUSTER_NAME}
export RESOURCEGROUPNAME="$CS_CLUSTER_NAME-resgroup"
export OCP_VERSION=${OCP_VERSION:-4.20}
export OCP_VERSION_MP=${OCP_VERSION_MP:-$OCP_VERSION.17}
export REGION=${REGION:-westus3}
```

4. The next command (please use your right values for REGION, USER, ENV and AZURE_SUBSCRIPTION_NAME) will generate:
 * `sp-$SUBSCRIPTION_ID.json` file with generated ServicePrincipal (named `$USER-sp-$randomIdentifier`) which has the assigned role `Custom-Owner (Block Billing and Subscription deletion)` for the specified subscription
 * `operators-uamis-suffix.txt` - Random name suffix used for User Assigned Identities
 * YAML files with k8s resources (based on templates: [aro-template.yaml](../scripts/aro-hcp/aro-template.yaml) and [credentials-sp-template.yaml](../scripts/aro-hcp/credentials-sp-template.yaml)):
   * `aro-stage/credentials.yaml` - `Secret/aso-secret` & `AzureClusterIdentity/cluster-identity` & `Secret/cluster-identity-secret`
   * `aro-stage/aro.yaml` - `AROControlPlane`, `AROCluster`, `Cluster`, `AROMachinePool` and `MachinePool`
       * `AROCluster.spec.resources[]` - Contains the infrastructure required for ARO HCP cluster: `ResourceGroup`, `NetworkSecurityGroup`, `VirtualNetwork`, `VirtualNetworksSubnet`, `Vault`, `UserAssignedIdentity`s, `RoleAssignment`s

Simple deployment for stage:
```
ENV=stage ./scripts/aro-hcp/gen.sh aro-stage
```

For production we can use e.g.:
```
REGION="switzerlandnorth" USER=mveber4 AZURE_SUBSCRIPTION_NAME="974ebd46-8ad3-41e3-afef-7ef25fd5c371" \
ENV=prod ./scripts/aro-hcp/gen.sh aro-prod
```

5. Apply the YAML files with resources (YAMLs from the directory in the specified order):
```
(cd aro-stage; oc apply -f credentials.yaml -f aro.yaml)
```

6. You need the upstream `clusterctl` to monitor, e.g.:
```
cd ..
git clone -b main https://github.com/kubernetes-sigs/cluster-api.git cluster-api-main
cd cluster-api-main
make clusterctl
watch -n 5 --color --no-wrap ./bin/clusterctl describe cluster "<your-cluster-name>" --color --show-conditions=all
```

7. You can get the kubeconfig for the provisioned cluster:
  * Using `oc` and `base64`:
    ```
    oc get secret mveber-stage-kubeconfig -o jsonpath='{.data.value}' | base64 -d > /tmp/kc.yaml
    ```
  * Or using `clusterctl`:
    ```
    ./bin/clusterctl get kubeconfig mveber-aro > /tmp/kc.yaml
    ```

8. Then you can see the nodes:
```
KUBECONFIG=/tmp/kc.yaml oc get nodes
```

## Updating Cluster Configuration

### Image Digest Mirrors

> **Warning:** Any change to `imageDigestMirrors` (adding, removing, or modifying an entry) will trigger a **rolling replacement of all nodes across all existing NodePools**. This applies to updates made via the CAPZ `AROControlPlane` CR or the ARM API.
>
> At initial cluster creation this has no impact because no NodePools exist yet. However, updating `imageDigestMirrors` on a running cluster will cause every node in every NodePool to be replaced in a rolling fashion. If workloads use PodDisruptionBudgets that block drains, the rollout can stall indefinitely.
>
> **Before updating `imageDigestMirrors` on a live cluster:**
> - Plan for a maintenance window — all NodePools will roll simultaneously.
> - Verify that PodDisruptionBudgets allow at least one node to drain at a time.
> - Batch all mirror changes into a single update to avoid multiple successive rollouts.

## External Authentication Configuration

If your ARO cluster is configured with External Authentication (Azure AD integration), you need to run the post-deployment configuration script to complete the setup:

9. Run the External Authentication post-deployment script:
```
USE_KIND=true KIND_CLUSTER_NAME=capz-stage ./scripts/aro-hcp/ea-post-deploy-update.sh aro-stage/aro.yaml
```

This script will:
* Extract cluster information and External Auth configuration from your aro.yaml
* Update the Azure AD application with the correct redirect URIs
* Enable ID token issuance and configure group claims
* Create required secrets for console authentication on both management and workload clusters
* Set up cluster role bindings for your user and the engineering group

**Note**: This step is only required for clusters using External Authentication. Skip this if you're using standard cluster authentication.
