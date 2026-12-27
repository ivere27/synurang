//! `SIPC` v1 9-byte multiplexed binary framing.
//!
//! ```text
//! +--------------------+--------------------+-----------+-------------------+
//! | total_len (u32 BE) | call_id (u32 BE)   | kind (u8) | payload (bytes)   |
//! +--------------------+--------------------+-----------+-------------------+
//!   total_len = 5 + payload.len()  (max payload = 16 MiB)
//! ```

use crate::transport::{Metadata, RpcError, RpcResult};
use std::io::IoSlice;
use tokio::io::{AsyncRead, AsyncReadExt, AsyncWrite, AsyncWriteExt};

pub const MAGIC: [u8; 4] = *b"SIPC";
pub const PROTOCOL_VERSION: u16 = 1;
pub const MAX_FRAME_PAYLOAD: usize = 16 * 1024 * 1024;
pub const MAX_HANDSHAKE_PAYLOAD: usize = 64 * 1024;
pub const HEADER_LEN: usize = 9;
const READ_CHUNK_SIZE: usize = 64 * 1024;
const COALESCE_THRESHOLD: usize = 64 * 1024;
pub(crate) const WRITE_BATCH_MAX_FRAMES: usize = 64;
pub(crate) const WRITE_BATCH_MAX_BYTES: usize = 256 * 1024;

pub fn clamp_max_payload(v: usize) -> usize {
    v.clamp(1024, MAX_FRAME_PAYLOAD)
}

pub const KIND_HELLO: u8 = 0x01;
pub const KIND_HELLO_ACK: u8 = 0x02;
pub const KIND_OPEN: u8 = 0x03;
pub const KIND_MESSAGE: u8 = 0x04;
pub const KIND_HALF_CLOSE: u8 = 0x05;
pub const KIND_CANCEL: u8 = 0x06;
pub const KIND_TERMINAL: u8 = 0x07;
pub const KIND_GOAWAY: u8 = 0x08;

pub const OPEN_FLAG_REQUEST_STREAM: u8 = 1 << 0;
pub const OPEN_FLAG_RESPONSE_STREAM: u8 = 1 << 1;
pub const OPEN_FLAG_HAS_SHAPE: u8 = 1 << 2;

pub const GOAWAY_DRAIN: u8 = 0;
pub const GOAWAY_FORCE: u8 = 1;

#[derive(Debug, Clone, PartialEq, Eq)]
pub struct Frame {
    pub call_id: u32,
    pub kind: u8,
    pub payload: Vec<u8>,
}

#[derive(Debug, Clone, PartialEq, Eq)]
pub struct HelloPayload {
    pub version: u16,
    pub flags: u16,
    pub metadata: Metadata,
}

#[derive(Debug, Clone, PartialEq, Eq)]
pub struct HelloAckPayload {
    pub version: u16,
    pub status: u8,
    pub message: String,
    pub metadata: Metadata,
}

#[derive(Debug, Clone, PartialEq, Eq)]
pub struct OpenPayload {
    pub request_stream: bool,
    pub response_stream: bool,
    pub has_shape: bool,
    pub timeout_ms: Option<u64>,
    pub path: String,
    pub metadata: Metadata,
}

#[derive(Debug, Clone, PartialEq, Eq)]
pub struct TerminalPayload {
    pub code: u8,
    pub details: Vec<u8>,
    pub trailers: Metadata,
}

#[derive(Debug, Clone, PartialEq, Eq)]
pub struct GoAwayPayload {
    pub reason: u8,
    pub message: String,
}

