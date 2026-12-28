#!/usr/bin/env bats
# Tests for hack/backport-batch-scheduled.sh, the scheduled backport batch, and
# for the action that runs it, .github/actions/batch/action.yml.
#
# The backport-batch binary is stubbed through BACKPORT_BATCH: every call is
# recorded with the tokens gh would see and the api-gate it was handed, `lines`
# answers with $STUB_LINES, and a subcommand fails for the line named in
# $STUB_FAIL_<subcommand>.
#
# Run with: bats hack/backport-batch-scheduled.bats

load test_helper

SCRIPT="${BATS_TEST_DIRNAME}/backport-batch-scheduled.sh"
ACTION="${BATS_TEST_DIRNAME}/../.github/actions/batch/action.yml"

setup() {
  strict_setup
  export TMPDIR="$BATS_TEST_TMPDIR"
  export CALLS="${BATS_TEST_TMPDIR}/calls"
  export BACKPORT_BATCH="${BATS_TEST_TMPDIR}/backport-batch"
  cat > "$BACKPORT_BATCH" <<'EOF'
#!/usr/bin/env bash
printf 'GH_TOKEN=%s GITHUB_TOKEN=%s %s\n' "${GH_TOKEN-unset}" "${GITHUB_TOKEN-unset}" "$*" >> "$CALLS"
printf '%s\n' "${BACKPORT_BATCH_API_GATE-unset}" >> "$CALLS.gate"
line=${3:-}
case "$1" in
  lines) printf '%s\n' $STUB_LINES ;;
  run) [ "${STUB_FAIL_run:-}" != "$line" ] || exit 2 ;;
  check) [ "${STUB_FAIL_check:-}" != "$line" ] || exit 1 ;;
  notify)
    [ "${STUB_FAIL_notify:-}" != "$line" ] || exit 2
    echo "$line: something waits"
    ;;
esac
EOF
  chmod +x "$BACKPORT_BATCH"
  export STUB_LINES="release-1.7 release-1.6"
  unset STUB_FAIL_run STUB_FAIL_check STUB_FAIL_notify
  unset BACKPORT_ALERT_TEAM GITHUB_STEP_SUMMARY GH_TOKEN
  export GITHUB_TOKEN=job-token
  export BACKPORT_BATCH_TOKEN=batch-token
  export BACKPORT_BATCH_API_GATE=/opt/stub/api-gate
  : > "$CALLS"
  : > "$CALLS.gate"
}

# The calls recorded, without the token fields.
calls() {
  sed 's/^GH_TOKEN=[^ ]* GITHUB_TOKEN=[^ ]* //' "$CALLS"
}

