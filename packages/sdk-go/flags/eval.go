package flags

import (
	"math"
	"slices"
	"strconv"
	"strings"
)

// Reasons and error codes of a Result (05 §4.4, flag-vectors README).
const (
	ReasonTargetingMatch = "TARGETING_MATCH"
	ReasonSplit          = "SPLIT"
	ReasonDefault        = "DEFAULT"
	ReasonDisabled       = "DISABLED"
	ReasonStatic         = "STATIC"
	ReasonError          = "ERROR"

	ErrFlagNotFound = "FLAG_NOT_FOUND"
	ErrTypeMismatch = "TYPE_MISMATCH"
	ErrNeedsRemote  = "NEEDS_REMOTE"
)

// Typed accessors (R-14).
const (
	TypeBoolean = "boolean"
	TypeString  = "string"
	TypeNumber  = "number"
	TypeInteger = "integer"
	TypeEnum    = "enum"
	TypeJSON    = "json"
)

// Result is one evaluation. Empty strings and a zero FlagVersion are absent. Value is nil, bool, float64,
// string, []any or map[string]any, and an int64 after a TypeInteger check.
type Result struct {
	Key          string
	Value        any
	Variant      string
	Reason       string
	ReasonDetail string
	RuleID       string
	FlagVersion  int64
	ErrorCode    string
	// exposure fields (05 §7.1)
	FlagID       string
	ExperimentID string
	Unit         string
	Track        bool
}

// Options are the caller's inputs of one evaluation.
type Options struct {
	// Default is served on any error.
	Default any
	// Type is a typed accessor (TypeBoolean…); "" is untyped. A mismatch serves Default with TYPE_MISMATCH.
	Type string
	// Now is the epoch ms of now().
	Now int64
}

type split struct {
	variant string
	weight  float64
}

type rule struct {
	id      string
	ok      bool
	cond    any
	salt    *string
	serve   string
	rollout float64
	split   []split
}

type flag struct {
	key, id, salt, off, bucketBy string
	fv                           int64
	enum                         []string
	stub, enabled, track         bool
	archived                     bool
	variants                     map[string]any
	prereq                       []prereq
	targets                      [][2]string // variant, set id
	rules                        []rule
	dflt                         rule
	expID, expRule               string
	server                       bool
}

type prereq struct {
	key     string
	allowed []string
}

// Ruleset is a loaded §4.3 payload, ready to evaluate. It is immutable and safe for concurrent use.
type Ruleset struct {
	flags   map[string]*flag
	loaded  *Loaded
	Version int64
}

func str(m map[string]any, k string) string {
	s, _ := m[k].(string)
	return s
}

func strs(v any) []string {
	var out []string
	l, _ := v.([]any)
	for _, x := range l {
		if s, ok := x.(string); ok {
			out = append(out, s)
		}
	}
	return out
}

func pair(v any) (any, any) {
	l, _ := v.([]any)
	if len(l) < 2 {
		return nil, nil
	}
	return l[0], l[1]
}

func serve(v any, id string, cond any, ok bool, salt *string) rule {
	r := rule{id: id, ok: ok, cond: cond, salt: salt, rollout: 100000}
	m, _ := v.(map[string]any)
	if s, has := m["serve"]; has {
		r.serve, _ = s.(string)
		return r
	}
	if f, isNum := m["rollout"].(float64); isNum {
		r.rollout = f
	}
	l, _ := m["split"].([]any)
	for _, x := range l {
		k, w := pair(x)
		ks, _ := k.(string)
		wf, _ := w.(float64)
		r.split = append(r.split, split{ks, wf})
	}
	return r
}

