/**
 * Zero-gRPC SIPC v1 multiplexed stream & IPC runtime for Node.js.
 *
 * Implements the same `Transport` and `ByteCall` contract as native/WASM/Worker
 * hosts so generated `mode=client` stubs work unchanged across FFI, UDS, Named
 * Pipes, 1:1 spawned child processes, TCP, and TLS streams.
 */
import * as cp from 'node:child_process';
import * as crypto from 'node:crypto';
import * as fs from 'node:fs';
import * as net from 'node:net';
import * as path from 'node:path';
import type { Duplex } from 'node:stream';
import {
  RequestClosedError,
  RpcError,
  type ByteCall,
  type CallOptions,
  type Method,
  type Transport,
} from './synurang_runtime.js';

export const ENV_VAR_IPC = 'SYNURANG_IPC';
export const PROTOCOL_VERSION = 1;
export const MAX_FRAME_PAYLOAD = 16 * 1024 * 1024;
export const MAX_HANDSHAKE_PAYLOAD = 64 * 1024;
export const MIN_FRAME_PAYLOAD = 1024;
const HEADER_LEN = 9;
const MAGIC = Buffer.from('SIPC', 'ascii');

const KIND_HELLO = 0x01;
const KIND_HELLO_ACK = 0x02;
const KIND_OPEN = 0x03;
const KIND_MESSAGE = 0x04;
const KIND_HALF_CLOSE = 0x05;
const KIND_CANCEL = 0x06;
const KIND_TERMINAL = 0x07;
const KIND_GOAWAY = 0x08;

const OPEN_FLAG_REQUEST_STREAM = 1 << 0;
const OPEN_FLAG_RESPONSE_STREAM = 1 << 1;
const OPEN_FLAG_HAS_SHAPE = 1 << 2;

const GOAWAY_DRAIN = 0;
const GOAWAY_FORCE = 1;
const NO_TIMEOUT = 0xffffffffffffffffn;
const MAX_SAFE_TIMEOUT_BIGINT = BigInt(Number.MAX_SAFE_INTEGER);

export type IpcMetadata = Array<[string, Uint8Array]>;

export interface IpcCallOptions extends CallOptions {
  metadata?: IpcMetadata;
}

export interface IpcClientOptions {
  helloMetadata?: IpcMetadata;
  handshakeTimeoutMs?: number;
  maxFramePayload?: number;
}

export interface IpcSpawnOptions extends IpcClientOptions {
  cwd?: string;
  env?: NodeJS.ProcessEnv;
}

export interface HandshakeInfo {
  version: number;
  flags: number;
  metadata: IpcMetadata;
}

export interface HandshakeDecision {
  status: number;
  message?: string;
  metadata?: IpcMetadata;
}

export type HandshakeHandler = (info: HandshakeInfo) => HandshakeDecision | Promise<HandshakeDecision>;

export interface IpcServerOptions {
  handshakeTimeoutMs?: number;
  maxFramePayload?: number;
  maxConnections?: number;
  maxConcurrentCalls?: number;
  handshake?: HandshakeHandler;
}

export interface WireFrame {
  callId: number;
  kind: number;
  payload: Buffer;
}

const textEncoder = new TextEncoder();
const textDecoder = new TextDecoder();
const strictUtf8Decoder = new TextDecoder('utf-8', { fatal: true });
const preStreamErrors = new WeakMap<Duplex, Error>();
const streamWriteTails = new WeakMap<Duplex, Promise<void>>();

function normalizeMaxPayload(value: number | undefined): number {
  if (value === undefined) return MAX_FRAME_PAYLOAD;
  if (!Number.isSafeInteger(value)) {
    throw new RangeError(
      `maxFramePayload must be a safe integer between ${MIN_FRAME_PAYLOAD} and ${MAX_FRAME_PAYLOAD}`,
    );
  }
  return Math.min(MAX_FRAME_PAYLOAD, Math.max(MIN_FRAME_PAYLOAD, value));
}

function handshakeMaxPayload(maxPayload: number): number {
  return Math.min(MAX_HANDSHAKE_PAYLOAD, maxPayload);
}

function normalizePositiveLimit(value: number | undefined, defaultVal: number, name: string): number {
  if (value === undefined) return defaultVal;
  if (!Number.isSafeInteger(value) || value < 1) {
    throw new RangeError(`${name} must be a positive safe integer`);
  }
  return value;
}

function normalizeTimeoutMs(value: number | undefined, defaultVal: number, name: string): number {
  if (value === undefined) return defaultVal;
  if (!Number.isSafeInteger(value) || value < 0) {
    throw new RangeError(`${name} must be a nonnegative safe integer`);
  }
  return value;
}

function normalizeErrorCode(code: number): number {
  return code >= 1 && code <= 16 ? code : 2;
}

function decodeUtf8(buf: Uint8Array, label: string): string {
  try {
    return strictUtf8Decoder.decode(buf);
  } catch {
    throw new RpcError(13, `Invalid UTF-8 in ${label}`);
  }
}

function scheduleLongTimeout(ms: number, onExpire: () => void): () => void {
  const MAX_DELAY = 0x7fffffff;
  let cancelled = false;
  let timer: ReturnType<typeof setTimeout> | undefined;
  const deadline = performance.now() + ms;
  const arm = (delay: number) => {
    timer = setTimeout(() => {
      if (cancelled) return;
      const remaining = deadline - performance.now();
      if (remaining <= 0) {
        onExpire();
      } else {
        arm(Math.min(remaining, MAX_DELAY));
      }
    }, Math.min(Math.max(0, delay), MAX_DELAY));
  };
  arm(ms);
  return () => {
    cancelled = true;
    if (timer !== undefined) {
      clearTimeout(timer);
      timer = undefined;
    }
  };
}

/** Encodes a `core.v1.Error` protobuf payload (code=1, message=2, grpc_code=3). */
export function encodeCoreError(grpcCode: number, message: string, appCode = 0): Uint8Array {
  const parts: number[] = [];
  const writeVarint = (v: number) => {
    if (v < 0) {
      let n = BigInt.asUintN(64, BigInt(Math.trunc(v)));
      while (n >= 0x80n) {
        parts.push(Number((n & 0x7fn) | 0x80n));
        n >>= 7n;
      }
      parts.push(Number(n));
      return;
    }
    let n = v >>> 0;
    while (n >= 0x80) {
      parts.push((n & 0x7f) | 0x80);
      n >>>= 7;
    }
    parts.push(n);
  };
  if (appCode !== 0) {
    writeVarint(0x08);
    writeVarint(appCode);
  }
  if (message.length > 0) {
    const bytes = textEncoder.encode(message);
    writeVarint(0x12);
    writeVarint(bytes.length);
    for (const b of bytes) parts.push(b);
  }
  if (grpcCode !== 0) {
    writeVarint(0x18);
    writeVarint(grpcCode);
  }
  return new Uint8Array(parts);
}

/** Decodes `core.v1.Error` into an `RpcError` preserving raw details bytes. */
export function decodeCoreError(code: number, details: Uint8Array): RpcError {
  let message = code === 1 ? 'Call cancelled' : code === 4 ? 'Deadline exceeded' : `RPC failed (${code})`;
  try {
    let pos = 0;
    const readVarint64 = (): bigint => {
      let value = 0n;
      let shift = 0n;
      for (let i = 0; i < 10; i++) {
        if (pos >= details.length) throw new Error('truncated varint');
        const b = details[pos++];
        if (i === 9 && (b >= 0x80 || b > 0x01)) {
          throw new Error('malformed varint');
        }
        value |= BigInt(b & 0x7f) << shift;
        if ((b & 0x80) === 0) return value;
        shift += 7n;
      }
      throw new Error('malformed varint');
    };
    while (pos < details.length) {
      const tag = readVarint64();
      const wire = Number(tag & 7n);
      if (wire === 2) {
        const sizeBig = readVarint64();
        if (sizeBig > BigInt(details.length - pos)) break;
        const size = Number(sizeBig);
        if (tag === 18n) message = textDecoder.decode(details.subarray(pos, pos + size));
        pos += size;
      } else if (wire === 0) {
        readVarint64();
      } else if (wire === 1) {
        if (details.length - pos < 8) break;
        pos += 8;
      } else if (wire === 5) {
        if (details.length - pos < 4) break;
        pos += 4;
      } else {
        break;
      }
    }
  } catch {
    // Keep default message and raw details.
  }
  return new RpcError(code, message, details);
}

function encodeMetadata(meta?: IpcMetadata): Buffer {
  if (!meta || meta.length === 0) return Buffer.alloc(0);
  if (meta.length > 0xffff) throw new RpcError(3, 'Metadata entry count exceeds u16');
  const chunks: Buffer[] = [];
  const countBuf = Buffer.allocUnsafe(2);
  countBuf.writeUInt16BE(meta.length, 0);
  chunks.push(countBuf);
  for (const [key, val] of meta) {
    const kb = Buffer.from(key, 'utf8');
    if (kb.length > 0xffff) throw new RpcError(3, 'Metadata key exceeds u16');
    if (val.byteLength > 0xffffffff) throw new RpcError(3, 'Metadata value exceeds u32');
    const hdrK = Buffer.allocUnsafe(2);
    hdrK.writeUInt16BE(kb.length, 0);
    const hdrV = Buffer.allocUnsafe(4);
    hdrV.writeUInt32BE(val.byteLength, 0);
    chunks.push(hdrK, kb, hdrV, Buffer.from(val.buffer, val.byteOffset, val.byteLength));
  }
  return Buffer.concat(chunks);
}

