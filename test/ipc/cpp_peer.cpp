#include "synurang/ipc_host.hpp"

#include <atomic>
#include <chrono>
#include <csignal>
#include <future>
#include <iostream>
#include <stdexcept>
#include <string>
#include <thread>
#include <vector>

using namespace std::chrono_literals;
using synurang::IpcClient;
using synurang::IpcServer;
using synurang::IpcServerCall;
using synurang::ModuleBytes;
using synurang::ModuleCallOptions;
using synurang::ModuleCancellationToken;
using synurang::ModuleError;
using synurang::ModuleRequestClosedError;
namespace ipc = synurang::ipc_detail;

static const std::string kPrefix = "/synurang.test.Calls/";
static std::atomic<IpcServer*> g_server{nullptr};
static std::atomic_bool g_stop_requested{false};

static void handle_signal(int) {
    g_stop_requested.store(true, std::memory_order_release);
}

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

static void fail(const std::string& msg) {
    throw std::runtime_error(msg);
}

static void register_service(IpcServer& server) {
    server.register_method(kPrefix + "Unary", false, false, [](IpcServerCall& call) {
        if (auto tag = call.metadata_value("x-client-tag")) {
            call.set_trailer("x-server-echo", *tag);
        }
        if (auto bin = call.metadata_value("x-bin-tag-bin")) {
            call.set_trailer("x-bin-echo-bin", *bin);
        }
        const auto req = call.recv_one();
        if (decode_value(req) == -1) {
            call.send(req);
            throw ModuleError(7, "Error after response",
                              ipc::encode_core_error(7, "Error after response", 42));
        }
        call.send(req);
    });

    server.register_method(kPrefix + "Server", false, true, [](IpcServerCall& call) {
        const auto count = decode_value(call.recv_one());
        for (std::int32_t i = 0; i < count; ++i) {
            if (call.is_cancelled()) return;
            call.send(encode_value(i));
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
        const auto ms = decode_value(call.recv_one());
        if (ms > 0) {
            if (call.wait_cancelled(std::chrono::milliseconds(ms))) {
                throw ModuleError(1, "Cancelled");
            }
            call.send(encode_value(ms));
            return;
        }
        call.wait_cancelled();
        throw ModuleError(1, "Cancelled");
    });

    server.register_method(kPrefix + "Fail", false, false, [](IpcServerCall& call) {
        (void)call.recv_one();
        throw ModuleError(7, "Permission denied by provider",
                          ipc::encode_core_error(7, "Permission denied by provider", 42));
    });

    server.register_method(kPrefix + "ErrorAfterResponse", false, false, [](IpcServerCall& call) {
        const auto req = call.recv_one();
        call.send(req);
        throw ModuleError(7, "Error after response",
                          ipc::encode_core_error(7, "Error after response", 42));
    });
}

static void run_client_suite(const IpcClient& client) {
    if (decode_value(client.unary(kPrefix + "Unary", encode_value(0))) != 0) fail("unary(0)");
    if (decode_value(client.unary(kPrefix + "Unary", encode_value(42))) != 42) fail("unary(42)");

    // Metadata + binary -bin metadata -> trailer echo
    {
        const ModuleBytes bin_tag{0x00u, 0xFFu, 0xFEu, 0x01u};
        ModuleCallOptions opts;
        opts.metadata.emplace_back("x-client-tag", ModuleBytes{'c', 'p', 'p'});
        opts.metadata.emplace_back("x-bin-tag-bin", bin_tag);
        auto c = client.open(kPrefix + "Unary", false, false, opts);
        c.send(encode_value(7));
        c.half_close();
        if (decode_value(*c.receive()) != 7) fail("md unary resp");
        if (c.receive().has_value()) fail("md unary eof");
        auto echo = ipc::find_metadata_value(c.trailers(), "x-server-echo");
        if (!echo || *echo != ModuleBytes{'c', 'p', 'p'}) fail("x-server-echo mismatch");
        auto bin_echo = ipc::find_metadata_value(c.trailers(), "x-bin-echo-bin");
        if (!bin_echo || *bin_echo != bin_tag) fail("x-bin-echo-bin mismatch");
    }

    // Server stream
    {
        auto s = client.open(kPrefix + "Server", false, true);
        s.send(encode_value(12));
        s.half_close();
        for (std::int32_t i = 0; i < 12; ++i) {
            auto v = s.receive();
            if (!v || decode_value(*v) != i) fail("server stream mismatch");
        }
        if (s.receive().has_value()) fail("server stream expected EOF");
    }

    // Client stream + early completion with stalled sender
    {
        auto cs = client.open(kPrefix + "Client", true, false);
        for (std::int32_t i = 0; i < 10; ++i) cs.send(encode_value(i));
        cs.half_close();
        auto sum = cs.receive();
        if (!sum || decode_value(*sum) != 45) fail("client sum mismatch");
        if (cs.receive().has_value()) fail("client sum EOF");
    }
    {
        auto cs = client.open(kPrefix + "Client", true, false);
        auto stalled = std::async(std::launch::async, [cs] {
            cs.send(encode_value(-2));
            for (int i = 0; i < 80; ++i) {
                std::this_thread::sleep_for(25ms);
                try {
                    cs.send(encode_value(i));
                } catch (const ModuleRequestClosedError&) {
                    return true;
                }
            }
            return false;
        });
        auto early = cs.receive();
        if (!early || decode_value(*early) != 42) fail("early client resp");
        if (cs.receive().has_value()) fail("early client EOF");
        if (!stalled.get()) fail("stalled sender did not observe request closure");
    }

    // Bidi
    {
        auto bidi = client.open(kPrefix + "Bidi", true, true);
        for (std::int32_t i = 0; i < 8; ++i) {
            bidi.send(encode_value(i));
            auto got = bidi.receive();
            if (!got || decode_value(*got) != i) fail("bidi mismatch");
        }
        bidi.half_close();
        if (bidi.receive().has_value()) fail("bidi EOF");
    }

    // 16 concurrent unaries
    std::vector<std::future<ModuleBytes>> futs;
    for (std::int32_t i = 0; i < 16; ++i) {
        futs.push_back(client.unary_async(kPrefix + "Unary", encode_value(i)));
    }
    for (std::int32_t i = 0; i < 16; ++i) {
        if (decode_value(futs[static_cast<std::size_t>(i)].get()) != i) fail("concurrent mismatch");
    }

    // Errors
    auto expect_code = [](std::int32_t code, const std::function<void()>& fn, const char* name, bool need_details = false) {
        try {
            fn();
        } catch (const ModuleError& err) {
            if (err.code() != code) fail(std::string(name) + " got code " + std::to_string(err.code()));
            if (need_details && err.details().empty()) fail(std::string(name) + " missing details");
            return;
        }
        fail(std::string(name) + " expected error");
    };
    expect_code(7, [&] { (void)client.unary(kPrefix + "Fail", {}); }, "Fail", true);
    expect_code(7, [&] { (void)client.unary(kPrefix + "Unary", encode_value(-1)); }, "Unary(-1)");
    expect_code(7, [&] { (void)client.unary(kPrefix + "ErrorAfterResponse", encode_value(5)); }, "ErrorAfterResponse");
    expect_code(12, [&] { (void)client.unary("/unknown.Svc/X", {}); }, "unknown method");
    {
        ModuleCallOptions opts;
        opts.timeout = 40ms;
        expect_code(4, [&] { (void)client.unary(kPrefix + "Wait", {}, opts); }, "timeout");
    }
    {
        ModuleCallOptions opts;
        opts.cancelled = std::make_shared<ModuleCancellationToken>();
        auto fut = client.unary_async(kPrefix + "Wait", {}, opts);
        std::this_thread::sleep_for(25ms);
        opts.cancelled->cancel();
        expect_code(1, [&] { (void)fut.get(); }, "cancel");
    }
}

int main(int argc, char** argv) {
    if (argc < 2) {
        std::cerr << "Usage: cpp_peer --listen <ep> | --child | --connect <ep> | --spawn <exe> [args...]\n";
        return 2;
    }
    try {
        const std::string mode = argv[1];
        if (mode == "--listen") {
            if (argc < 3) return 2;
            IpcServer srv;
            register_service(srv);
            const std::string ep = srv.listen(argv[2]);
            g_server.store(&srv);
            std::signal(SIGTERM, handle_signal);
            std::signal(SIGINT, handle_signal);
            std::atomic_bool done{false};
            std::thread watcher([&] {
                while (!done.load()) {
                    if (g_stop_requested.load()) {
                        srv.graceful_stop(3s);
                        return;
                    }
                    std::this_thread::sleep_for(20ms);
                }
            });
            std::cout << "READY:" << ep << std::endl;
            srv.serve();
            done.store(true);
            watcher.join();
            g_server.store(nullptr);
            return 0;
        }
        if (mode == "--child") {
            IpcServer srv;
            register_service(srv);
            srv.serve_child();
            return 0;
        }
        if (mode == "--connect") {
            if (argc < 3) return 2;
            auto client = IpcClient::connect(argv[2]);
            run_client_suite(client);
            client.close();
            return 0;
        }
        if (mode == "--spawn") {
            if (argc < 3) return 2;
            std::vector<std::string> args;
            for (int i = 3; i < argc; ++i) args.emplace_back(argv[i]);
            auto proc = IpcClient::spawn(argv[2], args);
            run_client_suite(proc.client());
            proc.close();
            return 0;
        }
        return 2;
    } catch (const std::exception& ex) {
        std::cerr << "cpp_peer error: " << ex.what() << '\n';
        return 1;
    }
}
