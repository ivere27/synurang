"""Zero-gRPC SIPC v1 multiplexed stream & IPC runtime for Python (sync + asyncio).

Matches the `ModuleHost` / `AsyncModuleHost` call contract so generated
`mode=client` classes work unchanged across FFI, Unix domain sockets,
1:1 spawned child processes (`socketpair`), TCP, and TLS streams.
"""
from __future__ import annotations

import asyncio
import collections
import concurrent.futures
import errno
import math
import os
import socket
import stat
import struct
import subprocess
import sys
import threading
import time
from collections.abc import AsyncIterator, Iterable, Iterator, Sequence
from typing import Any, Awaitable, Callable

from .errors import FfiError, PluginClosedError
from .module import RequestClosedError

ENV_VAR_IPC = "SYNURANG_IPC"
PROTOCOL_VERSION = 1
MAX_FRAME_PAYLOAD = 16 * 1024 * 1024
MAX_HANDSHAKE_PAYLOAD = 64 * 1024
HEADER_LEN = 9
MAGIC = b"SIPC"

KIND_HELLO = 0x01
KIND_HELLO_ACK = 0x02
KIND_OPEN = 0x03
KIND_MESSAGE = 0x04
KIND_HALF_CLOSE = 0x05
KIND_CANCEL = 0x06
KIND_TERMINAL = 0x07
KIND_GOAWAY = 0x08

OPEN_FLAG_REQUEST_STREAM = 1 << 0
OPEN_FLAG_RESPONSE_STREAM = 1 << 1
OPEN_FLAG_HAS_SHAPE = 1 << 2

GOAWAY_DRAIN = 0
GOAWAY_FORCE = 1
NO_TIMEOUT = (1 << 64) - 1

IpcMetadata = list[tuple[str, bytes]]


def _clamp_max_payload(value: int) -> int:
    return min(max(1024, value), MAX_FRAME_PAYLOAD)


def _normalize_handshake_timeout(timeout: float | None) -> float | None:
    if timeout is None:
        return None
    if not math.isfinite(timeout):
        raise ValueError("handshake_timeout must be a finite number")
    if timeout <= 0:
        return None
    return float(timeout)


async def _close_writer(writer: Any, *, abort: bool = False) -> None:
    transport = getattr(writer, "transport", None)
    try:
        if abort and transport is not None and hasattr(transport, "abort"):
            transport.abort()
        else:
            writer.close()
    except Exception:
        pass
    try:
        await asyncio.wait_for(writer.wait_closed(), timeout=0.2)
    except BaseException:
        if transport is not None and hasattr(transport, "abort"):
            try:
                transport.abort()
            except Exception:
                pass


def _encode_varint(value: int) -> bytes:
    value = value & 0xFFFFFFFFFFFFFFFF if value < 0 else value
    out = bytearray()
    while value >= 0x80:
        out.append((value & 0x7F) | 0x80)
        value >>= 7
    out.append(value)
    return bytes(out)


def _decode_utf8(raw: bytes, label: str) -> str:
    try:
        return raw.decode("utf-8")
    except UnicodeDecodeError as exc:
        raise FfiError(f"Invalid UTF-8 in {label}", grpc_code=13) from exc


def encode_core_error(grpc_code: int, message: str, app_code: int = 0) -> bytes:
    """Encodes a `core.v1.Error` protobuf payload (code=1, message=2, grpc_code=3)."""
    out = bytearray()
    if app_code != 0:
        out.append(0x08)
        out.extend(_encode_varint(app_code))
    if message:
        raw = message.encode("utf-8")
        out.append(0x12)
        out.extend(_encode_varint(len(raw)))
        out.extend(raw)
    if grpc_code != 0:
        out.append(0x18)
        out.extend(_encode_varint(grpc_code))
    return bytes(out)


def decode_core_error(code: int, payload: bytes) -> FfiError:
    decoded = FfiError.from_payload(payload)
    default_msg = "Call cancelled" if code == 1 else "Deadline exceeded" if code == 4 else f"RPC failed ({code})"
    return FfiError(decoded.message or default_msg, decoded.code, code, payload)


def _encode_metadata(meta: Sequence[tuple[str, bytes]] | None) -> bytes:
    if not meta:
        return b""
    if len(meta) > 0xFFFF:
        raise FfiError("Metadata entry count exceeds u16", grpc_code=3)
    parts = [struct.pack("!H", len(meta))]
    for key, val in meta:
        kb = key.encode("utf-8")
        vb = bytes(val)
        if len(kb) > 0xFFFF:
            raise FfiError("Metadata key exceeds u16", grpc_code=3)
        if len(vb) > 0xFFFFFFFF:
            raise FfiError("Metadata value exceeds u32", grpc_code=3)
        parts.append(struct.pack("!H", len(kb)))
        parts.append(kb)
        parts.append(struct.pack("!I", len(vb)))
        parts.append(vb)
    return b"".join(parts)


def _decode_metadata(buf: bytes, offset: int) -> IpcMetadata:
    if offset == len(buf):
        return []
    if len(buf) - offset < 2:
        raise FfiError("Truncated metadata count", grpc_code=13)
    (count,) = struct.unpack_from("!H", buf, offset)
    offset += 2
    out: IpcMetadata = []
    for _ in range(count):
        if len(buf) - offset < 2:
            raise FfiError("Truncated metadata key length", grpc_code=13)
        (klen,) = struct.unpack_from("!H", buf, offset)
        offset += 2
        if len(buf) - offset < klen + 4:
            raise FfiError("Truncated metadata entry", grpc_code=13)
        key = _decode_utf8(buf[offset : offset + klen], "metadata key")
        offset += klen
        (vlen,) = struct.unpack_from("!I", buf, offset)
        offset += 4
        if len(buf) - offset < vlen:
            raise FfiError("Truncated metadata value", grpc_code=13)
        val = bytes(buf[offset : offset + vlen])
        offset += vlen
        out.append((key, val))
    return out


def _pack_frame(call_id: int, kind: int, payload: bytes, max_payload: int) -> bytes:
    if len(payload) > max_payload:
        raise FfiError(f"IPC frame size {len(payload)} exceeds limit {max_payload}", grpc_code=8)
    return struct.pack("!IIB", 5 + len(payload), call_id & 0xFFFFFFFF, kind & 0xFF) + payload


async def _read_frame(reader: asyncio.StreamReader, max_payload: int) -> tuple[int, int, bytes] | None:
    try:
        hdr = await reader.readexactly(HEADER_LEN)
    except asyncio.IncompleteReadError as exc:
        if len(exc.partial) == 0:
            return None
        raise FfiError("IPC stream closed mid-header", grpc_code=14) from exc
    total_len, call_id, kind = struct.unpack("!IIB", hdr)
    if total_len < 5:
        raise FfiError(f"Invalid IPC frame length {total_len}", grpc_code=3)
    payload_len = total_len - 5
    if payload_len > max_payload:
        raise FfiError(f"IPC frame payload {payload_len} exceeds limit {max_payload}", grpc_code=8)
    if payload_len == 0:
        return call_id, kind, b""
    if payload_len <= 65536:
        try:
            payload = await reader.readexactly(payload_len)
        except asyncio.IncompleteReadError as exc:
            raise FfiError("IPC stream closed mid-payload", grpc_code=14) from exc
        return call_id, kind, payload
    chunks: list[bytes] = []
    remaining = payload_len
    while remaining > 0:
        step = 65536 if remaining > 65536 else remaining
        try:
            chunk = await reader.readexactly(step)
        except asyncio.IncompleteReadError as exc:
            raise FfiError("IPC stream closed mid-payload", grpc_code=14) from exc
        chunks.append(chunk)
        remaining -= len(chunk)
    return call_id, kind, b"".join(chunks)


def _encode_hello(flags: int, meta: Sequence[tuple[str, bytes]] | None) -> bytes:
    return MAGIC + struct.pack("!HH", PROTOCOL_VERSION, flags) + _encode_metadata(meta)


def _decode_hello(buf: bytes) -> tuple[int, int, IpcMetadata]:
    if len(buf) < 8 or buf[:4] != MAGIC:
        raise FfiError("Invalid HELLO frame", grpc_code=13)
    version, flags = struct.unpack_from("!HH", buf, 4)
    return version, flags, _decode_metadata(buf, 8)


def _encode_hello_ack(status: int, message: str, meta: Sequence[tuple[str, bytes]] | None) -> bytes:
    mb = message.encode("utf-8")
    if len(mb) > 0xFFFF:
        raise FfiError("HELLO_ACK message exceeds u16", grpc_code=3)
    return struct.pack("!HBH", PROTOCOL_VERSION, status & 0xFF, len(mb)) + mb + _encode_metadata(meta)


def _decode_hello_ack(buf: bytes) -> tuple[int, int, str, IpcMetadata]:
    if len(buf) < 5:
        raise FfiError("Truncated HELLO_ACK frame", grpc_code=13)
    version, status, mlen = struct.unpack_from("!HBH", buf, 0)
    if len(buf) < 5 + mlen:
        raise FfiError("Truncated HELLO_ACK message", grpc_code=13)
    msg = _decode_utf8(buf[5 : 5 + mlen], "HELLO_ACK message")
    return version, status, msg, _decode_metadata(buf, 5 + mlen)


def _encode_open(
    path: str,
    request_stream: bool,
    response_stream: bool,
    timeout_ms: int | None,
    meta: Sequence[tuple[str, bytes]] | None,
) -> bytes:
    pb = path.encode("utf-8")
    if len(pb) > 0xFFFF:
        raise FfiError("Method path exceeds u16", grpc_code=3)
    flags = OPEN_FLAG_HAS_SHAPE
    if request_stream:
        flags |= OPEN_FLAG_REQUEST_STREAM
    if response_stream:
        flags |= OPEN_FLAG_RESPONSE_STREAM
    if timeout_ms is None:
        raw_timeout = NO_TIMEOUT
    else:
        if timeout_ms < 0 or timeout_ms >= NO_TIMEOUT:
            raise FfiError("Timeout is out of range", grpc_code=3)
        raw_timeout = timeout_ms
    return struct.pack("!BQH", flags, raw_timeout, len(pb)) + pb + _encode_metadata(meta)


def _decode_open(buf: bytes) -> tuple[bool, bool, bool, int | None, str, IpcMetadata]:
    if len(buf) < 11:
        raise FfiError("Truncated OPEN frame", grpc_code=13)
    flags, raw_timeout, plen = struct.unpack_from("!BQH", buf, 0)
    if len(buf) < 11 + plen:
        raise FfiError("Truncated OPEN path", grpc_code=13)
    path = _decode_utf8(buf[11 : 11 + plen], "OPEN path")
    timeout_ms = None if raw_timeout == NO_TIMEOUT else raw_timeout
    return (
        bool(flags & OPEN_FLAG_REQUEST_STREAM),
        bool(flags & OPEN_FLAG_RESPONSE_STREAM),
        bool(flags & OPEN_FLAG_HAS_SHAPE),
        timeout_ms,
        path,
        _decode_metadata(buf, 11 + plen),
    )


def _encode_terminal(code: int, details: bytes, trailers: Sequence[tuple[str, bytes]] | None) -> bytes:
    if len(details) > 0xFFFFFFFF:
        raise FfiError("Terminal details exceed u32", grpc_code=13)
    return struct.pack("!BI", code & 0xFF, len(details)) + details + _encode_metadata(trailers)


def _decode_terminal(buf: bytes) -> tuple[int, bytes, IpcMetadata]:
    if len(buf) < 5:
        raise FfiError("Truncated TERMINAL frame", grpc_code=13)
    code, dlen = struct.unpack_from("!BI", buf, 0)
    if len(buf) < 5 + dlen:
        raise FfiError("Truncated TERMINAL details", grpc_code=13)
    details = bytes(buf[5 : 5 + dlen])
    return code, details, _decode_metadata(buf, 5 + dlen)


def _encode_goaway(reason: int, message: str) -> bytes:
    mb = message.encode("utf-8")
    if len(mb) > 0xFFFF:
        raise FfiError("GOAWAY message exceeds u16", grpc_code=3)
    return struct.pack("!BH", reason & 0xFF, len(mb)) + mb


