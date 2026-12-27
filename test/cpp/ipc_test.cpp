#include "synurang/ipc_host.hpp"

#include <atomic>
#include <chrono>
#include <cstdio>
#include <filesystem>
#include <fstream>
#include <functional>
#include <future>
#include <iostream>
#include <set>
#include <stdexcept>
#include <string>
#include <thread>
#include <vector>

#ifndef _WIN32
#include <sys/stat.h>
#endif

#ifdef SYNURANG_TEST_MODULE_BRIDGE
extern "C" const SynurangApi* Synurang_GetApi(void);
#endif

using namespace std::chrono_literals;
using synurang::IpcClient;
using synurang::IpcClientOptions;
using synurang::IpcMetadata;
using synurang::IpcServer;
using synurang::IpcServerCall;
using synurang::IpcServerOptions;
using synurang::ModuleBytes;
using synurang::ModuleCallOptions;
using synurang::ModuleCancellationToken;
using synurang::ModuleError;
using synurang::ModuleRequestClosedError;
namespace ipc = synurang::ipc_detail;

static const std::string kPrefix = "/synurang.test.Calls/";

static ModuleBytes encode_value(std::int32_t value) {
    if (value == 0) return {};
    ModuleBytes bytes{0x08u};
    auto n = static_cast<std::uint64_t>(static_cast<std::int64_t>(value));
    while (n >= 0x80u) {
        bytes.push_back(static_cast<std::uint8_t>((n & 0x7Fu) | 0x80u));
        n >>= 7;
    }
    bytes.push_back(static_cast<std::uint8_t>(n));
    return bytes;
}

static std::int32_t decode_value(const ModuleBytes& bytes) {
    if (bytes.empty()) return 0;
    if (bytes[0] != 0x08u) throw std::runtime_error("Invalid Value protobuf");
    std::uint64_t n = 0;
    unsigned shift = 0;
    for (std::size_t i = 1; i < bytes.size(); ++i) {
        n |= static_cast<std::uint64_t>(bytes[i] & 0x7Fu) << shift;
        if (bytes[i] < 0x80u) return static_cast<std::int32_t>(n);
        shift += 7;
    }
    throw std::runtime_error("Truncated Value protobuf");
}

template <typename T, typename U>
static void check_eq(const T& actual, const U& expected, const std::string& label) {
    if (!(actual == expected)) {
        throw std::runtime_error("Mismatch in " + label);
    }
}

static void check_true(bool cond, const std::string& label) {
    if (!cond) throw std::runtime_error("Assertion failed: " + label);
}

static void expect_error(std::int32_t code, const std::function<void()>& fn, const std::string& label,
                         bool require_details = false) {
    try {
        fn();
    } catch (const ModuleError& err) {
        check_eq(err.code(), code, label + " code");
        if (require_details) check_true(!err.details().empty(), label + " details non-empty");
        return;
    }
    throw std::runtime_error(label + ": expected ModuleError(" + std::to_string(code) + ")");
}

static void register_test_service(IpcServer& server, std::atomic<int>* early_stream_cancelled = nullptr,
                                  std::atomic<bool>* dup_handler_returned = nullptr) {
    server.register_method(kPrefix + "Unary", false, false, [dup_handler_returned](IpcServerCall& call) {
        if (auto tag = call.metadata_value("x-client-tag")) {
            call.set_trailer("x-server-echo", *tag);
        }
        for (const auto& md : call.metadata()) {
            if (md.first == "x-dup") call.set_trailer("x-dup-echo", md.second);
        }
        const auto req = call.recv_one();
        const auto val = decode_value(req);
        if (val == -3) {
            // Simulate a handler that ignores cancellation and returns normally.
            (void)call.wait_cancelled(150ms);
            if (dup_handler_returned) dup_handler_returned->store(true);
            call.send(encode_value(99));
            return;
        }
        if (val == -1) {
            call.send(req);
            throw ModuleError(7, "Error after response",
                              ipc::encode_core_error(7, "Error after response", 42));
        }
        call.send(req);
    });

    server.register_method(kPrefix + "Server", false, true, [early_stream_cancelled](IpcServerCall& call) {
        const auto req = call.recv_one();
        const auto count = decode_value(req);
        for (std::int32_t i = 0; i < count; ++i) {
            if (call.is_cancelled()) {
                if (early_stream_cancelled) early_stream_cancelled->fetch_add(1);
                return;
            }
            call.send(encode_value(i));
            if (count > 50) std::this_thread::sleep_for(2ms);
        }
    });

    server.register_method(kPrefix + "Client", true, false, [](IpcServerCall& call) {
        std::int32_t sum = 0;
        while (auto item = call.recv()) {
            const auto v = decode_value(*item);
            if (v == -2) {
                call.send(encode_value(42));
                return;
            }
            sum += v;
        }
        call.send(encode_value(sum));
    });

    server.register_method(kPrefix + "Bidi", true, true, [](IpcServerCall& call) {
        while (auto item = call.recv()) {
            call.send(*item);
        }
    });

    server.register_method(kPrefix + "Wait", false, false, [](IpcServerCall& call) {
        const auto req = call.recv_one();
        const auto ms = decode_value(req);
        if (ms > 0) {
            if (call.wait_cancelled(std::chrono::milliseconds(ms))) {
                throw ModuleError(1, "Cancelled during wait");
            }
            call.send(req);
            return;
        }
        call.wait_cancelled();
        throw ModuleError(1, "Cancelled during wait");
    });

    server.register_method(kPrefix + "Fail", false, false, [](IpcServerCall& call) {
        (void)call.recv_one();
        throw ModuleError(7, "Permission denied by provider",
                          ipc::encode_core_error(7, "Permission denied by provider", 42));
    });
}

