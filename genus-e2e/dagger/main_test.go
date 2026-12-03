package main

import (
	"encoding/json"
	"testing"
)

func TestRewriteKubeconfigRoutesThroughDaggerHostService(t *testing.T) {
	input := []byte(`{
		"apiVersion":"v1",
		"kind":"Config",
		"clusters":[{"name":"kind","cluster":{"server":"https://127.0.0.1:32768","certificate-authority-data":"Y2E="}}],
		"contexts":[{"name":"kind","context":{"cluster":"kind","user":"kind"}}],
		"current-context":"kind",
		"users":[{"name":"kind","user":{"client-certificate-data":"Y2VydA==","client-key-data":"a2V5"}}]
	}`)

	output, err := rewriteKubeconfig(input)
	if err != nil {
		t.Fatal(err)
	}
	var config map[string]any
	if err := json.Unmarshal(output, &config); err != nil {
		t.Fatal(err)
	}
	cluster := config["clusters"].([]any)[0].(map[string]any)["cluster"].(map[string]any)
	if got := cluster["server"]; got != "https://kubernetes:6443" {
		t.Fatalf("server = %v, want Dagger service address", got)
	}
	if got := cluster["tls-server-name"]; got != "kubernetes" {
		t.Fatalf("tls-server-name = %v, want kubernetes", got)
	}
	if got := cluster["certificate-authority-data"]; got != "Y2E=" {
		t.Fatalf("CA data changed: %v", got)
	}
	users := config["users"].([]any)
	user := users[0].(map[string]any)["user"].(map[string]any)
	if user["client-certificate-data"] != "Y2VydA==" || user["client-key-data"] != "a2V5" {
		t.Fatal("client credentials were not preserved")
	}
}

func TestRewriteKubeconfigRejectsAmbiguousClusters(t *testing.T) {
	input := []byte(`{"clusters":[{"cluster":{}},{"cluster":{}}]}`)
	if _, err := rewriteKubeconfig(input); err == nil {
		t.Fatal("expected multiple clusters to be rejected")
	}
}

func TestRewriteKubeconfigRejectsNonLoopbackAPI(t *testing.T) {
	input := []byte(`{"clusters":[{"name":"remote","cluster":{"server":"https://cluster.example:6443"}}]}`)
	if _, err := rewriteKubeconfig(input); err == nil {
		t.Fatal("expected non-loopback API endpoint to be rejected")
	}
}