def _decode_goaway(buf: bytes) -> tuple[int, str]:
    if len(buf) < 3:
        raise FfiError("Truncated GOAWAY frame", grpc_code=13)
    reason, mlen = struct.unpack_from("!BH", buf, 0)
    if len(buf) < 3 + mlen:
        raise FfiError("Truncated GOAWAY message", grpc_code=13)
    return reason, _decode_utf8(buf[3 : 3 + mlen], "GOAWAY message")


def _normalize_pipe_name(raw: str) -> str:
    if "\x00" in raw:
        raise ValueError("Pipe endpoint name must not contain NUL")
    if raw.startswith("\\\\"):
        if not raw.startswith("\\\\.\\pipe\\"):
            raise ValueError(f"Remote or invalid Windows pipe path rejected: {raw}")
        rest = raw[len("\\\\.\\pipe\\") :]
    else:
        rest = raw
    if not rest or rest.startswith("\\") or rest.startswith("/"):
        raise ValueError(f"Invalid pipe endpoint name: {raw}")
    parts = rest.replace("/", "\\").split("\\")
    if ".." in parts:
        raise ValueError(f"Pipe endpoint name must not contain '..': {raw}")
    return "\\\\.\\pipe\\" + rest


def _parse_endpoint(raw: str, *, allow_port_zero: bool = True) -> tuple[str, Any]:
    trimmed = raw.strip()
    if not trimmed:
        raise ValueError("IPC endpoint must not be empty")
    if "\x00" in trimmed:
        raise ValueError("IPC endpoint must not contain NUL")
    pipe_rest: str | None = None
    if trimmed.startswith("pipe://"):
        pipe_rest = trimmed[len("pipe://") :]
    elif trimmed.startswith("pipe:"):
        pipe_rest = trimmed[len("pipe:") :]
    elif trimmed.startswith("\\\\.\\pipe\\"):
        pipe_rest = trimmed
    if pipe_rest is not None:
        if not pipe_rest:
            raise ValueError("pipe endpoint name is empty")
        normalized = _normalize_pipe_name(pipe_rest)
        if sys.platform != "win32":
            raise FfiError(
                "Windows named pipes are only supported on Windows; use unix:// or tcp://",
                grpc_code=12,
            )
        return ("pipe", normalized)
    if trimmed.startswith("unix://"):
        p = trimmed[len("unix://") :]
        if not p:
            raise ValueError("unix:// endpoint path is empty")
        return ("unix", p)
    if trimmed.startswith("tcp://"):
        addr = trimmed[len("tcp://") :]
        if addr.startswith("["):
            close_idx = addr.find("]")
            if close_idx == -1:
                raise ValueError(f"Malformed IPv6 tcp:// endpoint: {trimmed}")
            host = addr[1:close_idx]
            rest = addr[close_idx + 1 :]
            if not rest.startswith(":"):
                raise ValueError(f"Missing port in tcp:// endpoint: {trimmed}")
            port_str = rest[1:]
        else:
            host, sep, port_str = addr.rpartition(":")
            if not sep or not host or ":" in host:
                raise ValueError(f"Invalid tcp:// endpoint: {trimmed}")
        if not host:
            raise ValueError(f"Missing host in tcp:// endpoint: {trimmed}")
        if not port_str or not port_str.isdigit():
            raise ValueError(f"Invalid port in tcp:// endpoint: {trimmed}")
        port = int(port_str)
        min_port = 0 if allow_port_zero else 1
        if port < min_port or port > 65535:
            raise ValueError(f"Port out of range in tcp:// endpoint: {trimmed}")
        return ("tcp", (host, port))
    if "://" in trimmed:
        raise ValueError(f"Unsupported IPC endpoint scheme: {trimmed}")
    if trimmed.startswith("\\\\"):
        raise ValueError(f"Unsupported remote UNC IPC endpoint: {trimmed}")
    return ("unix", trimmed)


