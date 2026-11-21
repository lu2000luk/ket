package flags

import (
	"errors"
	"fmt"
	"math"
	"regexp"
	"strings"
	"unicode"
	"unicode/utf8"

	"ket.dev/go/internal/jsonx"
)

// Decode parses JSON into the evaluator's value form; a number past the double range becomes a marker the loader
// rejects.
func Decode(data []byte) (any, error) { return jsonx.Plain(data) }

// Loaded holds the parts of a rule payload (05 §4.3) that KIR nodes point into, prepared once.
type Loaded struct {
	sets     map[string]map[any]struct{}
	regex    map[string]*regexp.Regexp // nil: in the payload but does not compile; Validate rejects trees using it
	segments map[string]any
}

// EvalOptions are the per-evaluation inputs of KIR.
type EvalOptions struct {
	// Now is the epoch ms returned by now().
	Now int64
	// Unit is the bucketing unit for bucket/layer; "" is none.
	Unit string
}

type kexError string

func (e kexError) Error() string { return string(e) }

func fail(format string, a ...any) { panic(kexError(fmt.Sprintf(format, a...))) }

// catch turns a KIR panic into an error; any other panic goes on.
func catch(err *error) {
	if r := recover(); r != nil {
		k, ok := r.(kexError)
		if !ok {
			panic(r)
		}
		*err = k
	}
}

const (
	maxDepth        = 600
	maxNodes        = 5000
	maxSteps        = 10_000
	maxIter         = 100
	maxRegexSubject = 1024
	maxSafe         = 1<<53 - 1
)

var arity = map[string]int{
	"v": 1, "has": 1, "==": 2, "!=": 2, "<": 2, "<=": 2, ">": 2, ">=": 2,
	"v<": 2, "v<=": 2, "v>": 2, "v>=": 2, "v==": 2, "in": 2, "not": 1, "?:": 3,
	"+": 2, "-": 2, "*": 2, "/": 2, "%": 2, "neg": 1, "re": 2, "exists": 3, "all": 3,
	"bucket": 1, "layer": 3, "seg": 1,
}

var fnArity = map[string]int{"size": 1, "startsWith": 2, "endsWith": 2, "contains": 2, "lower": 1, "upper": 1, "now": 0}

func hashable(v any) bool {
	switch v.(type) {
	case nil, bool, float64, string:
		return true
	}
	return false
}

// Load prepares a payload's sets, regexes and segments. A malformed payload is an error.
func Load(payload map[string]any) (*Loaded, error) {
	table := func(k string) (map[string]any, error) {
		switch t := payload[k].(type) {
		case nil:
			return map[string]any{}, nil
		case map[string]any:
			return t, nil
		}
		return nil, fmt.Errorf("payload %s is not an object", k)
	}
	l := &Loaded{sets: map[string]map[any]struct{}{}, regex: map[string]*regexp.Regexp{}}
	rx, err := table("regex")
	if err != nil {
		return nil, err
	}
	for id, src := range rx {
		var re *regexp.Regexp
		if s, ok := src.(string); ok {
			re, _ = regexp.Compile(s) // payload regexes are canonical and compile as RE2 as is (flag-vectors README)
		}
		l.regex[id] = re
	}
	sets, err := table("sets")
	if err != nil {
		return nil, err
	}
	for id, v := range sets {
		items, ok := v.([]any)
		if !ok {
			return nil, fmt.Errorf("set %s is not a list", id)
		}
		s := make(map[any]struct{}, len(items))
		for _, x := range items {
			if hashable(x) {
				s[x] = struct{}{} // lists and objects never match by identity, as a JS Set
			}
		}
		l.sets[id] = s
	}
	if l.segments, err = table("segments"); err != nil {
		return nil, err
	}
	return l, nil
}

// Validate checks a rule tree against its payload once, with the server loader's rejections: unknown opcodes,
// wrong arity, bad paths, missing sets/regexes/segments, depth over 600, more than 5000 nodes once segments
// expand, numbers past the double range. srv nodes are rejected too: server-only data never reaches an SDK.
func Validate(kir any, l *Loaded) (err error) {
	defer catch(&err)
	n := 0
	check(kir, l, 0, &n)
	return nil
}

