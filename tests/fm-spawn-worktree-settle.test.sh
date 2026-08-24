#!/usr/bin/env bash
# Regression test for the fm-spawn.sh treehouse-get worktree-detection settle
# loop (bin/fm-spawn.sh, the `for _ in $(seq 1 60)` loop after `treehouse get`).
#
# On some tmux/WSL setups a brand-new window's pane_current_path transiently
# reports a stale, unrelated-but-real path on the very first poll, before the
# pane actually settles into the worktree treehouse get moved it to. That stale
# path still passes the loop's "differs from the project" check and
# validate_spawn_worktree's "is a real, distinct worktree" check (it IS a real
# git checkout, just the wrong one), so a naive single-read loop silently
# records the wrong worktree= in state/<id>.meta. This test simulates that
# transient-then-settled pane_current_path sequence with a fake tmux and
# asserts the recorded worktree resolves to the real, settled worktree, never
# the stale first read.
set -u

# shellcheck source=tests/lib.sh
. "$(dirname "${BASH_SOURCE[0]}")/lib.sh"

SPAWN="$ROOT/bin/fm-spawn.sh"
TMP_ROOT=$(fm_test_tmproot fm-spawn-worktree-settle)

# make_settle_fakebin <dir> builds a fake tmux whose `#{pane_current_path}`
# query returns FM_FAKE_PANE_STALE for the first FM_FAKE_PANE_STALE_READS
# calls, then FM_FAKE_PANE_PATH forever after - reproducing a pane that
# transiently reports a stale cwd before settling into the real worktree.
make_settle_fakebin() {
  local dir=$1 fakebin
  fakebin=$(fm_fakebin "$dir")
  cat > "$fakebin/tmux" <<'SH'
#!/usr/bin/env bash
set -u
case "$*" in
  *"#{pane_current_path}"*)
    countfile="${FM_FAKE_PANE_COUNTFILE:?FM_FAKE_PANE_COUNTFILE unset}"
    n=0
    [ -f "$countfile" ] && n=$(cat "$countfile")
    n=$((n + 1))
    printf '%s\n' "$n" > "$countfile"
    if [ "$n" -le "${FM_FAKE_PANE_STALE_READS:-0}" ]; then
      printf '%s\n' "${FM_FAKE_PANE_STALE:-}"
    else
      printf '%s\n' "${FM_FAKE_PANE_PATH:-}"
    fi
    exit 0
    ;;
esac
case "$*" in
  *"send-keys"*)
    printf '%s\n' "$*" >> "${FM_FAKE_TMUX_LOG:?FM_FAKE_TMUX_LOG unset}"
    exit 0
    ;;
esac
case "${1:-}" in
  display-message) printf 'firstmate\n'; exit 0 ;;
  list-windows) exit 0 ;;
  has-session|new-session|new-window|kill-window) exit 0 ;;
  send-keys) exit 0 ;;
esac
exit 0
SH
  chmod +x "$fakebin/tmux"
  cat > "$fakebin/npx" <<'SH'
#!/usr/bin/env bash
set -u
printf '%s\n' "$*" >> "${FM_FAKE_NX_LOG:?FM_FAKE_NX_LOG unset}"
case "$*" in
  *"show project workspace --json")
    printf '%s\n' '{"targets":{"worktree-setup":{"executor":"nx:run-commands"}}}'
    ;;
  *"run workspace:worktree-setup")
    printf 'cwd=%s data=%s cache=%s\n' "$PWD" \
      "${NX_WORKSPACE_DATA_DIRECTORY:-}" "${NX_CACHE_DIRECTORY:-}" \
      >> "${FM_FAKE_NX_ENV_LOG:?FM_FAKE_NX_ENV_LOG unset}"
    : > "${FM_FAKE_NX_SETUP_MARKER:?FM_FAKE_NX_SETUP_MARKER unset}"
    ;;
  *)
    exit 1
    ;;
esac
SH
  chmod +x "$fakebin/npx"
  cat > "$fakebin/npm" <<'SH'
#!/usr/bin/env bash
set -u
printf '%s\n' "npm $*" >> "${FM_FAKE_NX_LOG:?FM_FAKE_NX_LOG unset}"
[ "$*" = "ci --offline" ] || exit 1
mkdir -p node_modules
SH
  chmod +x "$fakebin/npm"
  fm_fake_exit0 "$fakebin" treehouse
  printf '%s\n' "$fakebin"
}

