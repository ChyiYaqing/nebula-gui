package client

import (
	"path/filepath"
	"testing"
	"time"
)

// #133: the App asks before it gives up the current connection.
func TestCheckReportsUnusableNetworkWhileAnotherIsConnected(t *testing.T) {
	store, engine := openStore(t), &fakeEngine{}
	s := NewService(store, engine)
	var ids []string
	for _, name := range []string{"current", "usable", "rejected"} {
		candidate, err := Inspect(fixture(t), name, nil, time.Now())
		if err != nil {
			t.Fatal(err)
		}
		saved, err := store.Save(candidate, "")
		if err != nil {
			t.Fatal(err)
		}
		ids = append(ids, saved.ID)
		if name == "rejected" {
			changeYAML(t, filepath.Join(store.root, "profiles", saved.ID, saved.Version, "config.yaml"), func(m map[string]any) {
				m["tun"].(map[string]any)["unsafe_routes"] = []any{map[string]any{"route": "10.9.0.0/16", "via": "10.73.0.1"}}
			})
		}
	}
	if r := request(s, "connect", ids[0]); r.Error != nil {
		t.Fatal(r.Error)
	}
	if r := request(s, "check", ids[1]); r.Error != nil {
		t.Errorf("a usable network was rejected: %v", r.Error)
	}
	if r := request(s, "check", ids[2]); r.Error == nil || r.Error.Code != "unsupported" {
		t.Errorf("wanted unsupported; got %+v", r.Error)
	}
	status := s.status()
	if status.State != "started" || status.ProfileID != ids[0] || status.Error != nil || engine.starts != 1 || engine.stops != 0 {
		t.Errorf("checking changed the connection: %+v, starts %d, stops %d", status, engine.starts, engine.stops)
	}
}