if sys.platform == "win32":
    import ctypes
    from ctypes import wintypes

    _kernel32 = ctypes.WinDLL("kernel32", use_last_error=True)
    _advapi32 = ctypes.WinDLL("advapi32", use_last_error=True)

    class _OVERLAPPED(ctypes.Structure):
        _fields_ = [
            ("Internal", ctypes.c_size_t),
            ("InternalHigh", ctypes.c_size_t),
            ("Offset", wintypes.DWORD),
            ("OffsetHigh", wintypes.DWORD),
            ("hEvent", wintypes.HANDLE),
        ]

    class _SECURITY_ATTRIBUTES(ctypes.Structure):
        _fields_ = [
            ("nLength", wintypes.DWORD),
            ("lpSecurityDescriptor", wintypes.LPVOID),
            ("bInheritHandle", wintypes.BOOL),
        ]

    class _SID_AND_ATTRIBUTES(ctypes.Structure):
        _fields_ = [
            ("Sid", wintypes.LPVOID),
            ("Attributes", wintypes.DWORD),
        ]

    _kernel32.GetCurrentProcess.argtypes = []
    _kernel32.GetCurrentProcess.restype = wintypes.HANDLE

    _advapi32.OpenProcessToken.argtypes = [
        wintypes.HANDLE,
        wintypes.DWORD,
        ctypes.POINTER(wintypes.HANDLE),
    ]
    _advapi32.OpenProcessToken.restype = wintypes.BOOL

    _advapi32.GetTokenInformation.argtypes = [
        wintypes.HANDLE,
        wintypes.DWORD,
        wintypes.LPVOID,
        wintypes.DWORD,
        ctypes.POINTER(wintypes.DWORD),
    ]
    _advapi32.GetTokenInformation.restype = wintypes.BOOL

    _advapi32.ConvertSidToStringSidW.argtypes = [
        wintypes.LPVOID,
        ctypes.POINTER(ctypes.c_void_p),
    ]
    _advapi32.ConvertSidToStringSidW.restype = wintypes.BOOL

    _advapi32.ConvertStringSecurityDescriptorToSecurityDescriptorW.argtypes = [
        wintypes.LPCWSTR,
        wintypes.DWORD,
        ctypes.POINTER(wintypes.LPVOID),
        ctypes.POINTER(wintypes.DWORD),
    ]
    _advapi32.ConvertStringSecurityDescriptorToSecurityDescriptorW.restype = wintypes.BOOL

    _kernel32.LocalFree.argtypes = [wintypes.LPVOID]
    _kernel32.LocalFree.restype = wintypes.LPVOID

    _kernel32.CreateNamedPipeW.argtypes = [
        wintypes.LPCWSTR,
        wintypes.DWORD,
        wintypes.DWORD,
        wintypes.DWORD,
        wintypes.DWORD,
        wintypes.DWORD,
        wintypes.DWORD,
        wintypes.LPVOID,
    ]
    _kernel32.CreateNamedPipeW.restype = wintypes.HANDLE

    _kernel32.CreateFileW.argtypes = [
        wintypes.LPCWSTR,
        wintypes.DWORD,
        wintypes.DWORD,
        wintypes.LPVOID,
        wintypes.DWORD,
        wintypes.DWORD,
        wintypes.HANDLE,
    ]
    _kernel32.CreateFileW.restype = wintypes.HANDLE

    _kernel32.ConnectNamedPipe.argtypes = [wintypes.HANDLE, ctypes.POINTER(_OVERLAPPED)]
    _kernel32.ConnectNamedPipe.restype = wintypes.BOOL

    _kernel32.ReadFile.argtypes = [
        wintypes.HANDLE,
        wintypes.LPVOID,
        wintypes.DWORD,
        ctypes.POINTER(wintypes.DWORD),
        ctypes.POINTER(_OVERLAPPED),
    ]
    _kernel32.ReadFile.restype = wintypes.BOOL

    _kernel32.WriteFile.argtypes = [
        wintypes.HANDLE,
        wintypes.LPCVOID,
        wintypes.DWORD,
        ctypes.POINTER(wintypes.DWORD),
        ctypes.POINTER(_OVERLAPPED),
    ]
    _kernel32.WriteFile.restype = wintypes.BOOL

    _kernel32.GetOverlappedResult.argtypes = [
        wintypes.HANDLE,
        ctypes.POINTER(_OVERLAPPED),
        ctypes.POINTER(wintypes.DWORD),
        wintypes.BOOL,
    ]
    _kernel32.GetOverlappedResult.restype = wintypes.BOOL

    _kernel32.CancelIoEx.argtypes = [wintypes.HANDLE, ctypes.POINTER(_OVERLAPPED)]
    _kernel32.CancelIoEx.restype = wintypes.BOOL

    _kernel32.CreateEventW.argtypes = [
        wintypes.LPVOID,
        wintypes.BOOL,
        wintypes.BOOL,
        wintypes.LPCWSTR,
    ]
    _kernel32.CreateEventW.restype = wintypes.HANDLE

    _kernel32.ResetEvent.argtypes = [wintypes.HANDLE]
    _kernel32.ResetEvent.restype = wintypes.BOOL

    _kernel32.WaitForSingleObject.argtypes = [wintypes.HANDLE, wintypes.DWORD]
    _kernel32.WaitForSingleObject.restype = wintypes.DWORD

    _kernel32.CloseHandle.argtypes = [wintypes.HANDLE]
    _kernel32.CloseHandle.restype = wintypes.BOOL

    _INVALID_HANDLE_VALUE = ctypes.c_void_p(-1).value
    _PIPE_ACCESS_DUPLEX = 0x3
    _FILE_FLAG_OVERLAPPED = 0x40000000
    _FILE_FLAG_FIRST_PIPE_INSTANCE = 0x00080000
    _PIPE_TYPE_BYTE = 0x0
    _PIPE_READMODE_BYTE = 0x0
    _PIPE_WAIT = 0x0
    _PIPE_REJECT_REMOTE_CLIENTS = 0x00000008
    _SECURITY_SQOS_PRESENT = 0x00100000
    _SECURITY_ANONYMOUS = 0x00000000
    _SDDL_REVISION_1 = 1
    _TOKEN_QUERY = 0x0008
    _TOKEN_USER_CLASS = 1
    _ERROR_INSUFFICIENT_BUFFER = 122
    _win_owner_sddl_lock = threading.Lock()
    _win_owner_sddl_cache: str | None = None

    def _win_current_owner_sddl() -> str:
        global _win_owner_sddl_cache
        with _win_owner_sddl_lock:
            if _win_owner_sddl_cache is not None:
                return _win_owner_sddl_cache

        token = wintypes.HANDLE()
        if not _advapi32.OpenProcessToken(
            _kernel32.GetCurrentProcess(),
            _TOKEN_QUERY,
            ctypes.byref(token),
        ):
            err = ctypes.get_last_error()
            raise OSError(err, f"OpenProcessToken failed (winerr={err})")
        try:
            needed = wintypes.DWORD(0)
            _advapi32.GetTokenInformation(
                token,
                _TOKEN_USER_CLASS,
                None,
                0,
                ctypes.byref(needed),
            )
            if needed.value < ctypes.sizeof(_SID_AND_ATTRIBUTES):
                err = ctypes.get_last_error()
                raise OSError(err, f"GetTokenInformation(TokenUser) size query failed (winerr={err})")
            buf = ctypes.create_string_buffer(needed.value)
            if not _advapi32.GetTokenInformation(
                token,
                _TOKEN_USER_CLASS,
                buf,
                needed.value,
                ctypes.byref(needed),
            ):
                err = ctypes.get_last_error()
                raise OSError(err, f"GetTokenInformation(TokenUser) failed (winerr={err})")
            tu = _SID_AND_ATTRIBUTES.from_buffer(buf)
            sid_ptr = ctypes.c_void_p()
            if not _advapi32.ConvertSidToStringSidW(tu.Sid, ctypes.byref(sid_ptr)) or not sid_ptr.value:
                err = ctypes.get_last_error()
                raise OSError(err, f"ConvertSidToStringSidW failed (winerr={err})")
            try:
                user_sid = ctypes.wstring_at(sid_ptr.value)
            finally:
                _kernel32.LocalFree(sid_ptr)
        finally:
            _kernel32.CloseHandle(token)

        if not user_sid.startswith("S-"):
            raise OSError(0, f"Unexpected user SID format: {user_sid!r}")

        # Explicit owner + protected DACL: deny Network (NU), allow current token user SID & SYSTEM.
        # Avoids SDDL `OW` (OWNER RIGHTS) which maps to BUILTIN\Administrators under UAC elevation.
        sddl = f"O:{user_sid}D:P(D;;GA;;;NU)(A;;GA;;;{user_sid})(A;;GA;;;SY)"
        with _win_owner_sddl_lock:
            if _win_owner_sddl_cache is None:
                _win_owner_sddl_cache = sddl
            return _win_owner_sddl_cache
    _GENERIC_READ = 0x80000000
    _GENERIC_WRITE = 0x40000000
    _OPEN_EXISTING = 3
    _ERROR_FILE_NOT_FOUND = 2
    _ERROR_BROKEN_PIPE = 109
    _ERROR_PIPE_BUSY = 231
    _ERROR_NO_DATA = 232
    _ERROR_PIPE_CONNECTED = 535
    _ERROR_OPERATION_ABORTED = 995
    _ERROR_IO_PENDING = 997
    _WAIT_OBJECT_0 = 0
    _WAIT_TIMEOUT = 0x102
    _WAIT_INFINITE = 0xFFFFFFFF

    def _win_valid_handle(h: int | None) -> bool:
        return h is not None and h != 0 and h != _INVALID_HANDLE_VALUE

    def _win_create_event() -> int:
        ev = _kernel32.CreateEventW(None, True, False, None)
        if not _win_valid_handle(ev):
            err = ctypes.get_last_error()
            raise OSError(err, f"CreateEventW failed (winerr={err})")
        return int(ev)

    def _win_create_named_pipe(name: str, max_instances: int, *, first: bool) -> int:
        open_mode = _PIPE_ACCESS_DUPLEX | _FILE_FLAG_OVERLAPPED
        if first:
            open_mode |= _FILE_FLAG_FIRST_PIPE_INSTANCE
        pipe_mode = _PIPE_TYPE_BYTE | _PIPE_READMODE_BYTE | _PIPE_WAIT | _PIPE_REJECT_REMOTE_CLIENTS
        sddl = _win_current_owner_sddl()
        sd = wintypes.LPVOID()
        if not _advapi32.ConvertStringSecurityDescriptorToSecurityDescriptorW(
            sddl,
            _SDDL_REVISION_1,
            ctypes.byref(sd),
            None,
        ):
            err = ctypes.get_last_error()
            raise OSError(err, f"ConvertStringSecurityDescriptorToSecurityDescriptorW failed (winerr={err})")
        try:
            sa = _SECURITY_ATTRIBUTES(
                ctypes.sizeof(_SECURITY_ATTRIBUTES),
                sd.value,
                False,
            )
            h = _kernel32.CreateNamedPipeW(
                name,
                open_mode,
                pipe_mode,
                max_instances,
                65536,
                65536,
                0,
                ctypes.byref(sa),
            )
        finally:
            _kernel32.LocalFree(sd)
        if not _win_valid_handle(h):
            err = ctypes.get_last_error()
            raise OSError(err, f"CreateNamedPipeW({name}) failed (winerr={err})")
        return int(h)

    def _win_dial_pipe(name: str, timeout: float | None = 0.5) -> int:
        dial_timeout = 0.5 if timeout is None else max(0.0, timeout)
        deadline = time.monotonic() + dial_timeout
        while True:
            h = _kernel32.CreateFileW(
                name,
                _GENERIC_READ | _GENERIC_WRITE,
                0,
                None,
                _OPEN_EXISTING,
                _FILE_FLAG_OVERLAPPED | _SECURITY_SQOS_PRESENT | _SECURITY_ANONYMOUS,
                None,
            )
            if _win_valid_handle(h):
                return int(h)
            err = ctypes.get_last_error()
            if err not in (_ERROR_FILE_NOT_FOUND, _ERROR_PIPE_BUSY):
                raise OSError(err, f"CreateFileW({name}) failed (winerr={err})")
            if time.monotonic() >= deadline:
                raise OSError(err, f"CreateFileW({name}) timed out (winerr={err})")
            time.sleep(0.01)

    class _WinPipeHandle:
        """Refcounted Win32 pipe handle closed only after all in-flight I/O finishes."""

        def __init__(self, handle: int) -> None:
            self._handle: int | None = handle
            self._closed = False
            self._refs = 1
            self._lock = threading.Lock()
            self._zero_event = threading.Event()
            self._read_event = _win_create_event()
            try:
                self._write_event = _win_create_event()
            except Exception:
                _kernel32.CloseHandle(self._read_event)
                self._read_event = 0
                raise

        @property
        def read_event(self) -> int:
            return self._read_event

        @property
        def write_event(self) -> int:
            return self._write_event

        def is_closed(self) -> bool:
            with self._lock:
                return self._closed

        def acquire(self) -> int | None:
            with self._lock:
                if self._closed or self._handle is None:
                    return None
                self._refs += 1
                return self._handle

        def release(self) -> None:
            to_close: int | None = None
            read_ev = 0
            write_ev = 0
            with self._lock:
                self._refs -= 1
                if self._refs == 0:
                    to_close = self._handle
                    self._handle = None
                    read_ev = self._read_event
                    self._read_event = 0
                    write_ev = self._write_event
                    self._write_event = 0
            if to_close is not None:
                _kernel32.CloseHandle(to_close)
                if read_ev:
                    _kernel32.CloseHandle(read_ev)
                if write_ev:
                    _kernel32.CloseHandle(write_ev)
                self._zero_event.set()

        def close(self) -> None:
            with self._lock:
                if self._closed:
                    return
                self._closed = True
                h = self._handle
            if h is not None:
                _kernel32.CancelIoEx(h, None)
            self.release()

        def wait_closed(self) -> None:
            self._zero_event.wait()

    class _WinPipeReader:
        """Asyncio-compatible buffered reader backed by overlapped ReadFile in a worker thread."""

        def __init__(self, handle: _WinPipeHandle) -> None:
            self._handle = handle
            self._buf = bytearray()
            self._read_lock = asyncio.Lock()
            self._io_lock = threading.Lock()

        def _read_chunk(self, max_bytes: int) -> bytes:
            with self._io_lock:
                h = self._handle.acquire()
                if h is None:
                    return b""
                try:
                    ev = self._handle.read_event
                    _kernel32.ResetEvent(ev)
                    buf = ctypes.create_string_buffer(max_bytes)
                    ov = _OVERLAPPED()
                    ov.hEvent = ev
                    transferred = wintypes.DWORD(0)
                    ok = _kernel32.ReadFile(
                        h,
                        buf,
                        max_bytes,
                        ctypes.byref(transferred),
                        ctypes.byref(ov),
                    )
                    if ok:
                        return buf.raw[: transferred.value]
                    err = ctypes.get_last_error()
                    if err in (_ERROR_BROKEN_PIPE, _ERROR_NO_DATA, _ERROR_OPERATION_ABORTED):
                        return b""
                    if err != _ERROR_IO_PENDING:
                        raise OSError(err, f"ReadFile failed (winerr={err})")
                    if self._handle.is_closed():
                        _kernel32.CancelIoEx(h, ctypes.byref(ov))
                    _kernel32.WaitForSingleObject(ev, _WAIT_INFINITE)
                    ok = _kernel32.GetOverlappedResult(
                        h,
                        ctypes.byref(ov),
                        ctypes.byref(transferred),
                        True,
                    )
                    if ok:
                        return buf.raw[: transferred.value]
                    err = ctypes.get_last_error()
                    if err in (_ERROR_BROKEN_PIPE, _ERROR_NO_DATA, _ERROR_OPERATION_ABORTED):
                        return b""
                    raise OSError(err, f"ReadFile overlapped result failed (winerr={err})")
                finally:
                    self._handle.release()

        async def readexactly(self, n: int) -> bytes:
            if n == 0:
                return b""
            async with self._read_lock:
                while len(self._buf) < n:
                    chunk = await asyncio.to_thread(self._read_chunk, 65536)
                    if not chunk:
                        partial = bytes(self._buf)
                        self._buf.clear()
                        raise asyncio.IncompleteReadError(partial, n)
                    self._buf.extend(chunk)
                out = bytes(self._buf[:n])
                del self._buf[:n]
                return out

    class _WinPipeWriter:
        """Asyncio-compatible writer backed by overlapped WriteFile in a worker thread."""

        def __init__(self, handle: _WinPipeHandle) -> None:
            self._handle = handle
            self._buf = bytearray()
            self._write_lock = asyncio.Lock()
            self._io_lock = threading.Lock()

        def write(self, data: bytes | bytearray | memoryview) -> None:
            if self._handle.is_closed():
                raise BrokenPipeError("Windows named pipe is closed")
            self._buf.extend(data)

        def _write_all(self, data: bytes) -> None:
            with self._io_lock:
                h = self._handle.acquire()
                if h is None:
                    raise BrokenPipeError("Windows named pipe is closed")
                try:
                    ev = self._handle.write_event
                    view = memoryview(data)
                    offset = 0
                    total = len(data)
                    while offset < total:
                        chunk = view[offset : offset + (1 << 20)].tobytes()
                        _kernel32.ResetEvent(ev)
                        buf = ctypes.create_string_buffer(chunk, len(chunk))
                        ov = _OVERLAPPED()
                        ov.hEvent = ev
                        transferred = wintypes.DWORD(0)
                        ok = _kernel32.WriteFile(
                            h,
                            buf,
                            len(chunk),
                            ctypes.byref(transferred),
                            ctypes.byref(ov),
                        )
                        if ok:
                            if transferred.value == 0:
                                raise BrokenPipeError("WriteFile transferred 0 bytes")
                            offset += transferred.value
                            continue
                        err = ctypes.get_last_error()
                        if err in (_ERROR_BROKEN_PIPE, _ERROR_NO_DATA, _ERROR_OPERATION_ABORTED):
                            raise BrokenPipeError(f"WriteFile pipe closed (winerr={err})")
                        if err != _ERROR_IO_PENDING:
                            raise OSError(err, f"WriteFile failed (winerr={err})")
                        if self._handle.is_closed():
                            _kernel32.CancelIoEx(h, ctypes.byref(ov))
                        _kernel32.WaitForSingleObject(ev, _WAIT_INFINITE)
                        ok = _kernel32.GetOverlappedResult(
                            h,
                            ctypes.byref(ov),
                            ctypes.byref(transferred),
                            True,
                        )
                        if not ok:
                            err = ctypes.get_last_error()
                            if err in (_ERROR_BROKEN_PIPE, _ERROR_NO_DATA, _ERROR_OPERATION_ABORTED):
                                raise BrokenPipeError(f"WriteFile pipe closed (winerr={err})")
                            raise OSError(err, f"WriteFile overlapped result failed (winerr={err})")
                        if transferred.value == 0:
                            raise BrokenPipeError("WriteFile transferred 0 bytes")
                        offset += transferred.value
                finally:
                    self._handle.release()

        async def drain(self) -> None:
            async with self._write_lock:
                if not self._buf:
                    return
                data = bytes(self._buf)
                self._buf.clear()
                await asyncio.to_thread(self._write_all, data)

        def get_extra_info(self, name: str, default: Any = None) -> Any:
            return default

        def close(self) -> None:
            self._handle.close()

        async def wait_closed(self) -> None:
            await asyncio.to_thread(self._handle.wait_closed)

    def _win_pipe_streams(handle: int) -> tuple[_WinPipeReader, _WinPipeWriter]:
        shared = _WinPipeHandle(handle)
        return _WinPipeReader(shared), _WinPipeWriter(shared)

    def _win_wait_child_connect(
        handle: int,
        proc: subprocess.Popen[Any],
        timeout: float | None,
    ) -> None:
        ev = _win_create_event()
        try:
            _kernel32.ResetEvent(ev)
            ov = _OVERLAPPED()
            ov.hEvent = ev
            ok = _kernel32.ConnectNamedPipe(handle, ctypes.byref(ov))
            if ok:
                return
            err = ctypes.get_last_error()
            if err == _ERROR_PIPE_CONNECTED:
                return
            if err != _ERROR_IO_PENDING:
                raise FfiError(f"ConnectNamedPipe failed (winerr={err})", grpc_code=14)
            deadline = None if timeout is None else time.monotonic() + timeout
            transferred = wintypes.DWORD(0)
            while True:
                rc = _kernel32.WaitForSingleObject(ev, 25)
                if rc == _WAIT_OBJECT_0:
                    ok = _kernel32.GetOverlappedResult(
                        handle,
                        ctypes.byref(ov),
                        ctypes.byref(transferred),
                        True,
                    )
                    if ok:
                        return
                    err = ctypes.get_last_error()
                    if err == _ERROR_PIPE_CONNECTED:
                        return
                    raise FfiError(f"ConnectNamedPipe failed (winerr={err})", grpc_code=14)
                if rc == _WAIT_TIMEOUT:
                    exit_code = proc.poll()
                    if exit_code is not None:
                        _kernel32.CancelIoEx(handle, ctypes.byref(ov))
                        _kernel32.GetOverlappedResult(
                            handle,
                            ctypes.byref(ov),
                            ctypes.byref(transferred),
                            True,
                        )
                        raise FfiError(
                            f"IPC child exited before connecting (exit code {exit_code})",
                            grpc_code=14,
                        )
                    if deadline is not None and time.monotonic() >= deadline:
                        _kernel32.CancelIoEx(handle, ctypes.byref(ov))
                        _kernel32.GetOverlappedResult(
                            handle,
                            ctypes.byref(ov),
                            ctypes.byref(transferred),
                            True,
                        )
                        raise FfiError("IPC child connect timed out", grpc_code=4)
                    continue
                _kernel32.CancelIoEx(handle, ctypes.byref(ov))
                _kernel32.GetOverlappedResult(
                    handle,
                    ctypes.byref(ov),
                    ctypes.byref(transferred),
                    True,
                )
                raise FfiError(f"WaitForSingleObject failed (rc={rc})", grpc_code=14)
        finally:
            _kernel32.CloseHandle(ev)

    class _WinPipeListener:
        """Accepts connections on a Windows named pipe using overlapped ConnectNamedPipe."""

        def __init__(self, name: str, first_handle: int) -> None:
            self.name = name
            self._lock = threading.Lock()
            self._closed = False
            self._cur: int | None = first_handle
            self._accepting: int | None = None
            self.task: asyncio.Task[None] | None = None

        def _is_closed(self) -> bool:
            with self._lock:
                return self._closed

        def _accept_one(self) -> int | None:
            with self._lock:
                if self._closed:
                    return None
                h = self._cur
                self._cur = None
            if h is None:
                h = _win_create_named_pipe(self.name, 255, first=False)
                with self._lock:
                    if self._closed:
                        _kernel32.CloseHandle(h)
                        return None
                    self._accepting = h
            else:
                with self._lock:
                    if self._closed:
                        _kernel32.CloseHandle(h)
                        return None
                    self._accepting = h

            try:
                ev = _win_create_event()
            except Exception:
                with self._lock:
                    self._accepting = None
                _kernel32.CloseHandle(h)
                raise
            err = 0
            ok = False
            try:
                _kernel32.ResetEvent(ev)
                ov = _OVERLAPPED()
                ov.hEvent = ev
                ok = bool(_kernel32.ConnectNamedPipe(h, ctypes.byref(ov)))
                if not ok:
                    err = ctypes.get_last_error()
                    if err == _ERROR_PIPE_CONNECTED:
                        ok = True
                        err = 0
                    elif err == _ERROR_IO_PENDING:
                        if self._is_closed():
                            _kernel32.CancelIoEx(h, ctypes.byref(ov))
                        _kernel32.WaitForSingleObject(ev, _WAIT_INFINITE)
                        transferred = wintypes.DWORD(0)
                        ok = bool(
                            _kernel32.GetOverlappedResult(
                                h,
                                ctypes.byref(ov),
                                ctypes.byref(transferred),
                                True,
                            )
                        )
                        if not ok:
                            err = ctypes.get_last_error()
                            if err == _ERROR_PIPE_CONNECTED:
                                ok = True
                                err = 0
            finally:
                _kernel32.CloseHandle(ev)

            with self._lock:
                self._accepting = None
                closed = self._closed

            # Replenish the next listening pipe instance BEFORE closing `h` (even on transient
            # ConnectNamedPipe errors) so kernel pipe instance count stays 1 -> 2 -> 1.
            if not closed:
                try:
                    next_h = _win_create_named_pipe(self.name, 255, first=False)
                except OSError:
                    next_h = None
                if next_h is not None:
                    with self._lock:
                        if self._closed or self._cur is not None:
                            _kernel32.CloseHandle(next_h)
                        else:
                            self._cur = next_h

            if not ok or closed:
                _kernel32.CloseHandle(h)
                if closed or err == _ERROR_OPERATION_ABORTED:
                    return None
                raise OSError(err, f"ConnectNamedPipe({self.name}) failed (winerr={err})")

            return h

        def close(self) -> None:
            with self._lock:
                if self._closed:
                    return
                self._closed = True
                if self._accepting is not None:
                    _kernel32.CancelIoEx(self._accepting, None)
                cur = self._cur
                self._cur = None
            if cur is not None:
                _kernel32.CloseHandle(cur)


