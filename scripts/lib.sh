#!/usr/bin/env bash
# Shared build helpers. Source me; do not execute directly.

say()  { printf '\n==> %s\n' "$*"; }
die()  { printf '::error::%s\n' "$*" >&2; exit 1; }

retry() {  # retry <cmd...> — 5 attempts with linear backoff
  local n=0
  until "$@"; do
    n=$((n + 1))
    [ "$n" -ge 5 ] && return 1
    echo "retry $n/5: $*" >&2
    sleep $((n * 6))
  done
}

# clone_at <url> <dir> <full-40-char-sha> [full]
# Checks out exactly <sha> into <dir>; aborts if HEAD does not match <sha>.
clone_at() {
  local url="$1" dir="$2" sha="$3" mode="${4:-shallow}"
  [[ "$sha" =~ ^[0-9a-f]{40}$ ]] || die "pin for $url is not a full 40-char sha: '$sha'"
  rm -rf "$dir"
  if [ "$mode" = full ]; then
    retry git clone -q "$url" "$dir"
    git -C "$dir" checkout -q --detach "$sha"
  else
    git init -q "$dir"
    git -C "$dir" remote add origin "$url"
    if ! retry git -C "$dir" fetch -q --depth=1 origin "$sha"; then
      echo "shallow fetch of $sha refused by $url, falling back to full clone" >&2
      rm -rf "$dir"
      retry git clone -q "$url" "$dir"
      git -C "$dir" checkout -q --detach "$sha"
    else
      git -C "$dir" checkout -q --detach FETCH_HEAD
    fi
  fi
  [ "$(git -C "$dir" rev-parse HEAD)" = "$sha" ] || die "$url: checked out $(git -C "$dir" rev-parse HEAD), wanted $sha"
  echo "pinned $(basename "$dir") @ ${sha:0:12} ($(git -C "$dir" log -1 --format=%cs))"
}

# apply_patch <patch-file> [extra patch(1) args] — strict: any reject or .orig file is fatal
apply_patch() {
  local p="$1"; shift
  [ -f "$p" ] || die "missing patch $p"
  if ! patch -p1 --batch --no-backup-if-mismatch "$@" < "$p"; then
    echo "---- rejects for $(basename "$p") ----" >&2
    find . -name '*.rej' -print -exec cat {} \; >&2 || true
    die "patch failed: $(basename "$p")"
  fi
  if find . -name '*.rej' -o -name '*.orig' | grep -q .; then
    find . \( -name '*.rej' -o -name '*.orig' \) -print >&2
    die "patch left rejects/orig files: $(basename "$p")"
  fi
}

# Assert a Kconfig symbol exists in the tree (follows symlinked drivers)
need_symbol() {  # need_symbol <SYMBOL-without-CONFIG_> [dir]
  grep -RqsE "^[[:space:]]*(menu)?config[[:space:]]+${1}\$" --include='Kconfig*' "${2:-.}" || die "Kconfig symbol $1 does not exist in this tree"
}

# Nova commit to build: NOVA_PIN from pins.env unless the workflow passes a full sha in NOVA_PIN_OVERRIDE.
nova_pin() {
  local p="${NOVA_PIN_OVERRIDE:-}"
  [ -n "$p" ] || p="${NOVA_PIN:?NOVA_PIN missing from pins.env}"
  [[ "$p" =~ ^[0-9a-f]{40}$ ]] || die "Nova ref must be a full 40-char sha, got '$p'"
  printf '%s' "$p"
}

# True when the build keeps Rust: always with LTO=none (stock), and with LTO only in the experimental mode.
rust_kept() {
  [ "${LTO:-thin}" = none ] || [ "${RUST_MODE:-auto}" = keep ]
}

# required_config <out-file>: config/required.txt plus the lines that depend on workflow switches.
# configure.sh writes exactly this file into gki_defconfig and verify.sh asserts exactly this file.
required_config() {
  local out="$1" here; here=$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)
  {
    cat "$here/config/required.txt"
    echo
    echo "# ---- added by scripts/lib.sh required_config from the workflow switches ----"
    if [ "${WITH_NTSYNC:-true}" = true ]; then echo "CONFIG_NTSYNC=y"; fi
    if [ "${WITH_KSU_QUIET:-true}" = true ]; then echo "CONFIG_KSU_NOPRINTK=y"; else echo "CONFIG_KSU_NOPRINTK=n"; fi
    # Stock GKI leaves this off. It only changes the default of workqueue.power_efficient: work queued on
    # WQ_POWER_EFFICIENT workqueues may run on any CPU that is already awake instead of waking the queueing one.
    if [ "${WITH_WQ_POWER_EFFICIENT:-true}" = true ]; then echo "CONFIG_WQ_POWER_EFFICIENT_DEFAULT=y"; else echo "CONFIG_WQ_POWER_EFFICIENT_DEFAULT=n"; fi
    if rust_kept; then
      echo "CONFIG_RUST=y"
      echo "CONFIG_ANDROID_BINDER_IPC_RUST=m"
    fi
  } > "$out"
}
