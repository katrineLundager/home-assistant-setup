mod clickhouse;
mod config;
mod ha;
mod row;
use crate::clickhouse::{ClickhouseClient, Row};
use crate::config::Configuration;
use crate::ha::run;
use std::time::Duration;
use tracing::{error, info, warn};
use tracing_subscriber::EnvFilter;

#[tokio::main]
async fn main() {
    // Setup logging.
    tracing_subscriber::fmt()
        .with_env_filter(
            EnvFilter::try_from_default_env().unwrap_or_else(|_| EnvFilter::new("info")),
        )
        .init();

    let config = Configuration::from_env().unwrap();

    loop {
        match ClickhouseClient::new(&config).ensure_schema().await {
            Ok(()) => {
                info!("schema is ready",);
                break;
            }
            Err(err) => {
                error!("Clickhouse schema is not ready. Retrying in 5s: {:?}", err);
                tokio::time::sleep(Duration::from_secs(5)).await;
            }
        }
    }

    let (mut tx, mut rx) = tokio::sync::mpsc::channel::<Row>(100);

    let mut insert_task_pause = Duration::from_secs(1);
    let cfg = config.clone();
    tokio::spawn(async move {
        loop {
            let started = std::time::Instant::now();
            match ClickhouseClient::new(&cfg).insert(&mut rx).await {
                Err(e) => {
                    error!("Insert task died. Starting up in {insert_task_pause:?}: {e}");
                    tokio::time::sleep(insert_task_pause).await;
                    if started.elapsed() > Duration::from_secs(30) {
                        insert_task_pause = Duration::from_secs(1);
                    } else {
                        insert_task_pause = (insert_task_pause * 2).min(Duration::from_secs(30));
                    }
                }
                Ok(()) => {
                    break;
                }
            }
        }
    });

    let mut reconnect_pause = Duration::from_secs(1);
    loop {
        match run(
            &config.ws_url(),
            &config.ha_supervisor_token(),
            &config.excluded_entities(),
            &tx,
        )
        .await
        {
            Ok(()) => {
                info!("Home assistant WS closed cleanly. Reconnecting:");
                reconnect_pause = Duration::from_secs(1);
            }
            Err(ha::HaError::MpscSendError(_)) => {
                // This error is caused by  the clickhouse task being done thereby dropping the rx/tx mpsc, so we restart it here
                warn!("The insert task is gone. Restarting the insert task and the WS task in {reconnect_pause:?}.");
                let (new_tx, mut rx) = tokio::sync::mpsc::channel::<Row>(100);

                tx = new_tx;
                let cfg = config.clone();
                tokio::spawn(async move {
                    while let Err(e) = ClickhouseClient::new(&cfg).insert(&mut rx).await {
                        error!("Insert task died. Starting up in 1s: {e}");
                        tokio::time::sleep(Duration::from_secs(1)).await;
                    }
                });
            }
            Err(e) => {
                error!(
                    "The HA runner experienced an error, but will attempt to restart in {reconnect_pause:?}: {e}"
                );
                tokio::time::sleep(reconnect_pause).await;
                reconnect_pause = (reconnect_pause * 2).min(Duration::from_secs(30));
            }
        }
    }
}
