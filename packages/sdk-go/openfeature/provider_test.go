package openfeature_test

import (
	"context"
	"io"
	"net/http"
	"os"
	"path/filepath"
	"strings"
	"testing"

	of "github.com/open-feature/go-sdk/openfeature"
	ket "ket.dev/go"
	ketof "ket.dev/go/openfeature"
)

const rules = `{"v":1,"version":1,"flags":[
{"key":"on","id":"flg_on","fv":4,"type":"boolean","salt":"s","enabled":true,"variants":[["off",false],["on",true]],"off":"off",
 "rules":[{"id":"r1","if":["==",["v","user.props.plan"],"pro"],"serve":"on"}],"default":{"serve":"off"},"locality":"local"},
{"key":"n","id":"flg_n","fv":1,"type":"integer","salt":"s","enabled":true,"variants":[["a",42]],"off":"a","default":{"serve":"a"},"locality":"local"}]}`

type ok struct{}

func (ok) RoundTrip(*http.Request) (*http.Response, error) {
	return &http.Response{StatusCode: 200, Header: http.Header{}, Body: io.NopCloser(strings.NewReader("{}"))}, nil
}

func TestProvider(t *testing.T) {
	path := filepath.Join(t.TempDir(), "rules.json")
	if err := os.WriteFile(path, []byte(rules), 0o600); err != nil {
		t.Fatal(err)
	}
	c, err := ket.New("ket_sk_test", ket.Options{Host: "https://ket.test", RulesPath: path, Transport: ok{}})
	if err != nil {
		t.Fatal(err)
	}
	defer c.Shutdown(context.Background())
	p := ketof.New(c)
	ctx := context.Background()
	fc := of.FlattenedContext{of.TargetingKey: "user-1", "plan": "pro"}
	b := p.BooleanEvaluation(ctx, "on", false, fc)
	if !b.Value || b.Reason != of.TargetingMatchReason || b.Variant != "on" || b.FlagMetadata["flagVersion"] != int64(4) {
		t.Fatalf("%+v", b)
	}
	if b := p.BooleanEvaluation(ctx, "on", true, of.FlattenedContext{of.TargetingKey: "user-2"}); b.Value || b.Reason != of.DefaultReason {
		t.Fatalf("%+v", b)
	}
	if i := p.IntEvaluation(ctx, "n", 0, fc); i.Value != 42 {
		t.Fatalf("%+v", i)
	}
	if s := p.StringEvaluation(ctx, "n", "d", fc); s.Value != "d" || s.ResolutionError.Error() == "" {
		t.Fatalf("type mismatch: %+v", s)
	}
	if s := p.StringEvaluation(ctx, "missing", "d", fc); s.Value != "d" || !strings.Contains(s.ResolutionError.Error(), "FLAG_NOT_FOUND") {
		t.Fatalf("not found: %+v", s)
	}
	if err := p.Init(of.EvaluationContext{}); err != nil {
		t.Fatal(err)
	}
}
