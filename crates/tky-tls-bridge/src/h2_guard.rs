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
#[serde(deny_unknown_fields)]
pub struct Http2HardeningConfig {
    #[serde(default = "default_max_concurrent_streams")]
    pub max_concurrent_streams: u32,
    #[serde(default = "default_max_reset_streams_per_window")]
    pub max_reset_streams_per_window: u32,
    #[serde(default = "default_reset_window_ms")]
    pub reset_window_ms: u64,
    #[serde(default = "default_max_continuation_frames")]
    pub max_continuation_frames: u32,
    #[serde(default = "default_max_header_list_size")]
    pub max_header_list_size: u32,
    #[serde(default = "default_max_header_count")]
    pub max_header_count: u32,
    #[serde(default = "default_max_dynamic_table_size")]
    pub max_dynamic_table_size: u32,
    #[serde(default = "default_max_decoded_header_bytes")]
    pub max_decoded_header_bytes: u32,
}

fn default_max_concurrent_streams() -> u32 {
    DEFAULT_MAX_CONCURRENT_STREAMS
}

fn default_max_reset_streams_per_window() -> u32 {
    DEFAULT_MAX_RESET_STREAMS_PER_WINDOW
}

fn default_reset_window_ms() -> u64 {
    DEFAULT_RESET_WINDOW_MS
}

fn default_max_continuation_frames() -> u32 {
    DEFAULT_MAX_CONTINUATION_FRAMES
}

fn default_max_header_list_size() -> u32 {
    DEFAULT_MAX_HEADER_LIST_SIZE
}

fn default_max_header_count() -> u32 {
    DEFAULT_MAX_HEADER_COUNT
}

fn default_max_dynamic_table_size() -> u32 {
    DEFAULT_MAX_DYNAMIC_TABLE_SIZE
}

fn default_max_decoded_header_bytes() -> u32 {
    DEFAULT_MAX_DECODED_HEADER_BYTES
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
        if self.max_concurrent_streams == 0 {
            return Err(BridgeError::new(
                ErrorKind::InvalidInput,
                "max_concurrent_streams must be positive",
            ));
        }
        if self.max_reset_streams_per_window == 0 {
            return Err(BridgeError::new(
                ErrorKind::InvalidInput,
                "max_reset_streams_per_window must be positive",
            ));
        }
        if self.reset_window_ms == 0 {
            return Err(BridgeError::new(
                ErrorKind::InvalidInput,
                "reset_window_ms must be positive",
            ));
        }
        if self.max_continuation_frames == 0 {
            return Err(BridgeError::new(
                ErrorKind::InvalidInput,
                "max_continuation_frames must be positive",
            ));
        }
        if self.max_header_list_size == 0 || self.max_decoded_header_bytes == 0 {
            return Err(BridgeError::new(
                ErrorKind::InvalidInput,
                "header size caps must be positive",
            ));
        }
        if self.max_header_count == 0 {
            return Err(BridgeError::new(
                ErrorKind::InvalidInput,
                "max_header_count must be positive",
            ));
        }
        Ok(())
    }

    pub fn cache_key(&self) -> String {
        format!(
            "{}:{}:{}:{}:{}:{}:{}",
            self.max_concurrent_streams,
            self.max_reset_streams_per_window,
            self.reset_window_ms,
            self.max_continuation_frames,
            self.max_header_list_size,
            self.max_header_count,
            self.max_dynamic_table_size
        )
    }
}

#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub enum Http2GuardError {
    EnhanceYourCalm,
    ProtocolError,
    FrameSizeError,
    CompressionError,
}

#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub enum Http2GuardPhase {
    Open,
    ReadingHeaders,
    ClosedGoAway,
}

#[derive(Debug, Clone)]
pub struct Http2FrameDosGuard {
    config: Http2HardeningConfig,
    phase: Http2GuardPhase,
    active_streams: u32,
    resets_in_window: u32,
    window_start_ms: u64,
    continuation_count: u32,
    decoded_header_bytes: u32,
    header_count: u32,
    dynamic_table_bytes: u32,
    last_error: Option<Http2GuardError>,
}

impl Http2FrameDosGuard {
    pub fn new(config: Http2HardeningConfig) -> Result<Self, BridgeError> {
        config.validate()?;
        Ok(Self {
            config,
            phase: Http2GuardPhase::Open,
            active_streams: 0,
            resets_in_window: 0,
            window_start_ms: 0,
            continuation_count: 0,
            decoded_header_bytes: 0,
            header_count: 0,
            dynamic_table_bytes: 0,
            last_error: None,
        })
    }

    pub fn phase(&self) -> Http2GuardPhase {
        self.phase
    }

    pub fn last_error(&self) -> Option<Http2GuardError> {
        self.last_error
    }

    pub fn on_stream_open(&mut self) -> Result<(), Http2GuardError> {
        if self.phase != Http2GuardPhase::Open {
            return Err(self.fail(Http2GuardError::ProtocolError));
        }
        if self.active_streams >= self.config.max_concurrent_streams {
            return Err(self.fail(Http2GuardError::EnhanceYourCalm));
        }
        self.active_streams += 1;
        Ok(())
    }

    pub fn on_stream_close(&mut self) {
        if self.active_streams > 0 {
            self.active_streams -= 1;
        }
    }

