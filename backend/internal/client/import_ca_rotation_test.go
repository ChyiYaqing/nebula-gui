package client

import (
	"bytes"
	"crypto/ed25519"
	"crypto/rand"
	"os"
	"path/filepath"
	"testing"
	"time"

	"github.com/slackhq/nebula/cert"
)

func expiredCA(t *testing.T) []byte {
	t.Helper()
	pub, priv, err := ed25519.GenerateKey(rand.Reader)
	if err != nil {
		t.Fatal(err)
	}
	now := time.Now()
	ca, err := (&cert.TBSCertificate{Version: cert.Version2, Name: "Old CA", IsCA: true, Curve: cert.Curve_CURVE25519, NotBefore: now.Add(-48 * time.Hour), NotAfter: now.Add(-time.Hour), PublicKey: pub}).Sign(nil, cert.Curve_CURVE25519, priv)
	if err != nil {
		t.Fatal(err)
	}
	pem, err := ca.MarshalPEM()
	if err != nil {
		t.Fatal(err)
	}
	return pem
}

// During a CA rotation the bundle keeps the old CA after it expires (#132). The App and the
// helper must both accept what the kernel accepts, and nothing more.
func TestCABundleDuringRotation(t *testing.T) {
	old := expiredCA(t)
	for name, tt := range map[string]struct {
		bundle func(current []byte) []byte
		want   string
	}{
		"expired first":      {func(c []byte) []byte { return bytes.Join([][]byte{old, c}, nil) }, ""},
		"expired last":       {func(c []byte) []byte { return bytes.Join([][]byte{c, old}, nil) }, ""},
		"only expired":       {func([]byte) []byte { return old }, "invalid_ca"},
		"damaged after both": {func(c []byte) []byte { return bytes.Join([][]byte{old, c, []byte("-----BEGIN NEBULA CERTIFICATE V2-----\n!\n")}, nil) }, "invalid_ca"},
		"issuer missing":     {func([]byte) []byte { return bytes.Join([][]byte{old, otherCA(t)}, nil) }, "untrusted_certificate"},
	} {
		t.Run(name, func(t *testing.T) {
			path := fixture(t)
			file := filepath.Join(filepath.Dir(path), "ca.cert")
			current, err := os.ReadFile(file)
			if err != nil {
				t.Fatal(err)
			}
			if err = os.WriteFile(file, tt.bundle(current), 0600); err != nil {
				t.Fatal(err)
			}
			_, imported := Inspect(path, "", nil, time.Now())
			_, inline := validateInline(inlineFixture(t, path), t.TempDir())
			for who, err := range map[string]error{"import": imported, "helper": inline} {
				if tt.want != "" {
					code(t, err, tt.want)
				} else if err != nil {
					t.Errorf("%s rejected the bundle: %v", who, err)
				}
			}
		})
	}
}

func otherCA(t *testing.T) []byte {
	t.Helper()
	pem, err := os.ReadFile(filepath.Join(filepath.Dir(fixture(t)), "ca.cert"))
	if err != nil {
		t.Fatal(err)
	}
	return pem
}
