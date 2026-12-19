mod clickhouse;
mod config;
mod row;

use crate::clickhouse::{ClickhouseClient, Row};
use crate::config::Configuration;
use tracing::{error, info};

use chrono::Local; 
use tokio::sync::mpsc::Receiver;

#[tokio::main]
async fn main() {
    let config = Configuration::from_env().unwrap();

    let client = ClickhouseClient::new(&config);
    match client.ensure_schema().await {
        Ok(()) => {
            info!("schema is ready",);
            println!("Schema is ready");
        },
        Err(err) => {
            println!("Something went wrong : {:?}",err);
            error!("Something went wrong: {:?}", err);
            return;
        }
    }

    // Test:
    let rx = row_generator().await;


    let res = client.insert(rx).await;
    println!("{:?}",res);


}


async fn row_generator() -> Receiver<Row> {

    let (tx,rx) = tokio::sync::mpsc::channel::<Row>(5);


    tokio::spawn(async move {
        for i in 0..3 {

            tx.send(Row {
                state: format!("hej_{i}").to_string(),
                state_float: None,
                entity_id: "med".to_string(),
                last_changed: Local::now().with_timezone(&chrono::Utc),
                last_updated: Local::now().with_timezone(&chrono::Utc),
                attributes: String::new(),
            }).await.unwrap();
            println!("Send row {i}");
        }

    });
    rx
}


