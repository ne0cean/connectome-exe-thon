#!/usr/bin/env bash
set -euo pipefail
umask 077

repo_root="$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")/../.." && pwd -P)"
mcpfs_bin="${MCPFS_BIN:-}"
if [[ -z "$mcpfs_bin" || "$mcpfs_bin" != /* || ! -f "$mcpfs_bin" || ! -x "$mcpfs_bin" ]]; then
  printf 'Set MCPFS_BIN to an executable absolute path for mcpfs-fusefs.\n' >&2
  exit 2
fi
for command in node mountpoint findmnt fusermount3 env timeout rmdir ps; do
  if ! command -v "$command" >/dev/null 2>&1; then
    printf 'Required command not found: %s\n' "$command" >&2
    exit 2
  fi
done
if [[ ! -c /dev/fuse || ! -r /dev/fuse || ! -w /dev/fuse ]]; then
  printf 'This demo needs read/write access to /dev/fuse.\n' >&2
  exit 2
fi

work="$(mktemp -d "${TMPDIR:-/tmp}/agent-verifier-mcpfs.XXXXXX")"
work="$(cd -- "$work" && pwd -P)"
case "$work/" in
  "$repo_root/"*)
    printf 'Temporary directory must be outside the repository.\n' >&2
    rm -rf -- "$work"
    exit 2
    ;;
esac
mount_dir="$work/mcp"
mount_pid=''
mount_attached() {
  findmnt -rn --mountpoint "$mount_dir" >/dev/null 2>&1 || mountpoint -q "$mount_dir"
}
process_running() {
  [[ -n "$mount_pid" ]] || return 1
  local state
  state="$(ps -o stat= -p "$mount_pid" 2>/dev/null || true)"
  state="${state//[[:space:]]/}"
  [[ -n "$state" && "${state:0:1}" != Z && "${state:0:1}" != X ]]
}
stop_mcpfs() {
  [[ -n "$mount_pid" ]] || return 0
  if ! process_running; then
    wait "$mount_pid" 2>/dev/null || true
    mount_pid=''
    return 0
  fi
  kill -TERM "$mount_pid" 2>/dev/null || true
  for ((attempt = 0; attempt < 20; attempt++)); do
    if ! process_running; then
      wait "$mount_pid" 2>/dev/null || true
      mount_pid=''
      return 0
    fi
    sleep 0.1
  done
  if process_running; then
    kill -KILL "$mount_pid" 2>/dev/null || true
  else
    wait "$mount_pid" 2>/dev/null || true
    mount_pid=''
    return 0
  fi
  for ((attempt = 0; attempt < 20; attempt++)); do
    if ! process_running; then
      wait "$mount_pid" 2>/dev/null || true
      mount_pid=''
      return 0
    fi
    sleep 0.1
  done
  return 1
}
cleanup() {
  local status=$?
  trap - EXIT
  # Prefer a normal unmount; use lazy detach only as a fallback.
  if ! fusermount3 -u -- "$mount_dir" 2>/dev/null; then
    fusermount3 -uz -- "$mount_dir" 2>/dev/null || true
  fi
  if mount_attached; then
    if process_running; then
      printf 'FUSE mount remains attached; mcpfs PID %s was left running; temporary files were kept at %s\n' "$mount_pid" "$work" >&2
    else
      printf 'FUSE mount remains attached; temporary files were kept at %s\n' "$work" >&2
    fi
    exit 1
  fi
  # rmdir is a final safety barrier: never recursively remove through a mountpoint.
  if [[ -d "$mount_dir" ]] && ! rmdir -- "$mount_dir" 2>/dev/null; then
    if process_running; then
      printf 'FUSE mountpoint could not be safely removed; mcpfs PID %s and temporary files were kept at %s\n' "$mount_pid" "$work" >&2
    else
      printf 'FUSE mountpoint could not be safely removed; temporary files were kept at %s\n' "$work" >&2
    fi
    exit 1
  fi
  if ! stop_mcpfs; then
    printf 'mcpfs PID %s did not exit after TERM/KILL; temporary files were kept at %s\n' "$mount_pid" "$work" >&2
    exit 1
  fi
  rm -rf -- "$work" || status=1
  exit "$status"
}
trap cleanup EXIT
trap 'exit 130' INT
trap 'exit 143' TERM
mkdir "$mount_dir" "$work/home"

# cd to the empty temporary HOME so cwd-based dotenv loaders cannot see caller files.
(
  cd -- "$work/home"
  exec env -i "PATH=$PATH" "HOME=$work/home" "TMPDIR=$work" \
    VERIFIER_NO_DOTENV=1 \
    VERIFIER_PROVIDER=mock \
    VERIFIER_AUTHORIZE_PROVIDERS=liner \
    VERIFIER_KEY_FILE="$work/issuer.json" \
    VERIFIER_LEDGER="$work/ledger.jsonl" \
    "$mcpfs_bin" mount stdio:// "$mount_dir" -- node "$repo_root/mcp/server.mjs"
) >"$work/mcpfs.log" 2>&1 &
mount_pid=$!

for ((attempt = 0; attempt < 100; attempt++)); do
  if mountpoint -q "$mount_dir"; then
    break
  fi
  if ! process_running; then
    break
  fi
  sleep 0.1
done
if ! mountpoint -q "$mount_dir"; then
  cat "$work/mcpfs.log" >&2
  printf 'mcpfs FUSE mount did not become ready.\n' >&2
  exit 1
fi
if [[ ! -x "$mount_dir/tools/verify_price" ]]; then
  cat "$work/mcpfs.log" >&2
  printf 'mcpfs did not expose tools/verify_price.\n' >&2
  exit 1
fi

printf '%s\n' 'Mounted mock-only verifier; invoking one outcome check (30s timeout):'
request='{"item":"에어팟 프로 3","price_krw":287490,"phase":"outcome"}'
set +e
result="$(timeout --signal=TERM --kill-after=5s 30s "$mount_dir/tools/verify_price" --pretty "$request")"
tool_status=$?
set -e
if [[ "$tool_status" -ne 0 ]]; then
  cat "$work/mcpfs.log" >&2
  printf 'verify_price invocation failed or timed out (exit %s).\n' "$tool_status" >&2
  exit "$tool_status"
fi
printf '%s\n' "$result"
if ! node --input-type=module -e '
let input = "";
for await (const chunk of process.stdin) input += chunk;
try {
  const response = JSON.parse(input);
  if (response?.receipt?.method?.provider !== "mock") process.exit(1);
} catch {
  process.exit(1);
}
' <<<"$result"; then
  printf 'Expected receipt.method.provider to be mock; refusing a non-mock result.\n' >&2
  exit 1
fi
if [[ ! -s "$work/issuer.json" || ! -s "$work/ledger.jsonl" ]]; then
  printf 'Expected isolated temporary key and ledger files were not written.\n' >&2
  exit 1
fi