_TRANSIENT_WIN_PIPE_ACCEPT_ERRORS = frozenset({109, 232, 233, 535, 995})


def _is_transient_win_pipe_accept_error(exc: OSError) -> bool:
    code = getattr(exc, "winerror", None)
    if code is None:
        code = exc.errno
    return code in _TRANSIENT_WIN_PIPE_ACCEPT_ERRORS


async def _connect_endpoint(raw: str, *, timeout: float | None = None) -> tuple[Any, Any]:
    kind, target = _parse_endpoint(raw, allow_port_zero=False)
    try:
        if kind == "pipe":
            h = await asyncio.to_thread(_win_dial_pipe, target, timeout)
            try:
                return _win_pipe_streams(h)
            except BaseException:
                _kernel32.CloseHandle(h)
                raise
        if kind == "tcp":
            host, port = target
            coro = asyncio.open_connection(host, port)
            reader, writer = await (asyncio.wait_for(coro, timeout=timeout) if timeout is not None else coro)
            sock = writer.get_extra_info("socket")
            if sock is not None:
                try:
                    sock.setsockopt(socket.IPPROTO_TCP, socket.TCP_NODELAY, 1)
                except OSError:
                    pass
            return reader, writer
        coro = asyncio.open_unix_connection(target)
        return await (asyncio.wait_for(coro, timeout=timeout) if timeout is not None else coro)
    except asyncio.TimeoutError as exc:
        raise FfiError(f"IPC connect {raw} timed out", grpc_code=4) from exc
    except OSError as exc:
        raise FfiError(f"IPC connect {raw}: {exc}", grpc_code=14) from exc


_MAX_TIMER_SECONDS = 86400.0 * 365.0 * 100.0


def _probe_unix_socket_alive(path: str) -> bool:
    probe = socket.socket(socket.AF_UNIX, socket.SOCK_STREAM)
    try:
        probe.setblocking(False)
        probe.connect(path)
        return True
    except BlockingIOError:
        return True
    except OSError as exc:
        if exc.errno in (errno.ECONNREFUSED, errno.ENOENT):
            return False
        return True
    finally:
        probe.close()


# =============================================================================
# Async Client
# =============================================================================


class AsyncIpcCall:
    """One active multiplexed RPC call on an `AsyncIpcClient`."""

    def __init__(
        self,
        client: AsyncIpcClient,
        call_id: int,
        timeout: float | None,
    ) -> None:
        self._client = client
        self._call_id = call_id
        self._queue: asyncio.Queue[tuple[bool, bytes | None, FfiError | None, IpcMetadata]] = (
            asyncio.Queue()
        )
        self._ended = False
        self._closed = False
        self._half_closed = False
        self._request_closed = False
        self._server_terminated = False
        self._terminal_error: FfiError | None = None
        self._trailers: IpcMetadata = []
        self._timer: asyncio.TimerHandle | None = None
        if timeout is not None and 0 < timeout <= _MAX_TIMER_SECONDS:
            loop = asyncio.get_running_loop()
            self._timer = loop.call_later(timeout, self.cancel, 4)

    @property
    def trailers(self) -> IpcMetadata:
        return list(self._trailers)

    def _deliver_message(self, data: bytes) -> None:
        if not self._ended:
            self._queue.put_nowait((False, data, None, []))

    def _deliver_terminal(self, err: FfiError | None, trailers: IpcMetadata) -> None:
        if self._request_closed:
            return
        self._request_closed = True
        self._server_terminated = True
        if self._timer is not None:
            self._timer.cancel()
            self._timer = None
        self._queue.put_nowait((True, None, err, trailers))

    async def send(self, data: bytes | bytearray | memoryview) -> None:
        if self._terminal_error is not None:
            raise self._terminal_error
        if self._ended or self._half_closed or self._request_closed:
            raise RequestClosedError("provider stopped accepting requests")
        if self._closed:
            raise FfiError("call is closed", grpc_code=1)
        await self._client._write_frame(self._call_id, KIND_MESSAGE, bytes(data))

    async def half_close(self) -> None:
        if self._half_closed or self._ended or self._request_closed:
            return
        if self._terminal_error is not None:
            raise self._terminal_error
        if self._closed:
            raise FfiError("call is closed", grpc_code=1)
        self._half_closed = True
        await self._client._write_frame(self._call_id, KIND_HALF_CLOSE, b"")

    close_send = half_close

    async def recv(self) -> bytes | None:
        if self._ended:
            if self._terminal_error is not None:
                raise self._terminal_error
            return None
        is_term, data, err, trailers = await self._queue.get()
        if not is_term:
            return data
        self._ended = True
        self._trailers = trailers
        if self._terminal_error is None and err is not None:
            self._terminal_error = err
        if self._terminal_error is not None:
            raise self._terminal_error
        return None

    async def result(self) -> bytes:
        resp = await self.recv()
        if resp is None:
            raise FfiError("unary RPC returned no response", grpc_code=13)
        if await self.recv() is not None:
            self.close()
            raise FfiError("unary RPC returned multiple responses", grpc_code=13)
        return resp

    def cancel(self, code: int = 1) -> None:
        if code < 1 or code > 16:
            raise ValueError("cancellation status must be 1..16")
        if self._ended or self._server_terminated:
            return
        self._ended = True
        self._request_closed = True
        if self._timer is not None:
            self._timer.cancel()
            self._timer = None
        msg = "Deadline exceeded" if code == 4 else "Call cancelled"
        self._terminal_error = FfiError(msg, grpc_code=code)
        self._client._remove_call(self._call_id)
        self._queue.put_nowait((True, None, self._terminal_error, []))
        self._client._schedule_write(self._call_id, KIND_CANCEL, bytes([code]))

    def close(self) -> None:
        if self._closed:
            return
        if not self._ended and not self._server_terminated:
            self.cancel(1)
        self._closed = True

    def __aiter__(self):
        return self

    async def __anext__(self) -> bytes:
        item = await self.recv()
        if item is None:
            raise StopAsyncIteration
        return item

    async def __aenter__(self) -> AsyncIpcCall:
        return self

    async def __aexit__(self, *args: Any) -> None:
        self.close()


