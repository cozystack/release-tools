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
	"bytes"
	"errors"
	"fmt"
	"os"
	"os/exec"
	"path"
	"path/filepath"
	"slices"
	"strconv"
	"strings"
)

// Rule 4's API clause is the API review gate's own verdict: cozystack's
// cmd/api-gate, the binary api-review-gate.yaml runs there, asked about the
// trees of the original's first parent and of its merge, so a change the gate
// passes as additive or descriptive is no reason to hold a fix back. The gate
// stays with the API it parses; the batch runs a build of it from the main
// branch of the repository it batches for.

// apiGateEnv names the api-gate binary. Unset, api-gate is looked up on PATH.
const apiGateEnv = "BACKPORT_BATCH_API_GATE"

// apiGateSizeable is api-gate's exit code for a sizeable change. 0 is none;
// any other code is the gate failing.
const apiGateSizeable = 2

const (
	apiserverGo = "pkg/apiserver/apiserver.go"
	// api-gate reads an ApplicationDefinition wherever this matches, whatever
	// the file holds.
	cozyRDGlob = "packages/system/*-rd/cozyrds/*.yaml"
	// api-gate skips a YAML file larger than this; writing it would be wasted.
	apiFileLimit = 8 << 20
)

// apiYAMLRoots hold all YAML api-gate parses: the ApplicationDefinitions and
// every first-party CRD or APIService.
var apiYAMLRoots = []string{"packages", "internal"}

// apiInputs are what api-gate reads of a checkout: the YAML roots and the
// apiserver's storage registrations.
var apiInputs = append(slices.Clone(apiYAMLRoots), apiserverGo)

// apiMarkers are what api-gate looks for in a YAML file: it parses no other
// file that holds neither.
var apiMarkers = []string{"-e", "CustomResourceDefinition", "-e", "APIService"}

// apiVerdicts holds what the gate said of an original's merge, keyed by the
// gate's binary and the merge.
var apiVerdicts = map[string]string{}

// writeAPITree writes into dir what api-gate reads of commit's tree. The blobs
// come from ls-tree and cat-file rather than a checkout or git archive: no
// attribute filters or export rules apply, and a symlink is never followed out
// of the tree.
func writeAPITree(commit, dir string) error {
	out, err := git(append([]string{"ls-tree", "-r", "-z", "-l", "--full-tree", "--end-of-options", commit, "--"}, apiInputs...)...)
	if err != nil {
		return err
	}
	paths := map[string]string{}
	var blobs []string
	for _, entry := range splitNUL(out) {
		meta, name, ok := strings.Cut(entry, "\t")
		f := strings.Fields(meta)
		if !ok || len(f) != 4 {
			return fmt.Errorf("ls-tree %.12s: unreadable entry %q", commit, entry)
		}
		mode, kind, blob := f[0], f[1], f[2]
		size, _ := strconv.Atoi(f[3])
		ext := path.Ext(name)
		switch {
		case kind != "blob" || (mode != "100644" && mode != "100755"):
		case name != apiserverGo && ext != ".yaml" && ext != ".yml":
		case size > apiFileLimit:
		case checkSHA(blob) != nil || !filepath.IsLocal(filepath.FromSlash(name)):
			return fmt.Errorf("ls-tree %.12s: unreadable entry %q", commit, entry)
		default:
			paths[name] = blob
			blobs = append(blobs, blob)
		}
	}
	contents, err := readObjects(dedupe(blobs), "blob")
	if err != nil {
		return err
	}
	if err := os.MkdirAll(dir, 0o700); err != nil {
		return err
	}
	for name, blob := range paths {
		file := filepath.Join(dir, filepath.FromSlash(name))
		if err := os.MkdirAll(filepath.Dir(file), 0o700); err != nil {
			return err
		}
		if err := os.WriteFile(file, contents[blob], 0o600); err != nil {
			return err
		}
	}
	return nil
}

// apiGate is the api-gate binary to run.
func apiGate() (string, error) {
	if bin, ok := os.LookupEnv(apiGateEnv); ok {
		if bin == "" {
			return "", fmt.Errorf("%s is set and empty", apiGateEnv)
		}
		return bin, nil
	}
	bin, err := exec.LookPath("api-gate")
	if err != nil {
		return "", fmt.Errorf("rule 4 asks cozystack's api-gate: set %s, or put api-gate on PATH (go build ./cmd/api-gate in a checkout of cozystack main): %w", apiGateEnv, err)
	}
	return bin, nil
}

