package main

import (
	"context"
	"encoding/json"
	"fmt"
	"net/url"
	"os"
	"os/exec"
	"path/filepath"
	"strconv"
	"strings"

	"dagger.io/dagger"
)

func requiredEnv(name string) (string, error) {
	value := os.Getenv(name)
	if value == "" {
		return "", fmt.Errorf("%s is required", name)
	}
	return value, nil
}

func rewriteKubeconfig(output []byte) ([]byte, error) {
	var config map[string]any
	if err := json.Unmarshal(output, &config); err != nil {
		return nil, fmt.Errorf("decode Kind kubeconfig: %w", err)
	}
	clusters, ok := config["clusters"].([]any)
	if !ok || len(clusters) != 1 {
		return nil, fmt.Errorf("expected one cluster in minified Kind kubeconfig")
	}
	entry, ok := clusters[0].(map[string]any)
	if !ok {
		return nil, fmt.Errorf("invalid cluster entry in Kind kubeconfig")
	}
	cluster, ok := entry["cluster"].(map[string]any)
	if !ok {
		return nil, fmt.Errorf("missing cluster configuration in Kind kubeconfig")
	}
	server, ok := cluster["server"].(string)
	if !ok {
		return nil, fmt.Errorf("missing API server address in Kind kubeconfig")
	}
	parsed, err := url.Parse(server)
	if err != nil || parsed.Scheme != "https" || parsed.Hostname() != "127.0.0.1" || parsed.Port() == "" {
		return nil, fmt.Errorf("expected a loopback HTTPS Kind API endpoint, got %q", server)
	}
	cluster["server"] = "https://kubernetes:6443"
	cluster["tls-server-name"] = "kubernetes"
	return json.Marshal(config)
}

func kubeconfigForDagger(ctx context.Context, path string) ([]byte, error) {
	cmd := exec.CommandContext(ctx, "kubectl", "config", "view", "--raw", "--minify", "-o", "json")
	cmd.Env = append(os.Environ(), "KUBECONFIG="+path)
	output, err := cmd.Output()
	if err != nil {
		return nil, fmt.Errorf("read Kind kubeconfig: %w", err)
	}
	return rewriteKubeconfig(output)
}

func exportDiagnostics(ctx context.Context, container *dagger.Container, reportDir string) error {
	diagnostics := container.WithExec([]string{"bash", "-euc", `
kubectl get pods -A -o wide > /tmp/genus-diagnostics.txt 2>&1 || true
kubectl get events -A --sort-by=.lastTimestamp 2>&1 | tail -250 >> /tmp/genus-diagnostics.txt || true
kubectl -n flux-system get ocirepository,kustomization -o wide >> /tmp/genus-diagnostics.txt 2>&1 || true
kubectl -n flux-system get ocirepository welkin -o yaml >> /tmp/genus-diagnostics.txt 2>&1 || true
kubectl -n flux-system get kustomization welkin-foundation welkin-infra welkin-apps -o yaml >> /tmp/genus-diagnostics.txt 2>&1 || true
kubectl get kafka,kafkatopic,kafkauser -A -o wide >> /tmp/genus-diagnostics.txt 2>&1 || true
kubectl get kafka,kafkatopic,kafkauser -A -o yaml >> /tmp/genus-diagnostics.txt 2>&1 || true
kubectl get clusters.postgresql.cnpg.io -A -o wide >> /tmp/genus-diagnostics.txt 2>&1 || true
kubectl get clusters.postgresql.cnpg.io -A -o yaml >> /tmp/genus-diagnostics.txt 2>&1 || true
kubectl get clickhouseinstallations.clickhouse.altinity.com -A -o wide >> /tmp/genus-diagnostics.txt 2>&1 || true
kubectl get clickhouseinstallations.clickhouse.altinity.com -A -o yaml >> /tmp/genus-diagnostics.txt 2>&1 || true
kubectl get validatingpolicies.policies.kyverno.io,mutatingpolicies.policies.kyverno.io -A -o wide >> /tmp/genus-diagnostics.txt 2>&1 || true
kubectl get validatingpolicies.policies.kyverno.io,mutatingpolicies.policies.kyverno.io -A -o yaml >> /tmp/genus-diagnostics.txt 2>&1 || true
kubectl get ciliumnetworkpolicy,ciliumclusterwidenetworkpolicy -A -o wide >> /tmp/genus-diagnostics.txt 2>&1 || true
kubectl get ciliumnetworkpolicy,ciliumclusterwidenetworkpolicy -A -o yaml >> /tmp/genus-diagnostics.txt 2>&1 || true
for namespace in kube-system flux-system cnpg-system welkin-system openmeter-system; do
  for pod in $(kubectl get pods -n "$namespace" -o name 2>/dev/null); do
    kubectl logs -n "$namespace" "$pod" --all-containers --tail=200 >> /tmp/genus-diagnostics.txt 2>&1 || true
  done
done
`})
	_, err := diagnostics.File("/tmp/genus-diagnostics.txt").Export(ctx, filepath.Join(reportDir, "diagnostics.txt"))
	return err
}

