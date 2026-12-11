#!/usr/bin/env bash
# Evaluate every quoted word in the shells it targets and compare the bytes.
#
# The emitter writes a corpus of cases for each dialect. Each case appears in
# three scripts: at command position (`printf '%s\0' <word>`), as a plain
# assignment, and as `export <quoted name>=<quoted value>`, which is what
# zirenv emits. A script prints the word the shell read back followed by NUL,
# so a correct run reproduces `expected.bin` byte for byte.

set -euo pipefail

here=$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)
root=$(cd "$here/../../.." && pwd)
work=${TMPDIR:-/tmp}/stdx-shell-quote
rm -rf "$work"
mkdir -p "$work"

cd "$root"
zig run --dep shell \
  -Mroot=docs/slop/shell-quote/emit.zig \
  -Mshell=src/shell.zig -- "$work"

failures=0

check() {
  local name=$1 script=$2
  shift 2
  "$@" "$work/$script" >"$work/$name.out"
  if cmp -s "$work/expected.bin" "$work/$name.out"; then
    printf 'ok   %s\n' "$name"
    return
  fi

  failures=$((failures + 1))
  local offset index
  offset=$(cmp "$work/expected.bin" "$work/$name.out" 2>&1 | sed -n 's/.*byte \([0-9]*\).*/\1/p')
  index=$(head -c "$((offset - 1))" "$work/expected.bin" | tr -cd '\000' | wc -c)
  printf 'FAIL %s: case %s, byte %s\n' "$name" "$index" "$offset"
  printf '  expected bytes: %s\n' "$(sed -n "$((index + 1))p" "$work/cases.hex")"
  printf '  shell output:   %s\n' "$(head -c "$offset" "$work/$name.out" | od -An -tx1 | tr -d '\n')"
}

check dash-argv posix.argv.sh dash
check dash-var posix.var.sh dash
check dash-export posix.export.sh dash
check bash-argv bash.argv.sh bash
check bash-var bash.var.sh bash
check bash-export bash.export.sh bash
check zsh-argv bash.argv.sh zsh
check zsh-var bash.var.sh zsh
check zsh-export bash.export.sh zsh
check fish-argv fish.argv.sh fish
check fish-var fish.var.sh fish
check fish-export fish.export.sh fish

if [ "$failures" -ne 0 ]; then
  echo "shell-quote: $failures script(s) did not reproduce the corpus" >&2
  exit 1
fi
printf 'shell-quote: all shells read every dialect back unchanged\n'
