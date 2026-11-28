//! The API benchmark's Rust server: bench/api_server.mojo's two endpoints
//! with axum and serde. One worker runs tokio's current-thread runtime,
//! more its multi-thread runtime.
//!
//!     cargo run --release -- 8040 4      # port, workers

use axum::extract::{Path, Query};
use axum::routing::{get, post};
use axum::serve::ListenerExt;
use axum::{Json, Router};
use serde::{Deserialize, Serialize};

#[derive(Deserialize)]
struct Item {
    name: String,
    price: f64,
    tags: Vec<String>,
    description: Option<String>,
}

#[derive(Serialize)]
struct StoredItem {
    id: i64,
    name: String,
    price: f64,
    tags: Vec<String>,
    description: Option<String>,
}

#[derive(Deserialize)]
struct ReadQuery {
    q: Option<String>,
}

async fn read_item(Path(item_id): Path<i64>, Query(query): Query<ReadQuery>) -> Json<StoredItem> {
    Json(StoredItem {
        id: item_id,
        name: "pen".to_string(),
        price: 1.5,
        tags: vec!["office".to_string(), "blue".to_string()],
        description: query.q,
    })
}

async fn create_item(Json(item): Json<Item>) -> Json<StoredItem> {
    Json(StoredItem { id: 1, name: item.name, price: item.price, tags: item.tags, description: item.description })
}

fn main() {
    let args: Vec<String> = std::env::args().collect();
    let port: u16 = args.get(1).and_then(|s| s.parse().ok()).unwrap_or(8040);
    let workers: usize = args.get(2).and_then(|s| s.parse().ok()).unwrap_or(1);
    let rt = if workers <= 1 {
        tokio::runtime::Builder::new_current_thread().enable_io().build()
    } else {
        tokio::runtime::Builder::new_multi_thread().worker_threads(workers).enable_io().build()
    }
    .expect("runtime");
    rt.block_on(async move {
        let app = Router::new().route("/items/{item_id}", get(read_item)).route("/items", post(create_item));
        let listener = tokio::net::TcpListener::bind(("0.0.0.0", port)).await.expect("bind").tap_io(|tcp| {
            let _ = tcp.set_nodelay(true);
        });
        axum::serve(listener, app).await.expect("serve");
    });
}