function decodeMetadata(buf: Buffer, offset: number): IpcMetadata {
  if (offset === buf.length) return [];
  if (buf.length - offset < 2) throw new RpcError(13, 'Truncated metadata count');
  const count = buf.readUInt16BE(offset);
  offset += 2;
  const out: IpcMetadata = [];
  for (let i = 0; i < count; i++) {
    if (buf.length - offset < 2) throw new RpcError(13, 'Truncated metadata key length');
    const klen = buf.readUInt16BE(offset);
    offset += 2;
    if (buf.length - offset < klen + 4) throw new RpcError(13, 'Truncated metadata entry');
    const key = decodeUtf8(buf.subarray(offset, offset + klen), 'metadata key');
    offset += klen;
    const vlen = buf.readUInt32BE(offset);
    offset += 4;
    if (buf.length - offset < vlen) throw new RpcError(13, 'Truncated metadata value');
    const val = new Uint8Array(buf.subarray(offset, offset + vlen));
    offset += vlen;
    out.push([key, val]);
  }
  return out;
}

function encodeFrame(callId: number, kind: number, payload: Uint8Array, maxPayload: number): Buffer {
  if (payload.byteLength > maxPayload) {
    throw new RpcError(8, `IPC frame size ${payload.byteLength} exceeds limit ${maxPayload}`);
  }
  const out = Buffer.allocUnsafe(HEADER_LEN + payload.byteLength);
  out.writeUInt32BE(5 + payload.byteLength, 0);
  out.writeUInt32BE(callId >>> 0, 4);
  out.writeUInt8(kind & 0xff, 8);
  if (payload.byteLength > 0) {
    out.set(payload, HEADER_LEN);
  }
  return out;
}

function copyUnpooled(src: Buffer): Buffer {
  const dst = Buffer.allocUnsafeSlow(src.length);
  src.copy(dst);
  return dst;
}

export class FrameDecoder {
  private static readonly SMALL_CHUNK = 4096;
  private static readonly MIN_STAGING = 4096;
  private static readonly MAX_STAGING = 65536;

  private maxPayload: number;
  private chunks: Buffer[] = [];
  private staging: Buffer | null = null;
  private stagingLen = 0;
  private nextStagingSize = FrameDecoder.MIN_STAGING;
  private buffered = 0;
  private expectedFrameLen: number | null = null;

  constructor(maxPayload: number) {
    this.maxPayload = normalizeMaxPayload(maxPayload);
  }

  get limit(): number {
    return this.maxPayload;
  }

  get bufferedBytes(): number {
    return this.buffered;
  }

  /** @internal */
  _retainedBackingBytes(): number {
    let total = 0;
    const seen = new Set<ArrayBufferLike>();
    for (const c of this.chunks) {
      if (!seen.has(c.buffer)) {
        seen.add(c.buffer);
        total += c.buffer.byteLength;
      }
    }
    if (this.staging && !seen.has(this.staging.buffer)) {
      total += this.staging.buffer.byteLength;
    }
    return total;
  }

  setMaxPayload(maxPayload: number): void {
    this.maxPayload = normalizeMaxPayload(maxPayload);
  }

  private flushStaging(compact: boolean): void {
    if (!this.staging || this.stagingLen === 0) {
      this.staging = null;
      this.stagingLen = 0;
      return;
    }
    const slice = this.staging.subarray(0, this.stagingLen);
    const out = compact && this.stagingLen < this.staging.length / 2 ? copyUnpooled(slice) : slice;
    this.chunks.push(out);
    this.staging = null;
    this.stagingLen = 0;
  }

  pushChunk(chunk: Buffer): void {
    if (chunk.length === 0) return;
    if (chunk.length < FrameDecoder.SMALL_CHUNK) {
      if (!this.staging || this.staging.length - this.stagingLen < chunk.length) {
        if (this.staging) {
          this.flushStaging(false);
        }
        const allocSize = Math.max(this.nextStagingSize, chunk.length);
        this.staging = Buffer.allocUnsafe(allocSize);
        this.stagingLen = 0;
        if (this.nextStagingSize < FrameDecoder.MAX_STAGING) {
          this.nextStagingSize = Math.min(FrameDecoder.MAX_STAGING, this.nextStagingSize * 2);
        }
      }
      chunk.copy(this.staging, this.stagingLen);
      this.stagingLen += chunk.length;
      this.buffered += chunk.length;
      return;
    }
    if (this.stagingLen > 0) {
      this.flushStaging(true);
    }
    this.chunks.push(chunk);
    this.buffered += chunk.length;
  }

  private peekHeader(): Buffer {
    if (this.chunks.length === 1 && this.chunks[0].length >= HEADER_LEN) {
      return this.chunks[0];
    }
    if (this.chunks.length === 0 && this.staging && this.stagingLen >= HEADER_LEN) {
      return this.staging;
    }
    const hdr = Buffer.allocUnsafe(HEADER_LEN);
    let written = 0;
    for (const c of this.chunks) {
      const take = Math.min(c.length, HEADER_LEN - written);
      c.copy(hdr, written, 0, take);
      written += take;
      if (written === HEADER_LEN) return hdr;
    }
    if (this.staging && this.stagingLen > 0 && written < HEADER_LEN) {
      const take = Math.min(this.stagingLen, HEADER_LEN - written);
      this.staging.copy(hdr, written, 0, take);
    }
    return hdr;
  }

  nextFrame(): WireFrame | null {
    if (this.buffered < HEADER_LEN) return null;
    if (this.expectedFrameLen === null) {
      const hdr = this.peekHeader();
      const totalLen = hdr.readUInt32BE(0);
      if (totalLen < 5) throw new RpcError(3, `Invalid IPC frame length ${totalLen}`);
      const payloadLen = totalLen - 5;
      if (payloadLen > this.maxPayload) {
        throw new RpcError(8, `IPC frame payload ${payloadLen} exceeds limit ${this.maxPayload}`);
      }
      this.expectedFrameLen = 4 + totalLen;
    }
    if (this.buffered < this.expectedFrameLen) return null;

    if (this.stagingLen > 0) {
      this.flushStaging(false);
    }
    const buf = this.chunks.length === 1 ? this.chunks[0] : Buffer.concat(this.chunks, this.buffered);
    const frameLen = this.expectedFrameLen;
    this.expectedFrameLen = null;
    const callId = buf.readUInt32BE(4);
    const kind = buf.readUInt8(8);
    const payload = Buffer.from(buf.subarray(HEADER_LEN, frameLen));
    const rest = buf.subarray(frameLen);
    if (rest.length === 0) {
      this.chunks = [];
      this.buffered = 0;
    } else {
      // Compact small remainders into unpooled storage so large backing slabs are never pinned.
      const kept =
        rest.length < buf.length / 2 ||
        (buf.buffer.byteLength > rest.length * 2)
          ? copyUnpooled(rest)
          : rest;
      this.chunks = [kept];
      this.buffered = kept.length;
    }
    return { callId, kind, payload };
  }

  push(chunk: Buffer): WireFrame[] {
    this.pushChunk(chunk);
    const frames: WireFrame[] = [];
    let frame: WireFrame | null;
    while ((frame = this.nextFrame()) !== null) {
      frames.push(frame);
    }
    return frames;
  }
}

function encodeHello(flags: number, metadata?: IpcMetadata): Buffer {
  const head = Buffer.allocUnsafe(8);
  MAGIC.copy(head, 0);
  head.writeUInt16BE(PROTOCOL_VERSION, 4);
  head.writeUInt16BE(flags, 6);
  const meta = encodeMetadata(metadata);
  return meta.length > 0 ? Buffer.concat([head, meta]) : head;
}

function decodeHello(buf: Buffer): HandshakeInfo {
  if (buf.length < 8) throw new RpcError(13, 'Truncated HELLO frame');
  if (!buf.subarray(0, 4).equals(MAGIC)) throw new RpcError(13, 'Invalid SIPC magic');
  return {
    version: buf.readUInt16BE(4),
    flags: buf.readUInt16BE(6),
    metadata: decodeMetadata(buf, 8),
  };
}

function encodeHelloAck(status: number, message: string, metadata?: IpcMetadata): Buffer {
  const msgBuf = Buffer.from(message, 'utf8');
  if (msgBuf.length > 0xffff) throw new RpcError(3, 'HELLO_ACK message exceeds u16');
  let wireStatus = status & 0xff;
  if (status !== 0 && wireStatus === 0) wireStatus = 1;
  const head = Buffer.allocUnsafe(5 + msgBuf.length);
  head.writeUInt16BE(PROTOCOL_VERSION, 0);
  head.writeUInt8(wireStatus, 2);
  head.writeUInt16BE(msgBuf.length, 3);
  msgBuf.copy(head, 5);
  const meta = encodeMetadata(metadata);
  return meta.length > 0 ? Buffer.concat([head, meta]) : head;
}

function decodeHelloAck(buf: Buffer): { version: number; status: number; message: string; metadata: IpcMetadata } {
  if (buf.length < 5) throw new RpcError(13, 'Truncated HELLO_ACK frame');
  const version = buf.readUInt16BE(0);
  const status = buf.readUInt8(2);
  const mlen = buf.readUInt16BE(3);
  if (buf.length < 5 + mlen) throw new RpcError(13, 'Truncated HELLO_ACK message');
  const message = decodeUtf8(buf.subarray(5, 5 + mlen), 'HELLO_ACK message');
  return { version, status, message, metadata: decodeMetadata(buf, 5 + mlen) };
}