fn encode_metadata(out: &mut Vec<u8>, meta: &[(String, Vec<u8>)]) -> RpcResult<()> {
    if meta.is_empty() {
        return Ok(());
    }
    let count = u16::try_from(meta.len())
        .map_err(|_| RpcError::new(3, "Metadata entry count exceeds u16"))?;
    out.extend_from_slice(&count.to_be_bytes());
    for (k, v) in meta {
        let klen =
            u16::try_from(k.len()).map_err(|_| RpcError::new(3, "Metadata key exceeds u16"))?;
        let vlen =
            u32::try_from(v.len()).map_err(|_| RpcError::new(3, "Metadata value exceeds u32"))?;
        out.extend_from_slice(&klen.to_be_bytes());
        out.extend_from_slice(k.as_bytes());
        out.extend_from_slice(&vlen.to_be_bytes());
        out.extend_from_slice(v);
    }
    Ok(())
}

fn decode_metadata(buf: &[u8], pos: &mut usize) -> RpcResult<Metadata> {
    if *pos == buf.len() {
        return Ok(Vec::new());
    }
    if buf.len() - *pos < 2 {
        return Err(RpcError::new(13, "Truncated metadata count"));
    }
    let count = u16::from_be_bytes([buf[*pos], buf[*pos + 1]]) as usize;
    *pos += 2;
    let mut out = Vec::with_capacity(count.min(64));
    for _ in 0..count {
        if buf.len() - *pos < 2 {
            return Err(RpcError::new(13, "Truncated metadata key length"));
        }
        let klen = u16::from_be_bytes([buf[*pos], buf[*pos + 1]]) as usize;
        *pos += 2;
        if buf.len() - *pos < klen + 4 {
            return Err(RpcError::new(13, "Truncated metadata entry"));
        }
        let key = std::str::from_utf8(&buf[*pos..*pos + klen])
            .map_err(|_| RpcError::new(13, "Invalid UTF-8 in metadata key"))?
            .to_string();
        *pos += klen;
        let vlen =
            u32::from_be_bytes([buf[*pos], buf[*pos + 1], buf[*pos + 2], buf[*pos + 3]]) as usize;
        *pos += 4;
        if buf.len() - *pos < vlen {
            return Err(RpcError::new(13, "Truncated metadata value"));
        }
        let val = buf[*pos..*pos + vlen].to_vec();
        *pos += vlen;
        out.push((key, val));
    }
    Ok(out)
}

impl Frame {
    pub fn hello(flags: u16, metadata: &[(String, Vec<u8>)]) -> RpcResult<Self> {
        let mut payload = Vec::with_capacity(8);
        payload.extend_from_slice(&MAGIC);
        payload.extend_from_slice(&PROTOCOL_VERSION.to_be_bytes());
        payload.extend_from_slice(&flags.to_be_bytes());
        encode_metadata(&mut payload, metadata)?;
        Ok(Self {
            call_id: 0,
            kind: KIND_HELLO,
            payload,
        })
    }

    pub fn hello_ack(status: u8, message: &str, metadata: &[(String, Vec<u8>)]) -> RpcResult<Self> {
        let mlen = u16::try_from(message.len())
            .map_err(|_| RpcError::new(3, "HelloAck message exceeds u16"))?;
        let mut payload = Vec::with_capacity(5 + message.len());
        payload.extend_from_slice(&PROTOCOL_VERSION.to_be_bytes());
        payload.push(status);
        payload.extend_from_slice(&mlen.to_be_bytes());
        payload.extend_from_slice(message.as_bytes());
        encode_metadata(&mut payload, metadata)?;
        Ok(Self {
            call_id: 0,
            kind: KIND_HELLO_ACK,
            payload,
        })
    }

    pub fn open(call_id: u32, open: &OpenPayload) -> RpcResult<Self> {
        let plen = u16::try_from(open.path.len())
            .map_err(|_| RpcError::new(3, "Method path exceeds u16"))?;
        let mut flags = 0u8;
        if open.request_stream {
            flags |= OPEN_FLAG_REQUEST_STREAM;
        }
        if open.response_stream {
            flags |= OPEN_FLAG_RESPONSE_STREAM;
        }
        if open.has_shape {
            flags |= OPEN_FLAG_HAS_SHAPE;
        }
        let timeout_raw = open.timeout_ms.unwrap_or(u64::MAX);
        let mut payload = Vec::with_capacity(11 + open.path.len());
        payload.push(flags);
        payload.extend_from_slice(&timeout_raw.to_be_bytes());
        payload.extend_from_slice(&plen.to_be_bytes());
        payload.extend_from_slice(open.path.as_bytes());
        encode_metadata(&mut payload, &open.metadata)?;
        Ok(Self {
            call_id,
            kind: KIND_OPEN,
            payload,
        })
    }

