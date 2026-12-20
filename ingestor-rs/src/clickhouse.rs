use crate::config::Configuration;
use chrono::{DateTime, Utc};
use clickhouse::{
    error::Error as ErrorClickhouse, inserter::Inserter, serde::chrono::datetime64::millis,
    sql::Identifier, Client,
};
use secrecy::ExposeSecret;
use serde::Serialize;
use std::time::Duration;
use tokio::{
    sync::mpsc::{error::TryRecvError, Receiver},
    time::timeout,
};
use tracing::info;

pub struct ClickhouseClient {
    client: Client,
    table: String,
    database: String,
    batch_size: u64,
    flush_interval: u64,
}

#[derive(Debug, PartialEq, Serialize, clickhouse::Row)]
pub struct Row {
    pub entity_id: String,
    pub state: String,
    pub state_float: Option<f64>,
    pub attributes: String,
    #[serde(with = "millis")]
    pub last_changed: DateTime<Utc>,
    #[serde(with = "millis")]
    pub last_updated: DateTime<Utc>,
}

impl ClickhouseClient {
    pub fn new(config: &Configuration) -> Self {
        ClickhouseClient {
            client: Client::default()
                .with_url(config.clickhouse_url())
                .with_user(config.clickhouse_user())
                .with_password(config.clickhouse_password().expose_secret())
                .with_database(config.clickhouse_database()),
            table: config.clickhouse_table(),
            database: config.clickhouse_database(),
            batch_size: config.batch_size(),
            flush_interval: config.flush_interval(),
        }
    }
    pub fn inserter(&self) -> Inserter<Row> {
        self.client
            .inserter::<Row>(&self.table)
            .with_max_rows(self.batch_size)
            .with_period(Some(Duration::from_secs(self.flush_interval)))
    }

    pub async fn insert(&self, rx: &mut Receiver<Row>) -> Result<(), ErrorClickhouse> {
        let mut inserter = self.inserter();

        loop {
            let row = match rx.try_recv() {
                Ok(event) => event,
                Err(TryRecvError::Empty) => {
                    // Wait for the next event if there isn't one at the moment.
                    // But don't wait any longer than the left-time of the current period.
                    // The timeout returns error if rx.recv did not return within the timeout.
                    let time_left = inserter.time_left().expect("with_period is set");
                    match timeout(time_left, rx.recv()).await {
                        Ok(Some(event)) => event,
                        Ok(None) => {
                            info!("The stream has stopped. No more data.");
                            break; // The stream is over and rx.recv() returned None.
                        }
                        Err(_) => {
                            // if the period is over we get an error and allow it to end the current
                            // insert statement if there is an ongoing insert - else it does
                            // nothing. Because the time has passed, the commit() function will
                            // force a commit regardless of the number of rows vs batchsize.
                            inserter.commit().await?;
                            continue;
                        }
                    }
                }
                Err(TryRecvError::Disconnected) => {
                    info!("The stream has disconnected");
                    break;
                }
            };

            // Write the received row to the buffer
            inserter.write(&row).await?;
            // And commit the rows if the batch is full (insert into database)
            let quantities = inserter.commit().await?;
            if quantities.rows > 0 {}
        }
        let quantities = inserter.end().await?;
        info!(
            "Commited {} rows in {} inserts to the database",
            quantities.rows, quantities.transactions
        );
        Ok(())
    }

    pub async fn ensure_schema(&self) -> Result<(), ErrorClickhouse> {
        let query_db = "CREATE DATABASE IF NOT EXISTS ?".to_string();

        self.client
            .query(&query_db)
            .bind(Identifier(&self.database))
            .execute()
            .await?;

        let query = "CREATE TABLE IF NOT EXISTS ?.?
        (
            entity_id    LowCardinality(String),
            state        String,
            state_float  Nullable(Float64),
            attributes   String,
            last_changed DateTime64(3, 'UTC'),
            last_updated DateTime64(3, 'UTC'),
            ingested_at  DateTime64(3, 'UTC') DEFAULT now64(3)
        )
        ENGINE = MergeTree
        PARTITION BY toYYYYMM(last_updated)
        ORDER BY (entity_id, last_updated)
        "
        .to_string();

        self.client
            .query(&query)
            .bind(Identifier(&self.database))
            .bind(Identifier(&self.table))
            .execute()
            .await?;
        Ok(())
    }
}