// askAPIGate runs the gate on two trees and says why it calls the change
// between them sizeable, or "" when it does not.
func askAPIGate(bin, base, head string) (string, error) {
	cmd := exec.Command(bin, "--base", base, "--head", head, "--format", "text")
	var stdout, stderr bytes.Buffer
	cmd.Stdout, cmd.Stderr = &stdout, &stderr
	err := cmd.Run()
	var exit *exec.ExitError
	switch {
	case err == nil:
		return "", nil
	case errors.As(err, &exit) && exit.ExitCode() == apiGateSizeable:
		return sizeableWhy(stdout.String())
	default:
		return "", fmt.Errorf("api-gate: %w: %s", err, strings.TrimSpace(stderr.String()))
	}
}

// sizeableWhy reads the gate's text report, a "<category>:" line followed by a
// "  - <finding>" line for each finding of it, category after category, into
// the first finding and how many more there are.
func sizeableWhy(report string) (string, error) {
	category, why, n := "", "", 0
	for _, line := range strings.Split(report, "\n") {
		switch {
		case strings.HasPrefix(line, "  - "):
			if n == 0 {
				why = category + ": " + strings.TrimPrefix(line, "  - ")
			}
			n++
		case line != "" && !strings.HasPrefix(line, " ") && strings.HasSuffix(line, ":"):
			category = strings.TrimSuffix(line, ":")
		}
	}
	if n == 0 {
		return "", fmt.Errorf("api-gate called the change sizeable and named no finding:\n%s", report)
	}
	if n > 1 {
		why += fmt.Sprintf(", and %d more", n-1)
	}
	return why, nil
}

// readsAPI reports whether the change reaches anything api-gate parses at
// either end. A change to anything else leaves both trees alike, so the gate is
// not asked. A binary file is searched as well, since api-gate reads one like
// any other; a file over its size limit is still asked about, which costs a
// run of the gate and changes no verdict.
func readsAPI(parent, merge string, changes []fileChange) (bool, error) {
	var yamls []string
	for _, c := range changes {
		p := c.path
		if p == apiserverGo {
			return true, nil
		}
		if ext := path.Ext(p); ext != ".yaml" && ext != ".yml" {
			continue
		}
		if !slices.ContainsFunc(apiYAMLRoots, func(root string) bool { return strings.HasPrefix(p, root+"/") }) {
			continue
		}
		if rd, _ := path.Match(cozyRDGlob, p); rd {
			return true, nil
		}
		yamls = append(yamls, p)
	}
	for _, rev := range []string{parent, merge} {
		found, err := grepFiles(rev, yamls, apiMarkers...)
		if err != nil || len(found) > 0 {
			return len(found) > 0, err
		}
	}
	return false, nil
}

// sizeableAPIChange says why the API review gate would call the original's
// change to the API sizeable, or "" when it would not.
func sizeableAPIChange(o *original) (string, error) {
	bin, err := apiGate()
	if err != nil {
		return "", err
	}
	key := bin + "\x00" + o.merge
	if why, ok := apiVerdicts[key]; ok {
		return why, nil
	}
	parent, err := resolve(o.merge + "^1")
	if err != nil {
		return "", err
	}
	dir, err := os.MkdirTemp("", "backport-batch-api-")
	if err != nil {
		return "", err
	}
	defer func() { _ = os.RemoveAll(dir) }()
	base, head := filepath.Join(dir, "base"), filepath.Join(dir, "head")
	if err := writeAPITree(parent, base); err != nil {
		return "", err
	}
	if err := writeAPITree(o.merge, head); err != nil {
		return "", err
	}
	why, err := askAPIGate(bin, base, head)
	if err != nil {
		return "", fmt.Errorf("the API change of %.12s: %w", o.merge, err)
	}
	apiVerdicts[key] = why
	return why, nil
}

func dedupe(list []string) []string {
	seen := map[string]bool{}
	var out []string
	for _, s := range list {
		if !seen[s] {
			seen[s] = true
			out = append(out, s)
		}
	}
	return out
}
