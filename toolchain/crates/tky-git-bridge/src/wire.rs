use std::fmt;

pub const PROTOCOL_VERSION: u8 = 1;
pub const MAX_FRAME_BYTES: usize = 64 * 1024 * 1024;
const MAX_LIST_LEN: usize = 1_000_000;

#[derive(Debug, Clone, Copy, PartialEq, Eq)]
#[repr(u8)]
pub enum ErrorKind {
    NotARepository = 1,
    InvalidRef = 2,
    ObjectNotFound = 3,
    DirtyWorktree = 4,
    Conflict = 5,
    Io = 6,
    Unsupported = 8,
}

#[derive(Debug, Clone, PartialEq, Eq)]
pub struct BridgeError {
    pub kind: ErrorKind,
    pub message: String,
}

impl BridgeError {
    pub fn new(kind: ErrorKind, message: impl Into<String>) -> Self {
        Self {
            kind,
            message: message.into(),
        }
    }

    pub fn not_repo(message: impl Into<String>) -> Self {
        Self::new(ErrorKind::NotARepository, message)
    }

    pub fn invalid_ref(message: impl Into<String>) -> Self {
        Self::new(ErrorKind::InvalidRef, message)
    }

    pub fn not_found(message: impl Into<String>) -> Self {
        Self::new(ErrorKind::ObjectNotFound, message)
    }

    pub fn dirty(message: impl Into<String>) -> Self {
        Self::new(ErrorKind::DirtyWorktree, message)
    }

    pub fn conflict(message: impl Into<String>) -> Self {
        Self::new(ErrorKind::Conflict, message)
    }

    pub fn io(message: impl Into<String>) -> Self {
        Self::new(ErrorKind::Io, message)
    }

    pub fn unsupported(message: impl Into<String>) -> Self {
        Self::new(ErrorKind::Unsupported, message)
    }
}

impl fmt::Display for BridgeError {
    fn fmt(&self, f: &mut fmt::Formatter<'_>) -> fmt::Result {
        f.write_str(&self.message)
    }
}

#[derive(Debug, Clone, Copy, PartialEq, Eq)]
#[repr(u8)]
pub enum Op {
    Init = 1,
    Discover = 2,
    Open = 3,
    Head = 4,
    RevParse = 5,
    Refs = 6,
    Status = 7,
    Diff = 8,
    Log = 9,
    ReadBlob = 10,
    ListTree = 11,
    ReadCommit = 12,
    Stage = 13,
    Unstage = 14,
    Commit = 15,
    Worktrees = 16,
    IsIgnored = 17,
    ConfigGet = 18,
    LsRemote = 19,
    Fetch = 20,
    Clone = 21,
    Push = 22,
    Rebase = 23,
    Merge = 24,
    Stash = 25,
}

impl TryFrom<u8> for Op {
    type Error = BridgeError;

    fn try_from(value: u8) -> Result<Self, Self::Error> {
        match value {
            1 => Ok(Self::Init),
            2 => Ok(Self::Discover),
            3 => Ok(Self::Open),
            4 => Ok(Self::Head),
            5 => Ok(Self::RevParse),
            6 => Ok(Self::Refs),
            7 => Ok(Self::Status),
            8 => Ok(Self::Diff),
            9 => Ok(Self::Log),
            10 => Ok(Self::ReadBlob),
            11 => Ok(Self::ListTree),
            12 => Ok(Self::ReadCommit),
            13 => Ok(Self::Stage),
            14 => Ok(Self::Unstage),
            15 => Ok(Self::Commit),
            16 => Ok(Self::Worktrees),
            17 => Ok(Self::IsIgnored),
            18 => Ok(Self::ConfigGet),
            19 => Ok(Self::LsRemote),
            20 => Ok(Self::Fetch),
            21 => Ok(Self::Clone),
            22 => Ok(Self::Push),
            23 => Ok(Self::Rebase),
            24 => Ok(Self::Merge),
            25 => Ok(Self::Stash),
            _ => Err(BridgeError::unsupported(format!(
                "unknown git op code: {value}"
            ))),
        }
    }
}

