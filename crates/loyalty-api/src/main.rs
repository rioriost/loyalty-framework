use anyhow::Context;
use loyalty_api::{
    build_production_router, build_router, AppState, PostgresLedgerRepository, ProductionAuth,
};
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
    let app = match env::var("LOYALTY_API_MODE").as_deref() {
        Ok("demo") => {
            anyhow::ensure!(
                bind_addr
                    .parse::<std::net::SocketAddr>()
                    .is_ok_and(|addr| addr.ip().is_loopback()),
                "Demo API must bind to a loopback address"
            );
            build_router(AppState::new())
        }
        Ok("production") | Err(env::VarError::NotPresent) => {
            let stamp_tenant = match env::var("ISOLATION_MODE").as_deref() {
                Ok("SharedRls") => None,
                Ok("DeploymentStamp") | Err(env::VarError::NotPresent) => Some(
                    env::var("TENANT_ID")
                        .context("TENANT_ID is required in DeploymentStamp mode")?,
                ),
                _ => anyhow::bail!("ISOLATION_MODE must be DeploymentStamp or SharedRls"),
            };
            let auth = ProductionAuth::new(
                env::var("LOYALTY_AUTH_HS256_KEY")
                    .context("LOYALTY_AUTH_HS256_KEY is required")?
                    .as_bytes(),
                &env::var("LOYALTY_AUTH_ISSUER").context("LOYALTY_AUTH_ISSUER is required")?,
                &env::var("LOYALTY_AUTH_AUDIENCE").context("LOYALTY_AUTH_AUDIENCE is required")?,
                stamp_tenant,
            )?;
            let dsn = env::var("PG_DSN")
                .or_else(|_| env::var("DATABASE_URL"))
                .context("PG_DSN or DATABASE_URL is required in production")?;
            anyhow::ensure!(!dsn.trim().is_empty(), "Database DSN must not be empty");
            let config = dsn
                .parse::<tokio_postgres::Config>()
                .context("Invalid database connection configuration")?;
            anyhow::ensure!(
                config.get_ssl_mode() == tokio_postgres::config::SslMode::Require
                    || (!config.get_hosts().is_empty()
                        && config
                            .get_hosts()
                            .iter()
                            .all(|host| matches!(host, tokio_postgres::config::Host::Unix(_)))),
                "Production PostgreSQL connections must use sslmode=require or a Unix socket",
            );
            let repo = PostgresLedgerRepository::new(&dsn)?;
            repo.check_ready().await?;
            build_production_router(repo, auth)
        }
        _ => anyhow::bail!("LOYALTY_API_MODE must be production or demo"),
    };
    let listener = TcpListener::bind(&bind_addr).await?;
    println!(
        "HorizonDB Loyalty API listening on http://{}",
        listener.local_addr()?
    );
    axum::serve(listener, app).await?;
    Ok(())
}