static void run_rpc_suite(const IpcClient& client, const std::string& label,
                          std::atomic<int>* early_stream_cancelled = nullptr,
                          std::atomic<bool>* dup_handler_returned = nullptr) {
    // 4. Unary empty + non-empty
    check_eq(decode_value(client.unary(kPrefix + "Unary", encode_value(0))), 0, label + " unary(0)");
    check_eq(decode_value(client.unary(kPrefix + "Unary", encode_value(42))), 42, label + " unary(42)");

    // 5. Metadata + duplicate-preserving trailers
    if (dup_handler_returned != nullptr) {
        ModuleCallOptions md_opts;
        md_opts.metadata.emplace_back("x-client-tag", ModuleBytes{'c', 'p', 'p', '-', '1'});
        md_opts.metadata.emplace_back("x-dup", ModuleBytes{'a'});
        md_opts.metadata.emplace_back("x-dup", ModuleBytes{'b'});
        auto call = client.open(kPrefix + "Unary", false, false, md_opts);
        call.send(encode_value(7));
        call.half_close();
        check_eq(decode_value(*call.receive()), 7, label + " md resp");
        check_true(!call.receive().has_value(), label + " md eof");
        const auto tr = call.trailers();
        auto echo = ipc::find_metadata_value(tr, "x-server-echo");
        check_true(echo.has_value() && *echo == ModuleBytes{'c', 'p', 'p', '-', '1'}, label + " x-server-echo");
        std::vector<std::string> dups;
        for (const auto& entry : tr) {
            if (entry.first == "x-dup-echo") dups.emplace_back(entry.second.begin(), entry.second.end());
        }
        check_true(dups.size() == 2 && dups[0] == "a" && dups[1] == "b", label + " dup trailers preserved");
    }

    // 6. Server stream + early cancel
    {
        auto call = client.open(kPrefix + "Server", false, true);
        call.send(encode_value(15));
        call.half_close();
        for (std::int32_t i = 0; i < 15; ++i) {
            check_eq(decode_value(*call.receive()), i, label + " server[" + std::to_string(i) + "]");
        }
        check_true(!call.receive().has_value(), label + " server eof");
    }
    if (early_stream_cancelled) {
        const int before = early_stream_cancelled->load();
        {
            auto call = client.open(kPrefix + "Server", false, true);
            call.send(encode_value(1000));
            call.half_close();
            check_eq(decode_value(*call.receive()), 0, label + " early cancel first");
            call.close();
        }
        const auto dl = std::chrono::steady_clock::now() + 2s;
        while (early_stream_cancelled->load() <= before && std::chrono::steady_clock::now() < dl) {
            std::this_thread::sleep_for(10ms);
        }
        check_true(early_stream_cancelled->load() > before, label + " server observed early cancel");
    }

    // 7. Client stream + early completion with stalled sender
    {
        auto call = client.open(kPrefix + "Client", true, false);
        for (std::int32_t i = 0; i < 10; ++i) call.send(encode_value(i));
        call.half_close();
        check_eq(decode_value(*call.receive()), 45, label + " client sum");
        check_true(!call.receive().has_value(), label + " client eof");
    }
    {
        auto call = client.open(kPrefix + "Client", true, false);
        const auto start = std::chrono::steady_clock::now();
        auto stalled = std::async(std::launch::async, [call] {
            call.send(encode_value(-2));
            for (int i = 0; i < 100; ++i) {
                std::this_thread::sleep_for(25ms);
                try {
                    call.send(encode_value(i));
                } catch (const ModuleRequestClosedError&) {
                    return true;
                }
            }
            return false;
        });
        check_eq(decode_value(*call.receive()), 42, label + " early client resp");
        check_true(!call.receive().has_value(), label + " early client eof");
        check_true(stalled.get(), label + " stalled sender observed RequestClosed");
        check_true(std::chrono::steady_clock::now() - start < 2s, label + " early client finished promptly");
    }

    // 8. Bidi interactive ping-pong
    {
        auto call = client.open(kPrefix + "Bidi", true, true);
        for (std::int32_t i = 0; i < 8; ++i) {
            call.send(encode_value(i));
            check_eq(decode_value(*call.receive()), i, label + " bidi[" + std::to_string(i) + "]");
        }
        call.half_close();
        check_true(!call.receive().has_value(), label + " bidi eof");
    }

    // 9. Concurrent multiplexed unary calls (16)
    {
        std::vector<std::future<ModuleBytes>> futs;
        for (std::int32_t i = 0; i < 16; ++i) {
            futs.push_back(client.unary_async(kPrefix + "Unary", encode_value(i)));
        }
        for (std::int32_t i = 0; i < 16; ++i) {
            check_eq(decode_value(futs[static_cast<std::size_t>(i)].get()), i, label + " concurrent");
        }
    }

    // 10. Error propagation
    try {
        (void)client.unary(kPrefix + "Fail", {});
        throw std::runtime_error(label + " Fail should have thrown");
    } catch (const ModuleError& err) {
        check_eq(err.code(), 7, label + " Fail grpc code");
        check_true(!err.details().empty(), label + " Fail details");
        const auto parsed = ipc::parse_core_error(err.details());
        check_eq(parsed.app_code, 42, label + " Fail app code");
    }
    expect_error(7, [&] { (void)client.unary(kPrefix + "Unary", encode_value(-1)); },
                 label + " Unary(-1)", true);
    expect_error(12, [&] { (void)client.unary("/unknown.Service/Method", {}); }, label + " unknown method");
    expect_error(3, [&] {
        auto c = client.open(kPrefix + "Unary", true, false);
        c.send(encode_value(1));
        c.half_close();
        (void)c.receive();
    }, label + " cardinality mismatch");

    // Duplicate unary request must return code 3 even if handler ignores cancel and returns normally.
    if (dup_handler_returned) {
        dup_handler_returned->store(false);
        expect_error(3, [&] {
            auto c = client.open(kPrefix + "Unary", false, false);
            c.send(encode_value(-3));
            c.send(encode_value(1));
            (void)c.receive();
        }, label + " duplicate unary request");
    }

    // Timeout == 0 and active timeout expiry
    {
        ModuleCallOptions opts;
        opts.timeout = 0ms;
        expect_error(4, [&] { (void)client.unary(kPrefix + "Wait", {}, opts); }, label + " timeout 0");
    }
    {
        ModuleCallOptions opts;
        opts.timeout = 40ms;
        expect_error(4, [&] { (void)client.unary(kPrefix + "Wait", {}, opts); }, label + " timeout 40ms");
    }
    // Explicit cancellation via token
    {
        ModuleCallOptions opts;
        opts.cancelled = std::make_shared<ModuleCancellationToken>();
        auto fut = client.unary_async(kPrefix + "Wait", {}, opts);
        std::this_thread::sleep_for(25ms);
        opts.cancelled->cancel();
        expect_error(1, [&] { (void)fut.get(); }, label + " cancel token");
    }
}

static void test_handshake_and_limits() {
    // 1. Handshake metadata exchange + rejection
    IpcServerOptions opts;
    opts.handshake = [](const synurang::IpcHandshakeInfo& info) {
        auto tok = ipc::find_metadata_value(info.metadata, "x-auth");
        if (!tok || *tok != ModuleBytes{'s', 'e', 'c', 'r', 'e', 't'}) {
            return synurang::IpcHandshakeDecision{1, "unauthorized", {}};
        }
        IpcMetadata ack_md;
        ack_md.emplace_back("x-server", ModuleBytes{'c', 'p', 'p'});
        return synurang::IpcHandshakeDecision{0, "", std::move(ack_md)};
    };
    IpcServer srv(opts);
    register_test_service(srv);
    const std::string ep = srv.listen("tcp://127.0.0.1:0");
    srv.start();

    IpcClientOptions bad_opts;
    bad_opts.hello_metadata.emplace_back("x-auth", ModuleBytes{'n', 'o'});
    expect_error(7, [&] { (void)IpcClient::connect(ep, bad_opts); }, "handshake reject");

    IpcClientOptions ok_opts;
    ok_opts.hello_metadata.emplace_back("x-auth", ModuleBytes{'s', 'e', 'c', 'r', 'e', 't'});
    ok_opts.max_frame_payload = 1024;
    auto client = IpcClient::connect(ep, ok_opts);
    auto sv = ipc::find_metadata_value(client.hello_metadata(), "x-server");
    check_true(sv.has_value() && *sv == ModuleBytes{'c', 'p', 'p'}, "handshake ack metadata");

    // 11. OPEN exceeding max_frame_payload fails with code 8 without corrupting connection.
    ModuleCallOptions big_opts;
    big_opts.metadata.emplace_back("x-big", ModuleBytes(2048, 'x'));
    expect_error(8, [&] { (void)client.open(kPrefix + "Unary", false, false, big_opts); }, "oversize OPEN");
    check_eq(decode_value(client.unary(kPrefix + "Unary", encode_value(123))), 123, "connection intact after code 8");

    client.close();
    srv.stop();

    // 2. Handshake timeout against silent server
    auto silent = ipc::IpcListener::bind("tcp://127.0.0.1:0");
    const std::string silent_ep = silent->canonical_endpoint();
    std::atomic_bool stop_silent{false};
    std::thread silent_thread([&] {
        auto s = silent->accept();
        while (!stop_silent.load()) std::this_thread::sleep_for(10ms);
        if (s) s->close();
    });
    struct SilentGuard {
        std::atomic_bool& stop;
        std::unique_ptr<ipc::IpcListener>& ln;
        std::thread& t;
        ~SilentGuard() {
            stop.store(true);
            if (ln) ln->close();
            if (t.joinable()) t.join();
        }
    } silent_guard{stop_silent, silent, silent_thread};
    IpcClientOptions hs_opts;
    hs_opts.handshake_timeout = 80ms;
    expect_error(4, [&] { (void)IpcClient::connect(silent_ep, hs_opts); }, "handshake timeout");
    std::cout << "C++ IPC handshake metadata/rejection/timeout/frame-limit passed\n";
}