pub struct Reader<'a> {
    buf: &'a [u8],
    pos: usize,
}

impl<'a> Reader<'a> {
    pub fn new(buf: &'a [u8]) -> Result<Self, BridgeError> {
        if buf.len() > MAX_FRAME_BYTES {
            return Err(BridgeError::io("git request frame exceeds maximum size"));
        }
        Ok(Self { buf, pos: 0 })
    }

    pub fn read_u8(&mut self) -> Result<u8, BridgeError> {
        let Some(&b) = self.buf.get(self.pos) else {
            return Err(BridgeError::io("truncated git request frame (u8)"));
        };
        self.pos += 1;
        Ok(b)
    }

    pub fn read_bool(&mut self) -> Result<bool, BridgeError> {
        match self.read_u8()? {
            0 => Ok(false),
            1 => Ok(true),
            b => Err(BridgeError::io(format!(
                "invalid boolean byte in request: {b}"
            ))),
        }
    }

    pub fn read_u32(&mut self) -> Result<u32, BridgeError> {
        let end = self
            .pos
            .checked_add(4)
            .ok_or_else(|| BridgeError::io("request offset overflow"))?;
        let slice = self
            .buf
            .get(self.pos..end)
            .ok_or_else(|| BridgeError::io("truncated git request frame (u32)"))?;
        self.pos = end;
        Ok(u32::from_le_bytes([slice[0], slice[1], slice[2], slice[3]]))
    }

    pub fn read_u64(&mut self) -> Result<u64, BridgeError> {
        let end = self
            .pos
            .checked_add(8)
            .ok_or_else(|| BridgeError::io("request offset overflow"))?;
        let slice = self
            .buf
            .get(self.pos..end)
            .ok_or_else(|| BridgeError::io("truncated git request frame (u64)"))?;
        self.pos = end;
        Ok(u64::from_le_bytes([
            slice[0], slice[1], slice[2], slice[3], slice[4], slice[5], slice[6], slice[7],
        ]))
    }

    pub fn read_i64_signed(&mut self) -> Result<i64, BridgeError> {
        let sign = self.read_u8()?;
        let mag = self.read_u64()?;
        match sign {
            0 => i64::try_from(mag)
                .map_err(|_| BridgeError::io("signed integer magnitude overflows i64")),
            1 => {
                if mag == (i64::MAX as u64) + 1 {
                    Ok(i64::MIN)
                } else {
                    let pos = i64::try_from(mag)
                        .map_err(|_| BridgeError::io("negative integer magnitude overflows i64"))?;
                    Ok(-pos)
                }
            }
            _ => Err(BridgeError::io(format!(
                "invalid sign byte in request: {sign}"
            ))),
        }
    }

    pub fn read_bytes(&mut self) -> Result<&'a [u8], BridgeError> {
        let len = usize::try_from(self.read_u32()?)
            .map_err(|_| BridgeError::io("byte length overflows usize"))?;
        let end = self
            .pos
            .checked_add(len)
            .ok_or_else(|| BridgeError::io("request offset overflow"))?;
        let slice = self
            .buf
            .get(self.pos..end)
            .ok_or_else(|| BridgeError::io("truncated git request frame (bytes)"))?;
        self.pos = end;
        Ok(slice)
    }

    pub fn read_str(&mut self) -> Result<String, BridgeError> {
        let bytes = self.read_bytes()?;
        std::str::from_utf8(bytes)
            .map(ToOwned::to_owned)
            .map_err(|_| BridgeError::invalid_ref("invalid UTF-8 in git request string"))
    }

    pub fn read_str_list(&mut self) -> Result<Vec<String>, BridgeError> {
        let count = usize::try_from(self.read_u32()?)
            .map_err(|_| BridgeError::io("list length overflows usize"))?;
        if count > MAX_LIST_LEN {
            return Err(BridgeError::io("git request list exceeds maximum length"));
        }
        let mut out = Vec::with_capacity(count.min(1024));
        for _ in 0..count {
            out.push(self.read_str()?);
        }
        Ok(out)
    }

    pub fn finish(&self) -> Result<(), BridgeError> {
        if self.pos == self.buf.len() {
            Ok(())
        } else {
            Err(BridgeError::io(
                "unexpected trailing bytes in git request frame",
            ))
        }
    }
}