function encodeOpen(
  method: Method,
  timeoutMs: number | undefined,
  metadata?: IpcMetadata,
): Buffer {
  const pathBuf = Buffer.from(method.path, 'utf8');
  if (pathBuf.length > 0xffff) throw new RpcError(3, 'Method path exceeds u16');
  let flags = OPEN_FLAG_HAS_SHAPE;
  if (method.requestStream) flags |= OPEN_FLAG_REQUEST_STREAM;
  if (method.responseStream) flags |= OPEN_FLAG_RESPONSE_STREAM;
  const head = Buffer.allocUnsafe(11 + pathBuf.length);
  head.writeUInt8(flags, 0);
  head.writeBigUInt64BE(timeoutMs === undefined ? NO_TIMEOUT : BigInt(Math.ceil(timeoutMs)), 1);
  head.writeUInt16BE(pathBuf.length, 9);
  pathBuf.copy(head, 11);
  const meta = encodeMetadata(metadata);
  return meta.length > 0 ? Buffer.concat([head, meta]) : head;
}

function decodeOpen(buf: Buffer): {
  requestStream: boolean;
  responseStream: boolean;
  hasShape: boolean;
  timeoutMs?: number;
  path: string;
  metadata: IpcMetadata;
} {
  if (buf.length < 11) throw new RpcError(13, 'Truncated OPEN frame');
  const flags = buf.readUInt8(0);
  const rawTimeout = buf.readBigUInt64BE(1);
  const plen = buf.readUInt16BE(9);
  if (buf.length < 11 + plen) throw new RpcError(13, 'Truncated OPEN path');
  const methodPath = decodeUtf8(buf.subarray(11, 11 + plen), 'OPEN path');
  const timeoutMs =
    rawTimeout === NO_TIMEOUT || rawTimeout > MAX_SAFE_TIMEOUT_BIGINT
      ? undefined
      : Number(rawTimeout);
  return {
    requestStream: (flags & OPEN_FLAG_REQUEST_STREAM) !== 0,
    responseStream: (flags & OPEN_FLAG_RESPONSE_STREAM) !== 0,
    hasShape: (flags & OPEN_FLAG_HAS_SHAPE) !== 0,
    timeoutMs,
    path: methodPath,
    metadata: decodeMetadata(buf, 11 + plen),
  };
}

function encodeTerminal(code: number, details: Uint8Array, trailers?: IpcMetadata): Buffer {
  if (details.byteLength > 0xffffffff) throw new RpcError(13, 'Terminal details exceed u32');
  const head = Buffer.allocUnsafe(5 + details.byteLength);
  head.writeUInt8(code & 0xff, 0);
  head.writeUInt32BE(details.byteLength, 1);
  if (details.byteLength > 0) head.set(details, 5);
  const meta = encodeMetadata(trailers);
  return meta.length > 0 ? Buffer.concat([head, meta]) : head;
}

function decodeTerminal(buf: Buffer): { code: number; details: Uint8Array; trailers: IpcMetadata } {
  if (buf.length < 5) throw new RpcError(13, 'Truncated TERMINAL frame');
  const code = buf.readUInt8(0);
  const dlen = buf.readUInt32BE(1);
  if (buf.length < 5 + dlen) throw new RpcError(13, 'Truncated TERMINAL details');
  const details = new Uint8Array(buf.subarray(5, 5 + dlen));
  return { code, details, trailers: decodeMetadata(buf, 5 + dlen) };
}

function encodeGoAway(reason: number, message: string): Buffer {
  const msgBuf = Buffer.from(message, 'utf8');
  if (msgBuf.length > 0xffff) throw new RpcError(3, 'GOAWAY message exceeds u16');
  const out = Buffer.allocUnsafe(3 + msgBuf.length);
  out.writeUInt8(reason & 0xff, 0);
  out.writeUInt16BE(msgBuf.length, 1);
  msgBuf.copy(out, 3);
  return out;
}

function decodeGoAway(buf: Buffer): { reason: number; message: string } {
  if (buf.length < 3) throw new RpcError(13, 'Truncated GOAWAY frame');
  const reason = buf.readUInt8(0);
  const mlen = buf.readUInt16BE(1);
  if (buf.length < 3 + mlen) throw new RpcError(13, 'Truncated GOAWAY message');
  return { reason, message: decodeUtf8(buf.subarray(3, 3 + mlen), 'GOAWAY message') };
}

type ParsedEndpoint =
  | { kind: 'unix'; path: string }
  | { kind: 'pipe'; path: string }
  | { kind: 'tcp'; host: string; port: number };

function parseEndpoint(raw: string): ParsedEndpoint {
  const trimmed = raw.trim();
  if (!trimmed) throw new RpcError(3, 'IPC endpoint must not be empty');
  if (trimmed.startsWith('unix://')) {
    const p = trimmed.slice('unix://'.length);
    if (!p) throw new RpcError(3, 'unix:// endpoint path is empty');
    return { kind: 'unix', path: p };
  }
  if (
    trimmed.startsWith('pipe://') ||
    trimmed.startsWith('pipe:') ||
    trimmed.startsWith('\\\\.\\pipe\\')
  ) {
    if (process.platform !== 'win32') {
      throw new RpcError(12, `Named pipe IPC is only supported on Windows: ${trimmed}`);
    }
    if (trimmed.startsWith('pipe://')) {
      const p = trimmed.slice('pipe://'.length);
      if (!p) throw new RpcError(3, 'pipe:// endpoint name is empty');
      return { kind: 'pipe', path: p.startsWith('\\\\') ? p : `\\\\.\\pipe\\${p}` };
    }
    if (trimmed.startsWith('pipe:')) {
      const p = trimmed.slice('pipe:'.length);
      if (!p) throw new RpcError(3, 'pipe: endpoint name is empty');
      return { kind: 'pipe', path: p.startsWith('\\\\') ? p : `\\\\.\\pipe\\${p}` };
    }
    return { kind: 'pipe', path: trimmed };
  }
  if (trimmed.startsWith('tcp://')) {
    const addr = trimmed.slice('tcp://'.length);
    let host: string;
    let portStr: string;
    if (addr.startsWith('[')) {
      const closeIdx = addr.indexOf(']');
      if (closeIdx <= 1 || addr[closeIdx + 1] !== ':') {
        throw new RpcError(3, `Invalid IPv6 tcp:// endpoint: ${trimmed}`);
      }
      host = addr.slice(1, closeIdx);
      portStr = addr.slice(closeIdx + 2);
    } else {
      const idx = addr.lastIndexOf(':');
      if (idx <= 0) throw new RpcError(3, `Invalid tcp:// endpoint: ${trimmed}`);
      host = addr.slice(0, idx);
      portStr = addr.slice(idx + 1);
    }
    if (!/^\d+$/.test(portStr)) {
      throw new RpcError(3, `Invalid TCP port in ${trimmed}`);
    }
    const port = Number(portStr);
    if (!Number.isInteger(port) || port < 0 || port > 65535) {
      throw new RpcError(3, `Invalid TCP port in ${trimmed}`);
    }
    return { kind: 'tcp', host, port };
  }
  if (trimmed.includes('://')) {
    throw new RpcError(3, `Unsupported IPC endpoint scheme: ${trimmed}`);
  }
  return { kind: 'unix', path: trimmed };
}

function dialEndpoint(raw: string): Promise<net.Socket> {
  const ep = parseEndpoint(raw);
  return new Promise((resolve, reject) => {
    const sock =
      ep.kind === 'tcp'
        ? net.createConnection({ host: ep.host, port: ep.port })
        : net.createConnection({ path: ep.path });
    let connected = false;
    // Persistent error listener so post-connect errors before fromStream never crash Node.
    sock.on('error', (err: Error) => {
      if (!connected) {
        sock.destroy();
        reject(new RpcError(14, `IPC connect ${raw}: ${err.message}`));
      } else {
        preStreamErrors.set(sock, err);
      }
    });
    sock.once('connect', () => {
      connected = true;
      if (ep.kind === 'tcp') sock.setNoDelay(true);
      resolve(sock);
    });
  });
}

function writeRawOnce(stream: Duplex, data: Buffer): Promise<void> {
  if (stream.destroyed || stream.writableEnded || !stream.writable) {
    return Promise.reject(new RpcError(14, 'IPC stream closed'));
  }
  return new Promise((resolve, reject) => {
    let settled = false;
    let writeDone = false;
    let drained = false;

    const cleanup = () => {
      stream.off('drain', onDrain);
      stream.off('close', onClose);
      stream.off('error', onError);
    };
    const fail = (err: RpcError) => {
      if (settled) return;
      settled = true;
      cleanup();
      reject(err);
    };
    const ok = () => {
      if (settled) return;
      settled = true;
      cleanup();
      resolve();
    };
    const onError = (err: Error) => fail(new RpcError(14, `IPC write: ${err.message}`));
    const onClose = () => fail(new RpcError(14, 'IPC stream closed'));
    const onDrain = () => {
      drained = true;
      if (writeDone) ok();
    };

    stream.once('close', onClose);
    stream.once('error', onError);

    let canContinue: boolean;
    try {
      canContinue = stream.write(data, err => {
        if (err) {
          fail(new RpcError(14, `IPC write: ${err.message}`));
        } else {
          writeDone = true;
          if (drained) ok();
        }
      });
    } catch (err) {
      fail(new RpcError(14, `IPC write: ${err instanceof Error ? err.message : String(err)}`));
      return;
    }

    if (canContinue) {
      drained = true;
      if (writeDone) ok();
    } else if (!settled) {
      stream.once('drain', onDrain);
    }
  });
}