func run(ctx context.Context) error {
	kubeconfigPath, err := requiredEnv("KUBECONFIG")
	if err != nil {
		return err
	}
	apiPortText, err := requiredEnv("KIND_API_SERVER_PORT")
	if err != nil {
		return err
	}
	apiPort, err := strconv.Atoi(apiPortText)
	if err != nil || apiPort < 1 || apiPort > 65535 {
		return fmt.Errorf("invalid KIND_API_SERVER_PORT %q", apiPortText)
	}
	reportDir, err := requiredEnv("GENUS_E2E_REPORT_DIR")
	if err != nil {
		return err
	}
	if err := os.MkdirAll(reportDir, 0o755); err != nil {
		return fmt.Errorf("create report directory: %w", err)
	}
	kubeconfig, err := kubeconfigForDagger(ctx, kubeconfigPath)
	if err != nil {
		return err
	}

	client, err := dagger.Connect(ctx, dagger.WithLogOutput(os.Stderr))
	if err != nil {
		return fmt.Errorf("connect to Dagger Engine: %w", err)
	}
	defer client.Close()
	workspaceRoot, err := requiredEnv("GITHUB_WORKSPACE")
	if err != nil {
		return err
	}

	api := client.Host().Service(
		[]dagger.PortForward{{Frontend: 6443, Backend: apiPort}},
		dagger.HostServiceOpts{Host: "127.0.0.1"},
	)
	kindVersion, err := exec.CommandContext(ctx, "kind", "version").Output()
	if err != nil {
		return fmt.Errorf("read Kind CLI version: %w", err)
	}
	daggerVersion, err := exec.CommandContext(ctx, "dagger", "version").Output()
	if err != nil {
		return fmt.Errorf("read Dagger CLI version: %w", err)
	}
	workspace := client.Host().Directory(workspaceRoot, dagger.HostDirectoryOpts{
		Exclude:   []string{".git", "platform/export-values.tmp.sh"},
		Gitignore: true,
	})
	config := client.SetSecret("genus-e2e-kind-kubeconfig", string(kubeconfig))
	testDir := os.Getenv("GENUS_E2E_TEST_DIR")
	if testDir == "" {
		testDir = "/workspace/genus-e2e/chainsaw"
	}
	container := client.Container().
		From("golang:1.26.8-bookworm@sha256:abe4f87f354c4f6d7ee3fb11b241c6b6c24a32ca50a2ebcc30493a2168e14048").
		WithDirectory("/workspace", workspace).
		WithWorkdir("/workspace").
		WithExec([]string{"bash", "-euc", "apt-get update && apt-get install -y --no-install-recommends bash ca-certificates curl jq openssl python3 python3-pip python3-venv shellcheck tar gzip && rm -rf /var/lib/apt/lists/*"}).
		WithExec([]string{"go", "install", "github.com/kyverno/chainsaw@v0.2.15"}).
		WithExec([]string{"go", "install", "github.com/rhysd/actionlint/cmd/actionlint@v1.7.12"}).
		WithExec([]string{"bash", "-euc", `
set -euo pipefail
KUBECTL_VERSION=v1.32.8
curl -fsSL -o /tmp/kubectl "https://dl.k8s.io/release/${KUBECTL_VERSION}/bin/linux/amd64/kubectl"
curl -fsSL -o /tmp/kubectl.sha256 "https://dl.k8s.io/release/${KUBECTL_VERSION}/bin/linux/amd64/kubectl.sha256"
echo "$(cat /tmp/kubectl.sha256)  /tmp/kubectl" | sha256sum -c -
install -m 0755 /tmp/kubectl /usr/local/bin/kubectl
curl -fsSL -o /tmp/helm.tgz https://get.helm.sh/helm-v3.21.4-linux-amd64.tar.gz
echo "61f88ab166748cb19604d7884cb100ae9ccb13804ddeb98e08af167eacbb6a14  /tmp/helm.tgz" | sha256sum -c -
tar -xzf /tmp/helm.tgz -C /tmp
install -m 0755 /tmp/linux-amd64/helm /usr/local/bin/helm
curl -fsSL -o /tmp/flux.tgz https://github.com/fluxcd/flux2/releases/download/v2.8.0/flux_2.8.0_linux_amd64.tar.gz
echo "5339d6a6f85be36238480308458c86fc9a839821a80c7a55f1baf12151b47fd6  /tmp/flux.tgz" | sha256sum -c -
tar -xzf /tmp/flux.tgz -C /tmp flux
install -m 0755 /tmp/flux /usr/local/bin/flux
curl -fsSL -o /tmp/kyverno-cli.tgz https://github.com/kyverno/kyverno/releases/download/v1.19.2/kyverno-cli_v1.19.2_linux_x86_64.tar.gz
echo "357eaf1df8bc24ddd5a73979fadeaae6a032e8710f11af264229756e4956bf4a  /tmp/kyverno-cli.tgz" | sha256sum -c -
tar -xzf /tmp/kyverno-cli.tgz -C /tmp kyverno
install -m 0755 /tmp/kyverno /usr/local/bin/kyverno
python3 -m venv /opt/genus-venv
/opt/genus-venv/bin/pip install --disable-pip-version-check --no-cache-dir -r /workspace/genus-e2e/requirements.txt
`}).
		WithEnvVariable("PATH", "/go/bin:/usr/local/go/bin:/opt/genus-venv/bin:/usr/local/sbin:/usr/local/bin:/usr/sbin:/usr/bin:/sbin:/bin").
		WithServiceBinding("kubernetes", api).
		WithMountedSecret("/run/secrets/kubeconfig", config).
		WithEnvVariable("KUBECONFIG", "/run/secrets/kubeconfig").
		WithEnvVariable("KIND_VERSION", strings.TrimSpace(string(kindVersion))).
		WithEnvVariable("DAGGER_VERSION", strings.TrimSpace(string(daggerVersion))).
		WithEnvVariable("ARTIFACT", os.Getenv("ARTIFACT")).
		WithEnvVariable("ARTIFACT_SHA", os.Getenv("ARTIFACT_SHA")).
		WithEnvVariable("ARTIFACT_DIGEST", os.Getenv("ARTIFACT_DIGEST")).
		WithEnvVariable("GITHUB_SHA", os.Getenv("GITHUB_SHA")).
		WithEnvVariable("GITHUB_REF", os.Getenv("GITHUB_REF")).
		WithEnvVariable("GITHUB_REPOSITORY", os.Getenv("GITHUB_REPOSITORY")).
		WithEnvVariable("GITHUB_ACTOR", os.Getenv("GITHUB_ACTOR")).
		WithEnvVariable("GITHUB_RUN_ID", os.Getenv("GITHUB_RUN_ID")).
		WithEnvVariable("GITHUB_RUN_ATTEMPT", os.Getenv("GITHUB_RUN_ATTEMPT")).
		WithEnvVariable("GENUS_E2E_ARTIFACT_DIR", "/tmp/genus-e2e").
		WithExec([]string{"mkdir", "-p", "/tmp/genus-e2e"}).
		WithEnvVariable("GENUS_E2E_TEST_DIR", testDir)
	if token := os.Getenv("GITHUB_TOKEN"); token != "" {
		container = container.WithSecretVariable("GITHUB_TOKEN", client.SetSecret("github-token", token))
	}
	preflight := container.WithExec([]string{"bash", "-euc", `
python3 - <<'PY'
import json,os,platform,subprocess,boto3,duckdb
def version(*args): return subprocess.check_output(args,text=True).strip()
data={
  "dagger_cli":os.environ["DAGGER_VERSION"],
  "dagger_sdk":"0.21.12",
  "kind":os.environ["KIND_VERSION"],
  "go":version("go","version"),
  "chainsaw":version("chainsaw","version"),
  "kyverno":version("kyverno","version"),
	  "actionlint":version("actionlint","-version"),
	  "shellcheck":version("shellcheck","--version"),
  "kubectl":version("kubectl","version","--client","--output=yaml"),
  "helm":version("helm","version","--short"),
  "flux":version("flux","version","--client"),
  "python":platform.python_version(),
  "boto3":boto3.__version__,
  "duckdb":duckdb.__version__
}
json.dump(data,open("/tmp/tool-versions.json","w"),indent=2,sort_keys=True)
PY
	(cd /workspace/genus-e2e/dagger && go test ./...)
	kubectl cluster-info
    bash /workspace/genus-e2e/static-contract.sh
    bash /workspace/genus-e2e/scripts/test-wait-for-flux-kustomization.sh
chainsaw lint configuration -f /workspace/genus-e2e/chainsaw/config.yaml
kyverno test /workspace/genus-e2e/kyverno --warnings-as-errors --require-tests
bash /workspace/genus-e2e/scripts/check-kyverno-crb.sh
actionlint /workspace/.github/workflows/*.yaml
shellcheck -x /workspace/genus-e2e/run.sh /workspace/genus-e2e/probes.sh /workspace/genus-e2e/preflight.sh /workspace/genus-e2e/static-contract.sh /workspace/genus-e2e/scripts/*.sh
while IFS= read -r test_file; do
  chainsaw lint test -f "$test_file"
done < <(find /workspace/genus-e2e/chainsaw /workspace/genus-e2e/platform-smoke -name chainsaw-test.yaml -type f | sort)
`}, dagger.ContainerWithExecOpts{Expect: dagger.ReturnTypeAny})
	preflightOutput, err := preflight.CombinedOutput(ctx)
	if err != nil {
		return fmt.Errorf("read Dagger/Chainsaw preflight output: %w", err)
	}
	if err := os.WriteFile(filepath.Join(reportDir, "preflight.log"), []byte(preflightOutput), 0o644); err != nil {
		return fmt.Errorf("write preflight log: %w", err)
	}
	versionsExist, err := preflight.Exists(ctx, "/tmp/tool-versions.json")
	if err != nil {
		return fmt.Errorf("check tool versions: %w", err)
	}
	if versionsExist {
		if _, err := preflight.File("/tmp/tool-versions.json").Export(ctx, filepath.Join(reportDir, "tool-versions.json")); err != nil {
			return fmt.Errorf("export tool versions: %w", err)
		}
	}
	preflightExit, err := preflight.ExitCode(ctx)
	if err != nil {
		return fmt.Errorf("read preflight exit code: %w", err)
	}
	if preflightExit != 0 {
		if err := exportDiagnostics(ctx, preflight, reportDir); err != nil {
			fmt.Fprintf(os.Stderr, "warning: export preflight diagnostics: %v\n", err)
		}
		return fmt.Errorf("Dagger/Chainsaw preflight failed with exit code %d", preflightExit)
	}
	if !versionsExist {
		return fmt.Errorf("Dagger preflight passed without required tool-versions.json evidence")
	}

	testContainer := preflight.WithExec([]string{
		"chainsaw", "test", testDir,
		"--config", "/workspace/genus-e2e/chainsaw/config.yaml",
		"--kube-server", "https://kubernetes:6443",
		"--kube-tls-server-name", "kubernetes",
		"--report-format", "JUNIT-STEP",
		"--report-name", "chainsaw-junit",
		"--report-path", "/tmp",
	}, dagger.ContainerWithExecOpts{Expect: dagger.ReturnTypeAny})

	output, err := testContainer.CombinedOutput(ctx)
	if err != nil {
		return fmt.Errorf("read Chainsaw output: %w", err)
	}
	if err := os.WriteFile(filepath.Join(reportDir, "chainsaw.log"), []byte(output), 0o644); err != nil {
		return fmt.Errorf("write Chainsaw log: %w", err)
	}
	reportExists, err := testContainer.Exists(ctx, "/tmp/chainsaw-junit.xml")
	if err != nil {
		return fmt.Errorf("check Chainsaw JUnit report: %w", err)
	}
	if reportExists {
		if _, err := testContainer.File("/tmp/chainsaw-junit.xml").Export(ctx, filepath.Join(reportDir, "chainsaw-junit.xml")); err != nil {
			return fmt.Errorf("export Chainsaw JUnit report: %w", err)
		}
	}
	dataExists, err := testContainer.Exists(ctx, "/tmp/genus-e2e")
	if err != nil {
		return fmt.Errorf("check data-plane evidence: %w", err)
	}
	if dataExists {
		if _, err := testContainer.Directory("/tmp/genus-e2e").Export(ctx, filepath.Join(reportDir, "data-plane")); err != nil {
			return fmt.Errorf("export data-plane evidence: %w", err)
		}
	}

	exitCode, err := testContainer.ExitCode(ctx)
	if err != nil {
		return fmt.Errorf("read Chainsaw exit code: %w", err)
	}
	if exitCode == 0 && !reportExists {
		if err := exportDiagnostics(ctx, testContainer, reportDir); err != nil {
			fmt.Fprintf(os.Stderr, "warning: export diagnostics: %v\n", err)
		}
		return fmt.Errorf("Chainsaw passed without producing the required JUnit report")
	}
	if exitCode == 0 && testDir == "/workspace/genus-e2e/chainsaw" {
		certificationExists, err := testContainer.Exists(ctx, "/tmp/genus-e2e/certification.json")
		if err != nil {
			return fmt.Errorf("check certification evidence: %w", err)
		}
		if !certificationExists {
			if err := exportDiagnostics(ctx, testContainer, reportDir); err != nil {
				fmt.Fprintf(os.Stderr, "warning: export diagnostics: %v\n", err)
			}
			return fmt.Errorf("Genus E2E passed without producing certification.json")
		}
	}
	if exitCode != 0 {
		if err := exportDiagnostics(ctx, testContainer, reportDir); err != nil {
			fmt.Fprintf(os.Stderr, "warning: export diagnostics: %v\n", err)
		}
		return fmt.Errorf("Chainsaw failed with exit code %d", exitCode)
	}
	fmt.Print(output)
	return nil
}

func main() {
	if err := run(context.Background()); err != nil {
		fmt.Fprintln(os.Stderr, err)
		os.Exit(1)
	}
}