# make_settle_case <name> <id> <stale_reads> builds a home, a primary project
# with a real worktree (the eventual settled path), and a separate real git
# repo standing in for the stale path (a real checkout of something else
# entirely, distinct from both the project and the worktree - mirroring the
# live incident where the stale read was another real firstmate home).
make_settle_case() {
  local name=$1 id=$2 stale_reads=$3 nx_fixture=${4:-0}
  local case_dir home proj wt stale fakebin countfile nx_log nx_env_log nx_marker tmux_log
  case_dir="$TMP_ROOT/$name"
  home="$case_dir/home"
  proj="$case_dir/project"
  wt="$case_dir/wt"
  stale="$case_dir/stale-other-checkout"
  countfile="$case_dir/pane-call-count"
  nx_log="$case_dir/nx.log"
  nx_env_log="$case_dir/nx-env.log"
  nx_marker="$case_dir/nx-setup-ran"
  tmux_log="$case_dir/tmux.log"
  fakebin=$(make_settle_fakebin "$case_dir/fake")
  mkdir -p "$home/data" "$home/projects" "$home/state" "$home/config"
  printf 'codex\n' > "$home/config/crew-harness"
  fm_git_worktree "$proj" "$wt" "wt-$name"
  if [ "$nx_fixture" = 1 ]; then
    mkdir -p "$proj/workspace"
    printf '%s\n' '{"targetDefaults":{}}' > "$proj/nx.json"
    printf '%s\n' '{"name":"fixture","lockfileVersion":3,"packages":{}}' > "$proj/package-lock.json"
    printf '%s\n' '{"name":"workspace","targets":{"worktree-setup":{"executor":"nx:run-commands"}}}' > "$proj/workspace/project.json"
    git -C "$proj" add nx.json package-lock.json workspace/project.json
    git -C "$proj" -c user.name='Firstmate Tests' -c user.email='tests@example.invalid' commit -qm nx-fixture
    git -C "$proj" push -q origin HEAD
  fi
  fm_git_init_commit "$stale"
  mkdir -p "$home/data/$id"
  printf 'brief for %s\n' "$id" > "$home/data/$id/brief.md"
  touch "$home/state/.last-watcher-beat"
  printf '%s\n' "$case_dir|$home|$proj|$wt|$stale|$fakebin|$countfile|$stale_reads|$nx_fixture|$nx_log|$nx_env_log|$nx_marker|$tmux_log"
}

read_settle_record() {
  IFS='|' read -r _ HOME_DIR PROJ_DIR WT_DIR STALE_DIR FAKEBIN_DIR COUNTFILE STALE_READS NX_FIXTURE NX_LOG NX_ENV_LOG NX_MARKER TMUX_LOG <<EOF
$1
EOF
}

run_settle_spawn() {
  local id=$1
  FM_ROOT_OVERRIDE='' FM_HOME="$HOME_DIR" \
    FM_STATE_OVERRIDE="$HOME_DIR/state" FM_DATA_OVERRIDE="$HOME_DIR/data" \
    FM_PROJECTS_OVERRIDE="$HOME_DIR/projects" FM_CONFIG_OVERRIDE="$HOME_DIR/config" \
    FM_SPAWN_NO_GUARD=1 TMUX="fake,1,0" \
    FM_FAKE_PANE_PATH="$WT_DIR" FM_FAKE_PANE_STALE="$STALE_DIR" \
    FM_FAKE_PANE_STALE_READS="$STALE_READS" FM_FAKE_PANE_COUNTFILE="$COUNTFILE" \
    FM_FAKE_NX_LOG="$NX_LOG" FM_FAKE_NX_ENV_LOG="$NX_ENV_LOG" \
    FM_FAKE_NX_SETUP_MARKER="$NX_MARKER" FM_FAKE_TMUX_LOG="$TMUX_LOG" \
    PATH="$FAKEBIN_DIR:$PATH" \
    "$SPAWN" "$id" "$PROJ_DIR" --mode no-mistakes --yolo off 2>&1
}