function writeRaw(stream: Duplex, data: Buffer): Promise<void> {
  const prev = streamWriteTails.get(stream) ?? Promise.resolve();
  const next = prev.then(() => writeRawOnce(stream, data));
  streamWriteTails.set(stream, next.catch(() => {}));
  return next;
}

async function prepareUnixSocketPath(sockPath: string): Promise<void> {
  const dir = path.dirname(sockPath);
  if (dir && dir !== '.') {
    fs.mkdirSync(dir, { recursive: true, mode: 0o700 });
  }
  let st: fs.Stats;
  try {
    st = fs.lstatSync(sockPath);
  } catch (err) {
    const code = (err as NodeJS.ErrnoException).code;
    if (code === 'ENOENT') return;
    throw new RpcError(13, `Failed to stat ${sockPath}: ${(err as Error).message}`);
  }
  if (!st.isSocket()) {
    throw new RpcError(9, `Refusing to overwrite non-socket path: ${sockPath}`);
  }

  const probeResult = await new Promise<'live' | 'stale' | 'error'>(resolve => {
    let settled = false;
    const probe = net.createConnection({ path: sockPath });
    const done = (res: 'live' | 'stale' | 'error') => {
      if (settled) return;
      settled = true;
      clearTimeout(timer);
      probe.destroy();
      resolve(res);
    };
    const timer = setTimeout(() => done('live'), 200);
    probe.once('connect', () => done('live'));
    probe.on('error', (err: NodeJS.ErrnoException) => {
      if (err.code === 'ECONNREFUSED' || err.code === 'ENOENT') {
        done('stale');
      } else {
        done('error');
      }
    });
  });

  if (probeResult === 'live') {
    throw new RpcError(9, `Unix socket already in use by live server: ${sockPath}`);
  }
  if (probeResult === 'error') {
    throw new RpcError(9, `Refusing to unlink Unix socket: ${sockPath}`);
  }
  try {
    fs.unlinkSync(sockPath);
  } catch (err) {
    if ((err as NodeJS.ErrnoException).code !== 'ENOENT') {
      throw new RpcError(13, `Failed to remove stale socket ${sockPath}: ${(err as Error).message}`);
    }
  }
}

interface CallQueueEvent {
  isTerminal: boolean;
  data?: Uint8Array;
  error?: RpcError;
  trailers?: IpcMetadata;
}

export class IpcCall implements ByteCall {
  private queue: CallQueueEvent[] = [];
  private waiter?: { resolve(ev: CallQueueEvent): void };
  private ended = false;
  private closed = false;
  private halfClosed = false;
  private requestClosed = false;
  private terminalError?: RpcError;
  private _trailers: IpcMetadata = [];
  private reading = false;
  private cancelTimer?: () => void;
  private readonly onAbort?: () => void;

  constructor(
    private readonly client: IpcClient,
    private readonly callId: number,
    private readonly options: IpcCallOptions,
  ) {
    if (options.signal) {
      this.onAbort = () => this.cancel(1);
      options.signal.addEventListener('abort', this.onAbort, { once: true });
    }
    if (options.timeoutMs !== undefined && options.timeoutMs > 0) {
      this.cancelTimer = scheduleLongTimeout(options.timeoutMs, () => this.cancel(4));
    }
  }

  get trailers(): IpcMetadata {
    return this._trailers;
  }

  /** @internal */
  _deliverMessage(data: Uint8Array): void {
    if (this.ended) return;
    this.pushEvent({ isTerminal: false, data });
  }

  /** @internal */
  _deliverTerminal(error: RpcError | undefined, trailers: IpcMetadata): void {
    if (this.requestClosed) return;
    this.requestClosed = true;
    this.detach();
    this.pushEvent({ isTerminal: true, error, trailers });
  }

  private pushEvent(ev: CallQueueEvent): void {
    if (this.waiter) {
      const w = this.waiter;
      this.waiter = undefined;
      w.resolve(ev);
    } else {
      this.queue.push(ev);
    }
  }

  /** @internal */
  _detachLocal(): void {
    this.ended = true;
    this.closed = true;
    this.detach();
  }

  private detach(): void {
    if (this.cancelTimer) {
      this.cancelTimer();
      this.cancelTimer = undefined;
    }
    if (this.onAbort) {
      this.options.signal?.removeEventListener('abort', this.onAbort);
    }
  }

  async send(data: Uint8Array): Promise<void> {
    if (this.terminalError) throw this.terminalError;
    if (this.ended || this.halfClosed || this.requestClosed) throw new RequestClosedError();
    if (this.closed) throw new RpcError(1, 'Call is closed');
    await this.client._writeFrame(this.callId, KIND_MESSAGE, data);
  }

  async halfClose(): Promise<void> {
    if (this.terminalError) throw this.terminalError;
    if (this.closed) throw new RpcError(1, 'Call is closed');
    if (this.halfClosed || this.ended || this.requestClosed) return;
    this.halfClosed = true;
    await this.client._writeFrame(this.callId, KIND_HALF_CLOSE, new Uint8Array(0));
  }

  async recv(): Promise<Uint8Array | null> {
    if (this.reading) throw new RpcError(9, 'Only one receive may be pending per call');
    this.reading = true;
    try {
      if (this.ended) {
        if (this.terminalError) throw this.terminalError;
        return null;
      }
      const ev =
        this.queue.length > 0
          ? this.queue.shift()!
          : await new Promise<CallQueueEvent>(resolve => {
              this.waiter = { resolve };
            });
      if (!ev.isTerminal) {
        return ev.data!;
      }
      this.ended = true;
      this._trailers = ev.trailers ?? [];
      if (!this.terminalError && ev.error) this.terminalError = ev.error;
      if (this.terminalError) throw this.terminalError;
      return null;
    } finally {
      this.reading = false;
    }
  }

  cancel(code = 1): void {
    if (this.ended) return;
    const c = code >= 1 && code <= 16 ? code : 1;
    this.ended = true;
    this.requestClosed = true;
    this.detach();
    this.terminalError = new RpcError(c, c === 4 ? 'Deadline exceeded' : 'Call cancelled');
    this.client._removeCall(this.callId);
    this.pushEvent({ isTerminal: true, error: this.terminalError, trailers: [] });
    void this.client._writeFrame(this.callId, KIND_CANCEL, Uint8Array.of(c)).catch(() => {});
  }

  async close(): Promise<void> {
    if (this.closed) return;
    if (!this.ended) this.cancel(1);
    this.closed = true;
  }
}

interface StreamLifecycleHooks {
  setOnError(fn: (err: Error) => void): void;
  setOnClose(fn: () => void): void;
  isClosed(): boolean;
  getError(): Error | undefined;
}

export class IpcClient implements Transport {
  private nextCallId = 1;
  private calls = new Map<number, IpcCall>();
  private alive = true;
  private draining = false;
  private readonly _helloMetadata: IpcMetadata;

  private constructor(
    private readonly stream: Duplex,
    private readonly maxPayload: number,
    helloMetadata: IpcMetadata,
    decoder: FrameDecoder,
    hooks: StreamLifecycleHooks,
  ) {
    this._helloMetadata = helloMetadata;
    const handleFrame = (f: WireFrame) => {
      if (!this.alive) return;
      if (f.kind === KIND_MESSAGE) {
        this.calls.get(f.callId)?._deliverMessage(new Uint8Array(f.payload));
      } else if (f.kind === KIND_TERMINAL) {
        const call = this.calls.get(f.callId);
        this.calls.delete(f.callId);
        if (call) {
          try {
            const term = decodeTerminal(f.payload);
            const wireCode = term.code === 0 ? 0 : normalizeErrorCode(term.code);
            const err = wireCode === 0 ? undefined : decodeCoreError(wireCode, term.details);
            call._deliverTerminal(err, term.trailers);
          } catch (e) {
            call._deliverTerminal(
              e instanceof RpcError ? e : new RpcError(13, String(e)),
              [],
            );
          }
        }
      } else if (f.kind === KIND_GOAWAY) {
        if (f.callId !== 0) {
          this.failAll(new RpcError(13, 'GOAWAY frame must use call_id 0'));
          stream.destroy();
          return;
        }
        try {
          const ga = decodeGoAway(f.payload);
          this.draining = true;
          if (ga.reason === GOAWAY_FORCE) {
            this.failAll(new RpcError(14, ga.message || 'Server forced shutdown'));
            stream.destroy();
          }
        } catch (e) {
          this.failAll(e instanceof RpcError ? e : new RpcError(13, String(e)));
          stream.destroy();
        }
      }
    };

    hooks.setOnError(err => {
      this.failAll(new RpcError(14, `IPC stream error: ${err.message}`));
    });
    hooks.setOnClose(() => {
      this.failAll(new RpcError(14, 'IPC connection closed'));
    });

    const drainDecoder = () => {
      try {
        let f: WireFrame | null;
        while (this.alive && (f = decoder.nextFrame()) !== null) {
          handleFrame(f);
        }
      } catch (e) {
        this.failAll(e instanceof RpcError ? e : new RpcError(13, String(e)));
        stream.destroy();
      }
    };

    drainDecoder();

    stream.on('data', (chunk: Buffer) => {
      if (!this.alive) return;
      try {
        decoder.pushChunk(Buffer.isBuffer(chunk) ? chunk : Buffer.from(chunk));
        drainDecoder();
      } catch (e) {
        this.failAll(e instanceof RpcError ? e : new RpcError(13, String(e)));
        stream.destroy();
      }
    });
    stream.resume();

    const priorErr = hooks.getError();
    if (priorErr) {
      this.failAll(new RpcError(14, `IPC stream error: ${priorErr.message}`));
    } else if (hooks.isClosed() || stream.destroyed) {
      this.failAll(new RpcError(14, 'IPC connection closed'));
    }
  }

