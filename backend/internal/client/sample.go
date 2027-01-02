package client

import (
	"crypto/rand"
	"encoding/binary"
	"net"
	"net/netip"
	"sync"
	"time"

	"golang.org/x/net/icmp"
	"golang.org/x/net/ipv4"
	"golang.org/x/net/ipv6"
)

// Latency monitoring (#44): one ICMP echo per active peer address, requested by the
// GUI every few seconds while latency is on screen. It runs in the ordinary backend
// only, never in the root helper.
//
// A round never occupies the request loop: `sample` sends every echo and returns,
// and `samples` reports what has arrived. Waiting inside the request would hold up
// every other command, disconnect included, for as long as a node stays silent.
const (
	// An echo without an answer by then counts as lost.
	sampleWait           = time.Second
	sampleMinimumSpacing = 2 * time.Second
	sampleNonceSize      = 16
	// Bounds one request, not the speed of a round: 1000 nodes take milliseconds to send.
	maxSampleTargets = 4096
)

type LatencySample struct {
	Address   string   `json:"address"`
	Status    string   `json:"status"` // reply, timeout (no ICMP reply), unavailable (cannot be probed), waiting (round still open)
	LatencyMS *float64 `json:"latencyMS,omitempty"`
}
type SampleRound struct {
	ObservedAt time.Time       `json:"observedAt"`
	Complete   bool            `json:"complete"`
	Samples    []LatencySample `json:"samples"`
}

// sampleRound is one burst of echoes. The index of a target is its ICMP sequence
// number, so a reply finds its target without a search.
type sampleRound struct {
	nonce   [sampleNonceSize]byte
	targets []netip.Addr // Zero where the address must not be probed.
	conns   []net.PacketConn
	readers sync.WaitGroup

	mu       sync.Mutex
	sent     []time.Time
	samples  []LatencySample
	waiting  int
	deadline time.Time // Set once every echo has left.
	ended    time.Time // When the last target was answered or given up.
}

func (s *Service) startSample(addresses []string) (any, error) {
	if s.active == "" || !s.engine.Alive() {
		return nil, problem("not_connected", "请先连接网络，再监测节点延迟。", "")
	}
	if len(addresses) == 0 {
		return nil, problem("invalid_target", "没有可监测的节点地址。", "addresses")
	}
	if len(addresses) > maxSampleTargets {
		return nil, problem("too_many_targets", "一次监测的节点地址过多。", "addresses")
	}
	if time.Since(s.lastSample) < sampleMinimumSpacing {
		return nil, problem("sample_rate_limited", "节点延迟采样过于频繁。", "")
	}
	profile, _, err := s.store.Load(s.active)
	if err != nil {
		return nil, err
	}
	s.lastSample = time.Now()
	s.stopSample()
	open := s.openProbe
	if open == nil {
		open = overlayProbeSocket
	}
	s.round, err = newSampleRound(addresses, profile.Networks, open)
	if err != nil {
		return nil, err
	}
	return s.round.snapshot(), nil
}

func (s *Service) currentSample() (any, error) {
	if s.round == nil {
		return nil, problem("not_connected", "当前没有进行中的延迟采样。", "")
	}
	return s.round.snapshot(), nil
}

// stopSample ends the open round. Results of a closed connection are never reported.
func (s *Service) stopSample() {
	if s.round != nil {
		s.round.close()
		s.round = nil
	}
}

func newSampleRound(addresses, networks []string, open func(local netip.Addr) (net.PacketConn, error)) (*sampleRound, error) {
	r := &sampleRound{}
	if _, err := rand.Read(r.nonce[:]); err != nil {
		return nil, problem("probe_unavailable", "无法初始化节点探测。", "")
	}
	seen := make(map[string]bool, len(addresses))
	locals := make([]netip.Addr, 0, len(addresses))
	for _, text := range addresses {
		// A peer may also hold addresses outside this device's networks (#119): those
		// are never probed, and do not cost the other nodes their results.
		target, local, err := validateProbeTarget(text, networks)
		sample := LatencySample{Address: text, Status: "unavailable"}
		if err == nil {
			sample = LatencySample{Address: target.String(), Status: "waiting"}
		}
		if !seen[sample.Address] {
			seen[sample.Address] = true
			r.samples = append(r.samples, sample)
			r.targets = append(r.targets, target)
			locals = append(locals, local)
			if err == nil {
				r.waiting++
			}
		}
	}
	r.sent = make([]time.Time, len(r.targets))
	// One socket per local address, however many nodes there are. Each reader starts
	// before the first echo leaves, so no reply waits for the burst to finish.
	conns := map[netip.Addr]net.PacketConn{}
	for i, target := range r.targets {
		if !target.IsValid() {
			continue
		}
		conn, opened := conns[locals[i]]
		if !opened {
			var err error
			if conn, err = open(locals[i]); err != nil {
				conn = nil
			} else {
				r.conns = append(r.conns, conn)
				r.readers.Add(1)
				go r.receive(conn)
			}
			conns[locals[i]] = conn
		}
		if conn == nil || r.send(conn, i) != nil {
			r.finish(i, "unavailable", 0)
		}
	}
	// The wait counts from the last echo sent, so a large burst costs nobody their time.
	r.mu.Lock()
	defer r.mu.Unlock()
	r.deadline = time.Now().Add(sampleWait)
	r.releaseReaders()
	return r, nil
}

