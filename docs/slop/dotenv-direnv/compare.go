// The differential oracle for stdx's `dotenv` ruby dialect and expansion
// against direnv's own parser.
//
// Run from the repo root:
//
//	just dotenv-oracle
//
// The Go side imports direnv's `pkg/dotenv` at v2.38.2 and parses every case.
// The Zig side runs `oracle.zig` with the same case and a per-case environment
// encoded in the input. A nonzero exit means an unintended disagreement.
package main

import (
	"bufio"
	"encoding/hex"
	"fmt"
	"math/rand"
	"os"
	"os/exec"
	"path/filepath"
	"runtime"
	"sort"
	"strings"

	dotenv "github.com/direnv/direnv/v2/pkg/dotenv"
)

type testCase struct {
	name string
	text string
	env  map[string]string
}

type record struct {
	key   string
	value string
}

type zigCase struct {
	records []record
	err     string
	hasErr  bool
}

// The environment both parsers see when a case does not override it.
var baseline = map[string]string{
	"HOME": "/home/oracle",
}

func mergedEnv(env map[string]string) map[string]string {
	out := make(map[string]string, len(baseline)+len(env))
	for k, v := range baseline {
		out[k] = v
	}
	for k, v := range env {
		out[k] = v
	}
	return out
}

func encodeEnv(env map[string]string) string {
	keys := make([]string, 0, len(env))
	for k := range env {
		keys = append(keys, k)
	}
	sort.Strings(keys)
	var b strings.Builder
	for _, k := range keys {
		b.WriteString(k)
		b.WriteByte('=')
		b.WriteString(env[k])
		b.WriteByte('\n')
	}
	return b.String()
}

func runZig(cases []testCase) ([]zigCase, error) {
	_, file, _, _ := runtime.Caller(0)
	dir := filepath.Dir(file)
	root := filepath.Clean(filepath.Join(dir, "..", "..", ".."))

	var input strings.Builder
	for _, c := range cases {
		input.WriteString(hex.EncodeToString([]byte(encodeEnv(mergedEnv(c.env)))))
		input.WriteByte(':')
		input.WriteString(hex.EncodeToString([]byte(c.text)))
		input.WriteByte('\n')
	}

	cmd := exec.Command("zig", "run",
		"--dep", "dotenv",
		"-Mroot=docs/slop/dotenv-direnv/oracle.zig",
		"-Mdotenv=src/dotenv.zig",
	)
	cmd.Dir = root
	cmd.Stdin = strings.NewReader(input.String())
	output, err := cmd.Output()
	if err != nil {
		if exit, ok := err.(*exec.ExitError); ok {
			return nil, fmt.Errorf("zig oracle: %v: %s", err, exit.Stderr)
		}
		return nil, fmt.Errorf("zig oracle: %w", err)
	}

	scanner := bufio.NewScanner(strings.NewReader(string(output)))
	scanner.Buffer(make([]byte, 0, 64*1024), 1<<20)
	result := make([]zigCase, 0, len(cases))
	var current zigCase
	for scanner.Scan() {
		line := scanner.Text()
		switch {
		case line == "--":
			result = append(result, current)
			current = zigCase{}
		case strings.HasPrefix(line, "E "):
			current.hasErr = true
			current.err = strings.TrimPrefix(line, "E ")
		case strings.HasPrefix(line, "K "):
			rest := strings.TrimPrefix(line, "K ")
			sep := strings.IndexByte(rest, ' ')
			if sep < 0 {
				return nil, fmt.Errorf("zig oracle: malformed record %q", line)
			}
			key, err := hex.DecodeString(rest[:sep])
			if err != nil {
				return nil, fmt.Errorf("zig oracle: key %q: %w", line, err)
			}
			value, err := hex.DecodeString(rest[sep+1:])
			if err != nil {
				return nil, fmt.Errorf("zig oracle: value %q: %w", line, err)
			}
			current.records = append(current.records, record{key: string(key), value: string(value)})
		default:
			return nil, fmt.Errorf("zig oracle: unexpected line %q", line)
		}
	}
	if err := scanner.Err(); err != nil {
		return nil, err
	}
	if len(result) != len(cases) {
		return nil, fmt.Errorf("zig oracle returned %d cases for %d inputs", len(result), len(cases))
	}
	return result, nil
}

