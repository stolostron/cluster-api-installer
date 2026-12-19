# cluster-api helm chart

## TLS profile

The CAPI controller manager and MCE CAPI labeling webhook read `minTLSVersion` and `cipherSuites` from the existing `ocm-tls-profile` ConfigMap in their namespace. They expose these values through `TLS_MIN_VERSION` and `TLS_CIPHER_SUITES`. This chart consumes the ConfigMap; the installation environment must provide it.

## Reloader

This chart installs the shared Stakater Reloader used by CAPI, CAPZ, and ASO deployments annotated to reload when `ocm-tls-profile` changes. Install this chart before the CAPZ chart. Backplane's next-level kustomization maps the deployments to the shared `multicluster-engine` namespace.
