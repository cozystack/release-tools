# Changelog generation

Run the [local commands](../README.md#generate-a-changelog-locally) from a full Cozystack checkout at the upper tag. The action and the CLI use the same [generator](../hack/generate-changelog.py). It reads only cozystack/cozystack. A dependency release enters the changelog when Cozystack updates its pin. Website changes and releases in other repositories are outside the inventory.

A patch starts at the preceding patch. A minor starts at the preceding minor's .0 tag. The upper tag can be a release candidate. All published references use the stable version.

## Draft and review

The collector expands backport batches, resolves PR authors and records the shipped diff for a changed pick. It also collects chart versions, migration headers, upgrade warnings, documentation changes and validation examples. Use `--inventory` to print the data with source text inline and stop before drafting.

The [writer](../prompts/generate.md) uses the inventory and the checked-out files. The validator checks the release links, size, chart coverage, credits and required upgrade terms. A separate [review session](../prompts/review.md) runs the [full check](../prompts/check.md). The writer can [correct the draft](../prompts/correct.md) up to three times. Each revision goes through validation again. The reviewer [rechecks previous findings](../prompts/recheck.md) or repeats the full check when only validation failed. A failed run can leave a draft on disk. Check the exit status before using it.

## Model settings

Set these Actions repository variables in cozystack/cozystack or export the same environment variables locally. Empty values use the defaults.

| Variable | Default | Applies to |
| --- | --- | --- |
| `CHANGELOG_MODEL` | `claude-opus-5.6` | Draft and corrections |
| `CHANGELOG_REASONING_EFFORT` | `high` | Draft and corrections |
| `CHANGELOG_REVIEW_MODEL` | Writer model | Review and rechecks |
| `CHANGELOG_REVIEW_REASONING_EFFORT` | Writer effort | Review and rechecks |

## Diagnostics

Use `--debug-dir path` or `CHANGELOG_DEBUG_DIR` to save a run in a new directory. The Cozystack workflows upload it as `changelog-debug-vX.Y.Z` for seven days, including after a generation failure. Reusing an existing changelog skips generation and produces no diagnostics.

- `metadata.json` records the effective settings, phase timings, finding counts and failure reason. A process killed mid-phase can leave the status at `running`.
- `inventory/` holds the release and upgrade manifests, source texts and template diff. `prompts/` holds the rendered prompts.
- `draft.md`, `review.json`, numbered corrections, revisions and rechecks show what changed between attempts. Only a passing draft becomes `final.md`.

The archive contains source text and intermediate model output. Keep it separate from the release artifact.