    pub fn message(call_id: u32, payload: Vec<u8>) -> Self {
        Self {
            call_id,
            kind: KIND_MESSAGE,
            payload,
        }
    }

    pub fn half_close(call_id: u32) -> Self {
        Self {
            call_id,
            kind: KIND_HALF_CLOSE,
            payload: Vec::new(),
        }
    }

    pub fn cancel(call_id: u32, code: i32) -> Self {
        let c = if (1..=16).contains(&code) {
            code as u8
        } else {
            1
        };
        Self {
            call_id,
            kind: KIND_CANCEL,
            payload: vec![c],
        }
    }

    pub fn terminal(
        call_id: u32,
        code: u8,
        details: &[u8],
        trailers: &[(String, Vec<u8>)],
    ) -> RpcResult<Self> {
        let dlen = u32::try_from(details.len())
            .map_err(|_| RpcError::new(13, "Error details exceed u32"))?;
        let mut payload = Vec::with_capacity(5 + details.len());
        payload.push(code);
        payload.extend_from_slice(&dlen.to_be_bytes());
        payload.extend_from_slice(details);
        encode_metadata(&mut payload, trailers)?;
        Ok(Self {
            call_id,
            kind: KIND_TERMINAL,
            payload,
        })
    }

    pub fn goaway(reason: u8, message: &str) -> RpcResult<Self> {
        let mlen = u16::try_from(message.len())
            .map_err(|_| RpcError::new(3, "GoAway message exceeds u16"))?;
        let mut payload = Vec::with_capacity(3 + message.len());
        payload.push(reason);
        payload.extend_from_slice(&mlen.to_be_bytes());
        payload.extend_from_slice(message.as_bytes());
        Ok(Self {
            call_id: 0,
            kind: KIND_GOAWAY,
            payload,
        })
    }
}

pub fn decode_hello(payload: &[u8]) -> RpcResult<HelloPayload> {
    if payload.len() < 8 {
        return Err(RpcError::new(13, "Truncated HELLO frame"));
    }
    if payload[0..4] != MAGIC {
        return Err(RpcError::new(13, "Invalid SIPC magic"));
    }
    let version = u16::from_be_bytes([payload[4], payload[5]]);
    let flags = u16::from_be_bytes([payload[6], payload[7]]);
    let mut pos = 8;
    let metadata = decode_metadata(payload, &mut pos)?;
    Ok(HelloPayload {
        version,
        flags,
        metadata,
    })
}

pub fn decode_hello_ack(payload: &[u8]) -> RpcResult<HelloAckPayload> {
    if payload.len() < 5 {
        return Err(RpcError::new(13, "Truncated HELLO_ACK frame"));
    }
    let version = u16::from_be_bytes([payload[0], payload[1]]);
    let status = payload[2];
    let mlen = u16::from_be_bytes([payload[3], payload[4]]) as usize;
    if payload.len() < 5 + mlen {
        return Err(RpcError::new(13, "Truncated HELLO_ACK message"));
    }
    let message = std::str::from_utf8(&payload[5..5 + mlen])
        .map_err(|_| RpcError::new(13, "Invalid UTF-8 in HELLO_ACK message"))?
        .to_string();
    let mut pos = 5 + mlen;
    let metadata = decode_metadata(payload, &mut pos)?;
    Ok(HelloAckPayload {
        version,
        status,
        message,
        metadata,
    })
}