func check(node any, l *Loaded, depth int, n *int) {
	if depth > maxDepth {
		fail("KIR nested deeper than %d", maxDepth)
	}
	if *n++; *n > maxNodes {
		fail("KIR has more than %d nodes", maxNodes)
	}
	switch node.(type) {
	case nil, bool, string, float64:
		return
	case jsonx.BadNumber:
		fail("number out of range")
	}
	a, ok := node.([]any)
	if !ok || len(a) == 0 {
		fail("not a KIR node")
	}
	op, ok := a[0].(string)
	if !ok {
		fail("not a KIR node")
	}
	args := a[1:]
	sub := func(x any) { check(x, l, depth+1, n) }
	want := func(k int) {
		if len(args) != k {
			fail("wrong arity for %s", op)
		}
	}
	switch op {
	case "v", "has":
		want(1)
		segments(a[1])
	case "list":
		for _, x := range args {
			sub(x)
		}
	case "in":
		want(2)
		sub(a[1])
		if r, ok := a[2].([]any); ok && len(r) > 0 && r[0] == "set" {
			id, ok := r[1%len(r)].(string)
			if len(r) != 2 || !ok || l.sets[id] == nil {
				fail("unknown set")
			}
			return
		}
		sub(a[2])
	case "and", "or":
		if len(args) < 1 {
			fail("%s needs arguments", op)
		}
		for _, x := range args {
			sub(x)
		}
	case "fn":
		name, _ := a[1%len(a)].(string)
		k, ok := fnArity[name]
		if len(args) < 1 || !ok {
			fail("bad fn")
		}
		if len(args) != k+1 {
			fail("fn %s takes %d arguments", name, k)
		}
		for _, x := range args[1:] {
			sub(x)
		}
	case "re":
		want(2)
		sub(a[1])
		id, ok := a[2].(string)
		if !ok || l.regex[id] == nil {
			fail("unknown or invalid regex")
		}
	case "exists", "all":
		want(3)
		if _, ok := a[2].(string); !ok {
			fail("%s needs a variable name", op)
		}
		sub(a[1])
		sub(a[3])
	case "bucket":
		want(1)
		if _, ok := a[1].(string); !ok {
			fail("bucket needs a salt")
		}
	case "layer":
		want(3)
		if _, ok := a[1].(string); !ok || !isInt(a[2]) || !isInt(a[3]) {
			fail("bad layer")
		}
	case "seg":
		want(1)
		id, ok := a[1].(string)
		seg, found := l.segments[id]
		if !ok || !found {
			fail("unknown segment")
		}
		sub(seg)
	default:
		// includes "set" outside `in` and "srv"
		k, ok := arity[op]
		if !ok {
			fail("unknown opcode %s", op)
		}
		want(k)
		for _, x := range args {
			sub(x)
		}
	}
}

func isInt(v any) bool {
	f, ok := v.(float64)
	return ok && f == math.Trunc(f) && !math.IsInf(f, 0)
}

type env struct {
	ctx   any
	l     *Loaded
	now   int64
	unit  string
	bound map[string]any
	steps int
}

// Evaluate evaluates a node to its value; any runtime error is an error.
func Evaluate(node any, ctx any, l *Loaded, o EvalOptions) (v any, err error) {
	defer catch(&err)
	if l == nil {
		l = &Loaded{}
	}
	e := &env{ctx: ctx, l: l, now: o.Now, unit: o.Unit, bound: map[string]any{}}
	return e.ev(node, 0), nil
}

// EvalCondition evaluates a rule condition: a bool, or an error (the rule does not match, OD-47).
func EvalCondition(node any, ctx any, l *Loaded, o EvalOptions) (bool, error) {
	v, err := Evaluate(node, ctx, l, o)
	if err != nil {
		return false, err
	}
	b, ok := v.(bool)
	if !ok {
		return false, errors.New("condition is not a bool")
	}
	return b, nil
}

