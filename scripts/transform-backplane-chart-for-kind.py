#!/usr/bin/env python3

import json
import os
import subprocess
import sys
from pathlib import Path


OPENSHIFT_CA_ANNOTATION = "service.beta.openshift.io/inject-cabundle"
OPENSHIFT_CERT_ANNOTATION = "service.beta.openshift.io/serving-cert-secret-name"
CERT_MANAGER_ANNOTATION = "cert-manager.io/inject-ca-from"


def has_openshift_ca_annotation(resource):
    value = (resource.get("metadata", {}).get("annotations") or {}).get(
        OPENSHIFT_CA_ANNOTATION
    )
    return value is True or value == "true"


def certificate_for(resource):
    kind = resource.get("kind")
    name = resource.get("metadata", {}).get("name", "")

    if kind in ("MutatingWebhookConfiguration", "ValidatingWebhookConfiguration"):
        if name == "mce-capi-webhook-config-configuration":
            return "mce-capi-webhook-config"
        if name.startswith("capa-"):
            return "capa-serving-cert"
        if name.startswith("capz-"):
            return "capz-serving-cert"
        if name.startswith("azureserviceoperator-"):
            return "azureserviceoperator-serving-cert"
        return "capi-serving-cert"

    if kind == "CustomResourceDefinition":
        if name.startswith(("aws", "rosa", "eks")):
            return "capa-serving-cert"
        if name.endswith(".infrastructure.cluster.x-k8s.io"):
            return "capz-serving-cert"
        if name.endswith(".azure.com"):
            return "azureserviceoperator-serving-cert"
        return "capi-serving-cert"

    return None


def transform(resource, namespace, kind_mode):
    metadata = resource.get("metadata")
    if not isinstance(metadata, dict):
        return

    kind = resource.get("kind")
    if kind == "Namespace":
        metadata["name"] = namespace
    if "namespace" in metadata:
        metadata["namespace"] = namespace

    if kind in ("RoleBinding", "ClusterRoleBinding"):
        for subject in resource.get("subjects", []):
            if subject.get("kind") == "ServiceAccount":
                subject["namespace"] = namespace

    spec = resource.get("spec") or {}
    if kind_mode and kind == "Deployment":
        pod_spec = spec.get("template", {}).get("spec", {})
        pod_security_context = pod_spec.get("securityContext")
        if (
            isinstance(pod_security_context, dict)
            and pod_security_context.get("runAsNonRoot") is True
            and "runAsUser" not in pod_security_context
        ):
            # Match the UID used by the non-OCP charts; Kind has no SCC to assign one.
            pod_security_context["runAsUser"] = 65532

    if kind == "CustomResourceDefinition":
        service = (
            spec.get("conversion", {})
            .get("webhook", {})
            .get("clientConfig", {})
            .get("service")
        )
        if isinstance(service, dict):
            service["namespace"] = namespace
    elif kind in ("MutatingWebhookConfiguration", "ValidatingWebhookConfiguration"):
        for webhook in resource.get("webhooks", []):
            service = webhook.get("clientConfig", {}).get("service")
            if isinstance(service, dict):
                service["namespace"] = namespace
    elif kind == "APIService":
        service = spec.get("service")
        if isinstance(service, dict):
            service["namespace"] = namespace

    annotations = metadata.get("annotations")
    if kind_mode and isinstance(annotations, dict):
        if has_openshift_ca_annotation(resource):
            certificate_name = certificate_for(resource)
            if certificate_name:
                annotations[CERT_MANAGER_ANNOTATION] = f"{namespace}/{certificate_name}"

        annotations.pop(OPENSHIFT_CA_ANNOTATION, None)
        annotations.pop(OPENSHIFT_CERT_ANNOTATION, None)
        if not annotations:
            metadata.pop("annotations", None)

    if kind == "Certificate":
        dns_names = spec.get("dnsNames")
        if isinstance(dns_names, list):
            spec["dnsNames"] = [
                name.replace("multicluster-engine", namespace)
                if isinstance(name, str)
                else name
                for name in dns_names
            ]


