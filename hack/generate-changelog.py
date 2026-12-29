#!/usr/bin/env python3
"""Collect release facts before asking Copilot to write the changelog."""

import argparse
from collections import defaultdict
from contextlib import contextmanager
import json
import os
import re
import subprocess
import sys
import tempfile
import time
from pathlib import Path
from string import Template

MODEL = "claude-opus-5.6"
PROMPTS = Path(__file__).resolve().parents[1] / "prompts"


def settings(review=False):
    def value(key, default):
        base = os.getenv("CHANGELOG_" + key, "").strip() or default
        return (os.getenv("CHANGELOG_REVIEW_" + key, "").strip() or base) if review else base

    return {"model": value("MODEL", MODEL), "effort": value("REASONING_EFFORT", "high")}


def output(*args):
    return subprocess.check_output(args, text=True).strip()


def release_note(body):
    blocks = re.findall(r"^```release-note[ \t]*\n(.*?)^```[ \t]*$", body.replace("\r\n", "\n"), re.M | re.S)
    return "\n".join(b.strip() for b in blocks if b.strip().lower() not in ("none", "n/a"))


def changed_picks(body):
    # The batch record names original PRs, not the commits on the release line.
    record = re.search(r"^```backport-batch\n(.+?)\n```", body.replace("\r\n", "\n"), re.M | re.S)
    if not record:
        return set()
    return {str(n) for n in json.loads(record[1]).get("changed", [])}


def changes(span, *, scratch, batch=None, seen=None, changed=()):
    history = output("git", "log", "--first-parent", "--format=%H %s", span).splitlines()
    if seen is None:
        seen = set()
        # Stacked PRs can land through another PR's second parent. Visit them
        # after expanding batches so a pick keeps its backport attribution.
        merges = output("git", "log", "--merges", "--format=%H %s", span)
        history.extend(line for line in merges.splitlines()
                       if re.search(r"\(#\d+\)$|^[0-9a-f]+ Merge pull request #", line))
    for line in history:
        sha, subject = line.split(" ", 1)
        if sha in seen:
            continue
        seen.add(sha)
        if subject == "Merge commit from fork":
            yield from changes(f"{sha}^1..{sha}^2", scratch=scratch, seen=seen)
            continue
        match = re.search(r"\(#(\d+)\)$|^Merge pull request #(\d+)\b", subject)
        number = match[match.lastindex] if match else None
        if subject.startswith("fix(backport): batch"):
            if not number:
                raise ValueError(f"Missing batch number in {subject}")
            body = output("gh", "pr", "view", number, "-R", "cozystack/cozystack",
                          "--json", "body", "--jq", ".body")
            (scratch / f"batch-{number}.md").write_text(body)
            yield from changes(f"{sha}^1..{sha}^2", scratch=scratch, batch=number,
                               seen=seen, changed=changed_picks(body))
            continue

        paths = output("git", "diff", "--name-only", f"{sha}^1", sha).splitlines()
        if subject.startswith("chore(release): promote "):
            continue
        if all(p.startswith((".github/workflows/", "docs/changelogs/", "packages/core/testing/"))
               or p.endswith((".bats", "_test.go")) for p in paths):
            continue
        title = re.sub(r"^\[Backport [^]]+\] ", "", subject)
        if re.match(r"^(ci:|test(\([^)]+\))?:|\w+\((ci|tests?|testing)\):)", title) and all(
                p == "Makefile" or p.startswith(("hack/", "docs/", ".github/")) for p in paths):
            continue

        backport = batch
        if batch and not number:
            # A revert of a revert restores the original change, not the intervening PR.
            message = output("git", "show", "-s", "--format=%b", sha)
            revert = re.search(r"^This reverts commit ([0-9a-f]{7,40})\b", message, re.M)
            if revert:
                reverted = output("git", "show", "-s", "--format=%b", revert[1])
                restored = re.search(r"^Reverts #(\d+)\b", reverted, re.M)
                if restored:
                    number = restored[1]
        if number and not batch:
            body = output("git", "show", "-s", "--format=%b", sha)
            original = re.search(r"(?im)^backport of #(\d+)\b", body)
            if original:
                backport, number = number, original[1]
            elif subject.startswith("[Backport ") and len(output("git", "show", "-s", "--format=%P", sha).split()) == 2:
                # Some release-only ports carry several independently numbered picks.
                picks_span = f"{sha}^1..{sha}^2"
                picks = output("git", "log", "--first-parent", "--format=%s", picks_span)
                if len(re.findall(r"\(#\d+\)$", picks, re.M)) > 1:
                    yield from changes(picks_span, scratch=scratch, batch=number, seen=seen)
                    continue

        if number:
            pr = json.loads(output("gh", "pr", "view", number, "-R", "cozystack/cozystack",
                                   "--json", "author,body"))
            author = pr["author"]["login"]
            body = pr["body"] or ""
            ref = f"#{number}"
        else:
            body = output("git", "show", "-s", "--format=%b", sha)
            author = output("gh", "api", f"repos/cozystack/cozystack/commits/{sha}",
                            "--jq", ".author.login // empty")
            ref = f"cozystack/cozystack@{sha[:12]}"
        if backport:
            ref += f", backport #{backport}"
        if not author:
            raise ValueError(f"No author for {ref}")
        if author.endswith("[bot]"):
            author = "app/" + author.removesuffix("[bot]")
        profile = author.replace("app/", "apps/", 1)
        credit = f"([**@{author}**](https://github.com/{profile}) in {ref})"
        source = scratch / f"cozystack-{sha}.md"
        note = release_note(body)
        extra = {}
        if number in changed:
            diff = output("git", "diff", "--no-color", f"{sha}^1", sha)
            body += f"\n\n## Release-line diff (see batch-{batch}.md, Check these notes)\n\n{diff}"
            # A setting from main can be absent on the release line.
            added = "\n".join(line for line in diff.splitlines() if line.startswith("+"))
            extra = {"changed_pick": f"batch-{batch}.md",
                     "shipped_terms": [term for term in note_terms(note) if term in added]}
        source.write_text(body)
        yield {"repo": "cozystack", "sha": sha, "subject": subject, "credit": credit,
               "source": source.name, "release_note": note, **extra,
               "paths": paths}