func (e *env) ev(n any, depth int) any {
	a, ok := n.([]any)
	if !ok {
		return n
	}
	if depth > maxDepth {
		fail("KIR nested deeper than %d", maxDepth)
	}
	if e.steps++; e.steps > maxSteps {
		fail("evaluation budget of %d steps exceeded", maxSteps)
	}
	if len(a) == 0 {
		fail("not a KIR node")
	}
	op, ok := a[0].(string)
	if !ok {
		fail("not a KIR node")
	}
	if k, ok := arity[op]; ok && len(a) != k+1 {
		fail("wrong arity for %s", op)
	}
	d := depth + 1
	arg := func(i int) any { return e.ev(a[i], d) }
	switch op {
	case "v":
		return e.lookup(a[1])
	case "has":
		return e.lookup(a[1]) != nil
	case "list":
		out := make([]any, 0, len(a)-1)
		for _, x := range a[1:] {
			out = append(out, e.ev(x, d))
		}
		return out
	case "==":
		return equal(arg(1), arg(2))
	case "!=":
		return !equal(arg(1), arg(2))
	case "<", "<=", ">", ">=":
		return order(op, compare(arg(1), arg(2)))
	case "v<", "v<=", "v>", "v>=", "v==":
		return order(op[1:], CompareSemver(semver(arg(1)), semver(arg(2))))
	case "in":
		return e.member(a, d)
	case "and", "or":
		if len(a) < 2 {
			fail("%s needs arguments", op)
		}
		stop := op == "or"
		for i := 1; i < len(a); i++ {
			if boolean(arg(i)) == stop {
				return stop
			}
		}
		return !stop
	case "not":
		return !boolean(arg(1))
	case "?:":
		if boolean(arg(1)) {
			return arg(2)
		}
		return arg(3)
	case "+", "-", "*", "/", "%":
		return arith(op, arg(1), arg(2))
	case "neg":
		return arith("-", 0.0, arg(1))
	case "fn":
		return e.fn(a, d)
	case "re":
		s := arg(1)
		id, _ := a[2].(string)
		re := e.l.regex[id]
		if re == nil {
			fail("unknown regex %v", a[2])
		}
		str, ok := s.(string)
		if !ok {
			fail("matches() needs a string")
		}
		if utf8.RuneCountInString(str) > maxRegexSubject {
			fail("matches() subject is longer than %d characters", maxRegexSubject)
		}
		return re.MatchString(str)
	case "exists", "all":
		return e.iterate(op, a, d)
	case "bucket":
		return float64(Bucket(strArg(a[1]), "b", e.needUnit()))
	case "layer":
		b := float64(Bucket(strArg(a[1]), "l", e.needUnit()))
		lo, _ := a[2].(float64)
		hi, _ := a[3].(float64)
		return b >= lo && b < hi
	case "seg":
		id := strArg(a[1])
		seg, ok := e.l.segments[id]
		if !ok {
			fail("unknown segment %s", id)
		}
		return e.ev(seg, d)
	}
	// includes "set" outside `in` and "srv" (server-only data never reaches an SDK)
	fail("unknown opcode %s", op)
	return nil
}

func segments(p any) []string {
	switch x := p.(type) {
	case string:
		if x != "" {
			return strings.Split(x, ".")
		}
	case []any:
		if len(x) > 0 {
			out := make([]string, len(x))
			for i, s := range x {
				str, ok := s.(string)
				if !ok {
					fail("bad path")
				}
				out[i] = str
			}
			return out
		}
	}
	fail("bad path")
	return nil
}

func (e *env) lookup(p any) any {
	segs := segments(p)
	cur := e.ctx
	i := 0
	if v, ok := e.bound[segs[0]]; ok {
		cur, i = v, 1
	}
	for ; i < len(segs); i++ {
		m, ok := cur.(map[string]any)
		if !ok {
			return nil
		}
		if cur, ok = m[segs[i]]; !ok {
			return nil
		}
	}
	return cur
}

func equal(a, b any) bool {
	switch x := a.(type) {
	case nil:
		return b == nil
	case bool, float64, string:
		return a == b
	case []any:
		y, ok := b.([]any)
		if !ok || len(x) != len(y) {
			return false
		}
		for i := range x {
			if !equal(x[i], y[i]) {
				return false
			}
		}
		return true
	case map[string]any:
		y, ok := b.(map[string]any)
		if !ok || len(x) != len(y) {
			return false
		}
		for k, v := range x {
			w, ok := y[k]
			if !ok || !equal(v, w) {
				return false
			}
		}
		return true
	}
	return false
}

func typeOf(v any) string {
	switch v.(type) {
	case nil:
		return "null"
	case []any:
		return "list"
	case map[string]any:
		return "map"
	case float64:
		return "number"
	case string:
		return "string"
	case bool:
		return "boolean"
	}
	return "unknown"
}

func compare(a, b any) int {
	if x, ok := a.(float64); ok {
		if y, ok := b.(float64); ok {
			switch {
			case x < y:
				return -1
			case x > y:
				return 1
			}
			return 0
		}
	}
	if x, ok := a.(string); ok {
		if y, ok := b.(string); ok {
			return strings.Compare(x, y) // UTF-8 byte order is code point order
		}
	}
	fail("cannot order %s and %s", typeOf(a), typeOf(b))
	return 0
}

func order(op string, c int) bool {
	switch op {
	case "<":
		return c < 0
	case "<=":
		return c <= 0
	case ">":
		return c > 0
	case ">=":
		return c >= 0
	}
	return c == 0
}

