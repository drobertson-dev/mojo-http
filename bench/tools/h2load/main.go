// HTTP/2 load generator (dev tooling only), in the spirit of nghttp2's
// h2load: -c connections, each keeping -m streams in flight, GET requests
// from one pre-encoded header block (static-table references and a literal
// without indexing, so it never changes HPACK state). Frames are written
// and parsed by hand (standard library only); a stream counts when its
// END_STREAM arrives. Reports throughput and latency percentiles.
//
//	h2load -addr 127.0.0.1:8080 -c 64 -m 10 -d 5s [-path /] [-tls CA]
//
// Without -tls the connection is h2c with prior knowledge.
package main

import (
	"bufio"
	"crypto/tls"
	"crypto/x509"
	"encoding/binary"
	"flag"
	"fmt"
	"io"
	"net"
	"os"
	"sort"
	"sync"
	"time"
)

const (
	frameData         = 0
	frameHeaders      = 1
	frameRstStream    = 3
	frameSettings     = 4
	framePing         = 6
	frameGoAway       = 7
	frameWindowUpdate = 8
	flagEndStream     = 1
	flagAck           = 1
	flagEndHeaders    = 4
	connWindow        = 1 << 30
)

func appendFrame(b []byte, kind, flags byte, stream uint32, payload []byte) []byte {
	n := len(payload)
	b = append(b, byte(n>>16), byte(n>>8), byte(n), kind, flags)
	b = binary.BigEndian.AppendUint32(b, stream)
	return append(b, payload...)
}

func headerBlock(path string, https bool) []byte {
	b := []byte{0x82} // :method GET
	if https {
		b = append(b, 0x87) // :scheme https
	} else {
		b = append(b, 0x86) // :scheme http
	}
	if path == "/" {
		b = append(b, 0x84) // :path /
	} else {
		b = append(b, 0x04, byte(len(path))) // :path, literal
		b = append(b, path...)
	}
	b = append(b, 0x01, 5) // :authority, literal
	return append(b, "bench"...)
}

// status reads the :status of a response block that starts with an indexed
// static status (what both servers measured here send for 200), else 0.
func status(block []byte) int {
	for len(block) > 0 && block[0]&0xE0 == 0x20 {
		block = block[1:] // dynamic table size update (small values only)
	}
	if len(block) > 0 && block[0] == 0x88 {
		return 200
	}
	return 0
}

type result struct {
	n, non200, errors int64
	lat               []time.Duration
}

func run(conn net.Conn, streams int, block []byte, deadline time.Time) result {
	var res result
	res.lat = make([]time.Duration, 0, 1<<16)
	w := make([]byte, 0, 64*1024)
	w = append(w, "PRI * HTTP/2.0\r\n\r\nSM\r\n\r\n"...)
	settings := []byte{0, 2, 0, 0, 0, 0, 0, 4, 0x7F, 0xFF, 0xFF, 0xFF} // no push; stream window 2^31-1
	w = appendFrame(w, frameSettings, 0, 0, settings)
	w = appendFrame(w, frameWindowUpdate, 0, 0, binary.BigEndian.AppendUint32(nil, connWindow-65535))
	next := uint32(1)
	sent := map[uint32]time.Time{}
	open := func() {
		sent[next] = time.Now()
		w = appendFrame(w, frameHeaders, flagEndHeaders|flagEndStream, next, block)
		next += 2
	}
	for i := 0; i < streams; i++ {
		open()
	}
	r := bufio.NewReaderSize(conn, 64*1024)
	head := make([]byte, 9)
	payload := make([]byte, 0, 16384)
	consumed := 0
	for {
		if r.Buffered() < 9 && len(w) > 0 {
			if _, err := conn.Write(w); err != nil {
				res.errors++
				return res
			}
			w = w[:0]
		}
		if _, err := io.ReadFull(r, head); err != nil {
			if err != io.EOF {
				res.errors++
			}
			return res
		}
		n := int(head[0])<<16 | int(head[1])<<8 | int(head[2])
		kind, flags := head[3], head[4]
		sid := binary.BigEndian.Uint32(head[5:]) & 0x7FFFFFFF
		if cap(payload) < n {
			payload = make([]byte, n)
		}
		payload = payload[:n]
		if _, err := io.ReadFull(r, payload); err != nil {
			res.errors++
			return res
		}
		done := false
		switch kind {
		case frameSettings:
			if flags&flagAck == 0 {
				w = appendFrame(w, frameSettings, flagAck, 0, nil)
			}
		case framePing:
			if flags&flagAck == 0 {
				w = appendFrame(w, framePing, flagAck, 0, payload)
			}
		case frameGoAway:
			return res
		case frameRstStream:
			res.errors++
			delete(sent, sid)
			if time.Now().Before(deadline) {
				open()
			}
		case frameHeaders:
			if status(payload) != 200 {
				res.non200++
			}
			done = flags&flagEndStream != 0
		case frameData:
			consumed += n
			if consumed >= connWindow/2 {
				w = appendFrame(w, frameWindowUpdate, 0, 0, binary.BigEndian.AppendUint32(nil, uint32(consumed)))
				consumed = 0
			}
			done = flags&flagEndStream != 0
		}
		if done {
			if t0, ok := sent[sid]; ok {
				res.lat = append(res.lat, time.Since(t0))
				res.n++
				delete(sent, sid)
			}
			if time.Now().Before(deadline) {
				open()
			} else if len(sent) == 0 {
				return res
			}
		}
	}
}

