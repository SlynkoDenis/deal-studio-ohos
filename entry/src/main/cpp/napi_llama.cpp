/**
 * NAPI wrapper for llama.cpp — exposes llamaEmbedInit, llamaEmbedBatch, llamaEmbedFree
 * (text embedding -- see VeraEmbeddings.ets) and llamaChatInit, llamaChatRun,
 * llamaChatStop, llamaChatFree (the on-device chat model -- see LocalModel.ets and
 * llama_chat.h) to ArkTS as the 'llama' native module.
 *
 * Build: place llama.cpp source in entry/src/main/cpp/llama.cpp/ (git clone)
 * The CMakeLists.txt handles linking.
 *
 * When LLAMA_STUB is defined, all functions return failure — allows building
 * the app without llama.cpp for UI development.
 */

#include <cstdlib>
#include <cstring>
#include <string>
#include <vector>
#include <cmath>
#include <atomic>
#include <mutex>
#include <napi/native_api.h>

#ifndef LLAMA_STUB
#include "llama.h"
#include "common.h"
#include "llama_chat.h"
#endif

#ifndef LLAMA_STUB
// The embedding model (EmbeddingGemma-300M), loaded independently of the chat
// model and kept alive for the process lifetime once VeraEmbeddings.ets asks for it.
static llama_model* g_embed_model = nullptr;
static llama_context* g_embed_ctx = nullptr;

struct JsonValue {
    std::string str;
    double num = 0;
    bool boolean = false;
    enum Type { String, Number, Bool } type;
};

static std::string json_string(napi_env env, napi_value obj, const char* key) {
    napi_value val;
    if (napi_get_named_property(env, obj, key, &val) != napi_ok) return "";
    size_t len = 0;
    napi_get_value_string_utf8(env, val, nullptr, 0, &len);
    std::string result(len, '\0');
    napi_get_value_string_utf8(env, val, result.data(), len + 1, &len);
    return result;
}

static double json_double(napi_env env, napi_value obj, const char* key, double def) {
    napi_value val;
    if (napi_get_named_property(env, obj, key, &val) != napi_ok) return def;
    double result = def;
    napi_get_value_double(env, val, &result);
    return result;
}

static int json_int(napi_env env, napi_value obj, const char* key, int def) {
    return static_cast<int>(json_double(env, obj, key, def));
}
#endif

// The embedding model runs on a worker thread (napi_async_work): a single long text took over 6 s on the
// phone's CPU, and on the UI thread that is a THREAD_BLOCK_6S kill (appfreeze-...-20261028185007). The
// model and its context are touched only under g_embed_mutex: a load, a batch and a free never overlap.
#ifndef LLAMA_STUB
static std::mutex g_embed_mutex;

// Loads the model and context; false leaves both null. Caller holds g_embed_mutex.
static bool embed_load(const std::string& model_path, int n_ctx, int n_threads) {
    if (g_embed_ctx) { llama_free(g_embed_ctx); g_embed_ctx = nullptr; }
    if (g_embed_model) { llama_model_free(g_embed_model); g_embed_model = nullptr; }

    auto mparams = llama_model_default_params();
    g_embed_model = llama_model_load_from_file(model_path.c_str(), mparams);
    if (!g_embed_model) { return false; }

    auto cparams = llama_context_default_params();
    cparams.n_ctx = n_ctx;
    // EmbeddingGemma is a non-causal (bidirectional) model -- llama.cpp's own
    // embedding example sets n_ubatch == n_batch for exactly this case
    // (examples/embedding/embedding.cpp), so both are pinned to n_ctx here
    // rather than left at the (causal-generation-sized) defaults.
    cparams.n_batch = n_ctx;
    cparams.n_ubatch = n_ctx;
    cparams.n_threads = n_threads;
    cparams.n_threads_batch = n_threads;
    cparams.embeddings = true;
    cparams.pooling_type = LLAMA_POOLING_TYPE_MEAN;
    g_embed_ctx = llama_init_from_model(g_embed_model, cparams);
    if (!g_embed_ctx) {
        llama_model_free(g_embed_model); g_embed_model = nullptr;
        return false;
    }
    return true;
}