static void test_unix_and_tcp_and_goaway() {
    auto tmp = std::filesystem::temp_directory_path() /
               ("synurang-cpp-ipc-" + std::to_string(std::chrono::steady_clock::now().time_since_epoch().count()));
    std::filesystem::create_directories(tmp);
    struct Cleanup {
        std::filesystem::path p;
        ~Cleanup() { std::error_code ec; std::filesystem::remove_all(p, ec); }
    } cleanup{tmp};

#ifndef _WIN32
    // 12. Refuse to overwrite regular file
    const auto regular = tmp / "existing.txt";
    { std::ofstream f(regular); f << "keep-me"; }
    {
        IpcServer guard_srv;
        expect_error(9, [&] { (void)guard_srv.listen("unix://" + regular.string()); }, "refuse regular file");
        std::ifstream f(regular);
        std::string content;
        std::getline(f, content);
        check_eq(content, std::string("keep-me"), "regular file preserved");
    }

    // 3. UDS full suite + 0600 permission check
    {
        const auto sock = tmp / "test.sock";
        std::atomic<int> cancelled{0};
        std::atomic<bool> dup_returned{false};
        IpcServer srv;
        register_test_service(srv, &cancelled, &dup_returned);
        const std::string ep = srv.listen("unix://" + sock.string());
        struct stat st{};
        check_true(::lstat(sock.c_str(), &st) == 0, "sock exists");
        check_eq(st.st_mode & 0777, static_cast<mode_t>(0600), "sock mode 0600");
        srv.start();
        auto client = IpcClient::connect(ep);
        run_rpc_suite(client, "UDS", &cancelled, &dup_returned);
        client.close();
        srv.graceful_stop(2s);
        std::cout << "C++ IPC UDS suite passed\n";
    }
#else
    // 3. Windows Named Pipe N:1 full suite + concurrent clients
    {
        const std::string pipe_name = "synurang-cpp-n1-" +
                                      std::to_string(GetCurrentProcessId()) + "-" +
                                      std::to_string(std::chrono::steady_clock::now().time_since_epoch().count());
        std::atomic<int> cancelled{0};
        std::atomic<bool> dup_returned{false};
        IpcServer srv;
        register_test_service(srv, &cancelled, &dup_returned);
        const std::string ep = srv.listen("pipe://" + pipe_name);
        srv.start();
        auto c1 = IpcClient::connect(ep);
        auto c2 = IpcClient::connect(ep);
        run_rpc_suite(c1, "PIPE-1", &cancelled, &dup_returned);
        check_eq(decode_value(c2.unary(kPrefix + "Unary", encode_value(77))), 77, "PIPE-2 concurrent client");
        c1.close();
        c2.close();
        srv.graceful_stop(2s);
        std::cout << "C++ IPC Named Pipe N:1 suite passed\n";
    }
#endif

    // 3. TCP full suite
    {
        std::atomic<int> cancelled{0};
        std::atomic<bool> dup_returned{false};
        IpcServer srv;
        register_test_service(srv, &cancelled, &dup_returned);
        const std::string ep = srv.listen("tcp://127.0.0.1:0");
        srv.start();
        auto client = IpcClient::connect(ep);
        run_rpc_suite(client, "TCP", &cancelled, &dup_returned);
        client.close();
        srv.graceful_stop(2s);
        std::cout << "C++ IPC TCP suite passed\n";
    }

    // 13a. GOAWAY(DRAIN) allows in-flight Wait(80ms) while rejecting new OPENs with code 14
    {
        IpcServer srv;
        register_test_service(srv);
        const std::string ep = srv.listen("tcp://127.0.0.1:0");
        srv.start();
        auto client = IpcClient::connect(ep);
        auto inflight = client.unary_async(kPrefix + "Wait", encode_value(80));
        std::this_thread::sleep_for(15ms);
        auto stop_fut = std::async(std::launch::async, [&] { srv.graceful_stop(2s); });
        const auto dl = std::chrono::steady_clock::now() + 1s;
        while (!client.is_draining() && std::chrono::steady_clock::now() < dl) {
            std::this_thread::sleep_for(5ms);
        }
        check_true(client.is_draining(), "client observed GOAWAY(DRAIN)");
        expect_error(14, [&] { (void)client.open(kPrefix + "Unary", false, false); }, "OPEN during drain");
        check_eq(decode_value(inflight.get()), 80, "in-flight Wait completed during drain");
        stop_fut.get();
        client.close();
    }

    // 13b. GOAWAY(FORCE) / stop() fails in-flight with code 14
    {
        IpcServer srv;
        register_test_service(srv);
        const std::string ep = srv.listen("tcp://127.0.0.1:0");
        srv.start();
        auto client = IpcClient::connect(ep);
        auto inflight = client.unary_async(kPrefix + "Wait", encode_value(0));
        std::this_thread::sleep_for(15ms);
        srv.stop();
        expect_error(14, [&] { (void)inflight.get(); }, "in-flight failed on GOAWAY(FORCE)");
        client.close();
    }
    std::cout << "C++ IPC GOAWAY(DRAIN/FORCE) passed\n";
}

static void test_spawn_and_early_exit(const char* self_exe) {
    // 14. 1:1 spawn + serve_child round-trip
    auto proc = IpcClient::spawn(self_exe, {"--child"});
    run_rpc_suite(proc.client(), "SPAWN");
    proc.close();
    expect_error(14, [&] { (void)proc.client(); }, "IpcProcess::client() after close");

    // Early child exit detection
    expect_error(14, [&] { (void)IpcClient::spawn(self_exe, {"--exit-now"}); }, "early child exit");
    std::cout << "C++ IPC spawn + serve_child + early exit passed\n";
}

#ifdef SYNURANG_TEST_MODULE_BRIDGE
static void test_module_bridge() {
    auto host = synurang::ModuleHost::linked(Synurang_GetApi());
    IpcServer srv;
    srv.mount_module(std::move(host));
    const std::string ep = srv.listen("tcp://127.0.0.1:0");
    srv.start();
    auto client = IpcClient::connect(ep);
    run_rpc_suite(client, "MODULE_BRIDGE");

    // Duplicate unary request against mounted ModuleHost must return code 3.
    expect_error(3, [&] {
        auto c = client.open(kPrefix + "Wait", false, false);
        c.send(encode_value(1));
        c.send(encode_value(2));
        (void)c.receive();
    }, "MODULE_BRIDGE duplicate unary request");

    // Wire-level OPEN with has_shape=false on streaming & unary methods against mounted ModuleHost.
    {
        auto raw = ipc::dial_endpoint(ep);
        const auto dl = ipc::make_deadline(5s);
        ipc::write_frame_blocking(*raw, ipc::encode_hello(0u, {}), ipc::kDefaultMaxFramePayload, dl);
        const auto ack = ipc::read_frame(*raw, ipc::kDefaultMaxFramePayload, dl);
        check_eq(ack.kind, ipc::kKindHelloAck, "bridge raw ack");

        // Client stream with has_shape=false (request_stream=false, response_stream=false on wire).
        {
            ipc::OpenPayload op;
            op.request_stream = false;
            op.response_stream = false;
            op.has_shape = false;
            op.path = kPrefix + "Client";
            ipc::write_frame_blocking(*raw, ipc::encode_open(1u, op), ipc::kDefaultMaxFramePayload, dl);
            ipc::write_frame_blocking(*raw, ipc::Frame{1u, ipc::kKindMessage, encode_value(10)}, ipc::kDefaultMaxFramePayload, dl);
            ipc::write_frame_blocking(*raw, ipc::Frame{1u, ipc::kKindMessage, encode_value(20)}, ipc::kDefaultMaxFramePayload, dl);
            ipc::write_frame_blocking(*raw, ipc::Frame{1u, ipc::kKindMessage, encode_value(30)}, ipc::kDefaultMaxFramePayload, dl);
            ipc::write_frame_blocking(*raw, ipc::Frame{1u, ipc::kKindHalfClose, {}}, ipc::kDefaultMaxFramePayload, dl);
            const auto msg = ipc::read_frame(*raw, ipc::kDefaultMaxFramePayload, dl);
            check_eq(msg.kind, ipc::kKindMessage, "bridge has_shape=false client msg");
            check_eq(decode_value(msg.payload), 60, "bridge has_shape=false client sum");
            const auto term = ipc::read_frame(*raw, ipc::kDefaultMaxFramePayload, dl);
            check_eq(term.kind, ipc::kKindTerminal, "bridge has_shape=false client term");
            check_eq(ipc::decode_terminal(term.payload).code, static_cast<std::uint8_t>(0), "bridge has_shape=false client ok");
        }

        // Server stream with has_shape=false.
        {
            ipc::OpenPayload op;
            op.request_stream = false;
            op.response_stream = false;
            op.has_shape = false;
            op.path = kPrefix + "Server";
            ipc::write_frame_blocking(*raw, ipc::encode_open(2u, op), ipc::kDefaultMaxFramePayload, dl);
            ipc::write_frame_blocking(*raw, ipc::Frame{2u, ipc::kKindMessage, encode_value(4)}, ipc::kDefaultMaxFramePayload, dl);
            ipc::write_frame_blocking(*raw, ipc::Frame{2u, ipc::kKindHalfClose, {}}, ipc::kDefaultMaxFramePayload, dl);
            for (std::int32_t i = 0; i < 4; ++i) {
                const auto msg = ipc::read_frame(*raw, ipc::kDefaultMaxFramePayload, dl);
                check_eq(msg.kind, ipc::kKindMessage, "bridge has_shape=false server msg");
                check_eq(decode_value(msg.payload), i, "bridge has_shape=false server val");
            }
            const auto term = ipc::read_frame(*raw, ipc::kDefaultMaxFramePayload, dl);
            check_eq(term.kind, ipc::kKindTerminal, "bridge has_shape=false server term");
            check_eq(ipc::decode_terminal(term.payload).code, static_cast<std::uint8_t>(0), "bridge has_shape=false server ok");
        }

        // Bidi stream with has_shape=false.
        {
            ipc::OpenPayload op;
            op.request_stream = false;
            op.response_stream = false;
            op.has_shape = false;
            op.path = kPrefix + "Bidi";
            ipc::write_frame_blocking(*raw, ipc::encode_open(3u, op), ipc::kDefaultMaxFramePayload, dl);
            for (std::int32_t i = 1; i <= 3; ++i) {
                ipc::write_frame_blocking(*raw, ipc::Frame{3u, ipc::kKindMessage, encode_value(i * 10)}, ipc::kDefaultMaxFramePayload, dl);
                const auto msg = ipc::read_frame(*raw, ipc::kDefaultMaxFramePayload, dl);
                check_eq(msg.kind, ipc::kKindMessage, "bridge has_shape=false bidi msg");
                check_eq(decode_value(msg.payload), i * 10, "bridge has_shape=false bidi val");
            }
            ipc::write_frame_blocking(*raw, ipc::Frame{3u, ipc::kKindHalfClose, {}}, ipc::kDefaultMaxFramePayload, dl);
            const auto term = ipc::read_frame(*raw, ipc::kDefaultMaxFramePayload, dl);
            check_eq(term.kind, ipc::kKindTerminal, "bridge has_shape=false bidi term");
            check_eq(ipc::decode_terminal(term.payload).code, static_cast<std::uint8_t>(0), "bridge has_shape=false bidi ok");
        }

        // Duplicate unary request with has_shape=false must still be rejected by ModuleHost with code 3.
        {
            ipc::OpenPayload op;
            op.request_stream = false;
            op.response_stream = false;
            op.has_shape = false;
            op.path = kPrefix + "Wait";
            ipc::write_frame_blocking(*raw, ipc::encode_open(4u, op), ipc::kDefaultMaxFramePayload, dl);
            ipc::write_frame_blocking(*raw, ipc::Frame{4u, ipc::kKindMessage, encode_value(1)}, ipc::kDefaultMaxFramePayload, dl);
            ipc::write_frame_blocking(*raw, ipc::Frame{4u, ipc::kKindMessage, encode_value(2)}, ipc::kDefaultMaxFramePayload, dl);
            const auto term = ipc::read_frame(*raw, ipc::kDefaultMaxFramePayload, dl);
            check_eq(term.kind, ipc::kKindTerminal, "bridge has_shape=false dup unary term");
            check_eq(ipc::decode_terminal(term.payload).code, static_cast<std::uint8_t>(3), "bridge has_shape=false dup unary code 3");
        }

        raw->close();
    }

    client.close();
    srv.stop();
    std::cout << "C++ IPC IpcServer::mount_module bridge passed\n";
}
#endif

