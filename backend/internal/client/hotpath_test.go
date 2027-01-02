package client

import (
	"fmt"
	"net"
	"net/netip"
	"os"
	"path/filepath"
	"testing"
	"time"
)

type peersEngine struct {
	controlledEngine
	peers []Peer
}

func (e *peersEngine) Peers() []Peer { return e.peers }

func manyPeers(n int) []Peer {
	peers := make([]Peer, n)
	for i := range peers {
		peers[i] = Peer{Name: fmt.Sprintf("node-%d", i), Addresses: []string{fmt.Sprintf("10.73.%d.%d", i/250, i%250+1)}}
	}
	return peers
}

// One 3 s status poll: ordinary backend, real Unix socket, helper session, no kernel.
func BenchmarkStatusPoll(b *testing.B) {
	for _, n := range []int{3, 100, 1000} {
		b.Run(fmt.Sprintf("peers=%d", n), func(b *testing.B) {
			root, err := os.MkdirTemp("/private/tmp", "ng-b-")
			if err != nil {
				b.Fatal(err)
			}
			defer os.RemoveAll(root)
			path := filepath.Join(root, "h.sock")
			listener, err := net.ListenUnix("unix", &net.UnixAddr{Name: path, Net: "unix"})
			if err != nil {
				b.Fatal(err)
			}
			uid := uint32(os.Geteuid())
			server := &HelperServer{AllowedUID: uid, TemporaryRoot: root, NewEngine: func() Engine {
				return &peersEngine{controlledEngine{stopped: make(chan struct{})}, manyPeers(n)}
			}}
			done := make(chan struct{})
			go func() { _ = server.Serve(listener); close(done) }()
			candidate, err := Inspect(fixture(b), "", nil, time.Now())
			if err != nil {
				b.Fatal(err)
			}
			engine := &PrivilegedEngine{socket: path, serverUID: uid}
			if err = engine.Start(candidate.Config); err != nil {
				b.Fatal(err)
			}
			s := &Service{engine: engine, active: "x"}
			b.ReportAllocs()
			for b.Loop() {
				if got := s.status(); got.State != "started" || len(got.Peers) != n {
					b.Fatal(got.State, len(got.Peers))
				}
			}
			b.StopTimer()
			engine.Stop()
			listener.Close()
			<-done
		})
	}
}

func BenchmarkLogRingAdd(b *testing.B) {
	var ring logRing
	e := LogEntry{Level: "info", Message: "Handshake message received", Fields: []LogField{{"certName", "node"}, {"udpAddr", "198.51.100.20:4242"}, {"handshake.stage", "2"}}}
	for range logRingCapacity {
		ring.add(e)
	}
	b.ReportAllocs()
	for b.Loop() {
		ring.add(e)
	}
}

// The time `sample` holds the serial request loop, real sockets included.
func BenchmarkSampleRequest(b *testing.B) {
	for _, n := range []int{3, 64, 1000} {
		b.Run(fmt.Sprintf("nodes=%d", n), func(b *testing.B) {
			var addresses []string
			for _, p := range manyPeers(n) {
				addresses = append(addresses, p.Addresses[0])
			}
			for b.Loop() {
				r, err := newSampleRound(addresses, []string{"10.73.255.254/16"}, func(netip.Addr) (net.PacketConn, error) {
					return discardConn{}, nil
				})
				if err != nil || len(r.samples) != n {
					b.Fatal(err)
				}
				r.close()
			}
		})
	}
}

// discardConn measures the round itself; the send syscall is reported by TestUnprivilegedICMPLoopback.
type discardConn struct{ net.PacketConn }

func (discardConn) WriteTo(b []byte, _ net.Addr) (int, error) { return len(b), nil }
func (discardConn) ReadFrom([]byte) (int, net.Addr, error)    { return 0, nil, os.ErrDeadlineExceeded }
func (discardConn) SetReadDeadline(time.Time) error           { return nil }
func (discardConn) Close() error                              { return nil }