// One L2-normalized vector per text, in order. A text longer than n_ctx is embedded from its first
// n_ctx tokens (its closing special token kept), as sentence-transformers truncates: a long query
// (a chat message with text pasted in) is still searched. A text that fails to embed (empty, decode
// error) is an empty vector. Caller holds g_embed_mutex.
static std::vector<std::vector<float>> embed_texts(const std::vector<std::string>& texts) {
    std::vector<std::vector<float>> out(texts.size());
    if (!g_embed_model || !g_embed_ctx) { return out; }
    auto vocab = llama_model_get_vocab(g_embed_model);
    int n_embd = llama_model_n_embd_out(g_embed_model);
    int n_ctx = llama_n_ctx(g_embed_ctx);
    for (size_t i = 0; i < texts.size(); i++) {
        const std::string& text = texts[i];
        int n_tok = llama_tokenize(vocab, text.c_str(), text.size(), nullptr, 0, true, true);
        int n_tok_abs = n_tok < 0 ? -n_tok : n_tok;
        if (n_tok_abs == 0 || n_ctx <= 0) { continue; }
        std::vector<llama_token> tokens(n_tok_abs);
        if (llama_tokenize(vocab, text.c_str(), text.size(), tokens.data(), tokens.size(), true, true) != n_tok_abs) {
            continue;
        }
        if (n_tok_abs > n_ctx) {
            llama_token last = tokens.back();
            tokens.resize(n_ctx);
            if (llama_vocab_is_eog(vocab, last)) { tokens.back() = last; }
        }

        llama_memory_clear(llama_get_memory(g_embed_ctx), true);
        llama_batch batch = llama_batch_get_one(tokens.data(), tokens.size());
        // llama.cpp's own batch validation marks every token as needing
        // output when embeddings are requested but none were explicitly
        // flagged (src/llama-batch.cpp), which is exactly the case here --
        // llama_batch_get_one leaves `logits` null.
        if (llama_decode(g_embed_ctx, batch) != 0) { continue; }
        const float* embd = llama_get_embeddings_seq(g_embed_ctx, 0);
        if (!embd) { continue; }

        double sum_sq = 0;
        for (int d = 0; d < n_embd; d++) { sum_sq += static_cast<double>(embd[d]) * embd[d]; }
        double norm = std::sqrt(sum_sq);
        out[i].resize(n_embd);
        for (int d = 0; d < n_embd; d++) { out[i][d] = norm > 0 ? static_cast<float>(embd[d] / norm) : 0.0f; }
    }
    return out;
}
#endif

struct EmbedInitWork {
    napi_async_work work = nullptr;
    napi_deferred deferred = nullptr;
    std::string model_path;
    int n_ctx = 512;
    int n_threads = 4;
    bool ok = false;
};

// llamaEmbedInit(configJson: string): Promise<boolean>
// config: { model_path, n_ctx, n_threads }
static napi_value LlamaEmbedInit(napi_env env, napi_callback_info info) {
    napi_value promise;
    auto* job = new EmbedInitWork();
    napi_create_promise(env, &job->deferred, &promise);
#ifndef LLAMA_STUB
    size_t argc = 1;
    napi_value args[1];
    napi_get_cb_info(env, info, &argc, args, nullptr, nullptr);

    size_t json_len = 0;
    napi_get_value_string_utf8(env, args[0], nullptr, 0, &json_len);
    std::string config_json(json_len, '\0');
    napi_get_value_string_utf8(env, args[0], config_json.data(), json_len + 1, &json_len);

    napi_value global, json_obj, parse_fn, config_val;
    napi_get_global(env, &global);
    napi_get_named_property(env, global, "JSON", &json_obj);
    napi_get_named_property(env, json_obj, "parse", &parse_fn);
    napi_value json_str;
    napi_create_string_utf8(env, config_json.c_str(), config_json.size(), &json_str);
    napi_call_function(env, json_obj, parse_fn, 1, &json_str, &config_val);

    job->model_path = json_string(env, config_val, "model_path");
    job->n_ctx = json_int(env, config_val, "n_ctx", 512);
    job->n_threads = json_int(env, config_val, "n_threads", 4);
#endif
    napi_value name;
    napi_create_string_utf8(env, "llamaEmbedInit", NAPI_AUTO_LENGTH, &name);
    napi_create_async_work(env, nullptr, name,
        [](napi_env, void* data) {
#ifndef LLAMA_STUB
            auto* j = static_cast<EmbedInitWork*>(data);
            std::lock_guard<std::mutex> lock(g_embed_mutex);
            j->ok = embed_load(j->model_path, j->n_ctx, j->n_threads);
#endif
        },
        [](napi_env env, napi_status, void* data) {
            auto* j = static_cast<EmbedInitWork*>(data);
            napi_value ok;
            napi_get_boolean(env, j->ok, &ok);
            napi_resolve_deferred(env, j->deferred, ok);
            napi_delete_async_work(env, j->work);
            delete j;
        },
        job, &job->work);
    napi_queue_async_work(env, job->work);
    return promise;
}