pub struct Writer {
    buf: Vec<u8>,
    max_bytes: usize,
    overflowed: bool,
}

impl Default for Writer {
    fn default() -> Self {
        Self {
            buf: Vec::new(),
            max_bytes: MAX_FRAME_BYTES,
            overflowed: false,
        }
    }
}

impl Writer {
    pub fn clear(&mut self) {
        self.buf.clear();
        self.overflowed = false;
    }

    pub fn shrink_if_oversized(&mut self, max_cap: usize) {
        if self.buf.capacity() > max_cap {
            self.buf = Vec::new();
        }
    }

    pub fn reserve(&mut self, additional: usize) -> Result<(), BridgeError> {
        if self.overflowed {
            return Err(BridgeError::io("git response exceeds maximum frame size"));
        }
        match self.buf.len().checked_add(additional) {
            Some(total) if total <= self.max_bytes => Ok(()),
            _ => {
                self.overflowed = true;
                Err(BridgeError::io("git response exceeds maximum frame size"))
            }
        }
    }

    pub fn finish(&self) -> Result<(), BridgeError> {
        if self.overflowed || self.buf.len() > self.max_bytes {
            Err(BridgeError::io("git response exceeds maximum frame size"))
        } else {
            Ok(())
        }
    }

    pub fn as_slice(&self) -> &[u8] {
        &self.buf
    }

    pub fn into_vec(self) -> Vec<u8> {
        self.buf
    }

    pub fn write_u8(&mut self, value: u8) {
        if self.reserve(1).is_ok() {
            self.buf.push(value);
        }
    }

    pub fn write_bool(&mut self, value: bool) {
        self.write_u8(u8::from(value));
    }

    pub fn write_u32(&mut self, value: u32) {
        if self.reserve(4).is_ok() {
            self.buf.extend_from_slice(&value.to_le_bytes());
        }
    }

    pub fn write_u64(&mut self, value: u64) {
        if self.reserve(8).is_ok() {
            self.buf.extend_from_slice(&value.to_le_bytes());
        }
    }

    pub fn write_i64_signed(&mut self, value: i64) {
        if value < 0 {
            self.write_u8(1);
            self.write_u64(value.unsigned_abs());
        } else {
            self.write_u8(0);
            self.write_u64(value as u64);
        }
    }

    pub fn write_bytes(&mut self, bytes: &[u8]) -> Result<(), BridgeError> {
        let len = u32::try_from(bytes.len())
            .map_err(|_| BridgeError::io("response field exceeds u32 byte limit"))?;
        self.reserve(4usize.saturating_add(bytes.len()))?;
        self.buf.extend_from_slice(&len.to_le_bytes());
        self.buf.extend_from_slice(bytes);
        Ok(())
    }

    pub fn write_str(&mut self, value: &str) -> Result<(), BridgeError> {
        self.write_bytes(value.as_bytes())
    }

    pub fn write_opt_str(&mut self, value: Option<&str>) -> Result<(), BridgeError> {
        match value {
            Some(s) => {
                self.reserve(1)?;
                self.buf.push(1);
                self.write_str(s)
            }
            None => {
                self.reserve(1)?;
                self.buf.push(0);
                Ok(())
            }
        }
    }

    pub fn write_err(&mut self, err: &BridgeError) {
        self.clear();
        self.shrink_if_oversized(1024 * 1024);
        self.buf.push(0);
        self.buf.push(err.kind as u8);
        let end = err.message.floor_char_boundary(65_535);
        let capped = &err.message.as_bytes()[..end];
        self.buf.extend_from_slice(&(capped.len() as u32).to_le_bytes());
        self.buf.extend_from_slice(capped);
    }

    pub fn write_len(&mut self, len: usize) -> Result<(), BridgeError> {
        let n =
            u32::try_from(len).map_err(|_| BridgeError::io("response list exceeds u32 limit"))?;
        self.reserve(4)?;
        self.buf.extend_from_slice(&n.to_le_bytes());
        Ok(())
    }
}
