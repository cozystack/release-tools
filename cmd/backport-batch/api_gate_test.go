/*
Copyright 2026 The Cozystack Authors.

Licensed under the Apache License, Version 2.0 (the "License");
you may not use this file except in compliance with the License.
You may obtain a copy of the License at

    http://www.apache.org/licenses/LICENSE-2.0

Unless required by applicable law or agreed to in writing, software
distributed under the License is distributed on an "AS IS" BASIS,
WITHOUT WARRANTIES OR CONDITIONS OF ANY KIND, either express or implied.
See the License for the specific language governing permissions and
limitations under the License.
*/

package main

import (
	"fmt"
	"os"
	"path/filepath"
	"strings"
	"testing"
)

// fakeAPIGate is set when the tests run against the stand-in TestMain writes,
// which calls nothing sizeable, rather than against cozystack's api-gate.
var fakeAPIGate bool

// TestMain points rule 4 at a stand-in for api-gate unless
// BACKPORT_BATCH_API_GATE already names a gate. The stand-in calls no change
// sizeable, which is also what the real gate says of every tree these tests
// build that a test does not mark with needAPIGate. The CI job that builds
// cozystack's api-gate sets the variable, so the tests that need the gate's
// own verdicts run there.
func TestMain(m *testing.M) {
	if _, ok := os.LookupEnv(apiGateEnv); ok {
		os.Exit(m.Run())
	}
	dir, err := os.MkdirTemp("", "backport-batch-api-gate-")
	if err != nil {
		fmt.Fprintln(os.Stderr, err)
		os.Exit(2)
	}
	bin := writeGate(dir, 0, "No sizeable API changes detected.", "")
	if err := os.Setenv(apiGateEnv, bin); err != nil {
		fmt.Fprintln(os.Stderr, err)
		os.Exit(2)
	}
	fakeAPIGate = true
	code := m.Run()
	_ = os.RemoveAll(dir)
	os.Exit(code)
}

// needAPIGate skips a test that needs cozystack's api-gate when only the
// stand-in is there.
func needAPIGate(t *testing.T) {
	t.Helper()
	if fakeAPIGate {
		t.Skipf("needs cozystack's api-gate: set %s to a build of its cmd/api-gate", apiGateEnv)
	}
}

// writeGate writes a stand-in for api-gate into dir that prints stdout and
// stderr and exits with code.
func writeGate(dir string, code int, stdout, stderr string) string {
	bin := filepath.Join(dir, "api-gate")
	script := fmt.Sprintf("#!/bin/sh\ncat <<'OUT'\n%s\nOUT\ncat >&2 <<'ERR'\n%s\nERR\nexit %d\n", stdout, stderr, code)
	if err := os.WriteFile(bin, []byte(script), 0o755); err != nil {
		panic(err)
	}
	return bin
}

// The gate's exit code decides: 0 is no sizeable change, 2 a sizeable one
// whose first finding and count become the reason, anything else a failure
// that stops the rule rather than passing the original.
func TestAskAPIGate(t *testing.T) {
	report := "Sizeable API change detected:\n\n" +
		"New resource:\n  - Other others — new (packages/system/other-rd/cozyrds/other.yaml)\n\n" +
		"Breaking change to existing API:\n  - Demo [v1alpha1] spec: field \"size\" was removed — x (y)\n  - Demo [v1alpha1] spec: z — x (y)\n"
	cases := []struct {
		name    string
		code    int
		stdout  string
		stderr  string
		want    string
		wantErr string
	}{
		{name: "nothing sizeable", stdout: "No sizeable API changes detected."},
		{name: "one finding", code: 2, stdout: "Sizeable API change detected:\n\nNew API group:\n  - extra.cozystack.io added — a (b)\n", want: "New API group: extra.cozystack.io added — a (b)"},
		{name: "three findings in two categories", code: 2, stdout: report, want: "New resource: Other others — new (packages/system/other-rd/cozyrds/other.yaml), and 2 more"},
		{name: "sizeable with no finding", code: 2, stdout: "Sizeable API change detected:\n", wantErr: "named no finding"},
		{name: "the gate failing", code: 1, stderr: "api-gate: loading base snapshot: no API", wantErr: "loading base snapshot: no API"},
	}
	for _, tc := range cases {
		t.Run(tc.name, func(t *testing.T) {
			bin := writeGate(t.TempDir(), tc.code, tc.stdout, tc.stderr)
			got, err := askAPIGate(bin, t.TempDir(), t.TempDir())
			if tc.wantErr != "" {
				if err == nil || !strings.Contains(err.Error(), tc.wantErr) {
					t.Fatalf("askAPIGate = %q, %v; want an error with %q", got, err, tc.wantErr)
				}
				return
			}
			if err != nil || got != tc.want {
				t.Errorf("askAPIGate = %q, %v; want %q", got, err, tc.want)
			}
		})
	}
}

// The gate is asked with the arguments cmd/api-gate takes, the base tree first.
func TestAskAPIGateArguments(t *testing.T) {
	dir := t.TempDir()
	args := filepath.Join(dir, "args")
	bin := filepath.Join(dir, "api-gate")
	if err := os.WriteFile(bin, []byte("#!/bin/sh\nprintf '%s\\n' \"$@\" > "+args+"\n"), 0o755); err != nil {
		t.Fatal(err)
	}
	if _, err := askAPIGate(bin, "/b", "/h"); err != nil {
		t.Fatal(err)
	}
	got, err := os.ReadFile(args)
	if err != nil {
		t.Fatal(err)
	}
	if want := "--base\n/b\n--head\n/h\n--format\ntext\n"; string(got) != want {
		t.Errorf("api-gate got %q, want %q", got, want)
	}
}

// A gate named and empty is refused; one named is used whatever PATH holds.
func TestAPIGateBinary(t *testing.T) {
	t.Setenv(apiGateEnv, "")
	if _, err := apiGate(); err == nil || !strings.Contains(err.Error(), "set and empty") {
		t.Errorf("apiGate with %s empty = %v, want a refusal", apiGateEnv, err)
	}
	t.Setenv(apiGateEnv, "/opt/api-gate")
	t.Setenv("PATH", "")
	if bin, err := apiGate(); err != nil || bin != "/opt/api-gate" {
		t.Errorf("apiGate = %q, %v; want /opt/api-gate", bin, err)
	}
}
