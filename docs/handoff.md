# Session Handoff

This file is a pointer, not an independent architecture or execution source.

## Current sources of truth

- `AGENTS.md` — repository operating rules and ownership boundaries.
- Linear project document **Dectwo** — current audit register, priorities,
  implementation evidence, and session ledger.
- `docs/genus-e2e-evidence-contract.md` — exact runtime claims Genus E2E is allowed to make.
- `docs/genus-e2e-runtime-matrix.md` — pinned certification versions.
- `docs/t5-audit-status.md` — historical T5 continuity; `docs/production-readiness-audit.md` — canonical three-stage audit record.

## Security boundary

The signed OCI artifact contains product configuration, not credentials.
Genus E2E creates disposable runtime credentials inside the cluster; the only
GitHub secret passed into Dagger is the read-only package token used by Flux to
pull the signed GHCR artifact. The build job signs the artifact and Flux verifies
its keyless Cosign/OIDC identity at the immutable digest. Welkin does not
currently use SOPS; do not add an age key or decryption path unless encrypted
manifests become an explicit requirement.

## Verification rule

GitHub Actions is the certification authority; local execution is not required.
Static validation is not runtime certification. Record actual Dagger/Chainsaw
and cluster evidence before marking a runtime property VERIFIED. Never infer a
successful rollout, network boundary, or data-plane recovery from rendered YAML
alone. Do not dispatch or describe a runtime PASS unless the Actions run actually
completed and its evidence bundle is available.
