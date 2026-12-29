#!/usr/bin/env bats

load test_helper

REPO_ROOT="$(cd "$(dirname "${BATS_TEST_FILENAME:-$0}")/.." && pwd)"
PRESERVE="$REPO_ROOT/hack/changelog-preserve.sh"
VALIDATE="$REPO_ROOT/hack/validate-changelog.sh"
SELECT="$REPO_ROOT/hack/select-changelog-source.sh"

@test "the reviewer sees new examples of both accepted and rejected chart values" {
  python3 - "$REPO_ROOT/hack/generate-changelog.py" <<'PY'
import runpy
import sys
from unittest.mock import patch

cases = runpy.run_path(sys.argv[1])["validation_cases"]
diff = """+++ b/packages/extra/seaweedfs/tests/public_access_class_test.yaml
-  - it: rejects a name ending in -public
+  - it: accepts a name ending in -public without its base
+  - it: refuses a pool named public
+  - it: renders the default class"""
with patch.dict(cases.__globals__, output=lambda *args: diff):
    assert cases("old..new") == {
        "packages/extra/seaweedfs/tests/public_access_class_test.yaml": [
            "accepts a name ending in -public without its base", "refuses a pool named public"]}
PY
}

@test "an adapted batch pick carries the shipped diff and only its settings are required" {
  cd "$BATS_TEST_TMPDIR"
  python3 - "$REPO_ROOT/hack/generate-changelog.py" <<'PY'
import json
from pathlib import Path
import runpy
import sys
from unittest.mock import patch

generator = runpy.run_path(sys.argv[1])
changes = generator["changes"]
batch = '### Check these notes\r\n```backport-batch\r\n{"changed":[42]}\r\n```'
note = "```release-note\nBefore upgrading set app.newValue and app.keptValue.\n```"

def output(*args):
    if args[0] == "gh":
        if args[3] == "99":
            return batch
        return json.dumps({"author": {"login": "author"}, "body": note})
    if "--merges" in args:
        return ""
    if "log" in args:
        if args[-1] == "a^1..a^2":
            return "b fix(app): update values (#42)"
        return "a fix(backport): batch for release-1.8 (#99)"
    if "--name-only" in args:
        return "packages/apps/app/values.yaml"
    if "diff" in args:
        assert args[-2:] == ("b^1", "b")
        return "-app.newValue\n+app.keptValue"
    raise AssertionError(args)

with patch.dict(changes.__globals__, output=output):
    entries = list(changes("older..newer", scratch=Path(".")))
entry, = entries
assert Path(entry["changed_pick"]).read_bytes() == batch.encode()
assert "+app.keptValue" in Path(entry["source"]).read_text()
assert list(generator["upgrade_terms"](entries)) == ["app.keptValue"]
PY
}

@test "inventory only uses the Cozystack tag range" {
  python3 - "$REPO_ROOT/hack/generate-changelog.py" <<'PY'
from pathlib import Path
import runpy
import sys
from unittest.mock import patch

collect = runpy.run_path(sys.argv[1])["collect"]
def output(*args):
    if "--format=%ct" in args:
        return "123"
    assert args[0] == "git" and ("log" in args or "diff" in args), args
    assert "v1.8.0..v1.8.1-rc.1" in args, args
    return ""

with patch.dict(collect.__globals__, output=output, upgrade_context=lambda *a: {},
                chart_changes=lambda *a: []):
    data = collect("1.8.1", "v1.8.1-rc.1", Path("."))
    assert data["entries"] == []
    assert "tags" not in data
PY
}

@test "writer and reviewer inherit defaults and pass overrides to Copilot" {
  python3 - "$REPO_ROOT/hack/generate-changelog.py" <<'PY'
from pathlib import Path
import os
import runpy
import sys
import time
from unittest.mock import patch

call = runpy.run_path(sys.argv[1])["copilot"]
def check(model, effort, review=False):
    with patch("subprocess.run") as run:
        call("prompt", Path("result"), time.monotonic() + 10, review=review)
        args = run.call_args.args[0]
        assert args[1:5] == ["--model", model, "--reasoning-effort", effort]
        assert ("edit" in args) != review

with patch.dict(os.environ, CHANGELOG_MODEL="", CHANGELOG_REASONING_EFFORT=" ",
                CHANGELOG_REVIEW_MODEL="", CHANGELOG_REVIEW_REASONING_EFFORT=""):
    check("claude-opus-5.6", "high")
    os.environ.update(CHANGELOG_MODEL="writer", CHANGELOG_REASONING_EFFORT="medium")
    check("writer", "medium", True)
    os.environ.update(CHANGELOG_REVIEW_MODEL="reviewer", CHANGELOG_REVIEW_REASONING_EFFORT="low")
    check("reviewer", "low", True)
    check("writer", "medium")
PY
}

