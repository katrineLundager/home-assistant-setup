use crate::clickhouse::Row;
use chrono::{DateTime, NaiveDateTime, SubsecRound, Utc};

fn parse_dt(value: Option<&str>) -> Option<DateTime<Utc>> {
    match value {
        Some(v) => match DateTime::parse_from_rfc3339(v) {
            Ok(rfc) => Some(rfc.with_timezone(&Utc).trunc_subsecs(3)),
            Err(_) => match NaiveDateTime::parse_from_str(v, "%Y-%m-%dT%H:%M:%S%.f") {
                Ok(time_str) => Some(time_str.and_utc().trunc_subsecs(3)),
                Err(_) => None,
            },
        },
        None => None,
    }
}

fn to_float(state: &str) -> Option<f64> {
    state.parse::<f64>().ok()
}

#[derive(Debug, PartialEq, thiserror::Error)]
pub enum RowError {
    #[error("The row is missing required field {f}")]
    MissingField { f: String },
    #[error("The field, last_updated, has a timestamp that could not be parsed")]
    BadLastUpdated,
    #[error("State is not a string")]
    NonStringState,
    #[error("Entity ID is not a string")]
    NonStringEntityId,
}

pub fn row_from_new_state(new_state: &serde_json::Value) -> Result<Row, RowError> {
    let entity_id = match new_state.get("entity_id") {
        Some(v) => match v.as_str() {
            Some(s) => s.to_string(),
            None => return Err(RowError::NonStringEntityId),
        },
        None => {
            return Err(RowError::MissingField {
                f: "entity_id".to_string(),
            })
        }
    };

    let state = match new_state.get("state") {
        None | Some(serde_json::Value::Null) => String::new(),
        Some(v) => match v.as_str() {
            Some(s) => s.to_string(),
            None => return Err(RowError::NonStringState),
        },
    };

    let state_float = to_float(&state);

    let last_updated: DateTime<Utc> = match parse_dt(match new_state.get("last_updated") {
        None => {
            return Err(RowError::MissingField {
                f: "last_updated".to_string(),
            })
        }
        Some(v) => v.as_str(),
    }) {
        Some(v) => v,
        None => return Err(RowError::BadLastUpdated),
    };

    let last_changed: DateTime<Utc> = parse_dt(
        new_state
            .get("last_changed")
            .and_then(serde_json::Value::as_str),
    )
    .unwrap_or(last_updated);

    let attributes: String = match new_state.get("attributes") {
        None => String::new(),
        Some(v) => v.to_string(),
    };

    let row: Row = Row {
        entity_id,
        state,
        state_float,
        last_changed,
        last_updated,
        attributes,
    };
    Ok(row)
}

#[cfg(test)]

mod test {

    use super::*;

    #[test]
    fn test_time_stamp_conversion() {
        let utc_timestamp_without_time_zone = parse_dt(Some("2026-11-19T18:30:00"));
        assert_eq!(
            utc_timestamp_without_time_zone,
            Some(
                DateTime::parse_from_rfc3339("2026-11-19T18:30:00.000+00:00")
                    .unwrap()
                    .with_timezone(&Utc)
            )
        );
        let utc_timestamp = parse_dt(Some("2026-11-19T17:30:00+02:00"));
        assert_eq!(
            utc_timestamp,
            Some(
                DateTime::parse_from_rfc3339("2026-11-19T15:30:00.000+00:00")
                    .unwrap()
                    .with_timezone(&Utc)
            )
        );
    }

    #[test]
    fn test_to_float() {
        assert_eq!(to_float("0.23"), Some(0.23));
        assert_ne!(to_float("0.24"), Some(0.23));
        assert_eq!(to_float("-0.24"), Some(-0.24));
        assert_eq!(to_float("-99999999.24"), Some(-99999999.24));
    }
    #[test]
    fn test_non_string_state() {
        let last_changed = "2025-01-10T10:00:00.123456+00:00".to_string();
        let new_state = serde_json::json!({
            "state": 0,
            "entity_id": &"hej".to_string(),
            "last_changed": last_changed,
        });
        assert_eq!(
            Err(RowError::NonStringState),
            row_from_new_state(&new_state)
        );
    }
    #[test]
    fn test_non_string_entity_id() {
        let last_changed = "2025-01-10T10:00:00.123456+00:00".to_string();
        let new_state = serde_json::json!({
            "state": 0,
            "entity_id": 3,
            "last_changed": last_changed,
        });
        assert_eq!(
            Err(RowError::NonStringEntityId),
            row_from_new_state(&new_state)
        );
    }
    #[test]
    fn test_entity_id_null() {
        let last_changed = "2025-01-10T10:00:00.123456+00:00".to_string();
        let new_state = serde_json::json!({
            "state": 0,
            "entity_id": serde_json::Value::Null,
            "last_changed": last_changed,
        });
        assert_eq!(
            Err(RowError::NonStringEntityId),
            row_from_new_state(&new_state)
        );
    }
    #[test]
    fn test_no_entity_id() {
        let last_changed = "2025-01-10T10:00:00.123456+00:00".to_string();
        let new_state = serde_json::json!({
            "state": 0,
            "last_changed": last_changed,
        });
        assert_eq!(
            Err(RowError::MissingField {
                f: "entity_id".to_string()
            }),
            row_from_new_state(&new_state)
        );
    }

    #[test]
    fn test_last_updated_bad_string() {
        let new_state = serde_json::json!({
            "entity_id":"something".to_string(),
            "last_updated": "nothing_serious".to_string(),
        });
        assert_eq!(
            Err(RowError::BadLastUpdated),
            row_from_new_state(&new_state)
        )
    }
    #[test]
    fn test_no_last_updated() {
        let new_state = serde_json::json!({
            "entity_id":"something".to_string(),
            "last_updated": serde_json::Value::Null,
        });
        assert_eq!(
            Err(RowError::BadLastUpdated),
            row_from_new_state(&new_state)
        )
    }

