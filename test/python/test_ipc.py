"""Unit tests for zero-gRPC SIPC v1 IPC runtime (sync + asyncio + spawn + TCP/UDS)."""
from __future__ import annotations

import asyncio
import os
import socket
import sys
import tempfile
import threading
import time
import unittest

sys.path.insert(0, os.path.join(os.path.dirname(__file__), "..", "..", "python"))

from synurang import (
    AsyncIpcClient,
    FfiError,
    IpcClient,
    IpcServer,
    IpcServerCall,
    PluginClosedError,
    encode_core_error,
)


def _encode_value(v: int) -> bytes:
    if v == 0:
        return b""
    n = v & 0xFFFFFFFF
    out = bytearray([0x08])
    while n >= 0x80:
        out.append((n & 0x7F) | 0x80)
        n >>= 7
    out.append(n)
    return bytes(out)


def _decode_value(data: bytes) -> int:
    if not data:
        return 0
    assert data[0] == 0x08
    val = 0
    shift = 0
    for b in data[1:]:
        val |= (b & 0x7F) << shift
        if not (b & 0x80):
            break
        shift += 7
    return val - 0x100000000 if val & 0x80000000 else val


def build_test_server(**kwargs) -> IpcServer:
    srv = IpcServer(**kwargs)

    async def unary(call: IpcServerCall) -> None:
        raw = await call.recv_one()
        v = _decode_value(raw)
        tag = call.metadata_value("x-client-tag")
        if tag is not None:
            call.set_trailer("x-server-echo", tag)
        if v == -1:
            await call.send(_encode_value(999))
            raise FfiError("Error after response", code=42, grpc_code=7, payload=encode_core_error(7, "Error after response", 42))
        await call.send(raw)

    async def server_stream(call: IpcServerCall) -> None:
        n = _decode_value(await call.recv_one())
        for i in range(n):
            await call.send(_encode_value(i))

    async def client_stream(call: IpcServerCall) -> None:
        total = 0
        while True:
            raw = await call.recv()
            if raw is None:
                break
            v = _decode_value(raw)
            if v == -2:
                await call.send(_encode_value(42))
                return
            total += v
        await call.send(_encode_value(total))

    async def bidi(call: IpcServerCall) -> None:
        while True:
            raw = await call.recv()
            if raw is None:
                return
            await call.send(raw)

    async def wait(call: IpcServerCall) -> None:
        ms = _decode_value(await call.recv_one())
        if ms > 0:
            cancel_task = asyncio.create_task(call.cancelled())
            sleep_task = asyncio.create_task(asyncio.sleep(ms / 1000.0))
            done, pending = await asyncio.wait(
                (cancel_task, sleep_task), return_when=asyncio.FIRST_COMPLETED
            )
            for p in pending:
                p.cancel()
            if cancel_task in done:
                raise cancel_task.result()
            await call.send(_encode_value(ms))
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

    srv.register("/synurang.test.Calls/Unary", False, False, unary)
    srv.register("/synurang.test.Calls/Server", False, True, server_stream)
    srv.register("/synurang.test.Calls/Client", True, False, client_stream)
    srv.register("/synurang.test.Calls/Bidi", True, True, bidi)
    srv.register("/synurang.test.Calls/Wait", False, False, wait)
    srv.register("/synurang.test.Calls/Fail", False, False, fail)
    return srv


