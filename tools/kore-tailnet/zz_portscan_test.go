//go:build koretest

package main

import (
	"context"
	"crypto/tls"
	"net"
	"net/http"
	"net/http/httptest"
	"os"
	"path/filepath"
	"sort"
	"strconv"
	"sync"
	"testing"
	"time"

	"tailscale.com/derp/derpserver"
	"tailscale.com/ipn"
	"tailscale.com/net/netns"
	"tailscale.com/net/stun/stuntest"
	"tailscale.com/tailcfg"
	"tailscale.com/tsnet"
	"tailscale.com/tstest/integration/testcontrol"
	tskey "tailscale.com/types/key"
	"tailscale.com/types/logger"
	"tailscale.com/types/nettype"
)

// localDERP is tailscale's integration.RunDERPAndSTUN without its package (which needs the SSH
// feature these build tags leave out): a DERP and STUN server on loopback, and their map.
func localDERP(t *testing.T) *tailcfg.DERPMap {
	d := derpserver.New(tskey.NewNode(), logger.Discard)
	ln, err := net.Listen("tcp", "127.0.0.1:0")
	if err != nil {
		t.Fatal(err)
	}
	httpsrv := httptest.NewUnstartedServer(derpserver.Handler(d))
	httpsrv.Listener.Close()
	httpsrv.Listener = ln
	httpsrv.Config.TLSNextProto = make(map[string]func(*http.Server, *tls.Conn, http.Handler))
	httpsrv.StartTLS()
	t.Cleanup(httpsrv.Close)
	stunAddr, stunCleanup := stuntest.ServeWithPacketListener(t, nettype.Std{})
	t.Cleanup(stunCleanup)
	return &tailcfg.DERPMap{Regions: map[tailcfg.DERPRegionID]*tailcfg.DERPRegion{1: {RegionID: 1, RegionCode: "test", Nodes: []*tailcfg.DERPNode{{
		Name: "t1", RegionID: 1, HostName: "127.0.0.1", IPv4: "127.0.0.1", IPv6: "none", STUNPort: stunAddr.Port,
		DERPPort: ln.Addr().(*net.TCPAddr).Port, InsecureForTests: true, STUNTestIP: "127.0.0.1",
	}}}}}
}

// KoreNet carries Kore's traffic only (owner, 0.3.10b): kore-tailnet's node, as Kore and kore-host
// run it (these build tags, this start), answers no TCP port but the one Kore listens on. Every
// port of its tailnet address is dialled from another node on a local control server: only 47470
// takes a connection (no peerAPI, SSH, serve or proxy). KORE_SCAN_PORTS=lo-hi narrows it.
func TestTheNodeAnswersOnlyKoresPort(t *testing.T) {
	netns.SetEnabled(false)
	defer netns.SetEnabled(true)
	derp := localDERP(t)
	control := &testcontrol.Server{DERPMap: derp, DNSConfig: &tailcfg.DNSConfig{Proxied: true}, MagicDNSDomain: "t.ts.net", Logf: logger.Discard}
	control.HTTPTestServer = httptest.NewUnstartedServer(control)
	control.HTTPTestServer.Start()
	defer control.HTTPTestServer.Close()
	t.Setenv("KORE_TAILNET_CONTROL_URL", control.HTTPTestServer.URL)
	ctx, cancel := context.WithTimeout(context.Background(), 4*time.Minute)
	defer cancel()
	dir := t.TempDir()

	n, err := startTSNet(filepath.Join(dir, "box"), "box", true, make([]byte, 32), nil)
	if err != nil {
		t.Fatal(err)
	}
	defer n.Close()
	node := n.(*tsNode)
	if _, err := node.srv.Up(ctx); err != nil {
		t.Fatal(err)
	}
	ln, err := n.Listen(korePort)
	if err != nil {
		t.Fatal(err)
	}
	defer ln.Close()
	go func() {
		for {
			c, err := ln.Accept()
			if err != nil {
				return
			}
			c.Close()
		}
	}()
	st, err := node.lc.Status(ctx)
	if err != nil || st.BackendState != ipn.Running.String() || len(st.TailscaleIPs) == 0 {
		t.Fatalf("box %v %v", st, err)
	}
	target := st.TailscaleIPs[0].String()

	scanner := &tsnet.Server{Dir: filepath.Join(dir, "scanner"), ControlURL: control.HTTPTestServer.URL, Hostname: "scanner", Ephemeral: true, Logf: logger.Discard}
	defer scanner.Close()
	if _, err := scanner.Up(ctx); err != nil {
		t.Fatal(err)
	}
	// The path up first: the box's port answers before the scan starts.
	if c, err := scanner.Dial(ctx, "tcp", net.JoinHostPort(target, strconv.Itoa(korePort))); err != nil {
		t.Fatalf("47470 doesn't answer: %v", err)
	} else {
		c.Close()
	}
	lo, hi := 1, 65535
	if r := os.Getenv("KORE_SCAN_PORTS"); r != "" {
		if a, b, ok := cut(r); ok {
			lo, hi = a, b
		}
	}
	ports := make(chan int)
	var mu sync.Mutex
	var open []int
	var wg sync.WaitGroup
	start := time.Now()
	for range 128 {
		wg.Add(1)
		go func() {
			defer wg.Done()
			for p := range ports {
				dctx, dcancel := context.WithTimeout(ctx, 3*time.Second)
				c, err := scanner.Dial(dctx, "tcp", net.JoinHostPort(target, strconv.Itoa(p)))
				dcancel()
				if err == nil {
					c.Close()
					mu.Lock()
					open = append(open, p)
					mu.Unlock()
				}
			}
		}()
	}
	for p := lo; p <= hi; p++ {
		ports <- p
	}
	close(ports)
	wg.Wait()
	sort.Ints(open)
	t.Logf("scanned %d-%d on %s in %v: open %v", lo, hi, target, time.Since(start).Round(time.Millisecond), open)
	want := []int{}
	if lo <= korePort && korePort <= hi {
		want = []int{korePort}
	}
	if len(open) != len(want) || (len(want) == 1 && open[0] != korePort) {
		t.Fatalf("open %v, want only %v", open, want)
	}
}

func cut(r string) (int, int, bool) {
	for i := range r {
		if r[i] == '-' {
			a, e1 := strconv.Atoi(r[:i])
			b, e2 := strconv.Atoi(r[i+1:])
			return a, b, e1 == nil && e2 == nil && a >= 1 && b <= 65535 && a <= b
		}
	}
	return 0, 0, false
}