// LoadRuleset prepares a §4.3 payload once (sets, regexes, rule validation). A rule whose KIR does not validate
// never matches (OD-47).
func LoadRuleset(payload map[string]any) (*Ruleset, error) {
	l, err := Load(payload)
	if err != nil {
		return nil, err
	}
	rs := &Ruleset{flags: map[string]*flag{}, loaded: l}
	if v, ok := payload["version"].(float64); ok {
		rs.Version = int64(v)
	}
	list, _ := payload["flags"].([]any)
	for _, x := range list {
		d, ok := x.(map[string]any)
		if !ok {
			continue
		}
		fv, _ := d["fv"].(float64)
		f := &flag{
			key: str(d, "key"), id: str(d, "id"), salt: str(d, "salt"), off: str(d, "off"),
			bucketBy: str(d, "bucketBy"), fv: int64(fv), enum: strs(d["enum"]),
			stub: d["variants"] == nil, enabled: d["enabled"] == true, track: d["track"] != false,
			archived: d["archived"] == true, server: str(d, "locality") == "server",
			variants: map[string]any{},
		}
		if f.bucketBy == "" {
			f.bucketBy = "user"
		}
		vs, _ := d["variants"].([]any)
		for _, v := range vs {
			k, val := pair(v)
			if ks, ok := k.(string); ok {
				f.variants[ks] = val
			}
		}
		ps, _ := d["prereq"].([]any)
		for _, p := range ps {
			k, allowed := pair(p)
			ks, _ := k.(string)
			f.prereq = append(f.prereq, prereq{ks, strs(allowed)})
		}
		ts, _ := d["targets"].([]any)
		for _, t := range ts {
			v, set := pair(t)
			vs, _ := v.(string)
			_, id := pair(set)
			ids, _ := id.(string)
			f.targets = append(f.targets, [2]string{vs, ids})
		}
		rules, _ := d["rules"].([]any)
		for _, x := range rules {
			r, _ := x.(map[string]any)
			var salt *string
			if s, ok := r["salt"].(string); ok {
				salt = &s
			}
			f.rules = append(f.rules, serve(r, str(r, "id"), r["if"], Validate(r["if"], l) == nil, salt))
		}
		dv := d["default"]
		if dv == nil {
			dv = map[string]any{"serve": f.off}
		}
		f.dflt = serve(dv, "$default", true, true, nil)
		if exp, ok := d["exp"].(map[string]any); ok {
			f.expID, f.expRule = str(exp, "id"), str(exp, "rule")
		}
		rs.flags[f.key] = f
	}
	return rs, nil
}

// ServerKeys lists the server-locality flags: stubs that only Ket evaluates (POST /f/v1/evaluate).
func (rs *Ruleset) ServerKeys() []string {
	var out []string
	for k, f := range rs.flags {
		if f.stub || f.server {
			out = append(out, k)
		}
	}
	slices.Sort(out)
	return out
}

// IsServer reports whether key is a server-locality flag of this ruleset.
func (rs *Ruleset) IsServer(key string) bool {
	f := rs.flags[key]
	return f != nil && (f.stub || f.server)
}

type evalEnv struct {
	rs   *Ruleset
	ctx  map[string]any
	now  int64
	dflt any
	memo map[string]Result
}

// Evaluate runs the §4.4 algorithm for one flag, then the typed check of o.Type.
func (rs *Ruleset) Evaluate(key string, ctx map[string]any, o Options) Result {
	e := &evalEnv{rs: rs, ctx: ctx, now: o.Now, dflt: o.Default, memo: map[string]Result{}}
	var enum []string
	if f := rs.flags[key]; f != nil {
		enum = f.enum
	}
	return Typed(e.memoized(key, 0), enum, o)
}

func (e *evalEnv) memoized(key string, depth int) Result {
	if r, ok := e.memo[key]; ok {
		return r
	}
	r := e.step(key, depth)
	e.memo[key] = r
	return r
}

func errResult(key string, value any, code string, fv int64) Result {
	return Result{Key: key, Value: value, Reason: ReasonError, ErrorCode: code, FlagVersion: fv}
}

const maxPrereqDepth = 5

func (e *evalEnv) step(key string, depth int) Result {
	f := e.rs.flags[key]
	if f == nil {
		return errResult(key, e.dflt, ErrFlagNotFound, 0)
	}
	if f.stub {
		return errResult(key, e.dflt, ErrNeedsRemote, f.fv)
	}
	u := unit(f.bucketBy, e.ctx)
	var r Result
	if f.enabled {
		r = e.prereqs(f, u, depth)
	} else {
		r = hit(f, f.off, ReasonDisabled, u, "", "")
	}
	if f.archived {
		r.Reason = ReasonStatic
	}
	return r
}

