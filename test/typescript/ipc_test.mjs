import assert from 'node:assert/strict';
import * as fs from 'node:fs';
import * as net from 'node:net';
import * as os from 'node:os';
import * as path from 'node:path';
import { fileURLToPath } from 'node:url';
import {
  Host,
  RpcError,
  unary,
  serverStream,
  clientStream,
  duplex,
} from '../../typescript/dist/synurang_runtime.js';
import {
  FrameDecoder,
  IpcClient,
  IpcServer,
  MAX_FRAME_PAYLOAD,
  MAX_HANDSHAKE_PAYLOAD,
  connectIpc,
  decodeCoreError,
  encodeCoreError,
  spawnIpc,
} from '../../typescript/dist/synurang_ipc.js';

const __filename = fileURLToPath(import.meta.url);

function encVal(v) {
  if (v === 0) return new Uint8Array(0);
  const out = [0x08];
  let n = v >>> 0;
  while (n >= 0x80) {
    out.push((n & 0x7f) | 0x80);
    n >>>= 7;
  }
  out.push(n);
  return new Uint8Array(out);
}

function decVal(bytes) {
  if (bytes.length === 0) return 0;
  assert.equal(bytes[0], 0x08);
  let val = 0;
  let shift = 0;
  for (let i = 1; i < bytes.length; i++) {
    val |= (bytes[i] & 0x7f) << shift;
    if ((bytes[i] & 0x80) === 0) break;
    shift += 7;
  }
  return val | 0;
}

const valCodec = { encode: encVal, decode: decVal };
const M = {
  unary: { path: '/synurang.test.Calls/Unary', requestStream: false, responseStream: false },
  server: { path: '/synurang.test.Calls/Server', requestStream: false, responseStream: true },
  client: { path: '/synurang.test.Calls/Client', requestStream: true, responseStream: false },
  bidi: { path: '/synurang.test.Calls/Bidi', requestStream: true, responseStream: true },
  wait: { path: '/synurang.test.Calls/Wait', requestStream: false, responseStream: false },
  fail: { path: '/synurang.test.Calls/Fail', requestStream: false, responseStream: false },
};

function buildServer(options = {}) {
  const srv = new IpcServer(options);
  srv.register(M.unary.path, false, false, async call => {
    const raw = await call.recvOne();
    const v = decVal(raw);
    const tag = call.metadataValue('x-client-tag');
    if (tag) call.setTrailer('x-server-echo', tag);
    if (v === -1) {
      await call.send(encVal(999));
      throw new RpcError(7, 'Error after response', encodeCoreError(7, 'Error after response', 42));
    }
    await call.send(raw);
  });
  srv.register(M.server.path, false, true, async call => {
    const n = decVal(await call.recvOne());
    for (let i = 0; i < n; i++) await call.send(encVal(i));
  });
  srv.register(M.client.path, true, false, async call => {
    let sum = 0;
    for (;;) {
      const raw = await call.recv();
      if (raw === null) break;
      const v = decVal(raw);
      if (v === -2) {
        await call.send(encVal(42));
        return;
      }
      sum += v;
    }
    await call.send(encVal(sum));
  });
  srv.register(M.bidi.path, true, true, async call => {
    for (;;) {
      const raw = await call.recv();
      if (raw === null) return;
      await call.send(raw);
    }
  });
  srv.register(M.wait.path, false, false, async call => {
    const ms = decVal(await call.recvOne());
    if (ms > 0) {
      const winner = await Promise.race([
        call.cancelled().then(err => ({ cancelled: true, err })),
        new Promise(r => setTimeout(() => r({ cancelled: false }), ms)),
      ]);
      if (winner.cancelled) throw winner.err;
      await call.send(encVal(ms));
      return;
    }
    throw await call.cancelled();
  });
  srv.register(M.fail.path, false, false, async call => {
    await call.recvOne();
    throw new RpcError(7, 'Permission denied by provider', encodeCoreError(7, 'Permission denied by provider', 42));
  });
  return srv;
}

