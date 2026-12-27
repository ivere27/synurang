import assert from 'node:assert/strict';
import * as path from 'node:path';
import { pathToFileURL } from 'node:url';
import { RpcError } from '../../typescript/dist/synurang_runtime.js';
import { IpcServer, connectIpc, spawnIpc, encodeCoreError } from '../../typescript/dist/synurang_ipc.js';

const genDir = process.env.SYNURANG_IPC_GEN_DIR;
if (!genDir) throw new Error('SYNURANG_IPC_GEN_DIR is required');
const { Value } = await import(pathToFileURL(path.join(genDir, 'conformance_lite.js')).href);
const { CallsClient } = await import(pathToFileURL(path.join(genDir, 'conformance_ffi.js')).href);

function buildServer() {
  const srv = new IpcServer();
  srv.register('/synurang.test.Calls/Unary', false, false, async call => {
    const req = Value.fromBinary(await call.recvOne());
    const tag = call.metadataValue('x-client-tag');
    if (tag) call.setTrailer('x-server-echo', tag);
    const bin = call.metadataValue('x-bin-tag-bin');
    if (bin) call.setTrailer('x-bin-echo-bin', bin);
    if (req.value === -1) {
      throw new RpcError(7, 'Error after response', encodeCoreError(7, 'Error after response', 42));
    }
    await call.send(req.toBinary());
  });
  srv.register('/synurang.test.Calls/Server', false, true, async call => {
    const req = Value.fromBinary(await call.recvOne());
    for (let i = 0; i < req.value; i++) await call.send(new Value({ value: i }).toBinary());
  });
  srv.register('/synurang.test.Calls/Client', true, false, async call => {
    let sum = 0;
    for (;;) {
      const raw = await call.recv();
      if (raw === null) break;
      const req = Value.fromBinary(raw);
      if (req.value === -2) {
        await call.send(new Value({ value: 42 }).toBinary());
        return;
      }
      sum += req.value;
    }
    await call.send(new Value({ value: sum }).toBinary());
  });
  srv.register('/synurang.test.Calls/Bidi', true, true, async call => {
    for (;;) {
      const raw = await call.recv();
      if (raw === null) return;
      await call.send(raw);
    }
  });
  srv.register('/synurang.test.Calls/Wait', false, false, async call => {
    const req = Value.fromBinary(await call.recvOne());
    if (req.value > 0) {
      const w = await Promise.race([
        call.cancelled().then(err => ({ cancelled: true, err })),
        new Promise(r => setTimeout(() => r({ cancelled: false }), req.value)),
      ]);
      if (w.cancelled) throw w.err;
      await call.send(req.toBinary());
      return;
    }
    throw await call.cancelled();
  });
  srv.register('/synurang.test.Calls/Fail', false, false, async call => {
    await call.recvOne();
    throw new RpcError(7, 'Permission denied by provider', encodeCoreError(7, 'Permission denied by provider', 42));
  });
  srv.register('/synurang.test.Calls/ErrorAfterResponse', false, false, async call => {
    const raw = await call.recvOne();
    await call.send(raw);
    throw new RpcError(7, 'Error after response', encodeCoreError(7, 'Error after response', 42));
  });
  return srv;
}

async function runClientSuite(transport) {
  const client = new CallsClient(transport);

  assert.equal((await client.unary(new Value({ value: 0 }))).value, 0);
  assert.equal((await client.unary(new Value({ value: 42 }))).value, 42);

  // Metadata + binary -bin metadata -> trailer echo
  const binTag = new Uint8Array([0x00, 0xFF, 0xFE, 0x01]);
  const mdCall = await transport.open(
    { path: '/synurang.test.Calls/Unary', requestStream: false, responseStream: false },
    {
      metadata: [
        ['x-client-tag', new TextEncoder().encode('ts-e2e')],
        ['x-bin-tag-bin', binTag],
      ],
    },
  );
  await mdCall.send(new Value({ value: 7 }).toBinary());
  await mdCall.halfClose();
  assert.equal(Value.fromBinary(await mdCall.recv()).value, 7);
  assert.equal(await mdCall.recv(), null);
  const trailers = mdCall.trailers;
  const echo = trailers.find(([k]) => k === 'x-server-echo')?.[1];
  assert.equal(echo ? new TextDecoder().decode(echo) : null, 'ts-e2e');
  const binEcho = trailers.find(([k]) => k === 'x-bin-echo-bin')?.[1];
  assert.deepEqual(binEcho, binTag);
  await mdCall.close();

  const items = [];
  for await (const r of client.server(new Value({ value: 12 }))) items.push(r.value);
  assert.deepEqual(items, Array.from({ length: 12 }, (_, i) => i));

  const sum = await client.client(Array.from({ length: 10 }, (_, i) => new Value({ value: i })));
  assert.equal(sum.value, 45);
  async function* stalled() {
    yield new Value({ value: -2 });
    await new Promise(() => {});
  }
  assert.equal((await client.client(stalled())).value, 42);

  const bidi = await client.bidi();
  for (let i = 0; i < 8; i++) {
    await bidi.send(new Value({ value: i }));
    assert.equal((await bidi.recv()).value, i);
  }
  await bidi.halfClose();
  assert.equal(await bidi.recv(), null);
  await bidi.close();

  const outs = await Promise.all(
    Array.from({ length: 16 }, (_, i) => client.unary(new Value({ value: i })).then(r => r.value)),
  );
  assert.deepEqual(outs, Array.from({ length: 16 }, (_, i) => i));

  await assert.rejects(client.fail(new Value({})), e => e.code === 7 && e.details.length > 0);
  await assert.rejects(client.unary(new Value({ value: -1 })), e => e.code === 7);
  await assert.rejects(
    (async () => {
      const c = await transport.open({ path: '/synurang.test.Calls/ErrorAfterResponse', requestStream: false, responseStream: false });
      try {
        await c.send(new Value({ value: 5 }).toBinary());
        await c.halfClose();
        while ((await c.recv()) !== null) {}
      } finally {
        await c.close();
      }
    })(),
    e => e.code === 7,
  );
  await assert.rejects(
    (async () => {
      const c = await transport.open({ path: '/unknown.Svc/X', requestStream: false, responseStream: false });
      try {
        await c.send(new Uint8Array());
        await c.halfClose();
        await c.recv();
      } finally {
        await c.close();
      }
    })(),
    e => e.code === 12,
  );
  await assert.rejects(client.wait(new Value({}), { timeoutMs: 40 }), e => e.code === 4);
  const ac = new AbortController();
  setTimeout(() => ac.abort(), 25);
  await assert.rejects(client.wait(new Value({}), { signal: ac.signal }), e => e.code === 1);
}

const [, , mode, ...rest] = process.argv;
if (mode === '--listen') {
  const srv = buildServer();
  const ep = await srv.listen(rest[0]);
  console.log(`READY:${ep}`);
  const stop = () => { void srv.gracefulStop().then(() => process.exit(0)); };
  process.on('SIGTERM', stop);
  process.on('SIGINT', stop);
} else if (mode === '--child') {
  await buildServer().serveChild();
} else if (mode === '--connect') {
  const client = await connectIpc(rest[0]);
  try { await runClientSuite(client); } finally { await client.close(); }
} else if (mode === '--spawn') {
  const proc = await spawnIpc(rest[0], rest.slice(1));
  try { await runClientSuite(proc.client); } finally { await proc.close(); }
} else {
  process.exit(2);
}
