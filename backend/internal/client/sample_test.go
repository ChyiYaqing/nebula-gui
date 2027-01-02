package client

import (
	"fmt"
	"net"
	"net/netip"
	"os"
	"reflect"
	"sync"
	"testing"
	"time"

	"golang.org/x/net/icmp"
	"golang.org/x/net/ipv4"
)

func startedSampleService(t *testing.T) *Service {
	t.Helper()
	store := openStore(t)
	candidate, err := Inspect(fixture(t), "", nil, time.Now()) // network 10.73.0.2/24
	if err != nil {
		t.Fatal(err)
	}
	saved, err := store.Save(candidate, "")
	if err != nil {
		t.Fatal(err)
	}
	s := NewService(store, &fakeEngine{})
	t.Cleanup(func() { s.Close() })
	if r := request(s, "connect", saved.ID); r.Error != nil {
		t.Fatal(r.Error)
	}
	return s
}

func sampleRequest(s *Service, addresses ...string) Response {
	return s.Handle(Request{Version: 1, ID: "sample", Method: "sample", Addresses: addresses})
}

// fakeNodes is an ICMP socket whose nodes answer as the test decides.
type fakeNodes struct {
	net.PacketConn
	answer  func(target string, echo *icmp.Echo) []echoPacket
	packets chan echoPacket
	expired chan struct{}
	once    sync.Once
	mu      sync.Mutex
	timer   *time.Timer
	targets []string
}
type echoPacket struct {
	body   []byte
	source net.Addr
}

func newFakeNodes(answer func(target string, echo *icmp.Echo) []echoPacket) *fakeNodes {
	return &fakeNodes{answer: answer, packets: make(chan echoPacket, 8192), expired: make(chan struct{})}
}
func (f *fakeNodes) open(netip.Addr) (net.PacketConn, error) { return f, nil }
func (f *fakeNodes) WriteTo(data []byte, to net.Addr) (int, error) {
	request, err := icmp.ParseMessage(1, data)
	if err != nil {
		return 0, err
	}
	target := to.(*net.UDPAddr).IP.String()
	f.mu.Lock()
	f.targets = append(f.targets, target)
	f.mu.Unlock()
	for _, packet := range f.answer(target, request.Body.(*icmp.Echo)) {
		f.packets <- packet
	}
	return len(data), nil
}
func (f *fakeNodes) ReadFrom(buffer []byte) (int, net.Addr, error) {
	select {
	case p := <-f.packets:
		return copy(buffer, p.body), p.source, nil
	case <-f.expired:
		return 0, nil, os.ErrDeadlineExceeded
	}
}
func (f *fakeNodes) SetReadDeadline(at time.Time) error {
	f.mu.Lock()
	defer f.mu.Unlock()
	if f.timer != nil {
		f.timer.Stop()
	}
	f.timer = time.AfterFunc(time.Until(at), func() { f.Close() })
	return nil
}
func (f *fakeNodes) Close() error { f.once.Do(func() { close(f.expired) }); return nil }

func echoReply(from string, echo *icmp.Echo) echoPacket {
	body, _ := (&icmp.Message{Type: ipv4.ICMPTypeEchoReply, Body: echo}).Marshal(nil)
	return echoPacket{body, &net.UDPAddr{IP: net.ParseIP(from)}}
}
func everyNodeAnswers(target string, echo *icmp.Echo) []echoPacket {
	return []echoPacket{echoReply(target, echo)}
}
func noNodeAnswers(string, *icmp.Echo) []echoPacket { return nil }

func finishedRound(t *testing.T, s *Service) SampleRound {
	t.Helper()
	for end := time.Now().Add(sampleWait + 2*time.Second); time.Now().Before(end); time.Sleep(2 * time.Millisecond) {
		r := request(s, "samples", "")
		if r.Error != nil {
			t.Fatal(r.Error)
		}
		if round := r.Result.(SampleRound); round.Complete {
			return round
		}
	}
	t.Fatal("round never completed")
	return SampleRound{}
}