class AsyncIpcClient:
    """Asyncio SIPC v1 client matching the `AsyncModuleHost` interface."""

    def __init__(
        self,
        reader: asyncio.StreamReader,
        writer: asyncio.StreamWriter,
        hello_metadata: IpcMetadata,
        max_payload: int,
    ) -> None:
        self._reader = reader
        self._writer = writer
        self._hello_metadata = hello_metadata
        self._max_payload = max_payload
        self._next_id = 1
        self._calls: dict[int, AsyncIpcCall] = {}
        self._alive = True
        self._draining = False
        self._write_limit = 256
        self._outbound: collections.deque[bytes | None] = collections.deque()
        self._write_has_work = asyncio.Event()
        self._write_has_space = asyncio.Event()
        self._write_has_space.set()
        self._reader_task: asyncio.Task[None] | None = None
        self._writer_task: asyncio.Task[None] | None = None
        self._reader_task = asyncio.create_task(self._read_loop())
        self._writer_task = asyncio.create_task(self._write_loop())

    @classmethod
    async def from_streams(
        cls,
        reader: asyncio.StreamReader,
        writer: asyncio.StreamWriter,
        *,
        hello_metadata: Sequence[tuple[str, bytes]] | None = None,
        handshake_timeout: float | None = 5.0,
        max_frame_payload: int = MAX_FRAME_PAYLOAD,
    ) -> AsyncIpcClient:
        max_payload = _clamp_max_payload(max_frame_payload)
        hs_limit = min(max_payload, MAX_HANDSHAKE_PAYLOAD)
        try:
            hs_timeout = _normalize_handshake_timeout(handshake_timeout)
            deadline = None if hs_timeout is None else time.monotonic() + hs_timeout
            hello = _pack_frame(0, KIND_HELLO, _encode_hello(0, hello_metadata), hs_limit)
            writer.write(hello)
            if deadline is None:
                await writer.drain()
                frame = await _read_frame(reader, hs_limit)
            else:
                rem = deadline - time.monotonic()
                if rem <= 0:
                    raise asyncio.TimeoutError()
                await asyncio.wait_for(writer.drain(), timeout=rem)
                rem = deadline - time.monotonic()
                if rem <= 0:
                    raise asyncio.TimeoutError()
                frame = await asyncio.wait_for(_read_frame(reader, hs_limit), timeout=rem)
            if frame is None:
                raise FfiError("IPC server closed before HELLO_ACK", grpc_code=14)
            call_id, kind, payload = frame
            if call_id != 0 or kind != KIND_HELLO_ACK:
                raise FfiError(f"Unexpected handshake frame kind {kind}", grpc_code=13)
            version, status, message, meta = _decode_hello_ack(payload)
            if version != PROTOCOL_VERSION:
                raise FfiError(f"Unsupported SIPC version {version}", grpc_code=13)
            if status != 0:
                raise FfiError(message or f"IPC handshake rejected (status={status})", grpc_code=7)
            return cls(reader, writer, meta, max_payload)
        except asyncio.TimeoutError as exc:
            await _close_writer(writer, abort=True)
            raise FfiError("IPC handshake timed out", grpc_code=4) from exc
        except OSError as exc:
            await _close_writer(writer, abort=True)
            raise FfiError(f"IPC handshake error: {exc}", grpc_code=14) from exc
        except BaseException:
            await _close_writer(writer, abort=True)
            raise

    @classmethod
    async def connect(
        cls,
        endpoint: str,
        *,
        hello_metadata: Sequence[tuple[str, bytes]] | None = None,
        handshake_timeout: float | None = 5.0,
        max_frame_payload: int = MAX_FRAME_PAYLOAD,
    ) -> AsyncIpcClient:
        hs_timeout = _normalize_handshake_timeout(handshake_timeout)
        deadline = None if hs_timeout is None else time.monotonic() + hs_timeout
        reader, writer = await _connect_endpoint(endpoint, timeout=hs_timeout)
        if deadline is not None:
            rem = deadline - time.monotonic()
            if rem <= 0:
                await _close_writer(writer, abort=True)
                raise FfiError("IPC handshake timed out", grpc_code=4)
            rem_timeout: float | None = rem
        else:
            rem_timeout = None
        return await cls.from_streams(
            reader,
            writer,
            hello_metadata=hello_metadata,
            handshake_timeout=rem_timeout,
            max_frame_payload=max_frame_payload,
        )

    @classmethod
    async def spawn(
        cls,
        args: Sequence[str],
        *,
        cwd: str | os.PathLike[str] | None = None,
        env: dict[str, str] | None = None,
        hello_metadata: Sequence[tuple[str, bytes]] | None = None,
        handshake_timeout: float | None = 5.0,
        max_frame_payload: int = MAX_FRAME_PAYLOAD,
    ) -> AsyncIpcProcess:
        hs_timeout = _normalize_handshake_timeout(handshake_timeout)
        deadline = None if hs_timeout is None else time.monotonic() + hs_timeout
        if sys.platform == "win32":
            pipe_name = f"\\\\.\\pipe\\synurang-ipc-{os.urandom(16).hex()}"
            try:
                pipe_handle = _win_create_named_pipe(pipe_name, 1, first=True)
            except OSError as exc:
                raise FfiError(f"CreateNamedPipeW failed: {exc}", grpc_code=14) from exc
            child_env = dict(os.environ if env is None else env)
            child_env[ENV_VAR_IPC] = f"pipe:{pipe_name}"
            try:
                proc = subprocess.Popen(
                    list(args),
                    cwd=cwd,
                    env=child_env,
                    stdin=subprocess.DEVNULL,
                )
            except BaseException:
                _kernel32.CloseHandle(pipe_handle)
                raise
            wrapped = False
            try:
                await asyncio.to_thread(_win_wait_child_connect, pipe_handle, proc, hs_timeout)
                reader, writer = _win_pipe_streams(pipe_handle)
                wrapped = True
                if deadline is not None:
                    rem = deadline - time.monotonic()
                    if rem <= 0:
                        await _close_writer(writer, abort=True)
                        raise FfiError("IPC handshake timed out", grpc_code=4)
                    rem_timeout: float | None = rem
                else:
                    rem_timeout = None
                client = await cls.from_streams(
                    reader,
                    writer,
                    hello_metadata=hello_metadata,
                    handshake_timeout=rem_timeout,
                    max_frame_payload=max_frame_payload,
                )
                return AsyncIpcProcess(proc, client)
            except BaseException:
                if not wrapped:
                    _kernel32.CloseHandle(pipe_handle)
                if proc.poll() is None:
                    try:
                        proc.kill()
                    except OSError:
                        pass
                try:
                    proc.wait(timeout=2.0)
                except Exception:
                    pass
                raise
        parent_sock, child_sock = socket.socketpair(socket.AF_UNIX, socket.SOCK_STREAM)
        child_fd = child_sock.fileno()
        child_env = dict(os.environ if env is None else env)
        child_env[ENV_VAR_IPC] = f"fd:{child_fd}"
        try:
            proc = subprocess.Popen(
                list(args),
                cwd=cwd,
                env=child_env,
                stdin=subprocess.DEVNULL,
                pass_fds=(child_fd,),
            )
        except BaseException:
            parent_sock.close()
            child_sock.close()
            raise
        child_sock.close()
        parent_sock.setblocking(False)
        opened = False
        try:
            reader, writer = await asyncio.open_unix_connection(sock=parent_sock)
            opened = True
            if deadline is not None:
                rem = deadline - time.monotonic()
                if rem <= 0:
                    await _close_writer(writer, abort=True)
                    raise FfiError("IPC handshake timed out", grpc_code=4)
                rem_timeout = rem
            else:
                rem_timeout = None
            client = await cls.from_streams(
                reader,
                writer,
                hello_metadata=hello_metadata,
                handshake_timeout=rem_timeout,
                max_frame_payload=max_frame_payload,
            )
            return AsyncIpcProcess(proc, client)
        except BaseException:
            if not opened:
                parent_sock.close()
            if proc.poll() is None:
                try:
                    proc.kill()
                except OSError:
                    pass
            try:
                proc.wait(timeout=2.0)
            except Exception:
                pass
            raise

    @property
    def is_alive(self) -> bool:
        return self._alive

    @property
    def is_draining(self) -> bool:
        return self._draining

    @property
    def hello_metadata(self) -> IpcMetadata:
        return list(self._hello_metadata)

    def _remove_call(self, call_id: int) -> None:
        self._calls.pop(call_id, None)

    def _enqueue_control(self, raw: bytes | None) -> None:
        self._outbound.append(raw)
        if len(self._outbound) >= self._write_limit:
            self._write_has_space.clear()
        self._write_has_work.set()

    def _schedule_write(self, call_id: int, kind: int, payload: bytes) -> None:
        if not self._alive:
            return
        try:
            raw = _pack_frame(call_id, kind, payload, self._max_payload)
            self._enqueue_control(raw)
        except FfiError:
            pass

    async def _write_frame(self, call_id: int, kind: int, payload: bytes) -> None:
        if not self._alive:
            raise FfiError("IPC connection closed", grpc_code=14)
        raw = _pack_frame(call_id, kind, payload, self._max_payload)
        while len(self._outbound) >= self._write_limit and self._alive:
            self._write_has_space.clear()
            await self._write_has_space.wait()
        if not self._alive:
            raise FfiError("IPC connection closed", grpc_code=14)
        self._outbound.append(raw)
        if len(self._outbound) >= self._write_limit:
            self._write_has_space.clear()
        self._write_has_work.set()

    async def _write_loop(self) -> None:
        try:
            while True:
                while not self._outbound:
                    self._write_has_work.clear()
                    await self._write_has_work.wait()
                raw = self._outbound.popleft()
                if len(self._outbound) < self._write_limit:
                    self._write_has_space.set()
                if raw is None:
                    return
                self._writer.write(raw)
                await self._writer.drain()
        except asyncio.CancelledError:
            return
        except Exception as exc:
            self._fail_all(FfiError(f"IPC write failed: {exc}", grpc_code=14))

    async def _read_loop(self) -> None:
        try:
            while True:
                frame = await _read_frame(self._reader, self._max_payload)
                if frame is None:
                    self._fail_all(FfiError("IPC connection closed", grpc_code=14))
                    return
                call_id, kind, payload = frame
                if kind == KIND_MESSAGE:
                    call = self._calls.get(call_id)
                    if call is not None:
                        call._deliver_message(payload)
                elif kind == KIND_TERMINAL:
                    call = self._calls.pop(call_id, None)
                    if call is not None:
                        code, details, trailers = _decode_terminal(payload)
                        if code == 0:
                            err = None
                        else:
                            norm_code = code if 1 <= code <= 16 else 2
                            err = decode_core_error(norm_code, details)
                        call._deliver_terminal(err, trailers)
                elif kind == KIND_GOAWAY and call_id == 0:
                    self._draining = True
                    reason, msg = _decode_goaway(payload)
                    if reason == GOAWAY_FORCE:
                        self._fail_all(FfiError(msg or "Server forced shutdown", grpc_code=14))
                        return
        except asyncio.CancelledError:
            return
        except FfiError as exc:
            self._fail_all(exc)
        except Exception as exc:
            self._fail_all(FfiError(f"IPC read failed: {exc}", grpc_code=14))

    def _fail_all(self, err: FfiError) -> None:
        if not self._alive:
            return
        self._alive = False
        active = list(self._calls.values())
        self._calls.clear()
        for call in active:
            call._deliver_terminal(err, [])
        self._outbound.clear()
        self._outbound.append(None)
        self._write_has_space.set()
        self._write_has_work.set()
        try:
            self._writer.close()
        except Exception:
            pass
        current = asyncio.current_task()
        if self._reader_task is not None and self._reader_task is not current:
            self._reader_task.cancel()
        if self._writer_task is not None and self._writer_task is not current:
            self._writer_task.cancel()

    def open(
        self,
        method: str,
        *,
        request_stream: bool = False,
        response_stream: bool = False,
        timeout: float | None = None,
        metadata: Sequence[tuple[str, bytes]] | None = None,
    ) -> AsyncIpcCall:
        if timeout is not None and (not math.isfinite(timeout) or timeout < 0):
            raise ValueError("timeout must be a finite nonnegative number")
        if not method.startswith("/") or "\x00" in method:
            raise ValueError("method must be a full /package.Service/Method path")
        if not self._alive:
            raise PluginClosedError("IPC connection is closed", grpc_code=14)
        if self._draining:
            raise FfiError("IPC server is draining", grpc_code=14)
        if timeout == 0:
            raise FfiError("Deadline exceeded", grpc_code=4)

        if timeout is None:
            timeout_ms: int | None = None
        else:
            timeout_ms = min(math.ceil(timeout * 1000), NO_TIMEOUT - 1)
        call_id = 0
        for _ in range(65536):
            cid = self._next_id
            self._next_id = (self._next_id + 1) & 0xFFFFFFFF
            if self._next_id == 0:
                self._next_id = 1
            if cid != 0 and cid not in self._calls:
                call_id = cid
                break
        if call_id == 0:
            raise FfiError("Exhausted active IPC call IDs", grpc_code=8)

        payload = _encode_open(method, request_stream, response_stream, timeout_ms, metadata)
        raw_frame = _pack_frame(call_id, KIND_OPEN, payload, self._max_payload)

        call = AsyncIpcCall(self, call_id, timeout)
        self._calls[call_id] = call
        self._enqueue_control(raw_frame)
        return call

    async def unary(
        self,
        method: str,
        request: bytes,
        *,
        timeout: float | None = None,
        metadata: Sequence[tuple[str, bytes]] | None = None,
    ) -> bytes:
        async with self.open(method, timeout=timeout, metadata=metadata) as call:
            try:
                await call.send(request)
                await call.half_close()
            except RequestClosedError:
                pass
            return await call.result()

    async def server_stream(
        self,
        method: str,
        request: bytes,
        *,
        timeout: float | None = None,
        metadata: Sequence[tuple[str, bytes]] | None = None,
    ) -> AsyncIterator[bytes]:
        async with self.open(method, response_stream=True, timeout=timeout, metadata=metadata) as call:
            try:
                await call.send(request)
                await call.half_close()
            except RequestClosedError:
                pass
            async for item in call:
                yield item

    async def client_stream(
        self,
        method: str,
        requests: Any,
        *,
        timeout: float | None = None,
        metadata: Sequence[tuple[str, bytes]] | None = None,
    ) -> bytes:
        async with self.open(method, request_stream=True, timeout=timeout, metadata=metadata) as call:
            async def produce() -> None:
                iterator = requests.__aiter__() if hasattr(requests, "__aiter__") else iter(requests)
                try:
                    if hasattr(iterator, "__anext__"):
                        async for req in iterator:
                            await call.send(req)
                    else:
                        for req in iterator:
                            await call.send(req)
                            await asyncio.sleep(0)
                    await call.half_close()
                except RequestClosedError:
                    pass
                finally:
                    aclose = getattr(iterator, "aclose", None)
                    if aclose is not None:
                        await aclose()
                    else:
                        close = getattr(iterator, "close", None)
                        if close is not None:
                            close()

            sender = asyncio.create_task(produce())
            response = asyncio.create_task(call.result())
            try:
                ready, _ = await asyncio.wait((sender, response), return_when=asyncio.FIRST_COMPLETED)
                if response in ready:
                    return response.result()
                await sender
                return await response
            finally:
                sender.cancel()
                response.cancel()
                await asyncio.gather(sender, response, return_exceptions=True)

    async def close(self) -> None:
        self._fail_all(FfiError("IPC client closed", grpc_code=14))
        tasks = [t for t in (self._reader_task, self._writer_task) if t is not None]
        for t in tasks:
            t.cancel()
        if tasks:
            await asyncio.gather(*tasks, return_exceptions=True)
        await _close_writer(self._writer)

    async def __aenter__(self) -> AsyncIpcClient:
        return self

    async def __aexit__(self, *args: Any) -> None:
        await self.close()


