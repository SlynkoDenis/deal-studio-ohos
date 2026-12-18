// One chat model and its context, for the on-device model that answers the app's chat-completions requests in place of
// the cloud (LocalModel.ets). Plain C++ over the llama.cpp C API, no NAPI: napi_llama.cpp is only the glue, and
// tools/llama-chat-test runs this same file on the host against a real GGUF.
//
// The prompt arrives already rendered in the model's chat template (local_chat.cpp), so this knows nothing of
// messages or tools. What it does know:
//   - the context is kept between calls, and a prompt that begins like the last one (the same system prompt, the same
//     program) decodes only the tokens after the part they share. A model with recurrent layers (Qwen3.5: three in four
//     of its layers) cannot take its state back to an earlier token, so every kBatch tokens of a prompt its recurrent
//     state is copied aside (a checkpoint, as llama-server keeps them) and the shared part is kept up to the last
//     checkpoint inside it;
//   - a reply is handed out in pieces that are whole UTF-8 characters, never a split one;
//   - a prompt with no room left for an answer is refused, not cut;
//   - a request may name one of the LoRA adapters loaded beside the model ("refine", "repair"), or none. What the context holds was
//     computed with the adapter that was on, so another one starts the prompt from its beginning.
// Not thread-safe: the caller serialises run(), load() and unload(). stop is read between tokens.
#pragma once

#include <algorithm>
#include <atomic>
#include <chrono>
#include <cstdint>
#include <cstddef>
#include <functional>
#include <string>
#include <utility>
#include <vector>

#include "llama.h"

struct ChatParams {
    std::string prompt;
    std::string adapter;  // the name of an adapter given to load(), empty for the model alone
    int max_tokens = 2048;
    float temperature = 0.2f;
    float top_p = 0.95f;
    uint32_t seed = 42;
};

struct ChatResult {
    std::string text;
    int input_tokens = 0;
    int cached_tokens = 0;  // of input_tokens, how many were already in the context
    int output_tokens = 0;
    std::string finish;     // "stop", "length", "cancelled" or "error"
    std::string error;
    double prefill_ms = 0;
    double decode_ms = 0;
};

// How many leading bytes of `s` end on a whole UTF-8 character: a token can end in the middle of one.
inline size_t utf8_complete_prefix(const std::string& s) {
    size_t n = s.size();
    // Walk back over at most three continuation bytes to the lead byte of the last character.
    size_t i = n;
    int back = 0;
    while (i > 0 && back < 4) {
        unsigned char c = static_cast<unsigned char>(s[i - 1]);
        if ((c & 0xC0) != 0x80) {
            size_t need = c < 0x80 ? 1 : (c & 0xE0) == 0xC0 ? 2 : (c & 0xF0) == 0xE0 ? 3 : (c & 0xF8) == 0xF0 ? 4 : 1;
            return (n - (i - 1)) >= need ? n : i - 1;
        }
        i--;
        back++;
    }
    return n;
}

class ChatSession {
public:
    ~ChatSession() { unload(); }

    bool loaded() const { return ctx_ != nullptr; }
    int n_ctx() const { return ctx_ ? static_cast<int>(llama_n_ctx(ctx_)) : 0; }
    /** The model has recurrent layers, so a shared beginning is kept only up to a checkpoint (see keep_prefix). */
    bool recurrent() const { return recurrent_; }
    static constexpr int kBatch = 512;

    /** An adapter loaded beside the model: the name a request asks for it by, and its GGUF. */
    using AdapterFile = std::pair<std::string, std::string>;

    /** false, with nothing loaded, when the model or any of the adapters does not load: half of what was asked for answers wrongly. */
    bool load(const std::string& path, int n_ctx, int n_threads, const std::vector<AdapterFile>& adapters = {}) {
        unload();
        auto mp = llama_model_default_params();
        mp.n_gpu_layers = 0;
        model_ = llama_model_load_from_file(path.c_str(), mp);
        if (!model_) { return false; }
        auto cp = llama_context_default_params();
        cp.n_ctx = n_ctx;
        cp.n_batch = kBatch;
        cp.n_threads = n_threads;
        cp.n_threads_batch = n_threads;
        ctx_ = llama_init_from_model(model_, cp);
        if (!ctx_) { llama_model_free(model_); model_ = nullptr; return false; }
        for (const auto& a : adapters) {
            // Freed with the model. It is refused here when it was made for another architecture or other layer sizes.
            llama_adapter_lora* lora = llama_adapter_lora_init(model_, a.second.c_str());
            if (!lora) { unload(); return false; }
            adapters_.emplace_back(a.first, lora);
        }
        recurrent_ = llama_model_is_recurrent(model_) || llama_model_is_hybrid(model_);
        return true;
    }

    void unload() {
        if (ctx_) { llama_free(ctx_); ctx_ = nullptr; }
        if (model_) { llama_model_free(model_); model_ = nullptr; }
        adapters_.clear();
        adapter_.clear();
        cached_.clear();
        checkpoints_.clear();
    }