func TestSampleRejectsOutOfContractRequests(t *testing.T) {
	idle := NewService(openStore(t), &fakeEngine{})
	if r := sampleRequest(idle, "10.73.0.3"); r.Error == nil || r.Error.Code != "not_connected" {
		t.Fatalf("not connected: %+v", r.Error)
	}
	s := startedSampleService(t)
	s.openProbe = newFakeNodes(everyNodeAnswers).open
	for name, c := range map[string]struct {
		addresses []string
		code      string
	}{
		"empty":    {nil, "invalid_target"},
		"too many": {make([]string, maxSampleTargets+1), "too_many_targets"},
	} {
		if r := sampleRequest(s, c.addresses...); r.Error == nil || r.Error.Code != c.code {
			t.Errorf("%s: got %+v, want %s", name, r.Error, c.code)
		}
	}
	if !s.lastSample.IsZero() {
		t.Fatal("rejected requests must not consume the rate limit")
	}
	if r := sampleRequest(s, "10.73.0.3"); r.Error != nil {
		t.Fatal(r.Error)
	}
	if r := sampleRequest(s, "10.73.0.3"); r.Error == nil || r.Error.Code != "sample_rate_limited" {
		t.Fatalf("second round within %s: %+v", sampleMinimumSpacing, r.Error)
	}
}

// #119: an address this device cannot probe reports so by itself, is never sent to,
// and leaves the other nodes' results intact.
func TestSampleKeepsOtherNodesWhenAnAddressCannotBeProbed(t *testing.T) {
	s, nodes := startedSampleService(t), newFakeNodes(everyNodeAnswers)
	s.openProbe = nodes.open
	// Outside the certificate network (IPv4 and IPv6), this device itself, broadcast, not an address.
	refused := []string{"192.0.2.10", "fd00::3", "10.73.0.2", "10.73.0.255", "example.com"}
	if r := sampleRequest(s, append(append([]string{}, refused...), "10.73.0.3", "10.73.0.3")...); r.Error != nil {
		t.Fatal(r.Error)
	}
	samples := finishedRound(t, s).Samples
	if len(samples) != len(refused)+1 {
		t.Fatalf("samples = %+v", samples)
	}
	for i, address := range refused {
		if samples[i].Address != address || samples[i].Status != "unavailable" || samples[i].LatencyMS != nil {
			t.Errorf("%s: %+v", address, samples[i])
		}
	}
	if last := samples[len(refused)]; last.Address != "10.73.0.3" || last.Status != "reply" || last.LatencyMS == nil {
		t.Errorf("reachable node: %+v", last)
	}
	if !reflect.DeepEqual(nodes.targets, []string{"10.73.0.3"}) {
		t.Fatalf("probed %v, want only 10.73.0.3", nodes.targets)
	}
}

// A silent node must not hold up other commands: the request loop is serial, so
// waiting for an echo inside a request made disconnect wait with it.
func TestSilentNodesNeverDelayOtherCommands(t *testing.T) {
	s := startedSampleService(t)
	s.openProbe = newFakeNodes(noNodeAnswers).open
	var addresses []string
	for i := 3; i < 203; i++ {
		addresses = append(addresses, fmt.Sprintf("10.73.0.%d", i))
	}
	started := time.Now()
	if r := sampleRequest(s, addresses...); r.Error != nil || r.Result.(SampleRound).Complete {
		t.Fatalf("%+v", r)
	}
	if r := request(s, "disconnect", ""); r.Error != nil {
		t.Fatal(r.Error)
	}
	if elapsed := time.Since(started); elapsed > sampleWait/2 {
		t.Fatalf("disconnect waited %s for silent nodes", elapsed)
	}
	if r := request(s, "samples", ""); r.Error == nil || r.Error.Code != "not_connected" {
		t.Fatalf("a closed connection still reports samples: %+v", r)
	}
}