static void test_raii_drop_without_close_and_moved_from() {
    std::atomic<int> early_cancelled{0};
    IpcServer srv;
    register_test_service(srv, &early_cancelled);
    const std::string ep = srv.listen("tcp://127.0.0.1:0");
    srv.start();

    // Drop IpcClient without calling close() (must not leak ClientState or threads under ASan/LSan).
    {
        auto client = IpcClient::connect(ep);
        check_eq(decode_value(client.unary(kPrefix + "Unary", encode_value(55))), 55, "drop client unary");
    }

    // Drop active streaming IpcCall without calling close() -> server must observe cancel.
    {
        auto client = IpcClient::connect(ep);
        const int before = early_cancelled.load();
        {
            auto call = client.open(kPrefix + "Server", false, true);
            call.send(encode_value(1000));
            call.half_close();
            check_eq(decode_value(*call.receive()), 0, "raii drop call first msg");
            // Drop call without calling call.close()!
        }
        const auto dl = std::chrono::steady_clock::now() + 2s;
        while (early_cancelled.load() <= before && std::chrono::steady_clock::now() < dl) {
            std::this_thread::sleep_for(10ms);
        }
        check_true(early_cancelled.load() > before, "raii dropped streaming call cancelled server");

        // half_close after explicit cancel must throw ModuleError(1) (M4 dead check fix).
        {
            auto call = client.open(kPrefix + "Bidi", true, true);
            call.cancel(1);
            expect_error(1, [&] { call.half_close(); }, "half_close after cancel");
        }

        // Moved-from IpcCall guard.
        {
            auto call = client.open(kPrefix + "Bidi", true, true);
            auto moved = std::move(call);
            expect_error(1, [&] { call.send(encode_value(1)); }, "moved-from IpcCall send");
            expect_error(1, [&] { (void)call.receive(); }, "moved-from IpcCall receive");
            call.close(); // must be safe no-op
            moved.close();
        }

        // Drop IpcClient while an IpcCall outlives it, then drop IpcCall without close().
        {
            std::optional<IpcClient> temp_client(IpcClient::connect(ep));
            auto call = temp_client->open(kPrefix + "Bidi", true, true);
            temp_client.reset();
            call.send(encode_value(77));
            check_eq(decode_value(*call.receive()), 77, "call outliving IpcClient works");
            // Drop call without close() -> cleanly tears down CallController and ClientState!
        }

        // Moved-from IpcClient guard.
        {
            auto c1 = IpcClient::connect(ep);
            auto c2 = std::move(c1);
            check_true(!c1.is_alive(), "moved-from IpcClient not alive");
            expect_error(14, [&] { (void)c1.open(kPrefix + "Unary", false, false); }, "moved-from IpcClient open");
            c1.close(); // safe no-op
            c2.close();
        }
    }

    srv.stop();
    std::cout << "C++ IPC RAII drop-without-close & moved-from guards passed\n";
}

static void test_oversized_server_frames_and_code_clamping() {
    IpcServerOptions opts;
    opts.max_frame_payload = 1024;
    IpcServer srv(opts);
    register_test_service(srv);

    srv.register_method("/test.Svc/OversizedResp", false, false, [](IpcServerCall& call) {
        (void)call.recv_one();
        call.send(ModuleBytes(2048, 'R'));
    });
    srv.register_method("/test.Svc/OversizedRespSwallowed", false, false, [](IpcServerCall& call) {
        (void)call.recv_one();
        try {
            call.send(ModuleBytes(2048, 'R'));
        } catch (const ModuleError&) {
            // Even if handler swallows the send error, call must still fail with code 8.
        }
    });
    srv.register_method("/test.Svc/OversizedTrailerOk", false, false, [](IpcServerCall& call) {
        (void)call.recv_one();
        call.set_trailer("x-huge", ModuleBytes(2048, 'T'));
        call.send(encode_value(7));
    });
    srv.register_method("/test.Svc/OversizedTrailerErr", false, false, [](IpcServerCall& call) {
        (void)call.recv_one();
        call.set_trailer("x-huge", ModuleBytes(2048, 'T'));
        throw ModuleError(7, "denied");
    });
    srv.register_method("/test.Svc/ErrZero", false, false, [](IpcServerCall& call) {
        (void)call.recv_one();
        throw ModuleError(0, "zero error");
    });
    srv.register_method("/test.Svc/Err256", false, false, [](IpcServerCall& call) {
        (void)call.recv_one();
        throw ModuleError(256, "overflow error");
    });
    srv.register_method("/test.Svc/ErrNeg", false, false, [](IpcServerCall& call) {
        (void)call.recv_one();
        throw ModuleError(-5, "negative error");
    });

    const std::string ep = srv.listen("tcp://127.0.0.1:0");
    srv.start();
    auto client = IpcClient::connect(ep);

    expect_error(8, [&] { (void)client.unary("/test.Svc/OversizedResp", encode_value(1)); },
                 "oversized server response");
    expect_error(8, [&] { (void)client.unary("/test.Svc/OversizedRespSwallowed", encode_value(1)); },
                 "oversized server response swallowed");
    expect_error(8, [&] { (void)client.unary("/test.Svc/OversizedTrailerOk", encode_value(1)); },
                 "oversized terminal trailer ok fallback");
    expect_error(7, [&] { (void)client.unary("/test.Svc/OversizedTrailerErr", encode_value(1)); },
                 "oversized terminal trailer err fallback");
    expect_error(2, [&] { (void)client.unary("/test.Svc/ErrZero", encode_value(1)); },
                 "ModuleError(0) clamped to 2");
    expect_error(2, [&] { (void)client.unary("/test.Svc/Err256", encode_value(1)); },
                 "ModuleError(256) clamped to 2");
    expect_error(2, [&] { (void)client.unary("/test.Svc/ErrNeg", encode_value(1)); },
                 "ModuleError(-5) clamped to 2");

    // Connection must remain healthy after all per-call failures.
    check_eq(decode_value(client.unary(kPrefix + "Unary", encode_value(99))), 99,
             "connection intact after oversized/clamped errors");

    client.close();
    srv.stop();

    // Client-side clamping when a peer sends TERMINAL with out-of-range wire code (> 16).
    {
        auto ln = ipc::IpcListener::bind("tcp://127.0.0.1:0");
        const std::string raw_ep = ln->canonical_endpoint();
        std::thread raw_srv([&] {
            auto s = ln->accept();
            if (!s) return;
            const auto dl = ipc::make_deadline(5s);
            try {
                (void)ipc::read_frame(*s, ipc::kMaxHandshakePayload, dl);
                ipc::write_frame_blocking(*s, ipc::encode_hello_ack(0, "", {}), ipc::kMaxHandshakePayload, dl);
                const auto open_f = ipc::read_frame(*s, ipc::kDefaultMaxFramePayload, dl);
                // Drain unary MESSAGE + HALF_CLOSE so Winsock does not emit TCP RST on close.
                (void)ipc::read_frame(*s, ipc::kDefaultMaxFramePayload, dl);
                (void)ipc::read_frame(*s, ipc::kDefaultMaxFramePayload, dl);
                const auto term = ipc::encode_terminal(open_f.call_id, static_cast<std::uint8_t>(200),
                                                       ipc::encode_core_error(200, "bogus"), {});
                ipc::write_frame_blocking(*s, term, ipc::kDefaultMaxFramePayload, dl);
                // Wait for peer EOF after c.close() so TERMINAL is delivered before socket teardown.
                bool clean_eof = false;
                (void)ipc::read_frame(*s, ipc::kDefaultMaxFramePayload, dl, &clean_eof);
            } catch (...) {}
            s->close();
        });
        struct RawSrvGuard {
            std::unique_ptr<ipc::IpcListener>& ln;
            std::thread& t;
            ~RawSrvGuard() {
                if (ln) ln->close();
                if (t.joinable()) t.join();
            }
        } raw_srv_guard{ln, raw_srv};
        auto c = IpcClient::connect(raw_ep);
        expect_error(2, [&] { (void)c.unary(kPrefix + "Unary", encode_value(1)); },
                     "client clamps received TERMINAL code 200 to 2");
        c.close();
    }

    std::cout << "C++ IPC oversized frames & TERMINAL code clamping passed\n";
}