def chart_changes(previous, upper):
    def version(tag, path):
        manifest = output("git", "show", f"{tag}:{path}")
        return subprocess.check_output(["yq", ".version", "-"], input=manifest, text=True).strip()

    diff = output("git", "diff", "--name-status", "--no-renames", previous, upper,
                  "--", "packages/*/charts/*/Chart.yaml")
    for line in diff.splitlines():
        status, path = line.split("\t")
        old = None if status == "A" else version(previous, path)
        new = None if status == "D" else version(upper, path)
        if old != new:
            yield {"name": Path(path).parent.name, "old": old, "new": new}


def upgrade_context(previous, upper, entries):
    def target(tag):
        values = output("git", "show", f"{tag}:packages/core/platform/values.yaml")
        return int(subprocess.check_output(["yq", ".migrations.targetVersion", "-"],
                                           input=values, text=True))

    start, end = target(previous), target(upper)
    migrations = []
    for number in range(start, end):
        path = f"packages/core/platform/images/migrations/migrations/{number}"
        header = []
        for line in output("git", "show", f"{upper}:{path}").splitlines():
            if line and not line.startswith("#"):
                break
            header.append(line)
        migrations.append({"path": path, "header": "\n".join(header)})

    # Author dates on cherry-picks can predate the change they supersede.
    order = output("git", "rev-list", "--topo-order", "--reverse", f"{previous}..{upper}")
    by_sha = {item["sha"]: item for item in entries}
    touched = defaultdict(list)
    warnings = []
    for sha in order.splitlines():
        if sha not in by_sha:
            continue
        item = by_sha[sha]
        paths = item.pop("paths")
        for path in paths:
            if not path.endswith((".snap", "_test.go", ".bats")) and "/tests/" not in path:
                touched[path].append(sha)
        note = item["release_note"]
        if item.get("changed_pick") or "!:" in item["subject"] or re.search(
                r"upgrade|upgrading|must\b|action required|migration|no longer|"
                r"refus|before |already |existing |irrevers|lost\b|delet|rollout|restart", note, re.I):
            warnings.append({"sha": sha, "subject": item["subject"], "note": note,
                             "changed_pick": item.get("changed_pick")})
    for item in entries:
        item.pop("paths", None)
    return {"targetVersions": [start, end], "migrations": migrations, "warnings": warnings,
            "sharedPaths": {path: commits for path, commits in touched.items() if len(commits) > 1}}


