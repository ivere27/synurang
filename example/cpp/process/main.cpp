// C++ Process Child - zero-gRPC SIPC v1 server over include/synurang/ipc_host.hpp
#include <csignal>
#include <iostream>
#include <string>

#include "synurang/ipc_host.hpp"
#include "example.pb.h"
#include "../service/greeter_service.h"

using example::v1::HelloRequest;
using example::v1::HelloResponse;
using synurang::IpcServer;
using synurang::IpcServerCall;
using synurang::ModuleBytes;
using synurang::ModuleError;

namespace {

template <typename T>
T parse_proto(const ModuleBytes& bytes) {
    T msg;
    if (!msg.ParseFromArray(bytes.data(), static_cast<int>(bytes.size()))) {
        throw ModuleError(3, "Failed to parse protobuf message");
    }
    return msg;
}

template <typename T>
ModuleBytes serialize_proto(const T& msg) {
    const std::string out = msg.SerializeAsString();
    return ModuleBytes(out.begin(), out.end());
}

struct IpcStreamAdapter {
    IpcServerCall& call;

    bool Read(HelloRequest* req) {
        auto item = call.recv();
        if (!item) return false;
        *req = parse_proto<HelloRequest>(*item);
        return true;
    }

    bool Write(const HelloResponse& resp) {
        if (call.is_cancelled()) return false;
        call.send(serialize_proto(resp));
        return true;
    }
};

}  // namespace

int main() {
#ifndef _WIN32
    std::signal(SIGPIPE, SIG_IGN);
#endif

    GreeterServiceLogic<HelloRequest, HelloResponse, void> logic{"cpp-process"};
    IpcServer server;

    server.register_method(
        "/example.v1.GoGreeterService/Bar", false, false,
        [&logic](IpcServerCall& call) {
            const auto req = parse_proto<HelloRequest>(call.recv_one());
            call.send(serialize_proto(logic.Bar(req)));
        });

    server.register_method(
        "/example.v1.GoGreeterService/BarServerStream", false, true,
        [&logic](IpcServerCall& call) {
            const auto req = parse_proto<HelloRequest>(call.recv_one());
            IpcStreamAdapter adapter{call};
            logic.BarServerStream(req, &adapter);
        });

    server.register_method(
        "/example.v1.GoGreeterService/BarClientStream", true, false,
        [&logic](IpcServerCall& call) {
            IpcStreamAdapter adapter{call};
            call.send(serialize_proto(logic.BarClientStream(&adapter)));
        });

    server.register_method(
        "/example.v1.GoGreeterService/BarBidiStream", true, true,
        [&logic](IpcServerCall& call) {
            IpcStreamAdapter adapter{call};
            logic.BarBidiStream(&adapter);
        });

    std::cerr << "C++ process child: serving SIPC v1 over SYNURANG_IPC..." << std::endl;
    try {
        server.serve_child();
    } catch (const std::exception& e) {
        std::cerr << "serve_child failed: " << e.what() << std::endl;
        return 1;
    }
    return 0;
}
