# Genus Upstream Convergence Implementation Plan

> **For agentic workers:** REQUIRED SUB-SKILL: Use superpowers:subagent-driven-development (recommended) or superpowers:executing-plans to implement this plan task-by-task. Steps use checkbox (`- [ ]`) syntax for tracking.

**Goal:** Reduce Welkin's active branch to native Timoni and Flux ownership while retaining only Welkin-specific topology and certification.

**Architecture:** `main` is the release baseline and `genus` is the only active migration branch. Timoni produces the complete artifact and resolves exact upstream identities; native Flux OCIRepository/Kustomization resources consume it. T5 runs against that same artifact and remains a runtime proof, not a second delivery pipeline.

**Tech Stack:** Git, Timoni, Flux, Kubernetes/Kustomize, GitHub Actions, CUE, Bash.

**Spec:** `docs/superpowers/specs/2026-11-05-genus-upstream-convergence-design.md`

## Global Constraints

- Do not remove any `archive/*` tag in this migration.
- Do not merge `genus` into `main` without separate runtime evidence.
- Prove pinned Timoni/Flux CLI behavior before relying on it.
- Do not add custom OCI clients, registry resolvers, manifest parsers, copied
  dependency graphs, Flux extensions or controller feature gates.
- Use structural YAML handling for SAC-38; never regex resource semantics.
- Do not run GitHub Actions or touch remote branches without explicit approval.

## Review Focus

- Artifact publication must produce an immutable identity that Flux can consume.
- Flux reconciliation must tolerate or explicitly order CRDs/controllers before
  their custom resources without ArtifactGenerator.
- Runtime credentials stay outside the signed artifact. Use SOPS only if
  encrypted manifests are actually packaged and Flux decryption is configured;
  otherwise remove unused age-key bootstrap and keep Secrets operator-managed.
- T5 must inspect the artifact Flux receives and must not rebuild it.
- Archive-outage evidence must prove both non-persistence during outage and
  persistence after recovery.

### Task 1: Establish the verified tool and artifact contract

**Files:**
- Modify: `docs/superpowers/specs/2026-11-05-genus-upstream-convergence-design.md`
- Modify: `docs/superpowers/plans/2026-11-05-genus-upstream-convergence.md`
- Test: rendered artifact inspection and CLI help/output capture

- [ ] Install or otherwise provide the pinned Timoni, Flux and actionlint
  tools in a reproducible local environment.
- [ ] Run Timoni's exact help and render the current bundle to an isolated
  output directory; record the actual artifact layout and generated resource
  kinds.
- [ ] Confirm the official command path for signed OCI publication and digest
  resolution; record immutable output fields.
- [ ] Render the native Flux source/Kustomization contract against that layout
  and document the minimum required readiness ordering.
- [ ] Commit the evidence-only design/plan update.

### Task 2: Remove custom Timoni and Flux substrate

**Files:**
- Delete: `platform/infra/cue.mod/**`
- Delete: `platform/infra/templates/**`
- Delete: `platform/infra/timoni.cue`
- Delete: `platform/infra/values.cue`
- Modify: `platform/welkin.bundle.cue`
- Modify: `clusters/dev/kustomization.yaml`
- Modify: `.github/workflows/build.yaml`
- Test: a structural artifact test covering rendered resource ownership

- [ ] Write a failing structural test proving the active artifact contains
  Welkin's native resources without a vendored Timoni package or Flux
  extension resources.
- [ ] Replace custom infra rendering with the smallest native declarations
  proven necessary by Task 1.
- [ ] Replace ArtifactGenerator/ExternalArtifact with native Flux source and
  Kustomization resources that consume the complete artifact.
- [ ] Run the structural test, Timoni render, Kustomize validation and
  actionlint; commit the reduction separately from T5 changes.

### Task 3: Implement SAC-38 digest certification

**Files:**
- Modify: `.github/workflows/t5-archive-outage.yaml`
- Modify: `certification-e2e/t5-preflight.sh`
- Create: focused structural test fixture/script as established by Task 1

- [ ] Write failing fixtures for valid digest, exact tag, exact version,
  range, missing ref, malformed digest and multiple selectors.
- [ ] Implement structural YAML inspection and Timoni exact-digest resolution;
  retain only `{digest: sha256:...}` in certified OCIRepository objects.
- [ ] Verify T5 consumes the same immutable artifact Flux consumes.
- [ ] Run focused tests plus full local structural verification; commit.

### Task 4: Correct and simplify T5 evidence

**Files:**
- Modify: `certification-e2e/t5-archive-outage.sh`
- Modify: `certification-e2e/t5-kafka-probes.sh`
- Modify: `docs/t5-evidence-contract.md`
- Test: shell/unit fixtures established in Task 3

- [ ] Write a failing check for the required negative observation: the outage
  event is absent from storage before recovery.
- [ ] Add the minimal probe and evidence field, retaining post-recovery
  correlation and consumer-lag checks.
- [ ] Remove only brittle implementation-shape assertions that duplicate
  upstream controller behavior; keep semantic certification assertions.
- [ ] Run shell syntax, focused fixtures, full local structural verification
  and actionlint; commit.

### Task 5: Final local review and handoff

**Files:**
- Modify: `docs/ROADMAP.md`
- Modify: `docs/handoff.md`

- [ ] Run repository-wide searches for vendored Timoni, ArtifactGenerator,
  ExternalArtifact, source-watcher, AWK render parsing and regex OCI resource
  mutation.
- [ ] Run the complete local toolchain and capture actual pass/fail evidence.
- [ ] Update roadmap and handoff using FACT/UNVERIFIED labels only.
- [ ] Commit the migration checkpoint; leave remote push, CI and `main` merge
  for separate authorization.
