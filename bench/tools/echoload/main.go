// TCP echo load generator: C connections, each doing request/response
// round trips of S bytes for D seconds. Reports throughput and latency
// percentiles. Dev tooling only.
//
//   go run bench/tools/echoload.go -addr 127.0.0.1:9000 -c 64 -s 64 -d 5s
package main

import (
	"flag"
	"fmt"
	"io"
	"net"
	"os"
	"sort"
	"sync"
	"time"
)

func main() {
	addr := flag.String("addr", "127.0.0.1:9000", "server address")
	conns := flag.Int("c", 64, "concurrent connections")
	size := flag.Int("s", 64, "payload bytes per round trip")
	dur := flag.Duration("d", 5*time.Second, "test duration")
	depth := flag.Int("p", 1, "pipeline depth: messages written back-to-back before reading their echoes")
	flag.Parse()

	var mu sync.Mutex
	var lat []time.Duration
	var total int64
	var failed int64
	var wg sync.WaitGroup
	deadline := time.Now().Add(*dur)
	start := time.Now()
	for i := 0; i < *conns; i++ {
		wg.Add(1)
		go func(id int) {
			defer wg.Done()
			c, err := net.Dial("tcp", *addr)
			if err != nil {
				mu.Lock()
				failed++
				mu.Unlock()
				return
			}
			defer c.Close()
			out := make([]byte, *size**depth)
			in := make([]byte, *size**depth)
			for j := range out {
				out[j] = byte(id + j)
			}
			local := make([]time.Duration, 0, 1<<16)
			var n int64
			for time.Now().Before(deadline) {
				t0 := time.Now()
				if _, err := c.Write(out); err != nil {
					break
				}
				if _, err := io.ReadFull(c, in); err != nil {
					break
				}
				local = append(local, time.Since(t0))
				n += int64(*depth)
			}
			mu.Lock()
			lat = append(lat, local...)
			total += n
			mu.Unlock()
		}(i)
	}
	wg.Wait()
	elapsed := time.Since(start)
	if len(lat) == 0 {
		fmt.Println("no successful round trips; failed connections:", failed)
		os.Exit(1)
	}
	sort.Slice(lat, func(a, b int) bool { return lat[a] < lat[b] })
	pct := func(p float64) time.Duration { return lat[int(float64(len(lat)-1)*p)] }
	fmt.Printf("conns=%d size=%dB depth=%d duration=%.1fs messages=%d failed_conns=%d\n",
		*conns, *size, *depth, elapsed.Seconds(), total, failed)
	fmt.Printf("throughput: %.0f messages/s (%.1f MB/s each way)\n",
		float64(total)/elapsed.Seconds(), float64(total)*float64(*size)/elapsed.Seconds()/1e6)
	fmt.Printf("batch latency: p50=%v p90=%v p99=%v p99.9=%v max=%v\n",
		pct(0.50), pct(0.90), pct(0.99), pct(0.999), lat[len(lat)-1])
}
