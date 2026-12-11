use loyalty_api::{build_router, AppState};
use std::env;
use tokio::net::TcpListener;

#[tokio::main]
async fn main() -> anyhow::Result<()> {
    let bind_addr = env::var("LOYALTY_API_BIND").unwrap_or_else(|_| {
        if let Ok(port) = env::var("PORT") {
            let host = env::var("HOST").unwrap_or_else(|_| "0.0.0.0".to_string());
            format!("{host}:{port}")
        } else {
            "127.0.0.1:8080".to_string()
        }
    });
    let app = build_router(AppState::new());
    let listener = TcpListener::bind(&bind_addr).await?;
    println!("HorizonDB Loyalty API listening on http://{bind_addr}");
    axum::serve(listener, app).await?;
    Ok(())
}