    pub fn on_reset_stream(&mut self, now_ms: u64) -> Result<(), Http2GuardError> {
        if self.phase == Http2GuardPhase::ClosedGoAway {
            return Err(Http2GuardError::EnhanceYourCalm);
        }
        if now_ms.saturating_sub(self.window_start_ms) >= self.config.reset_window_ms {
            self.window_start_ms = now_ms;
            self.resets_in_window = 0;
        }
        if self.active_streams > 0 {
            self.active_streams -= 1;
        }
        self.resets_in_window = self.resets_in_window.saturating_add(1);
        if self.resets_in_window > self.config.max_reset_streams_per_window {
            return Err(self.fail(Http2GuardError::EnhanceYourCalm));
        }
        Ok(())
    }

    pub fn on_headers_start(
        &mut self,
        header_count: u32,
        decoded_bytes: u32,
    ) -> Result<(), Http2GuardError> {
        if self.phase != Http2GuardPhase::Open {
            return Err(self.fail(Http2GuardError::ProtocolError));
        }
        if header_count > self.config.max_header_count
            || decoded_bytes > self.config.max_decoded_header_bytes
            || decoded_bytes > self.config.max_header_list_size
        {
            return Err(self.fail(Http2GuardError::EnhanceYourCalm));
        }
        self.phase = Http2GuardPhase::ReadingHeaders;
        self.continuation_count = 0;
        self.header_count = header_count;
        self.decoded_header_bytes = decoded_bytes;
        Ok(())
    }

    pub fn on_continuation(
        &mut self,
        extra_headers: u32,
        extra_bytes: u32,
        end_headers: bool,
    ) -> Result<(), Http2GuardError> {
        if self.phase != Http2GuardPhase::ReadingHeaders {
            return Err(self.fail(Http2GuardError::ProtocolError));
        }
        self.continuation_count = self.continuation_count.saturating_add(1);
        if self.continuation_count > self.config.max_continuation_frames {
            return Err(self.fail(Http2GuardError::EnhanceYourCalm));
        }
        let next_count = self.header_count.saturating_add(extra_headers);
        let next_bytes = self.decoded_header_bytes.saturating_add(extra_bytes);
        if next_count > self.config.max_header_count
            || next_bytes > self.config.max_decoded_header_bytes
            || next_bytes > self.config.max_header_list_size
        {
            return Err(self.fail(Http2GuardError::FrameSizeError));
        }
        self.header_count = next_count;
        self.decoded_header_bytes = next_bytes;
        if end_headers {
            self.phase = Http2GuardPhase::Open;
            self.continuation_count = 0;
        }
        Ok(())
    }

    pub fn on_dynamic_table_update(&mut self, table_bytes: u32) -> Result<(), Http2GuardError> {
        if self.phase == Http2GuardPhase::ClosedGoAway {
            return Err(Http2GuardError::CompressionError);
        }
        if table_bytes > self.config.max_dynamic_table_size {
            return Err(self.fail(Http2GuardError::CompressionError));
        }
        self.dynamic_table_bytes = table_bytes;
        Ok(())
    }

    fn fail(&mut self, err: Http2GuardError) -> Http2GuardError {
        self.phase = Http2GuardPhase::ClosedGoAway;
        self.last_error = Some(err);
        err
    }
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn rapid_reset_triggers_enhance_your_calm_and_resets_after_window() -> Result<(), String> {
        let cfg = Http2HardeningConfig {
            max_reset_streams_per_window: 2,
            reset_window_ms: 1000,
            ..Http2HardeningConfig::default()
        };
        let mut guard = Http2FrameDosGuard::new(cfg).map_err(|e| e.message().to_string())?;
        guard.on_reset_stream(100).map_err(|e| format!("{e:?}"))?;
        guard.on_reset_stream(200).map_err(|e| format!("{e:?}"))?;
        // Advance past window -> counter resets.
        guard.on_reset_stream(1200).map_err(|e| format!("{e:?}"))?;
        guard.on_reset_stream(1300).map_err(|e| format!("{e:?}"))?;
        assert_eq!(
            guard.on_reset_stream(1400),
            Err(Http2GuardError::EnhanceYourCalm)
        );
        assert_eq!(guard.phase(), Http2GuardPhase::ClosedGoAway);
        Ok(())
    }

    #[test]
    fn continuation_and_hpack_table_caps_enforced() -> Result<(), String> {
        let cfg = Http2HardeningConfig {
            max_continuation_frames: 2,
            max_dynamic_table_size: 4096,
            ..Http2HardeningConfig::default()
        };
        let mut guard = Http2FrameDosGuard::new(cfg).map_err(|e| e.message().to_string())?;
        guard
            .on_headers_start(2, 64)
            .map_err(|e| format!("{e:?}"))?;
        guard
            .on_continuation(1, 32, false)
            .map_err(|e| format!("{e:?}"))?;
        guard
            .on_continuation(1, 32, false)
            .map_err(|e| format!("{e:?}"))?;
        assert_eq!(
            guard.on_continuation(1, 32, true),
            Err(Http2GuardError::EnhanceYourCalm)
        );

        let mut g2 = Http2FrameDosGuard::new(Http2HardeningConfig::default())
            .map_err(|e| e.message().to_string())?;
        assert_eq!(
            g2.on_dynamic_table_update(4097),
            Err(Http2GuardError::CompressionError)
        );
        Ok(())
    }
}