@test "runs, checks and reports each line, newest first, pushing with the batch's token alone" {
  run "$SCRIPT"
  [ "$status" -eq 0 ]
  [ "$(calls)" = "lines
run --line release-1.7 --continue --push
check --line release-1.7
notify --line release-1.7 --push
run --line release-1.6 --continue --push
check --line release-1.6
notify --line release-1.6 --push" ]
  # Every call sees the batch's token, and the job's token is gone.
  [ "$(grep -c '^GH_TOKEN=batch-token GITHUB_TOKEN=unset ' "$CALLS")" -eq 7 ]
}

@test "a dry run pushes, opens and comments nothing, and needs no token" {
  unset BACKPORT_BATCH_TOKEN
  run "$SCRIPT" --dry-run
  [ "$status" -eq 0 ]
  if grep -q -- '--push' "$CALLS"; then
    echo "a dry run passed --push:"; cat "$CALLS"
    false
  fi
  [ "$(calls | grep -c '^run --line release-.* --continue$')" -eq 2 ]
  [ "$(calls | grep -c '^notify --line release-.*[0-9]$')" -eq 2 ]
}

@test "--no-workflow-files reaches run alone, and an unknown argument stops the script" {
  run "$SCRIPT" --no-workflow-files
  [ "$status" -eq 0 ]
  [ "$(calls | grep -c '^run --line release-.* --continue --no-workflow-files --push$')" -eq 2 ]
  if calls | grep -v '^run ' | grep -q -- '--no-workflow-files'; then
    echo "the flag reached another command:"; calls
    false
  fi

  : > "$CALLS"
  run "$SCRIPT" --dry-run --no-workflow-files
  [ "$status" -eq 0 ]
  [ "$(calls | grep -c '^run --line release-.* --continue --no-workflow-files$')" -eq 2 ]

  : > "$CALLS"
  run "$SCRIPT" --no-workflows
  [ "$status" -eq 2 ]
  [ ! -s "$CALLS" ]
}

@test "without BACKPORT_BATCH_TOKEN it stops before anything, even with the job's token" {
  unset BACKPORT_BATCH_TOKEN
  run "$SCRIPT"
  [ "$status" -eq 2 ]
  [[ "$output" == *"BACKPORT_BATCH_TOKEN is empty"* ]]
  [ ! -s "$CALLS" ]
}

@test "outside a worktree of the repository it stops before anything" {
  export GIT_CEILING_DIRECTORIES="$BATS_TEST_TMPDIR"
  mkdir "$BATS_TEST_TMPDIR/elsewhere"
  cd "$BATS_TEST_TMPDIR/elsewhere"
  run "$SCRIPT"
  [ "$status" -eq 2 ]
  [[ "$output" == *"not in a worktree of the repository"* ]]
  [ ! -s "$CALLS" ]
}

@test "every call is handed the api-gate the run was given, or the one on PATH" {
  run "$SCRIPT"
  [ "$status" -eq 0 ]
  [ "$(sort -u "$CALLS.gate")" = "/opt/stub/api-gate" ]
  [ "$(wc -l < "$CALLS.gate")" -eq 7 ]

  unset BACKPORT_BATCH_API_GATE
  mkdir "$BATS_TEST_TMPDIR/bin"
  printf '#!/bin/sh\n' > "$BATS_TEST_TMPDIR/bin/api-gate"
  chmod +x "$BATS_TEST_TMPDIR/bin/api-gate"
  : > "$CALLS.gate"
  PATH="$BATS_TEST_TMPDIR/bin:$PATH" run "$SCRIPT"
  [ "$status" -eq 0 ]
  [ "$(sort -u "$CALLS.gate")" = "$BATS_TEST_TMPDIR/bin/api-gate" ]
}

@test "without a backport-batch binary it stops before anything" {
  unset BACKPORT_BATCH
  PATH=/usr/bin:/bin run "$SCRIPT"
  [ "$status" -eq 2 ]
  [[ "$output" == *"put backport-batch on PATH"* ]]
  [ ! -s "$CALLS" ]
}

@test "the team is mentioned only when BACKPORT_ALERT_TEAM is set" {
  export BACKPORT_ALERT_TEAM=cozystack/maintainers
  run "$SCRIPT"
  [ "$status" -eq 0 ]
  [ "$(calls | grep -c '^notify --line release-.* --mention cozystack/maintainers --push$')" -eq 2 ]

  export BACKPORT_ALERT_TEAM=
  : > "$CALLS"
  run "$SCRIPT"
  [ "$status" -eq 0 ]
  if grep -q -- '--mention' "$CALLS"; then
    echo "an empty team was mentioned:"; cat "$CALLS"
    false
  fi
}

@test "a line that fails goes into the summary, the other line still runs, and the job fails" {
  export GITHUB_STEP_SUMMARY="${BATS_TEST_TMPDIR}/summary"
  export STUB_FAIL_run=release-1.7 STUB_FAIL_check=release-1.6
  run "$SCRIPT"
  [ "$status" -eq 1 ]
  [ "$(calls | grep -c '^run --line release-1.6 ')" -eq 1 ]
  grep -qx -- '- release-1.7: the run failed with exit 2' "$GITHUB_STEP_SUMMARY"
  grep -qx -- '- release-1.6: the check exited 1; see its output above' "$GITHUB_STEP_SUMMARY"
  grep -qx -- '- release-1.7: something waits' "$GITHUB_STEP_SUMMARY"

  # Each failure fails the job on its own.
  export STUB_FAIL_run=release-1.7 STUB_FAIL_check=
  run "$SCRIPT"
  [ "$status" -eq 1 ]
  export STUB_FAIL_run= STUB_FAIL_check=release-1.6
  run "$SCRIPT"
  [ "$status" -eq 1 ]
  export STUB_FAIL_check= STUB_FAIL_notify=release-1.6
  run "$SCRIPT"
  [ "$status" -eq 1 ]
  export STUB_FAIL_notify=
  run "$SCRIPT"
  [ "$status" -eq 0 ]
}

@test "the action runs with the App's token alone, from its own commit, and never with the job's token" {
  [ "$(yq -r '.runs.using' "$ACTION")" = "composite" ]
  [ "$(yq -r '.inputs | keys | join(",")' "$ACTION")" = "token,app-slug,alert-team,workflow-files" ]
  [ "$(yq -r '.inputs.token.required' "$ACTION")" = "true" ]
  [ "$(yq -r '.inputs."app-slug".required' "$ACTION")" = "true" ]
  [ "$(yq -r '.runs.steps[] | select(.uses == "actions/checkout*") | .with."persist-credentials"' "$ACTION" | sort -u)" = "false" ]

  # The caller mints the token, scoped to what the batch does; the action never
  # holds the App's key, so it cannot mint a broader one.
  if [ -n "$(yq -r '.runs.steps[] | select(.uses == "actions/create-github-app-token*") | .uses' "$ACTION")" ]; then
    echo "the action mints a token itself"
    false
  fi
  if grep -v '^[[:space:]]*#' "$ACTION" | grep -Eqi 'private[-_]key|app[-_]id'; then
    echo "the action reads the App's key or ID"
    false
  fi

  # The tool and the script come from the commit the caller pinned the action
  # to; the run is in the caller's checkout, with the gate built there.
  build='.runs.steps[] | select(.name == "Build backport-batch")'
  [ "$(yq -r "$build | .run" "$ACTION")" = 'go -C "$GITHUB_ACTION_PATH/../../.." build -o "$RUNNER_TEMP/backport-batch" ./cmd/backport-batch' ]
  [ "$(yq -r '.runs.steps[] | select(.name == "Build api-gate") | .run' "$ACTION")" = 'go build -o "$RUNNER_TEMP/api-gate" ./cmd/api-gate' ]
  run_step='.runs.steps[] | select(.name == "Run the batch")'
  yq -r "$run_step | .run" "$ACTION" | grep -qxF 'script="$GITHUB_ACTION_PATH/../../../hack/backport-batch-scheduled.sh"'
  [ "$(yq -r "$run_step | .env.BACKPORT_BATCH" "$ACTION")" = '${{ runner.temp }}/backport-batch' ]
  [ "$(yq -r "$run_step | .env.BACKPORT_BATCH_API_GATE" "$ACTION")" = '${{ runner.temp }}/api-gate' ]
  [ "$(yq -r "$run_step | .env.BACKPORT_BATCH_TOKEN" "$ACTION")" = '${{ inputs.token }}' ]
  [ "$(yq -r "$run_step | .env.BACKPORT_BATCH_BOT" "$ACTION")" = '${{ inputs.app-slug }}[bot]' ]

  # The commits carry the App's bot, not a person.
  identity='.runs.steps[] | select(.name == "Use the App'"'"'s bot as git identity and credential")'
  [ "$(yq -r "$identity | .env.APP_SLUG" "$ACTION")" = '${{ inputs.app-slug }}' ]
  yq -r "$identity | .run" "$ACTION" | grep -qF 'gh api "/users/${APP_SLUG}[bot]" --jq .id'
  yq -r "$identity | .run" "$ACTION" | grep -qF 'user.email "${id}+${APP_SLUG}[bot]@users.noreply.github.com"'

  # No step reaches for the job's own token or a person's batch token.
  if grep -v '^[[:space:]]*#' "$ACTION" | grep -Eq 'secrets\.|github\.token|gh api user'; then
    echo "the action reads the job's own token or a person's"
    false
  fi
}

@test "the action leaves originals that change workflows to a maintainer unless workflow-files is true" {
  # The step runs as GitHub runs a bash step, with the script it names stubbed
  # where the step finds it from the action's own path, recording its
  # arguments and exiting with $STUB_EXIT.
  root="${BATS_TEST_TMPDIR}/release-tools"
  mkdir -p "$root/.github/actions/batch" "$root/hack"
  cat > "$root/hack/backport-batch-scheduled.sh" <<'EOF'
#!/usr/bin/env bash
printf '%s:%s\n' "$#" "$*" >> "$CALLS"
exit "${STUB_EXIT:-0}"
EOF
  chmod +x "$root/hack/backport-batch-scheduled.sh"
  run_step='.runs.steps[] | select(.name == "Run the batch")'
  [ "$(yq -r "$run_step | .shell" "$ACTION")" = "bash" ]
  [ "$(yq -r "$run_step | .env.WORKFLOW_FILES" "$ACTION")" = '${{ inputs.workflow-files }}' ]
  [ "$(yq -r '.inputs."workflow-files".required' "$ACTION")" = "false" ]
  step=$(yq -r "$run_step | .run" "$ACTION")
  default=$(yq -r '.inputs."workflow-files".default' "$ACTION")
  action_step() {
    GITHUB_ACTION_PATH="$root/.github/actions/batch" WORKFLOW_FILES="$1" bash --noprofile --norc -eo pipefail -c "$step"
  }

  # A caller that passes nothing, or an empty variable, runs as before.
  run action_step "$default"
  [ "$status" -eq 0 ]
  [ "$(cat "$CALLS")" = "1:--no-workflow-files" ]
  : > "$CALLS"
  run action_step ""
  [ "$status" -eq 0 ]
  [ "$(cat "$CALLS")" = "1:--no-workflow-files" ]

  : > "$CALLS"
  run action_step true
  [ "$status" -eq 0 ]
  [ "$(cat "$CALLS")" = "0:" ]

  # A line that fails still fails the job, either way.
  for value in false true; do
    for code in 1 2; do
      STUB_EXIT=$code run action_step "$value"
      [ "$status" -eq "$code" ]
    done
  done

  for typo in yes True 1; do
    : > "$CALLS"
    run action_step "$typo"
    [ "$status" -eq 1 ]
    [[ "$output" == *"::error::workflow-files is \"$typo\""* ]]
    [ ! -s "$CALLS" ]
  done
}
