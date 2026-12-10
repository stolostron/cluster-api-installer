# cluster-api-provider-azure Helm chart

## TLS profile

The CAPZ and ASO controller manager deployments read `minTLSVersion` and `cipherSuites` from the existing `ocm-tls-profile` ConfigMap in their namespace through `TLS_MIN_VERSION` and `TLS_CIPHER_SUITES`. This chart consumes the ConfigMap; the installation environment must provide it.

## CAPI Reloader prerequisite

The CAPZ and ASO deployments in this chart carry an annotation that restarts them when `ocm-tls-profile` changes. The chart does not install Reloader. Install the CAPI chart first; it owns the shared Reloader used by CAPZ and ASO.

The base chart keeps resources in `capz-system`; Backplane's next-level kustomization maps these deployments to the shared `multicluster-engine` namespace.