  static async fromStream(stream: Duplex, options: IpcClientOptions = {}): Promise<IpcClient> {
    let streamClosed = stream.destroyed;
    let streamErr: Error | undefined = preStreamErrors.get(stream) ?? stream.errored ?? undefined;
    preStreamErrors.delete(stream);
    let onErrorCb: (err: Error) => void = () => {};
    let onCloseCb: () => void = () => {};

    stream.on('error', (err: Error) => {
      streamErr = streamErr ?? err;
      onErrorCb(err);
    });
    stream.on('close', () => {
      streamClosed = true;
      onCloseCb();
    });

    const hooks: StreamLifecycleHooks = {
      setOnError: fn => {
        onErrorCb = fn;
      },
      setOnClose: fn => {
        onCloseCb = fn;
      },
      isClosed: () => streamClosed,
      getError: () => streamErr,
    };

    try {
      const maxPayload = normalizeMaxPayload(options.maxFramePayload);
      const timeoutMs = normalizeTimeoutMs(options.handshakeTimeoutMs, 5000, 'handshakeTimeoutMs');
      const handshakeMax = handshakeMaxPayload(maxPayload);

      if (streamErr) {
        throw new RpcError(14, `IPC handshake error: ${streamErr.message}`);
      }
      if (streamClosed) {
        throw new RpcError(14, 'IPC stream closed before handshake');
      }

      const decoder = new FrameDecoder(handshakeMax);
      const helloBytes = encodeFrame(
        0,
        KIND_HELLO,
        encodeHello(0, options.helloMetadata),
        handshakeMax,
      );

      const ackFrame = await new Promise<WireFrame>((resolve, reject) => {
        let settled = false;
        const cancelTimer = scheduleLongTimeout(timeoutMs, () => {
          finish(() => reject(new RpcError(4, 'IPC handshake timed out')));
        });
        const cleanup = () => {
          cancelTimer();
          stream.off('data', onData);
          onErrorCb = () => {};
          onCloseCb = () => {};
        };
        const finish = (fn: () => void) => {
          if (settled) return;
          settled = true;
          cleanup();
          fn();
        };
        const onData = (chunk: Buffer) => {
          try {
            decoder.pushChunk(Buffer.isBuffer(chunk) ? chunk : Buffer.from(chunk));
            const first = decoder.nextFrame();
            if (first !== null) {
              stream.pause();
              finish(() => resolve(first));
            }
          } catch (e) {
            finish(() => reject(e instanceof RpcError ? e : new RpcError(13, String(e))));
          }
        };
        onErrorCb = (err: Error) => {
          finish(() => reject(new RpcError(14, `IPC handshake error: ${err.message}`)));
        };
        onCloseCb = () => {
          finish(() => reject(new RpcError(14, 'IPC server closed before HELLO_ACK')));
        };
        stream.on('data', onData);
        if (streamErr) {
          onErrorCb(streamErr);
          return;
        }
        if (streamClosed) {
          onCloseCb();
          return;
        }
        writeRaw(stream, helloBytes).catch(err => finish(() => reject(err)));
      });

      if (ackFrame.callId !== 0 || ackFrame.kind !== KIND_HELLO_ACK) {
        throw new RpcError(13, `Unexpected handshake frame kind ${ackFrame.kind}`);
      }
      const ack = decodeHelloAck(ackFrame.payload);
      if (ack.version !== PROTOCOL_VERSION) {
        throw new RpcError(13, `Unsupported SIPC version ${ack.version}`);
      }
      if (ack.status !== 0) {
        throw new RpcError(7, ack.message || `IPC handshake rejected (status=${ack.status})`);
      }
      decoder.setMaxPayload(maxPayload);
      return new IpcClient(stream, maxPayload, ack.metadata, decoder, hooks);
    } catch (err) {
      onErrorCb = () => {};
      onCloseCb = () => {};
      stream.destroy();
      throw err;
    }
  }

  static async connect(endpoint: string, options: IpcClientOptions = {}): Promise<IpcClient> {
    // Validate options eagerly before opening a socket.
    normalizeMaxPayload(options.maxFramePayload);
    normalizeTimeoutMs(options.handshakeTimeoutMs, 5000, 'handshakeTimeoutMs');
    const sock = await dialEndpoint(endpoint);
    try {
      return await IpcClient.fromStream(sock, options);
    } catch (err) {
      sock.destroy();
      throw err;
    }
  }

  get isAlive(): boolean {
    return this.alive;
  }

  get isDraining(): boolean {
    return this.draining;
  }

  get helloMetadata(): IpcMetadata {
    return this._helloMetadata;
  }

  /** @internal */
  _removeCall(callId: number): void {
    this.calls.delete(callId);
  }

  /** @internal */
  async _writeFrame(callId: number, kind: number, payload: Uint8Array): Promise<void> {
    if (!this.alive) throw new RpcError(14, 'IPC connection closed');
    const frame = encodeFrame(callId, kind, payload, this.maxPayload);
    await writeRaw(this.stream, frame);
  }

  private failAll(err: RpcError): void {
    if (!this.alive) return;
    this.alive = false;
    const active = [...this.calls.values()];
    this.calls.clear();
    for (const call of active) {
      call._deliverTerminal(err, []);
    }
  }

  async open(method: Method, options: IpcCallOptions = {}): Promise<IpcCall> {
    if (!this.alive) throw new RpcError(14, 'IPC connection closed');
    if (this.draining) throw new RpcError(14, 'IPC server is draining');
    if (!method.path.startsWith('/') || method.path.includes('\0')) {
      throw new RpcError(3, "Method path must start with '/'");
    }
    if (options.signal?.aborted) throw new RpcError(1, 'Call cancelled');
    if (
      options.timeoutMs !== undefined &&
      (!Number.isSafeInteger(options.timeoutMs) || options.timeoutMs < 0)
    ) {
      throw new RangeError('timeoutMs must be a nonnegative safe integer');
    }
    if (options.timeoutMs === 0) throw new RpcError(4, 'Deadline exceeded');

    let callId = 0;
    for (let i = 0; i < 65536; i++) {
      const candidate = this.nextCallId++;
      if (this.nextCallId > 0xffffffff) this.nextCallId = 1;
      if (candidate !== 0 && !this.calls.has(candidate)) {
        callId = candidate;
        break;
      }
    }
    if (callId === 0) throw new RpcError(8, 'Exhausted active IPC call IDs');

    const call = new IpcCall(this, callId, options);
    this.calls.set(callId, call);
    try {
      await this._writeFrame(
        callId,
        KIND_OPEN,
        encodeOpen(method, options.timeoutMs, options.metadata),
      );
      return call;
    } catch (err) {
      this.calls.delete(callId);
      call._detachLocal();
      throw err;
    }
  }

  async close(): Promise<void> {
    this.failAll(new RpcError(14, 'IPC client closed'));
    this.stream.destroy();
  }
}

export class IpcProcess {
  private closePromise?: Promise<void>;

  constructor(
    public readonly child: cp.ChildProcess,
    public readonly client: IpcClient,
  ) {}

  close(): Promise<void> {
    return (this.closePromise ??= this.closeImpl());
  }

  private async closeImpl(): Promise<void> {
    await this.client.close();
    if (this.child.exitCode !== null || this.child.signalCode !== null) {
      return;
    }
    const exited = new Promise<void>(resolve => {
      if (this.child.exitCode !== null || this.child.signalCode !== null) {
        resolve();
        return;
      }
      const onDone = () => {
        this.child.off('exit', onDone);
        this.child.off('close', onDone);
        resolve();
      };
      this.child.once('exit', onDone);
      this.child.once('close', onDone);
    });
    try {
      this.child.kill();
    } catch {
      // Child may already have exited.
    }
    let timer: ReturnType<typeof setTimeout> | undefined;
    const timedOut = await Promise.race([
      exited.then(() => false),
      new Promise<boolean>(resolve => {
        timer = setTimeout(() => resolve(true), 3000);
      }),
    ]);
    if (timer !== undefined) clearTimeout(timer);
    if (timedOut && this.child.exitCode === null && this.child.signalCode === null) {
      try {
        this.child.kill('SIGKILL');
      } catch {
        // Ignore.
      }
      await Promise.race([
        exited,
        new Promise<void>(resolve => setTimeout(resolve, 1000)),
      ]);
    }
  }
}

export async function connectIpc(endpoint: string, options?: IpcClientOptions): Promise<IpcClient> {
  return IpcClient.connect(endpoint, options);
}

