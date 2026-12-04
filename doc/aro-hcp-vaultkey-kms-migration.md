# Migration Guide: ARO HCP etcd KMS to ASO VaultKey

This guide describes the ARO-HCP deployment change from CAPZ-side key creation to an ASO-managed `VaultKey`, and how to handle deployments that already have an etcd KMS key.

## Why this approach

ASO v2.23.0-hcpclusters.3 adds the required functionality: it can create the Key Vault key as a `VaultKey` resource and import the resulting name and version into `HcpOpenShiftCluster` through ConfigMap references. This was not possible with the earlier ASO API and CRDs. Using that support makes ASO responsible for key creation and reference propagation, removing the direct ARM/Azure SDK key-creation path from CAPZ. That separation matters for upstreaming the ARO-HCP changes into CAPZ: the ARO-specific deployment can declare the key through ASO instead of adding a special-case Azure API call to the provider.

The flow applies to the generated `v20260901preview` and `v20261001` HCP templates, which support ConfigMap imports for the active KMS key. The legacy `v1api20251223preview` template remains on its existing KMS flow.

## Deployment flow

The updated deployment uses ASO for key creation and passes the resulting key reference to the HCP resource:

1. ASO creates the Key Vault and the `VaultKey` resource owned by that vault.
2. The `VaultKey` creates an RSA 2048 key with `encrypt` and `decrypt` operations. The HCP KMS provider calls Key Vault's encrypt/decrypt operations; a key limited to `wrapKey`/`unwrapKey` returns `KeyOperationForbidden` when the provider calls `/encrypt`.
3. ASO writes the key name and version to the `${CS_CLUSTER_NAME}-etcd-key` ConfigMap using `operatorSpec.configMapExpressions`.
4. The embedded `HcpOpenShiftCluster` imports those ConfigMap values into `kms.activeKey.name` and `kms.activeKey.version`.
5. CAPZ reconciles the `AROControlPlane` and its embedded HCP resource. The AROControlPlane does not set `identityRef` for this flow, so CAPZ does not use its Azure SDK key-creation path.

The relevant HCP reference is:

```yaml
kms:
  vaultName: ${KV}
  activeKey:
    nameFromConfig:
      name: ${CS_CLUSTER_NAME}-etcd-key
      key: name
    versionFromConfig:
      name: ${CS_CLUSTER_NAME}-etcd-key
      key: version
```

The `VaultKey` is configured with `createMode: createOrRecover` and `deleteMode: detach`. `detach` means deleting the Kubernetes `VaultKey` object leaves the Azure key in Key Vault.

## Identity permissions

Two identities have separate responsibilities:

- The ASO identity needs Key Vault key-creation permissions. The generated role-assignment template grants it **Key Vault Crypto Officer** on the vault when `AZURE_ASO_PRINCIPAL_ID` is available. If that variable is unset, grant equivalent access to the ASO identity before applying the `VaultKey`.
- The HCP KMS identity needs **Key Vault Crypto User** on the vault so the KMS provider can use the key. The ARO template includes this role assignment.

The ConfigMap import is handled by ASO. CAPZ does not need a new permission to read the ConfigMap for this flow. These permissions are for the service identities; operators and CAPZ do not need Key Vault `keys/read` access or access to key material. Verify the declared operations in the `VaultKey` spec and validate actual use through the HCP KMS health check.

## Migrating an existing deployment

First identify the exact vault, key name, and key version from the current `VaultKey` status and HCP `activeKey` reference. Do not assume that changing the `VaultKey` spec updates an existing Azure key: ASO creates or recovers keys, and reports `KeyCreationParametersDidNotMatchExistingKey` when the existing key's creation parameters differ.

### Existing cluster that is using the key

Do not delete or purge a key that may protect data in a running cluster. If the existing key version lacks `encrypt`/`decrypt`, update that version's allowed operations in place with an identity that has Key Vault `keys/update` permission. Preserve any operations that the key already needs. For the previous `wrapKey`/`unwrapKey` configuration, for example:

```bash
az keyvault key set-attributes \
  --vault-name "$KV" \
  --name "$KEY_NAME" \
  --version "$KEY_VERSION" \
  --ops encrypt decrypt wrapKey unwrapKey
```

`--ops` sets the complete allowed-operation list. This command updates the selected version's key attributes; it does not rotate the key material or change its version. The `VaultKey` spec shows the requested operations, but it cannot prove that an already-existing Azure key version has those operations. Do not grant human readers `keys/read` to inspect the key. After updating an active key version, use the HCP KMS health check to verify it can encrypt; `KeyOperationForbidden` in the provider logs indicates the allowed operations still do not match. No key-read access is needed for this verification.

Keep the HCP key reference on the same version unless performing a separately planned HCP key rotation. Confirm the KMS provider health check succeeds after the change.

### Failed or not-yet-provisioned test deployment

If the cluster has not started using the key to protect etcd data, remove the stale test key before recreating it with the corrected `keyOps`:

1. Stop the failed test run and identify its exact Key Vault and key.
2. Delete the unused Azure key, then purge its soft-deleted key record before reusing the same name. Deleting the Kubernetes `VaultKey` alone is insufficient because its `deleteMode` is `detach`:

   ```bash
   az keyvault key delete --vault-name "$KV" --name "$KEY_NAME"
   az keyvault key purge --vault-name "$KV" --name "$KEY_NAME"
   ```

3. If Key Vault purge protection prevents purging, use a new key name or a new vault name for the test instead of waiting for the recovery period.
4. Regenerate the manifests from the updated `scripts/aro-hcp/aro-template.yaml`, apply them, and confirm the generated `VaultKey.spec.properties.keyOps` contains `encrypt` and `decrypt` before deployment.

`createMode: createOrRecover` can recover a soft-deleted key. If the old key is recovered, ASO may still report a parameter mismatch; changing the manifest alone does not change that key's stored operations.

## Verify the deployment

Check that ASO reconciled the key and produced its ConfigMap:

```bash
oc get vaultkey "${CS_CLUSTER_NAME}-etcd-key" -n "$NAMESPACE" -o yaml
oc get configmap "${CS_CLUSTER_NAME}-etcd-key" -n "$NAMESPACE" -o yaml
```

Confirm the ConfigMap contains the key name and version, and that the HCP resource references the same values. Then check `AROControlPlane` conditions and the hosted kube-apiserver/KMS provider health. `VaultKey Ready=True` confirms ASO reconciliation, but the KMS health check is the end-to-end check that the actual key version permits encryption.

## Troubleshooting

| Symptom | Meaning and action |
| --- | --- |
| `KeyOperationForbidden`: encrypt is not permitted | The stored key version does not allow `encrypt`. Check the requested `VaultKey.spec.properties.keyOps`, then update the active version through an authorized key-management identity while preserving required operations. Use the KMS health check to verify the fix; do not grant readers `keys/read`. |
| `KeyCreationParametersDidNotMatchExistingKey` | ASO found an existing or recovered key with different creation parameters. Update the existing version through Key Vault if it is in use; otherwise delete and purge the unused test key or choose a new name. |
| `VaultKey Ready=True` but KMS health fails | Compare the HCP active key version with `status.keyUriWithVersion` and inspect the KMS provider error. The ConfigMap and `VaultKey` spec alone do not prove that an old stored key has the requested operations; `KeyOperationForbidden` identifies an operation mismatch without requiring key-read access. |
| Key Vault returns `ForbiddenByRbac` | Check the identity used by the operation and its data-plane role. Key operation permissions and the key's `key_ops` are separate checks. |
