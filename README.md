# release-tools

Release tooling for [cozystack/cozystack](https://github.com/cozystack/cozystack) that is not part of the product it ships.

- [`cmd/backport-batch`](cmd/backport-batch/README.md) builds the automatic backport batch for a release line and gates a patch cut on it, by the rules of cozystack's [backport policy](https://github.com/cozystack/cozystack/blob/main/docs/release/backports.md).
- [`docs/backport-tasks`](docs/backport-tasks/README.md) are the maintainer tasks a batch leaves: resolving a deferred conflict, a failed batch CI. [`docs/backport-mechanics.md`](docs/backport-mechanics.md) explains the batch's mechanics.

## How cozystack uses it

cozystack/cozystack runs the composite actions here, each pinned to a commit of this repository:

- [`batch`](.github/actions/batch/action.yml) from cozystack's scheduled workflow, with the cozystack-backport App's token the workflow mints for cozystack alone (never the App's key), runs [`hack/backport-batch-scheduled.sh`](hack/backport-batch-scheduled.sh) in a checkout of cozystack;
- [`verify`](.github/actions/verify/action.yml) from cozystack's `pr-labeler.yaml` on every push to a batch pull request.
- [`policy`](.github/actions/policy/action.yml) on every cozystack pull request that changes `.github/backport-policy.yaml`, which parses the file the way the batch reads it.

The runner downloads this repository at the pinned commit, and each builds `backport-batch` from it, so the pin is the one version of the tool. Rule 4 asks cozystack's own `api-gate`, which stays in cozystack with the API it parses; the batch action builds it from cozystack's checkout.

## Development

```bash
go test ./...                        # with a stand-in api-gate; the cases that need the real one skip
BACKPORT_BATCH_API_GATE=/path/to/api-gate go test ./...   # all of them
bats hack/
```

A build of the real gate: `go build -o /path/to/api-gate ./cmd/api-gate` in a checkout of cozystack's `main`. CI runs the suite both ways, and weekly against cozystack's `main`.