pub fn decode_open(payload: &[u8]) -> RpcResult<OpenPayload> {
    if payload.len() < 11 {
        return Err(RpcError::new(13, "Truncated OPEN frame"));
    }
    let flags = payload[0];
    let timeout_raw = u64::from_be_bytes([
        payload[1], payload[2], payload[3], payload[4], payload[5], payload[6], payload[7],
        payload[8],
    ]);
    let plen = u16::from_be_bytes([payload[9], payload[10]]) as usize;
    if payload.len() < 11 + plen {
        return Err(RpcError::new(13, "Truncated OPEN path"));
    }
    let path = std::str::from_utf8(&payload[11..11 + plen])
        .map_err(|_| RpcError::new(13, "Invalid UTF-8 in OPEN path"))?
        .to_string();
    let mut pos = 11 + plen;
    let metadata = decode_metadata(payload, &mut pos)?;
    Ok(OpenPayload {
        request_stream: (flags & OPEN_FLAG_REQUEST_STREAM) != 0,
        response_stream: (flags & OPEN_FLAG_RESPONSE_STREAM) != 0,
        has_shape: (flags & OPEN_FLAG_HAS_SHAPE) != 0,
        timeout_ms: (timeout_raw != u64::MAX).then_some(timeout_raw),
        path,
        metadata,
    })
}

pub fn decode_cancel(payload: &[u8]) -> i32 {
    payload
        .first()
        .copied()
        .map(i32::from)
        .filter(|c| (1..=16).contains(c))
        .unwrap_or(1)
}

pub fn decode_terminal(payload: &[u8]) -> RpcResult<TerminalPayload> {
    if payload.len() < 5 {
        return Err(RpcError::new(13, "Truncated TERMINAL frame"));
    }
    let code = payload[0];
    let dlen = u32::from_be_bytes([payload[1], payload[2], payload[3], payload[4]]) as usize;
    if payload.len() - 5 < dlen {
        return Err(RpcError::new(13, "Truncated TERMINAL details"));
    }
    let details = payload[5..5 + dlen].to_vec();
    let mut pos = 5 + dlen;
    let trailers = decode_metadata(payload, &mut pos)?;
    Ok(TerminalPayload {
        code,
        details,
        trailers,
    })
}

pub fn decode_goaway(payload: &[u8]) -> RpcResult<GoAwayPayload> {
    if payload.len() < 3 {
        return Err(RpcError::new(13, "Truncated GOAWAY frame"));
    }
    let reason = payload[0];
    let mlen = u16::from_be_bytes([payload[1], payload[2]]) as usize;
    if payload.len() < 3 + mlen {
        return Err(RpcError::new(13, "Truncated GOAWAY message"));
    }
    let message = std::str::from_utf8(&payload[3..3 + mlen])
        .map_err(|_| RpcError::new(13, "Invalid UTF-8 in GOAWAY message"))?
        .to_string();
    Ok(GoAwayPayload { reason, message })
}

async fn write_all_vectored_pair<W>(
    writer: &mut W,
    first: &[u8],
    second: &[u8],
) -> std::io::Result<()>
where
    W: AsyncWrite + Unpin,
{
    if !writer.is_write_vectored() {
        writer.write_all(first).await?;
        writer.write_all(second).await?;
        return Ok(());
    }
    let mut a_off = 0usize;
    let mut b_off = 0usize;
    while a_off < first.len() || b_off < second.len() {
        let n = if a_off < first.len() && b_off < second.len() {
            let slices = [
                IoSlice::new(&first[a_off..]),
                IoSlice::new(&second[b_off..]),
            ];
            writer.write_vectored(&slices).await?
        } else if a_off < first.len() {
            writer.write(&first[a_off..]).await?
        } else {
            writer.write(&second[b_off..]).await?
        };
        if n == 0 {
            return Err(std::io::Error::new(
                std::io::ErrorKind::WriteZero,
                "failed to write whole vectored frame",
            ));
        }
        let a_rem = first.len() - a_off;
        if n <= a_rem {
            a_off += n;
        } else {
            a_off = first.len();
            b_off += n - a_rem;
        }
    }
    Ok(())
}