class AsyncIpcProcess:
    def __init__(self, proc: subprocess.Popen[Any], client: AsyncIpcClient) -> None:
        self.process = proc
        self.client = client

    async def close(self) -> None:
        await self.client.close()
        if self.process.poll() is None:
            try:
                await asyncio.to_thread(self.process.wait, 0.5)
            except subprocess.TimeoutExpired:
                if self.process.poll() is None:
                    try:
                        self.process.kill()
                    except OSError:
                        pass
                    try:
                        await asyncio.to_thread(self.process.wait, 2.0)
                    except subprocess.TimeoutExpired:
                        pass

    async def __aenter__(self) -> AsyncIpcProcess:
        return self

    async def __aexit__(self, *args: Any) -> None:
        await self.close()


# =============================================================================
# Sync Client (matches ModuleHost so generated CallsClient works unchanged)
# =============================================================================


class IpcCall:
    """Synchronous wrapper around `AsyncIpcCall` driven by `IpcClient`'s background loop."""

    def __init__(self, client: IpcClient, inner: AsyncIpcCall) -> None:
        self._client = client
        self._inner = inner

    @property
    def trailers(self) -> IpcMetadata:
        return self._inner.trailers

    def send(self, data: bytes | bytearray | memoryview) -> None:
        self._client._run_sync(self._inner.send(bytes(data)))

    def half_close(self) -> None:
        self._client._run_sync(self._inner.half_close())

    close_send = half_close

    def recv(self) -> bytes | None:
        return self._client._run_sync(self._inner.recv())

    def result(self) -> bytes:
        return self._client._run_sync(self._inner.result())

    def cancel(self, code: int = 1) -> None:
        if code < 1 or code > 16:
            raise ValueError("cancellation status must be 1..16")
        with self._client._lock:
            if self._client._closed or self._client._loop.is_closed():
                return
            try:
                self._client._loop.call_soon_threadsafe(self._inner.cancel, code)
            except RuntimeError:
                pass

    def close(self) -> None:
        done = threading.Event()

        def _do() -> None:
            try:
                self._inner.close()
            finally:
                done.set()

        with self._client._lock:
            if self._client._closed or self._client._loop.is_closed():
                return
            try:
                self._client._loop.call_soon_threadsafe(_do)
            except RuntimeError:
                return
        done.wait(timeout=2.0)

    def __iter__(self) -> Iterator[bytes]:
        while True:
            item = self.recv()
            if item is None:
                return
            yield item

    def __enter__(self) -> IpcCall:
        return self

    def __exit__(self, *args: Any) -> None:
        self.close()


class IpcClient:
    """Synchronous, thread-safe SIPC v1 client matching `ModuleHost`."""

    def __init__(self, loop: asyncio.AbstractEventLoop, thread: threading.Thread, inner: AsyncIpcClient) -> None:
        self._loop = loop
        self._thread = thread
        self._inner = inner
        self._lock = threading.Lock()
        self._closed = False

    @classmethod
    def _start_loop(cls) -> tuple[asyncio.AbstractEventLoop, threading.Thread]:
        loop = asyncio.new_event_loop()
        ready = threading.Event()

        def _run() -> None:
            asyncio.set_event_loop(loop)
            ready.set()
            try:
                loop.run_forever()
            finally:
                try:
                    # Flush any run_coroutine_threadsafe callbacks queued right before loop.stop()
                    # so their tasks are created and cleanly cancelled before closing the loop.
                    loop.run_until_complete(asyncio.sleep(0))
                    pending = asyncio.all_tasks(loop)
                    for task in pending:
                        task.cancel()
                    if pending:
                        loop.run_until_complete(asyncio.gather(*pending, return_exceptions=True))
                    loop.run_until_complete(loop.shutdown_asyncgens())
                except Exception:
                    pass
                finally:
                    loop.close()

        thread = threading.Thread(target=_run, name="synurang-ipc-client", daemon=True)
        thread.start()
        ready.wait()
        return loop, thread

    def _submit(self, coro: Awaitable[Any]) -> concurrent.futures.Future[Any]:
        with self._lock:
            if self._closed or self._loop.is_closed():
                if hasattr(coro, "close"):
                    coro.close()
                raise PluginClosedError("IPC client is closed", grpc_code=14)
            try:
                return asyncio.run_coroutine_threadsafe(coro, self._loop)
            except RuntimeError as exc:
                if hasattr(coro, "close"):
                    coro.close()
                raise PluginClosedError("IPC client is closed", grpc_code=14) from exc

    def _run_sync(self, coro: Awaitable[Any]) -> Any:
        fut = self._submit(coro)
        try:
            return fut.result()
        except concurrent.futures.CancelledError as exc:
            raise PluginClosedError("IPC client is closed", grpc_code=14) from exc

    @classmethod
    def connect(
        cls,
        endpoint: str,
        *,
        hello_metadata: Sequence[tuple[str, bytes]] | None = None,
        handshake_timeout: float | None = 5.0,
        max_frame_payload: int = MAX_FRAME_PAYLOAD,
    ) -> IpcClient:
        loop, thread = cls._start_loop()
        try:
            inner = asyncio.run_coroutine_threadsafe(
                AsyncIpcClient.connect(
                    endpoint,
                    hello_metadata=hello_metadata,
                    handshake_timeout=handshake_timeout,
                    max_frame_payload=max_frame_payload,
                ),
                loop,
            ).result()
            return cls(loop, thread, inner)
        except BaseException:
            try:
                loop.call_soon_threadsafe(loop.stop)
            except RuntimeError:
                pass
            thread.join(timeout=2.0)
            raise

    @classmethod
    def spawn(
        cls,
        args: Sequence[str],
        *,
        cwd: str | os.PathLike[str] | None = None,
        env: dict[str, str] | None = None,
        hello_metadata: Sequence[tuple[str, bytes]] | None = None,
        handshake_timeout: float | None = 5.0,
        max_frame_payload: int = MAX_FRAME_PAYLOAD,
    ) -> IpcProcess:
        loop, thread = cls._start_loop()
        try:
            proc = asyncio.run_coroutine_threadsafe(
                AsyncIpcClient.spawn(
                    args,
                    cwd=cwd,
                    env=env,
                    hello_metadata=hello_metadata,
                    handshake_timeout=handshake_timeout,
                    max_frame_payload=max_frame_payload,
                ),
                loop,
            ).result()
            return IpcProcess(proc.process, cls(loop, thread, proc.client))
        except BaseException:
            try:
                loop.call_soon_threadsafe(loop.stop)
            except RuntimeError:
                pass
            thread.join(timeout=2.0)
            raise

    @property
    def closed(self) -> bool:
        with self._lock:
            return self._closed or not self._inner.is_alive

    @property
    def hello_metadata(self) -> IpcMetadata:
        return self._inner.hello_metadata

    def open(
        self,
        method: str,
        *,
        request_stream: bool = False,
        response_stream: bool = False,
        timeout: float | None = None,
        metadata: Sequence[tuple[str, bytes]] | None = None,
    ) -> IpcCall:
        async def _open() -> AsyncIpcCall:
            return self._inner.open(
                method,
                request_stream=request_stream,
                response_stream=response_stream,
                timeout=timeout,
                metadata=metadata,
            )

        inner = self._run_sync(_open())
        return IpcCall(self, inner)

    def unary(
        self,
        method: str,
        request: bytes,
        *,
        timeout: float | None = None,
        metadata: Sequence[tuple[str, bytes]] | None = None,
    ) -> bytes:
        return self._run_sync(
            self._inner.unary(method, request, timeout=timeout, metadata=metadata)
        )

    def server_stream(
        self,
        method: str,
        request: bytes,
        *,
        timeout: float | None = None,
        metadata: Sequence[tuple[str, bytes]] | None = None,
    ) -> Iterator[bytes]:
        with self.open(method, response_stream=True, timeout=timeout, metadata=metadata) as call:
            try:
                call.send(request)
                call.half_close()
            except RequestClosedError:
                pass
            yield from call

    def client_stream(
        self,
        method: str,
        requests: Iterable[bytes],
        *,
        timeout: float | None = None,
        metadata: Sequence[tuple[str, bytes]] | None = None,
    ) -> bytes:
        with self.open(method, request_stream=True, timeout=timeout, metadata=metadata) as call:
            for req in requests:
                try:
                    call.send(req)
                except RequestClosedError:
                    break
            call.half_close()
            return call.result()

    def close(self) -> None:
        with self._lock:
            if self._closed:
                return
            self._closed = True
            loop = self._loop
        try:
            if not loop.is_closed():
                asyncio.run_coroutine_threadsafe(self._inner.close(), loop).result(timeout=3.0)
        except Exception:
            pass
        try:
            loop.call_soon_threadsafe(loop.stop)
        except RuntimeError:
            pass
        if threading.current_thread() is not self._thread:
            self._thread.join(timeout=3.0)

    def __enter__(self) -> IpcClient:
        return self

    def __exit__(self, *args: Any) -> None:
        self.close()


class IpcProcess:
    def __init__(self, proc: subprocess.Popen[Any], client: IpcClient) -> None:
        self.process = proc
        self.client = client

    def close(self) -> None:
        self.client.close()
        if self.process.poll() is None:
            try:
                self.process.wait(timeout=0.5)
            except subprocess.TimeoutExpired:
                if self.process.poll() is None:
                    try:
                        self.process.kill()
                    except OSError:
                        pass
                    try:
                        self.process.wait(timeout=2.0)
                    except subprocess.TimeoutExpired:
                        pass

    def __enter__(self) -> IpcProcess:
        return self

    def __exit__(self, *args: Any) -> None:
        self.close()


# =============================================================================
# Async Server
# =============================================================================


