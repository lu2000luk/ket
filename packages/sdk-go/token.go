package ket

import (
	"crypto/hmac"
	"crypto/sha256"
	"encoding/base64"
	"errors"
	"fmt"
	"strconv"
	"strings"
	"time"
)

// IdentitySecret is one environment identity secret (01 §4.7), as revealed in the dashboard.
type IdentitySecret struct {
	// Env is the environment id the token is for (env_…).
	Env    string
	Kid    string
	Secret string
}

// MintOptions tune MintUserToken.
type MintOptions struct {
	// TTL is the lifetime, whole seconds from 1 s to 7 days; default 24 h.
	TTL time.Duration
	// Now is the issue time; default now.
	Now time.Time
}

const maxTTL = 7 * 24 * time.Hour

// jsonStr quotes a string exactly as JSON.stringify does, so tokens are byte-identical across SDKs.
func jsonStr(s string) string {
	var b strings.Builder
	b.WriteByte('"')
	for _, r := range strings.ToValidUTF8(s, "�") {
		switch r {
		case '"':
			b.WriteString(`\"`)
		case '\\':
			b.WriteString(`\\`)
		case '\b':
			b.WriteString(`\b`)
		case '\f':
			b.WriteString(`\f`)
		case '\n':
			b.WriteString(`\n`)
		case '\r':
			b.WriteString(`\r`)
		case '\t':
			b.WriteString(`\t`)
		default:
			if r < 0x20 {
				fmt.Fprintf(&b, `\u%04x`, r)
			} else {
				b.WriteRune(r)
			}
		}
	}
	b.WriteByte('"')
	return b.String()
}

var b64 = base64.RawURLEncoding

// MintUserToken mints a Ket user token (01 §4.7): a compact JWS, HS256 over the secret's bytes, with kid in the
// header and the claims. Send it with the user's browser or app events so Ket marks them identity_verified.
func MintUserToken(s IdentitySecret, appUserID string, o MintOptions) (string, error) {
	ttl := o.TTL
	if ttl == 0 {
		ttl = 24 * time.Hour
	}
	if ttl < time.Second || ttl > maxTTL || ttl%time.Second != 0 {
		return "", errors.New("ket: TTL must be whole seconds from 1 s to 7 days")
	}
	if appUserID == "" || len(appUserID) > 200 {
		return "", errors.New("ket: appUserID must be 1 to 200 bytes")
	}
	now := o.Now
	if now.IsZero() {
		now = time.Now()
	}
	iat := now.Unix()
	header := `{"alg":"HS256","typ":"JWT","kid":` + jsonStr(s.Kid) + `}`
	claims := `{"sub":` + jsonStr(appUserID) + `,"env":` + jsonStr(s.Env) + `,"iat":` + strconv.FormatInt(iat, 10) +
		`,"exp":` + strconv.FormatInt(iat+int64(ttl/time.Second), 10) + `,"kid":` + jsonStr(s.Kid) + `}`
	input := b64.EncodeToString([]byte(header)) + "." + b64.EncodeToString([]byte(claims))
	mac := hmac.New(sha256.New, []byte(s.Secret))
	mac.Write([]byte(input))
	return input + "." + b64.EncodeToString(mac.Sum(nil)), nil
}

// MintUserToken mints a user token with the client's IdentitySecret; Now defaults to the client's clock.
func (c *Client) MintUserToken(appUserID string, o MintOptions) (string, error) {
	if c.o.IdentitySecret == nil {
		return "", errors.New("ket: IdentitySecret is not configured")
	}
	if o.Now.IsZero() {
		o.Now = c.clock.Now()
	}
	return MintUserToken(*c.o.IdentitySecret, appUserID, o)
}
