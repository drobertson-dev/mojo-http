// HTTP/1.1 load generator over raw TCP (dev tooling only).
// Each connection sends GET requests (optionally pipelined) and parses
// responses by Content-Length. Reports throughput and latency percentiles.
// With -close, each of the -c clients opens a new connection per request
// ("Connection: close"), measuring connection setup and accept as well.
//
//	go run httpload.go -addr 127.0.0.1:8080 -c 64 -d 5s [-p 1] [-path /] [-close]
package main

import (
	"bufio"
	"bytes"
	"crypto/tls"
	"crypto/x509"
	"flag"
	"fmt"
	"io"
	"net"
	"os"
	"sort"
	"strconv"
	"sync"
	"time"
)

func readResponse(r *bufio.Reader) (int, error) {
	status := 0
	length := -1
	first := true
	for {
		line, err := r.ReadSlice('\n')
		if err != nil {
			return 0, err
		}
		if first {
			if len(line) < 12 {
				return 0, fmt.Errorf("bad status line %q", line)
			}
			status, _ = strconv.Atoi(string(line[9:12]))
			first = false
			continue
		}
		if len(line) <= 2 {
			break
		}
		if len(line) > 16 && bytes.EqualFold(line[:15], []byte("content-length:")) {
			v := bytes.TrimSpace(line[15:])
			length, _ = strconv.Atoi(string(v))
		}
	}
	if length > 0 {
		if _, err := r.Discard(length); err != nil {
			return 0, err
		}
	}
	return status, nil
}

func main() {
	addr := flag.String("addr", "127.0.0.1:8080", "server address")
	conns := flag.Int("c", 64, "connections")
	dur := flag.Duration("d", 5*time.Second, "duration")
	depth := flag.Int("p", 1, "pipeline depth")
	path := flag.String("path", "/", "request path")
	closeEach := flag.Bool("close", false, "new connection per request (Connection: close)")
	caFile := flag.String("tls", "", "connect over TLS 1.3, trusting this CA certificate (server name example.test)")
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
		// No session cache: every connection is a full handshake.
		conf := &tls.Config{RootCAs: roots, ServerName: "example.test", MinVersion: tls.VersionTLS13, NextProtos: []string{"http/1.1"}}
		dial = func() (net.Conn, error) { return tls.Dial("tcp", *addr, conf) }
	}

	req := []byte("GET " + *path + " HTTP/1.1\r\nHost: bench\r\nUser-Agent: httpload\r\n\r\n")
	batch := bytes.Repeat(req, *depth)
	closeReq := []byte("GET " + *path + " HTTP/1.1\r\nHost: bench\r\nUser-Agent: httpload\r\nConnection: close\r\n\r\n")

	var mu sync.Mutex
	var lat []time.Duration
	var total, errors, non200 int64
	var wg sync.WaitGroup
	deadline := time.Now().Add(*dur)
	start := time.Now()
	for i := 0; i < *conns; i++ {
		wg.Add(1)
		if *closeEach {
			go func() {
				defer wg.Done()
				local := make([]time.Duration, 0, 1<<14)
				var n, bad, e int64
				for time.Now().Before(deadline) {
					t0 := time.Now()
					c, err := dial()
					if err != nil {
						e++
						continue
					}
					r := bufio.NewReaderSize(c, 4096)
					_, werr := c.Write(closeReq)
					st, rerr := readResponse(r)
					// Reset instead of a normal close: no TIME_WAIT on the
					// client, so ephemeral ports don't run out.
					if tc, ok := c.(*net.TCPConn); ok {
						tc.SetLinger(0)
					} else if tc, ok := c.(*tls.Conn).NetConn().(*net.TCPConn); ok {
						tc.SetLinger(0)
					}
					c.Close()
					if werr != nil || rerr != nil {
						e++
						continue
					}
					if st != 200 {
						bad++
					}
					n++
					local = append(local, time.Since(t0))
				}
				mu.Lock()
				lat = append(lat, local...)
				total += n
				non200 += bad
				errors += e
				mu.Unlock()
			}()
			continue
		}
		go func() {
			defer wg.Done()
			c, err := dial()
			if err != nil {
				mu.Lock()
				errors++
				mu.Unlock()
				return
			}
			defer c.Close()
			r := bufio.NewReaderSize(c, 64*1024)
			local := make([]time.Duration, 0, 1<<16)
			var n, bad, e int64
			for time.Now().Before(deadline) {
				t0 := time.Now()
				if _, err := c.Write(batch); err != nil {
					e++
					break
				}
				ok := true
				for k := 0; k < *depth; k++ {
					st, err := readResponse(r)
					if err != nil {
						if err != io.EOF {
							e++
						}
						ok = false
						break
					}
					if st != 200 {
						bad++
					}
					n++
				}
				if !ok {
					break
				}
				local = append(local, time.Since(t0))
			}
			mu.Lock()
			lat = append(lat, local...)
			total += n
			non200 += bad
			errors += e
			mu.Unlock()
		}()
	}
	wg.Wait()
	el := time.Since(start)
	if len(lat) == 0 {
		fmt.Println("no successful requests; errors:", errors)
		os.Exit(1)
	}
	sort.Slice(lat, func(a, b int) bool { return lat[a] < lat[b] })
	pct := func(p float64) time.Duration { return lat[int(float64(len(lat)-1)*p)] }
	fmt.Printf("conns=%d depth=%d duration=%.1fs requests=%d non200=%d errors=%d\n",
		*conns, *depth, el.Seconds(), total, non200, errors)
	fmt.Printf("throughput: %.0f req/s\n", float64(total)/el.Seconds())
	fmt.Printf("latency: p50=%v p90=%v p99=%v p99.9=%v max=%v\n",
		pct(0.5), pct(0.9), pct(0.99), pct(0.999), lat[len(lat)-1])
}