export async function spawnIpc(
  executable: string,
  args: string[] = [],
  options: IpcSpawnOptions = {},
): Promise<IpcProcess> {
  normalizeMaxPayload(options.maxFramePayload);
  const connectTimeoutMs = normalizeTimeoutMs(options.handshakeTimeoutMs, 5000, 'handshakeTimeoutMs');
  const env = { ...process.env, ...options.env };

  if (process.platform === 'win32') {
    const pipeName = `\\\\.\\pipe\\synurang-ipc-${crypto.randomBytes(12).toString('hex')}`;
    env[ENV_VAR_IPC] = `pipe:${pipeName}`;
    const server = net.createServer();
    await new Promise<void>((resolve, reject) => {
      const onListenErr = (err: Error) => reject(new RpcError(14, `IPC pipe listen error: ${err.message}`));
      server.once('error', onListenErr);
      server.listen(pipeName, () => {
        server.off('error', onListenErr);
        resolve();
      });
    });
    server.on('error', () => {});

    const child = cp.spawn(executable, args, {
      cwd: options.cwd,
      env,
      stdio: ['ignore', 'inherit', 'inherit'],
    });
    child.on('error', () => {});

    let acceptedSock: net.Socket | undefined;
    const accepted = new Promise<net.Socket>((resolve, reject) => {
      let settled = false;
      const cancelTimer = scheduleLongTimeout(connectTimeoutMs, () => {
        finish(() => reject(new RpcError(4, 'Timed out waiting for child IPC pipe connection')));
      });
      const cleanup = () => {
        cancelTimer();
        server.off('connection', onConn);
        server.off('error', onSrvErr);
        child.off('exit', onExit);
        child.off('error', onChildErr);
      };
      const finish = (fn: () => void) => {
        if (settled) return;
        settled = true;
        cleanup();
        fn();
      };
      const onConn = (sock: net.Socket) => {
        sock.on('error', () => {});
        acceptedSock = sock;
        server.close();
        finish(() => resolve(sock));
      };
      const onSrvErr = (err: Error) => finish(() => reject(new RpcError(14, `IPC pipe error: ${err.message}`)));
      const onChildErr = (err: Error) => finish(() => reject(new RpcError(14, `Spawn child failed: ${err.message}`)));
      const onExit = (code: number | null, signal: NodeJS.Signals | null) =>
        finish(() =>
          reject(new RpcError(14, `Child exited before connecting to IPC pipe (code=${code}, signal=${signal})`)),
        );
      server.once('connection', onConn);
      server.once('error', onSrvErr);
      child.once('exit', onExit);
      child.once('error', onChildErr);
    });
    try {
      const sock = await accepted;
      const client = await IpcClient.fromStream(sock, options);
      return new IpcProcess(child, client);
    } catch (err) {
      if (acceptedSock) acceptedSock.destroy();
      server.close();
      if (child.exitCode === null && child.signalCode === null) {
        try {
          child.kill();
        } catch {
          // Ignore.
        }
      }
      throw err;
    }
  }

  // On Unix, Node's extra 'pipe' stdio FD uses a full-duplex AF_UNIX socketpair.
  env[ENV_VAR_IPC] = 'fd:3';
  const child = cp.spawn(executable, args, {
    cwd: options.cwd,
    env,
    stdio: ['ignore', 'inherit', 'inherit', 'pipe'],
  });
  const sock = child.stdio[3] as Duplex | null;
  let spawnError: Error | undefined;
  let onSpawnFail: ((err: RpcError) => void) | undefined;

  child.on('error', (err: Error) => {
    spawnError = err;
    if (sock && !sock.destroyed) sock.destroy(err);
    onSpawnFail?.(new RpcError(14, `Spawn child failed: ${err.message}`));
  });
  const onEarlyExit = (code: number | null, signal: NodeJS.Signals | null) => {
    onSpawnFail?.(
      new RpcError(14, `Child exited before completing IPC handshake (code=${code}, signal=${signal})`),
    );
  };
  child.once('exit', onEarlyExit);

  if (!sock) {
    child.off('exit', onEarlyExit);
    if (child.exitCode === null && child.signalCode === null) {
      try {
        child.kill();
      } catch {
        // Ignore.
      }
    }
    throw new RpcError(14, 'Failed to create child IPC socketpair');
  }
  sock.on('error', () => {});

  const failPromise = new Promise<never>((_, reject) => {
    if (spawnError) {
      reject(new RpcError(14, `Spawn child failed: ${spawnError.message}`));
      return;
    }
    if (child.exitCode !== null || child.signalCode !== null) {
      reject(
        new RpcError(
          14,
          `Child exited before completing IPC handshake (code=${child.exitCode}, signal=${child.signalCode})`,
        ),
      );
      return;
    }
    onSpawnFail = reject;
  });
  failPromise.catch(() => {});

  const clientPromise = IpcClient.fromStream(sock, options);
  clientPromise.catch(() => {});

  try {
    const client = await Promise.race([clientPromise, failPromise]);
    onSpawnFail = undefined;
    child.off('exit', onEarlyExit);
    return new IpcProcess(child, client);
  } catch (err) {
    onSpawnFail = undefined;
    child.off('exit', onEarlyExit);
    sock.destroy();
    if (child.exitCode === null && child.signalCode === null) {
      try {
        child.kill();
      } catch {
        // Ignore.
      }
    }
    throw err;
  }
}

// =============================================================================
// Server
// =============================================================================

export class IpcServerCall {
  private inputQueue: Array<Uint8Array | null> = [];
  private inputWaiter?: { resolve(v: Uint8Array | null): void; reject(err: RpcError): void };
  private halfClosed = false;
  private cancelledError?: RpcError;
  private cancelListeners = new Set<(err: RpcError) => void>();
  private readonly _trailers: IpcMetadata = [];
  private sentCount = 0;
  private recvCount = 0;
  private reading = false;
  private finished = false;
  private cancelTimer?: () => void;

  constructor(
    public readonly path: string,
    public readonly requestStream: boolean,
    public readonly responseStream: boolean,
    public readonly metadata: IpcMetadata,
    timeoutMs: number | undefined,
    private readonly sendMsg: (data: Uint8Array) => Promise<void>,
  ) {
    if (timeoutMs !== undefined && timeoutMs > 0) {
      this.cancelTimer = scheduleLongTimeout(timeoutMs, () => this._cancel(4));
    }
  }

  get isCancelled(): boolean {
    return this.cancelledError !== undefined;
  }

  /** @internal */
  _cancelledError(): RpcError | undefined {
    return this.cancelledError;
  }

  get trailers(): IpcMetadata {
    return this._trailers;
  }

  metadataValue(key: string): Uint8Array | undefined {
    return this.metadata.find(([k]) => k === key)?.[1];
  }

  setTrailer(key: string, value: Uint8Array): void {
    this._trailers.push([key, value.slice()]);
  }

  onCancelled(fn: (err: RpcError) => void): () => void {
    if (this.cancelledError) {
      fn(this.cancelledError);
      return () => {};
    }
    this.cancelListeners.add(fn);
    return () => this.cancelListeners.delete(fn);
  }

  cancelled(): Promise<RpcError> {
    if (this.cancelledError) return Promise.resolve(this.cancelledError);
    return new Promise(resolve => {
      this.cancelListeners.add(resolve);
    });
  }

  /** @internal */
  _pushInput(data: Uint8Array): void {
    if (this.finished || this.halfClosed || this.cancelledError) return;
    if (!this.requestStream && this.recvCount > 0) {
      this._cancel(3, 'RPC accepts exactly one request');
      return;
    }
    this.recvCount++;
    if (this.inputWaiter) {
      const w = this.inputWaiter;
      this.inputWaiter = undefined;
      w.resolve(data);
    } else {
      this.inputQueue.push(data);
    }
  }

  /** @internal */
  _halfClose(): void {
    if (this.finished || this.halfClosed || this.cancelledError) return;
    if (!this.requestStream && this.recvCount !== 1) {
      this._cancel(3, 'RPC requires one request');
      return;
    }
    this.halfClosed = true;
    if (this.inputWaiter) {
      const w = this.inputWaiter;
      this.inputWaiter = undefined;
      w.resolve(null);
    } else {
      this.inputQueue.push(null);
    }
  }

  /** @internal */
  _cancel(code: number, message?: string): void {
    if (this.finished || this.cancelledError) return;
    const c = code >= 1 && code <= 16 ? code : 1;
    const msg = message ?? (c === 4 ? 'Deadline exceeded' : 'Call cancelled');
    this.cancelledError = new RpcError(c, msg, encodeCoreError(c, msg));
    this._cleanupTimer();
    if (this.inputWaiter) {
      const w = this.inputWaiter;
      this.inputWaiter = undefined;
      w.reject(this.cancelledError);
    }
    for (const fn of this.cancelListeners) fn(this.cancelledError);
    this.cancelListeners.clear();
  }

  /** @internal */
  _markFinished(): void {
    this.finished = true;
    this._cleanupTimer();
  }

  /** @internal */
  _sentCount(): number {
    return this.sentCount;
  }

  private _cleanupTimer(): void {
    if (this.cancelTimer) {
      this.cancelTimer();
      this.cancelTimer = undefined;
    }
  }

  async recv(): Promise<Uint8Array | null> {
    if (this.reading) throw new RpcError(9, 'Only one receive may be pending per call');
    this.reading = true;
    try {
      if (this.cancelledError) throw this.cancelledError;
      if (this.inputQueue.length > 0) return this.inputQueue.shift()!;
      if (this.halfClosed) return null;
      return await new Promise<Uint8Array | null>((resolve, reject) => {
        this.inputWaiter = { resolve, reject };
      });
    } finally {
      this.reading = false;
    }
  }

  async recvOne(): Promise<Uint8Array> {
    const item = await this.recv();
    if (item === null) throw new RpcError(3, 'RPC requires one request');
    return item;
  }

  async send(data: Uint8Array): Promise<void> {
    if (this.cancelledError) throw this.cancelledError;
    if (this.finished) throw new RpcError(9, 'RPC call has already finished');
    this.sentCount++;
    if (!this.responseStream && this.sentCount > 1) {
      throw new RpcError(13, 'RPC produced more than one response');
    }
    await this.sendMsg(data);
  }
}

export type IpcServerHandler = (call: IpcServerCall) => Promise<void>;

interface RegisteredMethod {
  requestStream: boolean;
  responseStream: boolean;
  handler: IpcServerHandler;
}

interface ActiveServerConn {
  drain(force: boolean): Promise<void>;
  done: Promise<void>;
}

