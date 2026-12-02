# T5 Certification Environment

T5 uses an intentionally frozen runtime environment so certification is reproducible.
This document records the exact versions selected for this certification run; it is not
a Welkin-maintained compatibility contract.

| Component | T5 version | Selection evidence |
| --- | --- | --- |
| Kubernetes / Kind node image | 1.32.8 | Kind node image is pinned by digest in the workflow. |
| Cilium | 1.17.16 | Cilium 1.17.16 is the CNI selected for the T5 Kind environment. |
| Flux CLI + controllers | 2.7.5 | The workflow installs the 2.7.5 CLI and the 2.7.5 controller manifests together. |
| Strimzi | 0.45.2 | Matches the product bundle and T5 Kafka probe image. |
| Apache Kafka | 3.9.2 | Matches the product Kafka CR and Strimzi 0.45.2 probe image. |

## Upstream-native ownership boundary

Welkin deliberately composes upstream systems instead of maintaining parallel package,
compatibility, or deployment metadata. Timoni renders the seven Welkin Helm releases;
Flux source-controller resolves their declared sources; helm-controller reconciles the
resulting HelmReleases; and Helm owns chart metadata and dependency semantics. T5
certification observes that native path rather than independently resolving a second copy
of each artifact.

Cilium is the deliberate bootstrap boundary: T5 installs it before Flux so cluster
networking exists before Flux controllers start. It is therefore not a Timoni instance
and must not be added to the seven-release Welkin bundle. The build workflow copies its
native infrastructure manifests separately for the same reason.

For Helm values, check the pinned upstream chart default first. Delete an override when
the default already supplies the required behavior. Keep an override only when it is a
Welkin product/composition requirement or a currently verified upstream workaround. Do
not encode upstream compatibility or dependency facts in Welkin configuration.

## T5-06 / T5-07 — deterministic Flux installation

T5 does not execute the mutable `fluxcd.io/install.sh`. The workflow downloads
the Flux 2.7.5 Linux amd64 release archive, verifies its published SHA-256
checksum, installs that exact CLI, and asks the CLI to install controller
manifests for the same 2.7.5 release.

This keeps the CLI, generated controller manifests, and certification runtime
on one explicit Flux release.

## T5-08 — Kubernetes, Flux, and Cilium selection

Kubernetes 1.32.8, Cilium 1.17.16, and Flux 2.7.5 are the fixed components of the T5
certification environment. Their upstream documentation and release artifacts are
recorded here as selection evidence, not as a Welkin compatibility contract.

## T5-09 / T5-10 — Strimzi ZooKeeper boundary

T5 intentionally freezes Strimzi 0.45.2 with Kafka 3.9.2 and the existing
ZooKeeper-based topology. Strimzi 0.45 identifies itself as the **last minor
release with ZooKeeper support** and instructs users to migrate to KRaft before
upgrading to 0.46 or newer. Strimzi 0.46 removes both ZooKeeper cluster support
and ZooKeeper-to-KRaft migration support.

Therefore, T5 does **not** perform a KRaft migration. Migration is a separate
post-T5 architectural change and must not be smuggled into the certification
hardening work.

Primary upstream references:

- Flux 2.7 installation and Kubernetes compatibility: https://v2-7.docs.fluxcd.io/flux/installation/
- Flux 2.8 installation/compatibility boundary: https://v2-8.docs.fluxcd.io/flux/installation/
- Flux 2.7.5 release: https://github.com/fluxcd/flux2/releases/tag/v2.7.5
- Cilium 1.17 Kubernetes compatibility: https://docs.cilium.io/en/v1.17/network/kubernetes/compatibility/
- Strimzi 0.45.2 release: https://github.com/strimzi/strimzi-kafka-operator/releases/tag/0.45.2
- Strimzi 0.46.0 release: https://github.com/strimzi/strimzi-kafka-operator/releases/tag/0.46.0