struct EmbedBatchWork {
    napi_async_work work = nullptr;
    napi_deferred deferred = nullptr;
    std::vector<std::string> texts;
    std::vector<std::vector<float>> vecs;
};

// llamaEmbedBatch(texts: string[]): Promise<number[][]>
// One L2-normalized vector per input text, in order (one longer than n_ctx
// from its first n_ctx tokens: embed_texts); a text that fails to embed
// (empty, decode error) comes back as an empty array --
// VeraEmbeddings.ets treats that element as "skip", never as a reason to
// fail the whole batch. The texts are copied on the UI thread, embedded on a
// worker, and turned back into arrays on the UI thread.
static napi_value LlamaEmbedBatch(napi_env env, napi_callback_info info) {
    napi_value promise;
    auto* job = new EmbedBatchWork();
    napi_create_promise(env, &job->deferred, &promise);
    size_t argc = 1;
    napi_value args[1];
    napi_get_cb_info(env, info, &argc, args, nullptr, nullptr);
    uint32_t n_texts = 0;
    napi_get_array_length(env, args[0], &n_texts);
    for (uint32_t i = 0; i < n_texts; i++) {
        napi_value item_val;
        napi_get_element(env, args[0], i, &item_val);
        size_t len = 0;
        napi_get_value_string_utf8(env, item_val, nullptr, 0, &len);
        std::string text(len, '\0');
        napi_get_value_string_utf8(env, item_val, text.data(), len + 1, &len);
        job->texts.push_back(text);
    }
    job->vecs.resize(job->texts.size());

    napi_value name;
    napi_create_string_utf8(env, "llamaEmbedBatch", NAPI_AUTO_LENGTH, &name);
    napi_create_async_work(env, nullptr, name,
        [](napi_env, void* data) {
#ifndef LLAMA_STUB
            auto* j = static_cast<EmbedBatchWork*>(data);
            std::lock_guard<std::mutex> lock(g_embed_mutex);
            j->vecs = embed_texts(j->texts);
#endif
        },
        [](napi_env env, napi_status, void* data) {
            auto* j = static_cast<EmbedBatchWork*>(data);
            napi_value out_array;
            napi_create_array_with_length(env, j->vecs.size(), &out_array);
            for (size_t i = 0; i < j->vecs.size(); i++) {
                napi_value vec_val;
                napi_create_array_with_length(env, j->vecs[i].size(), &vec_val);
                for (size_t d = 0; d < j->vecs[i].size(); d++) {
                    napi_value num_val;
                    napi_create_double(env, j->vecs[i][d], &num_val);
                    napi_set_element(env, vec_val, d, num_val);
                }
                napi_set_element(env, out_array, i, vec_val);
            }
            napi_resolve_deferred(env, j->deferred, out_array);
            napi_delete_async_work(env, j->work);
            delete j;
        },
        job, &job->work);
    napi_queue_async_work(env, job->work);
    return promise;
}

// llamaEmbedFree(): void -- waits for a load or batch in progress.
static napi_value LlamaEmbedFree(napi_env env, napi_callback_info info) {
#ifndef LLAMA_STUB
    std::lock_guard<std::mutex> lock(g_embed_mutex);
    if (g_embed_ctx) { llama_free(g_embed_ctx); g_embed_ctx = nullptr; }
    if (g_embed_model) { llama_model_free(g_embed_model); g_embed_model = nullptr; }
#endif
    napi_value undef;
    napi_get_undefined(env, &undef);
    return undef;
}

