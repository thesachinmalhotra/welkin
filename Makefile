# Welkin platform Ã¢â‚¬â€ local + CI tasks.
# Prereqs (dev): timoni, yq, kubectl, cosign, k3d/k3s (for e2e).

.PHONY: lint build export-gates e2e genus-e2e-preflight

# Lint the Timoni bundle (CUE package compiles + instances valid).
lint:
	timoni bundle lint -f platform/welkin.bundle.cue

# Render the bundle to plain manifests (verifies the whole platform compiles).
build:
	timoni bundle build -f platform/welkin.bundle.cue > /tmp/welkin-manifests.yaml

# Derive the local gates/ collector config from the SAME rendered values, so
# the docker-compose smoke can't drift from prod. Requires yq.
export-gates: build
	yq 'select(.metadata.name=="collector") | .spec.values.config' \
		/tmp/welkin-manifests.yaml > gates/gate-2/collector/config.yaml
	@echo "wrote gates/gate-2/collector/config.yaml from rendered bundle"

# Certification gate on a k3s cluster (canonical flow + plane independence +
# isolation assertions). See genus-e2e/run.sh.
e2e:
	./genus-e2e/run.sh

# Full Genus E2E preflight: validates the exact CI execution surface without starting CI.
genus-e2e-preflight:
	./genus-e2e/preflight.sh
