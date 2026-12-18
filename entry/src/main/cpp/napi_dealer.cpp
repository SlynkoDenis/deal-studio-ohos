// The dealer agent harness (github.com/arkts-dev/dealer, crates/dealer-ffi) behind NAPI, for DealerBridge.ets.
// Calls that block on a model run on their own thread here; HTTP and tools are done by ArkTS on the JS thread:
// dealer's transport hands each request to onSend, answered by dealerHead / dealerChunk / dealerFinish, and a tool
// call goes to the tool callback, answered by dealerToolFinish. Every exported function runs on the JS thread and
// throws an Error whose code is dealer's status (dealer_api.h); promises reject with the same kind of Error.

#include <napi/native_api.h>
#include <hilog/log.h>

#include <fcntl.h>
#include <pthread.h>
#include <sys/stat.h>
#include <unistd.h>

#include <atomic>
#include <cerrno>
#include <cstdint>
#include <cstring>
#include <deque>
#include <functional>
#include <map>
#include <memory>
#include <mutex>
#include <optional>
#include <set>
#include <string>
#include <utility>
#include <vector>

#include "dealer_api.h"
#include "local_chat.h"
#ifdef VERA_LOCAL_JEV
#include "local_jev.h"
#include <nlohmann/json.hpp>
#endif

static_assert(DEALER_API_VERSION_MAJOR == 1, "The bridge requires Dealer ABI 1.x");

#undef LOG_DOMAIN
#undef LOG_TAG
#define LOG_DOMAIN 0x0000
#define LOG_TAG "VERA-DEALER"

namespace {

// --- Text and JS values -----------------------------------------------------------------------

dealer_str Str(const std::string &text)
{
    return dealer_str{reinterpret_cast<const uint8_t *>(text.data()), text.size()};
}

std::string Copy(dealer_str text)
{
    return text.len == 0 ? std::string() : std::string(reinterpret_cast<const char *>(text.ptr), text.len);
}

std::string TakeError(dealer_instance *instance, uint8_t *error)
{
    if (error == nullptr) {
        return "dealer failed";
    }
    std::string message(reinterpret_cast<const char *>(error));
    instance->vtable->deallocate(instance, error);
    return message;
}

template <size_t N> void Args(napi_env env, napi_callback_info info, napi_value (&argv)[N])
{
    size_t argc = N;
    napi_get_cb_info(env, info, &argc, argv, nullptr, nullptr);
}

std::string StringOf(napi_env env, napi_value value)
{
    size_t length = 0;
    if (value == nullptr || napi_get_value_string_utf8(env, value, nullptr, 0, &length) != napi_ok) {
        return "";
    }
    std::string text(length + 1, '\0');
    napi_get_value_string_utf8(env, value, text.data(), text.size(), &length);
    text.resize(length);
    return text;
}

int64_t IntOf(napi_env env, napi_value value)
{
    int64_t number = 0;
    napi_get_value_int64(env, value, &number);
    return number;
}

bool BoolOf(napi_env env, napi_value value)
{
    bool flag = false;
    napi_get_value_bool(env, value, &flag);
    return flag;
}

napi_value Prop(napi_env env, napi_value object, const char *name)
{
    napi_value value = nullptr;
    napi_get_named_property(env, object, name, &value);
    return value;
}

std::vector<napi_value> ItemsOf(napi_env env, napi_value array)
{
    std::vector<napi_value> items;
    uint32_t length = 0;
    if (array == nullptr || napi_get_array_length(env, array, &length) != napi_ok) {
        return items;
    }
    items.reserve(length);
    for (uint32_t i = 0; i < length; i++) {
        napi_value item = nullptr;
        napi_get_element(env, array, i, &item);
        items.push_back(item);
    }
    return items;
}

std::vector<std::string> StringsOf(napi_env env, napi_value array)
{
    std::vector<std::string> strings;
    for (napi_value item : ItemsOf(env, array)) {
        strings.push_back(StringOf(env, item));
    }
    return strings;
}

napi_value String(napi_env env, const std::string &text)
{
    napi_value value = nullptr;
    napi_create_string_utf8(env, text.c_str(), text.size(), &value);
    return value;
}

napi_value String(napi_env env, dealer_str text)
{
    napi_value value = nullptr;
    const char *data = text.len == 0 ? "" : reinterpret_cast<const char *>(text.ptr);
    napi_create_string_utf8(env, data, text.len, &value);
    return value;
}

napi_value Bool(napi_env env, bool flag)
{
    napi_value value = nullptr;
    napi_get_boolean(env, flag, &value);
    return value;
}

napi_value Int(napi_env env, int64_t number)
{
    napi_value value = nullptr;
    napi_create_int64(env, number, &value);
    return value;
}

napi_value Double(napi_env env, double number)
{
    napi_value value = nullptr;
    napi_create_double(env, number, &value);
    return value;
}

napi_value Object(napi_env env, std::initializer_list<std::pair<const char *, napi_value>> fields)
{
    napi_value object = nullptr;
    napi_create_object(env, &object);
    for (const auto &field : fields) {
        napi_set_named_property(env, object, field.first, field.second);
    }
    return object;
}

napi_value Array(napi_env env, const std::vector<napi_value> &items)
{
    napi_value array = nullptr;
    napi_create_array_with_length(env, items.size(), &array);
    for (size_t i = 0; i < items.size(); i++) {
        napi_set_element(env, array, i, items[i]);
    }
    return array;
}

std::vector<napi_value> KeysOf(napi_env env, napi_value object)
{
    napi_valuetype type = napi_undefined;
    if (object == nullptr || napi_typeof(env, object, &type) != napi_ok || type != napi_object) {
        return {};
    }
    napi_value keys = nullptr;
    auto filter = static_cast<napi_key_filter>(napi_key_enumerable | napi_key_skip_symbols);
    napi_get_all_property_names(env, object, napi_key_own_only, filter, napi_key_numbers_to_strings, &keys);
    return ItemsOf(env, keys);
}

napi_value At(napi_env env, napi_value object, napi_value key)
{
    napi_value value = nullptr;
    napi_get_property(env, object, key, &value);
    return value;
}

void Define(napi_env env, napi_value object, dealer_str key, napi_value value)
{
    // Data keys, including names such as __proto__ or names with embedded NULs.
    auto attributes = static_cast<napi_property_attributes>(napi_writable | napi_enumerable | napi_configurable);
    napi_property_descriptor property{nullptr, String(env, key), nullptr, nullptr, nullptr, value, attributes, nullptr};
    napi_define_properties(env, object, 1, &property);
}

/** A failed call: dealer's status and message. */
struct Failure {
    int32_t status = DEALER_API_OK;
    std::string message;
};

napi_value ErrorOf(napi_env env, const Failure &failure)
{
    napi_value error = nullptr;
    napi_create_error(env, String(env, std::to_string(failure.status)), String(env, failure.message), &error);
    return error;
}

napi_value Throw(napi_env env, const Failure &failure)
{
    napi_throw(env, ErrorOf(env, failure));
    return nullptr;
}

void ClearException(napi_env env)
{
    napi_value ignored = nullptr;
    napi_get_and_clear_last_exception(env, &ignored);
}

// --- The one instance this process runs -------------------------------------------------------

/** A session and the callback its events go to; freed when the map and any step of it let it go. */
struct Session {
    dealer_session *handle = nullptr;
    std::string id;
    napi_ref onEvent = nullptr;
    bool stepping = false;  // JS thread only.

