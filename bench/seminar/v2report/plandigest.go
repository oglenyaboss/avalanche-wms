package v2report

import (
	"bytes"
	"crypto/sha256"
	"encoding/hex"
	"encoding/json"
	"fmt"
	"io"
	"math"
	"math/big"
	"sort"
	"strconv"
	"strings"
)

// computePlanSHA256 recomputes the #142 plan digest exactly as the
// producer does (run-v2.sh write_plan_fresh/verify_plan_sha): take the
// full raw plan object (no fields dropped, additive fields preserved),
// remove only plan_sha256, serialize with recursively sorted keys and
// compact comma/colon separators using Python json.dumps defaults
// (ensure_ascii=True), then SHA-256 hex. Numbers are decoded with
// UseNumber so typed values are never silently changed: integer
// literals stay integers (arbitrary precision), float literals are
// formatted with Python repr semantics.
func computePlanSHA256(raw []byte) (string, error) {
	dec := json.NewDecoder(bytes.NewReader(raw))
	dec.UseNumber()
	var plan map[string]any
	if err := dec.Decode(&plan); err != nil {
		return "", fmt.Errorf("decode plan object: %w", err)
	}
	// Reject trailing data after the object.
	var extra any
	if err := dec.Decode(&extra); err != io.EOF {
		if err == nil {
			return "", fmt.Errorf("trailing JSON data after plan object")
		}
		return "", fmt.Errorf("trailing data after plan object: %w", err)
	}
	delete(plan, "plan_sha256")
	canon, err := pythonJSONDumps(plan)
	if err != nil {
		return "", err
	}
	sum := sha256.Sum256([]byte(canon))
	return hex.EncodeToString(sum[:]), nil
}

func pythonJSONDumps(v any) (string, error) {
	var b strings.Builder
	if err := writePythonJSON(&b, v); err != nil {
		return "", err
	}
	return b.String(), nil
}

func writePythonJSON(b *strings.Builder, v any) error {
	switch x := v.(type) {
	case nil:
		b.WriteString("null")
	case bool:
		if x {
			b.WriteString("true")
		} else {
			b.WriteString("false")
		}
	case json.Number:
		s, err := pythonNumber(x.String())
		if err != nil {
			return err
		}
		b.WriteString(s)
	case string:
		b.WriteString(pythonJSONString(x))
	case []any:
		b.WriteByte('[')
		for i, e := range x {
			if i > 0 {
				b.WriteByte(',')
			}
			if err := writePythonJSON(b, e); err != nil {
				return err
			}
		}
		b.WriteByte(']')
	case map[string]any:
		keys := make([]string, 0, len(x))
		for k := range x {
			keys = append(keys, k)
		}
		sort.Strings(keys)
		b.WriteByte('{')
		for i, k := range keys {
			if i > 0 {
				b.WriteByte(',')
			}
			b.WriteString(pythonJSONString(k))
			b.WriteByte(':')
			if err := writePythonJSON(b, x[k]); err != nil {
				return err
			}
		}
		b.WriteByte('}')
	default:
		return fmt.Errorf("unsupported JSON value type %T", v)
	}
	return nil
}

func pythonNumber(s string) (string, error) {
	if strings.ContainsAny(s, ".eE") {
		f, err := strconv.ParseFloat(s, 64)
		if err != nil {
			return "", fmt.Errorf("parse float %q: %w", s, err)
		}
		return pythonFloatRepr(f)
	}
	n, ok := new(big.Int).SetString(s, 10)
	if !ok {
		return "", fmt.Errorf("parse integer %q", s)
	}
	return n.String(), nil
}

// pythonFloatRepr formats f exactly like Python repr(float) (shortest
// round-trip digits from Go's 'e' format, then CPython notation rules).
func pythonFloatRepr(f float64) (string, error) {
	if math.IsNaN(f) || math.IsInf(f, 0) {
		return "", fmt.Errorf("non-finite number %v cannot be hashed like Python json", f)
	}
	if f == 0 {
		if math.Signbit(f) {
			return "-0.0", nil
		}
		return "0.0", nil
	}
	// Shortest scientific form: -d.ddddde±XX
	sci := strconv.FormatFloat(f, 'e', -1, 64)
	mant, expStr, found := strings.Cut(sci, "e")
	if !found {
		return "", fmt.Errorf("unexpected float format %q", sci)
	}
	exp, err := strconv.Atoi(expStr)
	if err != nil {
		return "", err
	}
	neg := strings.HasPrefix(mant, "-")
	mant = strings.TrimPrefix(mant, "-")
	digits := strings.Replace(mant, ".", "", 1)
	decpt := exp + 1 // digits before decimal point in fixed notation
	var out string
	if decpt <= -4 || decpt >= 17 {
		// Scientific: d[.ddd]e±XX (exponent at least two digits)
		var sb strings.Builder
		if neg {
			sb.WriteByte('-')
		}
		sb.WriteByte(digits[0])
		if len(digits) > 1 {
			sb.WriteByte('.')
			sb.WriteString(digits[1:])
		}
		sign := "+"
		e := exp
		if e < 0 {
			sign = "-"
			e = -e
		}
		fmt.Fprintf(&sb, "e%s%02d", sign, e)
		out = sb.String()
	} else {
		var sb strings.Builder
		if neg {
			sb.WriteByte('-')
		}
		if decpt <= 0 {
			sb.WriteString("0.")
			sb.WriteString(strings.Repeat("0", -decpt))
			sb.WriteString(digits)
		} else if decpt >= len(digits) {
			sb.WriteString(digits)
			sb.WriteString(strings.Repeat("0", decpt-len(digits)))
			sb.WriteString(".0")
		} else {
			sb.WriteString(digits[:decpt])
			sb.WriteByte('.')
			sb.WriteString(digits[decpt:])
		}
		out = sb.String()
	}
	return out, nil
}

// pythonJSONString mirrors Python json.dumps(..., ensure_ascii=True)
// string escaping: short escapes for " \\ \n \r \t \b \f, \uXXXX for
// every other char outside 0x20..0x7E, surrogate pairs above U+FFFF.
func pythonJSONString(s string) string {
	var b strings.Builder
	b.WriteByte('"')
	for _, r := range s {
		switch r {
		case '"':
			b.WriteString(`\"`)
		case '\\':
			b.WriteString(`\\`)
		case '\n':
			b.WriteString(`\n`)
		case '\r':
			b.WriteString(`\r`)
		case '\t':
			b.WriteString(`\t`)
		case '\b':
			b.WriteString(`\b`)
		case '\f':
			b.WriteString(`\f`)
		default:
			if r < 0x20 || r > 0x7E {
				if r > 0xFFFF {
					v := r - 0x10000
					hi := 0xD800 + (v >> 10)
					lo := 0xDC00 + (v & 0x3FF)
					fmt.Fprintf(&b, `\u%04x\u%04x`, hi, lo)
				} else {
					fmt.Fprintf(&b, `\u%04x`, r)
				}
			} else {
				b.WriteRune(r)
			}
		}
	}
	b.WriteByte('"')
	return b.String()
}
