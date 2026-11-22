// Package openfeature is an OpenFeature provider (github.com/open-feature/go-sdk) over the Ket Go SDK's local
// flag evaluation (05 §19). It is its own module so the core SDK does not depend on OpenFeature.
//
// Context mapping: targetingKey is user.appId, "anonymousId" is user.anonymousId, the keys group, device, app,
// ctx, client and env go to the same-named parts of the Ket context, and every other key is a user property.
package openfeature

import (
	"context"
	"encoding/json"

	of "github.com/open-feature/go-sdk/openfeature"
	ket "ket.dev/go"
	"ket.dev/go/flags"
)

// Provider evaluates through a Ket client; the client stays the caller's to Shutdown.
type Provider struct{ c *ket.Client }

// New wraps a client.
func New(c *ket.Client) *Provider { return &Provider{c} }

var (
	_ of.FeatureProvider = (*Provider)(nil)
	_ of.StateHandler    = (*Provider)(nil)
)

// Metadata names the provider.
func (p *Provider) Metadata() of.Metadata { return of.Metadata{Name: "ket"} }

// Hooks: none.
func (p *Provider) Hooks() []of.Hook { return nil }

// Init waits for the first rules payload (the client's InitTimeout).
func (p *Provider) Init(of.EvaluationContext) error { return p.c.Flags.Ready(context.Background()) }

// Shutdown does nothing: the client is the caller's.
func (p *Provider) Shutdown() {}

var topLevel = map[string]bool{"group": true, "device": true, "app": true, "ctx": true, "client": true, "env": true}

func evalContext(fc of.FlattenedContext) ket.EvalContext {
	user := map[string]any{}
	props := map[string]any{}
	top := map[string]any{"user": user}
	for k, v := range fc {
		switch {
		case k == of.TargetingKey:
			user["appId"] = v
		case k == "anonymousId":
			user["anonymousId"] = v
		case topLevel[k]:
			top[k] = v
		default:
			props[k] = v
		}
	}
	if len(props) > 0 {
		user["props"] = props
	}
	var ec ket.EvalContext
	b, _ := json.Marshal(top)
	_ = json.Unmarshal(b, &ec) // a part of the wrong shape is left out
	return ec
}

func resolve[T any](p *Provider, ctx context.Context, flag string, def T, typ string, fc of.FlattenedContext) of.GenericResolutionDetail[T] {
	d := p.c.Flags.Evaluate(ctx, evalContext(fc), flag, def, typ)
	v, ok := d.Value.(T)
	if !ok {
		v = def
	}
	meta := of.FlagMetadata{}
	if d.FlagVersion != 0 {
		meta["flagVersion"] = d.FlagVersion
	}
	if d.FlagID != "" {
		meta["flagId"] = d.FlagID
	}
	if d.RuleID != "" {
		meta["ruleId"] = d.RuleID
	}
	out := of.GenericResolutionDetail[T]{Value: v, ProviderResolutionDetail: of.ProviderResolutionDetail{
		Reason: of.Reason(d.Reason), Variant: d.Variant, FlagMetadata: meta,
	}}
	switch d.ErrorCode {
	case "":
	case flags.ErrFlagNotFound:
		out.ResolutionError = of.NewFlagNotFoundResolutionError(flag)
	case flags.ErrTypeMismatch:
		out.ResolutionError = of.NewTypeMismatchResolutionError(flag)
	case ket.ErrNotReady:
		out.ResolutionError = of.NewProviderNotReadyResolutionError("flag rules not loaded")
	case ket.ErrInvalidContext:
		out.ResolutionError = of.NewInvalidContextResolutionError("the evaluation context cannot be encoded")
	default:
		out.ResolutionError = of.NewGeneralResolutionError(d.ErrorCode)
	}
	return out
}

// BooleanEvaluation evaluates a boolean flag.
func (p *Provider) BooleanEvaluation(ctx context.Context, flag string, def bool, fc of.FlattenedContext) of.BoolResolutionDetail {
	return resolve(p, ctx, flag, def, flags.TypeBoolean, fc)
}

// StringEvaluation evaluates a string (or enum) flag.
func (p *Provider) StringEvaluation(ctx context.Context, flag string, def string, fc of.FlattenedContext) of.StringResolutionDetail {
	return resolve(p, ctx, flag, def, flags.TypeString, fc)
}

// FloatEvaluation evaluates a number flag.
func (p *Provider) FloatEvaluation(ctx context.Context, flag string, def float64, fc of.FlattenedContext) of.FloatResolutionDetail {
	return resolve(p, ctx, flag, def, flags.TypeNumber, fc)
}

// IntEvaluation evaluates an integer flag.
func (p *Provider) IntEvaluation(ctx context.Context, flag string, def int64, fc of.FlattenedContext) of.IntResolutionDetail {
	return resolve(p, ctx, flag, def, flags.TypeInteger, fc)
}

// ObjectEvaluation evaluates a flag of any type (JSON-shaped values).
func (p *Provider) ObjectEvaluation(ctx context.Context, flag string, def any, fc of.FlattenedContext) of.InterfaceResolutionDetail {
	return resolve(p, ctx, flag, def, flags.TypeJSON, fc)
}
