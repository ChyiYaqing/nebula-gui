package client

import (
	"net/netip"
	"testing"
)

func TestProbeLeavesFromTheLocalAddressOfTheMatchingNetwork(t *testing.T) {
	networks := []string{"10.73.0.2/24", "fd00:1::2/64"}
	for target, want := range map[string]string{"10.73.0.9": "10.73.0.2", "fd00:1::9": "fd00:1::2"} {
		if _, local, err := validateProbeTarget(target, networks); err != nil || local != netip.MustParseAddr(want) {
			t.Fatalf("%s: got %v %v", target, local, err)
		}
	}
}

// An address held by no interface must not fall back to the system routing
// table. Sending through a bound interface is covered by TestUnprivilegedICMPLoopback.
func TestProbeWithoutTheLocalInterfaceIsUnavailable(t *testing.T) {
	round, err := newSampleRound([]string{"10.255.255.1"}, []string{"10.255.255.254/24"}, overlayProbeSocket)
	if err != nil {
		t.Fatal(err)
	}
	defer round.close()
	if got := round.snapshot(); !got.Complete || got.Samples[0].Status != "unavailable" {
		t.Fatalf("sample without the Nebula interface = %+v", got)
	}
}
