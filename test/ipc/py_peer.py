from __future__ import annotations

import asyncio
import os
import signal
import sys

ROOT = os.path.abspath(os.path.join(os.path.dirname(__file__), "..", ".."))
sys.path.insert(0, os.path.join(ROOT, "python"))
sys.path.insert(0, os.environ["SYNURANG_IPC_GEN_DIR"])

from synurang import AsyncIpcClient, FfiError, IpcClient, IpcServer, IpcServerCall, encode_core_error
from conformance_lite import Value
from conformance_client import CallsClient, CallsAsyncClient


def build_server() -> IpcServer:
    srv = IpcServer()

    async def unary(call: IpcServerCall) -> None:
        req = Value.from_bytes(await call.recv_one())
        tag = call.metadata_value("x-client-tag")
        if tag is not None:
            call.set_trailer("x-server-echo", tag)
        bin_tag = call.metadata_value("x-bin-tag-bin")
        if bin_tag is not None:
            call.set_trailer("x-bin-echo-bin", bin_tag)
        if req.value == -1:
            raise FfiError("Error after response", code=42, grpc_code=7, payload=encode_core_error(7, "Error after response", 42))
        await call.send(req.to_bytes())

    async def server_stream(call: IpcServerCall) -> None:
        req = Value.from_bytes(await call.recv_one())
        for i in range(req.value):
            await call.send(Value(value=i).to_bytes())

    async def client_stream(call: IpcServerCall) -> None:
        total = 0
        while True:
            raw = await call.recv()
            if raw is None:
                break
            req = Value.from_bytes(raw)
            if req.value == -2:
                await call.send(Value(value=42).to_bytes())
                return
            total += req.value
        await call.send(Value(value=total).to_bytes())

    async def bidi(call: IpcServerCall) -> None:
        while True:
            raw = await call.recv()
            if raw is None:
                return
            await call.send(raw)

    async def wait(call: IpcServerCall) -> None:
        req = Value.from_bytes(await call.recv_one())
        if req.value > 0:
            c_task = asyncio.create_task(call.cancelled())
            s_task = asyncio.create_task(asyncio.sleep(req.value / 1000.0))
            done, pending = await asyncio.wait((c_task, s_task), return_when=asyncio.FIRST_COMPLETED)
            for p in pending:
                p.cancel()
            if c_task in done:
                raise c_task.result()
            await call.send(req.to_bytes())
            return
        raise await call.cancelled()

    async def fail(call: IpcServerCall) -> None:
        await call.recv_one()
        raise FfiError(
            "Permission denied by provider",
            code=42,
            grpc_code=7,
            payload=encode_core_error(7, "Permission denied by provider", 42),
        )

    async def error_after_response(call: IpcServerCall) -> None:
        raw = await call.recv_one()
        await call.send(raw)
        raise FfiError(
            "Error after response",
            code=42,
            grpc_code=7,
            payload=encode_core_error(7, "Error after response", 42),
        )

    srv.register("/synurang.test.Calls/Unary", False, False, unary)
    srv.register("/synurang.test.Calls/Server", False, True, server_stream)
    srv.register("/synurang.test.Calls/Client", True, False, client_stream)
    srv.register("/synurang.test.Calls/Bidi", True, True, bidi)
    srv.register("/synurang.test.Calls/Wait", False, False, wait)
    srv.register("/synurang.test.Calls/Fail", False, False, fail)
    srv.register("/synurang.test.Calls/ErrorAfterResponse", False, False, error_after_response)
    return srv