@test "generator rechecks corrections and rejects unresolved findings" {
  cd "$BATS_TEST_TMPDIR"
  python3 - "$REPO_ROOT/hack/generate-changelog.py" <<'PY'
import json
from pathlib import Path
import runpy
import subprocess
import sys
from unittest.mock import patch

generate = runpy.run_path(sys.argv[1])["main"]
path = Path("docs/changelogs/v1.8.1.md")
credit = "([**@author**](https://github.com/author) in #1)"
draft = f"""<!-- https://github.com/cozystack/cozystack/releases/tag/v1.8.1 -->
# v1.8.1
## Migration and Upgrades
* Needs data migration {credit}
https://github.com/cozystack/cozystack/compare/v1.8.0...v1.8.1
"""

def collect(*args):
    return {"range": "v1.8.0..v1.8.1-rc.1", "upgrade": {}, "charts": [],
            "entries": [{"repo": "cozystack", "release_note": "data migration", "credit": credit}]}

def copilot(prompt, destination, deadline, *, review=False):
    if review:
        destination.write_text(json.dumps({"findings": next(reports)}))
    elif path.exists():
        destination.write_text(draft)
    else:
        destination.write_text(draft.replace(credit, ""))

# Only the git diff needs a checkout. Run the real validator on every draft.
run = subprocess.run

def command(args, **kwargs):
    if args[0] != "git":
        return run(args, **kwargs)

with patch.dict(generate.__globals__, collect=collect, copilot=copilot,
                output=lambda *args: "same-sha"), patch("subprocess.run", command):
    reports = iter([[], []])
    debug = Path("success")
    generate("1.8.1", "v1.8.1-rc.1", False, debug)
    assert path.read_text() == (debug / "final.md").read_text() == draft
    assert (debug / "draft.md").read_text() != draft
    assert (debug / "revision-1.md").read_text() == draft
    assert json.loads((debug / "metadata.json").read_text())["status"] == "passed"
    for name in ("inventory/release.json", "inventory/upgrade.json", "inventory/templates.diff",
                 "prompts/generate.md", "prompts/review.md", "prompts/correct-1.md",
                 "prompts/recheck-1.md", "review.json", "corrections-1.json", "recheck-1.json"):
        assert (debug / name).is_file(), name
    path.unlink()
    reports = iter([["missing upgrade warning"]] * 4)
    try:
        generate("1.8.1", "v1.8.1-rc.1", False, "failed")
    except SystemExit as exc:
        assert "still fails verification" in str(exc)
    else:
        raise AssertionError("an unresolved review passed")
    meta = json.loads(Path("failed/metadata.json").read_text())
    assert meta["status"] == "failed" and "verification" in meta["reason"]
    assert meta["phases"][-1]["findings"] == 1
    assert Path("failed/recheck-3.json").is_file()
    assert not Path("failed/final.md").exists()
PY
}

# A bare "remote" plus a working clone, wired the way promote-rc.yaml sees them.
# Bats owns both repositories and removes them after the test.
make_fixture() {
  root="$1"
  mkdir -p "$root/remote" "$root/work"
  git init -q --bare "$root/remote"
  git init -q -b main "$root/work"
  (
    cd "$root/work"
    git config user.email ci@example.invalid
    git config user.name  CI
    git config commit.gpgsign false
    git remote add origin "$root/remote"
    mkdir -p docs/changelogs
    echo "seed" > README.md
    git add -A
    git commit -qm "seed"
    git -C "$root/remote" fetch -q "$root/work" HEAD:refs/heads/main
  )
}