def validate(resources, namespace, kind_mode):
    restored_references = set()
    allowed_references = {
        f"{namespace}/capi-serving-cert",
        f"{namespace}/mce-capi-webhook-config",
        f"{namespace}/capz-serving-cert",
        f"{namespace}/capa-serving-cert",
        f"{namespace}/azureserviceoperator-serving-cert",
    }

    for resource in resources:
        kind = resource.get("kind")
        metadata = resource.get("metadata", {})
        name = metadata.get("name", "<unnamed>")
        resource_id = f"{kind}/{name}"

        resource_namespace = metadata.get("namespace")
        if resource_namespace is not None and resource_namespace != namespace:
            raise ValueError(
                f"{resource_id} has namespace {resource_namespace!r}, expected {namespace!r}"
            )

        if kind_mode:
            annotations = metadata.get("annotations", {})
            if OPENSHIFT_CA_ANNOTATION in annotations or OPENSHIFT_CERT_ANNOTATION in annotations:
                raise ValueError(f"{resource_id} retains an OpenShift service-ca annotation")

            certificate_reference = annotations.get(CERT_MANAGER_ANNOTATION)
            if certificate_reference:
                if certificate_reference not in allowed_references:
                    raise ValueError(
                        f"{resource_id} has unexpected cert-manager reference {certificate_reference!r}"
                    )
                restored_references.add(certificate_reference)

        if kind not in ("RoleBinding", "ClusterRoleBinding") and "subjects" in resource:
            raise ValueError(f"{resource_id} has an unexpected subjects field")
        if kind == "Issuer" and "webhooks" in resource:
            raise ValueError(f"{resource_id} has an unexpected webhooks field")

        spec = resource.get("spec") or {}
        if kind == "CustomResourceDefinition":
            service = (
                spec.get("conversion", {})
                .get("webhook", {})
                .get("clientConfig", {})
                .get("service")
            )
            if isinstance(service, dict) and service.get("namespace") != namespace:
                raise ValueError(f"{resource_id} has a conversion webhook outside {namespace}")
        elif kind in ("MutatingWebhookConfiguration", "ValidatingWebhookConfiguration"):
            for webhook in resource.get("webhooks", []):
                service = webhook.get("clientConfig", {}).get("service")
                if isinstance(service, dict) and service.get("namespace") != namespace:
                    raise ValueError(f"{resource_id} has a webhook service outside {namespace}")
        elif kind == "APIService":
            service = spec.get("service")
            if isinstance(service, dict) and service.get("namespace") != namespace:
                raise ValueError(f"{resource_id} has an APIService backend outside {namespace}")

    if kind_mode and not restored_references:
        raise ValueError("no cert-manager CA injection annotations were restored")


def main():
    kind_mode = True
    if len(sys.argv) == 3 and sys.argv[1] == "--namespace-only":
        kind_mode = False
        manifest_argument = sys.argv[2]
    elif len(sys.argv) == 2:
        manifest_argument = sys.argv[1]
    else:
        raise SystemExit(
            f"usage: {sys.argv[0]} [--namespace-only] <rendered-chart-manifests.yaml>"
        )

    manifests_path = Path(manifest_argument)
    if not manifests_path.is_file():
        raise SystemExit(f"error: manifest file not found: {manifests_path}")

    namespace = os.environ.get("MCE_NAMESPACE", "multicluster-engine")
    rendered_json = subprocess.run(
        ["yq", "eval-all", "-o=json", "-I=0", "[.]", str(manifests_path)],
        check=True,
        capture_output=True,
        text=True,
    ).stdout
    resources = json.loads(rendered_json)
    if not isinstance(resources, list):
        raise ValueError("yq did not return a JSON array of manifest resources")

    for resource in resources:
        if isinstance(resource, dict):
            transform(resource, namespace, kind_mode)

    validate(resources, namespace, kind_mode)

    with manifests_path.open("w", encoding="utf-8") as output:
        for index, resource in enumerate(resources):
            if index:
                output.write("---\n")
            json.dump(resource, output, separators=(",", ":"))
            output.write("\n")

    mode = "Kind" if kind_mode else "Backplane"
    print(f"Transformed and validated {len(resources)} resources for {mode} namespace {namespace}")


if __name__ == "__main__":
    try:
        main()
    except (OSError, subprocess.CalledProcessError, json.JSONDecodeError, ValueError) as error:
        print(f"error: {error}", file=sys.stderr)
        sys.exit(1)
