// The differential oracle for stdx's Duration.parse against Go's
// time.ParseDuration.
//
// Run from this directory with Go and Zig on PATH:
//
//     nix shell nixpkgs#go -c go run .
//
// It builds a case list (Go's own tables, zirenv's cases, generated
// compositions, random bytes, truncations), asks Go and the Zig oracle for an
// answer for each, and classifies every disagreement. A nonzero exit means an
// unintended disagreement.
package main

import (
	"fmt"
	"math/big"
	"math/rand"
	"os"
	"os/exec"
	"path/filepath"
	"runtime"
	"strconv"
	"strings"
	"time"
)

var units = map[string]*big.Int{
	"ns": big.NewInt(1),
	"us": big.NewInt(1_000),
	"µs": big.NewInt(1_000),
	"μs": big.NewInt(1_000),
	"ms": big.NewInt(1_000_000),
	"s":  big.NewInt(1_000_000_000),
	"m":  big.NewInt(60_000_000_000),
	"h":  big.NewInt(3_600_000_000_000),
}

// exactParse is the grammar with arbitrary precision, so a value can be
// checked without Go's float64 fraction or int64 cap. It returns the exact
// nanosecond value.
func exactParse(text string) (*big.Int, bool) {
	s := text
	negative := false
	if len(s) > 0 && (s[0] == '-' || s[0] == '+') {
		negative = s[0] == '-'
		s = s[1:]
	}
	if s == "0" {
		return new(big.Int), true
	}
	if s == "" {
		return nil, false
	}

	total := new(big.Int)
	for len(s) > 0 {
		i := 0
		for i < len(s) && isDigit(s[i]) {
			i++
		}
		integerDigits := i

		fractionStart, fractionEnd := 0, 0
		hasDot := false
		if i < len(s) && s[i] == '.' {
			hasDot = true
			i++
			fractionStart = i
			for i < len(s) && isDigit(s[i]) {
				i++
			}
			fractionEnd = i
		}
		if integerDigits == 0 && (!hasDot || fractionEnd == fractionStart) {
			return nil, false
		}

		if i >= len(s) || isDigit(s[i]) || s[i] == '.' {
			return nil, false
		}
		unitStart := i
		for i < len(s) && !isDigit(s[i]) && s[i] != '.' {
			i++
		}
		unit, ok := units[s[unitStart:i]]
		if !ok {
			return nil, false
		}

		integer := new(big.Int)
		if integerDigits > 0 {
			if _, ok := integer.SetString(s[:integerDigits], 10); !ok {
				return nil, false
			}
		}
		component := new(big.Int).Mul(integer, unit)

		if fractionEnd > fractionStart {
			digits := s[fractionStart:fractionEnd]
			fraction := new(big.Int)
			if _, ok := fraction.SetString(digits, 10); !ok {
				return nil, false
			}
			numerator := new(big.Int).Mul(fraction, unit)
			denominator := new(big.Int).Exp(big.NewInt(10), big.NewInt(int64(len(digits))), nil)
			component.Add(component, new(big.Int).Quo(numerator, denominator))
		}
		total.Add(total, component)
		s = s[i:]
	}

	if negative {
		total.Neg(total)
	}
	return total, true
}

func isDigit(c byte) bool { return c >= '0' && c <= '9' }

// leadingIntegerAboveInt64 reports whether the first number in text is above
// Go's int64 cap, which is where Go's leadingInt fails before looking for a
// unit.
func leadingIntegerAboveInt64(text string) bool {
	s := text
	if len(s) > 0 && (s[0] == '-' || s[0] == '+') {
		s = s[1:]
	}
	i := 0
	for i < len(s) && isDigit(s[i]) {
		i++
	}
	if i == 0 {
		return false
	}
	n, ok := new(big.Int).SetString(s[:i], 10)
	if !ok {
		return false
	}
	return n.Cmp(big.NewInt(1<<63-1)) > 0
}

type zigAnswer struct {
	ok    bool
	value uint64
	err   string
}

