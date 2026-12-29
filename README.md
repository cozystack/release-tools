# release-tools
Release tooling for [cozystack/cozystack](https://github.com/cozystack/cozystack) that is not part of the product it ships.

- [`cmd/backport-batch`](cmd/backport-batch/README.md) builds the automatic backport batch for a release line and gates a patch cut on it, by the rules of cozystack's [backport policy](https://github.com/cozystack/cozystack/blob/main/docs/release/backports.md).
- [`docs/backport-tasks`](docs/backport-tasks/README.md) are the maintainer tasks a batch leaves: resolving a deferred conflict, a failed batch CI. [`docs/backport-mechanics.md`](docs/backport-mechanics.md) explains the batch's mechanics.

- [Changelog generation](docs/changelog.md) covers the Cozystack inventory, [model settings](docs/changelog.md#model-settings) and [diagnostics](docs/changelog.md#diagnostics). The [generator](hack/generate-changelog.py) collects the inventory and checks the draft against it. A separate Copilot session reviews upgrade instructions against the shipped files.

## How cozystack uses it

cozystack/cozystack runs the composite actions here, each pinned to a commit of this repository:

- [`changelog`](.github/actions/changelog/action.yml) exposes this checkout as the `root` output for source selection, preservation and validation. With `version`, `upper`, `read-token` and `copilot-token` it also generates a draft in the caller's checkout.
- [`batch`](.github/actions/batch/action.yml) from cozystack's scheduled workflow, with the cozystack-backport App's token the workflow mints for cozystack alone (never the App's key), runs [`hack/backport-batch-scheduled.sh`](hack/backport-batch-scheduled.sh) in a checkout of cozystack;
- [`verify`](.github/actions/verify/action.yml) from cozystack's `pr-labeler.yaml` on every push to a batch pull request.
- [`policy`](.github/actions/policy/action.yml) on every cozystack pull request that changes `.github/backport-policy.yaml`, which parses the file the way the batch reads it.

The three backport actions build `backport-batch` from the pinned commit. Rule 4 asks cozystack's own `api-gate`, which stays in cozystack with the API it parses.

## Generate a changelog locally

Run from a full Cozystack checkout at the upper tag with the release tags available. Use Python 3.10+, Git, Bash, yq v4, authenticated gh and Copilot CLI 1.0.129. Point `RELEASE_TOOLS` at this repository. For a stable tag, pass `v1.8.1` instead of the candidate tag.

```bash
python3 "$RELEASE_TOOLS/hack/generate-changelog.py" --inventory 1.8.1 v1.8.1-rc.1
python3 "$RELEASE_TOOLS/hack/generate-changelog.py" 1.8.1 v1.8.1-rc.1
```

The first command prints the inventory without invoking Copilot. The second writes `docs/changelogs/v1.8.1.md` and refuses to overwrite an existing nonempty file. A failed review can leave a draft on disk. Use it only after a successful exit. The generator allows up to three rounds of corrections within 30 minutes for a patch or 60 minutes for a minor.

## Development

```bash
go test ./...                        # with a stand-in api-gate; the cases that need the real one skip
BACKPORT_BATCH_API_GATE=/path/to/api-gate go test ./...   # all of them
COZYSTACK_DIR=/path/to/cozystack bats hack/  # includes the tests against shipped changelogs
```

A build of the real gate: `go build -o /path/to/api-gate ./cmd/api-gate` in a checkout of cozystack's `main`. CI runs the suite both ways, and weekly against cozystack's `main`.