static void test_limits_extreme_timeout_and_slowloris_stop() {
    // max_concurrent_calls + extreme timeout_ms = UINT64_MAX - 1
    {
        std::atomic<int> in_wait{0};
        IpcServerOptions opts;
        opts.max_concurrent_calls = 2;
        IpcServer srv(opts);
        srv.register_method(kPrefix + "Unary", false, false, [](IpcServerCall& call) {
            call.send(call.recv_one());
        });
        srv.register_method(kPrefix + "Wait", false, false, [&in_wait](IpcServerCall& call) {
            (void)call.recv_one();
            in_wait.fetch_add(1);
            call.wait_cancelled();
            throw ModuleError(1, "Cancelled");
        });
        const std::string ep = srv.listen("tcp://127.0.0.1:0");
        srv.start();
        auto client = IpcClient::connect(ep);

        auto tok1 = std::make_shared<ModuleCancellationToken>();
        auto tok2 = std::make_shared<ModuleCancellationToken>();
        ModuleCallOptions o1;
        o1.cancelled = tok1;
        ModuleCallOptions o2;
        o2.cancelled = tok2;
        auto f1 = client.unary_async(kPrefix + "Wait", encode_value(0), o1);
        auto f2 = client.unary_async(kPrefix + "Wait", encode_value(0), o2);

        const auto dl = std::chrono::steady_clock::now() + 2s;
        while (in_wait.load() < 2 && std::chrono::steady_clock::now() < dl) {
            std::this_thread::sleep_for(5ms);
        }
        check_eq(in_wait.load(), 2, "two calls entered Wait");

        // 3rd concurrent call must be rejected with code 8.
        expect_error(8, [&] { (void)client.unary(kPrefix + "Unary", encode_value(3)); },
                     "max_concurrent_calls rejects 3rd call");

        tok1->cancel();
        tok2->cancel();
        expect_error(1, [&] { (void)f1.get(); }, "wait1 cancelled");
        expect_error(1, [&] { (void)f2.get(); }, "wait2 cancelled");

        // After slots free up, normal RPC works (retry briefly until finish_call clears slots).
        const auto retry_dl = std::chrono::steady_clock::now() + 2s;
        bool ok = false;
        while (std::chrono::steady_clock::now() < retry_dl) {
            try {
                check_eq(decode_value(client.unary(kPrefix + "Unary", encode_value(11))), 11, "after slots freed");
                ok = true;
                break;
            } catch (const ModuleError& err) {
                if (err.code() != 8) throw;
                std::this_thread::sleep_for(5ms);
            }
        }
        check_true(ok, "call succeeded after concurrent slots freed");

        // Client-side extreme timeout (milliseconds::max()) must not overflow timer_cv.wait_until.
        {
            ModuleCallOptions max_to;
            max_to.timeout = std::chrono::milliseconds::max();
            check_eq(decode_value(client.unary(kPrefix + "Unary", encode_value(77), max_to)), 77,
                     "client extreme timeout_ms");
        }

        // Server-side extreme wire timeout_ms = UINT64_MAX - 1 must not overflow wait_until.
        {
            auto raw = ipc::dial_endpoint(ep);
            const auto rdl = ipc::make_deadline(5s);
            ipc::write_frame_blocking(*raw, ipc::encode_hello(0u, {}), ipc::kMaxHandshakePayload, rdl);
            (void)ipc::read_frame(*raw, ipc::kMaxHandshakePayload, rdl);
            ipc::OpenPayload op;
            op.request_stream = false;
            op.response_stream = false;
            op.has_shape = true;
            op.has_timeout = true;
            op.timeout_ms = std::numeric_limits<std::uint64_t>::max() - 1u;
            op.path = kPrefix + "Unary";
            ipc::write_frame_blocking(*raw, ipc::encode_open(1u, op), ipc::kDefaultMaxFramePayload, rdl);
            ipc::write_frame_blocking(*raw, ipc::Frame{1u, ipc::kKindMessage, encode_value(88)},
                                      ipc::kDefaultMaxFramePayload, rdl);
            ipc::write_frame_blocking(*raw, ipc::Frame{1u, ipc::kKindHalfClose, {}},
                                      ipc::kDefaultMaxFramePayload, rdl);
            const auto msg = ipc::read_frame(*raw, ipc::kDefaultMaxFramePayload, rdl);
            check_eq(msg.kind, ipc::kKindMessage, "extreme timeout_ms response");
            check_eq(decode_value(msg.payload), 88, "extreme timeout_ms value");
            const auto term = ipc::read_frame(*raw, ipc::kDefaultMaxFramePayload, rdl);
            check_eq(ipc::decode_terminal(term.payload).code, static_cast<std::uint8_t>(0),
                     "extreme timeout_ms terminal ok");
            raw->close();
        }

        client.close();
        srv.stop();
    }

    // Stalled pre-handshake client (slowloris) must be aborted immediately on stop() and graceful_stop().
    for (int mode = 0; mode < 2; ++mode) {
        IpcServerOptions opts;
        opts.handshake_timeout = 30s;
        IpcServer srv(opts);
        register_test_service(srv);
        const std::string ep = srv.listen("tcp://127.0.0.1:0");
        srv.start();

        auto slowloris = ipc::dial_endpoint(ep);
        std::this_thread::sleep_for(30ms);

        const auto t0 = std::chrono::steady_clock::now();
        if (mode == 0) srv.stop();
        else srv.graceful_stop(5s);
        const auto elapsed = std::chrono::steady_clock::now() - t0;
        check_true(elapsed < 2s, mode == 0 ? "stop() aborted slowloris promptly"
                                           : "graceful_stop() aborted slowloris promptly");
        slowloris->close();
    }

    // Eager connection & call thread reaping across many sequential connections with tight max_connections.
    {
        IpcServerOptions opts;
        opts.max_connections = 4;
        IpcServer srv(opts);
        register_test_service(srv);
        const std::string ep = srv.listen("tcp://127.0.0.1:0");
        srv.start();
        for (int i = 0; i < 32; ++i) {
            auto c = IpcClient::connect(ep);
            check_eq(decode_value(c.unary(kPrefix + "Unary", encode_value(i))), i, "reap conn unary");
            c.close();
        }
        srv.stop();
    }

    std::cout << "C++ IPC max_concurrent_calls, extreme timeout, slowloris stop passed\n";
}

#ifndef _WIN32
static void test_unix_active_socket_and_inode_guard() {
    auto tmp = std::filesystem::temp_directory_path() /
               ("synurang-cpp-uds-guard-" + std::to_string(std::chrono::steady_clock::now().time_since_epoch().count()));
    std::filesystem::create_directories(tmp);
    struct Cleanup {
        std::filesystem::path p;
        ~Cleanup() { std::error_code ec; std::filesystem::remove_all(p, ec); }
    } cleanup{tmp};

    const auto sock = tmp / "active.sock";
    {
        IpcServer srv1;
        register_test_service(srv1);
        const std::string ep1 = srv1.listen("unix://" + sock.string());
        srv1.start();

        // Second server attempting to bind the same active UDS must fail with code 9 without disrupting srv1.
        IpcServer srv2;
        expect_error(9, [&] { (void)srv2.listen("unix://" + sock.string()); }, "active UDS socket protected");

        auto client = IpcClient::connect(ep1);
        check_eq(decode_value(client.unary(kPrefix + "Unary", encode_value(321))), 321,
                 "active UDS server still healthy");
        client.close();
        srv1.stop();
    }

    // Verify (st_dev, st_ino) guard: if path is replaced after bind, ~IpcListener must NOT unlink replacement.
    {
        const auto replaced = tmp / "replaced.sock";
        {
            auto ln = ipc::IpcListener::bind("unix://" + replaced.string());
            check_true(::unlink(replaced.c_str()) == 0, "unlink original sock");
            { std::ofstream f(replaced); f << "new-owner"; }
            ln->close();
        }
        check_true(std::filesystem::exists(replaced), "replacement file preserved by inode guard");
    }

    std::cout << "C++ IPC active UDS socket & inode guard passed\n";
}
#endif