# A changelog that hack/validate-changelog.sh accepts, so fixtures exercise the
# preserve path rather than tripping validation for unrelated reasons.
write_changelog() {
  dest="$1"; version="$2"
  mkdir -p "$(dirname "$dest")"
  cat > "$dest" <<EOF
<!--
https://github.com/cozystack/cozystack/releases/tag/v${version}
-->

# v${version} (2026-07-22)

Fixture changelog.

## Fixes

* **Something**: description ([**@someone**](https://github.com/someone) in #1).

**Full Changelog**: https://github.com/cozystack/cozystack/compare/v1.0.0...v${version}
EOF
}

# A changelog that hack/validate-changelog.sh REJECTS: header + release-link
# comment but no '## ' section and no compare link — the realistic shape of a
# truncated AI run or a botched hand-commit.
write_invalid_changelog() {
  dest="$1"; version="$2"
  mkdir -p "$(dirname "$dest")"
  cat > "$dest" <<EOF
<!--
https://github.com/cozystack/cozystack/releases/tag/v${version}
-->

# v${version} (2026-07-24)

Truncated fixture — no sections, no compare link.
EOF
}

@test "preserve: rescues a hand-written changelog from an existing staging branch" {
  tmp="$BATS_TEST_TMPDIR"
  make_fixture "$tmp"

  # A maintainer commits a changelog onto release-1.6.0 — the documented recovery
  # when generation fails.
  (
    cd "$tmp/work"
    git checkout -qb release-1.6.0
    write_changelog docs/changelogs/v1.6.0.md 1.6.0
    echo "HAND-WRITTEN MARKER" >> docs/changelogs/v1.6.0.md
    git add -A && git commit -qm "hand-written changelog"
    git -C "$root/remote" fetch -q "$root/work" HEAD:refs/heads/release-1.6.0
    git checkout -q main
    rm -f docs/changelogs/v1.6.0.md
  )

  out="$tmp/preserved.md"
  ( cd "$tmp/work" && "$PRESERVE" release-1.6.0 1.6.0 "$out" ) || {
    echo "preserve reported nothing to preserve, but the branch has a changelog" >&2
    exit 1
  }
  [ -s "$out" ] || { echo "preserve exited 0 but wrote no file" >&2; exit 1; }
  grep -q 'HAND-WRITTEN MARKER' "$out" || {
    echo "preserved file is not the maintainer's version" >&2; exit 1; }
}

@test "preserve: survives promote's full force-push rebuild cycle" {
  tmp="$BATS_TEST_TMPDIR"
  make_fixture "$tmp"

  (
    cd "$tmp/work"
    git checkout -qb release-1.6.0
    write_changelog docs/changelogs/v1.6.0.md 1.6.0
    echo "HAND-WRITTEN MARKER" >> docs/changelogs/v1.6.0.md
    git add -A && git commit -qm "hand-written changelog"
    git -C "$root/remote" fetch -q "$root/work" HEAD:refs/heads/release-1.6.0
    git checkout -q main
    rm -f docs/changelogs/v1.6.0.md
  )

  # Replay the exact sequence from `Prepare stable branch`: preserve, reset the
  # branch onto the rc tree (-B), restore, commit, force-push.
  (
    cd "$tmp/work"
    PRESERVED="$tmp/preserved"
    if "$PRESERVE" release-1.6.0 1.6.0 "$PRESERVED"; then :; else PRESERVED=""; fi
    git checkout -qB release-1.6.0 main
    if [ -n "$PRESERVED" ]; then
      mkdir -p docs/changelogs
      cp "$PRESERVED" docs/changelogs/v1.6.0.md
    fi
    git add -A
    git commit -qm "Prepare release v1.6.0" || true
    git -C "$root/remote" fetch -qf "$root/work" HEAD:refs/heads/release-1.6.0
  )

  # The maintainer's file must still be on the rebuilt remote branch.
  content="$( cd "$tmp/work" && git fetch -q origin release-1.6.0 && git show FETCH_HEAD:docs/changelogs/v1.6.0.md )"
  printf '%s\n' "$content" | grep -q 'HAND-WRITTEN MARKER' || {
    echo "The force-push rebuild destroyed the hand-written changelog — the exact" >&2
    echo "regression the preserve step exists to prevent." >&2
    exit 1
  }
}

@test "preserve: reports nothing to preserve for absent branch, absent file, empty file" {
  tmp="$BATS_TEST_TMPDIR"
  make_fixture "$tmp"

  # No such branch — the ordinary first-promotion case.
  ( cd "$tmp/work" && "$PRESERVE" release-9.9.9 9.9.9 "$tmp/a.md" ) && {
    echo "preserve claimed success for a branch that does not exist" >&2; exit 1; }
  [ ! -f "$tmp/a.md" ] || { echo "preserve wrote a file for a missing branch" >&2; exit 1; }

  # Branch exists, carries no changelog.
  (
    cd "$tmp/work"
    git checkout -qb release-1.7.0
    echo x > other.txt && git add -A && git commit -qm "no changelog"
    git -C "$root/remote" fetch -q "$root/work" HEAD:refs/heads/release-1.7.0
    git checkout -q main
  )
  ( cd "$tmp/work" && "$PRESERVE" release-1.7.0 1.7.0 "$tmp/b.md" ) && {
    echo "preserve claimed success for a branch with no changelog" >&2; exit 1; }

  # Branch exists, changelog is empty — must NOT be preserved, or it would
  # suppress generation while being useless as release notes.
  (
    cd "$tmp/work"
    git checkout -q release-1.7.0
    mkdir -p docs/changelogs && : > docs/changelogs/v1.7.0.md
    git add -A && git commit -qm "empty changelog"
    git -C "$root/remote" fetch -qf "$root/work" HEAD:refs/heads/release-1.7.0
    git checkout -q main
  )
  ( cd "$tmp/work" && "$PRESERVE" release-1.7.0 1.7.0 "$tmp/c.md" ) && {
    echo "preserve carried over an EMPTY changelog; it would suppress generation" >&2
    echo "and then publish as blank release notes." >&2
    exit 1
  }
  [ ! -f "$tmp/c.md" ] || { echo "preserve left an empty artefact behind" >&2; exit 1; }
  return 0
}

@test "pickup: changelog-preserve.sh fetches an rc-time changelog from the rc staging branch" {
  tmp="$BATS_TEST_TMPDIR"
  make_fixture "$tmp"

  # changelog-rc.yaml committed the changelog onto the rc staging branch
  # release-1.6.0-rc.2 at rc time (docs/changelogs/vX.Y.Z.md — the stable name).
  (
    cd "$tmp/work"
    git checkout -qb release-1.6.0-rc.2
    write_changelog docs/changelogs/v1.6.0.md 1.6.0
    echo "RC-TIME MARKER" >> docs/changelogs/v1.6.0.md
    git add -A && git commit -qm "docs: add changelog for v1.6.0"
    git -C "$root/remote" fetch -q "$root/work" HEAD:refs/heads/release-1.6.0-rc.2
    git checkout -q main
    rm -f docs/changelogs/v1.6.0.md
  )

  # The generation core (changelog-generate.yaml) does exactly this to COPY the
  # rc-time changelog into the deliverable path instead of regenerating it — it
  # runs `mkdir -p docs/changelogs` first (git prunes the emptied dir on the
  # `checkout main` above), so mirror that.
  out="$tmp/work/docs/changelogs/v1.6.0.md"
  ( cd "$tmp/work" && mkdir -p docs/changelogs && "$PRESERVE" release-1.6.0-rc.2 1.6.0 docs/changelogs/v1.6.0.md ) || {
    echo "pickup reported nothing to fetch, but the rc staging branch has a changelog" >&2
    exit 1
  }
  [ -s "$out" ] || { echo "pickup exited 0 but wrote no file" >&2; exit 1; }
  grep -q 'RC-TIME MARKER' "$out" || {
    echo "picked-up file is not the rc-time changelog" >&2; exit 1; }
  # And it must be publishable — the generation core validates it next.
  "$VALIDATE" "$out" 1.6.0 >/dev/null 2>&1 || {
    echo "picked-up changelog does not pass the validator" >&2; exit 1; }
}

# hack/select-changelog-source.sh is the validate-then-fall-through the reusable
# core delegates to. Execute it for real against the three cases that matter, so a
# regression (e.g. dropping a validation, or letting an invalid source win) is
# caught by outcome rather than by a grep that a dead block could satisfy.
@test "select-source: a valid rc-tag-tree changelog wins over the staging branch" {
  tmp="$BATS_TEST_TMPDIR"
  make_fixture "$tmp"

  # A DIFFERENT valid changelog on the rc staging branch, to prove the tag tree wins.
  (
    cd "$tmp/work"
    git checkout -qb release-1.6.0-rc.2
    write_changelog docs/changelogs/v1.6.0.md 1.6.0
    echo "BRANCH MARKER" >> docs/changelogs/v1.6.0.md
    git add -A && git commit -qm "branch changelog"
    git -C "$root/remote" fetch -q "$root/work" HEAD:refs/heads/release-1.6.0-rc.2
    git checkout -q main
    rm -f docs/changelogs/v1.6.0.md
  )
  # A valid changelog in the working tree (the rc tag tree).
  ( cd "$tmp/work" && write_changelog docs/changelogs/v1.6.0.md 1.6.0 && echo "TAG-TREE MARKER" >> docs/changelogs/v1.6.0.md )

  out="$( cd "$tmp/work" && "$SELECT" 1.6.0 release-1.6.0-rc.2 )" || { echo "select-source failed" >&2; exit 1; }
  src="$(printf '%s\n' "$out" | sed -n 's/^source=//p' | tail -n1)"
  [ "$src" = rc-tag ] || {
    echo "expected source=rc-tag; got '$src'. Full output:" >&2; printf '%s\n' "$out" | sed 's/^/  /' >&2; exit 1; }
  grep -q 'TAG-TREE MARKER' "$tmp/work/docs/changelogs/v1.6.0.md" || {
    echo "the rc-tag-tree changelog was not the one selected" >&2; exit 1; }
}

@test "select-source: an invalid rc-tag-tree changelog falls through to a valid staging branch" {
  tmp="$BATS_TEST_TMPDIR"
  make_fixture "$tmp"

  # A VALID changelog on the rc staging branch.
  (
    cd "$tmp/work"
    git checkout -qb release-1.6.0-rc.2
    write_changelog docs/changelogs/v1.6.0.md 1.6.0
    echo "BRANCH MARKER" >> docs/changelogs/v1.6.0.md
    git add -A && git commit -qm "branch changelog"
    git -C "$root/remote" fetch -q "$root/work" HEAD:refs/heads/release-1.6.0-rc.2
    git checkout -q main
    rm -f docs/changelogs/v1.6.0.md
  )
  # An INVALID changelog in the working tree — must be discarded, not win.
  ( cd "$tmp/work" && write_invalid_changelog docs/changelogs/v1.6.0.md 1.6.0 )

  out="$( cd "$tmp/work" && "$SELECT" 1.6.0 release-1.6.0-rc.2 )" || { echo "select-source failed" >&2; exit 1; }
  src="$(printf '%s\n' "$out" | sed -n 's/^source=//p' | tail -n1)"
  [ "$src" = rc-branch ] || {
    echo "expected source=rc-branch (invalid tag tree must fall through); got '$src'." >&2
    printf '%s\n' "$out" | sed 's/^/  /' >&2; exit 1; }
  printf '%s\n' "$out" | grep -q '::warning::' || {
    echo "no loud ::warning:: for the discarded invalid tag-tree changelog" >&2; exit 1; }
  grep -q 'BRANCH MARKER' "$tmp/work/docs/changelogs/v1.6.0.md" || {
    echo "the valid rc-staging-branch changelog was not copied into place" >&2; exit 1; }
}

@test "select-source: invalid in both the tag tree and the staging branch falls through to generate" {
  tmp="$BATS_TEST_TMPDIR"
  make_fixture "$tmp"

  # An INVALID changelog on the rc staging branch.
  (
    cd "$tmp/work"
    git checkout -qb release-1.6.0-rc.2
    write_invalid_changelog docs/changelogs/v1.6.0.md 1.6.0
    git add -A && git commit -qm "invalid branch changelog"
    git -C "$root/remote" fetch -q "$root/work" HEAD:refs/heads/release-1.6.0-rc.2
    git checkout -q main
    rm -f docs/changelogs/v1.6.0.md
  )
  # An INVALID changelog in the working tree too.
  ( cd "$tmp/work" && write_invalid_changelog docs/changelogs/v1.6.0.md 1.6.0 )

  out="$( cd "$tmp/work" && "$SELECT" 1.6.0 release-1.6.0-rc.2 )" || { echo "select-source failed" >&2; exit 1; }
  src="$(printf '%s\n' "$out" | sed -n 's/^source=//p' | tail -n1)"
  [ "$src" = none ] || {
    echo "expected source=none (both invalid -> generate); got '$src'." >&2
    printf '%s\n' "$out" | sed 's/^/  /' >&2; exit 1; }
  # Both discards must be reported loudly.
  [ "$(printf '%s\n' "$out" | grep -c '::warning::')" -eq 2 ] || {
    echo "expected exactly two ::warning:: lines (one per discarded invalid source)." >&2
    printf '%s\n' "$out" | sed 's/^/  /' >&2; exit 1; }
  # The invalid file must not be left behind to poison a later step.
  [ ! -f "$tmp/work/docs/changelogs/v1.6.0.md" ] || {
    echo "an invalid changelog was left on disk instead of being discarded" >&2; exit 1; }
}

# The validator is a script, not inline YAML, precisely so these tests can run
#    it. An earlier inline version asserted a `# Cozystack vX.Y.Z` header and a
#    20-line floor — both of which reject every PATCH changelog in the tree, and
#    the suite at the time was fully green while that shipped. Feed it the real
#    files and let them be the specification.
#
#    Scope note: only v1.3.0+ is asserted. Changelogs before that predate the
#    current documented process — v0.31 through v1.2.x carry no H1 at all — and
#    the validator never sees them, since it only ever runs on freshly generated
#    output. Holding it to a form the process no longer produces would be testing
#    history, not behaviour.
@test "the changelog validator accepts every changelog of the current era" {
  [ -n "${COZYSTACK_DIR:-}" ] || skip "set COZYSTACK_DIR to a Cozystack checkout"
  [ -x "$REPO_ROOT/hack/validate-changelog.sh" ] || {
    echo "hack/validate-changelog.sh missing or not executable" >&2; exit 1; }

  checked=0
  rejected=""
  for f in "$COZYSTACK_DIR"/docs/changelogs/v1.[3-9]*.md; do
    [ -f "$f" ] || continue
    base="$(basename "$f" .md)"
    version="${base#v}"
    checked=$((checked + 1))
    if ! "$REPO_ROOT/hack/validate-changelog.sh" "$f" "$version" >/dev/null 2>&1; then
      reason="$("$REPO_ROOT/hack/validate-changelog.sh" "$f" "$version" 2>&1 || true)"
      rejected="$rejected
  $base: $reason"
    fi
  done

  # Anti-vacuum: a glob that matches nothing would pass silently.
  [ "$checked" -ge 10 ] || {
    echo "Only $checked changelog(s) checked; expected at least 10. The glob broke" >&2
    echo "and this test is verifying nothing." >&2
    exit 1
  }

  [ -z "$rejected" ] || {
    echo "The validator rejects shipped changelogs — it would discard good AI output" >&2
    echo "and mislabel the promote PR as a generation failure:$rejected" >&2
    exit 1
  }
}

# Both header conventions are live: minors use `# Cozystack vX.Y.Z`, patches
#     use `# vX.Y.Z (date)`. Pin one of each so a future tightening cannot drop
#     the patch form, which is the more common release by roughly 5:1.
@test "the validator accepts both the minor and patch header conventions" {
  [ -n "${COZYSTACK_DIR:-}" ] || skip "set COZYSTACK_DIR to a Cozystack checkout"
  minor="$COZYSTACK_DIR/docs/changelogs/v1.5.0.md"   # '# Cozystack v1.5.0'
  patch="$COZYSTACK_DIR/docs/changelogs/v1.5.1.md"   # '# v1.5.1 (2026-06-23)', 19 lines

  for pair in "$minor:1.5.0" "$patch:1.5.1"; do
    f="${pair%:*}"; v="${pair##*:}"
    [ -f "$f" ] || { echo "fixture $f is gone; pick another of the same shape" >&2; exit 1; }
    "$REPO_ROOT/hack/validate-changelog.sh" "$f" "$v" >/dev/null 2>&1 || {
      echo "Validator rejected $(basename "$f") — a legitimate, shipped changelog." >&2
      "$REPO_ROOT/hack/validate-changelog.sh" "$f" "$v" 2>&1 >/dev/null | sed 's/^/    /' >&2
      exit 1
    }
  done

  # v1.5.1 is 19 lines. Any line-count floor at 20 or above silently rejects it.
  lines="$(wc -l < "$patch" | tr -d ' ')"
  [ "$lines" -lt 25 ] || {
    echo "v1.5.1 is now $lines lines — it was the short-patch fixture precisely" >&2
    echo "because it is 19. Pick a genuinely short changelog instead." >&2
    exit 1
  }
}

# The other half of the contract: what must be REJECTED. Without these the
#     validator could degenerate to `exit 0` and tests 9 and 10 would still pass.
@test "the changelog validator rejects unusable output" {
  [ -n "${COZYSTACK_DIR:-}" ] || skip "set COZYSTACK_DIR to a Cozystack checkout"
  tmp="$BATS_TEST_TMPDIR"

  printf '   \n\n  \n' > "$tmp/whitespace.md"
  if "$REPO_ROOT/hack/validate-changelog.sh" "$tmp/whitespace.md" 1.6.0 >/dev/null 2>&1; then
    echo "Validator accepted a whitespace-only file — it would publish as blank release notes." >&2
    exit 1
  fi

  : > "$tmp/empty.md"
  if "$REPO_ROOT/hack/validate-changelog.sh" "$tmp/empty.md" 1.6.0 >/dev/null 2>&1; then
    echo "Validator accepted an empty file." >&2; exit 1; fi

  if "$REPO_ROOT/hack/validate-changelog.sh" "$tmp/absent.md" 1.6.0 >/dev/null 2>&1; then
    echo "Validator accepted a nonexistent file." >&2; exit 1; fi

  # Truncated mid-stream: head intact, tail (the compare link) lost. This is the
  # realistic AI failure — a timeout or quota cutoff partway through the write.
  head -8 "$COZYSTACK_DIR/docs/changelogs/v1.5.1.md" > "$tmp/truncated.md"
  if "$REPO_ROOT/hack/validate-changelog.sh" "$tmp/truncated.md" 1.5.1 >/dev/null 2>&1; then
    echo "Validator accepted a truncated changelog — a fragment would be published" >&2
    echo "verbatim as the release body." >&2
    exit 1
  fi

  # Right shape, wrong version: a stale file left by a previous promotion, or a
  # changelog generated against the rc tag instead of the stable one.
  if "$REPO_ROOT/hack/validate-changelog.sh" "$COZYSTACK_DIR/docs/changelogs/v1.5.1.md" 1.6.0 >/dev/null 2>&1; then
    echo "Validator accepted v1.5.1's changelog as v1.6.0's release body." >&2
    exit 1
  fi
}

# Two content defects that reached a generated release body: an entry cut
#      off with an ellipsis before its attribution, which loses the operator
#      action PR authors put at the end of a release note, and a link to
#      cozystack.io/docs/next/, which the live site answers with 404. Each is
#      planted in a shipped changelog, so a rejection cannot come from broken
#      structure instead, and the reason must name the line and fit on one
#      line, since the workflows quote it into a ::warning:: or ::error::
#      annotation, which ends at the first newline. The near misses at the end
#      are shapes shipped changelogs carry.
@test "the changelog validator rejects truncated entries and docs/next links, and only those" {
  [ -n "${COZYSTACK_DIR:-}" ] || skip "set COZYSTACK_DIR to a Cozystack checkout"
  base="$COZYSTACK_DIR/docs/changelogs/v1.5.1.md"
  [ -f "$base" ] || { echo "fixture $base is gone; pick another shipped changelog" >&2; exit 1; }
  tmp="$BATS_TEST_TMPDIR"
  line=$(( $(wc -l < "$base") + 1 ))

  for bad in \
    'ellipsis|* **fix(app): restore the bucket**: The restore now carries the bucket, and the… ([**@someone**](https://github.com/someone) in #1)' \
    'ellipsis|* **fix(app): restore the bucket**: The restore now carries the bucket, and the... ([**@someone**](https://github.com/someone) in #1)' \
    'docs/next|Learn more in the [documentation](https://cozystack.io/docs/next/).' \
    'docs/next|Learn more in the [documentation](https://cozystack.io/docs/next).'
  do
    want="${bad%%|*}"; text="${bad#*|}"
    { cat "$base"; printf '%s\n' "$text"; } > "$tmp/bad.md"
    if "$REPO_ROOT/hack/validate-changelog.sh" "$tmp/bad.md" 1.5.1 >/dev/null 2>&1; then
      echo "Validator accepted a changelog carrying: $text" >&2
      exit 1
    fi
    reason="$("$REPO_ROOT/hack/validate-changelog.sh" "$tmp/bad.md" 1.5.1 2>&1 || true)"
    case "$reason" in
      *"$want"*"(line(s) $line)"*) ;;
      *) echo "Rejected '$text' without naming '$want' and line $line: $reason" >&2; exit 1 ;;
    esac
    [ "$(printf '%s\n' "$reason" | wc -l)" -eq 1 ] || {
      echo "The reason spans several lines, so a workflow annotation would carry only the first:" >&2
      printf '%s\n' "$reason" | sed 's/^/    /' >&2
      exit 1
    }
  done

  # The website source tree named in prose (v1.3.0), an ellipsis inside a
  # sentence (v1.4.0), a list closed with "..." right before the attribution,
  # and a versioned docs link.
  {
    cat "$base"
    printf '%s\n' \
      '* **[website] Trunk docs**: keeps a permanent `content/en/docs/next/` trunk ([**@someone**](https://github.com/someone) in cozystack/website#1)' \
      '* **feat(app): sizes**: the legacy names (`nano` … `2xlarge`) stay as aliases ([**@someone**](https://github.com/someone) in #2)' \
      '* **feat(app): plugins**: stages the reference plugins (bridge, macvlan, ...) ([**@someone**](https://github.com/someone) in #3)' \
      'Learn more in the [documentation](https://cozystack.io/docs/v1.5/operations/).'
  } > "$tmp/near.md"
  "$REPO_ROOT/hack/validate-changelog.sh" "$tmp/near.md" 1.5.1 >/dev/null 2>&1 || {
    echo "Validator rejected text that only resembles a truncated entry or a docs/next link:" >&2
    "$REPO_ROOT/hack/validate-changelog.sh" "$tmp/near.md" 1.5.1 2>&1 >/dev/null | sed 's/^/    /' >&2
    exit 1
  }
}

