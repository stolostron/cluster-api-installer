# cluster-api-provider-azure Helm chart

## TLS profile

The CAPZ and ASO controller manager deployments read `minTLSVersion` and `cipherSuites` from the existing `ocm-tls-profile` ConfigMap in their namespace through `TLS_MIN_VERSION` and `TLS_CIPHER_SUITES`. This chart consumes the ConfigMap; the installation environment must provide it.
