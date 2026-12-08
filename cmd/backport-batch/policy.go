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
	"regexp"
	"sort"
	"strconv"
	"strings"
	"time"
)

// policyFile holds the data of the policy the batch applies: when each line
// started under it, the batch-only day and how many released lines the batch
// runs for. It is read on the ref the run pins.
const policyFile = ".github/backport-policy.yaml"

// policyPage is the page that describes the policy. A ref without policyFile
// keeps the same data in the page's backport-policy block, which is where it
// lived first, so the block is read there instead.
const policyPage = "docs/release/backports.md"

const policyFence = "```backport-policy"

var (
	policyLineRE     = regexp.MustCompile(`^(release-\d+\.\d+|` + batchOnlyKey + `):[ \t]*(\d{4}-\d{2}-\d{2})[ \t]*$`)
	policyReleasedRE = regexp.MustCompile(`^` + releasedKey + `:[ \t]*(\d+)[ \t]*$`)
)

const (
	// batchOnlyKey names the day from which the batch is the only way onto a
	// line, so that from then on only its picks show what a line carries.
	batchOnlyKey = "batch-only"
	// releasedKey names how many of the lines that have shipped a stable
	// release the batch runs for, the newest of them; defaultReleased when
	// the block does not say.
	releasedKey     = "released-lines"
	defaultReleased = 2
)

// The rule 2 types and the scopes that never go into a patch release.
var (
	takenTypes     = []string{"fix", "security"}
	excludedScopes = []string{"deps"}
)

// starts maps a release line to the day it started under the policy. A line
// that is not listed started at its fork point from main.
type starts map[string]time.Time

// policy is what the backport-policy block says: when each line started, the
// batch-only day, and how many released lines the batch runs for.
type policy struct {
	starts    starts
	batchOnly time.Time
	released  int
}

// parsePolicy reads the one backport-policy block of the page, which holds
// what parsePolicyFile reads from policyFile.
func parsePolicy(page string) (*policy, error) {
	var blocks [][]string
	var cur []string
	in := false
	for _, ln := range splitLines(page) {
		t := strings.TrimSpace(ln)
		switch {
		case !in && t == policyFence:
			in, cur = true, nil
		case in && t == "```":
			in = false
			blocks = append(blocks, cur)
		case in:
			cur = append(cur, t)
		}
	}
	if in {
		return nil, fmt.Errorf("%s: the %s block is not closed", policyPage, policyFence)
	}
	if len(blocks) != 1 {
		return nil, fmt.Errorf("%s holds %d %s blocks, not one", policyPage, len(blocks), policyFence)
	}
	return parsePolicyLines(blocks[0], policyPage+"'s "+policyFence+" block")
}

// parsePolicyFile reads the policy file: a line per release line,
// `release-X.Y: YYYY-MM-DD`, exactly one `batch-only: YYYY-MM-DD`, at most one
// `released-lines: N`, and comments starting with #. It is read line by line
// rather than as YAML, so a key listed twice is refused instead of the last
// one silently winning.
func parsePolicyFile(data, source string) (*policy, error) {
	var lines []string
	for _, ln := range splitLines(data) {
		lines = append(lines, strings.TrimSpace(ln))
	}
	return parsePolicyLines(lines, source)
}

func splitLines(s string) []string {
	return strings.Split(strings.ReplaceAll(s, "\r\n", "\n"), "\n")
}

// parsePolicyLines reads the policy's lines, trimmed; source names where they
// came from in errors.
func parsePolicyLines(lines []string, source string) (*policy, error) {
	out := &policy{starts: starts{}, released: defaultReleased}
	seen := map[string]bool{}
	for _, t := range lines {
		if t == "" || strings.HasPrefix(t, "#") {
			continue
		}
		if m := policyReleasedRE.FindStringSubmatch(t); m != nil {
			n, err := strconv.Atoi(m[1])
			switch {
			case err != nil || n < 1:
				return nil, fmt.Errorf("%s: %s is %q, not a number of lines", source, releasedKey, m[1])
			case seen[releasedKey]:
				return nil, fmt.Errorf("%s: %s is listed twice", source, releasedKey)
			}
			seen[releasedKey], out.released = true, n
			continue
		}
		m := policyLineRE.FindStringSubmatch(t)
		if m == nil {
			return nil, fmt.Errorf("%s: %q is not `release-X.Y: YYYY-MM-DD`, `%s: YYYY-MM-DD` or `%s: N`", source, t, batchOnlyKey, releasedKey)
		}
		day, err := time.Parse(time.DateOnly, m[2])
		if err != nil {
			return nil, fmt.Errorf("%s: %q is not a date: %w", source, m[2], err)
		}
		if seen[m[1]] {
			return nil, fmt.Errorf("%s: %s is listed twice", source, m[1])
		}
		seen[m[1]] = true
		if m[1] == batchOnlyKey {
			out.batchOnly = day
			continue
		}
		if _, err := parseLine(m[1]); err != nil {
			return nil, fmt.Errorf("%s: %w", source, err)
		}
		out.starts[m[1]] = day
	}
	if !seen[batchOnlyKey] {
		return nil, fmt.Errorf("%s gives no %s day", source, batchOnlyKey)
	}
	return out, nil
}

// readPolicy reads the policy at commit: policyFile when the commit has it,
// else the block in policyPage.
func readPolicy(commit string) (*policy, error) {
	listed, err := git("ls-tree", "--name-only", "--end-of-options", commit, "--", policyFile)
	if err != nil {
		return nil, fmt.Errorf("reading the policy at %.12s: %w", commit, err)
	}
	if strings.TrimSpace(listed) == policyFile {
		data, err := git("show", "--end-of-options", commit+":"+policyFile)
		if err != nil {
			return nil, fmt.Errorf("reading the policy at %.12s: %w", commit, err)
		}
		return parsePolicyFile(data, policyFile)
	}
	page, err := git("show", "--end-of-options", commit+":"+policyPage)
	if err != nil {
		return nil, fmt.Errorf("reading the policy at %.12s: %w", commit, err)
	}
	return parsePolicy(page)
}

// policyCheck reads a policy file the way run, check, fold and lines read
// policyFile, with no git and no GitHub, and prints what it says. It is how a
// change to the file is checked before it reaches main.
func (a *app) policyCheck(args []string) int {
	fs := a.flags("policy")
	file := fs.String("file", policyFile, "the policy file to read")
	if err := parse(fs, args); err != nil {
		return 2
	}
	data, err := os.ReadFile(*file)
	if err != nil {
		return a.fail(err)
	}
	pol, err := parsePolicyFile(string(data), *file)
	if err != nil {
		return a.fail(err)
	}
	var lines []line
	for name := range pol.starts {
		l, _ := parseLine(name)
		lines = append(lines, l)
	}
	sort.Slice(lines, func(i, j int) bool { return lines[j].less(lines[i]) })
	_, _ = fmt.Fprintf(a.stdout, "%s: %s\n%s: %d\n", batchOnlyKey, pol.batchOnly.Format(time.DateOnly), releasedKey, pol.released)
	for _, l := range lines {
		_, _ = fmt.Fprintf(a.stdout, "%s: %s\n", l.branch(), pol.starts[l.branch()].Format(time.DateOnly))
	}
	return 0
}