fn encode_header(frame: &Frame, max_payload: usize) -> RpcResult<[u8; HEADER_LEN]> {
    if frame.payload.len() > max_payload {
        return Err(RpcError::new(
            8,
            format!(
                "IPC frame size {} exceeds limit {max_payload}",
                frame.payload.len()
            ),
        ));
    }
    let total_len = frame
        .payload
        .len()
        .checked_add(5)
        .and_then(|n| u32::try_from(n).ok())
        .ok_or_else(|| RpcError::new(8, "IPC frame length exceeds u32"))?;
    let mut hdr = [0u8; HEADER_LEN];
    hdr[0..4].copy_from_slice(&total_len.to_be_bytes());
    hdr[4..8].copy_from_slice(&frame.call_id.to_be_bytes());
    hdr[8] = frame.kind;
    Ok(hdr)
}

pub async fn write_frame<W>(writer: &mut W, frame: &Frame, max_payload: usize) -> RpcResult<()>
where
    W: AsyncWrite + Unpin,
{
    let hdr = encode_header(frame, max_payload)?;
    if frame.payload.is_empty() {
        writer
            .write_all(&hdr)
            .await
            .map_err(|e| RpcError::new(14, format!("IPC write header: {e}")))?;
    } else if frame.payload.len() <= COALESCE_THRESHOLD {
        let mut combined = Vec::with_capacity(HEADER_LEN + frame.payload.len());
        combined.extend_from_slice(&hdr);
        combined.extend_from_slice(&frame.payload);
        writer
            .write_all(&combined)
            .await
            .map_err(|e| RpcError::new(14, format!("IPC write frame: {e}")))?;
    } else {
        write_all_vectored_pair(writer, &hdr, &frame.payload)
            .await
            .map_err(|e| RpcError::new(14, format!("IPC write frame: {e}")))?;
    }
    writer
        .flush()
        .await
        .map_err(|e| RpcError::new(14, format!("IPC flush: {e}")))?;
    Ok(())
}

/// Reusable coalescing / vectored `SIPC` v1 frame writer.
pub(crate) struct FrameWriter<W> {
    writer: W,
    max_payload: usize,
    scratch: Vec<u8>,
}

impl<W: AsyncWrite + Unpin> FrameWriter<W> {
    pub(crate) fn new(writer: W, max_payload: usize) -> Self {
        Self {
            writer,
            max_payload,
            scratch: Vec::with_capacity(COALESCE_THRESHOLD),
        }
    }

    pub(crate) async fn write_batch(&mut self, frames: &[Frame]) -> RpcResult<()> {
        for frame in frames {
            let _ = encode_header(frame, self.max_payload)?;
        }
        self.scratch.clear();
        for frame in frames {
            let hdr = encode_header(frame, self.max_payload)?;
            let frame_len = HEADER_LEN + frame.payload.len();
            if frame_len <= COALESCE_THRESHOLD {
                if !self.scratch.is_empty() && self.scratch.len() + frame_len > COALESCE_THRESHOLD {
                    self.writer
                        .write_all(&self.scratch)
                        .await
                        .map_err(|e| RpcError::new(14, format!("IPC write batch: {e}")))?;
                    self.scratch.clear();
                }
                self.scratch.extend_from_slice(&hdr);
                self.scratch.extend_from_slice(&frame.payload);
            } else {
                if !self.scratch.is_empty() {
                    self.writer
                        .write_all(&self.scratch)
                        .await
                        .map_err(|e| RpcError::new(14, format!("IPC write batch: {e}")))?;
                    self.scratch.clear();
                }
                write_all_vectored_pair(&mut self.writer, &hdr, &frame.payload)
                    .await
                    .map_err(|e| RpcError::new(14, format!("IPC write frame: {e}")))?;
            }
        }
        if !self.scratch.is_empty() {
            self.writer
                .write_all(&self.scratch)
                .await
                .map_err(|e| RpcError::new(14, format!("IPC write batch: {e}")))?;
            self.scratch.clear();
        }
        self.writer
            .flush()
            .await
            .map_err(|e| RpcError::new(14, format!("IPC flush: {e}")))?;
        Ok(())
    }