    /** How many checkpoints are held and their bytes in all, for the host test. */
    size_t checkpoint_count() const { return checkpoints_.size(); }
    size_t checkpoint_bytes() const {
        size_t n = 0;
        for (const auto& c : checkpoints_) { n += c.data.size(); }
        return n;
    }

    ChatResult run(const ChatParams& p, const std::function<void(const std::string&)>& on_piece,
                   const std::atomic<bool>& stop) {
        return run(p, on_piece, [&stop]() { return stop.load(); });
    }

    ChatResult run(const ChatParams& p, const std::function<void(const std::string&)>& on_piece,
                   const std::function<bool()>& stop) {
        ChatResult r;
        if (!ctx_) { return fail(r, "the model is not loaded"); }
        std::string wrong = use_adapter(p.adapter);
        if (!wrong.empty()) { return fail(r, wrong); }
        const llama_vocab* vocab = llama_model_get_vocab(model_);
        auto t0 = std::chrono::steady_clock::now();

        // parse_special: the template's <|im_start|> and friends are single tokens. No BOS: Qwen's template has none.
        int n = -llama_tokenize(vocab, p.prompt.c_str(), static_cast<int32_t>(p.prompt.size()), nullptr, 0, false, true);
        if (n <= 0) { return fail(r, "the prompt could not be tokenized"); }
        std::vector<llama_token> tokens(n);
        llama_tokenize(vocab, p.prompt.c_str(), static_cast<int32_t>(p.prompt.size()), tokens.data(), n, false, true);
        r.input_tokens = n;
        int ctx_len = n_ctx();
        if (n >= ctx_len) {
            return fail(r, "the request is " + std::to_string(n) + " tokens, the model's context " + std::to_string(ctx_len));
        }
        int budget = std::min(p.max_tokens > 0 ? p.max_tokens : ctx_len, ctx_len - n);

        // Keep what the context already holds of this prompt; at least the last token is decoded again for its logits.
        size_t keep = 0;
        while (keep < cached_.size() && keep < tokens.size() && cached_[keep] == tokens[keep]) { keep++; }
        if (keep == tokens.size()) { keep--; }
        llama_memory_t mem = llama_get_memory(ctx_);
        keep = keep_prefix(mem, keep);
        cached_.resize(keep);
        r.cached_tokens = static_cast<int>(keep);

        // In batches ending on whole multiples of kBatch, so a checkpoint falls at the same places in every prompt.
        for (size_t at = keep; at < tokens.size();) {
            if (stop()) { r.finish = "cancelled"; return r; }
            size_t end = std::min(tokens.size(), (at / kBatch + 1) * kBatch);
            int len = static_cast<int>(end - at);
            llama_batch batch = llama_batch_get_one(tokens.data() + at, len);
            if (llama_decode(ctx_, batch) != 0) {
                llama_memory_clear(mem, true);
                cached_.clear();
                checkpoints_.clear();
                return fail(r, "the prompt could not be decoded");
            }
            cached_.insert(cached_.end(), tokens.begin() + at, tokens.begin() + end);
            at = end;
            if (recurrent_ && end % kBatch == 0 && end < tokens.size()) { save_checkpoint(end); }
        }
        auto t1 = std::chrono::steady_clock::now();
        r.prefill_ms = std::chrono::duration<double, std::milli>(t1 - t0).count();

        llama_sampler* smpl = make_sampler(p);
        std::string pending;  // bytes of a character not yet whole
        r.finish = "length";
        for (int i = 0; i < budget; i++) {
            if (stop()) { r.finish = "cancelled"; break; }
            llama_token tok = llama_sampler_sample(smpl, ctx_, -1);
            llama_sampler_accept(smpl, tok);
            if (llama_vocab_is_eog(vocab, tok)) { r.finish = "stop"; break; }
            char buf[256];
            int len = llama_token_to_piece(vocab, tok, buf, sizeof(buf), 0, false);
            if (len > 0) {
                pending.append(buf, static_cast<size_t>(len));
                size_t whole = utf8_complete_prefix(pending);
                if (whole > 0) {
                    std::string piece = pending.substr(0, whole);
                    pending.erase(0, whole);
                    r.text += piece;
                    on_piece(piece);
                }
            }
            r.output_tokens++;
            llama_batch next = llama_batch_get_one(&tok, 1);
            if (llama_decode(ctx_, next) != 0) {
                llama_memory_clear(mem, true);
                cached_.clear();
                checkpoints_.clear();
                llama_sampler_free(smpl);
                return fail(r, "decoding stopped after " + std::to_string(r.output_tokens) + " tokens");
            }
            cached_.push_back(tok);
        }
        if (!pending.empty()) { r.text += pending; on_piece(pending); }
        llama_sampler_free(smpl);
        r.decode_ms = std::chrono::duration<double, std::milli>(std::chrono::steady_clock::now() - t1).count();
        return r;
    }

private:
    // At most this many checkpoints, ~19 MB each for Qwen3.5-0.8B. A full list lets go of the one whose going leaves the
    // smallest gap between its neighbours, so they stay spread over the whole prompt: the newest is never let go.
    static constexpr size_t kMaxCheckpoints = 12;

