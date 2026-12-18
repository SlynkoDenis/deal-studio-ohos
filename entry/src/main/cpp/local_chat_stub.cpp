// Host/stub implementation when libdealer is built without llama.cpp (host addon or no llama.cpp).
#include "local_chat.h"

#include <cstring>
#include <string>

struct LocalRuntime::Impl {};

LocalRuntime::LocalRuntime(LocalModelSpec) : impl_(new Impl()) {}
LocalRuntime::~LocalRuntime() = default;

std::string LocalRuntime::RunDirect(const std::string &, const std::function<void(const std::string &)> &,
    const std::function<bool()> &)
{
    return "{\"text\":\"\",\"content\":\"\",\"finish\":\"error\",\"error\":\"this build has no llama.cpp\",\"inputTokens\":0,"
           "\"cachedTokens\":0,\"outputTokens\":0,\"prefillMs\":0,\"decodeMs\":0,\"toolCalls\":[]}";
}

dealer_status LocalRuntime::Stream(dealer_instance *instance, const dealer_chat_request *, dealer_cancel *,
    dealer_chat_event_visitor, uint8_t **error)
{
    if (instance != nullptr && error != nullptr) {
        uint8_t *buf = nullptr;
        const char *msg = "this build has no llama.cpp";
        if (instance->vtable->allocate(instance, std::strlen(msg) + 1, &buf) == DEALER_API_OK && buf != nullptr) {
            std::memcpy(buf, msg, std::strlen(msg) + 1);
            *error = buf;
        }
    }
    return DEALER_API_ERROR;
}

void LocalRuntime::Unload() {}
