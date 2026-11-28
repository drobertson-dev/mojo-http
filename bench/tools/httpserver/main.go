// Baseline HTTP server (Go net/http), same "Hello, World!" response as
// examples/hello_server.mojo. Dev tooling only. HTTP/2 is served over TLS
// (ALPN, Go's default) and in cleartext by prior knowledge.
//
//	GOMAXPROCS=1 go run httpserver.go 8090
//	GOMAXPROCS=1 go run httpserver.go 8443 cert.pem key.pem   # HTTPS, TLS 1.3 only
package main

import (
	"crypto/tls"
	"fmt"
	"net/http"
	"os"
)

func main() {
	port := "8090"
	if len(os.Args) > 1 {
		port = os.Args[1]
	}
	http.HandleFunc("/", func(w http.ResponseWriter, r *http.Request) {
		w.Header().Set("Content-Type", "text/plain")
		w.Write([]byte("Hello, World!"))
	})
	if len(os.Args) > 3 {
		srv := &http.Server{Addr: "0.0.0.0:" + port, TLSConfig: &tls.Config{MinVersion: tls.VersionTLS13}}
		fmt.Println("go net/http (TLS 1.3) listening on", port)
		if err := srv.ListenAndServeTLS(os.Args[2], os.Args[3]); err != nil {
			panic(err)
		}
		return
	}
	srv := &http.Server{Addr: "0.0.0.0:" + port, Protocols: new(http.Protocols)}
	srv.Protocols.SetHTTP1(true)
	srv.Protocols.SetUnencryptedHTTP2(true)
	fmt.Println("go net/http listening on", port)
	if err := srv.ListenAndServe(); err != nil {
		panic(err)
	}
}