# A single stale first read (the exact incident) must not be accepted: the
# loop should keep polling until two consecutive reads agree, landing on the
# real settled worktree instead.
test_single_stale_first_read_is_not_accepted() {
  local rec id out status
  id=settle-single-stale-z1
  rec=$(make_settle_case settle-single "$id" 1)
  read_settle_record "$rec"

  out=$(run_settle_spawn "$id")
  status=$?
  expect_code 0 "$status" "spawn should succeed once the pane settles"
  assert_contains "$out" "spawned $id" "spawn did not report success"
  assert_grep "worktree=$WT_DIR" "$HOME_DIR/state/$id.meta" \
    "meta did not record the settled worktree"
  assert_no_grep "worktree=$STALE_DIR" "$HOME_DIR/state/$id.meta" \
    "meta wrongly recorded the transient stale path as the worktree"
  pass "a single transient stale pane_current_path read is not accepted as the worktree"
}

# A pane that reports the real worktree from the very first read still only
# costs the loop's existing one-second inter-poll sleep to confirm - not an
# extra full cycle on top of that.
test_already_settled_pane_costs_one_confirm_sleep() {
  local rec id out status start end elapsed
  id=settle-already-settled-z2
  rec=$(make_settle_case settle-already-settled "$id" 0)
  read_settle_record "$rec"

  start=$(date +%s)
  out=$(run_settle_spawn "$id")
  status=$?
  end=$(date +%s)
  elapsed=$((end - start))
  expect_code 0 "$status" "spawn should succeed when the pane is already settled"
  assert_grep "worktree=$WT_DIR" "$HOME_DIR/state/$id.meta" \
    "meta did not record the already-settled worktree"
  [ "$elapsed" -le 5 ] || fail "already-settled pane took ${elapsed}s to confirm - expected close to the single inter-poll sleep"
  pass "an already-settled pane confirms via the existing inter-poll sleep, not an extra full cycle"
}

test_nx_worktree_setup_runs_before_agent_and_sets_worktree_environment() {
  local rec id out status worktree_pwd npm_line show_line
  id=settle-nx-setup-z3
  rec=$(make_settle_case settle-nx-setup "$id" 0 1)
  read_settle_record "$rec"
  worktree_pwd=$(cd "$WT_DIR" && printf '%s' "$PWD")

  out=$(run_settle_spawn "$id")
  status=$?
  expect_code 0 "$status" "Nx worktree setup spawn should succeed"
  assert_contains "$out" "running Nx worktree setup" "spawn did not report Nx worktree setup"
  assert_grep "npm ci --offline" "$NX_LOG" "spawn did not install missing Nx dependencies offline"
  assert_grep "show project workspace --json" "$NX_LOG" "spawn did not inspect the Nx target"
  assert_grep "run workspace:worktree-setup" "$NX_LOG" "spawn did not run the Nx worktree setup target"
  npm_line=$(grep -n -m1 '^npm ci --offline$' "$NX_LOG" | cut -d: -f1)
  show_line=$(grep -n -m1 'show project workspace --json' "$NX_LOG" | cut -d: -f1)
  [ "$npm_line" -lt "$show_line" ] || fail "npm ci --offline did not precede the Nx target probe"
  assert_grep "cwd=$worktree_pwd data=$worktree_pwd/.nx/workspace-data cache=$worktree_pwd/.nx/cache" "$NX_ENV_LOG" \
    "Nx setup did not receive fresh per-worktree environment variables"
  [ -f "$NX_MARKER" ] || fail "fake Nx setup did not run"
  assert_grep "NX_WORKSPACE_DATA_DIRECTORY='$WT_DIR/.nx/workspace-data'" "$TMUX_LOG" \
    "agent launch did not receive the workspace-data environment"
  assert_grep "NX_CACHE_DIRECTORY='$WT_DIR/.nx/cache'" "$TMUX_LOG" \
    "agent launch did not receive the cache environment"
  pass "Nx worktree setup runs before launch and the agent receives fresh worktree cache paths"
}

test_single_stale_first_read_is_not_accepted
test_already_settled_pane_costs_one_confirm_sleep
test_nx_worktree_setup_runs_before_agent_and_sets_worktree_environment

echo "# all fm-spawn-worktree-settle tests passed"