func main() {
	cases := make([]testCase, 0, len(fixtures)+3000)
	for _, f := range fixtures {
		cases = append(cases, testCase{name: f.name, text: f.text, env: f.env})
	}
	cases = append(cases, generatedCases(3000)...)

	zig, err := runZig(cases)
	if err != nil {
		fmt.Fprintln(os.Stderr, err)
		os.Exit(2)
	}

	// Isolate Go's `os.Getenv` from the process environment so the Go and Zig
	// sides see exactly the same names.
	os.Clearenv()

	mismatches := 0
	for i, c := range cases {
		os.Clearenv()
		for k, v := range mergedEnv(c.env) {
			if err := os.Setenv(k, v); err != nil {
				fmt.Fprintf(os.Stderr, "setenv %s: %v\n", k, err)
				os.Exit(2)
			}
		}

		want, wantErr := dotenv.Parse(c.text)
		got := zig[i]
		if (wantErr != nil) != got.hasErr {
			mismatches++
			printMismatch(c, want, wantErr, got)
			continue
		}
		if wantErr != nil {
			continue
		}
		gotMap := make(map[string]string, len(got.records))
		for _, r := range got.records {
			gotMap[r.key] = r.value
		}
		if !equalMaps(want, gotMap) {
			mismatches++
			printMismatch(c, want, nil, got)
		}
	}

	fmt.Printf("fixtures: %d cases\n", len(fixtures))
	fmt.Printf("generated: %d cases\n", len(cases)-len(fixtures))
	fmt.Printf("total: %d cases, %d mismatches\n", len(cases), mismatches)
	if mismatches != 0 {
		os.Exit(1)
	}
}

func equalMaps(a, b map[string]string) bool {
	if len(a) != len(b) {
		return false
	}
	for k, av := range a {
		bv, ok := b[k]
		if !ok || av != bv {
			return false
		}
	}
	return true
}

func printMismatch(c testCase, want map[string]string, wantErr error, got zigCase) {
	fmt.Printf("MISMATCH %s\n  input: %q\n", c.name, c.text)
	if wantErr != nil {
		fmt.Printf("  direnv: error %v\n", wantErr)
	} else {
		fmt.Printf("  direnv: %q\n", want)
	}
	if got.hasErr {
		fmt.Printf("  zig:    error %s\n", got.err)
	} else {
		m := make(map[string]string, len(got.records))
		for _, r := range got.records {
			m[r.key] = r.value
		}
		fmt.Printf("  zig:    %q\n", m)
	}
}

func generatedCases(n int) []testCase {
	rng := rand.New(rand.NewSource(1234))
	lines := []string{
		`A=1`, `B='x'`, `C="y"`, `export D=2`, `E.F: "a b"`,
		`# comment`, ``, `G=$FOO`, `H=${BAR:-z}`, `I=b#c`,
		`J="a\nb"`, `K='a\'b'`, `L="a"b`, `M='x' y`,
		`N: `, `O:`, `P= `, `Q=a b`, `R=...`, `S="x`,
		`T='y`, `U=a\$b`, `V=$`, `W=${`, `X=a=b`, `Y=a:b`, `Z="x" # y`,
	}
	alphabet := []byte("ABC._09 :=#\"'\\$}{-\t\r")
	tokens := []string{"export", "\n", "\n\n", "\"\"", "''", "\\n", "\\r", "\\$"}
	env := map[string]string{"FOO": "foo", "BAR": "bar", "A": "a", "B": "b", "C": "c"}

	out := make([]testCase, 0, n)
	for i := 0; i < n; i++ {
		var text strings.Builder
		if rng.Float64() < 0.6 {
			count := 1 + rng.Intn(4)
			parts := make([]string, count)
			for j := range parts {
				parts[j] = lines[rng.Intn(len(lines))]
			}
			text.WriteString(strings.Join(parts, "\n"))
			text.WriteString([]string{"", "\n", "\r\n"}[rng.Intn(3)])
		} else {
			length := 1 + rng.Intn(60)
			for j := 0; j < length; j++ {
				if rng.Intn(4) == 0 {
					text.WriteString(tokens[rng.Intn(len(tokens))])
				} else {
					text.WriteByte(alphabet[rng.Intn(len(alphabet))])
				}
			}
		}
		out = append(out, testCase{name: fmt.Sprintf("random-%d", i), text: text.String(), env: env})
	}
	return out
}