    Session() = default;
    Session(const Session &) = delete;
    Session &operator=(const Session &) = delete;
    ~Session();
};

struct Tool {
    napi_ref callback = nullptr;
    std::string name;
};

struct Module {
    std::mutex mutex;
    dealer_instance *instance = nullptr;
    /** Everything other threads tell JS goes through it, in order. */
    napi_threadsafe_function js = nullptr;
    napi_ref onSend = nullptr;
    int64_t next = 1;
    int storeFd = -1;
    std::map<int64_t, dealer_http_response> exchanges;
    std::map<int64_t, std::pair<int64_t, dealer_tool_completion>> runs;
    std::map<int64_t, dealer_cancel *> cancels;
    std::map<int64_t, std::shared_ptr<Session>> sessions;
    std::set<std::string> openSessions;
    std::vector<std::unique_ptr<Tool>> tools;
    /** Loaded llama runtimes by provider/model and the direct codewriter runner. */
    std::map<std::string, std::shared_ptr<LocalRuntime>> locals;
    std::shared_ptr<LocalRuntime> direct;
    std::string directKey;
};

Module &TheModule()
{
    // Never freed: the instance and its threads live as long as the process.
    static auto *module = new Module();  // NOLINT(cppcoreguidelines-owning-memory)
    return *module;
}

napi_value Done(napi_env env, dealer_status status, uint8_t *error)
{
    return status == DEALER_API_OK ? nullptr : Throw(env, Failure{status, TakeError(TheModule().instance, error)});
}

bool Ready(napi_env env)
{
    if (TheModule().instance != nullptr) {
        return true;
    }
    Throw(env, Failure{DEALER_API_INVALID_STATE, "Dealer is not initialized"});
    return false;
}

void SetDealerError(dealer_instance *instance, uint8_t **error, const std::string &message)
{
    if (error == nullptr) {
        return;
    }
    *error = nullptr;
    uint8_t *buf = nullptr;
    if (instance != nullptr && instance->vtable->allocate(instance, message.size() + 1, &buf) == DEALER_API_OK && buf != nullptr) {
        std::memcpy(buf, message.c_str(), message.size() + 1);
        *error = buf;
    }
}

LocalModelSpec LocalSpecOf(napi_env env, napi_value given)
{
    LocalModelSpec spec;
    spec.model_path = StringOf(env, Prop(env, given, "modelPath"));
    spec.n_ctx = static_cast<int>(IntOf(env, Prop(env, given, "nCtx")));
    if (spec.n_ctx <= 0) {
        spec.n_ctx = 16384;
    }
    spec.n_threads = static_cast<int>(IntOf(env, Prop(env, given, "nThreads")));
    if (spec.n_threads <= 0) {
        spec.n_threads = 6;
    }
    spec.template_name = StringOf(env, Prop(env, given, "template"));
    if (spec.template_name.empty()) {
        spec.template_name = "qwen3.5";
    }
    for (napi_value item : ItemsOf(env, Prop(env, given, "adapters"))) {
        std::string name = StringOf(env, Prop(env, item, "name"));
        std::string path = StringOf(env, Prop(env, item, "path"));
        if (!name.empty() && !path.empty()) {
            spec.adapters.emplace_back(name, path);
        }
    }
    return spec;
}

std::string LocalSpecKey(const LocalModelSpec &spec)
{
    std::string key = spec.model_path + "|" + std::to_string(spec.n_ctx) + "|" + std::to_string(spec.n_threads) + "|" + spec.template_name;
    for (const auto &a : spec.adapters) {
        key += "|" + a.first + "=" + a.second;
    }
    return key;
}

napi_value JsonOf(napi_env env, const std::string &text)
{
    if (text.empty()) {
        napi_value empty = nullptr;
        napi_create_object(env, &empty);
        return empty;
    }
    napi_value global = nullptr, json = nullptr, parse = nullptr, input = nullptr, out = nullptr;
    napi_get_global(env, &global);
    napi_get_named_property(env, global, "JSON", &json);
    napi_get_named_property(env, json, "parse", &parse);
    napi_create_string_utf8(env, text.c_str(), text.size(), &input);
    if (napi_call_function(env, json, parse, 1, &input, &out) != napi_ok) {
        ClearException(env);
        napi_create_object(env, &out);
    }
    return out;
}

std::shared_ptr<LocalRuntime> FindLocal(const std::string &provider, const std::string &model)
{
    Module &module = TheModule();
    std::lock_guard<std::mutex> lock(module.mutex);
    auto found = module.locals.find(provider + "\n" + model);
    return found == module.locals.end() ? nullptr : found->second;
}

dealer_status LocalStreamCallback(dealer_instance *instance, void * /*user*/, dealer_str provider, dealer_str model,
    const dealer_chat_request *request, dealer_cancel *cancel, dealer_chat_event_visitor visit, uint8_t **error)
{
    auto runtime = FindLocal(Copy(provider), Copy(model));
    if (!runtime) {
        SetDealerError(instance, error, "no local model runtime registered for " + Copy(provider) + "/" + Copy(model));
        return DEALER_API_NOT_FOUND;
    }
    return runtime->Stream(instance, request, cancel, visit, error);
}

dealer_status LocalJevDecision(dealer_instance *instance, void * /*user*/, dealer_str provider, dealer_str model,
    const dealer_decision_request *request, dealer_cancel *cancel, dealer_decision_response_visitor visit, void *user_data,
    uint8_t **error);



struct Post {
    std::function<void(napi_env)> run;
};

void CallJs(napi_env env, napi_value /*js*/, void * /*context*/, void *data)
{
    std::unique_ptr<Post> post(static_cast<Post *>(data));
    if (env == nullptr) {
        return;
    }
    napi_handle_scope scope = nullptr;
    napi_open_handle_scope(env, &scope);
    post->run(env);
    napi_close_handle_scope(env, scope);
}

bool PostJs(std::function<void(napi_env)> run)
{
    auto *post = new Post{std::move(run)};  // NOLINT(cppcoreguidelines-owning-memory): owned by CallJs
    if (napi_call_threadsafe_function(TheModule().js, post, napi_tsfn_nonblocking) != napi_ok) {
        delete post;  // NOLINT(cppcoreguidelines-owning-memory)
        return false;
    }
    return true;
}

napi_status CallRef(napi_env env, napi_ref callback, std::vector<napi_value> argv)
{
    napi_value fn = nullptr;
    napi_value undefined = nullptr;
    napi_get_reference_value(env, callback, &fn);
    napi_get_undefined(env, &undefined);
    return napi_call_function(env, undefined, fn, argv.size(), argv.data(), nullptr);
}

Session::~Session()
{
    Module &module = TheModule();
    if (handle != nullptr) {
        module.instance->vtable->session_free(module.instance, handle);
        std::lock_guard<std::mutex> lock(module.mutex);
        module.openSessions.erase(id);
    }
    if (onEvent != nullptr) {
        PostJs([callback = onEvent](napi_env env) { napi_delete_reference(env, callback); });
    }
}

template <typename T> T Find(std::map<int64_t, T> &map, int64_t id, bool remove = false)
{
    std::lock_guard<std::mutex> lock(TheModule().mutex);
    auto found = map.find(id);
    if (found == map.end()) {
        return T{};
    }
    T value = found->second;
    if (remove) {
        map.erase(found);
    }
    return value;
}

template <typename T> int64_t Keep(std::map<int64_t, T> &map, T value)
{
    std::lock_guard<std::mutex> lock(TheModule().mutex);
    int64_t id = TheModule().next++;
    map[id] = std::move(value);
    return id;
}

/**
 * Runs `body` on a detached thread with a 2 MB stack, as Rust gives its own threads:
 * dealer runs Rust code (JSON, schema checks) on it, and musl's default thread stack is far smaller.
 */
bool Spawn(std::function<void()> body)
{
    constexpr size_t kStack = 2 * 1024 * 1024;
    auto *task = new std::function<void()>(std::move(body));  // NOLINT(cppcoreguidelines-owning-memory)
    pthread_attr_t attr;
    pthread_attr_init(&attr);
    pthread_attr_setstacksize(&attr, kStack);
    pthread_attr_setdetachstate(&attr, PTHREAD_CREATE_DETACHED);
    pthread_t thread;
    int failed = pthread_create(&thread, &attr, [](void *data) -> void * {
        std::unique_ptr<std::function<void()>> task(static_cast<std::function<void()> *>(data));
        (*task)();
        return nullptr;
    }, task);
    pthread_attr_destroy(&attr);
    if (failed != 0) {
        delete task;  // NOLINT(cppcoreguidelines-owning-memory)
        return false;
    }
    return true;
}

// --- HTTP -------------------------------------------------------------------------------------

/** The call whose thread this is: dealer's transport runs on the thread of the call it serves. */
thread_local int64_t t_call = 0;

void FailSend(int64_t id)
{
    auto response = Find(TheModule().exchanges, id, true);
    if (response.finish != nullptr) {
        response.finish(response.context, 0, Str("The app could not take the request"));
    }
}

void Send(void * /*user*/, const dealer_http_request *request, dealer_http_response response)
{
    int64_t id = Keep(TheModule().exchanges, response);
    int64_t call = t_call;
    std::string url = Copy(request->url);
    std::string body = Copy(request->body_json);
    std::vector<std::pair<std::string, std::string>> headers;
    headers.reserve(request->headers.count);
    for (size_t i = 0; i < request->headers.count; i++) {
        headers.emplace_back(Copy(request->headers.items[i].name), Copy(request->headers.items[i].value));
    }
    bool posted = PostJs([id, call, url, body, headers](napi_env env) {
        napi_value header = Object(env, {});
        for (const auto &one : headers) {
            napi_set_named_property(env, header, one.first.c_str(), String(env, one.second));
        }
        napi_value sent = Object(env, {{"url", String(env, url)}, {"header", header}, {"body", String(env, body)}});
        if (CallRef(env, TheModule().onSend, {Int(env, id), Int(env, call), sent}) != napi_ok) {
            ClearException(env);
            FailSend(id);
        }
    });
    if (!posted) {
        FailSend(id);
    }
}

void OnText(dealer_instance *, void *, const dealer_session *, const dealer_session_text_event *event);
void OnReasoning(dealer_instance *, void *, const dealer_session *, const dealer_session_text_event *event);
void OnToolStarted(dealer_instance *, void *, const dealer_session *, const dealer_tool_started_event *event);
void OnStepCompleted(dealer_instance *, void *, const dealer_session *, const dealer_step_completed_event *event);

// dealerInit(path, onSend): one persistent JSONL store for the process.
napi_value Init(napi_env env, napi_callback_info info)
{
    napi_value argv[2] = {};
    Args(env, info, argv);
    Module &module = TheModule();
    if (module.instance != nullptr) {
        return nullptr;
    }
    std::string path = StringOf(env, argv[0]);
    while (path.size() > 1 && path.back() == '/') {
        path.pop_back();
    }
    napi_valuetype callback = napi_undefined;
    napi_typeof(env, argv[1], &callback);
    if (path.empty() || path.find('\0') != std::string::npos || callback != napi_function) {
        return Throw(env, Failure{DEALER_API_INVALID_ARGUMENT, "Expected a store path and onSend function"});
    }
    if (napi_create_reference(env, argv[1], 1, &module.onSend) != napi_ok) {
        return Throw(env, Failure{DEALER_API_INVALID_STATE, "Cannot retain onSend"});
    }
    auto fail = [&](const Failure &failure) {
        if (module.js != nullptr) {
            napi_release_threadsafe_function(module.js, napi_tsfn_abort);
            module.js = nullptr;
        }
        napi_delete_reference(env, module.onSend);
        module.onSend = nullptr;
        return Throw(env, failure);
    };
    if (napi_create_threadsafe_function(env, nullptr, nullptr, String(env, "dealer"), 0, 1, nullptr, nullptr, nullptr,
                                        CallJs, &module.js) != napi_ok) {
        return fail(Failure{DEALER_API_INVALID_STATE, "Cannot create Dealer event queue"});
    }
    dealer_transport transport{nullptr, Send, nullptr};
    const std::string chatApi = DEALER_API_CHAT_COMPLETIONS;
    const std::string decisionApi = DEALER_API_SYSTEM_ONE;
    const dealer_str apis[] = {Str(chatApi), Str(decisionApi)};
    dealer_configuration config{DEALER_STORE_JSONL, Str(path), &transport, nullptr, {apis, 2}};
    dealer_instance *instance = nullptr;
    dealer_status status = dealer_instance_create(DEALER_API_VERSION, &config, &instance);
    if (status != DEALER_API_OK) {
        return fail(Failure{status, "Cannot open Dealer JSONL store"});
    }
    if (!DEALER_API_VERSION_COMPATIBLE(instance->vtable->get_api_version(instance), DEALER_API_VERSION)) {
        instance->vtable->destroy(instance);
        return fail(Failure{DEALER_API_INVALID_STATE, "Dealer ABI version mismatch"});
    }
    uint8_t *error = nullptr;
    status = instance->vtable->register_stream_api(instance, Str("vera-local"), nullptr, LocalStreamCallback, nullptr, &error);
    if (status != DEALER_API_OK) {
        std::string message = TakeError(instance, error);
        instance->vtable->destroy(instance);
        return fail(Failure{status, message});
    }
    status = instance->vtable->register_decision_api(instance, Str("vera-local-jev"), nullptr, LocalJevDecision, nullptr, &error);
    if (status != DEALER_API_OK) {
        std::string message = TakeError(instance, error);
        instance->vtable->destroy(instance);
        return fail(Failure{status, message});
    }
    int fd = open(path.c_str(), O_RDONLY | O_DIRECTORY | O_CLOEXEC | O_NOFOLLOW);
    if (fd < 0) {
        instance->vtable->destroy(instance);
        return fail(Failure{DEALER_API_ERROR, std::strerror(errno)});
    }
    dealer_session_callbacks callbacks{};
    callbacks.size = sizeof(callbacks);
    callbacks.text_delta = OnText;
    callbacks.reasoning_delta = OnReasoning;
    callbacks.tool_started = OnToolStarted;
    callbacks.step_completed = OnStepCompleted;
    error = nullptr;
    status = instance->vtable->register_session_listener(instance, &callbacks, nullptr, nullptr, &error);
    if (status != DEALER_API_OK) {
        std::string message = TakeError(instance, error);
        close(fd);
        instance->vtable->destroy(instance);
        return fail(Failure{status, message});
    }
    module.storeFd = fd;
    module.instance = instance;
    OH_LOG_INFO(LOG_APP, "instance open, abi %{public}u", DEALER_API_VERSION);
    return nullptr;
}

// dealerHead(exchange, status, contentType): status 0 opens a stream before the final status is known.
napi_value Head(napi_env env, napi_callback_info info)
{
    napi_value argv[3] = {};
    Args(env, info, argv);
    auto response = Find(TheModule().exchanges, IntOf(env, argv[0]));
    int64_t status = IntOf(env, argv[1]);
    if (response.head == nullptr || status < 0 || status > 999 || (status != 0 && status < 100)) {
        return Throw(env, Failure{DEALER_API_INVALID_ARGUMENT, "Invalid exchange or HTTP status"});
    }
    response.head(response.context, static_cast<int32_t>(status), Str(StringOf(env, argv[2])));
    return nullptr;
}

// dealerChunk(exchange, ArrayBuffer)
napi_value Chunk(napi_env env, napi_callback_info info)
{
    napi_value argv[2] = {};
    Args(env, info, argv);
    auto response = Find(TheModule().exchanges, IntOf(env, argv[0]));
    void *data = nullptr;
    size_t length = 0;
    if (response.chunk == nullptr || napi_get_arraybuffer_info(env, argv[1], &data, &length) != napi_ok) {
        return Throw(env, Failure{DEALER_API_INVALID_ARGUMENT, "Invalid exchange or ArrayBuffer"});
    }
    response.chunk(response.context, {static_cast<const uint8_t *>(data), length});
    return nullptr;
}

// dealerFinish(exchange, status, failure): final HTTP status when a response came, else 0; failure '' when whole.
napi_value Finish(napi_env env, napi_callback_info info)
{
    napi_value argv[3] = {};
    Args(env, info, argv);
    auto response = Find(TheModule().exchanges, IntOf(env, argv[0]), true);
    if (response.finish != nullptr) {
        response.finish(response.context, static_cast<int32_t>(IntOf(env, argv[1])), Str(StringOf(env, argv[2])));
    }
    return nullptr;
}

// --- Providers, models and tools --------------------------------------------------------------

// dealerAddProvider({id, baseUrl, chatPath, decisionPath}); '' for an API the provider has not.
napi_value AddProvider(napi_env env, napi_callback_info info)
{
    napi_value argv[1] = {nullptr};
    Args(env, info, argv);
    if (!Ready(env)) {
        return nullptr;
    }
    std::string id = StringOf(env, Prop(env, argv[0], "id"));
    std::string base = StringOf(env, Prop(env, argv[0], "baseUrl"));
    std::string chat = StringOf(env, Prop(env, argv[0], "chatPath"));
    std::string decision = StringOf(env, Prop(env, argv[0], "decisionPath"));
    std::string customApi = StringOf(env, Prop(env, argv[0], "apiId"));
    const std::string chatApi = DEALER_API_CHAT_COMPLETIONS;
    const std::string decisionApi = DEALER_API_SYSTEM_ONE;
    std::vector<dealer_api_configuration> apis;
    if (!customApi.empty()) {
        apis.push_back({Str(customApi), Str("")});
    } else {
        if (!chat.empty()) {
            apis.push_back({Str(chatApi), Str(chat)});
        }
        if (!decision.empty()) {
            apis.push_back({Str(decisionApi), Str(decision)});
        }
    }
    dealer_provider provider{Str(id), Str(base), apis.data(), apis.size()};
    auto *instance = TheModule().instance;
    uint8_t *error = nullptr;
    dealer_status status = instance->vtable->register_provider(instance, &provider, &error);
    return Done(env, status, error);
}

// dealerAddModel({provider, id, key, decision}): a chat model, or one that decides.
napi_value AddModel(napi_env env, napi_callback_info info)
{
    napi_value argv[1] = {nullptr};
    Args(env, info, argv);
    if (!Ready(env)) {
        return nullptr;
    }
    std::string provider = StringOf(env, Prop(env, argv[0], "provider"));
    std::string id = StringOf(env, Prop(env, argv[0], "id"));
    std::string key = StringOf(env, Prop(env, argv[0], "key"));
    bool decision = BoolOf(env, Prop(env, argv[0], "decision"));
    uint32_t reasoning = static_cast<uint32_t>(IntOf(env, Prop(env, argv[0], "reasoningLevels")));
    std::string requestedApi = StringOf(env, Prop(env, argv[0], "apiId"));
    napi_value localGiven = Prop(env, argv[0], "local");
    napi_valuetype localType = napi_undefined;
    napi_typeof(env, localGiven, &localType);
    bool local = localType == napi_object;
    LocalModelSpec spec;
    if (local) {
        spec = LocalSpecOf(env, localGiven);
        if (requestedApi.empty()) {
            requestedApi = "vera-local";
        }
    }
    auto *instance = TheModule().instance;
    auto *api = instance->vtable;
    uint8_t *error = nullptr;
    dealer_status status;
    if (decision) {
        std::string apiId = requestedApi.empty() ? DEALER_API_SYSTEM_ONE : requestedApi;
        dealer_decision_model model{Str(id), Str(apiId)};
        status = api->register_decision_model(instance, Str(provider), &model, &error);
    } else {
        std::string apiId = requestedApi.empty() ? DEALER_API_CHAT_COMPLETIONS : requestedApi;
        dealer_chat_model model{Str(id), Str(apiId), DEALER_MODEL_CAPABILITY_TOOL_CALLS, reasoning, 0, 0};
        status = api->register_chat_model(instance, Str(provider), &model, &error);
        // A session switched to another provider can still carry DeepSeek reasoning history.
        if (status == DEALER_API_OK && !local) {
            status = api->register_builtin_dialect(instance, Str(provider), Str(id), DEALER_DIALECT_DEEPSEEK, &error);
        }
    }
    if (status == DEALER_API_OK && !key.empty()) {
        status = api->register_bearer_auth(instance, Str(key), Str(provider), Str(id), &error);
    }
    if (status == DEALER_API_OK && local) {
        auto runtime = std::make_shared<LocalRuntime>(spec);
        std::lock_guard<std::mutex> lock(TheModule().mutex);
        TheModule().locals[provider + "\n" + id] = runtime;
    }
    return Done(env, status, error);
}

void CompleteTool(dealer_tool_completion completion, bool isError, const std::string &text)
{
    if (completion.finish != nullptr) {
        dealer_content content{DEALER_CONTENT_TEXT, Str(text), {nullptr, 0}};
        completion.finish(completion.context, isError, {&content, 1});
    }
}

void Execute(dealer_instance *, void *user, dealer_str session, dealer_str arguments, dealer_tool_completion completion)
{
    int64_t id = Keep(TheModule().runs, std::make_pair(t_call, completion));
    auto *tool = static_cast<const Tool *>(user);
    std::string where = Copy(session);
    std::string args = Copy(arguments);
    bool posted = PostJs([tool, id, where, args](napi_env env) {
        if (Find(TheModule().runs, id).second.finish == nullptr) {
            return;
        }
        if (CallRef(env, tool->callback, {Int(env, id), String(env, where), String(env, tool->name), String(env, args)})
            != napi_ok) {
            ClearException(env);
            CompleteTool(Find(TheModule().runs, id, true).second, true, "The app could not take the tool call");
        }
    });
    if (!posted) {
        CompleteTool(Find(TheModule().runs, id, true).second, true, "The app could not take the tool call");
    }
}

// dealerAddTools([{name, description, inputSchema}], onExecute(run, session, name, arguments)).
napi_value AddTools(napi_env env, napi_callback_info info)
{
    napi_value argv[2] = {nullptr, nullptr};
    Args(env, info, argv);
    if (!Ready(env)) {
        return nullptr;
    }
    napi_valuetype callback = napi_undefined;
    napi_typeof(env, argv[1], &callback);
    if (callback != napi_function) {
        return Throw(env, Failure{DEALER_API_INVALID_ARGUMENT, "Expected a tool callback"});
    }
    auto *instance = TheModule().instance;
    for (napi_value given : ItemsOf(env, argv[0])) {
        auto tool = std::make_unique<Tool>();
        tool->name = StringOf(env, Prop(env, given, "name"));
        std::string description = StringOf(env, Prop(env, given, "description"));
        std::string schema = StringOf(env, Prop(env, given, "inputSchema"));
        if (napi_create_reference(env, argv[1], 1, &tool->callback) != napi_ok) {
            return Throw(env, Failure{DEALER_API_INVALID_STATE, "Cannot retain tool callback"});
        }
        dealer_tool_definition declared{Str(tool->name), Str(description), Str(schema)};
        dealer_tool definition{declared, tool.get(), Execute, nullptr};
        uint8_t *error = nullptr;
        dealer_status status = instance->vtable->register_tool(instance, &definition, &error);
        if (status != DEALER_API_OK) {
            napi_delete_reference(env, tool->callback);
            return Done(env, status, error);
        }
        TheModule().tools.push_back(std::move(tool));
    }
    return nullptr;
}

// dealerToolFinish(run, isError, text)
napi_value ToolFinish(napi_env env, napi_callback_info info)
{
    napi_value argv[3] = {nullptr, nullptr, nullptr};
    Args(env, info, argv);
    CompleteTool(Find(TheModule().runs, IntOf(env, argv[0]), true).second, BoolOf(env, argv[1]),
                 StringOf(env, argv[2]));
    return nullptr;
}

// --- Calls that wait for a model ----------------------------------------------------------------

struct Response {
    std::string text;
    std::string reasoning;
    std::string reason;
    dealer_usage usage{};
    std::vector<std::pair<std::string, std::string>> calls;
};

const char *ReasonName(int32_t reason)
{
    switch (reason) {
        case DEALER_FINISH_STOP: return "stop";
        case DEALER_FINISH_TOOL_CALLS: return "tool_calls";
        case DEALER_FINISH_LENGTH: return "length";
        case DEALER_FINISH_CONTENT_FILTER: return "content_filter";
        default: return "other";
    }
}

Response CopyResponse(const dealer_assistant_response_record &given)
{
    Response response;
    response.reason = ReasonName(given.finish_reason);
    response.usage = given.usage;
    for (size_t i = 0; i < given.block_count; i++) {
        const auto &block = given.blocks[i];
        if (block.kind == DEALER_ASSISTANT_BLOCK_CONTENT && block.data.content.kind == DEALER_CONTENT_TEXT) {
            response.text += Copy(block.data.content.data);
        } else if (block.kind == DEALER_ASSISTANT_BLOCK_REASONING) {
            response.reasoning += Copy(block.data.reasoning);
        } else if (block.kind == DEALER_ASSISTANT_BLOCK_TOOL_CALL) {
            const auto &call = block.data.tool_call;
            response.calls.emplace_back(Copy(call.name), Copy(call.arguments_json));
        }
    }
    return response;
}

napi_value UsageOf(napi_env env, const dealer_usage &usage)
{
    auto count = [&](uint32_t flag, uint64_t value) {
        return (usage.present & flag) ? Double(env, static_cast<double>(value)) : Int(env, -1);
    };
    return Object(env, {{"input", count(DEALER_USAGE_INPUT_TOKENS, usage.input_tokens)},
                        {"output", count(DEALER_USAGE_OUTPUT_TOKENS, usage.output_tokens)},
                        {"cacheRead", count(DEALER_USAGE_CACHE_READ_TOKENS, usage.cache_read_tokens)}});
}

napi_value ResponseOf(napi_env env, const Response &response, bool complete)
{
    std::vector<napi_value> calls;
    calls.reserve(response.calls.size());
    for (const auto &[name, arguments] : response.calls) {
        calls.push_back(Object(env, {{"name", String(env, name)}, {"arguments", String(env, arguments)}}));
    }
    return Object(env, {{"complete", Bool(env, complete)}, {"text", String(env, response.text)},
                        {"reasoning", String(env, response.reasoning)},
                        {"finishReason", String(env, response.reason)},
                        {"usage", UsageOf(env, response.usage)}, {"calls", Array(env, calls)}});
}

using Make = std::function<napi_value(napi_env)>;

/** Runs `work` on its own thread; `call` identifies it to cancellation and the transport. */
napi_value Waiting(napi_env env, int64_t call, std::function<Make(dealer_cancel *, Failure &)> work,
                   std::shared_ptr<Session> session = nullptr)
{
    Module &module = TheModule();
    auto *instance = module.instance;
    if (Find(module.cancels, call) != nullptr) {
        return Throw(env, Failure{DEALER_API_INVALID_ARGUMENT, "Call ID already in use"});
    }
    dealer_cancel *cancel = nullptr;
    uint8_t *error = nullptr;
    dealer_status status = instance->vtable->create_cancel(instance, &cancel, &error);
    if (status != DEALER_API_OK) {
        return Done(env, status, error);
    }
    napi_deferred deferred = nullptr;
    napi_value promise = nullptr;
    if (napi_create_promise(env, &deferred, &promise) != napi_ok) {
        instance->vtable->free_cancel(instance, cancel);
        return Throw(env, Failure{DEALER_API_INVALID_STATE, "Cannot create Dealer promise"});
    }
    {
        std::lock_guard<std::mutex> lock(module.mutex);
        module.cancels[call] = cancel;
    }
    if (session) {
        session->stepping = true;
    }
    auto settle = [deferred, session = std::move(session)](napi_env env, const Failure &failure, const Make &make) mutable {
        if (session) {
            session->stepping = false;
            session.reset();
        }
        if (failure.status == DEALER_API_OK) {
            napi_resolve_deferred(env, deferred, make(env));
        } else {
            napi_reject_deferred(env, deferred, ErrorOf(env, failure));
        }
    };
    auto cleanup = [instance, call, cancel]() {
        Module &module = TheModule();
        std::vector<std::pair<dealer_tool_completion, std::string>> abandoned;
        {
            std::lock_guard<std::mutex> lock(module.mutex);
            module.cancels.erase(call);
            instance->vtable->free_cancel(instance, cancel);
            for (auto it = module.runs.begin(); it != module.runs.end();) {
                if (it->second.first == call) {
                    abandoned.emplace_back(it->second.second, "Tool call ended");
                    it = module.runs.erase(it);
                } else {
                    ++it;
                }
            }
        }
        for (auto &one : abandoned) {
            CompleteTool(one.first, true, one.second);
        }
    };
    bool spawned = Spawn([call, cancel, work = std::move(work), settle, cleanup]() mutable {
        t_call = call;
        Failure failure;
        Make make = work(cancel, failure);
        cleanup();
        PostJs([settle = std::move(settle), failure = std::move(failure), make = std::move(make)](napi_env env) mutable {
            settle(env, failure, make);
        });
    });
    if (!spawned) {
        cleanup();
        settle(env, Failure{DEALER_API_INVALID_STATE, "No thread for the call"}, nullptr);
    }
    return promise;
}

// dealerCancel(call): stops it; its promise rejects.
napi_value Cancel(napi_env env, napi_callback_info info)
{
    napi_value argv[1] = {};
    Args(env, info, argv);
    int64_t call = IntOf(env, argv[0]);
    Module &module = TheModule();
    std::lock_guard<std::mutex> lock(module.mutex);
    auto found = module.cancels.find(call);
    if (found != module.cancels.end()) {
        auto *instance = module.instance;
        instance->vtable->trigger_cancel(instance, found->second);
    }
    return nullptr;
}

// Listeners run synchronously on the thread driving session_step, with borrowed arguments.
thread_local const Session *t_session = nullptr;
thread_local std::optional<Response> *t_response = nullptr;

void PostEvent(dealer_str id, const char *kind, dealer_str text)
{
    if (t_session == nullptr || t_session->id != Copy(id)) {
        return;
    }
    PostJs([callback = t_session->onEvent, kind, value = Copy(text)](napi_env env) {
        if (CallRef(env, callback, {String(env, kind), String(env, value)}) != napi_ok) {
            ClearException(env);
        }
    });
}

void OnText(dealer_instance *, void *, const dealer_session *, const dealer_session_text_event *event)
{
    PostEvent(event->session_id, "text", event->text);
}

void OnReasoning(dealer_instance *, void *, const dealer_session *, const dealer_session_text_event *event)
{
    PostEvent(event->session_id, "reasoning", event->text);
}

void OnToolStarted(dealer_instance *, void *, const dealer_session *, const dealer_tool_started_event *event)
{
    PostEvent(event->session_id, "tool_started", event->call.name);
}

void OnStepCompleted(dealer_instance *, void *, const dealer_session *, const dealer_step_completed_event *event)
{
    if (t_session != nullptr && t_response != nullptr && t_session->id == Copy(event->session_id)) {
        *t_response = CopyResponse(event->response);
    }
}

napi_value Ask(napi_env env, napi_callback_info info)
{
    napi_value argv[4] = {};
    Args(env, info, argv);
    if (!Ready(env)) {
        return nullptr;
    }
    std::string provider = StringOf(env, argv[1]);
    std::string id = StringOf(env, argv[2]);
    std::string system = StringOf(env, Prop(env, argv[3], "system"));
    std::string prompt = StringOf(env, Prop(env, argv[3], "prompt"));
    uint32_t reasoning = static_cast<uint32_t>(IntOf(env, Prop(env, argv[3], "reasoning")));
    std::string options = StringOf(env, Prop(env, argv[3], "options"));
    auto *instance = TheModule().instance;
    return Waiting(env, IntOf(env, argv[0]),
        [instance, provider, id, system, prompt, reasoning, options](dealer_cancel *cancel, Failure &failure) -> Make {
            dealer_content content{DEALER_CONTENT_TEXT, Str(prompt), {}};
            dealer_context_message message{};
            message.kind = DEALER_CONTEXT_MESSAGE_USER;
            message.data.user = {{&content, 1}, {}};
            dealer_chat_request request{{Str(system), &message, 1}, {}, {}, reasoning, 0, Str(options)};
            Response response;
            uint8_t *error = nullptr;
            auto visit = [](dealer_instance *, void *data, const dealer_assistant_response_record *given,
                            uint8_t **) -> dealer_status {
                *static_cast<Response *>(data) = CopyResponse(*given);
                return DEALER_API_OK;
            };
            failure.status = instance->vtable->invoke_chat_model(instance, Str(provider), Str(id), &request, cancel,
                                                                 visit, &response, &error);
            if (failure.status != DEALER_API_OK) {
                failure.message = TakeError(instance, error);
                return nullptr;
            }
            return [response = std::move(response)](napi_env env) { return ResponseOf(env, response, true); };
        });
}

// Keep ABI views' backing strings alive across the worker hop.
dealer_str Hold(std::deque<std::string> &strings, std::string text)
{
    return Str(strings.emplace_back(std::move(text)));
}

int32_t QuestionKind(const std::string &type)
{
    if (type == "choice") {
        return DEALER_QUESTION_CHOICE;
    }
    if (type == "noul") {
        return DEALER_QUESTION_NOUL;
    }
    return type == "score" ? DEALER_QUESTION_SCORE : -1;
}

struct DecisionRequest {
    std::deque<std::string> strings;
    std::vector<std::vector<dealer_option>> options;
    std::vector<dealer_question> questions;