export class IpcServer {
  private methods = new Map<string, RegisteredMethod>();
  private servers = new Set<net.Server>();
  private unixSockets = new Set<string>();
  private preHandshakeStreams = new Set<Duplex>();
  private conns = new Set<ActiveServerConn>();
  private draining = false;
  private forced = false;
  private gracefulStopPromise?: Promise<void>;
  private stopPromise?: Promise<void>;
  private readonly maxPayload: number;
  private readonly handshakeTimeoutMs: number;
  private readonly maxConnections: number;
  private readonly maxConcurrentCalls: number;
  private readonly handshake?: HandshakeHandler;

  constructor(options: IpcServerOptions = {}) {
    this.maxPayload = normalizeMaxPayload(options.maxFramePayload);
    this.handshakeTimeoutMs = normalizeTimeoutMs(options.handshakeTimeoutMs, 5000, 'handshakeTimeoutMs');
    this.maxConnections = normalizePositiveLimit(options.maxConnections, 1024, 'maxConnections');
    this.maxConcurrentCalls = normalizePositiveLimit(options.maxConcurrentCalls, 1024, 'maxConcurrentCalls');
    this.handshake = options.handshake;
  }

  register(
    methodPath: string,
    requestStream: boolean,
    responseStream: boolean,
    handler: IpcServerHandler,
  ): this {
    if (!methodPath.startsWith('/')) {
      throw new RpcError(3, "Method path must start with '/'");
    }
    if (this.methods.has(methodPath)) {
      throw new RpcError(3, `Duplicate method registration: ${methodPath}`);
    }
    this.methods.set(methodPath, { requestStream, responseStream, handler });
    return this;
  }

  async listen(endpoint: string): Promise<string> {
    if (this.draining || this.forced) {
      throw new RpcError(9, 'IPC server is already stopping or stopped');
    }
    const ep = parseEndpoint(endpoint);
    if (ep.kind === 'unix') {
      await prepareUnixSocketPath(ep.path);
      if (this.draining || this.forced) {
        throw new RpcError(9, 'IPC server is already stopping or stopped');
      }
    }
    const server = net.createServer(sock => {
      sock.on('error', () => {});
      if (
        this.draining ||
        this.forced ||
        this.preHandshakeStreams.size + this.conns.size >= this.maxConnections
      ) {
        sock.destroy();
        return;
      }
      if (ep.kind === 'tcp') sock.setNoDelay(true);
      this.serveStream(sock).catch(() => {
        sock.destroy();
      });
    });
    await new Promise<void>((resolve, reject) => {
      const onListenErr = (err: Error) => {
        reject(new RpcError(14, `IPC listen ${endpoint}: ${err.message}`));
      };
      server.once('error', onListenErr);
      const onListening = () => {
        server.off('error', onListenErr);
        resolve();
      };
      if (ep.kind === 'tcp') {
        server.listen(ep.port, ep.host, onListening);
      } else {
        server.listen(ep.path, onListening);
      }
    });
    server.on('error', () => {});

    if (this.draining || this.forced) {
      await new Promise<void>(r => server.close(() => r()));
      if (ep.kind === 'unix') {
        try {
          if (fs.lstatSync(ep.path).isSocket()) fs.unlinkSync(ep.path);
        } catch {
          // ignore
        }
      }
      throw new RpcError(9, 'IPC server is already stopping or stopped');
    }

    if (ep.kind === 'unix') {
      try {
        fs.chmodSync(ep.path, 0o600);
      } catch (err) {
        await new Promise<void>(r => server.close(() => r()));
        try {
          if (fs.lstatSync(ep.path).isSocket()) fs.unlinkSync(ep.path);
        } catch {
          // ignore
        }
        throw new RpcError(13, `chmod(${ep.path}) failed: ${(err as Error).message}`);
      }
      this.servers.add(server);
      this.unixSockets.add(ep.path);
      return `unix://${ep.path}`;
    }
    this.servers.add(server);
    if (ep.kind === 'pipe') {
      return `pipe://${ep.path}`;
    }
    const addr = server.address() as net.AddressInfo;
    const host = addr.family === 'IPv6' ? `[${addr.address}]` : addr.address;
    return `tcp://${host}:${addr.port}`;
  }

  async serveChild(): Promise<void> {
    const raw = (process.env[ENV_VAR_IPC] ?? '').trim();
    if (!raw) throw new RpcError(9, `${ENV_VAR_IPC} environment variable not set`);
    if (raw.startsWith('fd:') || /^\d+$/.test(raw)) {
      if (process.platform === 'win32') {
        throw new RpcError(12, 'Raw FD IPC is not supported on Windows');
      }
      const fdStr = raw.startsWith('fd:') ? raw.slice(3) : raw;
      if (!/^\d+$/.test(fdStr)) {
        throw new RpcError(3, `Invalid ${ENV_VAR_IPC} file descriptor: ${raw}`);
      }
      const fd = Number(fdStr);
      if (!Number.isSafeInteger(fd) || fd < 0) {
        throw new RpcError(3, `Invalid ${ENV_VAR_IPC} file descriptor: ${raw}`);
      }
      const sock = new net.Socket({ fd, readable: true, writable: true });
      sock.on('error', () => {});
      await this.serveStream(sock);
      return;
    }
    const sock = await dialEndpoint(raw);
    await this.serveStream(sock);
  }