if (process.argv.includes('--child')) {
  await buildServer().serveChild();
  process.exit(0);
}

async function runSuite(client) {
  // 1. Unary (empty + non-empty)
  assert.equal(await unary(client, M.unary, 0, valCodec, valCodec), 0);
  assert.equal(await unary(client, M.unary, 42, valCodec, valCodec), 42);

  // 2. Metadata & trailers
  const rawCall = await client.open(M.unary, {
    metadata: [['x-client-tag', new TextEncoder().encode('ts-meta')]],
  });
  await rawCall.send(encVal(7));
  await rawCall.halfClose();
  assert.equal(decVal(await rawCall.recv()), 7);
  assert.equal(await rawCall.recv(), null);
  assert.equal(new TextDecoder().decode(rawCall.trailers[0][1]), 'ts-meta');
  await rawCall.close();

  // 3. Server stream
  const items = [];
  for await (const v of serverStream(client, M.server, 20, valCodec, valCodec)) items.push(v);
  assert.deepEqual(items, Array.from({ length: 20 }, (_, i) => i));

  // 4. Client stream + early finish
  const sum = await clientStream(client, M.client, [0, 1, 2, 3, 4, 5, 6, 7, 8, 9], valCodec, valCodec);
  assert.equal(sum, 45);
  async function* stalled() {
    yield -2;
    await new Promise(() => {});
  }
  assert.equal(await clientStream(client, M.client, stalled(), valCodec, valCodec), 42);

  // 5. Bidi
  const d = await duplex(client, M.bidi, valCodec, valCodec);
  for (let i = 0; i < 15; i++) {
    await d.send(i);
    assert.equal(await d.recv(), i);
  }
  await d.halfClose();
  assert.equal(await d.recv(), null);
  await d.close();

  // 6. Concurrent multiplexed unary calls
  const outs = await Promise.all(
    Array.from({ length: 25 }, (_, i) => unary(client, M.unary, i, valCodec, valCodec)),
  );
  assert.deepEqual(outs, Array.from({ length: 25 }, (_, i) => i));

  // 7. Errors, cancel, timeout
  await assert.rejects(unary(client, M.fail, 0, valCodec, valCodec), err => err instanceof RpcError && err.code === 7);
  await assert.rejects(unary(client, M.unary, -1, valCodec, valCodec), err => err instanceof RpcError && err.code === 7);
  await assert.rejects(
    unary(client, { path: '/unknown.Svc/X', requestStream: false, responseStream: false }, 0, valCodec, valCodec),
    err => err instanceof RpcError && err.code === 12,
  );
  await assert.rejects(
    unary(client, M.wait, 0, valCodec, valCodec, { timeoutMs: 35 }),
    err => err instanceof RpcError && err.code === 4,
  );
  const ac = new AbortController();
  setTimeout(() => ac.abort(), 25);
  await assert.rejects(
    unary(client, M.wait, 0, valCodec, valCodec, { signal: ac.signal }),
    err => err instanceof RpcError && err.code === 1,
  );
}

// A. TCP + Unix Socket + Handshake + Graceful GOAWAY drain
const srv = buildServer({
  handshake: info => {
    const ok = info.metadata.some(([k, v]) => k === 'token' && new TextDecoder().decode(v) === 'ok');
    return ok
      ? { status: 0, metadata: [['srv', new TextEncoder().encode('ts')]] }
      : { status: 2, message: 'bad token' };
  },
});
const tcpEp = await srv.listen('tcp://127.0.0.1:0');
const isWin = process.platform === 'win32';
const tmpDir = isWin ? null : fs.mkdtempSync(path.join(os.tmpdir(), 'synurang-ts-ipc-'));
const localEp = isWin
  ? await srv.listen(`pipe://synurang-ts-ipc-${process.pid}-${Date.now()}`)
  : await srv.listen(`unix://${path.join(tmpDir, 'daemon.sock')}`);