// llamaScanCorpus(query: number[], corpus: Float32Array, dimension: number, count: number): Float32Array
// Dot product of `query` (length `dimension`) against each of `count`
// `dimension`-wide rows of `corpus`, one score per row, in corpus order --
// the inner loop VeraSdkEmbeddingCache.ets's findSdkFunctionByEmbedding
// used to run itself, in ArkTS: ~584ms on-device for 16,511 x 768 (~12.7M
// multiply-adds), because an interpreted per-element loop over a plain
// number[] never vectorizes. Compiled C++ reading `corpus` directly out of
// the Float32Array's backing buffer (no copy) lets the compiler
// auto-vectorize the multiply-add; sorting the (small, 16,511-long) scores
// array stays in ArkTS, since that part was never the measured cost.
//
// `count` is passed explicitly rather than derived from the typed array's
// own reported length: a first version computed it as corpus_len/dimension
// from napi_get_typedarray_info's length output and crashed on-device
// (SIGSEGV reading past the real buffer) -- that length's units didn't
// match what was assumed here. The actual byte length of the backing
// ArrayBuffer (napi_get_arraybuffer_info, unambiguous) is used below only
// as a hard safety clamp, never as the primary source of `count`.
//
// Does not touch llama.h / the model at all -- pure NAPI + arithmetic, so
// unlike every function above it this one needs no LLAMA_STUB guard; it
// compiles and runs identically with or without llama.cpp present.
static napi_value LlamaScanCorpus(napi_env env, napi_callback_info info) {
    size_t argc = 4;
    napi_value args[4];
    napi_get_cb_info(env, info, &argc, args, nullptr, nullptr);
    if (argc < 4) {
        napi_value empty;
        napi_create_arraybuffer(env, 0, nullptr, &empty);
        napi_value empty_arr;
        napi_create_typedarray(env, napi_float32_array, 0, empty, 0, &empty_arr);
        return empty_arr;
    }

    double dimension_d = 0, count_d = 0;
    napi_get_value_double(env, args[2], &dimension_d);
    napi_get_value_double(env, args[3], &count_d);
    uint32_t dimension = dimension_d > 0 ? static_cast<uint32_t>(dimension_d) : 0;
    uint32_t requested_count = count_d > 0 ? static_cast<uint32_t>(count_d) : 0;

    uint32_t q_len = 0;
    napi_get_array_length(env, args[0], &q_len);
    std::vector<float> query(dimension, 0.0f);
    uint32_t q_n = q_len < dimension ? q_len : dimension;
    for (uint32_t d = 0; d < q_n; d++) {
        napi_value el;
        napi_get_element(env, args[0], d, &el);
        double v = 0;
        napi_get_value_double(env, el, &v);
        query[d] = static_cast<float>(v);
    }

    napi_typedarray_type type;
    size_t typedarray_len = 0;
    void* corpus_data = nullptr;
    napi_value src_arraybuffer;
    size_t byte_offset = 0;
    napi_get_typedarray_info(env, args[1], &type, &typedarray_len, &corpus_data, &src_arraybuffer, &byte_offset);
    const float* corpus = static_cast<const float*>(corpus_data);

    void* ab_data = nullptr;
    size_t ab_byte_len = 0;
    napi_get_arraybuffer_info(env, src_arraybuffer, &ab_data, &ab_byte_len);
    size_t safe_byte_len = byte_offset <= ab_byte_len ? (ab_byte_len - byte_offset) : 0;
    uint32_t max_count_from_buffer = dimension > 0
        ? static_cast<uint32_t>(safe_byte_len / (static_cast<size_t>(dimension) * sizeof(float)))
        : 0;

    uint32_t count = requested_count < max_count_from_buffer ? requested_count : max_count_from_buffer;
    if (corpus == nullptr || dimension == 0) { count = 0; }

    napi_value out_buffer;
    void* out_data = nullptr;
    napi_create_arraybuffer(env, static_cast<size_t>(count) * sizeof(float), &out_data, &out_buffer);
    float* scores = static_cast<float*>(out_data);

    for (uint32_t i = 0; i < count; i++) {
        const float* row = corpus + static_cast<size_t>(i) * dimension;
        float dot = 0.0f;
        for (uint32_t d = 0; d < dimension; d++) { dot += query[d] * row[d]; }
        scores[i] = dot;
    }

    napi_value out_array;
    napi_create_typedarray(env, napi_float32_array, count, out_buffer, 0, &out_array);
    return out_array;
}

