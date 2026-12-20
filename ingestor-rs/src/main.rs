mod clickhouse;
mod config;
mod row;

use crate::clickhouse::{ClickhouseClient, Row};
use crate::config::Configuration;
use tracing::{error, info};

use chrono::Local;
use tokio::sync::mpsc::Receiver;
use tracing_subscriber::EnvFilter;

#[tokio::main]
async fn main() {
    tracing_subscriber::fmt()
        .with_env_filter(EnvFilter::try_from_default_env().unwrap_or_else(|_| EnvFilter::new("info")),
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

    // Test:
    let rx = row_generator().await;

    match client.insert(rx).await {
        Ok(_) => info!("Successfull insertion. Closing down."),
        Err(e) => error!("Could not insert: {e}"),
    }
}

async fn row_generator() -> Receiver<Row> {
    let (tx, rx) = tokio::sync::mpsc::channel::<Row>(5);

    tokio::spawn(async move {
        for i in 0..3 {
            tx.send(Row {
                state: format!("hej_{i}").to_string(),
                state_float: None,
                entity_id: "med".to_string(),
                last_changed: Local::now().with_timezone(&chrono::Utc),
                last_updated: Local::now().with_timezone(&chrono::Utc),
                attributes: String::new(),
            })
            .await
            .unwrap();
        }
    });
    rx
}