try {
  await assert.rejects(
    connectIpc(tcpEp, { helloMetadata: [['token', new TextEncoder().encode('nope')]] }),
    err => err instanceof RpcError && err.code === 7,
  );

  for (const ep of [tcpEp, localEp]) {
    const client = await connectIpc(ep, {
      helloMetadata: [['token', new TextEncoder().encode('ok')]],
    });
    assert.equal(new TextDecoder().decode(client.helloMetadata[0][1]), 'ts');
    await runSuite(client);
    await client.close();
  }

  // Graceful drain preserves in-flight RPC
  const drainClient = await connectIpc(tcpEp, {
    helloMetadata: [['token', new TextEncoder().encode('ok')]],
  });
  const inFlight = unary(drainClient, M.wait, 80, valCodec, valCodec);
  await new Promise(r => setTimeout(r, 20));
  const stopPromise = srv.gracefulStop();
  assert.equal(await inFlight, 80);
  await stopPromise;
  await drainClient.close();
} finally {
  if (tmpDir) fs.rmSync(tmpDir, { recursive: true, force: true });
}

// B. 1:1 Spawn child over Unix socketpair (SYNURANG_IPC=fd:3)
const proc = await spawnIpc(process.execPath, [__filename, '--child']);
try {
  await runSuite(proc.client);
} finally {
  await proc.close();
}

// C. Edge cases: cancelled handler returning normally, >32-bit timeoutMs, large chunked payload
{
  const edgeSrv = new IpcServer();
  edgeSrv.register('/synurang.test.Calls/IgnoreCancel', false, false, async call => {
    await call.recvOne();
    await call.cancelled();
    // Intentionally return normally without throwing.
  });
  edgeSrv.register('/synurang.test.Calls/EchoRaw', false, false, async call => {
    const raw = await call.recvOne();
    await call.send(raw);
  });
  const edgeEp = await edgeSrv.listen('tcp://127.0.0.1:0');
  const client = await connectIpc(edgeEp);
  try {
    // 1. Duplicate unary request triggers server-side cancel(3); handler returns normally -> must still fail with code 3.
    const dupCall = await client.open({
      path: '/synurang.test.Calls/IgnoreCancel',
      requestStream: false,
      responseStream: false,
    });
    await dupCall.send(encVal(1));
    await dupCall.send(encVal(2));
    await assert.rejects(dupCall.recv(), err => err instanceof RpcError && err.code === 3);
    await dupCall.close();

    // 2. Large timeoutMs (> 2^31 - 1) must not immediately time out in 1ms,
    //    and large chunked payloads (~512 KiB) must round-trip cleanly.
    const bigPayload = new Uint8Array(512 * 1024);
    for (let i = 0; i < bigPayload.length; i++) bigPayload[i] = i & 0xff;
    const rawCodec = { encode: b => b, decode: b => b };
    const echoed = await unary(
      client,
      { path: '/synurang.test.Calls/EchoRaw', requestStream: false, responseStream: false },
      bigPayload,
      rawCodec,
      rawCodec,
      { timeoutMs: 3_000_000_000 },
    );
    assert.equal(echoed.byteLength, bigPayload.byteLength);
    assert.equal(echoed[echoed.length - 1], bigPayload[bigPayload.length - 1]);
  } finally {
    await client.close();
    await edgeSrv.gracefulStop();
  }
}