    #[test]
    fn test_no_attributes() {
        let last_changed = "2025-01-10T10:00:00.123456+00:00".to_string();
        let new_state = serde_json::json!({
            "entity_id": "something".to_string(),
            "last_updated": last_changed,
        });
        let resulting_state = Row {
            entity_id: "something".to_string(),
            attributes: "".to_string(),
            state: "".to_string(),
            state_float: None,
            last_changed: DateTime::parse_from_rfc3339("2025-01-10T10:00:00.123+00:00")
                .unwrap()
                .with_timezone(&Utc),
            last_updated: DateTime::parse_from_rfc3339("2025-01-10T10:00:00.123+00:00")
                .unwrap()
                .with_timezone(&Utc),
        };
        assert_eq!(Ok(resulting_state), row_from_new_state(&new_state));
    }

    #[test]
    fn test_row_from_new_state() {
        let entity_id = "sensor.kitchen".to_string();
        let state = "21.5".to_string();
        let state_float = 21.5;
        let attr = "{\"friendly_name\":\"Kitchen\",\"unit_of_measurement\":\"°C\"}".to_string();
        let last_changed = "2025-01-10T10:00:00.123456+00:00".to_string();
        let last_changed_clickhouse = DateTime::parse_from_rfc3339("2025-01-10 10:00:00.123+00:00")
            .unwrap()
            .with_timezone(&Utc);
        let last_changed_3dec = "2026-11-19T17:30:00.123+02:00";
        let last_changed_3dec_clickhousee =
            DateTime::parse_from_rfc3339("2026-11-19 15:30:00.123+00:00")
                .unwrap()
                .with_timezone(&Utc);

        let new_state = serde_json::json!({
            "entity_id": entity_id,
            "state": state,
            "attributes": { "unit_of_measurement": "°C", "friendly_name": "Kitchen" },
            "last_changed": last_changed,
            "last_updated": last_changed_3dec,
        });

        let row: Row = Row {
            entity_id: entity_id.clone(),
            state: state.clone(),
            state_float: Some(state_float.clone()),
            attributes: attr.clone(),
            last_changed: last_changed_clickhouse.clone(),
            last_updated: last_changed_3dec_clickhousee.clone(),
        };
        let computed_row = row_from_new_state(&new_state);
        assert_eq!(computed_row, Ok(row));
    }

    #[test]
    fn test_row_from_new_state_missing_attributes() {
        let entity_id = "sensor.kitchen".to_string();
        let last_changed_3dec = "2026-11-19T17:30:00.123+00:00".to_string();
        let last_changed_clickhouse = DateTime::parse_from_rfc3339("2026-11-19 17:30:00.123+00:00")
            .unwrap()
            .with_timezone(&Utc);

        let new_state = serde_json::json!({
            "entity_id": entity_id,
            "last_updated": last_changed_3dec,
        });

        let row: Row = Row {
            entity_id: entity_id.clone(),
            state: "".to_string(),
            state_float: None,
            attributes: "".to_string(),
            last_changed: last_changed_clickhouse.clone(),
            last_updated: last_changed_clickhouse.clone(),
        };
        let computed_row = row_from_new_state(&new_state);
        assert_eq!(computed_row, Ok(row));
    }

    #[test]
    fn test_row_from_new_state_missing_state() {
        let entity_id = "sensor.kitchen".to_string();
        let attr = "{\"friendly_name\":\"Kitchen\",\"unit_of_measurement\":\"°C\"}".to_string();
        let last_changed_3dec = "2026-11-19T17:30:00.123+00:00".to_string();
        let last_changed_clickhouse = DateTime::parse_from_rfc3339("2026-11-19 17:30:00.123+00:00")
            .unwrap()
            .with_timezone(&Utc);

        let new_state = serde_json::json!({
            "entity_id": entity_id,
            "attributes": { "unit_of_measurement": "°C", "friendly_name": "Kitchen" },
            "last_updated": last_changed_3dec,
        });

        let row: Row = Row {
            entity_id: entity_id.clone(),
            state: "".to_string(),
            state_float: None,
            attributes: attr.clone(),
            last_changed: last_changed_clickhouse.clone(),
            last_updated: last_changed_clickhouse.clone(),
        };
        let computed_row = row_from_new_state(&new_state);
        assert_eq!(computed_row, Ok(row));
    }

    #[test]
    fn test_row_from_new_state_missing_last_changed() {
        let entity_id = "sensor.kitchen".to_string();
        let state = "21.5".to_string();
        let state_float = 21.5;
        let attr = "{\"friendly_name\":\"Kitchen\",\"unit_of_measurement\":\"°C\"}".to_string();
        let last_changed_3dec = "2026-11-19T17:30:00.123+00:00".to_string();
        let last_changed_clickhouse = DateTime::parse_from_rfc3339("2026-11-19 17:30:00.123+00:00")
            .unwrap()
            .with_timezone(&Utc);

        let new_state = serde_json::json!({
            "entity_id": entity_id,
            "state": state,
            "attributes": { "unit_of_measurement": "°C", "friendly_name": "Kitchen" },
            "last_updated": last_changed_3dec,
        });

        let row: Row = Row {
            entity_id: entity_id.clone(),
            state: state.clone(),
            state_float: Some(state_float.clone()),
            attributes: attr.clone(),
            last_changed: last_changed_clickhouse.clone(),
            last_updated: last_changed_clickhouse.clone(),
        };
        let computed_row = row_from_new_state(&new_state);
        assert_eq!(computed_row, Ok(row));
    }
}
