# Genus Upstream Convergence Design

## Intent

Make `main` the only verified-release branch and `genus` the only active
development branch. Reduce Welkin to an upstream-native composition: Timoni
renders and resolves dependency identities; Flux verifies, fetches and
reconciles the published artifact; Welkin contains only its product topology,
policy and certification assertions.

## Current state

`genus` preserves the former `fix/t5-kind-certification` lineage because it
contains the platform work not present in `main`. All retired local branches
and the pre-normalization working tree are retained by local `archive/*` tags.

The current Genus surface contains custom delivery machinery that is outside
Welkin's ownership: a vendored Timoni core package, a custom Timoni infra
module, an ArtifactGenerator/ExternalArtifact source graph, and custom
artifact decomposition. These are migration targets, not foundations.

## Decisions

1. Keep the existing `genus` lineage; do not reconstruct the platform from an
   empty branch or merge it into `main` before the migration is verified.
2. Keep native, Welkin-specific declarations: the product bundle, Cilium and
   Kyverno policies, Strimzi Kafka resources, namespaces, and T5's semantic
   runtime assertions.
3. Remove vendored Timoni core sources and custom CUE rendering where ordinary
   native Kubernetes YAML or an official Timoni module expresses the same
   resource.
4. Remove Flux extension-only ArtifactGenerator, ExternalArtifact,
   source-watcher and controller feature gates. Flux must consume one signed
   OCI artifact through native OCIRepository and Kustomization resources.
5. Do not assume an artifact layout or CLI flag is native. Prove the pinned
   Timoni and Flux behavior with installed tooling and a rendered artifact
   before changing delivery configuration.
6. Apply SAC-38 at the certification boundary: inspect YAML structurally;
   preserve valid digests; ask Timoni to resolve exact tag/version inputs; and
   reject mutable, missing, malformed and ambiguous selectors.
7. T5 certifies the same artifact Flux consumes. It may bootstrap its
   disposable Kind/Cilium test substrate, but it must not recreate production
   packaging or delivery logic.

## Non-goals

- No production promotion or live CI run until local structural gates pass and
  a separate authorization is given.
- No Flux fork, registry-specific resolver, copied dependency graph, or
  compatibility database.
- No deletion of archive tags without a separate retention decision.

## Completion criteria

- Local branches are only `main` and `genus`.
- `main` remains the verified baseline; `genus` remains unmerged until its
  delivery and certification gates are evidenced.
- No vendored Timoni core package or Flux extension graph remains in the
  active implementation.
- The rendered artifact is consumed directly by native Flux primitives.
- SAC-38 structural cases and T5's outage evidence contract are verified.
