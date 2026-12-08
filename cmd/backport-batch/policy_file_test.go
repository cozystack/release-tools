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
	"os"
	"path/filepath"
	"strings"
	"testing"
	"time"
)

// The policy file holds what the page's block held, read the same way and
// refused the same way, and an error names the file.
func TestParsePolicyFile(t *testing.T) {
	got, err := parsePolicyFile("# when each line started\n\nrelease-1.6: 2026-10-26\r\nbatch-only: 2026-10-20\nreleased-lines: 3\n", policyFile)
	if err != nil {
		t.Fatal(err)
	}
	if len(got.starts) != 1 || !got.starts["release-1.6"].Equal(time.Date(2026, 10, 26, 0, 0, 0, 0, time.UTC)) {
		t.Errorf("starts = %v, want release-1.6 on 2026-10-26", got.starts)
	}
	if !got.batchOnly.Equal(time.Date(2026, 10, 20, 0, 0, 0, 0, time.UTC)) || got.released != 3 {
		t.Errorf("batch-only %v, released %d; want 2026-10-20 and 3", got.batchOnly, got.released)
	}
	for name, data := range map[string]string{
		"empty":             "",
		"no batch-only day": "release-1.6: 2026-10-26\n",
		"a bad line":        "batch-only: 2026-10-26\nrelease 1.6 on 2026-10-26\n",
		"a quoted date":     "batch-only: \"2026-10-26\"\n",
		"a bad date":        "batch-only: 2026-10-26\nrelease-1.6: 2026-13-40\n",
		"listed twice":      "batch-only: 2026-10-26\nrelease-1.6: 2026-10-26\nrelease-1.6: 2026-10-27\n",
		"no released lines": "batch-only: 2026-10-26\nreleased-lines: 0\n",
		"nested":            "batch-only: 2026-10-26\nlines:\n  release-1.6: 2026-10-26\n",
		"a block fence":     policyFence + "\nbatch-only: 2026-10-26\n```\n",
	} {
		_, err := parsePolicyFile(data, policyFile)
		if err == nil || !strings.Contains(err.Error(), policyFile) {
			t.Errorf("%s: parsePolicyFile = %v, want an error naming %s", name, err, policyFile)
		}
	}
}

// A ref that has the policy file is read from it, whatever the page's block
// says; a ref without it is read from the block. A file that does not parse
// stops the run instead of falling back to the block.
func TestReadPolicyPrefersTheFile(t *testing.T) {
	f := newFixture(t)
	f.lines()
	f.pr(5, "fix(app): five", "", map[string]string{"app/five.txt": "5\n"})
	prepare := func() (*verdict, error) {
		t.Helper()
		f.git("fetch", "-q", "origin")
		l, _ := parseLine("release-1.1")
		b, err := (&app{gh: &fakeGH{}, stderr: &strings.Builder{}}).prepare(l)
		if err != nil {
			return nil, err
		}
		return b.find(5), nil
	}

	f.setPolicy("release-1.1: 2099-01-01\n")
	if v, err := prepare(); err != nil || v.rule != ruleBeforeStart {
		t.Fatalf("with the block alone #5 = %v, %v; want merged before the start", v, err)
	}

	f.squash(9001, "ci: keep the policy in its file", "", map[string]string{policyFile: "batch-only: " + batchOnlyDay + "\n"})
	if v, err := prepare(); err != nil || v.rule != 0 {
		t.Errorf("with a file that gives release-1.1 no start #5 = %v, %v; want it taken although the block still gives one", v, err)
	}

	f.squash(9002, "ci: break the policy file", "", map[string]string{policyFile: "batch-only: soon\n"})
	if _, err := prepare(); err == nil || !strings.Contains(err.Error(), policyFile) {
		t.Errorf("with a file that does not parse prepare = %v, want an error naming %s", err, policyFile)
	}
}

// policy reads the file it is given, or the policy file of the working tree,
// with no git and no GitHub, prints it with the lines newest first, and exits 2
// on a file that is missing or does not parse.
func TestPolicyCommand(t *testing.T) {
	f := newFixture(t)
	dir := t.TempDir()
	good := filepath.Join(dir, "good.yaml")
	if err := os.WriteFile(good, []byte("# starts\nrelease-1.9: 2026-12-01\nrelease-1.10: 2027-01-01\nbatch-only: 2026-10-26\n"), 0o600); err != nil {
		t.Fatal(err)
	}
	code, stdout, stderr := f.exec(nil, "policy", "--file", good)
	if want := "batch-only: 2026-10-26\nreleased-lines: 2\nrelease-1.10: 2027-01-01\nrelease-1.9: 2026-12-01\n"; code != 0 || stdout != want {
		t.Errorf("policy --file good = %d, %q (%s); want 0 and %q", code, stdout, stderr, want)
	}

	f.write(policyFile, "batch-only: 2026-10-27\nreleased-lines: 1\n")
	if code, stdout, stderr := f.exec(nil, "policy"); code != 0 || stdout != "batch-only: 2026-10-27\nreleased-lines: 1\n" {
		t.Errorf("policy in the working tree = %d, %q (%s)", code, stdout, stderr)
	}

	bad := filepath.Join(dir, "bad.yaml")
	if err := os.WriteFile(bad, []byte("batch-only: soon\n"), 0o600); err != nil {
		t.Fatal(err)
	}
	for _, args := range [][]string{
		{"policy", "--file", bad},
		{"policy", "--file", filepath.Join(dir, "missing.yaml")},
		{"policy", "--file", good, "extra"},
	} {
		if code, stdout, _ := f.exec(nil, args...); code != 2 || stdout != "" {
			t.Errorf("%v = %d, %q; want 2 and nothing printed", args, code, stdout)
		}
	}
}