  async serveStream(stream: Duplex): Promise<void> {
    let streamClosed = stream.destroyed;
    let streamErrored = preStreamErrors.has(stream) || stream.errored != null;
    preStreamErrors.delete(stream);
    let onStreamError: (err: Error) => void = () => {};
    let onStreamClose: () => void = () => {};

    stream.on('error', (err: Error) => {
      streamErrored = true;
      onStreamError(err);
    });
    stream.on('close', () => {
      streamClosed = true;
      onStreamClose();
    });

    if (
      this.forced ||
      this.draining ||
      this.preHandshakeStreams.size + this.conns.size >= this.maxConnections
    ) {
      stream.destroy();
      return;
    }

    this.preHandshakeStreams.add(stream);
    const handshakeMax = handshakeMaxPayload(this.maxPayload);
    const decoder = new FrameDecoder(handshakeMax);
    const sendWithLimit = (callId: number, kind: number, payload: Uint8Array, limit: number) =>
      writeRaw(stream, encodeFrame(callId, kind, payload, limit));
    const send = (callId: number, kind: number, payload: Uint8Array) =>
      sendWithLimit(callId, kind, payload, this.maxPayload);

    let handshakePromoted = false;
    try {
      // Handshake
      let helloFrame: WireFrame;
      try {
        helloFrame = await new Promise<WireFrame>((resolve, reject) => {
          let settled = false;
          const cancelTimer = scheduleLongTimeout(this.handshakeTimeoutMs, () => {
            finish(() => reject(new RpcError(4, 'Client HELLO timed out')));
          });
          const cleanup = () => {
            cancelTimer();
            stream.off('data', onData);
            onStreamError = () => {};
            onStreamClose = () => {};
          };
          const finish = (fn: () => void) => {
            if (settled) return;
            settled = true;
            cleanup();
            fn();
          };
          const onData = (chunk: Buffer) => {
            try {
              decoder.pushChunk(Buffer.isBuffer(chunk) ? chunk : Buffer.from(chunk));
              const first = decoder.nextFrame();
              if (first !== null) {
                stream.pause();
                finish(() => resolve(first));
              }
            } catch (e) {
              finish(() => reject(e));
            }
          };
          onStreamError = (err: Error) => finish(() => reject(err));
          onStreamClose = () => finish(() => reject(new RpcError(14, 'Client closed before HELLO')));
          stream.on('data', onData);
          if (streamErrored) {
            finish(() => reject(new RpcError(14, 'Stream errored before HELLO')));
          } else if (streamClosed) {
            finish(() => reject(new RpcError(14, 'Client closed before HELLO')));
          }
        });
      } catch {
        stream.destroy();
        return;
      }

      if (helloFrame.callId !== 0 || helloFrame.kind !== KIND_HELLO) {
        stream.destroy();
        return;
      }
      let hello: HandshakeInfo;
      try {
        hello = decodeHello(helloFrame.payload);
      } catch {
        stream.destroy();
        return;
      }

      let decision: HandshakeDecision;
      if (hello.version !== PROTOCOL_VERSION) {
        decision = { status: 1, message: `Unsupported SIPC version ${hello.version}` };
      } else if (this.handshake) {
        try {
          decision = await this.handshake(hello);
        } catch (err) {
          const msg = err instanceof Error ? err.message : String(err);
          decision = { status: 1, message: msg || 'Handshake failed' };
        }
      } else {
        decision = { status: 0 };
      }

      if (streamClosed || streamErrored || stream.destroyed || this.forced) {
        stream.destroy();
        return;
      }

      try {
        await sendWithLimit(
          0,
          KIND_HELLO_ACK,
          encodeHelloAck(decision.status, decision.message ?? '', decision.metadata),
          handshakeMax,
        );
      } catch {
        stream.destroy();
        return;
      }
      if (decision.status !== 0) {
        stream.end(() => stream.destroy());
        return;
      }

      this.preHandshakeStreams.delete(stream);
      handshakePromoted = true;
      decoder.setMaxPayload(this.maxPayload);

      const activeCalls = new Map<number, IpcServerCall>();
      const runningTasks = new Set<Promise<void>>();
      let connDraining = false;
      let resolveDone!: () => void;
      const done = new Promise<void>(r => {
        resolveDone = r;
      });

      const handle: ActiveServerConn = {
        done,
        drain: async (force: boolean) => {
          const already = connDraining;
          connDraining = true;
          if (!already || force) {
            const reason = force ? GOAWAY_FORCE : GOAWAY_DRAIN;
            const sendPromise = send(0, KIND_GOAWAY, encodeGoAway(reason, 'server shutting down')).catch(() => {});
            if (force) {
              await Promise.race([
                sendPromise,
                new Promise<void>(r => setTimeout(r, 100)),
              ]);
            } else {
              await sendPromise;
            }
          }
          if (force) {
            for (const c of activeCalls.values()) c._cancel(14, 'Server forced shutdown');
            activeCalls.clear();
            stream.destroy();
          } else if (activeCalls.size === 0) {
            stream.end(() => stream.destroy());
          }
        },
      };
      this.conns.add(handle);

      try {
        if (this.forced) {
          await handle.drain(true);
          return;
        }
        if (this.draining) {
          await handle.drain(false);
        }

        const finishTerminal = async (
          callId: number,
          code: number,
          details: Uint8Array,
          trailers: IpcMetadata,
        ) => {
          const wireCode = code === 0 ? 0 : normalizeErrorCode(code);
          try {
            const frame = encodeFrame(
              callId,
              KIND_TERMINAL,
              encodeTerminal(wireCode, details, trailers),
              this.maxPayload,
            );
            await writeRaw(stream, frame);
          } catch (err) {
            if (err instanceof RpcError && err.code === 8) {
              try {
                const fallback = encodeFrame(
                  callId,
                  KIND_TERMINAL,
                  encodeTerminal(8, encodeCoreError(8, 'Terminal frame exceeds max payload'), []),
                  this.maxPayload,
                );
                await writeRaw(stream, fallback);
              } catch {
                // Stream closed or unrecoverable.
              }
            }
          }
        };

        const onFrame = (f: WireFrame) => {
          if (f.kind === KIND_OPEN) {
            const callId = f.callId;
            if (callId === 0) return;
            if (activeCalls.has(callId)) {
              void finishTerminal(callId, 3, encodeCoreError(3, 'Duplicate call_id'), []);
              return;
            }
            if (connDraining || this.draining) {
              const d = encodeCoreError(14, 'Server is draining');
              void finishTerminal(callId, 14, d, []);
              return;
            }
            if (activeCalls.size >= this.maxConcurrentCalls) {
              void finishTerminal(callId, 8, encodeCoreError(8, 'Too many concurrent calls'), []);
              return;
            }
            let open;
            try {
              open = decodeOpen(f.payload);
            } catch (e) {
              const msg = e instanceof Error ? e.message : String(e);
              void finishTerminal(callId, 3, encodeCoreError(3, msg), []);
              return;
            }
            const reg = this.methods.get(open.path);
            if (!reg) {
              void finishTerminal(callId, 12, encodeCoreError(12, 'Unknown RPC method'), []);
              return;
            }
            if (
              open.hasShape &&
              (reg.requestStream !== open.requestStream || reg.responseStream !== open.responseStream)
            ) {
              void finishTerminal(
                callId,
                3,
                encodeCoreError(3, 'RPC cardinality does not match the service'),
                [],
              );
              return;
            }
            if (open.timeoutMs === 0) {
              void finishTerminal(callId, 4, encodeCoreError(4, 'Deadline exceeded'), []);
              return;
            }

            const call = new IpcServerCall(
              open.path,
              reg.requestStream,
              reg.responseStream,
              open.metadata,
              open.timeoutMs,
              data => send(callId, KIND_MESSAGE, data),
            );
            activeCalls.set(callId, call);

            const task = (async () => {
              let code = 0;
              let details: Uint8Array = new Uint8Array(0);
              try {
                await reg.handler(call);
                const cancelledErr = call._cancelledError();
                if (cancelledErr) {
                  code = cancelledErr.code >= 1 && cancelledErr.code <= 16 ? cancelledErr.code : 1;
                  details =
                    cancelledErr.details.length > 0
                      ? cancelledErr.details
                      : encodeCoreError(code, cancelledErr.message);
                } else if (!reg.responseStream && call._sentCount() !== 1) {
                  code = 13;
                  details = encodeCoreError(13, 'RPC completed without a response');
                }
              } catch (err) {
                if (err instanceof RpcError) {
                  code = normalizeErrorCode(err.code);
                  details = err.details.length > 0 ? err.details : encodeCoreError(code, err.message);
                } else {
                  const msg = err instanceof Error ? err.message : String(err);
                  code = 13;
                  details = encodeCoreError(13, msg);
                }
              } finally {
                call._markFinished();
                if (activeCalls.get(callId) === call) {
                  activeCalls.delete(callId);
                }
                await finishTerminal(callId, code, details, call.trailers);
                if (connDraining && activeCalls.size === 0) {
                  stream.end(() => stream.destroy());
                }
              }
            })();
            runningTasks.add(task);
            void task.finally(() => runningTasks.delete(task));
          } else if (f.kind === KIND_MESSAGE) {
            activeCalls.get(f.callId)?._pushInput(new Uint8Array(f.payload));
          } else if (f.kind === KIND_HALF_CLOSE) {
            activeCalls.get(f.callId)?._halfClose();
          } else if (f.kind === KIND_CANCEL) {
            const code = f.payload.length > 0 ? f.payload.readUInt8(0) : 1;
            activeCalls.get(f.callId)?._cancel(code);
          }
        };

        try {
          let f: WireFrame | null;
          while (!streamClosed && !streamErrored && !stream.destroyed && (f = decoder.nextFrame()) !== null) {
            onFrame(f);
          }
        } catch {
          stream.destroy();
        }

        if (!streamClosed && !streamErrored && !stream.destroyed && !stream.readableEnded) {
          await new Promise<void>(resolve => {
            let resolved = false;
            const finishWait = () => {
              if (resolved) return;
              resolved = true;
              stream.off('data', onData);
              stream.off('end', onEnd);
              onStreamClose = () => {};
              onStreamError = () => {};
              resolve();
            };
            const onEnd = () => {
              finishWait();
            };
            const onData = (chunk: Buffer) => {
              try {
                decoder.pushChunk(Buffer.isBuffer(chunk) ? chunk : Buffer.from(chunk));
                let f: WireFrame | null;
                while ((f = decoder.nextFrame()) !== null) {
                  onFrame(f);
                }
              } catch {
                stream.destroy();
                finishWait();
              }
            };
            onStreamClose = finishWait;
            onStreamError = finishWait;
            stream.on('data', onData);
            stream.once('end', onEnd);
            stream.resume();
            if (streamClosed || streamErrored || stream.destroyed || stream.readableEnded) {
              finishWait();
            }
          });
        }

        const hadActive = activeCalls.size > 0 || runningTasks.size > 0;
        for (const c of activeCalls.values()) c._cancel(1, 'Client disconnected');
        activeCalls.clear();
        if (hadActive && !stream.destroyed) {
          // Peer half-closed or disconnected with active calls: destroy stream BEFORE
          // awaiting runningTasks so any handler blocked in writeRaw() unblocks immediately.
          stream.destroy();
        }
        await Promise.allSettled([...runningTasks]);
      } finally {
        this.conns.delete(handle);
        resolveDone();
      }
    } finally {
      if (!handshakePromoted) {
        this.preHandshakeStreams.delete(stream);
      }
    }
  }

  gracefulStop(timeoutMs?: number): Promise<void> {
    if (timeoutMs !== undefined) {
      normalizeTimeoutMs(timeoutMs, 0, 'timeoutMs');
    }
    return (this.gracefulStopPromise ??= this.gracefulStopImpl(timeoutMs));
  }

  private async gracefulStopImpl(timeoutMs?: number): Promise<void> {
    this.draining = true;
    const listenersClosed = this.beginCloseListeners();
    this.destroyPreHandshakeStreams();
    await Promise.all([...this.conns].map(c => c.drain(false)));
    const allDone = Promise.all([...this.conns].map(c => c.done));
    if (timeoutMs !== undefined) {
      let cancelTimer: (() => void) | undefined;
      const timedOut = await Promise.race([
        allDone.then(() => false),
        new Promise<boolean>(resolve => {
          cancelTimer = scheduleLongTimeout(timeoutMs, () => resolve(true));
        }),
      ]);
      cancelTimer?.();
      if (timedOut) {
        await this.stop();
        await listenersClosed;
        return;
      }
    } else {
      await allDone;
    }
    await listenersClosed;
    this.unlinkUnixSockets();
  }

  stop(): Promise<void> {
    return (this.stopPromise ??= this.stopImpl());
  }

  private async stopImpl(): Promise<void> {
    this.draining = true;
    this.forced = true;
    const listenersClosed = this.beginCloseListeners();
    this.destroyPreHandshakeStreams();
    await Promise.all([...this.conns].map(c => c.drain(true)));
    await Promise.all([...this.conns].map(c => c.done));
    await listenersClosed;
    this.unlinkUnixSockets();
  }

  private destroyPreHandshakeStreams(): void {
    const streams = [...this.preHandshakeStreams];
    this.preHandshakeStreams.clear();
    for (const s of streams) {
      s.destroy();
    }
  }

  private beginCloseListeners(): Promise<void[]> {
    const servers = [...this.servers];
    this.servers.clear();
    return Promise.all(
      servers.map(
        s =>
          new Promise<void>(resolve => {
            s.close(() => resolve());
          }),
      ),
    );
  }

  private unlinkUnixSockets(): void {
    for (const p of this.unixSockets) {
      try {
        if (fs.lstatSync(p).isSocket()) fs.unlinkSync(p);
      } catch {
        // ignore
      }
    }
    this.unixSockets.clear();
  }
}
