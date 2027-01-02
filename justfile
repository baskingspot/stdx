# stdx: shared std-lib extensions. README.md describes the modules;
# AGENTS.md holds the working conventions.

[private]
default:
    @just --list

[doc("Build the site into zig-out/site/stdx/: the guide (Zola, from docs/) and the API reference (docgen JSON, rendered by the theme's api.html) under api/. The router in baskingspot/site serves /stdx/... from it")]
[group("docs")]
doc: api
    baskingspot-docs build stdx

[doc("Edit the guide with live reload (http://127.0.0.1:1111), API reference included")]
[group("docs")]
guide: api
    baskingspot-docs serve stdx

# The API reference data. docgen comes from the baskingspot flake's docs shell,
# so this is not a Zig build dependency.
[private]
api:
    docgen --root src/root.zig --title stdx --repo-url https://github.com/baskingspot/stdx --rev main --format json --out docs/data

[doc("Deploy the rendered docs to Cloudflare as an assets-only Worker (config in wrangler.jsonc). Needs CLOUDFLARE_API_TOKEN in the environment, plus CLOUDFLARE_ACCOUNT_ID if the token can see more than one account")]
[group("docs")]
doc-deploy: doc
    wrangler deploy

[doc("Unit tests (debug)")]
[group("test")]
test:
    zig build test --summary all

[doc("Unit tests (safe): the option matrix, because lazy analysis hides code that only instantiates in optimized modes")]
[group("test")]
test-safe:
    zig build test -Doptimize=safe --summary all

[doc("Unit tests (fast)")]
[group("test")]
test-fast:
    zig build test -Doptimize=fast --summary all

[doc("Compile-only gate on the support tier: x86_64-linux, aarch64-linux, and aarch64-macos")]
[group("test")]
check-baseline:
    just check-target x86_64-linux
    just check-target aarch64-linux
    just check-target aarch64-macos

[doc("Compile the test binary for one target without running it")]
[group("test")]
check-target TARGET:
    zig build check -Dtarget={{ TARGET }}

[doc("Check that ct.valueBarrier keeps select bitwise on aarch64 and x86_64")]
[group("test")]
check-barrier:
    zig build check-barrier

[doc("Run the ct suite under Valgrind memcheck (Linux only): a branch on classified bytes, or a load addressed by one, fails the run")]
[group("test")]
memcheck:
    zig build memcheck

[doc("Fuzz with an iteration budget, for example `just fuzz 50M`. Uses the built-in test runner, which testingx does not replace in fuzz mode. Safe mode for the throughput: one run covers more inputs than a debug build in the same wall time. Fails when the fuzzer reports a failure even though `zig build` exits 0 (baskingspot/testingx#9)")]
[group("test")]
fuzz LIMIT="10M" TIMEOUT="10m":
    just fuzz-run "{{ LIMIT }}" "{{ TIMEOUT }}"

# Zig 0.17.1 exits 0 when a fuzz target *returns an error*: only a panic fails
# the step. Every invariant in these targets is an `expect`, so a campaign that
# finds a real violation would print one line and look green. The wrapper reads
# the output as well as the status. Same shape as http's `fuzz-run`.
[doc("Run fuzz with an iteration budget and timeout, and fail when the output reports a violation while zig build exits 0. Same shape as http's fuzz-run")]
[group("test")]
fuzz-run LIMIT TIMEOUT:
    #!/usr/bin/env bash
    set -uo pipefail
    log=$(mktemp)
    trap 'rm -f "${log}"' EXIT
    timeout --kill-after=5s "{{ TIMEOUT }}" zig build fuzz -Doptimize=safe --fuzz="{{ LIMIT }}" 2>&1 | tee "${log}"
    statuses=("${PIPESTATUS[@]}")
    status=${statuses[0]}
    tee_status=${statuses[1]:-0}
    if [[ ${tee_status} -ne 0 ]]; then
        echo "fuzz-run: tee failed (${tee_status}); the log is incomplete" >&2
        exit 1
    fi
    if [[ ${status} -eq 124 ]]; then
        echo "fuzz-run: timed out after {{ TIMEOUT }}" >&2
        exit 124
    fi
    if [[ ${status} -ne 0 ]]; then
        exit "${status}"
    fi
    if grep -Eq 'failed with error\.|terminated with signal|input saved to ' "${log}"; then
        echo "fuzz-run: fuzzer reported a failure while zig build exited 0" >&2
        exit 1
    fi
    if ! grep -q '======= FUZZING REPORT =======' "${log}"; then
        echo "fuzz-run: no fuzzing report in the output" >&2
        exit 1
    fi

[doc("Run the Duration.parse differential oracle against Go, in the oracle devShell")]
[group("test")]
oracle:
    nix develop .#oracle --command sh -c 'cd docs/slop/parse-duration && go run .'

[doc("Run the dotenv differential oracle against direnv's parser, in the oracle devShell")]
[group("test")]
dotenv-oracle:
    nix develop .#oracle --command sh -c 'cd docs/slop/dotenv-direnv && go run .'

[doc("Evaluate shell.quote output in bash, zsh, fish, and dash, in the shell-oracle devShell")]
[group("test")]
shell-oracle:
    nix develop .#shell-oracle --command bash docs/slop/shell-quote/run.sh

[doc("Emit assembly for the ct probe into zig-out/asm/ (the current target, or -Dtarget)")]
[group("asm")]
asm *ARGS:
    zig build asm {{ ARGS }}
    @ls zig-out/asm/

[doc("Emit assembly for the ct probe on every key target")]
[group("asm")]
asm-all:
    zig build asm-all
    @ls zig-out/asm/

[doc("Show one function from the current-target assembly (e.g. just show-fn ct_barriered)")]
[group("asm")]
show-fn FN:
    @grep -A 40 '{{ FN }}:' zig-out/asm/current.s

[doc("Lint: ziglint, the ast-grep rules, Zig, Nix, Markdown and CSS, the workflows, and justfile formatting")]
[group("lint")]
lint:
    ziglint
    baskingspot-lint src tools
    ziglint fmt --check src tools docs/examples build.zig build.zig.zon
    nix fmt -- --ci
    oxfmt --check README.md AGENTS.md IDEAS.md THIRD_PARTY.md .pi/agents docs/VOICE.md docs/content docs/static .github wrangler.jsonc .oxfmtrc.jsonc docs/config.toml
    actionlint
    zizmor .
    just --fmt --check

[doc("Format everything lint checks")]
[group("lint")]
fmt:
    ziglint fmt src tools docs/examples build.zig build.zig.zon
    nix fmt
    oxfmt README.md AGENTS.md IDEAS.md THIRD_PARTY.md .pi/agents docs/VOICE.md docs/content docs/static .github wrangler.jsonc .oxfmtrc.jsonc docs/config.toml
    just --fmt

[doc("The per-version gate: the debug, safe, and fast test suites")]
[group("ci")]
check: test test-safe test-fast

[doc("Everything CI runs: the gate, lint, and the docs build")]
[group("ci")]
ci: check lint doc

[doc("Run benchmarks (fast by default); args pass to the binary: just bench --benchtime=250ms --filter=Swiss")]
[group("bench")]
bench *ARGS:
    zig build bench -- {{ ARGS }}

[doc("Run every benchmark once: proves the suite builds and runs, without measuring")]
[group("bench")]
bench-smoke:
    zig build bench -- --benchtime=8x --count=1 --no-env
