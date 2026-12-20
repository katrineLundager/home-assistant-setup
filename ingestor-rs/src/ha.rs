use crate::clickhouse::Row;
use crate::row::row_from_new_state;
use futures_util::{SinkExt, Stream, StreamExt, Sink};
use secrecy::ExposeSecret;
use secrecy::SecretString;
use serde_json::Value;
use std::collections::HashSet;
use tokio::sync::mpsc::Sender;
use tokio_tungstenite::connect_async;
use tracing::{debug, error, info, warn};
use tungstenite::{
    Error,
    Message::{self, Close, Ping, Pong, Text},
};

#[derive(Debug, thiserror::Error)]
pub enum HaError {
    #[error("You did not receive an \"auth_ok\" message: {f}")]
    AuthenticationNotOk { f: String },
    #[error("Stream error: {0}")]
    StreamError(#[from] Error),
    #[error("The subscribe message was not understood: {f}")]
    SubscriptionNotUnderstoodError { f: String },
    #[error("The subscription was unsuccessful: {f}")]
    SubscriptionUnsuccessfulError { f: String },
    #[error("The stream was closed.")]
    StreamClosedError,
    #[error("The stream returns none")]
    StreamNoneError,
    #[error("Could not send row to clickhouse {0}")]
    MpscSendError(#[from] tokio::sync::mpsc::error::SendError<Row>),
}

pub async fn next_text<S>(ws: &mut S) -> Result<String, HaError>
where
    S: Stream<Item = Result<Message, Error>> + Unpin,
{
    loop {
        match ws.next().await {
            Some(Ok(Text(s))) => return Ok(s.to_string()),
            Some(Ok(Ping(_))) => continue,
            Some(Ok(Close(_))) => return Err(HaError::StreamClosedError),
            Some(Err(e)) => return Err(HaError::StreamError(e)),
            None => return Err(HaError::StreamNoneError),
            _ => continue,
        }
    }
}

async fn authenticate<S>(ws_stream: &mut S, token: &SecretString) -> Result<(), HaError>
where
    S: Stream<Item = Result<Message, Error>> + Unpin + Sink<Message, Error = Error>,
{
    // Handshake
    next_text(ws_stream).await?;
    let auth_message = Message::from(
        serde_json::json!({
            "type": "auth",
            "access_token": token.expose_secret()
        })
        .to_string(),
    );

    ws_stream.send(auth_message).await?;

    let auth_response = next_text(ws_stream).await?;
    if get_type(&auth_response) != Some("auth_ok".to_string()) {
        return Err(HaError::AuthenticationNotOk {
            f: auth_response.to_string(),
        });
    } else {
        info!("Authentication successful");
    }
    Ok(())
}

async fn subscribe<S>(ws_stream: &mut S) -> Result<(), HaError>
where
    S: Stream<Item = Result<Message, Error>> + Unpin + Sink<Message, Error = Error>,
{
    // Subscribe
    let subscribe_message = Message::from(
        serde_json::json!({
            "id": 1,
            "type": "subscribe_events",
            "event_type": "state_changed",
        })
        .to_string(),
    );

    info!(
        "Subscription message sent: {}",
        subscribe_message.to_string()
    );

    ws_stream.send(subscribe_message).await?;
    let subscrption_response = next_text(ws_stream).await?;
    if get_type(&subscrption_response) != Some("result".to_string()) {
        return Err(HaError::SubscriptionNotUnderstoodError {
            f: subscrption_response.to_string(),
        });
    }
    // Verify success
    if get_success_result(&subscrption_response) != Some(true) {
        return Err(HaError::SubscriptionUnsuccessfulError {
            f: subscrption_response.to_string(),
        });
    }
    Ok(())
}

pub async fn run(
    url: &str,
    token: &SecretString,
    excluded: &HashSet<String>,
    tx: &Sender<Row>,
) -> Result<(), HaError> {
    // Connect
    match connect_async(url).await {
        Ok((mut ws_stream, _response)) => {
            authenticate(&mut ws_stream, token).await?;
            subscribe(&mut ws_stream).await?;

            // Then loop until it is stopped by missing connection or close message:
            loop {
                match ws_stream.next().await {
                    Some(Ok(Text(s))) => match serde_json::from_str::<Value>(s.as_str()) {
                        Ok(value) => {
                            if check_for_exclusion(&value, excluded) {
                                continue;
                            }
                            if let Some(row) = parse_row(&value) {
                                tx.send(row).await?;
                            }
                        }
                        Err(e) => warn!("Could not convert message to json: {e}"),
                    },
                    Some(Ok(Ping(_))) => debug!("This was a ping"),
                    Some(Ok(Pong(_))) => debug!("This was a pong"),
                    Some(Ok(Close(_))) => {
                        info!("Someone closed it..?");
                        break;
                    }
                    None => break,
                    Some(Err(e)) => {
                        error!("An error was received: {e}");
                        break;
                    }
                    Some(_) => warn!("Something unknown was received"),
                }

                // caller retry
            }
        }
        Err(e) => {
            error!("Could not connect to home assistant: {e}");
            return Err(HaError::StreamError(e));
        }
    }

    Ok(())
}

pub fn get_success_result(s: &str) -> Option<bool> {
    match serde_json::from_str::<Value>(s) {
        Ok(v) => v.get("success").and_then(serde_json::Value::as_bool),
        Err(_) => None,
    }
}

pub fn get_type(s: &str) -> Option<String> {
    match serde_json::from_str::<Value>(s) {
        Ok(v) => v
            .get("type")
            .and_then(serde_json::Value::as_str)
            .map(|st| st.to_string()),
        Err(_) => None,
    }
}
fn check_for_exclusion(value: &serde_json::Value, exclusion_list: &HashSet<String>) -> bool {
    // This value has the shape:
    // {"event": {"context": {...}, "data": {"entity_id": "abcd", ...},}, "id": 1, "type": "event" }
    match value["event"]["data"]["entity_id"].as_str() {
        Some(v) => exclusion_list.contains(v),
        None => false,
    }
}

fn parse_row(value: &serde_json::Value) -> Option<Row> {
    match value
        .get("event")
        .and_then(|v| v.get("data"))
        .and_then(|vv| vv.get("new_state"))
    {
        Some(d) => match row_from_new_state(d) {
            Ok(r) => {
                debug!("Received this row: entity_id: {}", r.entity_id);
                Some(r)
            }
            Err(e) => {
                warn!("Could not parse row: {e}.\n{d}");
                None
            }
        },
        None => None,
    }
}