static void test_mount_module_mock_and_cancellation_token() {
    // ModuleCancellationToken repeated cancel() & exception isolation.
    {
        ModuleCancellationToken tok;
        int count1 = 0;
        int count2 = 0;
        int count3 = 0;
        tok.subscribe_callback([&] {
            ++count1;
            throw std::runtime_error("callback boom");
        });
        tok.subscribe_callback([&] { ++count2; });
        tok.cancel();
        tok.cancel();
        check_eq(count1, 1, "cancel callback 1 fired exactly once");
        check_eq(count2, 1, "cancel callback 2 still fired after cb1 threw");
        tok.subscribe_callback([&] {
            ++count3;
            throw std::runtime_error("late callback boom");
        });
        check_eq(count3, 1, "late callback fired once with isolated exception");
    }

    // Custom mock Host mounted via mount_module: verifies metadata, cancel code forwarding, has_shape=false, and oversized response.
    struct MockState {
        std::mutex mu;
        std::condition_variable cv;
        std::deque<ModuleBytes> reqs;
        bool half_closed = false;
        std::optional<std::int32_t> cancelled_code;
        bool closed = false;
        bool has_shape = true;
        std::string path;
        IpcMetadata md;
    };

    struct MockCall {
        std::shared_ptr<MockState> st;
        void send(const ModuleBytes& b) const {
            std::lock_guard<std::mutex> l(st->mu);
            st->reqs.push_back(b);
            st->cv.notify_all();
        }
        void half_close() const {
            std::lock_guard<std::mutex> l(st->mu);
            st->half_closed = true;
            st->cv.notify_all();
        }
        std::optional<ModuleBytes> receive() const {
            std::unique_lock<std::mutex> l(st->mu);
            if (st->path == "/mock/Oversized") {
                st->cv.wait(l, [&] { return st->half_closed || st->cancelled_code.has_value() || st->closed; });
                if (st->cancelled_code) throw ModuleError(*st->cancelled_code, "cancelled");
                return ModuleBytes(2048, 'M');
            }
            if (st->path == "/mock/WaitCancel") {
                st->cv.wait(l, [&] { return st->cancelled_code.has_value() || st->closed; });
                if (st->cancelled_code) throw ModuleError(*st->cancelled_code, "cancelled");
                return std::nullopt;
            }
            if (st->path == "/mock/CheckMeta") {
                st->cv.wait(l, [&] { return st->half_closed || st->cancelled_code.has_value() || st->closed; });
                if (st->cancelled_code) throw ModuleError(*st->cancelled_code, "cancelled");
                if (!st->reqs.empty()) {
                    st->reqs.clear();
                    auto tag = ipc::find_metadata_value(st->md, "x-mod-key");
                    if (tag && *tag == ModuleBytes{'o', 'k'}) return encode_value(st->has_shape ? 1 : 2);
                    return encode_value(0);
                }
                return std::nullopt;
            }
            return std::nullopt;
        }
        void cancel(std::int32_t code) const {
            std::lock_guard<std::mutex> l(st->mu);
            if (!st->cancelled_code) st->cancelled_code = code;
            st->cv.notify_all();
        }
        void close() const {
            std::lock_guard<std::mutex> l(st->mu);
            st->closed = true;
            st->cv.notify_all();
        }
    };

    struct MockHost {
        std::shared_ptr<std::atomic<std::int32_t>> last_cancel_code = std::make_shared<std::atomic<std::int32_t>>(0);
        std::shared_ptr<std::mutex> last_mu = std::make_shared<std::mutex>();
        std::shared_ptr<std::shared_ptr<MockState>> last_state = std::make_shared<std::shared_ptr<MockState>>();

        MockCall open(const std::string& path, bool, bool, const ModuleCallOptions& opts, bool has_shape = true) const {
            auto st = std::make_shared<MockState>();
            st->path = path;
            st->md = opts.metadata;
            st->has_shape = has_shape;
            {
                std::lock_guard<std::mutex> l(*last_mu);
                *last_state = st;
            }
            return MockCall{st};
        }
    };

    MockHost mock;
    IpcServerOptions opts;
    opts.max_frame_payload = 1024;
    IpcServer srv(opts);
    srv.mount_module(mock);
    const std::string ep = srv.listen("tcp://127.0.0.1:0");
    srv.start();
    auto client = IpcClient::connect(ep);

    // 1. Metadata forwarding
    {
        ModuleCallOptions co;
        co.metadata.emplace_back("x-mod-key", ModuleBytes{'o', 'k'});
        check_eq(decode_value(client.unary("/mock/CheckMeta", encode_value(1), co)), 1,
                 "mount_module metadata forwarded");
    }

    // 2. Actual cancel code forwarding (code 5 != 1)
    {
        auto call = client.open("/mock/WaitCancel", false, false);
        call.send(encode_value(1));
        call.half_close();
        const auto wait_dl = std::chrono::steady_clock::now() + 2s;
        std::shared_ptr<MockState> st;
        while (std::chrono::steady_clock::now() < wait_dl) {
            {
                std::lock_guard<std::mutex> l(*mock.last_mu);
                if (*mock.last_state && (*mock.last_state)->path == "/mock/WaitCancel") st = *mock.last_state;
            }
            if (st) break;
            std::this_thread::sleep_for(5ms);
        }
        check_true(st != nullptr, "mock WaitCancel opened");
        call.cancel(5);
        const auto cancel_dl = std::chrono::steady_clock::now() + 2s;
        std::optional<std::int32_t> observed;
        while (std::chrono::steady_clock::now() < cancel_dl) {
            {
                std::lock_guard<std::mutex> l(st->mu);
                observed = st->cancelled_code;
            }
            if (observed) break;
            std::this_thread::sleep_for(5ms);
        }
        check_true(observed.has_value() && *observed == 5, "mount_module forwarded actual cancel code 5");
    }

    // 3. Oversized module response fails single call with code 8 without breaking connection
    expect_error(8, [&] { (void)client.unary("/mock/Oversized", encode_value(1)); },
                 "mount_module oversized response returns code 8");
    {
        ModuleCallOptions co;
        co.metadata.emplace_back("x-mod-key", ModuleBytes{'o', 'k'});
        check_eq(decode_value(client.unary("/mock/CheckMeta", encode_value(1), co)), 1,
                 "mount_module connection intact after oversized response");
    }

    // 4. Raw OPEN with has_shape=false forwards has_shape=false to host.open and allows multiple messages
    {
        auto raw = ipc::dial_endpoint(ep);
        const auto rdl = ipc::make_deadline(5s);
        ipc::write_frame_blocking(*raw, ipc::encode_hello(0u, {}), ipc::kMaxHandshakePayload, rdl);
        (void)ipc::read_frame(*raw, ipc::kMaxHandshakePayload, rdl);
        ipc::OpenPayload op;
        op.request_stream = false;
        op.response_stream = false;
        op.has_shape = false;
        op.path = "/mock/CheckMeta";
        op.metadata.emplace_back("x-mod-key", ModuleBytes{'o', 'k'});
        ipc::write_frame_blocking(*raw, ipc::encode_open(1u, op), ipc::kDefaultMaxFramePayload, rdl);
        ipc::write_frame_blocking(*raw, ipc::Frame{1u, ipc::kKindMessage, encode_value(1)},
                                  ipc::kDefaultMaxFramePayload, rdl);
        ipc::write_frame_blocking(*raw, ipc::Frame{1u, ipc::kKindMessage, encode_value(2)},
                                  ipc::kDefaultMaxFramePayload, rdl);
        ipc::write_frame_blocking(*raw, ipc::Frame{1u, ipc::kKindHalfClose, {}},
                                  ipc::kDefaultMaxFramePayload, rdl);
        const auto msg = ipc::read_frame(*raw, ipc::kDefaultMaxFramePayload, rdl);
        check_eq(msg.kind, ipc::kKindMessage, "mock has_shape=false msg");
        check_eq(decode_value(msg.payload), 2, "mock saw has_shape=false and accepted 2 messages");
        const auto term = ipc::read_frame(*raw, ipc::kDefaultMaxFramePayload, rdl);
        check_eq(ipc::decode_terminal(term.payload).code, static_cast<std::uint8_t>(0),
                 "mock has_shape=false ok");
        raw->close();
    }

    client.close();
    srv.stop();
    std::cout << "C++ IPC mount_module mock & ModuleCancellationToken checks passed\n";
}