class TestPythonIpc(unittest.TestCase):
    def test_async_unix_tcp_and_graceful_drain(self) -> None:
        async def run() -> None:
            def hs(ver: int, flags: int, meta: list[tuple[str, bytes]]) -> tuple[int, str, list[tuple[str, bytes]]]:
                if any(k == "token" and v == b"ok" for k, v in meta):
                    return 0, "", [("srv", b"py")]
                return 2, "bad token", []

            srv = build_test_server(handshake=hs)
            tcp_ep = await srv.listen("tcp://127.0.0.1:0")
            with tempfile.TemporaryDirectory() as td:
                eps: list[str] = [tcp_ep]
                if sys.platform != "win32":
                    eps.append(await srv.listen(f"unix://{os.path.join(td, 'd.sock')}"))
                else:
                    eps.append(await srv.listen(rf"pipe://\\.\pipe\synurang-py-ipc-async-{os.getpid()}"))

                # Rejected handshake
                with self.assertRaises(FfiError) as ctx:
                    await AsyncIpcClient.connect(tcp_ep, hello_metadata=[("token", b"nope")])
                self.assertEqual(ctx.exception.grpc_code, 7)

                # Test both TCP and local IPC (UDS on Unix, Named Pipe on Windows)
                for ep in eps:
                    async with await AsyncIpcClient.connect(ep, hello_metadata=[("token", b"ok")]) as client:
                        self.assertEqual(client.hello_metadata, [("srv", b"py")])
                        # Unary (empty & non-empty)
                        self.assertEqual(_decode_value(await client.unary("/synurang.test.Calls/Unary", _encode_value(0))), 0)
                        self.assertEqual(_decode_value(await client.unary("/synurang.test.Calls/Unary", _encode_value(42))), 42)
                        # Metadata + trailers
                        async with client.open("/synurang.test.Calls/Unary", metadata=[("x-client-tag", b"py-meta")]) as c:
                            await c.send(_encode_value(7))
                            await c.half_close()
                            self.assertEqual(_decode_value(await c.result()), 7)
                            self.assertEqual(c.trailers, [("x-server-echo", b"py-meta")])
                        # Server stream
                        got = [_decode_value(b) async for b in client.server_stream("/synurang.test.Calls/Server", _encode_value(15))]
                        self.assertEqual(got, list(range(15)))
                        # Client stream & early finish
                        s = await client.client_stream("/synurang.test.Calls/Client", (_encode_value(i) for i in range(10)))
                        self.assertEqual(_decode_value(s), 45)
                        async def stalled():
                            yield _encode_value(-2)
                            await asyncio.sleep(30)
                        early = await asyncio.wait_for(
                            client.client_stream("/synurang.test.Calls/Client", stalled()),
                            timeout=2.0,
                        )
                        self.assertEqual(_decode_value(early), 42)
                        # Bidi
                        async with client.open("/synurang.test.Calls/Bidi", request_stream=True, response_stream=True) as b:
                            for i in range(10):
                                await b.send(_encode_value(i))
                                self.assertEqual(_decode_value(await b.recv()), i)
                            await b.half_close()
                            self.assertIsNone(await b.recv())
                        # Concurrent unary
                        res = await asyncio.gather(
                            *(client.unary("/synurang.test.Calls/Unary", _encode_value(i)) for i in range(20))
                        )
                        self.assertEqual([_decode_value(x) for x in res], list(range(20)))
                        # Errors & timeout
                        with self.assertRaises(FfiError) as e1:
                            await client.unary("/synurang.test.Calls/Fail", _encode_value(0))
                        self.assertEqual(e1.exception.grpc_code, 7)
                        self.assertEqual(e1.exception.code, 42)
                        with self.assertRaises(FfiError) as e2:
                            await client.unary("/synurang.test.Calls/Unary", _encode_value(-1))
                        self.assertEqual(e2.exception.grpc_code, 7)
                        with self.assertRaises(FfiError) as e3:
                            await client.unary("/unknown.Svc/X", _encode_value(0))
                        self.assertEqual(e3.exception.grpc_code, 12)
                        with self.assertRaises(FfiError) as e4:
                            await client.unary("/synurang.test.Calls/Wait", _encode_value(0), timeout=0.04)
                        self.assertEqual(e4.exception.grpc_code, 4)

                # Graceful GOAWAY drain lets in-flight complete
                drain_client = await AsyncIpcClient.connect(tcp_ep, hello_metadata=[("token", b"ok")])
                in_flight = asyncio.create_task(drain_client.unary("/synurang.test.Calls/Wait", _encode_value(80)))
                await asyncio.sleep(0.02)
                stop_task = asyncio.create_task(srv.graceful_stop())
                self.assertEqual(_decode_value(await in_flight), 80)
                await stop_task
                await drain_client.close()

        asyncio.run(run())

    def test_sync_client_and_spawn_child(self) -> None:
        child_script = os.path.join(os.path.dirname(__file__), "..", "ipc", "py_child_helper.py")
        os.makedirs(os.path.dirname(child_script), exist_ok=True)
        # Run an inline child server via `python3 -c` using socketpair!
        code = (
            "import asyncio, sys\n"
            f"sys.path.insert(0, {os.path.abspath(os.path.join(os.path.dirname(__file__), '..', '..', 'python'))!r})\n"
            f"sys.path.insert(0, {os.path.abspath(os.path.dirname(__file__))!r})\n"
            "from test_ipc import build_test_server\n"
            "asyncio.run(build_test_server().serve_child())\n"
        )
        with IpcClient.spawn([sys.executable, "-c", code]) as proc:
            c = proc.client
            self.assertEqual(_decode_value(c.unary("/synurang.test.Calls/Unary", _encode_value(123))), 123)
            self.assertEqual(
                [_decode_value(x) for x in c.server_stream("/synurang.test.Calls/Server", _encode_value(6))],
                [0, 1, 2, 3, 4, 5],
            )
            self.assertEqual(
                _decode_value(c.client_stream("/synurang.test.Calls/Client", (_encode_value(i) for i in range(5)))),
                10,
            )


    def test_edge_cases_and_safety(self) -> None:
        async def run() -> None:
            srv = IpcServer()

            async def ignore_cancel(call: IpcServerCall) -> None:
                await call.recv_one()
                await call.cancelled()
                # Intentionally return normally without re-raising after cancellation.
                return

            srv.register("/synurang.test.Calls/IgnoreCancel", False, False, ignore_cancel)
            ep = await srv.listen("tcp://127.0.0.1:0")

            # 1. listen() must refuse to unlink an existing regular file.
            with tempfile.TemporaryDirectory() as td:
                reg_file = os.path.join(td, "keep.dat")
                with open(reg_file, "wb") as f:
                    f.write(b"important")
                with self.assertRaises(FfiError) as exc:
                    await srv.listen(f"unix://{reg_file}")
                self.assertEqual(exc.exception.grpc_code, 12 if sys.platform == "win32" else 9)
                self.assertTrue(os.path.exists(reg_file))

            # 2. pipe:// fails explicitly with UNIMPLEMENTED (12) on non-Windows.
            if sys.platform != "win32":
                with self.assertRaises(FfiError) as pexc:
                    await AsyncIpcClient.connect(r"pipe://\\.\pipe\unused")
                self.assertEqual(pexc.exception.grpc_code, 12)

            # 3. OPEN exceeding max_frame_payload raises immediately instead of hanging.
            async with await AsyncIpcClient.connect(ep, max_frame_payload=1024) as small:
                with self.assertRaises(FfiError) as oexc:
                    small.open("/synurang.test.Calls/IgnoreCancel", metadata=[("big", b"x" * 2048)])
                self.assertEqual(oexc.exception.grpc_code, 8)

            # 4. Handler returning normally after server-side cancel must NOT send OK (0).
            async with await AsyncIpcClient.connect(ep) as client:
                with self.assertRaises(FfiError) as texc:
                    await client.unary("/synurang.test.Calls/IgnoreCancel", _encode_value(1), timeout=0.04)
                self.assertEqual(texc.exception.grpc_code, 4)

                # Sending a 2nd request to a unary method cancels server call with INVALID_ARGUMENT (3),
                # which must surface as code 3 even if handler returns normally on cancel.
                async with client.open("/synurang.test.Calls/IgnoreCancel") as c:
                    await c.send(_encode_value(1))
                    await c.send(_encode_value(2))
                    with self.assertRaises(FfiError) as dup_exc:
                        await c.result()
                    self.assertEqual(dup_exc.exception.grpc_code, 3)

            await srv.graceful_stop()

        asyncio.run(run())


    @unittest.skipUnless(sys.platform == "win32", "Windows named pipe tests")
    def test_windows_named_pipe(self) -> None:
        async def run() -> None:
            pipe_ep = rf"pipe://\\.\pipe\synurang-py-test-{os.getpid()}-{os.urandom(8).hex()}"
            srv = build_test_server()
            bound = await srv.listen(pipe_ep)
            self.assertTrue(bound.startswith("pipe://"))

            # N:1 concurrent clients over named pipe
            async with await AsyncIpcClient.connect(bound) as c1, await AsyncIpcClient.connect(bound) as c2:
                r1, r2 = await asyncio.gather(
                    c1.unary("/synurang.test.Calls/Unary", _encode_value(11)),
                    c2.unary("/synurang.test.Calls/Unary", _encode_value(22)),
                )
                self.assertEqual(_decode_value(r1), 11)
                self.assertEqual(_decode_value(r2), 22)

                # Metadata & trailers over pipe
                async with c1.open("/synurang.test.Calls/Unary", metadata=[("x-client-tag", b"win-pipe")]) as call:
                    await call.send(_encode_value(7))
                    await call.half_close()
                    self.assertEqual(_decode_value(await call.result()), 7)
                    self.assertEqual(call.trailers, [("x-server-echo", b"win-pipe")])

            # GOAWAY(DRAIN) lets in-flight complete
            drain_client = await AsyncIpcClient.connect(bound)
            in_flight = asyncio.create_task(drain_client.unary("/synurang.test.Calls/Wait", _encode_value(80)))
            await asyncio.sleep(0.02)
            stop_task = asyncio.create_task(srv.graceful_stop())
            self.assertEqual(_decode_value(await in_flight), 80)
            await stop_task
            await drain_client.close()

            # Handshake timeout over pipe (server accepts and never replies)
            import ctypes
            from ctypes import wintypes
            import threading
            from synurang import ipc as _ipc

            stalled_name = rf"\\.\pipe\synurang-py-stall-{os.getpid()}-{os.urandom(8).hex()}"
            stalled_h = _ipc._win_create_named_pipe(stalled_name, 1, first=True)
            stop_ev = threading.Event()
            try:
                def stall_accept() -> None:
                    ev = _ipc._win_create_event()
                    try:
                        ov = _ipc._OVERLAPPED()
                        ov.hEvent = ev
                        ok = _ipc._kernel32.ConnectNamedPipe(stalled_h, ctypes.byref(ov))
                        if not ok and ctypes.get_last_error() == _ipc._ERROR_IO_PENDING:
                            _ipc._kernel32.WaitForSingleObject(ev, 2000)
                            transferred = wintypes.DWORD(0)
                            _ipc._kernel32.CancelIoEx(stalled_h, ctypes.byref(ov))
                            _ipc._kernel32.GetOverlappedResult(
                                stalled_h, ctypes.byref(ov), ctypes.byref(transferred), True
                            )
                        stop_ev.wait(timeout=2.0)
                    finally:
                        _ipc._kernel32.CloseHandle(ev)

                accept_task = asyncio.create_task(asyncio.to_thread(stall_accept))
                with self.assertRaises(FfiError) as hs_exc:
                    await AsyncIpcClient.connect(f"pipe://{stalled_name}", handshake_timeout=0.15)
                self.assertEqual(hs_exc.exception.grpc_code, 4)
                stop_ev.set()
                _ipc._kernel32.CancelIoEx(stalled_h, None)
                await accept_task
            finally:
                _ipc._kernel32.CloseHandle(stalled_h)

            # 1:1 AsyncIpcClient.spawn over named pipe
            code = (
                "import asyncio, sys\n"
                f"sys.path.insert(0, {os.path.abspath(os.path.join(os.path.dirname(__file__), '..', '..', 'python'))!r})\n"
                f"sys.path.insert(0, {os.path.abspath(os.path.dirname(__file__))!r})\n"
                "from test_ipc import build_test_server\n"
                "asyncio.run(build_test_server().serve_child())\n"
            )
            async with await AsyncIpcClient.spawn([sys.executable, "-c", code]) as proc:
                out = await proc.client.unary("/synurang.test.Calls/Unary", _encode_value(321))
                self.assertEqual(_decode_value(out), 321)

            # Early child exit detection
            with self.assertRaises(FfiError) as exit_exc:
                await AsyncIpcClient.spawn([sys.executable, "-c", "import sys; sys.exit(7)"], handshake_timeout=2.0)
            self.assertEqual(exit_exc.exception.grpc_code, 14)

        asyncio.run(run())

        # Sync IpcClient.spawn over named pipe
        code = (
            "import asyncio, sys\n"
            f"sys.path.insert(0, {os.path.abspath(os.path.join(os.path.dirname(__file__), '..', '..', 'python'))!r})\n"
            f"sys.path.insert(0, {os.path.abspath(os.path.dirname(__file__))!r})\n"
            "from test_ipc import build_test_server\n"
            "asyncio.run(build_test_server().serve_child())\n"
        )
        with IpcClient.spawn([sys.executable, "-c", code]) as proc:
            self.assertEqual(_decode_value(proc.client.unary("/synurang.test.Calls/Unary", _encode_value(654))), 654)

    def test_empty_message_core_error_roundtrip(self) -> None:
        payload = encode_core_error(7, "", 42)
        decoded = FfiError.from_payload(payload)
        self.assertEqual(decoded.message, "")
        self.assertEqual(decoded.code, 42)
        self.assertEqual(decoded.grpc_code, 7)

        plain = FfiError.from_payload(b"plain text error")
        self.assertEqual(plain.message, "plain text error")

    def test_server_stop_goaway_force_stalled_and_pre_handshake_clients(self) -> None:
        async def run() -> None:
            srv = build_test_server()

            async def sleep_ignoring_cancel(call: IpcServerCall) -> None:
                await call.recv_one()
                await asyncio.sleep(30.0)
                await call.send(_encode_value(1))

            srv.register("/synurang.test.Calls/SleepHard", False, False, sleep_ignoring_cancel)
            ep = await srv.listen("tcp://127.0.0.1:0")
            host_port = ep[len("tcp://") :]
            host, port_s = host_port.rsplit(":", 1)
            port = int(port_s)

            # 1. Pre-handshake idle TCP client (never sends HELLO)
            idle_sock = socket.create_connection((host, port), timeout=2.0)

            # 2. Active client with in-flight call whose handler ignores call.cancelled()
            client = await AsyncIpcClient.connect(ep)
            in_flight = asyncio.create_task(client.unary("/synurang.test.Calls/SleepHard", _encode_value(1)))
            await asyncio.sleep(0.03)

            # 3. Stalled client that stops reading while server streams big chunks
            stalled_reader, stalled_writer = await asyncio.open_connection(host, port)
            from synurang import ipc as _ipc

            stalled_writer.write(_ipc._pack_frame(0, _ipc.KIND_HELLO, _ipc._encode_hello(0, []), 65536))
            await stalled_writer.drain()
            ack = await _ipc._read_frame(stalled_reader, 65536)
            self.assertIsNotNone(ack)
            stalled_writer.write(
                _ipc._pack_frame(
                    1,
                    _ipc.KIND_OPEN,
                    _ipc._encode_open("/synurang.test.Calls/Server", False, True, None, []),
                    65536,
                )
            )
            stalled_writer.write(_ipc._pack_frame(1, _ipc.KIND_MESSAGE, _encode_value(50000), 65536))
            stalled_writer.write(_ipc._pack_frame(1, _ipc.KIND_HALF_CLOSE, b"", 65536))
            await stalled_writer.drain()
            await asyncio.sleep(0.03)

            try:
                # stop() must complete promptly despite pre-handshake client, hung handler, and stalled reader
                await asyncio.wait_for(srv.stop(), timeout=2.0)
                with self.assertRaises(FfiError) as exc:
                    await asyncio.wait_for(in_flight, timeout=2.0)
                self.assertEqual(exc.exception.grpc_code, 14)
            finally:
                idle_sock.close()
                stalled_writer.close()
                try:
                    await stalled_writer.wait_closed()
                except Exception:
                    pass
                await client.close()

            # 4. graceful_stop(timeout=...) escalates to stop() when in-flight exceeds timeout
            srv2 = build_test_server()
            ep2 = await srv2.listen("tcp://127.0.0.1:0")
            c2 = await AsyncIpcClient.connect(ep2)
            slow = asyncio.create_task(c2.unary("/synurang.test.Calls/Wait", _encode_value(5000)))
            await asyncio.sleep(0.03)
            await asyncio.wait_for(srv2.graceful_stop(timeout=0.05), timeout=2.0)
            with self.assertRaises(FfiError) as exc2:
                await asyncio.wait_for(slow, timeout=2.0)
            self.assertEqual(exc2.exception.grpc_code, 14)
            await c2.close()

        asyncio.run(run())

    def test_sync_client_close_race_and_cancel_validation(self) -> None:
        srv_ready = threading.Event()
        stop_srv = threading.Event()
        ep_box: list[str] = []

        def run_server() -> None:
            async def main() -> None:
                srv = build_test_server()
                ep_box.append(await srv.listen("tcp://127.0.0.1:0"))
                srv_ready.set()
                while not stop_srv.is_set():
                    await asyncio.sleep(0.02)
                await srv.stop()

            asyncio.run(main())

        t = threading.Thread(target=run_server, daemon=True)
        t.start()
        self.assertTrue(srv_ready.wait(timeout=3.0))
        try:
            client = IpcClient.connect(ep_box[0])
            # Synchronous validation of cancel code
            with client.open("/synurang.test.Calls/Wait") as call:
                with self.assertRaises(ValueError):
                    call.cancel(0)
                with self.assertRaises(ValueError):
                    call.cancel(17)

            # Concurrent threads hammering calls while another thread closes the client
            errors: list[BaseException] = []
            start_barrier = threading.Barrier(7)

            def worker(idx: int) -> None:
                start_barrier.wait()
                try:
                    for i in range(50):
                        if idx % 2 == 0:
                            client.unary("/synurang.test.Calls/Wait", _encode_value(200))
                        else:
                            client.unary("/synurang.test.Calls/Unary", _encode_value(i))
                except FfiError as exc:
                    if exc.grpc_code not in (1, 14):
                        errors.append(exc)
                except BaseException as exc:
                    errors.append(exc)

            workers = [threading.Thread(target=worker, args=(i,)) for i in range(6)]
            for w in workers:
                w.start()
            start_barrier.wait()
            time.sleep(0.02)
            client.close()
            for w in workers:
                w.join(timeout=3.0)
                self.assertFalse(w.is_alive(), "sync client worker thread deadlocked during close()")
            self.assertEqual(errors, [])

            # Subsequent calls on closed client raise PluginClosedError(grpc_code=14)
            with self.assertRaises(PluginClosedError) as closed_exc:
                client.unary("/synurang.test.Calls/Unary", _encode_value(1))
            self.assertEqual(closed_exc.exception.grpc_code, 14)
        finally:
            stop_srv.set()
            t.join(timeout=3.0)

    def test_server_call_double_eof_oversize_terminal_and_send_recovery(self) -> None:
        async def run() -> None:
            saved_call: list[IpcServerCall] = []
            srv = IpcServer(max_frame_payload=2048)

            async def double_eof(call: IpcServerCall) -> None:
                first = await call.recv()
                self.assertIsNotNone(first)
                self.assertIsNone(await call.recv())
                # Second recv() after EOF must return None immediately (not deadlock!)
                self.assertIsNone(await call.recv())
                await call.send(first or b"")

            async def huge_trailer(call: IpcServerCall) -> None:
                await call.recv_one()
                call.set_trailer("x-huge", b"A" * 4096)
                await call.send(_encode_value(1))

            async def swallow_oversize_send(call: IpcServerCall) -> None:
                await call.recv_one()
                saved_call.append(call)
                try:
                    await call.send(b"X" * 4096)
                except FfiError as exc:
                    self.assertEqual(exc.grpc_code, 8)
                # Return normally without having sent any valid response!

            srv.register("/test/DoubleEof", True, False, double_eof)
            srv.register("/test/HugeTrailer", False, False, huge_trailer)
            srv.register("/test/SwallowOversize", False, False, swallow_oversize_send)
            ep = await srv.listen("tcp://127.0.0.1:0")

            try:
                async with await AsyncIpcClient.connect(ep, max_frame_payload=2048) as client:
                    # 1. Double EOF recv()
                    out = await asyncio.wait_for(
                        client.client_stream("/test/DoubleEof", [_encode_value(77)]),
                        timeout=2.0,
                    )
                    self.assertEqual(_decode_value(out), 77)

                    # 2. Oversized TERMINAL trailers fallback -> INTERNAL (13) instead of hang
                    with self.assertRaises(FfiError) as t_exc:
                        await asyncio.wait_for(
                            client.unary("/test/HugeTrailer", _encode_value(1)),
                            timeout=2.0,
                        )
                    self.assertEqual(t_exc.exception.grpc_code, 13)

                    # 3. Failed oversize send() must NOT count as sent response -> INTERNAL (13)
                    with self.assertRaises(FfiError) as s_exc:
                        await asyncio.wait_for(
                            client.unary("/test/SwallowOversize", _encode_value(1)),
                            timeout=2.0,
                        )
                    self.assertEqual(s_exc.exception.grpc_code, 13)

                    # Post-TERMINAL send() on finished server call must raise FfiError(13)
                    self.assertEqual(len(saved_call), 1)
                    with self.assertRaises(FfiError) as post_exc:
                        await saved_call[0].send(_encode_value(1))
                    self.assertEqual(post_exc.exception.grpc_code, 13)
            finally:
                await srv.stop()

        asyncio.run(run())

    def test_sync_generator_client_stream_early_finish_and_limits(self) -> None:
        async def run() -> None:
            srv = build_test_server(max_concurrent_calls=2)
            ep = await srv.listen("tcp://127.0.0.1:0")
            try:
                async with await AsyncIpcClient.connect(ep) as client:
                    # 1. Infinite sync generator must NOT starve event loop; server early finish (-2 -> 42) completes!
                    def infinite_sync_gen():
                        yield _encode_value(-2)
                        while True:
                            yield _encode_value(1)

                    early = await asyncio.wait_for(
                        client.client_stream("/synurang.test.Calls/Client", infinite_sync_gen()),
                        timeout=2.0,
                    )
                    self.assertEqual(_decode_value(early), 42)

                    # 2. max_concurrent_calls=2 rejects 3rd concurrent call with RESOURCE_EXHAUSTED (8)
                    c1 = asyncio.create_task(client.unary("/synurang.test.Calls/Wait", _encode_value(120)))
                    c2 = asyncio.create_task(client.unary("/synurang.test.Calls/Wait", _encode_value(120)))
                    await asyncio.sleep(0.03)
                    with self.assertRaises(FfiError) as lim_exc:
                        await client.unary("/synurang.test.Calls/Unary", _encode_value(1))
                    self.assertEqual(lim_exc.exception.grpc_code, 8)
                    r1, r2 = await asyncio.gather(c1, c2)
                    self.assertEqual(_decode_value(r1), 120)
                    self.assertEqual(_decode_value(r2), 120)

                    # 3. Huge finite timeout must not fail _encode_open or call_later
                    huge = await client.unary("/synurang.test.Calls/Unary", _encode_value(9), timeout=1e25)
                    self.assertEqual(_decode_value(huge), 9)

                    # 4. Late cancel() after server TERMINAL must not clobber server error
                    call = client.open("/synurang.test.Calls/Fail")
                    await call.send(_encode_value(0))
                    await call.half_close()
                    await asyncio.sleep(0.03)
                    call.cancel(1)
                    with self.assertRaises(FfiError) as srv_err:
                        await call.result()
                    self.assertEqual(srv_err.exception.grpc_code, 7)
                    self.assertEqual(srv_err.exception.code, 42)
            finally:
                await srv.stop()

        asyncio.run(run())

    def test_endpoint_validation_live_uds_and_cancelled_spawn_connect(self) -> None:
        async def run() -> None:
            srv = build_test_server()
            # 1. Unknown URI scheme, invalid TCP port, remote UNC pipe, traversal
            for bad in (
                "http://127.0.0.1:8080",
                "tcp://127.0.0.1:99999",
                "tcp://127.0.0.1:abc",
                "tcp://127.0.0.1:0",
                r"\\evilhost\pipe\secret",
                r"pipe://\\evilhost\pipe\secret",
                "pipe://foo/../bar",
            ):
                with self.assertRaises(ValueError, msg=f"Expected ValueError for {bad}"):
                    await AsyncIpcClient.connect(bad)

            # 2. Live UDS protection: second server refuses to unlink live socket
            if sys.platform != "win32":
                with tempfile.TemporaryDirectory() as td:
                    sock_path = os.path.join(td, "live.sock")
                    ep = await srv.listen(f"unix://{sock_path}")
                    srv2 = build_test_server()
                    try:
                        with self.assertRaises(FfiError) as live_exc:
                            await srv2.listen(f"unix://{sock_path}")
                        self.assertEqual(live_exc.exception.grpc_code, 9)
                        # Original server is still healthy
                        async with await AsyncIpcClient.connect(ep) as c:
                            self.assertEqual(_decode_value(await c.unary("/synurang.test.Calls/Unary", _encode_value(5))), 5)
                    finally:
                        await srv2.stop()
                        await srv.stop()

            # 3. CancelledError during connect() against silent server closes cleanly
            held: list[asyncio.StreamWriter] = []

            def silent_accept(r: asyncio.StreamReader, w: asyncio.StreamWriter) -> None:
                held.append(w)

            silent_srv = await asyncio.start_server(silent_accept, "127.0.0.1", 0)
            port = silent_srv.sockets[0].getsockname()[1]
            try:
                conn_task = asyncio.create_task(
                    AsyncIpcClient.connect(f"tcp://127.0.0.1:{port}", handshake_timeout=10.0)
                )
                await asyncio.sleep(0.03)
                conn_task.cancel()
                with self.assertRaises(asyncio.CancelledError):
                    await asyncio.wait_for(conn_task, timeout=2.0)
            finally:
                for w in held:
                    w.close()
                silent_srv.close()
                await silent_srv.wait_closed()

            # 4. CancelledError during spawn() kills and reaps child cleanly
            spawn_task = asyncio.create_task(
                AsyncIpcClient.spawn(
                    [sys.executable, "-c", "import time; time.sleep(30)"],
                    handshake_timeout=10.0,
                )
            )
            await asyncio.sleep(0.05)
            spawn_task.cancel()
            with self.assertRaises(asyncio.CancelledError):
                await asyncio.wait_for(spawn_task, timeout=3.0)

        asyncio.run(run())

    def test_peer_write_half_close_with_saturated_outbound_and_windows_sddl(self) -> None:
        if sys.platform == "win32":
            from synurang import ipc as ipc_mod

            sddl = ipc_mod._win_current_owner_sddl()
            self.assertTrue(sddl.startswith("O:S-"), f"unexpected SDDL prefix: {sddl}")
            self.assertIn("D:P(D;;GA;;;NU)(A;;GA;;;S-", sddl)
            self.assertTrue(sddl.endswith(")(A;;GA;;;SY)"), f"unexpected SDDL suffix: {sddl}")
            self.assertNotIn(";;;OW)", sddl)

        async def run() -> None:
            import struct

            srv = build_test_server(max_connections=1)

            async def big_flood(call: IpcServerCall) -> None:
                await call.recv_one()
                chunk = b"\xAB" * (32 * 1024)
                for _ in range(1000):
                    await call.send(chunk)

            srv.register("/synurang.test.Calls/BigFlood", False, True, big_flood)
            ep = await srv.listen("tcp://127.0.0.1:0")
            host, port_s = ep[len("tcp://"):].rsplit(":", 1)
            raw_writer = None
            try:
                raw_reader, raw_writer = await asyncio.open_connection(host, int(port_s))

                def pack_raw(call_id: int, kind: int, payload: bytes) -> bytes:
                    return struct.pack(">IIB", 5 + len(payload), call_id, kind) + payload

                raw_writer.write(pack_raw(0, 0x01, b"SIPC\x00\x01\x00\x00"))
                await raw_writer.drain()
                ack_hdr = await raw_reader.readexactly(9)
                ack_len, _, ack_kind = struct.unpack(">IIB", ack_hdr)
                self.assertEqual(ack_kind, 0x02)
                if ack_len > 5:
                    await raw_reader.readexactly(ack_len - 5)

                path_b = b"/synurang.test.Calls/BigFlood"
                open_payload = struct.pack(">BQH", (1 << 1) | (1 << 2), (1 << 64) - 1, len(path_b)) + path_b
                raw_writer.write(
                    pack_raw(1, 0x03, open_payload)
                    + pack_raw(1, 0x04, _encode_value(1))
                    + pack_raw(1, 0x05, b"")
                )
                await raw_writer.drain()

                # Let server fill kernel send buffer + 256-frame outbound queue without reading.
                await asyncio.sleep(0.12)

                # Write half-close ONLY while keeping socket open and unread.
                raw_writer.write_eof()

                # Because max_connections=1, client 2 can only succeed if conn 1 exited promptly.
                c2_ok = False
                deadline = time.monotonic() + 3.0
                while time.monotonic() < deadline:
                    try:
                        async with await AsyncIpcClient.connect(ep, handshake_timeout=1.0) as c2:
                            out = await asyncio.wait_for(
                                c2.unary("/synurang.test.Calls/Unary", _encode_value(77)),
                                timeout=2.0,
                            )
                            self.assertEqual(_decode_value(out), 77)
                            c2_ok = True
                            break
                    except Exception:
                        await asyncio.sleep(0.025)
                self.assertTrue(c2_ok, "second client failed: max_connections=1 leaked/deadlocked")

                await asyncio.wait_for(srv.graceful_stop(), timeout=3.0)
            finally:
                if raw_writer is not None:
                    raw_writer.close()
                await srv.stop()

        asyncio.run(run())

    def test_transient_win_pipe_accept_error_classification(self) -> None:
        from synurang import ipc as ipc_mod

        for code in (109, 232, 233, 535, 995):
            self.assertTrue(
                ipc_mod._is_transient_win_pipe_accept_error(OSError(code, "transient")),
                f"expected code {code} to be transient",
            )
            win_exc = OSError(0, "transient")
            win_exc.winerror = code  # type: ignore[attr-defined]
            self.assertTrue(
                ipc_mod._is_transient_win_pipe_accept_error(win_exc),
                f"expected winerror {code} to be transient",
            )
        self.assertFalse(ipc_mod._is_transient_win_pipe_accept_error(OSError(5, "access denied")))


if __name__ == "__main__":
    unittest.main()