def validation_cases(span):
    # A rule about a suffix can have a different result for the literal name.
    # Index new examples so the reviewer can look up their inputs and assertions.
    diff = output("git", "diff", "--no-color", "--no-renames", "-U0", span,
                  "--", ":(glob)packages/*/*/tests/*_test.yaml")
    cases = defaultdict(list)
    path = None
    for line in diff.splitlines():
        if line.startswith("diff --git "):
            path = None
        elif line.startswith("+++ b/"):
            path = line[6:]
        elif path and re.match(r"^\+\s*-\s+it:\s+.*\b(accept|allow|reject|refuse)s?\b", line, re.I):
            cases[path].append(line.split("it:", 1)[-1].strip())
    return cases


def collect(version, upper, scratch):
    major, minor, patch = map(int, version.split("."))
    previous = f"v{major}.{minor}.{patch-1}" if patch else f"v{major}.{minor-1}.0"
    span = f"{previous}..{upper}"
    entries = list(changes(span, scratch=scratch))
    upgrade = upgrade_context(previous, upper, entries)
    upgrade["validationCases"] = validation_cases(span)
    documents = output("git", "diff", "--name-only", "-G^#+ .*([Uu]pgrad|[Mm]igrat)", span,
                       "--", ":(glob)packages/*/*/README.md", ":(glob)docs/**/*.md",
                       ":(exclude)docs/changelogs").splitlines()
    upgrade["documents"] = {}
    for index, path in enumerate(documents):
        diff = scratch / f"upgrade-{index}.diff"
        diff.write_text(output("git", "diff", "--no-color", span, "--", path))
        upgrade["documents"][path] = diff.name
    return {"range": span, "upgrade": upgrade, "charts": list(chart_changes(previous, upper)),
            "entries": entries}


def credits(line):
    # A grouped bullet can credit several authors, or several PRs by one author.
    pattern = r"(\[\*\*@[^]]+\]\(https://github.com/[^)]+\)) in (.+?)(?=, \[\*\*@|\))"
    for author, refs in re.findall(pattern, line):
        for ref in re.split(r"(?:, | and )(?=cozystack/|#)", refs):
            yield f"({author} in {ref})"


def upgrade_terms(entries):
    # Keep migration warnings and the actual setting names in the operator checklist.
    for item in entries:
        yield from item.get("shipped_terms", note_terms(item["release_note"]))


def note_terms(note):
    if "data migration" in note.lower():
        yield "data migration"
    # A reviewer can miss an override when the default upgrade path works.
    for sentence in re.split(r"(?<=[.!?])\s+", note):
        if re.search(r"\bbefore (?:the |you )?upgrad|\bto (?:go ahead|proceed)\b|"
                     r"\bmust (?:now )?(?:set|add|configure|enable|disable)\b", sentence, re.I):
            yield from re.findall(r"\b(?:[a-z][\w-]*\.)+[a-z]\w*[A-Z]\w*\b", sentence)
    for clause in re.split(r"(?<=[.!?,;])\s+", note):
        warning = re.search(r"must exist|turns? off certificate|skip certificate verification", clause, re.I)
        if warning:
            names = re.findall(r"\b[a-z]+[A-Z]\w*\b", clause[:warning.start()])
            if names:
                yield names[-1]