// The on-device chat model (LocalModel.ets): a third model and context, of its own, kept for the process once loaded.
// Every call runs on a worker thread under g_chat_mutex, so a load, a request and a free never overlap and requests
// queue behind one another; the reply's pieces go back to ArkTS through a thread-safe function as they come.
// llama_chat.h is the generation itself, and is what tools/llama-chat-test runs on the host.
#ifndef LLAMA_STUB
static std::mutex g_chat_mutex;
static ChatSession g_chat;
static std::atomic<bool> g_chat_stop{false};
#endif

static std::string arg_string(napi_env env, napi_value value) {
    size_t len = 0;
    napi_get_value_string_utf8(env, value, nullptr, 0, &len);
    std::string out(len, '\0');
    napi_get_value_string_utf8(env, value, out.data(), len + 1, &len);
    return out;
}

static napi_value parse_json(napi_env env, const std::string& text) {
    napi_value global, json_obj, parse_fn, str, out;
    napi_get_global(env, &global);
    napi_get_named_property(env, global, "JSON", &json_obj);
    napi_get_named_property(env, json_obj, "parse", &parse_fn);
    napi_create_string_utf8(env, text.c_str(), text.size(), &str);
    if (napi_call_function(env, json_obj, parse_fn, 1, &str, &out) != napi_ok) {
        bool pending = false;
        napi_is_exception_pending(env, &pending);
        if (pending) { napi_value e; napi_get_and_clear_last_exception(env, &e); }
        napi_create_object(env, &out);
    }
    return out;
}

struct ChatInitWork {
    napi_async_work work = nullptr;
    napi_deferred deferred = nullptr;
    std::string model_path;
    // Name and path of each adapter, from the config's refine_path and repair_path.
    std::vector<std::pair<std::string, std::string>> adapters;
    int n_ctx = 16384;
    int n_threads = 4;
    bool ok = false;
};

// llamaChatInit(configJson: string): Promise<boolean> -- config: { model_path, n_ctx, n_threads, refine_path?, repair_path? }.
// Loads again only when the paths, context or threads differ from what is loaded. false when any of the files does not load.
static napi_value LlamaChatInit(napi_env env, napi_callback_info info) {
    napi_value promise;
    auto* job = new ChatInitWork();
    napi_create_promise(env, &job->deferred, &promise);
    size_t argc = 1;
    napi_value args[1];
    napi_get_cb_info(env, info, &argc, args, nullptr, nullptr);
#ifndef LLAMA_STUB
    if (argc >= 1) {
        napi_value config = parse_json(env, arg_string(env, args[0]));
        job->model_path = json_string(env, config, "model_path");
        job->n_ctx = json_int(env, config, "n_ctx", 16384);
        job->n_threads = json_int(env, config, "n_threads", 4);
        for (const char* adapter : {"refine", "repair"}) {
            std::string path = json_string(env, config, (std::string(adapter) + "_path").c_str());
            if (!path.empty()) { job->adapters.emplace_back(adapter, path); }
        }
    }
#endif
    napi_value name;
    napi_create_string_utf8(env, "llamaChatInit", NAPI_AUTO_LENGTH, &name);
    napi_create_async_work(env, nullptr, name,
        [](napi_env, void* data) {
#ifndef LLAMA_STUB
            auto* j = static_cast<ChatInitWork*>(data);
            static std::string loaded_key;
            std::string key = j->model_path + "|" + std::to_string(j->n_ctx) + "|" + std::to_string(j->n_threads);
            for (const auto& a : j->adapters) { key += "|" + a.first + "=" + a.second; }
            std::lock_guard<std::mutex> lock(g_chat_mutex);
            if (g_chat.loaded() && loaded_key == key) { j->ok = true; return; }
            j->ok = !j->model_path.empty() && g_chat.load(j->model_path, j->n_ctx, j->n_threads, j->adapters);
            loaded_key = j->ok ? key : "";
#endif
        },
        [](napi_env env, napi_status, void* data) {
            auto* j = static_cast<ChatInitWork*>(data);
            napi_value ok;
            napi_get_boolean(env, j->ok, &ok);
            napi_resolve_deferred(env, j->deferred, ok);
            napi_delete_async_work(env, j->work);
            delete j;
        },
        job, &job->work);
    napi_queue_async_work(env, job->work);
    return promise;
}

