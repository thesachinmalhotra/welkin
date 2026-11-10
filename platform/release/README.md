# Welkin release composition

Timoni renders the product's HelmRelease resources. Native Kubernetes resources
remain YAML. Kustomize composes the three Flux stages and applies the immutable
OCI chart digests declared here; there is no registry parser or manifest mutator.

Chart versions and repositories live in `platform/welkin.bundle.cue`. The
Kustomize patches pin the corresponding registry content by digest. Updating a
chart requires changing both the CUE version and its digest patch after verifying
the upstream OCI manifest.

The OpenMeter HelmRelease post-renderer injects runtime credentials from a
Kubernetes Secret into every OpenMeter Deployment and CronJob. The secret data
never enters the HelmRelease values, chart ConfigMap, or signed product artifact.