func semver(v any) Semver {
	s, ok := v.(string)
	if ok {
		if sv, ok := ParseSemver(s); ok {
			return sv
		}
	}
	fail("invalid semver %v", v)
	return Semver{}
}

func (e *env) member(a []any, d int) bool {
	x := e.ev(a[1], d)
	if r, ok := a[2].([]any); ok && len(r) > 0 && r[0] == "set" {
		id := strArg(r[1%len(r)])
		set, ok := e.l.sets[id]
		if !ok {
			fail("unknown set %s", id)
		}
		if !hashable(x) {
			return false
		}
		_, in := set[x]
		return in
	}
	l, ok := e.ev(a[2], d).([]any)
	if !ok {
		fail("in needs a list")
	}
	for _, y := range l {
		if equal(y, x) {
			return true
		}
	}
	return false
}

func boolean(v any) bool {
	b, ok := v.(bool)
	if !ok {
		fail("expected a bool, got %s", typeOf(v))
	}
	return b
}

func strArg(v any) string {
	s, ok := v.(string)
	if !ok {
		fail("expected a string argument")
	}
	return s
}

func arith(op string, a, b any) any {
	if x, ok := a.(string); ok && op == "+" {
		if y, ok := b.(string); ok {
			return x + y
		}
	}
	x, ok1 := a.(float64)
	y, ok2 := b.(float64)
	if !ok1 || !ok2 {
		fail("cannot apply %s to %s and %s", op, typeOf(a), typeOf(b))
	}
	var r float64
	switch op {
	case "+":
		r = x + y
	case "-":
		r = x - y
	case "*":
		r = x * y
	default:
		if y == 0 {
			fail("division or modulo by zero")
		}
		if op == "/" {
			r = x / y
		} else if isInt(x) && isInt(y) {
			r = math.Mod(x, y) // truncates, sign of the dividend
		} else {
			fail("%% needs integers")
		}
	}
	if math.IsInf(r, 0) || math.IsNaN(r) {
		fail("number overflow")
	}
	return r
}

func (e *env) fn(a []any, d int) any {
	name, _ := a[1%len(a)].(string)
	k, ok := fnArity[name]
	if !ok || len(a) != k+2 {
		fail("bad fn %s", name)
	}
	if name == "now" {
		return float64(e.now)
	}
	x := e.ev(a[2], d)
	if name == "size" {
		if l, ok := x.([]any); ok {
			return float64(len(l))
		}
		s, ok := x.(string)
		if !ok {
			fail("size() needs a string or list")
		}
		return float64(utf8.RuneCountInString(s))
	}
	s, ok := x.(string)
	if !ok {
		fail("%s() needs a string", name)
	}
	if name == "lower" || name == "upper" {
		return caseMap(s, name == "upper")
	}
	p, ok := e.ev(a[3], d).(string)
	if !ok {
		fail("%s() needs a string argument", name)
	}
	switch name {
	case "startsWith":
		return strings.HasPrefix(s, p)
	case "endsWith":
		return strings.HasSuffix(s, p)
	}
	return strings.Contains(s, p)
}

// caseMap maps per code point with the Unicode default mapping and no locale. Go's mapping is the simple one;
// where the full mapping expands to several code points the code point stays unchanged (05 §3.6), which differs
// from the simple mapping only for U+0130 (lower) and the Greek iota-subscript letters (upper).
func caseMap(s string, up bool) string {
	return strings.Map(func(r rune) rune {
		if up {
			if (r >= 0x1f80 && r <= 0x1faf) || r == 0x1fb3 || r == 0x1fc3 || r == 0x1ff3 {
				return r
			}
			return unicode.ToUpper(r)
		}
		if r == 0x130 {
			return r
		}
		return unicode.ToLower(r)
	}, s)
}

func (e *env) iterate(op string, a []any, d int) bool {
	l, ok := e.ev(a[1], d).([]any)
	if !ok {
		fail("%s needs a list", op)
	}
	if len(l) > maxIter {
		fail("%s over more than %d elements", op, maxIter)
	}
	x := strArg(a[2])
	prev, had := e.bound[x]
	defer func() {
		if had {
			e.bound[x] = prev
		} else {
			delete(e.bound, x)
		}
	}()
	want := op == "exists"
	for _, el := range l {
		e.bound[x] = el
		if boolean(e.ev(a[3], d)) == want {
			return want
		}
	}
	return !want
}

func (e *env) needUnit() string {
	if e.unit == "" {
		fail("missing bucketing unit")
	}
	return e.unit
}