async def run_async_suite(host: AsyncIpcClient) -> None:
    client = CallsAsyncClient(host)
    assert (await client.unary(Value(value=0))).value == 0
    assert (await client.unary(Value(value=42))).value == 42

    # Metadata + binary -bin metadata -> trailer echo
    bin_tag = b"\x00\xff\xfe\x01"
    async with host.open(
        "/synurang.test.Calls/Unary",
        metadata=[("x-client-tag", b"py-e2e"), ("x-bin-tag-bin", bin_tag)],
    ) as md_call:
        await md_call.send(Value(value=7).to_bytes())
        await md_call.half_close()
        assert Value.from_bytes(await md_call.recv()).value == 7
        assert await md_call.recv() is None
        trailers = dict(md_call.trailers)
        assert trailers.get("x-server-echo") == b"py-e2e"
        assert trailers.get("x-bin-echo-bin") == bin_tag

    got = [r.value async for r in client.server(Value(value=12))]
    assert got == list(range(12))

    s = await client.client(Value(value=i) for i in range(10))
    assert s.value == 45

    async def stalled():
        yield Value(value=-2)
        await asyncio.sleep(30)

    early = await asyncio.wait_for(client.client(stalled()), timeout=3.0)
    assert early.value == 42

    async with client.bidi() as b:
        for i in range(8):
            await b.send(Value(value=i))
            assert (await b.recv()).value == i
        await b.half_close()
        assert await b.recv() is None

    outs = await asyncio.gather(*(client.unary(Value(value=i)) for i in range(16)))
    assert [r.value for r in outs] == list(range(16))

    try:
        await client.fail(Value())
        raise AssertionError("expected fail")
    except FfiError as e:
        assert e.grpc_code == 7 and e.payload

    try:
        await client.unary(Value(value=-1))
        raise AssertionError("expected error")
    except FfiError as e:
        assert e.grpc_code == 7

    try:
        await host.unary("/synurang.test.Calls/ErrorAfterResponse", Value(value=5).to_bytes())
        raise AssertionError("expected ErrorAfterResponse")
    except FfiError as e:
        assert e.grpc_code == 7

    try:
        await host.unary("/unknown.Svc/X", b"")
        raise AssertionError("expected unknown method")
    except FfiError as e:
        assert e.grpc_code == 12

    try:
        await client.wait(Value(), timeout=0.04)
        raise AssertionError("expected timeout")
    except FfiError as e:
        assert e.grpc_code == 4

    async with host.open("/synurang.test.Calls/Wait") as wait_call:
        await wait_call.send(Value().to_bytes())
        await wait_call.half_close()

        async def _cancel_soon() -> None:
            await asyncio.sleep(0.025)
            wait_call.cancel(1)

        ctask = asyncio.create_task(_cancel_soon())
        try:
            await wait_call.recv()
            raise AssertionError("expected cancel")
        except FfiError as e:
            assert e.grpc_code == 1
        finally:
            await ctask


def run_sync_suite(host: IpcClient) -> None:
    client = CallsClient(host)
    assert client.unary(Value(value=99)).value == 99
    assert [r.value for r in client.server(Value(value=4))] == [0, 1, 2, 3]
    assert client.client(Value(value=i) for i in range(5)).value == 10
    try:
        host.unary("/synurang.test.Calls/ErrorAfterResponse", Value(value=5).to_bytes())
        raise AssertionError("sync expected ErrorAfterResponse")
    except FfiError as e:
        assert e.grpc_code == 7
    try:
        host.unary("/unknown.Svc/X", b"")
        raise AssertionError("sync expected unknown method")
    except FfiError as e:
        assert e.grpc_code == 12


async def main() -> None:
    mode = sys.argv[1]
    if mode == "--listen":
        srv = build_server()
        ep = await srv.listen(sys.argv[2])
        print(f"READY:{ep}", flush=True)
        stop_ev = asyncio.Event()
        loop = asyncio.get_running_loop()
        if sys.platform != "win32":
            for sig in (signal.SIGTERM, signal.SIGINT):
                loop.add_signal_handler(sig, stop_ev.set)
        else:
            for sig in (signal.SIGTERM, signal.SIGINT):
                signal.signal(sig, lambda *_: loop.call_soon_threadsafe(stop_ev.set))
        await stop_ev.wait()
        await srv.graceful_stop()
    elif mode == "--child":
        await build_server().serve_child()
    elif mode == "--connect":
        async with await AsyncIpcClient.connect(sys.argv[2]) as host:
            await run_async_suite(host)
        with IpcClient.connect(sys.argv[2]) as host:
            run_sync_suite(host)
    elif mode == "--spawn":
        async with await AsyncIpcClient.spawn(sys.argv[2:]) as proc:
            await run_async_suite(proc.client)
        with IpcClient.spawn(sys.argv[2:]) as proc:
            run_sync_suite(proc.client)
    else:
        sys.exit(2)


if __name__ == "__main__":
    asyncio.run(main())