def verify(path, version, facts):
    validator = Path(__file__).with_name("validate-changelog.sh")
    result = subprocess.run(["bash", validator, path, version],
                            text=True, capture_output=True)
    if result.returncode:
        return [result.stderr]
    text = path.read_text()
    expected = {item["credit"] for item in facts["entries"]}
    errors = []
    previous, upper = facts["range"].split("..")
    if upper != f"v{version}" and upper in text:
        errors.append(f"Replace the candidate tag {upper} with v{version}")
    for chart in facts["charts"]:
        if chart["name"].lower() not in text.lower():
            errors.append(f"Include the chart change: {chart}")
    upgrades = "\n".join(section for section in re.split(r"^## ", text, flags=re.M)[1:]
                         if re.match(r"\W*(migration and upgrades|breaking changes)", section, re.I))
    for term in sorted(set(upgrade_terms(facts["entries"]))):
        if term.lower() not in upgrades.lower():
            errors.append(f"Explain the release-note warning about {term} in the upgrade section")
    if f"/compare/{previous}...v{version}" not in text:
        errors.append(f"Compare against {previous}")
    for line in text.splitlines():
        if not line.startswith(("* ", "- ")):
            continue
        for credit in credits(line):
            if credit not in expected:
                errors.append(f"Unexpected or duplicate attribution: {credit}")
            else:
                expected.remove(credit)
    errors.extend(f"Missing entry for {credit}" for credit in sorted(expected))
    if path.stat().st_size > 100000:
        errors.append("Shorten the draft to 100000 UTF-8 bytes or less without losing credits or upgrade warnings")
    return errors


def render(name, **values):
    return Template((PROMPTS / f"{name}.md").read_text()).substitute(values)


class Diagnostics:
    def __init__(self, directory, version, upper):
        self.root = Path(directory) if directory else None
        self.metadata = dict(version=version, upper=upper, writer=settings(), reviewer=settings(True),
                             phases=[], status="running")
        if self.root:
            self.root.mkdir(parents=True)
            self.flush()

    def save(self, name, content):
        if self.root:
            path = self.root / name
            path.parent.mkdir(parents=True, exist_ok=True)
            for key in ("GH_TOKEN", "GITHUB_TOKEN", "COPILOT_GITHUB_TOKEN"):
                if token := os.getenv(key):
                    content = content.replace(token, "[redacted]")
            path.write_text(content)

    def copy(self, path, name):
        if self.root and path.is_file() and not path.is_symlink():
            self.save(name, path.read_text(errors="replace"))

    def run(self, name, prompt, destination, deadline, *, review=False, snapshot=None):
        self.save(f"prompts/{name}.md", prompt)
        try:
            copilot(prompt, destination, deadline, review=review)
        finally:
            self.copy(destination, snapshot or destination.name)

    def flush(self):
        self.save("metadata.json", json.dumps(self.metadata, indent=2))

    @contextmanager
    def phase(self, name):
        start = time.monotonic()
        print(f"Starting {name}", flush=True)
        record = {"name": name}
        self.metadata["phases"].append(record)
        self.flush()
        try:
            yield record
        except BaseException as exc:
            # Subprocess exceptions can contain the entire command line.
            reason = type(exc).__name__
            if isinstance(exc, SystemExit):
                reason = str(exc)
            elif isinstance(exc, subprocess.CalledProcessError):
                reason += f" (exit {exc.returncode})"
            self.metadata.update(status="failed", reason=reason)
            raise
        finally:
            record["seconds"] = round(time.monotonic() - start, 1)
            self.flush()
            print(f"{name} took {record['seconds']}s", flush=True)


def copilot(prompt, destination, deadline, *, review=False):
    remaining = deadline - time.monotonic()
    if remaining <= 0:
        sys.exit("Changelog time budget exhausted")
    config = settings(review)
    args = ["copilot", "--model", config["model"], "--reasoning-effort", config["effort"],
            "--no-auto-update", "--sync-session=off", "--disable-builtin-mcps",
            "--no-ask-user", "--no-custom-instructions", "--silent", "--prompt", prompt,
            "--allow-tool", f"write({destination.resolve()})",
            "--available-tools", "view", "glob", "grep", "create"]
    if not review:
        args.append("edit")
    subprocess.run(args, stdin=subprocess.DEVNULL, check=True, timeout=remaining)


def review_draft(path, scratch, deadline, debug, attempt, previous):
    name = f"recheck-{attempt}" if attempt else "review"
    report = scratch / f"{name}.json"
    task = render("recheck", feedback=previous) if previous else render("check")
    prompt = render("review", task=task, draft=path, scratch=scratch, report=report)
    debug.run(name, prompt, report, deadline, review=True)
    findings = json.loads(report.read_text())["findings"]
    if not isinstance(findings, list) or not all(isinstance(s, str) and s.strip() for s in findings):
        sys.exit("Invalid changelog review report")
    print(f"Review findings: {len(findings)}", flush=True)
    return findings


