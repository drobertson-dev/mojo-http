//! Reference server for the benchmarks (scripts/aws-bench.sh): hyper on
//! tokio, answering every request with "Hello, World!" and a Content-Type,
//! like examples/hello_server.mojo and ../httpserver (Go).
//!
//!     rust-hyper PORT WORKERS
//!
//! One worker runs tokio's current-thread runtime (like one mojo-http worker
//! or GOMAXPROCS=1); more run its multi-thread runtime with that many worker
//! threads. HTTP/1.1 (pipelined responses flushed together) and HTTP/2 with
//! prior knowledge share the port, as with the other two.

use std::convert::Infallible;

use bytes::Bytes;
use http_body_util::Full;
use hyper::body::Incoming;
use hyper::header::CONTENT_TYPE;
use hyper::service::service_fn;
use hyper::{Request, Response};
use hyper_util::rt::{TokioExecutor, TokioIo};
use hyper_util::server::conn::auto;
use tokio::net::TcpListener;

async fn hello(_req: Request<Incoming>) -> Result<Response<Full<Bytes>>, Infallible> {
    Ok(Response::builder()
        .header(CONTENT_TYPE, "text/plain")
        .body(Full::new(Bytes::from_static(b"Hello, World!")))
        .unwrap())
}

fn main() {
    let args: Vec<String> = std::env::args().collect();
    let port: u16 = args.get(1).and_then(|s| s.parse().ok()).unwrap_or(8070);
    let workers: usize = args.get(2).and_then(|s| s.parse().ok()).unwrap_or(1);
    let rt = if workers <= 1 {
        tokio::runtime::Builder::new_current_thread().enable_all().build()
    } else {
        tokio::runtime::Builder::new_multi_thread().worker_threads(workers).enable_all().build()
    }
    .expect("tokio runtime");
    rt.block_on(async move {
        let listener = TcpListener::bind(("0.0.0.0", port)).await.expect("bind");
        println!("hyper listening on {port} with {workers} worker(s)");
        loop {
            let Ok((stream, _)) = listener.accept().await else { continue };
            let _ = stream.set_nodelay(true);
            tokio::spawn(async move {
                let mut builder = auto::Builder::new(TokioExecutor::new());
                builder.http1().pipeline_flush(true);
                let _ = builder.serve_connection(TokioIo::new(stream), service_fn(hello)).await;
            });
        }
    });
}