// D. Regression suite for Critical, High, and Medium production fixes
{
  // D1. Negative appCode (10-byte two's-complement varint) in encodeCoreError / decodeCoreError / statusError
  {
    const details = encodeCoreError(7, 'neg-app-code', -42);
    const decoded = decodeCoreError(7, details);
    assert.equal(decoded.code, 7);
    assert.equal(decoded.message, 'neg-app-code');
    assert.deepEqual(decoded.details, details);

    const detailsNeg1 = encodeCoreError(13, 'minus-one', -1);
    assert.equal(decodeCoreError(13, detailsNeg1).message, 'minus-one');

    // Malformed byte 10 (> 0x01) must fail gracefully to default message
    const badByte10 = new Uint8Array([
      0x08,
      0xff, 0xff, 0xff, 0xff, 0xff, 0xff, 0xff, 0xff, 0xff, 0x02,
      0x12, 0x04, 0x67, 0x6f, 0x6f, 0x64,
    ]);
    assert.equal(decodeCoreError(7, badByte10).message, 'RPC failed (7)');

    // Also test synurang_runtime.ts statusError via Host + mock Instance
    let wakeup = () => {};
    let sent = false;
    const mockHost = new Host({
      setWakeup(w) { wakeup = w; },
      open() { return 1n; },
      send() { sent = true; wakeup(); return 0; },
      halfClose() { wakeup(); return 0; },
      receive() {
        return sent
          ? { kind: 'finished', code: 7, data: details }
          : { kind: 'pending' };
      },
      cancel() {},
      release() {},
      poll() { return 0; },
      hasWork() { return false; },
      destroy() { return 0; },
    });
    await assert.rejects(
      unary(mockHost, M.unary, 1, valCodec, valCodec),
      err => err instanceof RpcError && err.code === 7 && err.message === 'neg-app-code',
    );
    await mockHost.close();
  }

  // D2. Throwing handshake handler + client disconnect during async handshake (no crash, gracefulStop returns promptly)
  {
    let enteredAsyncHandshake;
    const asyncEntered = new Promise(r => { enteredAsyncHandshake = r; });
    const hsSrv = new IpcServer({
      handshake: async info => {
        const mode = new TextDecoder().decode(info.metadata.find(([k]) => k === 'mode')?.[1] ?? new Uint8Array());
        if (mode === 'throw') {
          throw new Error('handshake exploded');
        }
        if (mode === 'status256') {
          return { status: 256, message: 'overflow status' };
        }
        if (mode === 'slow') {
          enteredAsyncHandshake();
          await new Promise(r => setTimeout(r, 80));
          return { status: 0 };
        }
        return { status: 0 };
      },
    });
    const hsEp = await hsSrv.listen('tcp://127.0.0.1:0');
    try {
      await assert.rejects(
        connectIpc(hsEp, { helloMetadata: [['mode', new TextEncoder().encode('throw')]] }),
        err => err instanceof RpcError && err.code === 7 && err.message.includes('handshake exploded'),
      );
      // status=256 must NOT truncate to 0 (OK); must normalize to 1 and reject with code 7!
      await assert.rejects(
        connectIpc(hsEp, { helloMetadata: [['mode', new TextEncoder().encode('status256')]] }),
        err => err instanceof RpcError && err.code === 7 && err.message.includes('overflow status'),
      );

      // Client connects, sends HELLO with mode=slow, then disconnects mid-handshake!
      const u = new URL(hsEp);
      const rawSock = net.createConnection({ host: u.hostname, port: Number(u.port) });
      await new Promise(r => rawSock.once('connect', r));
      const modeVal = Buffer.from('slow');
      const keyBuf = Buffer.from('mode');
      const helloPayload = Buffer.concat([
        Buffer.from('SIPC'),
        Buffer.from([0, 1, 0, 0]), // version=1, flags=0
        Buffer.from([0, 1]), // 1 metadata entry
        Buffer.from([0, keyBuf.length]), keyBuf,
        Buffer.from([0, 0, 0, modeVal.length]), modeVal,
      ]);
      const helloHdr = Buffer.alloc(9);
      helloHdr.writeUInt32BE(5 + helloPayload.length, 0);
      helloHdr.writeUInt32BE(0, 4);
      helloHdr.writeUInt8(0x01, 8);
      rawSock.write(Buffer.concat([helloHdr, helloPayload]));
      await asyncEntered;
      rawSock.destroy();
      await new Promise(r => setTimeout(r, 120));

      // gracefulStop() must return promptly and NOT hang!
      const stopDone = await Promise.race([
        hsSrv.gracefulStop().then(() => true),
        new Promise(r => setTimeout(() => r(false), 1500)),
      ]);
      assert.equal(stopDone, true, 'gracefulStop hung after client closed during async handshake');
    } finally {
      await hsSrv.stop();
    }
  }

  // D3. Unix spawnIpc('/nonexistent/binary') rejects cleanly without crashing Node
  if (!isWin) {
    await assert.rejects(
      spawnIpc('/nonexistent/synurang-binary-does-not-exist'),
      err => err instanceof RpcError && err.code === 14,
    );
  }

  // D4. serveChild() rejects SYNURANG_IPC=fd: (empty) with code 3
  if (!isWin) {
    const prevEnv = process.env.SYNURANG_IPC;
    try {
      process.env.SYNURANG_IPC = 'fd:';
      const s = new IpcServer();
      await assert.rejects(
        s.serveChild(),
        err => err instanceof RpcError && err.code === 3,
      );
      process.env.SYNURANG_IPC = 'fd:abc';
      await assert.rejects(
        s.serveChild(),
        err => err instanceof RpcError && err.code === 3,
      );
    } finally {
      if (prevEnv === undefined) delete process.env.SYNURANG_IPC;
      else process.env.SYNURANG_IPC = prevEnv;
    }
  }

  // D5. Endpoint parsing: pipe:// on Linux -> code 12, tcp://127.0.0.1: -> code 3, unknown scheme -> code 3
  {
    const s = new IpcServer();
    if (!isWin) {
      await assert.rejects(
        connectIpc('pipe://foo'),
        err => err instanceof RpcError && err.code === 12,
      );
      await assert.rejects(
        s.listen('pipe://foo'),
        err => err instanceof RpcError && err.code === 12,
      );
    }
    await assert.rejects(
      connectIpc('tcp://127.0.0.1:'),
      err => err instanceof RpcError && err.code === 3,
    );
    await assert.rejects(
      s.listen('tcp://127.0.0.1:'),
      err => err instanceof RpcError && err.code === 3,
    );
    await assert.rejects(
      connectIpc('foo://bar'),
      err => err instanceof RpcError && err.code === 3,
    );
    await s.stop();
  }

  // D6. FrameDecoder: NaN limit throws RangeError, 1-byte chunks coalesce, slab compaction releases large slabs
  {
    assert.throws(() => new FrameDecoder(Number.NaN), RangeError);
    assert.throws(() => new FrameDecoder(Number.POSITIVE_INFINITY), RangeError);
    assert.throws(() => new IpcServer({ maxFramePayload: Number.NaN }), RangeError);
    await assert.rejects(
      connectIpc('tcp://127.0.0.1:1', { maxFramePayload: Number.NaN }),
      RangeError,
    );

    // 1-byte chunks decoding a 10 KiB frame
    const dec = new FrameDecoder(MAX_FRAME_PAYLOAD);
    const body = Buffer.alloc(10240, 0xab);
    const frameBuf = Buffer.alloc(9 + body.length);
    frameBuf.writeUInt32BE(5 + body.length, 0);
    frameBuf.writeUInt32BE(7, 4);
    frameBuf.writeUInt8(0x04, 8);
    body.copy(frameBuf, 9);
    const out = [];
    for (let i = 0; i < frameBuf.length; i++) {
      out.push(...dec.push(frameBuf.subarray(i, i + 1)));
    }
    assert.equal(out.length, 1);
    assert.equal(out[0].callId, 7);
    assert.equal(out[0].payload.length, body.length);
    assert.equal(out[0].payload[body.length - 1], 0xab);

    // Slab compaction: 256 KiB frame + 1 trailing byte must NOT pin the 256 KiB slab!
    const slabDec = new FrameDecoder(MAX_FRAME_PAYLOAD);
    const bigBodyLen = 256 * 1024;
    const slab = Buffer.allocUnsafe(9 + bigBodyLen + 1);
    slab.writeUInt32BE(5 + bigBodyLen, 0);
    slab.writeUInt32BE(9, 4);
    slab.writeUInt8(0x04, 8);
    slab.fill(0x55, 9, 9 + bigBodyLen);
    slab[9 + bigBodyLen] = 0x00; // 1 trailing byte of next frame
    const got = slabDec.push(slab);
    assert.equal(got.length, 1);
    assert.equal(slabDec.bufferedBytes, 1);
    assert.ok(
      slabDec._retainedBackingBytes() < 65536,
      `expected compacted slab (<64KiB), got ${slabDec._retainedBackingBytes()}`,
    );

    // Handshake payload > MAX_HANDSHAKE_PAYLOAD (64 KiB) rejected even when maxFramePayload is 16 MiB
    const hsLimitSrv = new IpcServer({ maxFramePayload: MAX_FRAME_PAYLOAD });
    const hsLimitEp = await hsLimitSrv.listen('tcp://127.0.0.1:0');
    try {
      await assert.rejects(
        connectIpc(hsLimitEp, {
          maxFramePayload: MAX_FRAME_PAYLOAD,
          helloMetadata: [['x-big', new Uint8Array(MAX_HANDSHAKE_PAYLOAD + 1024)]],
        }),
        err => err instanceof RpcError && err.code === 8,
      );
    } finally {
      await hsLimitSrv.stop();
    }
  }

  // D7. Oversized TERMINAL trailers fallback (code 8) without killing multiplexed connection
  {
    const trSrv = new IpcServer({ maxFramePayload: 1024 });
    trSrv.register('/test/BigTrailer', false, false, async call => {
      await call.recvOne();
      call.setTrailer('x-big', new Uint8Array(2048));
      await call.send(encVal(1));
    });
    trSrv.register(M.unary.path, false, false, async call => {
      const req = await call.recvOne();
      await call.send(req);
    });
    const trEp = await trSrv.listen('tcp://127.0.0.1:0');
    const trClient = await connectIpc(trEp, { maxFramePayload: 1024 });
    try {
      await assert.rejects(
        unary(
          trClient,
          { path: '/test/BigTrailer', requestStream: false, responseStream: false },
          1,
          valCodec,
          valCodec,
        ),
        err => err instanceof RpcError && err.code === 8,
      );
      // Connection must still be alive for subsequent calls!
      assert.equal(await unary(trClient, M.unary, 77, valCodec, valCodec), 77);
    } finally {
      await trClient.close();
      await trSrv.stop();
    }
  }

  // D8. GOAWAY(FORCE) / server.stop(), slowloris pre-handshake stop(), and IpcCall.halfClose() after cancel
  {
    const forceSrv = buildServer();
    const forceEp = await forceSrv.listen('tcp://127.0.0.1:0');
    const u = new URL(forceEp);
    const slowloris = net.createConnection({ host: u.hostname, port: Number(u.port) });
    await new Promise(r => slowloris.once('connect', r));
    const slowBytes = [];
    slowloris.on('data', chunk => slowBytes.push(chunk));
    const slowClosed = new Promise(r => slowloris.once('close', r));

    const client = await connectIpc(forceEp);
    try {
      // IpcCall.halfClose() after cancel must throw RpcError(1), not return silently!
      const c = await client.open(M.bidi);
      c.cancel(1);
      await assert.rejects(c.halfClose(), err => err instanceof RpcError && err.code === 1);
      await c.close();

      // In-flight call aborted with code 14 by server.stop() (GOAWAY_FORCE)
      const inFlightCheck = assert.rejects(
        unary(client, M.wait, 0, valCodec, valCodec),
        err => err instanceof RpcError && err.code === 14,
      );
      await new Promise(r => setTimeout(r, 25));
      const stoppedPromptly = await Promise.race([
        forceSrv.stop().then(() => true),
        new Promise(r => setTimeout(() => r(false), 1500)),
      ]);
      assert.equal(stoppedPromptly, true, 'server.stop() hung on slowloris connection');
      await inFlightCheck;
      await Promise.race([slowClosed, new Promise((_, rej) => setTimeout(() => rej(new Error('slowloris not closed')), 1500))]);
      assert.equal(slowBytes.length, 0, 'slowloris pre-handshake stream must not receive GOAWAY');
    } finally {
      slowloris.destroy();
      await client.close();
      await forceSrv.stop();
    }
  }

  // D9. Live UDS protection & non-socket refusal (code 9) + unlink on stop()
  if (!isWin) {
    const udsDir = fs.mkdtempSync(path.join(os.tmpdir(), 'synurang-ts-uds-prot-'));
    const sockPath = path.join(udsDir, 'live.sock');
    const regPath = path.join(udsDir, 'regular.txt');
    fs.writeFileSync(regPath, 'keep');
    const srv1 = buildServer();
    const srv2 = buildServer();
    try {
      await assert.rejects(
        srv1.listen(`unix://${regPath}`),
        err => err instanceof RpcError && err.code === 9,
      );
      assert.equal(fs.readFileSync(regPath, 'utf8'), 'keep');

      const ep = await srv1.listen(`unix://${sockPath}`);
      // Live UDS must NOT be unlinked or overwritten by second server
      await assert.rejects(
        srv2.listen(`unix://${sockPath}`),
        err => err instanceof RpcError && err.code === 9,
      );
      // First server still serves!
      const c = await connectIpc(ep);
      assert.equal(await unary(c, M.unary, 123, valCodec, valCodec), 123);
      await c.close();

      await srv1.stop();
      assert.equal(fs.existsSync(sockPath), false, 'UDS socket should be unlinked after stop()');
    } finally {
      await srv2.stop();
      await srv1.stop();
      fs.rmSync(udsDir, { recursive: true, force: true });
    }
  }

  // D10. maxConcurrentCalls enforcement (code 8) and gracefulStop(timeoutMs)
  {
    const limSrv = buildServer({ maxConcurrentCalls: 1 });
    const limEp = await limSrv.listen('tcp://127.0.0.1:0');
    const c = await connectIpc(limEp);
    try {
      const hold = await c.open(M.wait);
      await hold.send(encVal(0));
      await hold.halfClose();
      await new Promise(r => setTimeout(r, 25));

      await assert.rejects(
        unary(c, M.unary, 9, valCodec, valCodec),
        err => err instanceof RpcError && err.code === 8,
      );

      // gracefulStop(timeoutMs) escalates to force stop when call doesn't finish in time
      const doneInTime = await Promise.race([
        limSrv.gracefulStop(60).then(() => true),
        new Promise(r => setTimeout(() => r(false), 1500)),
      ]);
      assert.equal(doneInTime, true);
      await assert.rejects(hold.recv(), err => err instanceof RpcError && err.code === 14);
      await hold.close();
    } finally {
      await c.close();
      await limSrv.stop();
    }
  }

  // D11. IpcServerCall setTrailer defensive copy, finished send guard, and concurrent recv guard
  {
    const copySrv = new IpcServer();
    let capturedCall;
    let concurrentRecvRejected = false;
    copySrv.register('/test/Copy', true, false, async call => {
      capturedCall = call;
      const firstRecv = call.recv();
      try {
        await call.recv();
      } catch (err) {
        concurrentRecvRejected = err instanceof RpcError && err.code === 9;
      }
      await firstRecv;
      const buf = new Uint8Array([1, 2, 3]);
      call.setTrailer('x-copy', buf);
      buf[0] = 99; // mutate caller buffer after setTrailer!
      await call.send(encVal(1));
    });
    const copyEp = await copySrv.listen('tcp://127.0.0.1:0');
    const c = await connectIpc(copyEp);
    try {
      const call = await c.open({ path: '/test/Copy', requestStream: true, responseStream: false });
      await new Promise(r => setTimeout(r, 20));
      await call.send(encVal(1));
      await call.halfClose();
      assert.equal(decVal(await call.recv()), 1);
      assert.equal(await call.recv(), null);
      assert.equal(concurrentRecvRejected, true);
      assert.deepEqual(Array.from(call.trailers[0][1]), [1, 2, 3]);
      await call.close();
      // Calling send() on already-finished IpcServerCall must reject with code 9
      await assert.rejects(
        capturedCall.send(encVal(2)),
        err => err instanceof RpcError && err.code === 9,
      );
    } finally {
      await c.close();
      await copySrv.stop();
    }
  }

  // D12. Peer write half-close (FIN) with saturated outbound buffer releases maxConnections=1 and drains
  {
    const hcSrv = buildServer({ maxConnections: 1 });
    hcSrv.register('/test/BigFlood', false, true, async call => {
      await call.recvOne();
      const chunk = new Uint8Array(32 * 1024).fill(0xab);
      for (let i = 0; i < 1000; i++) {
        await call.send(chunk);
      }
    });
    const hcEp = await hcSrv.listen('tcp://127.0.0.1:0');
    const hp = hcEp.slice('tcp://'.length);
    const colon = hp.lastIndexOf(':');
    const host = hp.slice(0, colon);
    const port = Number(hp.slice(colon + 1));

    const packRaw = (callId, kind, payload) => {
      const buf = Buffer.allocUnsafe(9 + payload.length);
      buf.writeUInt32BE(5 + payload.length, 0);
      buf.writeUInt32BE(callId, 4);
      buf.writeUInt8(kind, 8);
      Buffer.from(payload).copy(buf, 9);
      return buf;
    };

    const raw = net.createConnection({ host, port, allowHalfOpen: true });
    raw.on('error', () => {});
    try {
      await new Promise((resolve, reject) => {
        raw.once('connect', resolve);
        raw.once('error', reject);
      });
      raw.setNoDelay(true);

      // Read HELLO_ACK then immediately pause reading so outbound send buffer saturates.
      const ackSeen = new Promise((resolve, reject) => {
        let buf = Buffer.alloc(0);
        const onData = chunk => {
          buf = Buffer.concat([buf, chunk]);
          if (buf.length >= 9) {
            const total = buf.readUInt32BE(0);
            if (buf.length >= 4 + total) {
              raw.off('data', onData);
              raw.pause();
              resolve(buf.readUInt8(8));
            }
          }
        };
        raw.on('data', onData);
        raw.once('error', reject);
      });
      raw.write(packRaw(0, 0x01, Buffer.from([0x53, 0x49, 0x50, 0x43, 0, 1, 0, 0])));
      assert.equal(await ackSeen, 0x02);

      const pathBuf = Buffer.from('/test/BigFlood', 'utf8');
      const openPayload = Buffer.allocUnsafe(1 + 8 + 2 + pathBuf.length);
      openPayload.writeUInt8((1 << 1) | (1 << 2), 0);
      openPayload.writeBigUInt64BE(0xffffffffffffffffn, 1);
      openPayload.writeUInt16BE(pathBuf.length, 9);
      pathBuf.copy(openPayload, 11);

      raw.write(
        Buffer.concat([
          packRaw(1, 0x03, openPayload),
          packRaw(1, 0x04, encVal(1)),
          packRaw(1, 0x05, Buffer.alloc(0)),
        ]),
      );

      // Let server fill the send buffer without reading.
      await new Promise(r => setTimeout(r, 120));

      // Write half-close ONLY (TCP FIN) while keeping socket open and paused.
      raw.end();

      let c2Ok = false;
      const deadline = Date.now() + 3000;
      while (Date.now() < deadline) {
        try {
          const c2 = await connectIpc(hcEp, { handshakeTimeoutMs: 1000 });
          try {
            assert.equal(await unary(c2, M.unary, 77, valCodec, valCodec), 77);
            c2Ok = true;
            break;
          } finally {
            await c2.close();
          }
        } catch {
          await new Promise(r => setTimeout(r, 25));
        }
      }
      assert.equal(c2Ok, true, 'second client failed: maxConnections=1 leaked or deadlocked after peer half-close');

      const drainedPromptly = await Promise.race([
        hcSrv.gracefulStop().then(() => true),
        new Promise(r => setTimeout(() => r(false), 3000)),
      ]);
      assert.equal(drainedPromptly, true, 'gracefulStop hung after peer write half-close');
    } finally {
      raw.destroy();
      await hcSrv.stop();
    }
  }
}

console.log(
  `TypeScript IPC tests passed (TCP, ${isWin ? 'PIPE' : 'UDS'}, handshake, GOAWAY drain, 1:1 spawn, edge cases, regressions)`,
);