static void test_wire_helpers() {
    const std::uint8_t bad_utf8[] = {0xFFu, 0xFEu};
    check_true(!ipc::is_valid_utf8(bad_utf8, sizeof(bad_utf8)), "invalid utf8 rejected");
    // Trailing bytes ignored for v1 forward compatibility
    auto go_away = ipc::encode_go_away(ipc::kGoAwayDrain, "bye");
    go_away.payload.push_back(0xAAu);
    const auto decoded = ipc::decode_go_away(go_away.payload);
    check_eq(decoded.reason, ipc::kGoAwayDrain, "goaway trailing ignored reason");
    check_eq(decoded.message, std::string("bye"), "goaway trailing ignored msg");
    auto cancel = ipc::encode_cancel(1u, 4);
    cancel.payload.push_back(0xBBu);
    check_eq(ipc::decode_cancel(cancel.payload), 4, "cancel trailing ignored");

    // C4: decode_terminal with dlen = 0xFFFFFFFB (32-bit size_t overflow guard).
    {
        const ModuleBytes evil_term{0x00u, 0xFFu, 0xFFu, 0xFFu, 0xFBu};
        expect_error(13, [&] { (void)ipc::decode_terminal(evil_term); }, "decode_terminal 0xFFFFFFFB");
    }

    // C4: normalize_max_payload bounds [1024, 16 MiB].
    check_eq(ipc::normalize_max_payload(0u), ipc::kMinFramePayload, "normalize min payload");
    check_eq(ipc::normalize_max_payload(100u * 1024u * 1024u), ipc::kMaxFramePayload, "normalize max payload");

    // H10: parse_endpoint rejects embedded NUL and unknown URI schemes.
    {
        std::string with_nul = "tcp://127.0.0.1:80";
        with_nul.push_back('\0');
        expect_error(3, [&] { (void)ipc::parse_endpoint(with_nul); }, "parse_endpoint embedded NUL");
        expect_error(3, [&] { (void)ipc::parse_endpoint("http://127.0.0.1:80"); }, "parse_endpoint unknown scheme");
    }

    std::cout << "C++ IPC wire helper checks passed\n";
}

static void test_worker_pool_and_hot_path() {
    // 1. Worker pool reuse: 2,000 sequential unary calls must reuse <= worker_threads threads.
    {
        std::mutex id_mu;
        std::set<std::thread::id> seen_threads;
        IpcServerOptions opts;
        opts.worker_threads = 2;
        opts.max_concurrent_calls = 64;
        IpcServer srv(opts);
        srv.register_method(kPrefix + "Unary", false, false, [&](IpcServerCall& call) {
            {
                std::lock_guard<std::mutex> l(id_mu);
                seen_threads.insert(std::this_thread::get_id());
            }
            call.send(call.recv_one());
        });
        srv.register_method(kPrefix + "Bidi", true, true, [](IpcServerCall& call) {
            while (auto item = call.recv()) {
                call.send(*item);
            }
        });
        const std::string ep = srv.listen("tcp://127.0.0.1:0");
        srv.start();
        auto client = IpcClient::connect(ep);

        for (std::int32_t i = 0; i < 2000; ++i) {
            check_eq(decode_value(client.unary(kPrefix + "Unary", encode_value(i))), i, "pool reuse unary");
        }
        check_true(seen_threads.size() >= 1 && seen_threads.size() <= 2,
                   "2000 sequential unary calls reused <= 2 worker threads");

        // 2. Elastic burst: 8 simultaneous blocking Bidi streams (> worker_threads=2) must NOT starve unary calls.
        std::vector<synurang::IpcCall> streams;
        streams.reserve(8);
        for (int i = 0; i < 8; ++i) {
            auto sc = client.open(kPrefix + "Bidi", true, true);
            sc.send(encode_value(100 + i));
            check_eq(decode_value(*sc.receive()), 100 + i, "elastic bidi active");
            streams.push_back(std::move(sc));
        }

        std::vector<std::future<ModuleBytes>> futs;
        futs.reserve(32);
        for (std::int32_t i = 0; i < 32; ++i) {
            futs.push_back(client.unary_async(kPrefix + "Unary", encode_value(500 + i)));
        }
        for (std::int32_t i = 0; i < 32; ++i) {
            check_eq(decode_value(futs[static_cast<std::size_t>(i)].get()), 500 + i,
                     "unary not starved by blocking streams");
        }

        for (int i = 0; i < 8; ++i) {
            streams[static_cast<std::size_t>(i)].send(encode_value(200 + i));
            check_eq(decode_value(*streams[static_cast<std::size_t>(i)].receive()), 200 + i, "elastic bidi echo2");
            streams[static_cast<std::size_t>(i)].half_close();
            check_true(!streams[static_cast<std::size_t>(i)].receive().has_value(), "elastic bidi eof");
        }

        // 3. Large payloads (> 64 KiB progressive reader + vectored/batched writes).
        {
            ModuleBytes big(300u * 1024u);
            for (std::size_t i = 0; i < big.size(); ++i) {
                big[i] = static_cast<std::uint8_t>((i * 31u + 7u) & 0xFFu);
            }
            const auto resp = client.unary(kPrefix + "Unary", big);
            check_true(resp == big, "300 KiB unary round-trip");

            std::vector<std::future<ModuleBytes>> batch_futs;
            batch_futs.reserve(16);
            for (int i = 0; i < 16; ++i) {
                ModuleBytes chunk(48u * 1024u, static_cast<std::uint8_t>(i + 1));
                batch_futs.push_back(client.unary_async(kPrefix + "Unary", std::move(chunk)));
            }
            for (int i = 0; i < 16; ++i) {
                const auto r = batch_futs[static_cast<std::size_t>(i)].get();
                check_eq(r.size(), static_cast<std::size_t>(48u * 1024u), "batched 48 KiB size");
                check_eq(r.front(), static_cast<std::uint8_t>(i + 1), "batched 48 KiB head");
                check_eq(r.back(), static_cast<std::uint8_t>(i + 1), "batched 48 KiB tail");
            }
        }

        // 4. Pipelined HELLO + OPEN + MESSAGE + HALF_CLOSE sent in a single TCP write.
        {
            auto raw = ipc::dial_endpoint(ep);
            const auto rdl = ipc::make_deadline(5s);
            ipc::OpenPayload op;
            op.request_stream = false;
            op.response_stream = false;
            op.has_shape = true;
            op.path = kPrefix + "Unary";
            const auto hello_f = ipc::encode_hello(0u, {});
            const auto open_f = ipc::encode_open(1u, op);
            const auto req_bytes = encode_value(4242);
            ModuleBytes pipelined;
            ipc::append_frame_parts(pipelined, 0u, ipc::kKindHello,
                                    hello_f.payload.data(), hello_f.payload.size(), ipc::kMaxHandshakePayload);
            ipc::append_frame_parts(pipelined, 1u, ipc::kKindOpen,
                                    open_f.payload.data(), open_f.payload.size(), ipc::kDefaultMaxFramePayload);
            ipc::append_frame_parts(pipelined, 1u, ipc::kKindMessage,
                                    req_bytes.data(), req_bytes.size(), ipc::kDefaultMaxFramePayload);
            ipc::append_frame_parts(pipelined, 1u, ipc::kKindHalfClose,
                                    nullptr, 0u, ipc::kDefaultMaxFramePayload);
            std::string werr;
            check_true(raw->write_all(pipelined.data(), pipelined.size(), rdl, &werr) == ipc::IoStatus::ok,
                       "pipelined write_all");
            ipc::BufferedFrameReader br;
            const auto ack = br.read_frame(*raw, ipc::kMaxHandshakePayload, rdl);
            check_eq(ack.kind, ipc::kKindHelloAck, "pipelined ack");
            const auto msg = br.read_frame(*raw, ipc::kDefaultMaxFramePayload, rdl);
            check_eq(msg.kind, ipc::kKindMessage, "pipelined msg");
            check_eq(decode_value(msg.payload), 4242, "pipelined value");
            const auto term = br.read_frame(*raw, ipc::kDefaultMaxFramePayload, rdl);
            check_eq(term.kind, ipc::kKindTerminal, "pipelined term");
            check_eq(ipc::decode_terminal(term.payload).code, static_cast<std::uint8_t>(0), "pipelined ok");
            raw->close();
        }

        client.close();
        srv.graceful_stop(2s);
    }
    std::cout << "C++ IPC worker pool reuse, elastic burst, large/pipelined hot-path passed\n";
}

