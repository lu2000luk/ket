package wire_test

import (
	"bytes"
	"compress/flate"
	"compress/gzip"
	"io"
	"os"
	"path/filepath"
	"strings"
	"testing"

	"github.com/klauspost/compress/zstd"
	"ket.dev/go/internal/jsonx"
	"ket.dev/go/wire"
)

// The golden vectors, read in place (SDK_SPEC.md §5).
var vectorDir = filepath.Join("..", "..", "wire", "vectors")

func get(p wire.Props, k string) any {
	for _, e := range p {
		if e.Key == k {
			return e.Value
		}
	}
	return nil
}

func str(v any) string {
	s, _ := v.(string)
	return s
}

func propsOf(v any) wire.Props {
	p, _ := v.(wire.Props)
	return p
}

func event(p wire.Props) wire.Event {
	e := wire.Event{
		Event:       str(get(p, "event")),
		TS:          get(p, "ts").(int64),
		UUID:        str(get(p, "uuid")),
		AnonymousID: str(get(p, "anonymous_id")),
		AppUserID:   str(get(p, "app_user_id")),
		SessionID:   str(get(p, "session_id")),
		Context:     propsOf(get(p, "context")),
		Properties:  propsOf(get(p, "properties")),
		Set:         propsOf(get(p, "set")),
		SetOnce:     propsOf(get(p, "set_once")),
	}
	if c, ok := get(p, "consent").(int64); ok {
		e.Consent = uint16(c)
	}
	if u, ok := get(p, "unset").([]any); ok {
		e.Unset = []string{}
		for _, k := range u {
			e.Unset = append(e.Unset, k.(string))
		}
	}
	if g, ok := get(p, "groups").(wire.Props); ok {
		e.Groups = wire.Groups{}
		for _, x := range g {
			e.Groups = append(e.Groups, [2]string{x.Key, x.Value.(string)})
		}
	}
	return e
}

func decompress(t *testing.T, c wire.Codec, data []byte) []byte {
	t.Helper()
	var r io.Reader
	switch c {
	case wire.CodecDeflateRaw:
		r = flate.NewReader(bytes.NewReader(data))
	case wire.CodecGzip:
		g, err := gzip.NewReader(bytes.NewReader(data))
		if err != nil {
			t.Fatal(err)
		}
		r = g
	case wire.CodecZstd:
		d, err := zstd.NewReader(bytes.NewReader(data))
		if err != nil {
			t.Fatal(err)
		}
		defer d.Close()
		r = d
	}
	out, err := io.ReadAll(r)
	if err != nil {
		t.Fatal(err)
	}
	return out
}

func TestEncodeVectors(t *testing.T) {
	files, _ := filepath.Glob(filepath.Join(vectorDir, "*.json"))
	n := 0
	for _, f := range files {
		raw, err := os.ReadFile(f)
		if err != nil {
			t.Fatal(err)
		}
		v, err := jsonx.Ordered(raw)
		if err != nil {
			t.Fatalf("%s: %v", f, err)
		}
		vec := v.(wire.Props)
		if get(vec, "kind") != "encode" {
			continue // decode and reject vectors need a decoder; SDKs only encode
		}
		n++
		name := filepath.Base(f)
		t.Run(name, func(t *testing.T) {
			in := get(vec, "input").(wire.Props)
			var b wire.Batch
			for _, e := range get(in, "events").([]any) {
				b.Events = append(b.Events, event(e.(wire.Props)))
			}
			if ids, ok := get(in, "identity").([]any); ok {
				for _, x := range ids {
					p := x.(wire.Props)
					b.Identity = append(b.Identity, wire.Identity{AppUserID: str(get(p, "app_user_id")), Token: str(get(p, "token"))})
				}
			}
			b.SDKStats = propsOf(get(in, "sdk_stats"))
			body, err := wire.EncodeBody(b, nil)
			if err != nil {
				t.Fatal(err)
			}
			want, err := os.ReadFile(strings.TrimSuffix(f, ".json") + ".kpk")
			if err != nil {
				t.Fatal(err)
			}
			fr := get(vec, "frame").(wire.Props)
			o := wire.FrameOptions{
				BatchID:    str(get(fr, "batch_id")),
				SentAt:     get(fr, "sent_at_ms").(int64),
				EventCount: len(b.Events),
				Codec:      wire.Codec(get(fr, "codec").(int64)),
				CRC:        get(fr, "crc") == true,
				Retry:      get(fr, "retry") == true,
			}
			if o.Codec != wire.CodecNone {
				at := 36
				if o.CRC {
					at = 40
				}
				o.Data = want[at:]
				if got := decompress(t, o.Codec, o.Data); !bytes.Equal(got, body) {
					t.Fatalf("body differs from the vector's decompressed data")
				}
				// our own compressor must round-trip (its bytes may differ from the vector's)
				z, err := wire.Compress(body, o.Codec)
				if err != nil {
					t.Fatal(err)
				}
				if !bytes.Equal(decompress(t, o.Codec, z), body) {
					t.Fatal("Compress does not round-trip")
				}
			}
			frame, err := wire.EncodeFrame(body, o)
			if err != nil {
				t.Fatal(err)
			}
			if !bytes.Equal(frame, want) {
				t.Fatalf("frame differs:\n got %x\nwant %x", frame, want)
			}
		})
	}
	if n < 14 {
		t.Fatalf("only %d encode vectors found in %s", n, vectorDir)
	}
	t.Logf("%d encode vectors", n)
}

func TestCRC32C(t *testing.T) {
	if got := wire.CRC32C([]byte("123456789")); got != 0xE3069283 {
		t.Fatalf("check value %08x", got)
	}
}

func TestRestampAndDerive(t *testing.T) {
	body, _ := wire.EncodeBody(wire.Batch{Events: []wire.Event{{Event: "e", TS: 5, AnonymousID: "a"}}}, nil)
	f, _ := wire.EncodeFrame(body, wire.FrameOptions{BatchID: "019aa0f1-2c3d-7a11-9b22-334455667788", SentAt: 1, EventCount: 1})
	wire.Restamp(f, 0x0102030405, true)
	if f[5] != 4 || f[24] != 5 || f[28] != 1 {
		t.Fatalf("header % x", f[:36])
	}
	// SPEC.md §11: the derived uuids of the worked example
	u, _ := wire.DeriveUUID(1795168801500, "019aa0f1-2c3d-7a11-9b22-334455667788", 1)
	if u != "01a1f866-12dc-7a11-9b22-334455667789" {
		t.Fatal(u)
	}
}