struct ChatRunWork {
    napi_async_work work = nullptr;
    napi_deferred deferred = nullptr;
    napi_threadsafe_function on_piece = nullptr;
#ifndef LLAMA_STUB
    ChatParams params;
    ChatResult result;
#endif
};

static void deliver_piece(napi_env env, napi_value callback, void*, void* data) {
    auto* piece = static_cast<std::string*>(data);
    if (env != nullptr && callback != nullptr) {
        napi_value str, undef, ignored;
        napi_create_string_utf8(env, piece->c_str(), piece->size(), &str);
        napi_get_undefined(env, &undef);
        napi_call_function(env, undef, callback, 1, &str, &ignored);
        bool pending = false;
        napi_is_exception_pending(env, &pending);
        if (pending) { napi_value e; napi_get_and_clear_last_exception(env, &e); }
    }
    delete piece;
}

static void set_number(napi_env env, napi_value obj, const char* key, double v) {
    napi_value n;
    napi_create_double(env, v, &n);
    napi_set_named_property(env, obj, key, n);
}

static void set_string(napi_env env, napi_value obj, const char* key, const std::string& v) {
    napi_value s;
    napi_create_string_utf8(env, v.c_str(), v.size(), &s);
    napi_set_named_property(env, obj, key, s);
}

// llamaChatRun(paramsJson: string, onPiece: (piece: string) => void): Promise<{text, finish, error, inputTokens,
// cachedTokens, outputTokens, prefillMs, decodeMs}> -- params: { prompt (already in the chat template), max_tokens,
// temperature, top_p, seed, adapter? ('refine' or 'repair'; '' or none for the model alone) }. The text in the result is the whole reply; the pieces are only for showing progress,
// and one may arrive after the promise has settled.
static napi_value LlamaChatRun(napi_env env, napi_callback_info info) {
    napi_value promise;
    auto* job = new ChatRunWork();
    napi_create_promise(env, &job->deferred, &promise);
    size_t argc = 2;
    napi_value args[2];
    napi_get_cb_info(env, info, &argc, args, nullptr, nullptr);
#ifndef LLAMA_STUB
    if (argc >= 1) {
        napi_value params = parse_json(env, arg_string(env, args[0]));
        job->params.prompt = json_string(env, params, "prompt");
        job->params.adapter = json_string(env, params, "adapter");
        job->params.max_tokens = json_int(env, params, "max_tokens", 2048);
        job->params.temperature = static_cast<float>(json_double(env, params, "temperature", 0.2));
        job->params.top_p = static_cast<float>(json_double(env, params, "top_p", 0.95));
        job->params.seed = static_cast<uint32_t>(json_int(env, params, "seed", 42));
    }
#endif
#ifndef LLAMA_STUB
    // Cleared here, not by the worker: a stop that comes after this call but before the worker starts must still hold.
    g_chat_stop.store(false);
#endif
    napi_value name;
    napi_create_string_utf8(env, "llamaChatRun", NAPI_AUTO_LENGTH, &name);
    napi_valuetype cb_type = napi_undefined;
    if (argc >= 2) { napi_typeof(env, args[1], &cb_type); }
    if (cb_type == napi_function) {
        napi_create_threadsafe_function(env, args[1], nullptr, name, 0, 1, nullptr, nullptr, nullptr, deliver_piece,
                                        &job->on_piece);
    }
    napi_create_async_work(env, nullptr, name,
        [](napi_env, void* data) {
#ifndef LLAMA_STUB
            auto* j = static_cast<ChatRunWork*>(data);
            std::lock_guard<std::mutex> lock(g_chat_mutex);
            napi_threadsafe_function tsfn = j->on_piece;
            j->result = g_chat.run(j->params, [tsfn](const std::string& piece) {
                if (tsfn != nullptr) { napi_call_threadsafe_function(tsfn, new std::string(piece), napi_tsfn_nonblocking); }
            }, g_chat_stop);
#endif
        },
        [](napi_env env, napi_status, void* data) {
            auto* j = static_cast<ChatRunWork*>(data);
            napi_value out;
            napi_create_object(env, &out);
#ifndef LLAMA_STUB
            const ChatResult& r = j->result;
            set_string(env, out, "text", r.text);
            set_string(env, out, "finish", r.finish);
            set_string(env, out, "error", r.error);
            set_number(env, out, "inputTokens", r.input_tokens);
            set_number(env, out, "cachedTokens", r.cached_tokens);
            set_number(env, out, "outputTokens", r.output_tokens);
            set_number(env, out, "prefillMs", r.prefill_ms);
            set_number(env, out, "decodeMs", r.decode_ms);
#else
            set_string(env, out, "text", "");
            set_string(env, out, "finish", "error");
            set_string(env, out, "error", "this build has no llama.cpp");
#endif
            if (j->on_piece != nullptr) { napi_release_threadsafe_function(j->on_piece, napi_tsfn_release); }
            napi_resolve_deferred(env, j->deferred, out);
            napi_delete_async_work(env, j->work);
            delete j;
        },
        job, &job->work);
    napi_queue_async_work(env, job->work);
    return promise;
}

