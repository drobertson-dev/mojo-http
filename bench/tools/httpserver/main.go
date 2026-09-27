// Baseline HTTP server (Go net/http), same "Hello, World!" response as
// examples/hello_server.mojo. Dev tooling only.
//
//   GOMAXPROCS=1 go run httpserver.go 8090
package main

import (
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
	fmt.Println("go net/http listening on", port)
	if err := http.ListenAndServe("0.0.0.0:"+port, nil); err != nil {
		panic(err)
	}
}