@test "diagnostics keep a partial draft on timeout without credentials or sibling files" {
  cd "$BATS_TEST_TMPDIR"
  python3 - "$REPO_ROOT/hack/generate-changelog.py" <<'PY'
import json
import os
from pathlib import Path
import runpy
import subprocess
import sys
from unittest.mock import patch

debug_class = runpy.run_path(sys.argv[1])["Diagnostics"]
def timeout(prompt, destination, deadline, *, review):
    destination.write_text("partial sample-secret")
    raise subprocess.TimeoutExpired(["copilot", "private-argument"], 1)

with patch.dict(os.environ, GH_TOKEN="sample-secret"), patch.dict(debug_class.run.__globals__, copilot=timeout):
    root = Path("archive")
    debug = debug_class(root, "1.8.1", "v1.8.1")
    try:
        with debug.phase("draft"):
            debug.run("generate", "prompt", Path("result"), 1, snapshot="draft.md")
    except subprocess.TimeoutExpired:
        pass
    else:
        raise AssertionError("timeout swallowed")
    Path("link").symlink_to("result")
    debug.copy(Path("link"), "link")
    assert not (root / "link").exists()
    assert (root / "draft.md").read_text() == "partial [redacted]"
    assert json.loads((root / "metadata.json").read_text())["reason"] == "TimeoutExpired"
    assert "private-argument" not in (root / "metadata.json").read_text()
PY
}
