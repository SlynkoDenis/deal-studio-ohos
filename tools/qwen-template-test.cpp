// Host tests for the native Qwen template/parser (local_chat.cpp). No llama.cpp/model needed.
#define VERA_LLAMA_STUB 1
#include "../entry/src/main/cpp/local_chat.cpp"

#include <cstdio>
#include <cstdlib>
#include <iostream>

static int failures = 0;
#define CHECK(cond, what) do { if (!(cond)) { std::fprintf(stderr, "FAIL: %s\n", what); failures++; } } while (0)

int main()
{
    LocalModelSpec q25;
    q25.template_name = "qwen2.5";
    LocalModelSpec q35;
    q35.template_name = "qwen3.5";

    ojson msgs = ojson::array({
        {{"role", "system"}, {"content", "S"}},
        {{"role", "user"}, {"content", "U"}}
    });
    CHECK(RenderPrompt(q25, msgs, nullptr) ==
        "<|im_start|>system\nS<|im_end|>\n<|im_start|>user\nU<|im_end|>\n<|im_start|>assistant\n",
        "qwen2.5 prompt");

    ojson tools = ojson::array({{
        {"type", "function"},
        {"function", {{"name", "web_search"}, {"parameters", {{"type", "object"}, {"properties", {{"query", {{"type", "string"}}}, {"n", {{"type", "integer"}}}}}}}}}
    }});
    Reply plain = ParseReply(q25, "  {\"holes\": {}}\n", nullptr);
    CHECK(plain.content == "  {\"holes\": {}}\n" && plain.calls.empty(), "qwen2.5 plain reply");
    Reply broken = ParseReply(q25, "a <tool_call>{nope</tool_call> b", nullptr);
    CHECK(broken.calls.empty() && broken.content == "a <tool_call>{nope</tool_call> b", "qwen2.5 broken call stays text");
    Reply call = ParseReply(q25, "Looking.\n<tool_call>\n{\"name\": \"web_search\", \"arguments\": {\"query\": \"x\"}}\n</tool_call>", &tools);
    CHECK(call.calls.size() == 1 && call.calls[0].first == "web_search", "qwen2.5 call parsed");
    CHECK(ShownSoFar("Hello <tool") == 6, "shown partial tag");
    CHECK(ShownSoFar("a < b") == 5, "shown less-than");

    ojson m35 = ojson::array({
        {{"role", "system"}, {"content", " S\n"}},
        {{"role", "user"}, {"content", "U "}}
    });
    CHECK(RenderPrompt(q35, m35, nullptr) ==
        "<|im_start|>system\nS<|im_end|>\n<|im_start|>user\nU<|im_end|>\n<|im_start|>assistant\n<think>\n\n</think>\n\n",
        "qwen3.5 prompt");
    ojson m35tools = ojson::array({
        {{"role", "system"}, {"content", "S"}},
        {{"role", "user"}, {"content", "U"}},
        {{"role", "assistant"}, {"content", ""}, {"tool_calls", ojson::array({{
            {"id", "c1"}, {"type", "function"},
            {"function", {{"name", "web_search"}, {"arguments", "{\"query\": \"x\", \"n\": 3, \"deep\": true, \"f\": {\"a\": 1}}"}}}
        }})}},
        {{"role", "tool"}, {"tool_call_id", "c1"}, {"content", "T1"}}
    });
    std::string p35 = RenderPrompt(q35, m35tools, &tools);
    CHECK(p35.find("<parameter=deep>\nTrue\n</parameter>") != std::string::npos, "qwen3.5 python bool");
    CHECK(p35.find("<parameter=f>\n{\"a\": 1}\n</parameter>") != std::string::npos, "qwen3.5 python object");
    Reply r35 = ParseReply(q35,
        "Looking.\n\n<tool_call>\n<function=web_search>\n<parameter=query>\n42\n</parameter>\n<parameter=n>\n3\n</parameter>\n<parameter=deep>\nTrue\n</parameter>\n</function>\n</tool_call>",
        &tools);
    CHECK(r35.content == "Looking.", "qwen3.5 content trimmed");
    CHECK(r35.calls.size() == 1 && r35.calls[0].first == "web_search", "qwen3.5 call parsed");
    if (r35.calls.size() == 1) {
        CHECK(r35.calls[0].second.find("\"query\":\"42\"") != std::string::npos, "string parameter kept string");
        CHECK(r35.calls[0].second.find("\"n\":3") != std::string::npos, "number parameter");
        CHECK(r35.calls[0].second.find("\"deep\":true") != std::string::npos, "bool parameter");
    }
    Reply cut = ParseReply(q35, "Looking.\n\n<tool_call>\n<function=web_search>\n<parameter=query>\nMercedes", &tools);
    CHECK(cut.calls.empty() && cut.content == "Looking.\n\n<tool_call>\n<function=web_search>\n<parameter=query>\nMercedes", "unfinished call stays text");

    std::printf(failures ? "qwen-template native: %d failures\n" : "qwen-template native: ok\n", failures);
    return failures ? 1 : 0;
}