def main(version, upper, inventory, debug_dir=None):
    if not re.fullmatch(r"\d+\.\d+\.\d+", version) or not re.fullmatch(
            rf"v{re.escape(version)}(?:-rc\.\d+)?", upper):
        sys.exit("Expected X.Y.Z and its matching stable or release candidate tag")
    deadline = time.monotonic() + (60 if version.endswith(".0") else 30) * 60
    path = Path(f"docs/changelogs/v{version}.md")
    if not inventory and path.exists() and path.stat().st_size:
        sys.exit(f"Refusing to overwrite {path}")
    with tempfile.TemporaryDirectory(dir=".") as tmp:
        scratch = Path(tmp)
        if inventory:
            facts = collect(version, upper, scratch)
            for path, name in facts["upgrade"]["documents"].items():
                facts["upgrade"]["documents"][path] = (scratch / name).read_text()
            facts["batches"] = {p.name: p.read_text() for p in scratch.glob("batch-*.md")}
            for item in facts["entries"]:
                item["body"] = (scratch / item.pop("source")).read_text()
            print(json.dumps(facts, indent=2))
            return
        if output("git", "rev-parse", "HEAD") != output("git", "rev-parse", f"refs/tags/{upper}^{{commit}}"):
            sys.exit(f"Check out {upper} before generating the changelog")
        path.parent.mkdir(parents=True, exist_ok=True)
        debug = Diagnostics(debug_dir or os.getenv("CHANGELOG_DEBUG_DIR"), version, upper)
        with debug.phase("collection"):
            facts = collect(version, upper, scratch)
            # The reviewer cannot run git to compare old and new pod templates.
            with (scratch / "templates.diff").open("w") as diff:
                subprocess.run(["git", "diff", "--no-color", facts["range"], "--",
                                "packages/*/*/templates/*"], stdout=diff, check=True)
            (scratch / "upgrade.json").write_text(json.dumps(facts.pop("upgrade"), indent=2))
            manifest = scratch / "release.json"
            manifest.write_text(json.dumps(facts, indent=2))
            for pattern in ("release.json", "upgrade.json", "*.diff", "*.md"):
                for source in scratch.glob(pattern):
                    debug.copy(source, "inventory/" + source.name)
        with debug.phase("draft"):
            terms = sorted(set(upgrade_terms(facts["entries"])))
            prompt = render("generate", draft=path, version=version, span=facts["range"],
                            scratch=scratch, terms=", ".join(terms) or "none required")
            debug.run("generate", prompt, path, deadline, snapshot="draft.md")
        previous = None
        max_corrections = 3
        for attempt in range(max_corrections + 1):
            with debug.phase(f"recheck-{attempt}" if attempt else "review") as record:
                errors = verify(path, version, facts)
                record["errors"] = len(errors)
                findings = review_draft(path, scratch, deadline, debug, attempt, previous) if path.is_file() else []
                record["findings"] = len(findings)
                if not findings and not errors:
                    debug.copy(path, "final.md")
                    debug.metadata["status"] = "passed"
                    return
                feedback = scratch / f"corrections-{attempt + 1}.json"
                feedback.write_text(json.dumps(errors + findings, indent=2))
                debug.copy(feedback, feedback.name)
                if attempt == max_corrections:
                    print(*errors, *findings, sep="\n", file=sys.stderr)
                    sys.exit("Changelog still fails verification after corrections")

            with debug.phase(f"correction-{attempt + 1}"):
                correction = prompt + "\n" + render("correct", feedback=feedback)
                debug.run(f"correct-{attempt + 1}", correction, path, deadline,
                          snapshot=f"revision-{attempt + 1}.md")
                previous = feedback if findings else None


if __name__ == "__main__":
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("--inventory", action="store_true")
    parser.add_argument("--debug-dir", help="Save diagnostics in a new directory")
    parser.add_argument("version")
    parser.add_argument("upper")
    main(**vars(parser.parse_args()))
