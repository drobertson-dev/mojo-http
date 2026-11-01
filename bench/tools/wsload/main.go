// WebSocket load generator over raw TCP (dev tooling only).
// Each connection opens a WebSocket (RFC 6455) and sends messages, each
// waiting for its echo before the next: a closed loop, like httpload's.
// Reports messages a second and round-trip latency percentiles, in
// httpload's format (a message here counts as a request there).
//
// Frames are masked as a client must; every frame of a connection uses the
// same mask and payload (encoded once), which servers don't check. An echo
// whose length or opcode differs counts as an error.
//
//	go run ./wsload -addr 127.0.0.1:8080 -path /ws -c 64 -d 5s [-size 32] [-binary]
package main

import (
	"bufio"
	"crypto/rand"
	"encoding/base64"
	"encoding/binary"
	"flag"
	"fmt"
	"io"
	"net"
	"os"
	"sort"
	"strings"
	"sync"
	"time"
)

// frame encodes one masked client frame.
func frame(op byte, payload []byte) []byte {
	n := len(payload)
	out := []byte{0x80 | op}
	switch {
	case n < 126:
		out = append(out, 0x80|byte(n))
	case n < 65536:
		out = append(out, 0x80|126, byte(n>>8), byte(n))
	default:
		out = append(out, 0x80|127)
		out = binary.BigEndian.AppendUint64(out, uint64(n))
	}
	mask := make([]byte, 4)
	rand.Read(mask)
	out = append(out, mask...)
	for i, b := range payload {
		out = append(out, b^mask[i&3])
	}
	return out
}

// readFrame reads one server frame: its opcode and payload length (the
// payload itself is discarded).
func readFrame(r *bufio.Reader) (byte, int, error) {
	var h [2]byte
	if _, err := io.ReadFull(r, h[:]); err != nil {
		return 0, 0, err
	}
	n := int(h[1] & 0x7F)
	switch n {
	case 126:
		var l [2]byte
		if _, err := io.ReadFull(r, l[:]); err != nil {
			return 0, 0, err
		}
		n = int(binary.BigEndian.Uint16(l[:]))
	case 127:
		var l [8]byte
		if _, err := io.ReadFull(r, l[:]); err != nil {
			return 0, 0, err
		}
		n = int(binary.BigEndian.Uint64(l[:]))
	}
	if _, err := r.Discard(n); err != nil {
		return 0, 0, err
	}
	return h[0] & 0x0F, n, nil
}

func open(addr, path string) (net.Conn, *bufio.Reader, error) {
	c, err := net.Dial("tcp", addr)
	if err != nil {
		return nil, nil, err
	}
	key := make([]byte, 16)
	rand.Read(key)
	fmt.Fprintf(c, "GET %s HTTP/1.1\r\nHost: %s\r\nUpgrade: websocket\r\nConnection: Upgrade\r\n"+
		"Sec-WebSocket-Key: %s\r\nSec-WebSocket-Version: 13\r\n\r\n", path, addr, base64.StdEncoding.EncodeToString(key))
	r := bufio.NewReaderSize(c, 65536)
	status, err := r.ReadString('\n')
	if err != nil || !strings.HasPrefix(status, "HTTP/1.1 101") {
		c.Close()
		return nil, nil, fmt.Errorf("handshake: %q %v", status, err)
	}
	for {
		line, err := r.ReadString('\n')
		if err != nil {
			c.Close()
			return nil, nil, err
		}
		if line == "\r\n" {
			return c, r, nil
		}
	}
}

func main() {
	addr := flag.String("addr", "127.0.0.1:8080", "server address")
	path := flag.String("path", "/ws", "WebSocket path")
	conns := flag.Int("c", 64, "connections")
	dur := flag.Duration("d", 5*time.Second, "duration")
	size := flag.Int("size", 32, "message bytes")
	bin := flag.Bool("binary", false, "binary messages (default: text)")
	flag.Parse()

	op := byte(1)
	payload := []byte(strings.Repeat("m", *size))
	if *bin {
		op = 2
	}
	var mu sync.Mutex
	var wg sync.WaitGroup
	var lat []time.Duration
	total, errors := 0, 0
	start := time.Now()
	deadline := start.Add(*dur)
	for i := 0; i < *conns; i++ {
		wg.Add(1)
		go func() {
			defer wg.Done()
			n, e := 0, 0
			local := make([]time.Duration, 0, 1<<16)
			c, r, err := open(*addr, *path)
			if err != nil {
				mu.Lock()
				errors++
				mu.Unlock()
				return
			}
			msg := frame(op, payload)
			for time.Now().Before(deadline) {
				t0 := time.Now()
				if _, err := c.Write(msg); err != nil {
					e++
					break
				}
				got, length, err := readFrame(r)
				if err != nil {
					e++
					break
				}
				if got != op || length != *size {
					e++
					break
				}
				n++
				local = append(local, time.Since(t0))
			}
			c.Write(frame(8, []byte{0x03, 0xE8}))
			c.Close()
			mu.Lock()
			lat = append(lat, local...)
			total += n
			errors += e
			mu.Unlock()
		}()
	}
	wg.Wait()
	el := time.Since(start)
	if len(lat) == 0 {
		fmt.Println("no successful messages; errors:", errors)
		os.Exit(1)
	}
	sort.Slice(lat, func(a, b int) bool { return lat[a] < lat[b] })
	pct := func(p float64) time.Duration { return lat[int(float64(len(lat)-1)*p)] }
	fmt.Printf("conns=%d size=%d duration=%.1fs requests=%d errors=%d\n", *conns, *size, el.Seconds(), total, errors)
	fmt.Printf("throughput: %.0f msg/s\n", float64(total)/el.Seconds())
	fmt.Printf("latency: p50=%v p90=%v p99=%v p99.9=%v max=%v\n", pct(0.5), pct(0.9), pct(0.99), pct(0.999), lat[len(lat)-1])
}
