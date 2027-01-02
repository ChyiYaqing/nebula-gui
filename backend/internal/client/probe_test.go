package client

import "testing"

func TestProbeTargetScope(t *testing.T) {
	networks := []string{"10.73.0.2/24", "fd00:73::2/64"}
	for _, address := range []string{"10.73.0.3", "fd00:73::3"} {
		if _, _, err := validateProbeTarget(address, networks); err != nil {
			t.Fatal(err)
		}
	}
	for _, address := range []string{"10.73.0.2", "fd00:73::2", "10.74.0.3", "127.0.0.1", "::1", "224.0.0.1", "255.255.255.255", "10.73.0.255", "10.73.0.0", "example.com", "10.73.0.3;echo", "fd00:73::3%en0"} {
		if _, _, err := validateProbeTarget(address, networks); err == nil {
			t.Fatalf("accepted invalid target %s", address)
		}
	}
}