class IpcServerCall:
    """Server-side handle for one active RPC call."""

    def __init__(
        self,
        path: str,
        request_stream: bool,
        response_stream: bool,
        metadata: IpcMetadata,
        timeout_ms: int | None,
        send_fn: Callable[[bytes], Awaitable[None]],
    ) -> None:
        self.path = path
        self.request_stream = request_stream
        self.response_stream = response_stream
        self.metadata = metadata
        self._send_fn = send_fn
        self._input: asyncio.Queue[bytes | None | FfiError] = asyncio.Queue()
        self._half_closed = False
        self._eof = False
        self._finished = False
        self._cancelled_err: FfiError | None = None
        self._cancelled_event = asyncio.Event()
        self._trailers: IpcMetadata = []
        self._recv_count = 0
        self._sent_count = 0
        self._timer: asyncio.TimerHandle | None = None
        if timeout_ms is not None and timeout_ms > 0:
            timeout_sec = timeout_ms / 1000.0
            if timeout_sec <= _MAX_TIMER_SECONDS:
                loop = asyncio.get_running_loop()
                self._timer = loop.call_later(timeout_sec, self._cancel, 4)

    @property
    def is_cancelled(self) -> bool:
        return self._cancelled_err is not None

    @property
    def trailers(self) -> IpcMetadata:
        return list(self._trailers)

    def metadata_value(self, key: str) -> bytes | None:
        for k, v in self.metadata:
            if k == key:
                return v
        return None

    def set_trailer(self, key: str, value: bytes) -> None:
        self._trailers.append((key, bytes(value)))

    async def cancelled(self) -> FfiError:
        await self._cancelled_event.wait()
        return self._cancelled_err or FfiError("Call cancelled", grpc_code=1)

    def _push_input(self, data: bytes) -> None:
        if self._finished or self._half_closed or self._cancelled_err is not None:
            return
        if not self.request_stream and self._recv_count > 0:
            self._cancel(3, "RPC accepts exactly one request")
            return
        self._recv_count += 1
        self._input.put_nowait(data)

    def _half_close(self) -> None:
        if self._finished or self._half_closed or self._cancelled_err is not None:
            return
        if not self.request_stream and self._recv_count != 1:
            self._cancel(3, "RPC requires one request")
            return
        self._half_closed = True
        self._input.put_nowait(None)

    def _cancel(self, code: int, message: str | None = None) -> None:
        if self._finished or self._cancelled_err is not None:
            return
        c = code if 1 <= code <= 16 else 1
        msg = message or ("Deadline exceeded" if c == 4 else "Call cancelled")
        self._cancelled_err = FfiError(msg, grpc_code=c, payload=encode_core_error(c, msg))
        if self._timer is not None:
            self._timer.cancel()
            self._timer = None
        self._cancelled_event.set()
        self._input.put_nowait(self._cancelled_err)

    def _mark_finished(self) -> None:
        self._finished = True
        if self._timer is not None:
            self._timer.cancel()
            self._timer = None

    async def recv(self) -> bytes | None:
        if self._cancelled_err is not None:
            raise self._cancelled_err
        if self._eof:
            return None
        item = await self._input.get()
        if isinstance(item, FfiError):
            raise item
        if item is None:
            self._eof = True
        return item

    async def recv_one(self) -> bytes:
        item = await self.recv()
        if item is None:
            raise FfiError("RPC requires one request", grpc_code=3)
        return item

    async def send(self, data: bytes | bytearray | memoryview) -> None:
        if self._cancelled_err is not None:
            raise self._cancelled_err
        if self._finished:
            raise FfiError("RPC call has already finished", grpc_code=13)
        if not self.response_stream and self._sent_count >= 1:
            raise FfiError("RPC produced more than one response", grpc_code=13)
        self._sent_count += 1
        try:
            await self._send_fn(bytes(data))
        except BaseException:
            self._sent_count -= 1
            raise


