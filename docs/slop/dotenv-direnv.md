# dotenv against direnv

`dotenv` gained a `Dialect.ruby` parser and an expansion layer for issue #37.
The grammar is direnv's `pkg/dotenv` at tag `v2.38.2`, which ports
bkeepers/dotenv's `LINE` regexp. The four disagreements in the issue are the
reason the dialect exists: `$HOME`, `A: b`, `A.B=1`, and `A=b#c`.

The differential oracle is `docs/slop/dotenv-direnv/`. `just dotenv-oracle`
runs direnv's own parser and the stdx parser on the same cases and compares
the resulting maps. The corpus is 90 fixtures (direnv's `parse_test.go`, the
four issue cases, and edge cases around quotes, line endings, escapes, and
expansion) plus 3,000 generated cases from a fixed seed.

The run on 2026-12-10 against direnv `v2.38.2` printed:

```
fixtures: 90 cases
generated: 3000 cases
total: 3090 cases, 0 mismatches
```

The Go module pins `github.com/direnv/direnv/v2 v2.38.2`. The Zig side is
`oracle.zig`, a development tool that is not part of the package. The port and
its license notice are in `THIRD_PARTY.md`.