func (r *sampleRound) send(conn net.PacketConn, i int) error {
	kind := icmp.Type(ipv4.ICMPTypeEcho)
	if r.targets[i].Is6() {
		kind = ipv6.ICMPTypeEchoRequest
	}
	// The sequence number holds 16 bits; the payload carries the whole index.
	data := binary.BigEndian.AppendUint32(append(make([]byte, 0, sampleNonceSize+4), r.nonce[:]...), uint32(i))
	message, err := (&icmp.Message{Type: kind, Body: &icmp.Echo{ID: 1, Seq: i & 0xffff, Data: data}}).Marshal(nil)
	if err != nil {
		return err
	}
	r.mu.Lock()
	r.sent[i] = time.Now()
	r.mu.Unlock()
	_, err = conn.WriteTo(message, net.UDPAddrFromAddrPort(netip.AddrPortFrom(r.targets[i], 0)))
	return err
}

// receive matches replies until every target is settled or time is up. The socket goes
// with it: left open, it would collect every ICMP reply on this Mac until the next round.
func (r *sampleRound) receive(conn net.PacketConn) {
	defer r.readers.Done()
	defer conn.Close()
	buffer := make([]byte, 1500)
	for {
		n, source, err := conn.ReadFrom(buffer)
		now := time.Now()
		if err != nil {
			return
		}
		from := sourceAddress(source)
		protocol, reply := 1, icmp.Type(ipv4.ICMPTypeEchoReply)
		if from.Is6() {
			protocol, reply = 58, ipv6.ICMPTypeEchoReply
		}
		message, err := icmp.ParseMessage(protocol, buffer[:n])
		if err != nil || message.Type != reply {
			continue
		}
		// Darwin may replace the identifier for unprivileged sockets, and shows each
		// socket every reply: bind a reply to the random payload and the peer instead.
		echo, ok := message.Body.(*icmp.Echo)
		if !ok || len(echo.Data) != sampleNonceSize+4 || [sampleNonceSize]byte(echo.Data) != r.nonce {
			continue
		}
		i := int(binary.BigEndian.Uint32(echo.Data[sampleNonceSize:]))
		if i >= len(r.targets) || !r.targets[i].IsValid() || from != r.targets[i] {
			continue
		}
		r.mu.Lock()
		r.settle(i, "reply", now.Sub(r.sent[i]))
		r.mu.Unlock()
	}
}

func (r *sampleRound) finish(i int, status string, elapsed time.Duration) {
	r.mu.Lock()
	defer r.mu.Unlock()
	r.settle(i, status, elapsed)
}

// settle records the first outcome of a target. The caller holds mu.
func (r *sampleRound) settle(i int, status string, elapsed time.Duration) {
	if r.samples[i].Status != "waiting" {
		return
	}
	r.samples[i].Status = status
	if status == "reply" {
		ms := float64(elapsed) / float64(time.Millisecond)
		r.samples[i].LatencyMS = &ms
	}
	if r.waiting--; r.waiting == 0 {
		r.ended = time.Now()
		r.releaseReaders()
	}
}

// releaseReaders lets the readers run to the deadline, or ends them once nothing is
// left to wait for. Before the whole burst has left there is no deadline yet.
func (r *sampleRound) releaseReaders() {
	if r.deadline.IsZero() {
		return
	}
	until := r.deadline
	if r.waiting == 0 {
		until = time.Now()
	}
	for _, conn := range r.conns {
		_ = conn.SetReadDeadline(until)
	}
}

func (r *sampleRound) snapshot() SampleRound {
	r.mu.Lock()
	defer r.mu.Unlock()
	if !time.Now().Before(r.deadline) {
		for i := range r.samples {
			r.settle(i, "timeout", 0)
		}
	}
	observed := r.ended
	if r.waiting > 0 || observed.IsZero() {
		observed = time.Now()
	}
	return SampleRound{ObservedAt: observed.UTC(), Complete: r.waiting == 0, Samples: append([]LatencySample(nil), r.samples...)}
}

func (r *sampleRound) close() {
	for _, conn := range r.conns {
		conn.Close()
	}
	r.readers.Wait()
}

func sourceAddress(source net.Addr) netip.Addr {
	switch a := source.(type) {
	case *net.UDPAddr:
		return a.AddrPort().Addr().Unmap().WithZone("")
	case *net.IPAddr:
		address, _ := netip.AddrFromSlice(a.IP)
		return address.Unmap()
	}
	return netip.Addr{}
}