// llamaChatStop(): void -- ends the reply being written (its finish is "cancelled"); a request still waiting is not
// touched, LocalModel.ets drops those itself.
static napi_value LlamaChatStop(napi_env env, napi_callback_info info) {
#ifndef LLAMA_STUB
    g_chat_stop.store(true);
#endif
    napi_value undef;
    napi_get_undefined(env, &undef);
    return undef;
}

// llamaChatFree(): void -- waits for the request in progress.
static napi_value LlamaChatFree(napi_env env, napi_callback_info info) {
#ifndef LLAMA_STUB
    g_chat_stop.store(true);
    std::lock_guard<std::mutex> lock(g_chat_mutex);
    g_chat.unload();
#endif
    napi_value undef;
    napi_get_undefined(env, &undef);
    return undef;
}

// llamaBuildInfo(): string
// "stub" when the module was built without llama.cpp, otherwise "llama.cpp "
// and the commit it was built from -- so the app can say plainly that model
// support is missing instead of failing every load in silence.
static napi_value LlamaBuildInfo(napi_env env, napi_callback_info info) {
    napi_value result;
#ifdef LLAMA_STUB
    const char *text = "stub";
#elif defined(VERA_LLAMA_COMMIT)
    const char *text = "llama.cpp " VERA_LLAMA_COMMIT;
#else
    const char *text = "llama.cpp";
#endif
    napi_create_string_utf8(env, text, NAPI_AUTO_LENGTH, &result);
    return result;
}

// Module registration
static napi_value Init(napi_env env, napi_value exports) {
    napi_property_descriptor desc[] = {
        {"llamaEmbedInit", nullptr, LlamaEmbedInit, nullptr, nullptr, nullptr, napi_default, nullptr},
        {"llamaEmbedBatch", nullptr, LlamaEmbedBatch, nullptr, nullptr, nullptr, napi_default, nullptr},
        {"llamaEmbedFree", nullptr, LlamaEmbedFree, nullptr, nullptr, nullptr, napi_default, nullptr},
        {"llamaScanCorpus", nullptr, LlamaScanCorpus, nullptr, nullptr, nullptr, napi_default, nullptr},
        {"llamaBuildInfo", nullptr, LlamaBuildInfo, nullptr, nullptr, nullptr, napi_default, nullptr},
        {"llamaChatInit", nullptr, LlamaChatInit, nullptr, nullptr, nullptr, napi_default, nullptr},
        {"llamaChatRun", nullptr, LlamaChatRun, nullptr, nullptr, nullptr, napi_default, nullptr},
        {"llamaChatStop", nullptr, LlamaChatStop, nullptr, nullptr, nullptr, napi_default, nullptr},
        {"llamaChatFree", nullptr, LlamaChatFree, nullptr, nullptr, nullptr, napi_default, nullptr},
    };
    napi_define_properties(env, exports, sizeof(desc) / sizeof(desc[0]), desc);
    return exports;
}

EXTERN_C_START
static napi_module g_module = {
    .nm_version = 1,
    .nm_flags = 0,
    .nm_filename = nullptr,
    .nm_register_func = Init,
    .nm_modname = "llama",
    .nm_priv = nullptr,
    .reserved = {0},
};

__attribute__((constructor)) void RegisterModule(void) {
    napi_module_register(&g_module);
}
EXTERN_C_END