    DecisionRequest(napi_env env, napi_value asked)
    {
        auto names = KeysOf(env, asked);
        options.reserve(names.size());
        questions.reserve(names.size());
        for (napi_value name : names) {
            napi_value question = At(env, asked, name);
            int32_t kind = QuestionKind(StringOf(env, Prop(env, question, "type")));
            napi_value criteria = Prop(env, question, "criteria");
            auto &given = options.emplace_back();
            bool levels = false;
            napi_is_array(env, criteria, &levels);
            if (kind == DEALER_QUESTION_SCORE) {
                for (napi_value level : levels ? ItemsOf(env, criteria) : KeysOf(env, criteria)) {
                    napi_value text = level;
                    if (levels) {
                        napi_coerce_to_string(env, level, &text);
                    }
                    given.push_back({Hold(strings, StringOf(env, text)), {}});
                }
            } else {
                for (napi_value key : KeysOf(env, criteria)) {
                    napi_value description = At(env, criteria, key);
                    napi_valuetype type = napi_undefined;
                    napi_typeof(env, description, &type);
                    given.push_back({Hold(strings, StringOf(env, key)),
                                     type == napi_string ? Hold(strings, StringOf(env, description)) : dealer_str{}});
                }
            }
            questions.push_back({kind, Hold(strings, StringOf(env, name)),
                                 Hold(strings, StringOf(env, Prop(env, question, "instructions"))),
                                 {given.data(), given.size()}});
        }
    }
};

struct DecisionResult {
    struct Answer {
        std::string name;
        int32_t kind = DEALER_QUESTION_CHOICE;
        std::string choice;
        double value = 0.0;
        double confidence = 0.0;
        uint32_t present = 0;
        std::vector<std::pair<std::string, double>> probabilities;
        std::string legendJson;
    };
    std::string model;
    std::string metadata;
    dealer_usage usage{};
    std::vector<Answer> answers;

