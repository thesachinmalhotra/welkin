# Session Handoff

This file is a pointer, not an independent architecture or execution source.

## Current sources of truth

- `AGENTS.md` — repository operating rules and ownership boundaries.
- Linear project document **Dectwo** — current audit register, priorities,
  implementation evidence, and session ledger.
- `docs/t5-evidence-contract.md` — exact runtime claims T5 is allowed to make.
- `docs/t5-runtime-matrix.md` — pinned certification versions.
- `docs/t5-audit-status.md` — upstream-convergence audit history.

## Security boundary

The signed OCI artifact contains product configuration, not credentials.
Runtime Secrets are provisioned by the operator or secret manager. T5 creates
disposable equivalents from GitHub Actions secrets after the target namespaces
exist. Artifact authenticity is verified with keyless Cosign/OIDC. Welkin does
not currently use SOPS; do not add an age key or decryption path unless encrypted
manifests become an explicit requirement.

## Verification rule

Static validation is not runtime certification. Record actual CI/cluster evidence
before marking a runtime property VERIFIED. Never infer a successful rollout,
network boundary, or data-plane recovery from rendered YAML alone.
