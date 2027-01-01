package client

import (
	"os"
	"path/filepath"
	"testing"
	"time"
)

// #126: one unreadable profile stays visible and removable, and never hides the others.
func TestDamagedProfileDoesNotHideOthers(t *testing.T) {
	const saved = "Saved name"
	for name, c := range map[string]struct {
		damage func(profiles string, p Profile) error
		shown  string
	}{
		"index emptied": {func(d string, p Profile) error { return os.WriteFile(filepath.Join(d, p.ID+".json"), nil, 0600) }, "无法读取的网络"},
		"summary invalid": {func(d string, p Profile) error {
			return os.WriteFile(filepath.Join(d, p.ID, p.Version, "profile.json"), []byte("{"), 0600)
		}, saved},
		"configuration gone": {func(d string, p Profile) error { return os.Remove(filepath.Join(d, p.ID, p.Version, "config.yaml")) }, saved},
		"all versions gone":  {func(d string, p Profile) error { return os.RemoveAll(filepath.Join(d, p.ID)) }, saved},
	} {
		t.Run(name, func(t *testing.T) {
			store := openStore(t)
			candidate, err := Inspect(fixture(t), saved, nil, time.Now())
			if err != nil {
				t.Fatal(err)
			}
			bad, err := store.Save(candidate, "")
			if err != nil {
				t.Fatal(err)
			}
			candidate.Profile.Name = "Good"
			good, err := store.Save(candidate, "")
			if err != nil {
				t.Fatal(err)
			}
			profiles := filepath.Join(store.root, "profiles")
			if err := c.damage(profiles, bad); err != nil {
				t.Fatal(err)
			}
			s := NewService(store, &fakeEngine{})
			t.Cleanup(func() { s.Close() })
			response := request(s, "list", "")
			if response.Error != nil {
				t.Fatal(response.Error)
			}
			listed := response.Result.([]Profile)
			if len(listed) != 2 || listed[0].ID != good.ID || listed[0].Damaged != nil {
				t.Fatalf("listed %+v", listed)
			}
			if d := listed[1]; d.ID != bad.ID || d.Name != c.shown || d.Damaged == nil || d.Damaged.Message == "" || d.Networks == nil {
				t.Fatalf("damaged entry %+v", d)
			}
			if r := request(s, "connect", good.ID); r.Error != nil {
				t.Fatalf("the intact network must still connect: %v", r.Error)
			}
			if r := request(s, "remove", bad.ID); r.Error != nil {
				t.Fatalf("remove damaged: %v", r.Error)
			}
			if listed := request(s, "list", "").Result.([]Profile); len(listed) != 1 || listed[0].ID != good.ID {
				t.Fatalf("after removal %+v", listed)
			}
			if left, _ := filepath.Glob(filepath.Join(profiles, bad.ID+"*")); len(left) != 0 {
				t.Fatalf("left behind %v", left)
			}
		})
	}
}

// A removal interrupted after its marker was published is finished by the next refresh,
// even when the index was unreadable to begin with.
func TestInterruptedRemovalOfDamagedIndexResumes(t *testing.T) {
	store := openStore(t)
	candidate, err := Inspect(fixture(t), "", nil, time.Now())
	if err != nil {
		t.Fatal(err)
	}
	p, err := store.Save(candidate, "")
	if err != nil {
		t.Fatal(err)
	}
	profiles := filepath.Join(store.root, "profiles")
	if err := os.WriteFile(filepath.Join(profiles, p.ID+".json"), []byte("damaged"), 0600); err != nil {
		t.Fatal(err)
	}
	// An unexpected entry stops the first cleanup half-way.
	obstacle := filepath.Join(profiles, p.ID, "unexpected")
	if err := os.WriteFile(obstacle, nil, 0600); err != nil {
		t.Fatal(err)
	}
	if err := store.Remove(p.ID); err == nil {
		t.Fatal("cleanup must report that it is pending")
	}
	if err := os.Remove(obstacle); err != nil {
		t.Fatal(err)
	}
	if err := store.Prune(""); err != nil {
		t.Fatal(err)
	}
	if left, _ := filepath.Glob(filepath.Join(profiles, p.ID+"*")); len(left) != 0 {
		t.Fatalf("left behind %v", left)
	}
}

func TestRemoveUnknownProfileStillFails(t *testing.T) {
	store := openStore(t)
	for _, id := range []string{newID(), "../escape", ""} {
		if store.Remove(id) == nil {
			t.Errorf("removed %q", id)
		}
	}
}
