use serde::{Deserialize, Serialize};

use crate::security::{BridgeError, ErrorKind};

pub const DEFAULT_MAX_CONCURRENT_STREAMS: u32 = 128;
pub const DEFAULT_MAX_RESET_STREAMS_PER_WINDOW: u32 = 32;
pub const DEFAULT_RESET_WINDOW_MS: u64 = 10_000;
pub const DEFAULT_MAX_CONTINUATION_FRAMES: u32 = 8;
pub const DEFAULT_MAX_HEADER_LIST_SIZE: u32 = 65_536;
pub const DEFAULT_MAX_HEADER_COUNT: u32 = 100;
pub const DEFAULT_MAX_DYNAMIC_TABLE_SIZE: u32 = 4_096;
pub const DEFAULT_MAX_DECODED_HEADER_BYTES: u32 = 65_536;

#[derive(Debug, Clone, Deserialize, Serialize)]
#[serde(default, deny_unknown_fields)]
pub struct Http2HardeningConfig {
    pub max_concurrent_streams: u32,
    pub max_reset_streams_per_window: u32,
    pub reset_window_ms: u64,
    pub max_continuation_frames: u32,
    pub max_header_list_size: u32,
    pub max_header_count: u32,
    pub max_dynamic_table_size: u32,
    pub max_decoded_header_bytes: u32,
}

impl Default for Http2HardeningConfig {
    fn default() -> Self {
        Self {
            max_concurrent_streams: DEFAULT_MAX_CONCURRENT_STREAMS,
            max_reset_streams_per_window: DEFAULT_MAX_RESET_STREAMS_PER_WINDOW,
            reset_window_ms: DEFAULT_RESET_WINDOW_MS,
            max_continuation_frames: DEFAULT_MAX_CONTINUATION_FRAMES,
            max_header_list_size: DEFAULT_MAX_HEADER_LIST_SIZE,
            max_header_count: DEFAULT_MAX_HEADER_COUNT,
            max_dynamic_table_size: DEFAULT_MAX_DYNAMIC_TABLE_SIZE,
            max_decoded_header_bytes: DEFAULT_MAX_DECODED_HEADER_BYTES,
        }
    }
}

impl Http2HardeningConfig {
    pub fn validate(&self) -> Result<(), BridgeError> {
        for (ok, msg) in [
            (
                self.max_concurrent_streams > 0,
                "max_concurrent_streams must be positive",
            ),
            (
                self.max_reset_streams_per_window > 0,
                "max_reset_streams_per_window must be positive",
            ),
            (self.reset_window_ms > 0, "reset_window_ms must be positive"),
            (
                self.max_continuation_frames > 0,
                "max_continuation_frames must be positive",
            ),
            (
                self.max_header_list_size > 0 && self.max_decoded_header_bytes > 0,
                "header size caps must be positive",
            ),
            (
                self.max_header_count > 0,
                "max_header_count must be positive",
            ),
        ] {
            if !ok {
                return Err(BridgeError::new(ErrorKind::InvalidInput, msg));
            }
        }
        if self.max_dynamic_table_size != DEFAULT_MAX_DYNAMIC_TABLE_SIZE {
            return Err(BridgeError::new(
                ErrorKind::InvalidInput,
                format!(
                    "max_dynamic_table_size ({}) cannot be enforced by the active HTTP/2 transport (expected {DEFAULT_MAX_DYNAMIC_TABLE_SIZE})",
                    self.max_dynamic_table_size
                ),
            ));
        }
        Ok(())
    }

    pub fn cache_key(&self) -> String {
        format!(
            "{}:{}:{}:{}:{}:{}:{}:{}",
            self.max_concurrent_streams,
            self.max_reset_streams_per_window,
            self.reset_window_ms,
            self.max_continuation_frames,
            self.max_header_list_size,
            self.max_header_count,
            self.max_dynamic_table_size,
            self.max_decoded_header_bytes
        )
    }
}

// Frame transitions live in std/http/http2_guard.tky. This boundary
// validates wire settings and supplies limits to the Hyper builders.
#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn partial_settings_inherit_builder_defaults() {
        let cfg: Http2HardeningConfig = serde_json::from_str(r#"{"max_header_count":7}"#).unwrap();
        let expected = Http2HardeningConfig {
            max_header_count: 7,
            ..Default::default()
        };
        assert_eq!(cfg.cache_key(), expected.cache_key());
        assert!(serde_json::from_str::<Http2HardeningConfig>(r#"{"unknown":7}"#).is_err());
    }

    #[test]
    fn zero_limits_are_rejected_before_building_a_connection() {
        for field in [
            "max_concurrent_streams",
            "max_reset_streams_per_window",
            "reset_window_ms",
            "max_continuation_frames",
            "max_header_list_size",
            "max_header_count",
            "max_decoded_header_bytes",
        ] {
            let config: Http2HardeningConfig =
                serde_json::from_value(serde_json::json!({(field): 0})).unwrap();
            assert!(config.validate().is_err(), "{field}");
        }
    }

    #[test]
    fn non_default_dynamic_table_size_is_rejected_and_decoded_cap_changes_key() {
        let config = Http2HardeningConfig {
            max_dynamic_table_size: 0,
            ..Default::default()
        };
        assert!(config.validate().is_err());
        assert_ne!(
            config.cache_key(),
            Http2HardeningConfig::default().cache_key()
        );
        let decoded_cfg = Http2HardeningConfig {
            max_decoded_header_bytes: DEFAULT_MAX_DECODED_HEADER_BYTES + 1,
            ..Default::default()
        };
        assert!(decoded_cfg.validate().is_ok());
        assert_ne!(
            decoded_cfg.cache_key(),
            Http2HardeningConfig::default().cache_key()
        );
    }
}