static void test_peer_write_half_close_and_windows_sddl() {
#ifdef _WIN32
    {
        const std::wstring sddl = ipc::current_process_owner_sddl();
        check_true(sddl.rfind(L"O:S-", 0) == 0, "Win32 SDDL starts with explicit O:S-");
        check_true(sddl.find(L"D:P(D;;GA;;;NU)(A;;GA;;;S-") != std::wstring::npos,
                   "Win32 SDDL has protected DACL with NU deny and user SID");
        const std::wstring suffix = L")(A;;GA;;;SY)";
        check_true(sddl.size() >= suffix.size() &&
                       sddl.compare(sddl.size() - suffix.size(), suffix.size(), suffix) == 0,
                   "Win32 SDDL allows SYSTEM");
        check_true(sddl.find(L";;;OW)") == std::wstring::npos,
                   "Win32 SDDL must not use OW (OWNER RIGHTS)");
    }
#endif

    // Client triggers a large server stream, stops reading so outbound send buffer + queue saturate,
    // then performs write half-close (SHUT_WR / SD_SEND) while keeping socket open. Server with
    // max_connections=1 must exit serve_stream promptly, accept client 2, and finish graceful_stop().
    IpcServerOptions opts;
    opts.max_connections = 1;
    IpcServer srv(opts);
    srv.register_method(kPrefix + "Unary", false, false, [](IpcServerCall& call) {
        call.send(call.recv_one());
    });
    srv.register_method(kPrefix + "BigFlood", false, true, [](IpcServerCall& call) {
        (void)call.recv_one();
        const ModuleBytes chunk(32u * 1024u, 0xABu);
        for (int i = 0; i < 1000; ++i) {
            call.send(chunk);
        }
    });
    const std::string ep = srv.listen("tcp://127.0.0.1:0");
    srv.start();

    const std::string host_port = ep.substr(6);
    const auto colon = host_port.rfind(':');
    const std::string host = host_port.substr(0, colon);
    const std::string port = host_port.substr(colon + 1);

    auto write_all_raw = [](
#ifdef _WIN32
                             SOCKET s,
#else
                             int s,
#endif
                             const std::uint8_t* data, std::size_t n) {
        std::size_t off = 0;
        while (off < n) {
#ifdef _WIN32
            const int w = ::send(s, reinterpret_cast<const char*>(data + off),
                                 static_cast<int>(n - off), 0);
#else
            const ssize_t w = ::send(s, data + off, n - off, 0);
#endif
            check_true(w > 0, "raw socket write");
            off += static_cast<std::size_t>(w);
        }
    };
    auto read_exact_raw = [](
#ifdef _WIN32
                              SOCKET s,
#else
                              int s,
#endif
                              std::uint8_t* dst, std::size_t n) {
        std::size_t off = 0;
        while (off < n) {
#ifdef _WIN32
            const int r = ::recv(s, reinterpret_cast<char*>(dst + off),
                                 static_cast<int>(n - off), 0);
#else
            const ssize_t r = ::recv(s, dst + off, n - off, 0);
#endif
            check_true(r > 0, "raw socket read");
            off += static_cast<std::size_t>(r);
        }
    };

    addrinfo hints{};
    hints.ai_family = AF_INET;
    hints.ai_socktype = SOCK_STREAM;
    addrinfo* res = nullptr;
    check_true(::getaddrinfo(host.c_str(), port.c_str(), &hints, &res) == 0 && res != nullptr,
               "getaddrinfo for raw half-close client");
#ifdef _WIN32
    SOCKET raw_sock = ::socket(res->ai_family, res->ai_socktype, res->ai_protocol);
    check_true(raw_sock != INVALID_SOCKET, "raw socket");
    check_true(::connect(raw_sock, res->ai_addr, static_cast<int>(res->ai_addrlen)) == 0, "raw connect");
#else
    int raw_sock = ::socket(res->ai_family, res->ai_socktype, res->ai_protocol);
    check_true(raw_sock >= 0, "raw socket");
    check_true(::connect(raw_sock, res->ai_addr, res->ai_addrlen) == 0, "raw connect");
#endif
    ::freeaddrinfo(res);

    const auto hello_bytes = ipc::serialize_frame(ipc::encode_hello(0u, {}), ipc::kMaxHandshakePayload);
    write_all_raw(raw_sock, hello_bytes.data(), hello_bytes.size());
    std::uint8_t ack_hdr[9];
    read_exact_raw(raw_sock, ack_hdr, 9);
    const std::uint32_t ack_len =
        (static_cast<std::uint32_t>(ack_hdr[0]) << 24) |
        (static_cast<std::uint32_t>(ack_hdr[1]) << 16) |
        (static_cast<std::uint32_t>(ack_hdr[2]) << 8) |
        static_cast<std::uint32_t>(ack_hdr[3]);
    check_eq(ack_hdr[8], ipc::kKindHelloAck, "raw half-close HELLO_ACK");
    if (ack_len > 5) {
        ModuleBytes ack_body(ack_len - 5);
        read_exact_raw(raw_sock, ack_body.data(), ack_body.size());
    }

    ipc::OpenPayload op;
    op.request_stream = false;
    op.response_stream = true;
    op.has_shape = true;
    op.path = kPrefix + "BigFlood";
    ModuleBytes req_frames;
    const auto open_f = ipc::encode_open(1u, op);
    const auto req_msg = encode_value(1);
    ipc::append_frame_parts(req_frames, 1u, ipc::kKindOpen,
                            open_f.payload.data(), open_f.payload.size(), ipc::kDefaultMaxFramePayload);
    ipc::append_frame_parts(req_frames, 1u, ipc::kKindMessage,
                            req_msg.data(), req_msg.size(), ipc::kDefaultMaxFramePayload);
    ipc::append_frame_parts(req_frames, 1u, ipc::kKindHalfClose,
                            nullptr, 0u, ipc::kDefaultMaxFramePayload);
    write_all_raw(raw_sock, req_frames.data(), req_frames.size());

    // Wait without reading so send buffer & outbound queue saturate.
    std::this_thread::sleep_for(120ms);

    // Write half-close ONLY while keeping raw_sock open and unread.
#ifdef _WIN32
    check_true(::shutdown(raw_sock, SD_SEND) == 0, "SD_SEND half-close");
#else
    check_true(::shutdown(raw_sock, SHUT_WR) == 0, "SHUT_WR half-close");
#endif

    // Client 2 requires max_connections=1 slot to be freed promptly.
    const auto t0 = std::chrono::steady_clock::now();
    bool c2_ok = false;
    while (std::chrono::steady_clock::now() - t0 < 3s) {
        try {
            IpcClientOptions co;
            co.handshake_timeout = 1s;
            auto c2 = IpcClient::connect(ep, co);
            check_eq(decode_value(c2.unary(kPrefix + "Unary", encode_value(77))), 77,
                     "client 2 unary after peer write half-close");
            c2.close();
            c2_ok = true;
            break;
        } catch (...) {
            std::this_thread::sleep_for(20ms);
        }
    }
    check_true(c2_ok, "second client succeeded after peer write half-close with max_connections=1");

    const auto stop_t0 = std::chrono::steady_clock::now();
    srv.graceful_stop(3s);
    check_true(std::chrono::steady_clock::now() - stop_t0 < 2500ms,
               "graceful_stop completed promptly without hanging");

#ifdef _WIN32
    ::closesocket(raw_sock);
#else
    ::close(raw_sock);
#endif
    std::cout << "C++ IPC peer write half-close & Win32 SDDL checks passed\n";
}

int main(int argc, char** argv) {
    try {
        if (argc >= 2 && std::string(argv[1]) == "--child") {
            IpcServer srv;
            register_test_service(srv);
            srv.serve_child();
            return 0;
        }
        if (argc >= 2 && std::string(argv[1]) == "--exit-now") {
            return 0;
        }
        test_wire_helpers();
        test_handshake_and_limits();
        test_unix_and_tcp_and_goaway();
        test_raii_drop_without_close_and_moved_from();
        test_oversized_server_frames_and_code_clamping();
        test_limits_extreme_timeout_and_slowloris_stop();
        test_worker_pool_and_hot_path();
        test_peer_write_half_close_and_windows_sddl();
#ifndef _WIN32
        test_unix_active_socket_and_inode_guard();
#endif
        test_mount_module_mock_and_cancellation_token();
        test_spawn_and_early_exit(argv[0]);
#ifdef SYNURANG_TEST_MODULE_BRIDGE
        test_module_bridge();
#endif
        std::cout << "ALL C++ IPC TESTS PASSED\n";
        return 0;
    } catch (const std::exception& ex) {
        std::cerr << "C++ IPC test failed: " << ex.what() << '\n';
        return 1;
    }
}