func main() {
	addr := flag.String("addr", "127.0.0.1:8080", "server address")
	conns := flag.Int("c", 64, "connections")
	streams := flag.Int("m", 10, "concurrent streams per connection")
	dur := flag.Duration("d", 5*time.Second, "duration")
	path := flag.String("path", "/", "request path")
	caFile := flag.String("tls", "", "connect over TLS 1.3 with ALPN h2, trusting this CA certificate (server name example.test)")
	flag.Parse()

	dial := func() (net.Conn, error) { return net.Dial("tcp", *addr) }
	if *caFile != "" {
		pem, err := os.ReadFile(*caFile)
		if err != nil {
			fmt.Println("reading -tls CA:", err)
			os.Exit(1)
		}
		roots := x509.NewCertPool()
		roots.AppendCertsFromPEM(pem)
		conf := &tls.Config{RootCAs: roots, ServerName: "example.test", MinVersion: tls.VersionTLS13, NextProtos: []string{"h2"}}
		dial = func() (net.Conn, error) {
			c, err := tls.Dial("tcp", *addr, conf)
			if err == nil && c.ConnectionState().NegotiatedProtocol != "h2" {
				c.Close()
				return nil, fmt.Errorf("ALPN chose %q", c.ConnectionState().NegotiatedProtocol)
			}
			return c, err
		}
	}
	block := headerBlock(*path, *caFile != "")

	var mu sync.Mutex
	var all result
	var wg sync.WaitGroup
	deadline := time.Now().Add(*dur)
	start := time.Now()
	for i := 0; i < *conns; i++ {
		wg.Add(1)
		go func() {
			defer wg.Done()
			c, err := dial()
			if err != nil {
				fmt.Println("dial:", err)
				mu.Lock()
				all.errors++
				mu.Unlock()
				return
			}
			defer c.Close()
			r := run(c, *streams, block, deadline)
			mu.Lock()
			all.n += r.n
			all.non200 += r.non200
			all.errors += r.errors
			all.lat = append(all.lat, r.lat...)
			mu.Unlock()
		}()
	}
	wg.Wait()
	el := time.Since(start)
	if len(all.lat) == 0 {
		fmt.Println("no successful requests; errors:", all.errors)
		os.Exit(1)
	}
	lat := all.lat
	sort.Slice(lat, func(a, b int) bool { return lat[a] < lat[b] })
	pct := func(p float64) time.Duration { return lat[int(float64(len(lat)-1)*p)] }
	fmt.Printf("conns=%d streams=%d duration=%.1fs requests=%d non200=%d errors=%d\n",
		*conns, *streams, el.Seconds(), all.n, all.non200, all.errors)
	fmt.Printf("throughput: %.0f req/s\n", float64(all.n)/el.Seconds())
	fmt.Printf("latency: p50=%v p90=%v p99=%v p99.9=%v max=%v\n",
		pct(0.5), pct(0.9), pct(0.99), pct(0.999), lat[len(lat)-1])
}