    void Take(const dealer_decision_result &given)
    {
        model = Copy(given.model);
        metadata = Copy(given.metadata_json);
        usage = given.usage;
        answers.reserve(given.answer_count);
        for (size_t i = 0; i < given.answer_count; i++) {
            const dealer_answer &raw = given.answers[i];
            Answer answer;
            answer.name = Copy(raw.name);
            answer.kind = raw.kind;
            if (raw.kind == DEALER_QUESTION_CHOICE) {
                const auto &a = raw.data.choice;
                answer.choice = Copy(a.choice);
                answer.confidence = a.confidence;
                answer.present = a.present;
                answer.probabilities.reserve(a.probability_count);
                for (size_t j = 0; j < a.probability_count; j++) {
                    answer.probabilities.emplace_back(Copy(a.probabilities[j].name), a.probabilities[j].value);
                }
            } else if (raw.kind == DEALER_QUESTION_NOUL) {
                answer.value = raw.data.noul.noul;
            } else if (raw.kind == DEALER_QUESTION_SCORE) {
                const auto &a = raw.data.score;
                answer.value = a.score;
                answer.confidence = a.confidence;
                answer.present = a.present;
                answer.legendJson = Copy(a.legend_json);
                answer.probabilities.reserve(a.probability_count);
                for (size_t j = 0; j < a.probability_count; j++) {
                    answer.probabilities.emplace_back(Copy(a.probabilities[j].name), a.probabilities[j].value);
                }
            }
            answers.push_back(std::move(answer));
        }
    }
};

napi_value DecisionOf(napi_env env, const DecisionResult &result)
{
    napi_value answers2 = Object(env, {});
    for (const auto &given : result.answers) {
        napi_value answer = nullptr;
        if (given.kind == DEALER_QUESTION_NOUL) {
            answer = Object(env, {{"type", String(env, "noul")}, {"noul", Double(env, given.value)}});
        } else {
            bool choice = given.kind == DEALER_QUESTION_CHOICE;
            napi_value object = nullptr;
            napi_create_object(env, &object);
            napi_set_named_property(env, object, "type", String(env, choice ? "choice" : "score"));
            if (choice) {
                napi_set_named_property(env, object, "choice", String(env, given.choice));
            } else {
                napi_set_named_property(env, object, "score", Double(env, given.value));
                if ((given.present & DEALER_ANSWER_LEGEND) != 0 && !given.legendJson.empty()) {
                    napi_set_named_property(env, object, "legend", JsonOf(env, given.legendJson));
                }
            }
            if ((given.present & DEALER_ANSWER_CONFIDENCE) != 0) {
                napi_set_named_property(env, object, "confidence", Double(env, given.confidence));
            }
            if ((given.present & DEALER_ANSWER_PROBABILITIES) != 0) {
                napi_value probabilities = Object(env, {});
                for (const auto &one : given.probabilities) {
                    napi_set_named_property(env, probabilities, one.first.c_str(), Double(env, one.second));
                }
                napi_set_named_property(env, object, "probabilities", probabilities);
            }
            answer = object;
        }
        Define(env, answers2, Str(given.name), answer);
    }
    napi_value usage = Object(env, {});
    if (result.usage.present & DEALER_USAGE_INPUT_TOKENS) {
        napi_set_named_property(env, usage, "input_tokens", Double(env, static_cast<double>(result.usage.input_tokens)));
    }
    if (result.usage.present & DEALER_USAGE_OUTPUT_TOKENS) {
        napi_set_named_property(env, usage, "output_tokens", Double(env, static_cast<double>(result.usage.output_tokens)));
    }
    napi_value object = nullptr;
    napi_create_object(env, &object);
    napi_set_named_property(env, object, "model", String(env, result.model));
    napi_set_named_property(env, object, "answers", answers2);
    napi_set_named_property(env, object, "usage", usage);
    if (!result.metadata.empty() && result.metadata != "{}") {
        napi_set_named_property(env, object, "metadata", JsonOf(env, result.metadata));
    }
    return object;
}

// dealerDecide(call, provider, model, state, questions, options?): normalized answer out.
napi_value Decide(napi_env env, napi_callback_info info)
{
    size_t argc = 6;
    napi_value argv[6] = {};
    napi_get_cb_info(env, info, &argc, argv, nullptr, nullptr);
    if (!Ready(env)) {
        return nullptr;
    }
    auto *instance = TheModule().instance;
    auto request = std::make_shared<DecisionRequest>(env, argv[4]);
    std::string options = argc >= 6 ? StringOf(env, argv[5]) : "";
    return Waiting(env, IntOf(env, argv[0]),
        [instance, provider = StringOf(env, argv[1]), id = StringOf(env, argv[2]), state = StringOf(env, argv[3]),
         options, request = std::move(request)](dealer_cancel *cancel, Failure &failure) -> Make {
            dealer_decision_request given{Str(state), {request->questions.data(), request->questions.size()}, Str(options)};
            auto result = std::make_shared<DecisionResult>();
            auto visit = [](dealer_instance *, void *data, const dealer_decision_result *response,
                            uint8_t **) -> dealer_status {
                static_cast<DecisionResult *>(data)->Take(*response);
                return DEALER_API_OK;
            };
            uint8_t *error = nullptr;
            failure.status = instance->vtable->invoke_decision_model(instance, Str(provider), Str(id), &given, cancel,
                                                                     visit, result.get(), &error);
            if (failure.status != DEALER_API_OK) {
                failure.message = TakeError(instance, error);
                return nullptr;
            }
            return [result = std::move(result)](napi_env env) { return DecisionOf(env, *result); };
        });
}

dealer_status LocalJevDecision(dealer_instance *instance, void * /*user*/, dealer_str /*provider*/, dealer_str model,
    const dealer_decision_request *request, dealer_cancel *cancel, dealer_decision_response_visitor visit, void *user_data,
    uint8_t **error)
{
    if (instance != nullptr && cancel != nullptr && instance->vtable->is_cancelled(instance, cancel) != 0) {
        return DEALER_API_CANCELLED;
    }
    std::string model_name = Copy(model);
#ifdef VERA_LOCAL_JEV
    nlohmann::ordered_json body;
    body["state"] = Copy(request->state);
    nlohmann::ordered_json questions = nlohmann::ordered_json::object();
    for (size_t i = 0; i < request->questions.count; i++) {
        const auto &q = request->questions.items[i];
        nlohmann::ordered_json item = nlohmann::ordered_json::object();
        std::string kind = q.kind == DEALER_QUESTION_CHOICE ? "choice" : (q.kind == DEALER_QUESTION_NOUL ? "noul" : "score");
        item["type"] = kind;
        item["instructions"] = Copy(q.instructions);
        if (q.options.count > 0) {
            if (q.kind == DEALER_QUESTION_SCORE) {
                nlohmann::ordered_json levels = nlohmann::ordered_json::array();
                for (size_t j = 0; j < q.options.count; j++) {
                    levels.push_back(Copy(q.options.items[j].name));
                }
                item["criteria"] = levels;
            } else {
                nlohmann::ordered_json criteria = nlohmann::ordered_json::object();
                for (size_t j = 0; j < q.options.count; j++) {
                    std::string key = Copy(q.options.items[j].name);
                    std::string desc = Copy(q.options.items[j].description);
                    criteria[key] = desc.empty() ? key : desc;
                }
                item["criteria"] = criteria;
            }
        }
        questions[Copy(q.name)] = item;
    }
    body["questions"] = questions;
    std::string payload = body.dump();
    char *raw = local_jev_experimental_decisions(reinterpret_cast<const uint8_t *>(payload.data()), payload.size());
    if (raw == nullptr) {
        SetDealerError(instance, error, "Local Jev returned no reply");
        return DEALER_API_ERROR;
    }
    std::string text(raw);
    local_jev_free(raw);
    if (instance != nullptr && cancel != nullptr && instance->vtable->is_cancelled(instance, cancel) != 0) {
        return DEALER_API_CANCELLED;
    }
    std::deque<std::string> strings;
    std::vector<std::vector<dealer_probability>> probability_storage;
    std::vector<dealer_answer> answers;
    std::string metadata = "{}";
    try {
        nlohmann::ordered_json reply = nlohmann::ordered_json::parse(text);
        if (reply.contains("answers") && reply["answers"].is_object()) {
            for (auto it = reply["answers"].begin(); it != reply["answers"].end(); ++it) {
                const auto &a = it.value();
                if (!a.is_object() || !a.contains("type") || !a["type"].is_string()) { continue; }
                std::string type = a["type"].get<std::string>();
                dealer_answer answer{};
                answer.name = Hold(strings, it.key());
                if (type == "choice" && a.contains("choice") && a["choice"].is_string()) {
                    answer.kind = DEALER_QUESTION_CHOICE;
                    answer.data.choice.choice = Hold(strings, a["choice"].get<std::string>());
                    if (a.contains("probabilities") && a["probabilities"].is_object()) {
                        auto &items = probability_storage.emplace_back();
                        for (auto p = a["probabilities"].begin(); p != a["probabilities"].end(); ++p) {
                            if (p.value().is_number()) {
                                dealer_probability prob{};
                                prob.name = Hold(strings, p.key());
                                prob.value = p.value().get<double>();
                                items.push_back(prob);
                            }
                        }
                        answer.data.choice.probabilities = items.data();
                        answer.data.choice.probability_count = items.size();
                        answer.data.choice.present |= DEALER_ANSWER_PROBABILITIES;
                    }
                    answers.push_back(answer);
                } else if (type == "noul" && a.contains("noul") && a["noul"].is_number()) {
                    answer.kind = DEALER_QUESTION_NOUL;
                    answer.data.noul.noul = a["noul"].get<double>();
                    answers.push_back(answer);
                }
            }
        }
        nlohmann::ordered_json meta = nlohmann::ordered_json::object();
        if (reply.contains("local")) { meta["local"] = reply["local"]; }
        if (reply.contains("scores")) { meta["scores"] = reply["scores"]; }
        if (!meta.contains("local")) {
            meta["local"] = {{"status", "uncertain"}, {"reason", "invalid_local_reply"}, {"productionAllowed", false}};
        }
        metadata = meta.dump();
    } catch (...) {
        metadata = "{\"local\":{\"status\":\"uncertain\",\"reason\":\"invalid_local_reply\",\"productionAllowed\":false}}";
        answers.clear();
    }
    dealer_decision_result result{};
    result.model = Str(model_name);
    result.usage = {};
    result.answers = answers.data();
    result.answer_count = answers.size();
    result.metadata_json = Str(metadata);
    return visit == nullptr ? DEALER_API_OK : visit(instance, user_data, &result, error);
#else
    std::string metadata = "{\"local\":{\"status\":\"uncertain\",\"reason\":\"archive_not_linked\",\"productionAllowed\":false}}";
    dealer_decision_result result{};
    result.model = Str(model_name);
    result.usage = {};
    result.answers = nullptr;
    result.answer_count = 0;
    result.metadata_json = Str(metadata);
    return visit == nullptr ? DEALER_API_OK : visit(instance, user_data, &result, error);
#endif
}

// --- Sessions -----------------------------------------------------------------------------------

// Dealer ABI 1.x has no delete API; this maps the scratch session ID to its JSONL file for cleanup only.
std::string SessionFilename(const std::string &id)
{
    if (id.empty() || id.size() > 250 || id.find_first_not_of("abcdefghijklmnopqrstuvwxyz0123456789-_") != std::string::npos) {
        return {};
    }
    return id + ".jsonl";
}

napi_value OpenSession(napi_env env, const std::string &id, napi_value onEvent,
                       const std::string *provider = nullptr, const std::string *model = nullptr)
{
    if (!Ready(env)) {
        return nullptr;
    }
    napi_valuetype callback = napi_undefined;
    napi_typeof(env, onEvent, &callback);
    if (id.empty() || callback != napi_function) {
        return Throw(env, Failure{DEALER_API_INVALID_ARGUMENT, "Expected a valid session ID and event callback"});
    }
    Module &module = TheModule();
    {
        std::lock_guard<std::mutex> lock(module.mutex);
        if (module.openSessions.count(id) != 0) {
            return Throw(env, Failure{DEALER_API_INVALID_STATE, "Session is already open"});
        }
    }
    auto *instance = module.instance;
    auto session = std::make_shared<Session>();
    session->id = id;
    uint8_t *error = nullptr;
    dealer_status status = provider != nullptr
        ? instance->vtable->session_create(instance, Str(id), Str(*provider), Str(*model), {}, &session->handle, &error)
        : instance->vtable->session_open(instance, Str(id), {}, &session->handle, &error);
    if (status == DEALER_API_NOT_FOUND) {
        if (error != nullptr) {
            instance->vtable->deallocate(instance, error);
        }
        return Int(env, 0);
    }
    if (status != DEALER_API_OK) {
        return Done(env, status, error);
    }
    if (napi_create_reference(env, onEvent, 1, &session->onEvent) != napi_ok) {
        instance->vtable->session_free(instance, session->handle);
        return Throw(env, Failure{DEALER_API_INVALID_STATE, "Cannot retain session event callback"});
    }
    {
        std::lock_guard<std::mutex> lock(module.mutex);
        module.openSessions.insert(id);
    }
    return Int(env, Keep(module.sessions, session));
}

napi_value SessionCreate(napi_env env, napi_callback_info info)
{
    napi_value argv[4] = {};
    Args(env, info, argv);
    std::string provider = StringOf(env, argv[1]);
    std::string model = StringOf(env, argv[2]);
    return OpenSession(env, StringOf(env, argv[0]), argv[3], &provider, &model);
}

napi_value SessionOpen(napi_env env, napi_callback_info info)
{
    napi_value argv[2] = {};
    Args(env, info, argv);
    return OpenSession(env, StringOf(env, argv[0]), argv[1]);
}

// Only drops the handle; if a step is still running, it drops its reference on settlement.
napi_value SessionFree(napi_env env, napi_callback_info info)
{
    napi_value argv[1] = {};
    Args(env, info, argv);
    Find(TheModule().sessions, IntOf(env, argv[0]), true);
    return nullptr;
}

napi_value SessionDelete(napi_env env, napi_callback_info info)
{
    napi_value argv[1] = {};
    Args(env, info, argv);
    if (!Ready(env)) {
        return nullptr;
    }
    std::string id = StringOf(env, argv[0]);
    std::string filename = SessionFilename(id);
    if (filename.empty()) {
        return Throw(env, Failure{DEALER_API_INVALID_ARGUMENT, "Invalid session ID"});
    }
    Module &module = TheModule();
    {
        std::lock_guard<std::mutex> lock(module.mutex);
        if (module.openSessions.count(id) != 0) {
            return Throw(env, Failure{DEALER_API_INVALID_STATE, "Cannot delete an open session"});
        }
    }
    if (unlinkat(module.storeFd, filename.c_str(), 0) != 0 && errno != ENOENT) {
        return Throw(env, Failure{DEALER_API_ERROR, std::strerror(errno)});
    }
    return nullptr;
}

std::shared_ptr<Session> GetSession(napi_env env, napi_value id)
{
    auto session = Find(TheModule().sessions, IntOf(env, id));
    if (!session) {
        Throw(env, Failure{DEALER_API_INVALID_ARGUMENT, "No such session"});
    } else if (session->stepping) {
        Throw(env, Failure{DEALER_API_INVALID_STATE, "Session is in use by another call"});
        return nullptr;
    }
    return session;
}

template <auto F> napi_value SessionText(napi_env env, napi_callback_info info)
{
    napi_value argv[2] = {};
    Args(env, info, argv);
    auto session = GetSession(env, argv[0]);
    if (!session) {
        return nullptr;
    }
    auto *instance = TheModule().instance;
    uint8_t *error = nullptr;
    dealer_status status = (instance->vtable->*F)(instance, session->handle, Str(StringOf(env, argv[1])), &error);
    return Done(env, status, error);
}

napi_value SessionAppend(napi_env env, napi_callback_info info)
{
    napi_value argv[2] = {};
    Args(env, info, argv);
    auto session = GetSession(env, argv[0]);
    if (!session) {
        return nullptr;
    }
    std::string text = StringOf(env, argv[1]);
    dealer_content content{DEALER_CONTENT_TEXT, Str(text), {}};
    auto *instance = TheModule().instance;
    uint8_t *error = nullptr;
    dealer_status status = instance->vtable->session_append(instance, session->handle, {&content, 1}, &error);
    return Done(env, status, error);
}

napi_value SessionSetModel(napi_env env, napi_callback_info info)
{
    napi_value argv[3] = {};
    Args(env, info, argv);
    auto session = GetSession(env, argv[0]);
    if (!session) {
        return nullptr;
    }
    std::string provider = StringOf(env, argv[1]);
    std::string model = StringOf(env, argv[2]);
    auto *instance = TheModule().instance;
    uint8_t *error = nullptr;
    dealer_status status = instance->vtable->session_set_model(instance, session->handle, Str(provider), Str(model), &error);
    return Done(env, status, error);
}

napi_value SessionSetReasoning(napi_env env, napi_callback_info info)
{
    napi_value argv[2] = {};
    Args(env, info, argv);
    auto session = GetSession(env, argv[0]);
    if (!session) {
        return nullptr;
    }
    uint32_t reasoning = static_cast<uint32_t>(IntOf(env, argv[1]));
    auto *instance = TheModule().instance;
    uint8_t *error = nullptr;
    dealer_status status = instance->vtable->session_set_reasoning(instance, session->handle, reasoning, &error);
    return Done(env, status, error);
}

napi_value SessionSetTools(napi_env env, napi_callback_info info)
{
    napi_value argv[2] = {};
    Args(env, info, argv);
    auto session = GetSession(env, argv[0]);
    if (!session) {
        return nullptr;
    }
    std::vector<std::string> names = StringsOf(env, argv[1]);
    std::vector<dealer_str> given;
    given.reserve(names.size());
    for (const std::string &name : names) {
        given.push_back(Str(name));
    }
    auto *instance = TheModule().instance;
    uint8_t *error = nullptr;
    dealer_status status = instance->vtable->session_set_tools(instance, session->handle, {given.data(), given.size()}, &error);
    return Done(env, status, error);
}

napi_value SessionHistory(napi_env env, napi_callback_info info)
{
    napi_value argv[1] = {};
    Args(env, info, argv);
    auto session = GetSession(env, argv[0]);
    if (!session) {
        return nullptr;
    }
    struct History {
        napi_env env;
        std::vector<napi_value> items;
    } history{env, {}};
    dealer_history_query query{DEALER_RECORD_KIND_ANY, DEALER_ORDER_FIRST, 0, 0};
    auto visit = [](dealer_instance *, void *data, const dealer_history_entry *entry, uint8_t **) -> dealer_status {
        auto *history = static_cast<History *>(data);
        const char *role = nullptr;
        const char *finish = "";
        std::string text;
        if (entry->record_kind == DEALER_RECORD_KIND_USER_MESSAGE) {
            role = "user";
            const auto &message = entry->record.user_message;
            for (size_t i = 0; i < message.content_count; i++) {
                if (message.content[i].kind == DEALER_CONTENT_TEXT) {
                    text += Copy(message.content[i].data);
                }
            }
        } else if (entry->record_kind == DEALER_RECORD_KIND_ASSISTANT_RESPONSE) {
            role = "assistant";
            const auto &message = entry->record.assistant_response;
            finish = ReasonName(message.finish_reason);
            for (size_t i = 0; i < message.block_count; i++) {
                const auto &block = message.blocks[i];
                if (block.kind == DEALER_ASSISTANT_BLOCK_CONTENT && block.data.content.kind == DEALER_CONTENT_TEXT) {
                    text += Copy(block.data.content.data);
                }
            }
        }
        if (role != nullptr) {
            napi_env env = history->env;
            history->items.push_back(Object(env, {{"role", String(env, role)}, {"text", String(env, text)},
                                                  {"finishReason", String(env, finish)},
                                                  {"position", Double(env, static_cast<double>(entry->position))}}));
        }
        return DEALER_API_OK;
    };
    auto *instance = TheModule().instance;
    uint8_t *error = nullptr;
    dealer_status status = instance->vtable->session_visit_history(instance, session->handle, &query, visit, &history, &error);
    return status == DEALER_API_OK ? Array(env, history.items) : Done(env, status, error);
}

napi_value SessionStep(napi_env env, napi_callback_info info)
{
    napi_value argv[2] = {};
    Args(env, info, argv);
    auto session = GetSession(env, argv[1]);
    if (!session) {
        return nullptr;
    }
    auto *instance = TheModule().instance;
    // Waiting owns the session until it settles; the worker must not retain it afterward.
    return Waiting(env, IntOf(env, argv[0]), [instance, step = session.get()](dealer_cancel *cancel, Failure &failure) -> Make {
        dealer_boolean complete = 0;
        std::optional<Response> response;
        uint8_t *error = nullptr;
        t_session = step;
        t_response = &response;
        failure.status = instance->vtable->session_step(instance, step->handle, cancel, &complete, &error);
        t_session = nullptr;
        t_response = nullptr;
        if (failure.status != DEALER_API_OK) {
            failure.message = TakeError(instance, error);
            return nullptr;
        }
        if (!response) {
            failure = {DEALER_API_INVALID_STATE, "Dealer completed a step without a response"};
            return nullptr;
        }
        return [taken = std::move(*response), complete](napi_env env) { return ResponseOf(env, taken, complete != 0); };
    }, session);
}

// --- Direct local runner (codewriter / legacy local path) --------------------------------------

std::atomic<bool> g_direct_stop{false};

void DeliverLocalPiece(napi_env env, napi_value callback, void *, void *data)
{
    auto *piece = static_cast<std::string *>(data);
    if (env != nullptr && callback != nullptr) {
        napi_value str = nullptr, undef = nullptr, ignored = nullptr;
        napi_create_string_utf8(env, piece->c_str(), piece->size(), &str);
        napi_get_undefined(env, &undef);
        napi_call_function(env, undef, callback, 1, &str, &ignored);
        ClearException(env);
    }
    delete piece;
}

napi_value LocalConfigure(napi_env env, napi_callback_info info)
{
    napi_value argv[1] = {};
    Args(env, info, argv);
    LocalModelSpec spec = LocalSpecOf(env, argv[0]);
    std::string key = LocalSpecKey(spec);
    Module &module = TheModule();
    std::lock_guard<std::mutex> lock(module.mutex);
    if (module.direct && module.directKey == key) {
        return nullptr;
    }
    module.direct = std::make_shared<LocalRuntime>(spec);
    module.directKey = key;
    return nullptr;
}

struct LocalRunWork {
    napi_async_work work = nullptr;
    napi_deferred deferred = nullptr;
    napi_threadsafe_function on_piece = nullptr;
    std::shared_ptr<LocalRuntime> runtime;
    std::string request;
    std::string result;
};

napi_value LocalRun(napi_env env, napi_callback_info info)
{
    size_t argc = 2;
    napi_value argv[2] = {};
    napi_get_cb_info(env, info, &argc, argv, nullptr, nullptr);
    auto *job = new LocalRunWork();
    napi_value promise = nullptr;
    if (napi_create_promise(env, &job->deferred, &promise) != napi_ok) {
        delete job;
        return Throw(env, Failure{DEALER_API_INVALID_STATE, "Cannot create local promise"});
    }
    job->request = StringOf(env, argv[0]);
    {
        Module &module = TheModule();
        std::lock_guard<std::mutex> lock(module.mutex);
        job->runtime = module.direct;
    }
    napi_valuetype cbType = napi_undefined;
    if (argc >= 2) {
        napi_typeof(env, argv[1], &cbType);
    }
    napi_value name = nullptr;
    napi_create_string_utf8(env, "dealerLocalRun", NAPI_AUTO_LENGTH, &name);
    if (cbType == napi_function) {
        napi_create_threadsafe_function(env, argv[1], nullptr, name, 0, 1, nullptr, nullptr, nullptr, DeliverLocalPiece,
                                        &job->on_piece);
    }
    g_direct_stop.store(false);
    napi_create_async_work(
        env, nullptr, name,
        [](napi_env, void *data) {
            auto *j = static_cast<LocalRunWork *>(data);
            if (!j->runtime) {
                j->result = "{\"text\":\"\",\"content\":\"\",\"finish\":\"error\",\"error\":\"on-device model is not configured\",\"inputTokens\":0,\"cachedTokens\":0,\"outputTokens\":0,\"prefillMs\":0,\"decodeMs\":0,\"toolCalls\":[]}";
                return;
            }
            napi_threadsafe_function tsfn = j->on_piece;
            auto onPiece = [tsfn](const std::string &piece) {
                if (tsfn != nullptr) {
                    napi_call_threadsafe_function(tsfn, new std::string(piece), napi_tsfn_nonblocking);
                }
            };
            j->result = j->runtime->RunDirect(j->request, onPiece, []() { return g_direct_stop.load(); });
        },
        [](napi_env env, napi_status, void *data) {
            auto *j = static_cast<LocalRunWork *>(data);
            napi_value out = JsonOf(env, j->result);
            if (j->on_piece != nullptr) {
                napi_release_threadsafe_function(j->on_piece, napi_tsfn_release);
            }
            napi_resolve_deferred(env, j->deferred, out);
            napi_delete_async_work(env, j->work);
            delete j;
        },
        job, &job->work);
    napi_queue_async_work(env, job->work);
    return promise;
}

napi_value LocalStop(napi_env env, napi_callback_info)
{
    g_direct_stop.store(true);
    napi_value undef = nullptr;
    napi_get_undefined(env, &undef);
    return undef;
}

napi_value LocalFree(napi_env env, napi_callback_info)
{
    auto *job = new LocalRunWork();
    napi_value promise = nullptr;
    if (napi_create_promise(env, &job->deferred, &promise) != napi_ok) {
        delete job;
        return Throw(env, Failure{DEALER_API_INVALID_STATE, "Cannot create local promise"});
    }
    {
        Module &module = TheModule();
        std::lock_guard<std::mutex> lock(module.mutex);
        job->runtime = module.direct;
        module.direct.reset();
        module.directKey.clear();
    }
    g_direct_stop.store(true);
    napi_value name = nullptr;
    napi_create_string_utf8(env, "dealerLocalFree", NAPI_AUTO_LENGTH, &name);
    napi_create_async_work(
        env, nullptr, name,
        [](napi_env, void *data) {
            auto *j = static_cast<LocalRunWork *>(data);
            if (j->runtime) { j->runtime->Unload(); }
        },
        [](napi_env env, napi_status, void *data) {
            auto *j = static_cast<LocalRunWork *>(data);
            napi_value undef = nullptr;
            napi_get_undefined(env, &undef);
            napi_resolve_deferred(env, j->deferred, undef);
            napi_delete_async_work(env, j->work);
            delete j;
        },
        job, &job->work);
    napi_queue_async_work(env, job->work);
    return promise;
}

napi_value LocalJevStatus(napi_env env, napi_callback_info)
{
    std::string text;
#ifdef VERA_LOCAL_JEV
    char *raw = local_jev_status();
    if (raw != nullptr) {
        text = raw;
        local_jev_free(raw);
    } else {
        text = "{\"ready\":false,\"reason\":\"status_failed\"}";
    }
#else
    text = "{\"ready\":false,\"reason\":\"archive_not_linked\"}";
#endif
    return String(env, text);
}

// ------------------------------------------------------------------------------------------------

napi_value Register(napi_env env, napi_value exports)
{
    auto function = [](const char *name, napi_callback callback) {
        return napi_property_descriptor{name, nullptr, callback, nullptr, nullptr, nullptr, napi_default, nullptr};
    };
    napi_property_descriptor desc[] = {
        function("dealerInit", Init),
        function("dealerHead", Head),
        function("dealerChunk", Chunk),
        function("dealerFinish", Finish),
        function("dealerAddProvider", AddProvider),
        function("dealerAddModel", AddModel),
        function("dealerAddTools", AddTools),
        function("dealerToolFinish", ToolFinish),
        function("dealerCancel", Cancel),
        function("dealerAsk", Ask),
        function("dealerDecide", Decide),
        function("dealerSessionCreate", SessionCreate),
        function("dealerSessionOpen", SessionOpen),
        function("dealerSessionFree", SessionFree),
        function("dealerSessionDelete", SessionDelete),
        function("dealerSessionHistory", SessionHistory),
        function("dealerSessionSetModel", SessionSetModel),
        function("dealerSessionSetReasoning", SessionSetReasoning),
        function("dealerSessionSetSystem", SessionText<&dealer_instance_vtable::session_set_system>),
        function("dealerSessionSetOptions", SessionText<&dealer_instance_vtable::session_set_options>),
        function("dealerSessionAppend", SessionAppend),
        function("dealerSessionSetTools", SessionSetTools),
        function("dealerSessionStep", SessionStep),
        function("dealerLocalConfigure", LocalConfigure),
        function("dealerLocalRun", LocalRun),
        function("dealerLocalStop", LocalStop),
        function("dealerLocalFree", LocalFree),
        function("dealerLocalJevStatus", LocalJevStatus),
    };
    if (napi_define_properties(env, exports, sizeof(desc) / sizeof(desc[0]), desc) != napi_ok) {
        OH_LOG_ERROR(LOG_APP, "cannot define the dealer functions");
    }
    return exports;
}

}  // namespace

EXTERN_C_START
// napi_module_register takes a non-const pointer and keeps it.
static napi_module g_module = {  // NOLINT(cppcoreguidelines-avoid-non-const-global-variables)
    .nm_version = 1,
    .nm_flags = 0,
    .nm_filename = nullptr,
    .nm_register_func = Register,
    .nm_modname = "dealer",
    .nm_priv = nullptr,
    .reserved = {nullptr},
};

__attribute__((constructor)) void RegisterDealer(void)
{
    napi_module_register(&g_module);
}
EXTERN_C_END