func runZig(cases []string) ([]zigAnswer, error) {
	_, file, _, _ := runtime.Caller(0)
	dir := filepath.Dir(file)
	root := filepath.Clean(filepath.Join(dir, "..", "..", ".."))

	var input strings.Builder
	for _, c := range cases {
		input.WriteString(c)
		input.WriteByte('\n')
	}
	cmd := exec.Command("zig", "run",
		"--dep", "duration",
		"-Mroot=docs/slop/parse-duration/oracle.zig",
		"-Mduration=src/time/Duration.zig",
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

	lines := strings.Split(strings.TrimSuffix(string(output), "\n"), "\n")
	if len(lines) != len(cases) {
		return nil, fmt.Errorf("zig oracle returned %d lines for %d cases", len(lines), len(cases))
	}
	answers := make([]zigAnswer, len(cases))
	for i, line := range lines {
		switch {
		case strings.HasPrefix(line, "OK "):
			value, err := strconv.ParseUint(strings.TrimPrefix(line, "OK "), 10, 64)
			if err != nil {
				return nil, fmt.Errorf("zig line %d: %q: %w", i, line, err)
			}
			answers[i] = zigAnswer{ok: true, value: value}
		case strings.HasPrefix(line, "ERR "):
			answers[i] = zigAnswer{err: strings.TrimPrefix(line, "ERR ")}
		default:
			return nil, fmt.Errorf("zig line %d: %q", i, line)
		}
	}
	return answers, nil
}

func addCase(seen map[string]bool, cases *[]string, text string) {
	if strings.ContainsAny(text, "\n\r") {
		return
	}
	if !seen[text] {
		seen[text] = true
		*cases = append(*cases, text)
	}
}

func buildCases() []string {
	seen := make(map[string]bool)
	var cases []string
	add := func(texts ...string) {
		for _, text := range texts {
			addCase(seen, &cases, text)
		}
	}

	// Go's parseDurationTests and parseDurationErrorTests, from
	// src/time/time_test.go, plus zirenv's parseMs cases.
	add(
		"0", "5s", "30s", "1478s", "-5s", "+5s", "-0", "+0",
		"5.0s", "5.6s", "5.s", ".5s", "1.0s", "1.00s", "1.004s",
		"1.0040s", "100.00100s", "10ns", "11us", "12µs", "12μs",
		"13ms", "14s", "15m", "16h", "3h30m", "10.5s4m", "-2m3.4s",
		"1h2m3s4ms5us6ns", "39h9m14.425s", "52763797000ns",
		"0.3333333333333333333h", "9007199254740993ns",
		"9223372036854775807ns", "9223372036854775.807us",
		"9223372036s854ms775us807ns", "-9223372036854775808ns",
		"-9223372036854775.808us", "-9223372036s854ms775us808ns",
		"-2562047h47m16.854775808s", "0.100000000000000000000h",
		"0.830103483285477580700h",
		"", "3", "-", "s", ".", "-.", ".s", "+.s", "1d",
		"\x85\x85", "\xff\xff", "hello \xff\xff world",
		"\xef\xbf\xbd", "\xef\xbf\xbd hello \xef\xbf\xbd world",
		"9223372036854775810ns", "9223372036854775808ns",
		"-9223372036854775809ns", "9223372036854776us", "3000000h",
		"9223372036854775.808us", "9223372036854ms775us808ns",
		"5s", "1m30s", "500ms", "1.5s", ".5s", "2h", "0", "5x",
	)

	numbers := []string{
		"0", "1", "5", "9", "10", "42", "123", "999", "1000", "007",
		"000", "9223372036854775807", "9223372036854775808",
		"18446744073709551615", "18446744073709551616",
		"000000000000000000001",
	}
	fractions := []string{
		"", ".", ".0", ".5", ".05", ".005", ".000000001",
		".0000000001", ".123456789", ".1234567890123456789",
		".12345678901234567890123456789", ".9999999999999999999",
		".99999999999999999999999999999999999999999999999999",
		".000000000001111111199999999999999999999999999999999999999999",
	}
	unitList := []string{"ns", "us", "µs", "μs", "ms", "s", "m", "h"}

	// Every unit with every number and fraction form, with each sign.
	for _, unit := range unitList {
		for _, number := range numbers {
			for _, fraction := range fractions {
				add(number + fraction + unit)
				add("+" + number + fraction + unit)
				add("-" + number + fraction + unit)
			}
		}
	}

	// Truncations of a few shapes: every prefix is a candidate.
	for _, text := range []string{
		"1h2m3.5s4ms5us6ns", "0.3333333333333333333h",
		"1.5h30m", "10.5s4m", "-0.000000001s", "1µs2μs3ms",
		"18446744073709551615ns", "000000000000000000001s",
		"1.0000000000000000000001s", "1h2m3x", " 1s", "1s ",
	} {
		for i := 0; i <= len(text); i++ {
			add(text[:i])
		}
	}

	// Short exhaustive strings from a syntax-sized alphabet.
	alphabet := []byte("0123456789.nsumh+- ")
	for _, a := range alphabet {
		add(string([]byte{a}))
		for _, b := range alphabet {
			add(string([]byte{a, b}))
			for _, c := range alphabet {
				add(string([]byte{a, b, c}))
			}
		}
	}

	// Random strings that look like duration text.
	rng := rand.New(rand.NewSource(42))
	tokens := []string{
		"0", "1", "5", "9", "10", "123", ".", ".5", ".000000001",
		".999999999999999999999", "ns", "us", "µs", "μs", "ms", "s", "m", "h",
		"-", "+", " ", "\t", "x", "n", "u", "s", "m", "h",
	}
	for range 30_000 {
		var b strings.Builder
		for range 1 + rng.Intn(8) {
			b.WriteString(tokens[rng.Intn(len(tokens))])
		}
		add(b.String())
	}

	// Random bytes, so a byte class that is not a unit is exercised.
	for range 20_000 {
		length := rng.Intn(9)
		b := make([]byte, length)
		for i := range b {
			for {
				c := byte(rng.Intn(256))
				if c != '\n' && c != '\r' {
					b[i] = c
					break
				}
			}
		}
		add(string(b))
	}

	return cases
}

func main() {
	cases := buildCases()
	answers, err := runZig(cases)
	if err != nil {
		fmt.Fprintln(os.Stderr, err)
		os.Exit(1)
	}

	maxInt64 := big.NewInt(1<<63 - 1)
	maxUint64 := new(big.Int).Sub(new(big.Int).Lsh(big.NewInt(1), 64), big.NewInt(1))

	var goOK, goErr, zigOK, zigErr int
	var matchValue, expectedNegative, expectedRange, expectedExact, expectedClass, errorClassMismatch int
	var unexpected []string
	var exactList []string
	var rangeList []string
	var negativeList []string
	var classList []string

	for i, text := range cases {
		goDuration, goError := time.ParseDuration(text)
		goValue := big.NewInt(int64(goDuration))
		exact, exactOK := exactParse(text)
		zig := answers[i]

		if goError == nil {
			goOK++
		} else {
			goErr++
		}
		if zig.ok {
			zigOK++
		} else {
			zigErr++
		}

		switch {
		case goError == nil && zig.ok:
			zigValue := new(big.Int).SetUint64(zig.value)
			if exactOK && exact.Sign() >= 0 && exact.Cmp(maxUint64) <= 0 && zigValue.Cmp(exact) != 0 {
				unexpected = append(unexpected, fmt.Sprintf("exact %q go=%s zig=%s exact=%s", text, goValue, zigValue, exact))
			} else if goValue.Cmp(zigValue) == 0 {
				matchValue++
			} else if exactOK && zigValue.Cmp(exact) == 0 && goValue.Cmp(exact) != 0 {
				expectedExact++
				if len(exactList) < 40 {
					exactList = append(exactList, fmt.Sprintf("%q go=%s zig(exact)=%s", text, goValue, zigValue))
				}
			} else {
				unexpected = append(unexpected, fmt.Sprintf("value %q go=%s zig=%s exact=%v", text, goValue, zigValue, exact))
			}
		case goError == nil && !zig.ok:
			if zig.err == "Negative" && exactOK && exact.Sign() < 0 {
				expectedNegative++
				if len(negativeList) < 20 {
					negativeList = append(negativeList, fmt.Sprintf("%q go=%s zig=%s", text, goValue, zig.err))
				}
			} else {
				unexpected = append(unexpected, fmt.Sprintf("reject %q go=%s zig=%s", text, goValue, zig.err))
			}
		case goError != nil && zig.ok:
			zigValue := new(big.Int).SetUint64(zig.value)
			if exactOK && zigValue.Cmp(exact) == 0 {
				switch {
				case exact.Sign() >= 0 && exact.Cmp(maxUint64) <= 0 && exact.Cmp(maxInt64) > 0:
					expectedRange++
					if len(rangeList) < 20 {
						rangeList = append(rangeList, fmt.Sprintf("%q exact=%s", text, exact))
					}
				case exact.Sign() >= 0 && exact.Cmp(maxInt64) <= 0:
					// Go's float64 fraction rounded the value past its cap.
					expectedExact++
					if len(exactList) < 40 {
						exactList = append(exactList, fmt.Sprintf("%q go=reject zig(exact)=%s", text, zigValue))
					}
				default:
					unexpected = append(unexpected, fmt.Sprintf("accept %q go=%v zig=%s exact=%s", text, goError, zigValue, exact))
				}
			} else {
				unexpected = append(unexpected, fmt.Sprintf("accept %q go=%v zig=%s exact=%v ok=%v", text, goError, zigValue, exact, exactOK))
			}
		default:
			// Both rejected. Go has three error texts; map them to ours.
			goClass := "invalid"
			if strings.Contains(goError.Error(), "missing unit") {
				goClass = "missing"
			} else if strings.Contains(goError.Error(), "unknown unit") {
				goClass = "unit"
			}
			zigClass := "invalid"
			switch zig.err {
			case "MissingUnit":
				zigClass = "missing"
			case "InvalidUnit":
				zigClass = "unit"
			case "InvalidSyntax", "Overflow":
				zigClass = "invalid"
			}
			switch {
			case goClass == zigClass:
			case goClass == "invalid" && (zigClass == "missing" || zigClass == "unit") && leadingIntegerAboveInt64(text):
				// Go's leadingInt rejects the number before it looks for a
				// unit; our u64 parser gets as far as the unit. Same reject.
				expectedClass++
			default:
				errorClassMismatch++
				if len(classList) < 20 {
					classList = append(classList, fmt.Sprintf("%q go=%q zig=%s", text, goError.Error(), zig.err))
				}
			}
		}
	}

	fmt.Printf("cases: %d (go ok %d, go err %d; zig ok %d, zig err %d)\n", len(cases), goOK, goErr, zigOK, zigErr)
	fmt.Printf("both accept, equal value: %d\n", matchValue)
	fmt.Printf("intentional: negative (unsigned type): %d\n", expectedNegative)
	fmt.Printf("intentional: fits u64, above Go's int64: %d\n", expectedRange)
	fmt.Printf("intentional: exact fraction differs from Go float64: %d\n", expectedExact)
	fmt.Printf("intentional: unit error vs Go's integer cap: %d\n", expectedClass)
	fmt.Printf("unintended disagreements: %d\n", len(unexpected))
	fmt.Printf("error-class mismatches: %d\n", errorClassMismatch)
	for _, line := range exactList {
		fmt.Println("  exact:", line)
	}
	for _, line := range rangeList {
		fmt.Println("  range:", line)
	}
	for _, line := range negativeList {
		fmt.Println("  negative:", line)
	}
	for _, line := range classList {
		fmt.Println("  class:", line)
	}
	for _, line := range unexpected {
		fmt.Println("  UNINTENDED:", line)
	}
	if len(unexpected) != 0 || errorClassMismatch != 0 {
		os.Exit(1)
	}
}