    pub(crate) async fn shutdown(&mut self) -> std::io::Result<()> {
        self.writer.shutdown().await
    }
}

/// Reads the next frame; returns `Ok(None)` on clean EOF at a frame boundary.
pub async fn read_frame<R>(reader: &mut R, max_payload: usize) -> RpcResult<Option<Frame>>
where
    R: AsyncRead + Unpin,
{
    let mut len_buf = [0u8; 4];
    let mut read_so_far = 0usize;
    while read_so_far < 4 {
        let n = reader
            .read(&mut len_buf[read_so_far..])
            .await
            .map_err(|e| RpcError::new(14, format!("IPC read header: {e}")))?;
        if n == 0 {
            if read_so_far == 0 {
                return Ok(None);
            }
            return Err(RpcError::new(14, "IPC stream closed mid-header"));
        }
        read_so_far += n;
    }

    let total_len = u32::from_be_bytes(len_buf) as usize;
    if total_len < 5 {
        return Err(RpcError::new(
            3,
            format!("Invalid IPC frame length {total_len}"),
        ));
    }
    let payload_len = total_len - 5;
    if payload_len > max_payload {
        return Err(RpcError::new(
            8,
            format!("IPC frame payload {payload_len} exceeds limit {max_payload}"),
        ));
    }

    let mut meta = [0u8; 5];
    reader
        .read_exact(&mut meta)
        .await
        .map_err(|e| RpcError::new(14, format!("IPC read meta: {e}")))?;
    let call_id = u32::from_be_bytes([meta[0], meta[1], meta[2], meta[3]]);
    let kind = meta[4];

    // Allocate payload incrementally in bounded chunks so a peer cannot trigger
    // a 16 MiB allocation with a 9-byte header alone.
    let mut payload = Vec::new();
    let mut payload_read = 0usize;
    while payload_read < payload_len {
        if payload_read == payload.len() {
            let next_len = payload_read
                .saturating_add(READ_CHUNK_SIZE)
                .min(payload_len);
            payload.resize(next_len, 0);
        }
        let n = reader
            .read(&mut payload[payload_read..])
            .await
            .map_err(|e| RpcError::new(14, format!("IPC read body: {e}")))?;
        if n == 0 {
            return Err(RpcError::new(14, "IPC stream closed mid-payload"));
        }
        payload_read += n;
    }

    Ok(Some(Frame {
        call_id,
        kind,
        payload,
    }))
}

/// Cancel-safe buffered incremental `SIPC` v1 frame reader suitable for use inside `tokio::select!`.
pub struct FrameReader<R> {
    reader: R,
    max_payload: usize,
    buf: Vec<u8>,
    pos: usize,
    filled: usize,
    hdr: [u8; HEADER_LEN],
    hdr_read: usize,
    reading_payload: bool,
    call_id: u32,
    kind: u8,
    payload_len: usize,
    payload: Vec<u8>,
    payload_read: usize,
}

impl<R: AsyncRead + Unpin> FrameReader<R> {
    pub fn new(reader: R, max_payload: usize) -> Self {
        Self {
            reader,
            max_payload,
            buf: vec![0u8; READ_CHUNK_SIZE],
            pos: 0,
            filled: 0,
            hdr: [0u8; HEADER_LEN],
            hdr_read: 0,
            reading_payload: false,
            call_id: 0,
            kind: 0,
            payload_len: 0,
            payload: Vec::new(),
            payload_read: 0,
        }
    }