    struct Checkpoint {
        size_t n = 0;               // tokens the state has read
        std::vector<uint8_t> data;  // the recurrent state alone (LLAMA_STATE_SEQ_FLAGS_PARTIAL_ONLY)
    };

    // Puts the named adapter on (none for an empty name), in place of the one that is on; "" or why not.
    std::string use_adapter(const std::string& name) {
        if (name == adapter_) { return ""; }
        llama_adapter_lora* lora = nullptr;
        for (const auto& a : adapters_) {
            if (a.first == name) { lora = a.second; }
        }
        if (!name.empty() && !lora) { return "there is no adapter named " + name; }
        float scale = 1.0f;
        if (llama_set_adapters_lora(ctx_, lora ? &lora : nullptr, lora ? 1 : 0, lora ? &scale : nullptr) != 0) {
            // What is on is not known any more: the next request sets it again, from the beginning.
            adapter_ = "?";
            forget();
            return "the adapter " + name + " could not be put on";
        }
        adapter_ = name;
        forget();
        return "";
    }

    // Lets go of all the context holds.
    void forget() {
        llama_memory_clear(llama_get_memory(ctx_), true);
        cached_.clear();
        checkpoints_.clear();
    }

    void save_checkpoint(size_t n) {
        Checkpoint c;
        c.n = n;
        size_t size = llama_state_seq_get_size_ext(ctx_, 0, LLAMA_STATE_SEQ_FLAGS_PARTIAL_ONLY);
        c.data.resize(size);
        if (llama_state_seq_get_data_ext(ctx_, c.data.data(), size, 0, LLAMA_STATE_SEQ_FLAGS_PARTIAL_ONLY) != size) {
            return;
        }
        checkpoints_.push_back(std::move(c));
        if (checkpoints_.size() > kMaxCheckpoints) {
            size_t drop = 0, gap = SIZE_MAX;
            for (size_t i = 0; i + 1 < checkpoints_.size(); i++) {
                size_t g = checkpoints_[i + 1].n - (i > 0 ? checkpoints_[i - 1].n : 0);
                if (g < gap) { gap = g; drop = i; }
            }
            checkpoints_.erase(checkpoints_.begin() + static_cast<long>(drop));
        }
    }

    // Takes the context back to `keep` tokens, or as near below as it can go; returns how many it kept.
    size_t keep_prefix(llama_memory_t mem, size_t keep) {
        if (!recurrent_) {
            if (llama_memory_seq_rm(mem, 0, static_cast<llama_pos>(keep), -1)) { return keep; }
            llama_memory_clear(mem, true);
            return 0;
        }
        // The recurrent state cannot be cut back: it is put back from the last checkpoint at or before `keep`, and the
        // attention layers' cache is cut there. Nothing to cut when the prompt goes on from all that is held.
        if (keep == cached_.size() && keep > 0) { return keep; }
        while (!checkpoints_.empty() && checkpoints_.back().n > keep) { checkpoints_.pop_back(); }
        while (!checkpoints_.empty()) {
            const Checkpoint& c = checkpoints_.back();
            if (llama_state_seq_set_data_ext(ctx_, c.data.data(), c.data.size(), 0, LLAMA_STATE_SEQ_FLAGS_PARTIAL_ONLY) ==
                    c.data.size() &&
                llama_memory_seq_rm(mem, 0, static_cast<llama_pos>(c.n), -1)) {
                return c.n;
            }
            checkpoints_.pop_back();
        }
        llama_memory_clear(mem, true);
        return 0;
    }

    static ChatResult& fail(ChatResult& r, const std::string& why) {
        r.finish = "error";
        r.error = why;
        return r;
    }

    static llama_sampler* make_sampler(const ChatParams& p) {
        llama_sampler* s = llama_sampler_chain_init(llama_sampler_chain_default_params());
        if (p.temperature <= 0.0f) {
            llama_sampler_chain_add(s, llama_sampler_init_greedy());
        } else {
            llama_sampler_chain_add(s, llama_sampler_init_top_k(40));
            llama_sampler_chain_add(s, llama_sampler_init_top_p(p.top_p, 1));
            llama_sampler_chain_add(s, llama_sampler_init_temp(p.temperature));
            llama_sampler_chain_add(s, llama_sampler_init_dist(p.seed));
        }
        return s;
    }

    llama_model* model_ = nullptr;
    llama_context* ctx_ = nullptr;
    std::vector<std::pair<std::string, llama_adapter_lora*>> adapters_;  // freed with model_
    std::string adapter_;              // the one that is on, empty for none
    std::vector<llama_token> cached_;  // the tokens the context holds, in order
    bool recurrent_ = false;           // the model has recurrent layers: see keep_prefix
    std::vector<Checkpoint> checkpoints_;  // of cached_, in order
};