func TestSampleReportsLossAndIgnoresForgedReplies(t *testing.T) {
	s := startedSampleService(t)
	s.openProbe = newFakeNodes(func(target string, echo *icmp.Echo) []echoPacket {
		switch target {
		case "10.73.0.3":
			wrong := append([]byte(nil), echo.Data...)
			wrong[0]++
			return []echoPacket{
				echoReply(target, &icmp.Echo{Seq: echo.Seq, Data: wrong}),       // Another program's echo.
				echoReply("10.73.0.99", echo),                                   // Right payload, wrong node.
				echoReply(target, &icmp.Echo{Seq: echo.Seq, Data: []byte("x")}), // Truncated.
			}
		case "10.73.0.4":
			return []echoPacket{echoReply(target, &icmp.Echo{ID: 999, Seq: echo.Seq, Data: echo.Data})} // Darwin rewrites the ID.
		}
		return nil
	}).open
	sampleRequest(s, "10.73.0.3", "10.73.0.4", "10.73.0.5")
	round := finishedRound(t, s)
	for i, want := range []string{"timeout", "reply", "timeout"} {
		if got := round.Samples[i]; got.Status != want || (got.LatencyMS != nil) != (want == "reply") {
			t.Errorf("%s: %+v, want %s", got.Address, got, want)
		}
	}
	if round.ObservedAt.IsZero() {
		t.Error("no observation time")
	}
}

// Real sockets: one burst through loopback, which stands in for the utun holding
// this device's Nebula address.
func TestUnprivilegedICMPLoopback(t *testing.T) {
	if os.Getenv("NEBULA_GUI_ICMP_TEST") != "1" {
		t.Skip("explicitly enable ordinary-user loopback probe")
	}
	for _, address := range []string{"127.0.0.1", "::1"} {
		local := netip.MustParseAddr(address)
		conn, err := overlayProbeSocket(local)
		if err != nil {
			t.Fatal(err)
		}
		count := 1000
		if local.Is6() {
			// One host answers at most net.inet6.icmp6.errppslimit/2 ICMPv6 messages a
			// second; here it plays every node, while a real node answers one echo.
			count = 200
		}
		r := &sampleRound{nonce: [sampleNonceSize]byte{1, 2, 3}, conns: []net.PacketConn{conn}, sent: make([]time.Time, count), waiting: count}
		for range count {
			r.targets = append(r.targets, local)
			r.samples = append(r.samples, LatencySample{Status: "waiting"})
		}
		r.readers.Add(1)
		go r.receive(conn)
		started := time.Now()
		for i := range count {
			if err = r.send(conn, i); err != nil {
				t.Fatalf("%s: echo %d: %v", address, i, err)
			}
		}
		burst := time.Since(started)
		r.mu.Lock()
		r.deadline = time.Now().Add(sampleWait)
		r.releaseReaders()
		r.mu.Unlock()
		for !r.snapshot().Complete {
			time.Sleep(time.Millisecond)
		}
		lost := 0
		for _, sample := range r.snapshot().Samples {
			if sample.Status != "reply" {
				lost++
			}
		}
		t.Logf("%s: %d echoes sent in %s, %d lost", address, count, burst, lost)
		if lost > 0 {
			t.Errorf("%s: lost %d of %d local echoes", address, lost, count)
		}
		r.close()
	}
}

// #119: the kernel lists a host once for each of its overlay addresses.
func TestStatusListsAMultiAddressNodeOnce(t *testing.T) {
	both := []string{"10.73.0.3", "fd00::3"}
	s := NewService(openStore(t), &fakeEngine{peers: []Peer{
		{Name: "node", Addresses: both}, {Name: "node", Addresses: both},
		{Name: "node", Addresses: both, Pending: true}, {Name: "node", Addresses: both, Pending: true},
		{Name: "other", Addresses: []string{"10.73.0.4"}},
	}})
	t.Cleanup(func() { s.Close() })
	peers := s.Handle(Request{Version: 1, ID: "status", Method: "status"}).Result.(Status).Peers
	want := []Peer{{Name: "node", Addresses: both}, {Name: "other", Addresses: []string{"10.73.0.4"}}, {Name: "node", Addresses: both, Pending: true}}
	if !reflect.DeepEqual(peers, want) {
		t.Fatalf("peers = %+v", peers)
	}
}

func TestDecodeRequestBoundsAddresses(t *testing.T) {
	if _, err := DecodeRequest([]byte(`{"version":1,"id":"x","method":"sample","addresses":["10.73.0.3"]}`)); err != nil {
		t.Fatal(err)
	}
	long := `{"version":1,"id":"x","method":"sample","addresses":["` + fmt.Sprintf("%065d", 0) + `"]}`
	if _, err := DecodeRequest([]byte(long)); err == nil {
		t.Fatal("accepted an over-long address")
	}
}