    /// Reads the next frame; returns `Ok(None)` on clean EOF at a frame boundary.
    /// Safe to cancel and re-poll across `tokio::select!` iterations.
    pub async fn read_frame(&mut self) -> RpcResult<Option<Frame>> {
        if !self.reading_payload {
            while self.hdr_read < HEADER_LEN {
                if self.pos < self.filled {
                    let take = (self.filled - self.pos).min(HEADER_LEN - self.hdr_read);
                    self.hdr[self.hdr_read..self.hdr_read + take]
                        .copy_from_slice(&self.buf[self.pos..self.pos + take]);
                    self.pos += take;
                    self.hdr_read += take;
                    if self.pos == self.filled {
                        self.pos = 0;
                        self.filled = 0;
                    }
                    continue;
                }
                self.pos = 0;
                self.filled = 0;
                let n = self
                    .reader
                    .read(&mut self.buf)
                    .await
                    .map_err(|e| RpcError::new(14, format!("IPC read header: {e}")))?;
                if n == 0 {
                    if self.hdr_read == 0 {
                        return Ok(None);
                    }
                    return Err(RpcError::new(14, "IPC stream closed mid-header"));
                }
                self.filled = n;
            }
            let total_len =
                u32::from_be_bytes([self.hdr[0], self.hdr[1], self.hdr[2], self.hdr[3]]) as usize;
            if total_len < 5 {
                self.hdr_read = 0;
                return Err(RpcError::new(
                    3,
                    format!("Invalid IPC frame length {total_len}"),
                ));
            }
            let payload_len = total_len - 5;
            if payload_len > self.max_payload {
                self.hdr_read = 0;
                return Err(RpcError::new(
                    8,
                    format!(
                        "IPC frame payload {payload_len} exceeds limit {}",
                        self.max_payload
                    ),
                ));
            }
            self.call_id = u32::from_be_bytes([self.hdr[4], self.hdr[5], self.hdr[6], self.hdr[7]]);
            self.kind = self.hdr[8];
            self.payload_len = payload_len;
            self.payload = Vec::new();
            self.payload_read = 0;
            self.reading_payload = true;
        }

        while self.payload_read < self.payload_len {
            if self.payload_read == self.payload.len() {
                let next_len = self
                    .payload_read
                    .saturating_add(READ_CHUNK_SIZE)
                    .min(self.payload_len);
                self.payload.resize(next_len, 0);
            }
            if self.pos < self.filled {
                let avail = self.filled - self.pos;
                let room = self.payload.len() - self.payload_read;
                let take = avail.min(room);
                self.payload[self.payload_read..self.payload_read + take]
                    .copy_from_slice(&self.buf[self.pos..self.pos + take]);
                self.pos += take;
                self.payload_read += take;
                if self.pos == self.filled {
                    self.pos = 0;
                    self.filled = 0;
                }
                continue;
            }
            self.pos = 0;
            self.filled = 0;
            let remaining = self.payload_len - self.payload_read;
            if remaining >= READ_CHUNK_SIZE / 2 {
                let n = self
                    .reader
                    .read(&mut self.payload[self.payload_read..])
                    .await
                    .map_err(|e| RpcError::new(14, format!("IPC read body: {e}")))?;
                if n == 0 {
                    return Err(RpcError::new(14, "IPC stream closed mid-payload"));
                }
                self.payload_read += n;
            } else {
                let n = self
                    .reader
                    .read(&mut self.buf)
                    .await
                    .map_err(|e| RpcError::new(14, format!("IPC read body: {e}")))?;
                if n == 0 {
                    return Err(RpcError::new(14, "IPC stream closed mid-payload"));
                }
                self.filled = n;
            }
        }

        self.hdr_read = 0;
        self.reading_payload = false;
        self.payload_len = 0;
        self.payload_read = 0;
        let payload = std::mem::take(&mut self.payload);
        Ok(Some(Frame {
            call_id: self.call_id,
            kind: self.kind,
            payload,
        }))
    }
}
