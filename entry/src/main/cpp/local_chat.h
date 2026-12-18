// The on-device llama model served by Dealer's custom stream API and the direct local runner used by the
// codewriter / legacy cloud engine. Qwen templates and reply parsing are native so no ArkTS runs on Dealer's
// worker thread.
#pragma once

#include <cstdint>
#include <functional>
#include <memory>
#include <string>
#include <utility>
#include <vector>

#include "dealer_api.h"

struct LocalModelSpec {
    std::string model_path;
    int n_ctx = 16384;
    int n_threads = 6;
    std::string template_name = "qwen3.5";
    std::vector<std::pair<std::string, std::string>> adapters;
};

class LocalRuntime {
public:
    explicit LocalRuntime(LocalModelSpec spec);
    ~LocalRuntime();

    LocalRuntime(const LocalRuntime &) = delete;
    LocalRuntime &operator=(const LocalRuntime &) = delete;

    // Direct runner: request_json carries messages/tools/options; result is JSON.
    std::string RunDirect(const std::string &request_json,
        const std::function<void(const std::string &)> &on_piece,
        const std::function<bool()> &cancelled);

    // Dealer custom stream API callback implementation.
    dealer_status Stream(dealer_instance *instance, const dealer_chat_request *request,
        dealer_cancel *cancel, dealer_chat_event_visitor visit, uint8_t **error);

    // Unloads under the runtime gate; call from a worker thread, never the UI thread.
    void Unload();

private:
    struct Impl;
    std::unique_ptr<Impl> impl_;
};
