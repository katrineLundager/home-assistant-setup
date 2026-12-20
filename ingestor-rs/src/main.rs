mod clickhouse;
mod config;
mod ha;
mod row;
use crate::clickhouse::{ClickhouseClient, Row};
use crate::config::Configuration;
use crate::ha::run;
use tracing::{error, info};
use tracing_subscriber::EnvFilter;

#[tokio::main]
async fn main() {
    tracing_subscriber::fmt()
        .with_env_filter(
            EnvFilter::try_from_default_env().unwrap_or_else(|_| EnvFilter::new("info")),
        )
        .init();
    let config = Configuration::from_env().unwrap();

    let client = ClickhouseClient::new(&config);
    match client.ensure_schema().await {
        Ok(()) => {
            info!("schema is ready",);
        }
        Err(err) => {
            error!("Something went wrong: {:?}", err);
            return;
        }
    }

    let (tx, rx) = tokio::sync::mpsc::channel::<Row>(100);

    let insert_handle = tokio::spawn(async move {
        if let Err(e) = client.insert(rx).await {
            error!("Insert task died: {e}");
        }
    });

    loop {
        match run(
            &config.ws_url(),
            &config.ha_supervisor_token(),
            &config.excluded_entities(),
            &tx,
        )
        .await
        {
            Ok(()) => info!("All done. Closing down"),
            Err(e) => {
                error!("The runner received an error: {e}");
                break;
            }
        }
    }

    if let Err(e) = insert_handle.await {
        error!("Insert task panicked: {e}");
    }
}
