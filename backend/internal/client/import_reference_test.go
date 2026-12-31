package client

import (
	"os"
	"path/filepath"
	"testing"
	"time"
)

// serverPaths rewrites the fixture's references as an administrator's server would have them.
func serverPaths(t *testing.T, config, directory string) {
	t.Helper()
	changeYAML(t, config, func(m map[string]any) {
		pki := m["pki"].(map[string]any)
		for role, file := range map[string]string{"ca": "ca.cert", "cert": "host.cert", "key": "host.key"} {
			pki[role] = filepath.Join(directory, file)
		}
	})
}

// #129: a folder holding the referenced files imports without choosing each one.
func TestImportFindsReferencedNamesBesideConfiguration(t *testing.T) {
	config := fixture(t)
	folder := filepath.Dir(config)
	absent := filepath.Join(t.TempDir(), "etc", "nebula")
	serverPaths(t, config, absent)
	for _, selected := range []string{folder, config} {
		c, err := Inspect(selected, "", nil, time.Now())
		if err != nil {
			t.Fatal(err)
		}
		if c.Profile.Device != "test-mac" {
			t.Fatalf("device %q", c.Profile.Device)
		}
	}
	// Only the exact name counts: another file is never taken in its place.
	if err := os.Rename(filepath.Join(folder, "host.key"), filepath.Join(folder, "other.key")); err != nil {
		t.Fatal(err)
	}
	_, err := Inspect(folder, "", nil, time.Now())
	if p, ok := err.(*Problem); !ok || p.Code != "missing_file" || p.Field != "pki.key" {
		t.Fatalf("missing key: %v", err)
	}
	if _, err = Inspect(folder, "", map[string]string{"key": filepath.Join(folder, "other.key")}, time.Now()); err != nil {
		t.Fatalf("a chosen file must still work: %v", err)
	}
	// A chosen file that is missing is reported, not replaced.
	if err := os.Rename(filepath.Join(folder, "other.key"), filepath.Join(folder, "host.key")); err != nil {
		t.Fatal(err)
	}
	_, err = Inspect(folder, "", map[string]string{"key": filepath.Join(absent, "host.key")}, time.Now())
	code(t, err, "missing_file")
}

func TestImportKeepsUsingAnExistingReference(t *testing.T) {
	config := fixture(t)
	server := filepath.Join(t.TempDir(), "server")
	fixtureAt(t, server, time.Now().Add(24*time.Hour)) // same names, another identity
	serverPaths(t, config, server)
	c, err := Inspect(config, "", nil, time.Now())
	if err != nil {
		t.Fatal(err)
	}
	other, err := Inspect(filepath.Join(server, "config.yaml"), "", nil, time.Now())
	if err != nil {
		t.Fatal(err)
	}
	if c.Profile.Fingerprint != other.Profile.Fingerprint {
		t.Fatal("the referenced certificate must win over the one beside the configuration")
	}
	// Present but unreadable is a problem to report, not a reason to look elsewhere.
	if err := os.Chmod(filepath.Join(server, "host.key"), 0); err != nil {
		t.Fatal(err)
	}
	_, err = Inspect(config, "", nil, time.Now())
	code(t, err, "missing_file")
	// A same-named key that belongs to another identity is still rejected.
	if err := os.Remove(filepath.Join(server, "host.key")); err != nil {
		t.Fatal(err)
	}
	_, err = Inspect(config, "", nil, time.Now())
	code(t, err, "key_mismatch")
}

func TestImportFolderIgnoresHiddenCompanions(t *testing.T) {
	config := fixture(t)
	folder := filepath.Dir(config)
	if err := os.WriteFile(filepath.Join(folder, "._config.yaml"), []byte{0, 5, 22, 7}, 0600); err != nil {
		t.Fatal(err)
	}
	if _, err := Inspect(folder, "", nil, time.Now()); err != nil {
		t.Fatal(err)
	}
	if err := os.WriteFile(filepath.Join(folder, "second.yml"), []byte("a: 1"), 0600); err != nil {
		t.Fatal(err)
	}
	_, err := Inspect(folder, "", nil, time.Now())
	code(t, err, "ambiguous_config")
}