func (e *evalEnv) prereqs(f *flag, u string, depth int) Result {
	for _, p := range f.prereq {
		if depth >= maxPrereqDepth || !slices.Contains(p.allowed, e.memoized(p.key, depth+1).Variant) {
			return hit(f, f.off, ReasonDefault, u, "PREREQUISITE_FAILED", "")
		}
	}
	for _, t := range f.targets {
		if set, ok := e.rs.loaded.sets[t[1]]; ok && u != "" {
			if _, in := set[u]; in {
				return hit(f, t[0], ReasonTargetingMatch, u, "TARGET", "")
			}
		}
	}
	missed := false
	for _, r := range f.rules {
		if !r.ok {
			continue
		}
		if c, err := EvalCondition(r.cond, e.ctx, e.rs.loaded, EvalOptions{Now: e.now, Unit: u}); err != nil || !c {
			continue
		}
		v, kind := pick(f, r, u)
		if kind == pickMissing {
			missed = true
		} else if kind == pickHit {
			reason := ReasonSplit
			if r.serve != "" {
				reason = ReasonTargetingMatch
			}
			return hit(f, v, reason, u, "", r.id)
		}
	}
	v, kind := pick(f, f.dflt, u)
	switch {
	case kind == pickMissing:
		return hit(f, f.off, ReasonDefault, u, "MISSING_UNIT", "")
	case kind == pickHit && f.dflt.serve == "":
		return hit(f, v, ReasonSplit, u, "", "$default")
	}
	if kind != pickHit {
		v = f.off
	}
	detail := ""
	if missed {
		detail = "MISSING_UNIT"
	}
	return hit(f, v, ReasonDefault, u, detail, "")
}

const (
	pickNone = iota
	pickHit
	pickMissing
)

func pick(f *flag, r rule, u string) (string, int) {
	if r.serve != "" {
		return r.serve, pickHit
	}
	if u == "" {
		return "", pickMissing
	}
	salt := f.salt
	if r.salt != nil {
		salt = *r.salt
	}
	if float64(Bucket(salt, "r", u)) >= r.rollout {
		return "", pickNone
	}
	// cumulative ranges in list order: variant i owns [Σw<i, Σw≤i)
	b := float64(Bucket(f.salt, "v", u))
	acc := 0.0
	for _, s := range r.split {
		acc += s.weight
		if b < acc {
			return s.variant, pickHit
		}
	}
	return "", pickNone
}

func hit(f *flag, variant, reason, u, detail, ruleID string) Result {
	r := Result{
		Key: f.key, Value: f.variants[variant], Variant: variant, Reason: reason, ReasonDetail: detail,
		RuleID: ruleID, FlagVersion: f.fv, FlagID: f.id, Track: f.track, Unit: u,
	}
	if f.expRule != "" && ruleID != "" && f.expRule == ruleID {
		r.ExperimentID = f.expID
	}
	return r
}

// unit is the bucketing unit (05 §4.1–4.2): a non-empty string, or a safe integer in base 10; "" is missing.
func unit(by string, ctx map[string]any) string {
	switch {
	case by == "anonymous":
		return unitStr(get(ctx, "user", "anonymousId"))
	case by == "usr":
		return unitStr(get(ctx, "user", "id"))
	case strings.HasPrefix(by, "attr:"):
		return unitStr(get(ctx, strings.Split(by[5:], ".")...))
	}
	if u := unitStr(get(ctx, "user", "appId")); u != "" {
		return u
	}
	return unitStr(get(ctx, "user", "anonymousId"))
}

func unitStr(v any) string {
	switch x := v.(type) {
	case string:
		return x
	case float64:
		if isSafeInt(x) {
			return strconv.FormatInt(int64(x), 10)
		}
	}
	return ""
}

func isSafeInt(f float64) bool { return f == math.Trunc(f) && math.Abs(f) <= maxSafe }

func get(v any, path ...string) any {
	for _, k := range path {
		m, ok := v.(map[string]any)
		if !ok {
			return nil
		}
		v = m[k]
	}
	return v
}

// Typed applies a typed accessor after a non-error result (R-14): boolean, string and number check the type,
// integer needs a safe integer (3.0 is 3, returned as int64), enum needs enum to hold the value and the default,
// json accepts anything. A mismatch serves the default with TYPE_MISMATCH.
func Typed(r Result, enum []string, o Options) Result {
	if r.Reason == ReasonError || o.Type == "" || o.Type == TypeJSON {
		return r
	}
	ok := false
	switch o.Type {
	case TypeBoolean:
		_, ok = r.Value.(bool)
	case TypeString:
		_, ok = r.Value.(string)
	case TypeNumber:
		_, ok = r.Value.(float64)
	case TypeInteger:
		if f, isNum := r.Value.(float64); isNum && isSafeInt(f) {
			r.Value, ok = int64(f), true
		}
	case TypeEnum:
		s, isStr := r.Value.(string)
		d, _ := o.Default.(string)
		ok = isStr && slices.Contains(enum, s) && slices.Contains(enum, d)
	}
	if ok {
		return r
	}
	e := errResult(r.Key, o.Default, ErrTypeMismatch, r.FlagVersion)
	e.FlagID = r.FlagID
	return e
}