class IpcServer:
    """Asyncio SIPC v1 server supporting UDS, TCP, 1:1 spawned child, and custom streams."""

    def __init__(
        self,
        *,
        handshake_timeout: float | None = 5.0,
        max_frame_payload: int = MAX_FRAME_PAYLOAD,
        handshake: Callable[[int, int, IpcMetadata], tuple[int, str, IpcMetadata]] | None = None,
        max_connections: int = 1024,
        max_concurrent_calls: int = 1024,
    ) -> None:
        self._handshake_timeout = _normalize_handshake_timeout(handshake_timeout)
        self._max_payload = _clamp_max_payload(max_frame_payload)
        self._handshake = handshake
        self._max_connections = max(1, max_connections)
        self._max_concurrent_calls = max(1, max_concurrent_calls)
        self._methods: dict[str, tuple[bool, bool, Callable[[IpcServerCall], Awaitable[None]]]] = {}
        self._servers: list[asyncio.AbstractServer] = []
        self._pipe_listeners: list[Any] = []
        self._unix_paths: list[str] = []
        self._conn_tasks: set[asyncio.Task[None]] = set()
        self._conn_drainers: set[Callable[[bool], Awaitable[None]]] = set()
        self._draining = False
        self._forced = False

    def register(
        self,
        path: str,
        request_stream: bool,
        response_stream: bool,
        handler: Callable[[IpcServerCall], Awaitable[None]],
    ) -> IpcServer:
        if not path.startswith("/") or "\x00" in path:
            raise ValueError("Method path must start with '/' and contain no NUL")
        if path in self._methods:
            raise ValueError(f"Duplicate method registration: {path}")
        self._methods[path] = (request_stream, response_stream, handler)
        return self

    async def listen(self, endpoint: str) -> str:
        if self._draining:
            raise FfiError("IPC server is stopped", grpc_code=14)
        kind, target = _parse_endpoint(endpoint, allow_port_zero=True)

        def _on_conn(reader: asyncio.StreamReader, writer: asyncio.StreamWriter) -> None:
            if self._draining or len(self._conn_tasks) >= self._max_connections:
                transport = getattr(writer, "transport", None)
                try:
                    if transport is not None and hasattr(transport, "abort"):
                        transport.abort()
                    else:
                        writer.close()
                except Exception:
                    pass
                return
            sock = writer.get_extra_info("socket")
            if kind == "tcp" and sock is not None:
                try:
                    sock.setsockopt(socket.IPPROTO_TCP, socket.TCP_NODELAY, 1)
                except OSError:
                    pass
            task = asyncio.create_task(self.serve_streams(reader, writer))
            self._conn_tasks.add(task)
            task.add_done_callback(self._conn_tasks.discard)

        if kind == "pipe":
            try:
                first_h = _win_create_named_pipe(target, 255, first=True)
            except OSError as exc:
                raise FfiError(f"CreateNamedPipeW {target}: {exc}", grpc_code=14) from exc
            listener = _WinPipeListener(target, first_h)
            if self._draining:
                listener.close()
                raise FfiError("IPC server is stopped", grpc_code=14)

            async def _accept_loop() -> None:
                while not self._draining:
                    try:
                        h = await asyncio.to_thread(listener._accept_one)
                    except OSError as exc:
                        if _is_transient_win_pipe_accept_error(exc) and not self._draining and not listener._is_closed():
                            await asyncio.sleep(0.02)
                            continue
                        break
                    if h is None:
                        break
                    try:
                        r, w = _win_pipe_streams(h)
                    except Exception:
                        _kernel32.CloseHandle(h)
                        continue
                    _on_conn(r, w)

            listener.task = asyncio.create_task(_accept_loop())
            self._pipe_listeners.append(listener)
            return f"pipe://{target}"

        if kind == "tcp":
            host, port = target
            server = await asyncio.start_server(_on_conn, host, port)
            if self._draining:
                server.close()
                await server.wait_closed()
                raise FfiError("IPC server is stopped", grpc_code=14)
            self._servers.append(server)
            sock = server.sockets[0]
            addr = sock.getsockname()
            bound_host = f"[{addr[0]}]" if ":" in addr[0] else addr[0]
            return f"tcp://{bound_host}:{addr[1]}"

        if sys.platform == "win32":
            raise FfiError(
                "Unix domain sockets are not supported in Python on Windows; use pipe:// or tcp://",
                grpc_code=12,
            )

        parent = os.path.dirname(target)
        if parent:
            os.makedirs(parent, mode=0o700, exist_ok=True)
        try:
            st = os.lstat(target)
            if stat.S_ISSOCK(st.st_mode):
                if _probe_unix_socket_alive(target):
                    raise FfiError(f"Unix socket is already in use: {target}", grpc_code=9)
                os.unlink(target)
            else:
                raise FfiError(f"Refusing to overwrite non-socket path: {target}", grpc_code=9)
        except FileNotFoundError:
            pass
        except FfiError:
            raise
        except OSError as exc:
            raise FfiError(f"Unix socket path check failed for {target}: {exc}", grpc_code=14) from exc
        server = await asyncio.start_unix_server(_on_conn, path=target)
        if self._draining:
            server.close()
            try:
                await server.wait_closed()
            except Exception:
                pass
            try:
                os.unlink(target)
            except OSError:
                pass
            raise FfiError("IPC server is stopped", grpc_code=14)
        try:
            os.chmod(target, 0o600)
        except OSError as exc:
            server.close()
            try:
                await server.wait_closed()
            except Exception:
                pass
            try:
                os.unlink(target)
            except OSError:
                pass
            raise FfiError(f"chmod({target}, 0600) failed: {exc}", grpc_code=13) from exc
        self._servers.append(server)
        self._unix_paths.append(target)
        return f"unix://{target}"

    async def serve_child(self) -> None:
        raw = os.environ.get(ENV_VAR_IPC, "").strip()
        if not raw:
            raise FfiError(f"{ENV_VAR_IPC} environment variable not set", grpc_code=9)
        reader: Any
        writer: Any
        if sys.platform != "win32":
            fd_str = raw[3:] if raw.startswith("fd:") else raw if raw.isdigit() else None
            if fd_str is not None:
                if not fd_str or not fd_str.isdigit():
                    raise FfiError(f"Invalid file descriptor in {ENV_VAR_IPC}: {raw}", grpc_code=3)
                raw_fd = int(fd_str)
                if raw_fd < 0:
                    raise FfiError(f"Invalid file descriptor in {ENV_VAR_IPC}: {raw}", grpc_code=3)
                try:
                    sock = socket.fromfd(raw_fd, socket.AF_UNIX, socket.SOCK_STREAM)
                except OSError as exc:
                    raise FfiError(f"Invalid IPC socket fd {raw_fd}: {exc}", grpc_code=14) from exc
                try:
                    os.close(raw_fd)
                except OSError:
                    pass
                try:
                    sock.setblocking(False)
                    reader, writer = await asyncio.open_unix_connection(sock=sock)
                except BaseException:
                    sock.close()
                    raise
                current = asyncio.current_task()
                if current is not None:
                    self._conn_tasks.add(current)
                try:
                    await self.serve_streams(reader, writer)
                finally:
                    if current is not None:
                        self._conn_tasks.discard(current)
                return
        reader, writer = await _connect_endpoint(raw)
        current = asyncio.current_task()
        if current is not None:
            self._conn_tasks.add(current)
        try:
            await self.serve_streams(reader, writer)
        finally:
            if current is not None:
                self._conn_tasks.discard(current)

    async def serve_streams(
        self,
        reader: asyncio.StreamReader,
        writer: asyncio.StreamWriter,
    ) -> None:
        handshake_done = False
        active_calls: dict[int, IpcServerCall] = {}
        call_tasks: set[asyncio.Task[None]] = set()
        conn_draining = False
        force_closing = False
        peer_closed = False

        write_limit = 256
        outbound: collections.deque[bytes | None] = collections.deque()
        write_has_work = asyncio.Event()
        write_has_space = asyncio.Event()
        write_has_space.set()
        writer_alive = True
        writer_task: asyncio.Task[None] | None = None
        sentinel_queued = False

        def enqueue_sentinel() -> None:
            nonlocal sentinel_queued
            if sentinel_queued or not writer_alive:
                return
            sentinel_queued = True
            outbound.append(None)
            write_has_work.set()

        def enqueue_control_raw(raw: bytes, *, allow_during_force: bool = False) -> bool:
            if not writer_alive or sentinel_queued:
                return False
            if force_closing and not allow_during_force:
                return False
            outbound.append(raw)
            if len(outbound) >= write_limit:
                write_has_space.clear()
            write_has_work.set()
            return True

        def send_control(call_id: int, kind: int, payload: bytes) -> bool:
            try:
                raw = _pack_frame(call_id, kind, payload, self._max_payload)
            except FfiError:
                return False
            return enqueue_control_raw(raw)

        async def send_message(call_id: int, data: bytes) -> None:
            if not writer_alive or force_closing:
                raise FfiError("IPC connection closed", grpc_code=14)
            raw = _pack_frame(call_id, KIND_MESSAGE, data, self._max_payload)
            while len(outbound) >= write_limit and writer_alive and not force_closing:
                write_has_space.clear()
                await write_has_space.wait()
            if not writer_alive or force_closing:
                raise FfiError("IPC connection closed", grpc_code=14)
            outbound.append(raw)
            if len(outbound) >= write_limit:
                write_has_space.clear()
            write_has_work.set()

        async def _conn_write_loop() -> None:
            nonlocal writer_alive
            try:
                while True:
                    while not outbound:
                        write_has_work.clear()
                        await write_has_work.wait()
                    raw = outbound.popleft()
                    if len(outbound) < write_limit:
                        write_has_space.set()
                    if raw is None:
                        return
                    writer.write(raw)
                    await writer.drain()
            except asyncio.CancelledError:
                return
            except Exception:
                pass
            finally:
                writer_alive = False
                outbound.clear()
                write_has_space.set()
                try:
                    writer.close()
                except Exception:
                    pass

        async def drain_conn(force: bool) -> None:
            nonlocal conn_draining, force_closing
            already = conn_draining
            conn_draining = True
            if not handshake_done:
                force_closing = True
                await _close_writer(writer, abort=True)
                return
            if force:
                was_forced = force_closing
                force_closing = True
                outbound.clear()
                write_has_space.set()
                if not was_forced:
                    try:
                        goaway_raw = _pack_frame(
                            0,
                            KIND_GOAWAY,
                            _encode_goaway(GOAWAY_FORCE, "server shutting down"),
                            self._max_payload,
                        )
                        enqueue_control_raw(goaway_raw, allow_during_force=True)
                    except FfiError:
                        pass
                    enqueue_sentinel()
                for c in list(active_calls.values()):
                    c._cancel(14, "Server forced shutdown")
                active_calls.clear()
                for t in list(call_tasks):
                    t.cancel()
                if writer_task is not None and not writer_task.done():
                    try:
                        await asyncio.wait_for(asyncio.shield(writer_task), timeout=0.2)
                    except BaseException:
                        writer_task.cancel()
                await _close_writer(writer, abort=True)
                return
            if not already:
                send_control(0, KIND_GOAWAY, _encode_goaway(GOAWAY_DRAIN, "server shutting down"))
            if not active_calls:
                enqueue_sentinel()
                if writer_task is not None and not writer_task.done():
                    try:
                        await asyncio.wait_for(asyncio.shield(writer_task), timeout=0.2)
                    except BaseException:
                        writer_task.cancel()
                await _close_writer(writer)

        self._conn_drainers.add(drain_conn)
        try:
            if self._forced or self._draining:
                await _close_writer(writer, abort=True)
                return

            hs_limit = min(self._max_payload, MAX_HANDSHAKE_PAYLOAD)
            deadline = (
                None
                if self._handshake_timeout is None
                else time.monotonic() + self._handshake_timeout
            )
            try:
                if deadline is None:
                    frame = await _read_frame(reader, hs_limit)
                else:
                    rem = deadline - time.monotonic()
                    if rem <= 0:
                        return
                    frame = await asyncio.wait_for(_read_frame(reader, hs_limit), timeout=rem)
                if frame is None:
                    return
                call_id, kind, payload = frame
                if call_id != 0 or kind != KIND_HELLO:
                    return
                version, flags, meta = _decode_hello(payload)
                if version != PROTOCOL_VERSION:
                    status, msg, ack_meta = 1, f"Unsupported SIPC version {version}", []
                elif self._handshake is not None:
                    status, msg, ack_meta = self._handshake(version, flags, meta)
                else:
                    status, msg, ack_meta = 0, "", []
                ack_raw = _pack_frame(0, KIND_HELLO_ACK, _encode_hello_ack(status, msg, ack_meta), hs_limit)
                writer.write(ack_raw)
                if deadline is None:
                    await writer.drain()
                else:
                    rem = deadline - time.monotonic()
                    if rem <= 0:
                        return
                    await asyncio.wait_for(writer.drain(), timeout=rem)
                if status != 0:
                    return
            except asyncio.CancelledError:
                raise
            except Exception:
                return

            handshake_done = True
            writer_task = asyncio.create_task(_conn_write_loop())

            if self._forced:
                await drain_conn(True)
                return
            if self._draining:
                await drain_conn(False)
                if not active_calls:
                    return

            while True:
                try:
                    frame = await _read_frame(reader, self._max_payload)
                except Exception:
                    peer_closed = True
                    break
                if frame is None:
                    peer_closed = True
                    break
                call_id, kind, payload = frame
                if kind == KIND_OPEN:
                    if call_id == 0:
                        continue
                    if conn_draining or self._draining:
                        send_control(
                            call_id,
                            KIND_TERMINAL,
                            _encode_terminal(14, encode_core_error(14, "Server is draining"), []),
                        )
                        continue
                    try:
                        req_s, resp_s, has_shape, timeout_ms, path, open_meta = _decode_open(payload)
                    except FfiError as exc:
                        send_control(
                            call_id,
                            KIND_TERMINAL,
                            _encode_terminal(3, encode_core_error(3, exc.message), []),
                        )
                        continue
                    if call_id in active_calls:
                        send_control(
                            call_id,
                            KIND_TERMINAL,
                            _encode_terminal(3, encode_core_error(3, "Duplicate call_id"), []),
                        )
                        continue
                    if len(active_calls) >= self._max_concurrent_calls:
                        send_control(
                            call_id,
                            KIND_TERMINAL,
                            _encode_terminal(8, encode_core_error(8, "Too many concurrent calls"), []),
                        )
                        continue
                    entry = self._methods.get(path)
                    if entry is None:
                        send_control(
                            call_id,
                            KIND_TERMINAL,
                            _encode_terminal(12, encode_core_error(12, "Unknown RPC method"), []),
                        )
                        continue
                    m_req_s, m_resp_s, handler = entry
                    if has_shape and (m_req_s != req_s or m_resp_s != resp_s):
                        send_control(
                            call_id,
                            KIND_TERMINAL,
                            _encode_terminal(
                                3,
                                encode_core_error(3, "RPC cardinality does not match the service"),
                                [],
                            ),
                        )
                        continue
                    if timeout_ms == 0:
                        send_control(
                            call_id,
                            KIND_TERMINAL,
                            _encode_terminal(4, encode_core_error(4, "Deadline exceeded"), []),
                        )
                        continue

                    async def _send_msg(data: bytes, cid: int = call_id) -> None:
                        await send_message(cid, data)

                    call = IpcServerCall(path, m_req_s, m_resp_s, open_meta, timeout_ms, _send_msg)
                    active_calls[call_id] = call

                    async def _run(
                        cid: int = call_id,
                        c: IpcServerCall = call,
                        h: Callable[[IpcServerCall], Awaitable[None]] = handler,
                        resp_stream: bool = m_resp_s,
                    ) -> None:
                        code = 0
                        details = b""
                        try:
                            await h(c)
                            if c._cancelled_err is not None:
                                code = c._cancelled_err.grpc_code
                                details = c._cancelled_err.payload or encode_core_error(code, c._cancelled_err.message)
                            elif not resp_stream and c._sent_count != 1:
                                code = 13
                                details = encode_core_error(13, "RPC completed without a response")
                        except FfiError as exc:
                            code = exc.grpc_code if 1 <= exc.grpc_code <= 16 else 2
                            details = exc.payload if exc.payload else encode_core_error(code, exc.message, exc.code)
                        except asyncio.CancelledError:
                            if c._cancelled_err is not None:
                                code = c._cancelled_err.grpc_code
                                details = c._cancelled_err.payload or encode_core_error(code, c._cancelled_err.message)
                            else:
                                code = 1
                                details = encode_core_error(1, "Call cancelled")
                        except Exception as exc:
                            code = 13
                            details = encode_core_error(13, str(exc))
                        finally:
                            c._mark_finished()
                            active_calls.pop(cid, None)
                            if not force_closing:
                                try:
                                    raw_term = _pack_frame(
                                        cid,
                                        KIND_TERMINAL,
                                        _encode_terminal(code, details, c.trailers),
                                        self._max_payload,
                                    )
                                except FfiError:
                                    fallback_details = encode_core_error(13, "Terminal frame exceeds max payload")
                                    raw_term = _pack_frame(
                                        cid,
                                        KIND_TERMINAL,
                                        _encode_terminal(13, fallback_details, []),
                                        self._max_payload,
                                    )
                                enqueue_control_raw(raw_term)
                                if conn_draining and not active_calls:
                                    enqueue_sentinel()

                    t = asyncio.create_task(_run())
                    call_tasks.add(t)
                    t.add_done_callback(call_tasks.discard)

                elif kind == KIND_MESSAGE:
                    c = active_calls.get(call_id)
                    if c is not None:
                        c._push_input(payload)
                elif kind == KIND_HALF_CLOSE:
                    c = active_calls.get(call_id)
                    if c is not None:
                        c._half_close()
                elif kind == KIND_CANCEL:
                    c = active_calls.get(call_id)
                    if c is not None:
                        code = payload[0] if payload else 1
                        c._cancel(code)
        finally:
            self._conn_drainers.discard(drain_conn)
            had_active = bool(active_calls) or bool(call_tasks)
            for c in list(active_calls.values()):
                c._cancel(1, "Client disconnected")
            active_calls.clear()
            if force_closing or (peer_closed and had_active):
                # Abort stalled outbound writes BEFORE awaiting call_tasks so handlers
                # blocked in send_message() on a saturated queue wake up immediately.
                force_closing = True
                writer_alive = False
                outbound.clear()
                write_has_space.set()
                if writer_task is not None and not writer_task.done():
                    writer_task.cancel()
                await _close_writer(writer, abort=True)
                for t in list(call_tasks):
                    t.cancel()
            if call_tasks:
                await asyncio.gather(*list(call_tasks), return_exceptions=True)
            enqueue_sentinel()
            if writer_task is not None:
                if not writer_task.done():
                    try:
                        await asyncio.wait_for(asyncio.shield(writer_task), timeout=0.2)
                    except BaseException:
                        writer_task.cancel()
                await asyncio.gather(writer_task, return_exceptions=True)
            await _close_writer(writer, abort=force_closing)

    async def graceful_stop(self, timeout: float | None = None) -> None:
        if timeout is not None and (not math.isfinite(timeout) or timeout < 0):
            raise ValueError("timeout must be a finite nonnegative number")
        self._draining = True
        servers, pipe_listeners, unix_paths = self._begin_close_listeners()
        await self._await_pipe_listeners(pipe_listeners)
        drainers = list(self._conn_drainers)
        if drainers:
            await asyncio.gather(*(drain(False) for drain in drainers), return_exceptions=True)
        current = asyncio.current_task()
        tasks = [t for t in list(self._conn_tasks) if t is not current]
        if tasks:
            if timeout is None:
                await asyncio.gather(*tasks, return_exceptions=True)
            elif timeout == 0:
                await self.stop()
                await self._finish_close_listeners(servers, unix_paths)
                return
            else:
                _, pending = await asyncio.wait(tasks, timeout=timeout)
                if pending:
                    await self.stop()
                    await self._finish_close_listeners(servers, unix_paths)
                    return
        await self._finish_close_listeners(servers, unix_paths)

    async def stop(self) -> None:
        self._draining = True
        self._forced = True
        servers, pipe_listeners, unix_paths = self._begin_close_listeners()
        await self._await_pipe_listeners(pipe_listeners)
        drainers = list(self._conn_drainers)
        if drainers:
            await asyncio.gather(*(drain(True) for drain in drainers), return_exceptions=True)
        current = asyncio.current_task()
        tasks = [t for t in list(self._conn_tasks) if t is not current]
        if tasks:
            await asyncio.gather(*tasks, return_exceptions=True)
        await self._finish_close_listeners(servers, unix_paths)

    def _begin_close_listeners(self) -> tuple[list[asyncio.AbstractServer], list[Any], list[str]]:
        servers = list(self._servers)
        self._servers.clear()
        for s in servers:
            s.close()
        pipe_listeners = list(self._pipe_listeners)
        self._pipe_listeners.clear()
        for pl in pipe_listeners:
            pl.close()
        unix_paths = list(self._unix_paths)
        self._unix_paths.clear()
        return servers, pipe_listeners, unix_paths

    async def _await_pipe_listeners(self, pipe_listeners: list[Any]) -> None:
        tasks = [pl.task for pl in pipe_listeners if pl.task is not None]
        if tasks:
            await asyncio.gather(*tasks, return_exceptions=True)

    async def _finish_close_listeners(
        self,
        servers: list[asyncio.AbstractServer],
        unix_paths: list[str],
    ) -> None:
        # Python 3.12+ Server.wait_closed() waits for active connections to close,
        # so await listeners only after draining/closing connections.
        for s in servers:
            await s.wait_closed()
        for p in unix_paths:
            try:
                os.unlink(p)
            except OSError:
                pass
