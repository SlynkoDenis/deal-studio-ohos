#include "local_chat.h"

#include <algorithm>
#include <atomic>
#include <cctype>
#include <chrono>
#include <cmath>
#include <cstdlib>
#include <cstring>
#include <mutex>
#include <random>
#include <regex>
#include <sstream>
#include <stdexcept>
#include <thread>

#include <nlohmann/json.hpp>

#ifndef VERA_LLAMA_STUB
#include "llama_chat.h"
#endif

using ojson = nlohmann::ordered_json;

namespace {

std::string Text(dealer_str s)
{
    if (s.ptr == nullptr || s.len == 0) {
        return {};
    }
    return std::string(reinterpret_cast<const char *>(s.ptr), s.len);
}

dealer_str S(const std::string &s)
{
    return dealer_str{reinterpret_cast<const uint8_t *>(s.data()), s.size()};
}

std::string PyJson(const ojson &value)
{
    if (value.is_null()) {
        return "null";
    }
    if (value.is_boolean()) {
        return value.get<bool>() ? "true" : "false";
    }
    if (value.is_number_integer() || value.is_number_unsigned()) {
        return value.dump();
    }
    if (value.is_number_float()) {
        return value.dump();
    }
    if (value.is_string()) {
        return value.dump();
    }
    if (value.is_array()) {
        std::string out = "[";
        bool first = true;
        for (const auto &item : value) {
            if (!first) { out += ", "; }
            first = false;
            out += PyJson(item);
        }
        return out + "]";
    }
    if (value.is_object()) {
        std::string out = "{";
        bool first = true;
        for (auto it = value.begin(); it != value.end(); ++it) {
            if (!first) { out += ", "; }
            first = false;
            out += ojson(it.key()).dump() + ": " + PyJson(it.value());
        }
        return out + "}";
    }
    return "null";
}

std::string PyStrip(const std::string &s)
{
    auto trim = [](unsigned char c) {
        return c <= 0x20 || (c >= 0x1c && c <= 0x1f) || c == 0x85;
    };
    size_t a = 0, b = s.size();
    while (a < b && trim(static_cast<unsigned char>(s[a]))) { a++; }
    while (b > a && trim(static_cast<unsigned char>(s[b - 1]))) { b--; }
    return s.substr(a, b - a);
}

std::string PyValue(const ojson &v)
{
    if (v.is_null()) { return "None"; }
    if (v.is_string()) { return v.get<std::string>(); }
    if (v.is_boolean()) { return v.get<bool>() ? "True" : "False"; }
    if (v.is_number()) { return v.dump(); }
    return PyJson(v);
}

std::string GetText(const ojson &m, const char *key)
{
    auto it = m.find(key);
    return it != m.end() && it->is_string() ? it->get<std::string>() : "";
}

std::string Role(const ojson &m)
{
    return GetText(m, "role");
}

const ojson *ToolCallsOf(const ojson &m)
{
    auto it = m.find("tool_calls");
    return it != m.end() && it->is_array() ? &*it : nullptr;
}

ojson ArgumentsOf(const ojson &fn)
{
    auto it = fn.find("arguments");
    if (it == fn.end()) { return nullptr; }
    if (it->is_string()) {
        try {
            return ojson::parse(it->get<std::string>());
        } catch (...) {
            return *it;
        }
    }
    return *it;
}

std::string StripThinkAnswer(const std::string &reply)
{
    std::string lead = reply;
    size_t a = 0;
    while (a < lead.size() && std::isspace(static_cast<unsigned char>(lead[a]))) { a++; }
    lead.erase(0, a);
    const std::string open = "<think>";
    const std::string close = "</think>";
    if (lead.rfind(open, 0) == 0) {
        size_t end = lead.find(close);
        if (end != std::string::npos) {
            size_t at = end + close.size();
            while (at < lead.size() && lead[at] == '\n') { at++; }
            return lead.substr(at);
        }
    }
    return reply;
}

int AnswerStart(const std::string &reply)
{
    size_t i = 0;
    while (i < reply.size() && (reply[i] == ' ' || reply[i] == '\n' || reply[i] == '\r' || reply[i] == '\t')) { i++; }
    std::string lead = reply.substr(i);
    if (lead.empty()) { return -1; }
    const std::string open = "<think>";
    const std::string close = "</think>";
    if (lead.rfind(open, 0) != 0) {
        for (size_t k = 1; k <= std::min(open.size(), lead.size()); k++) {
            if (open.rfind(lead.substr(0, k), 0) == 0) { return -1; }
        }
        return 0;
    }
    size_t at = reply.find(close, i);
    if (at == std::string::npos) { return -1; }
    at += close.size();
    while (at < reply.size() && reply[at] == '\n') { at++; }
    return at < reply.size() ? static_cast<int>(at) : -1;
}

int ShownSoFar(const std::string &reply)
{
    const std::string call_open = "<tool_call>";
    size_t open = reply.find(call_open);
    if (open != std::string::npos) { return static_cast<int>(open); }
    for (size_t keep = std::min(call_open.size() - 1, reply.size()); keep > 0; keep--) {
        if (call_open.compare(0, keep, reply, reply.size() - keep, keep) == 0) {
            return static_cast<int>(reply.size() - keep);
        }
    }
    return static_cast<int>(reply.size());
}

struct Reply {
    std::string content;
    std::vector<std::pair<std::string, std::string>> calls;
};

Reply ParseQwenReply(const std::string &reply)
{
    Reply out;
    std::string rest;
    size_t at = 0;
    const std::string open = "<tool_call>";
    const std::string close = "</tool_call>";
    while (at < reply.size()) {
        size_t o = reply.find(open, at);
        if (o == std::string::npos) {
            rest += reply.substr(at);
            break;
        }
        size_t c = reply.find(close, o + open.size());
        size_t end = c == std::string::npos ? reply.size() : c + close.size();
        std::string body = PyStrip(reply.substr(o + open.size(), (c == std::string::npos ? reply.size() : c) - (o + open.size())));
        bool ok = false;
        std::string name;
        std::string args = "{}";
        try {
            ojson obj = ojson::parse(body);
            if (obj.is_object() && obj.contains("name") && obj["name"].is_string() && !obj["name"].get<std::string>().empty()) {
                name = obj["name"].get<std::string>();
                if (obj.contains("arguments")) {
                    const auto &a = obj["arguments"];
                    if (a.is_string()) {
                        args = a.get<std::string>();
                    } else if (!a.is_null()) {
                        args = a.dump();
                    }
                }
                ok = true;
            }
        } catch (...) {
        }
        rest += reply.substr(at, o - at);
        if (ok) {
            out.calls.emplace_back(name, args);
        } else {
            rest += reply.substr(o, end - o);
        }
        at = end;
    }
    out.content = !out.calls.empty() ? PyStrip(rest) : rest;
    return out;
}

std::string ParamType(const ojson *tools, const std::string &fn_name, const std::string &key)
{
    if (tools == nullptr) { return {}; }
    for (const auto &raw : *tools) {
        if (!raw.is_object()) { continue; }
        const ojson &fn = raw.contains("function") ? raw["function"] : raw;
        if (!fn.is_object() || !fn.contains("name") || !fn["name"].is_string() || fn["name"].get<std::string>() != fn_name) { continue; }
        if (!fn.contains("parameters") || !fn["parameters"].is_object()) { return {}; }
        const auto &params = fn["parameters"];
        if (!params.contains("properties") || !params["properties"].is_object()) { return {}; }
        const auto &props = params["properties"];
        if (!props.contains(key) || !props[key].is_object()) { return {}; }
        const auto &t = props[key];
        if (t.contains("type") && t["type"].is_string()) { return t["type"].get<std::string>(); }
        return {};
    }
    return {};
}

ojson ReadValue(const std::string &raw, const std::string &type)
{
    if (type == "string") { return raw; }
    if (raw == "True" || raw == "False") { return raw == "True"; }
    if (raw == "None") { return nullptr; }
    try { return ojson::parse(raw); } catch (...) { return raw; }
}

bool ReadCall35(const std::string &body, const ojson *tools, std::pair<std::string, std::string> &out)
{
    std::smatch head;
    const std::string prefix = "<function=";
    if (body.rfind(prefix, 0) != 0) { return false; }
    size_t close = body.find('>');
    if (close == std::string::npos) { return false; }
    std::string head_name = body.substr(prefix.size(), close - prefix.size());
    if (head_name.empty() || head_name.find('\n') != std::string::npos) { return false; }
    for (char &c : head_name) { if (c == '\r' || c == '\n') { return false; } }
    std::string name = PyStrip(head_name);
    if (name.empty()) { return false; }
    size_t fn_end = body.find("</function>");
    if (fn_end == std::string::npos) { return false; }
    std::string inner = body.substr(0, fn_end);
    ojson args = ojson::object();
    size_t at = 0;
    int read = 0;
    int opens = 0;
    const std::string p_open = "<parameter=";
    const std::string p_close = "</parameter>";
    while (true) {
        size_t start = inner.find(p_open, at);
        if (start == std::string::npos) { break; }
        opens++;
        size_t tag_end = inner.find('>', start + p_open.size());
        if (tag_end == std::string::npos) { return false; }
        std::string key = inner.substr(start + p_open.size(), tag_end - (start + p_open.size()));
        size_t value_start = tag_end + 1;
        if (value_start < inner.size() && inner[value_start] == '\n') { value_start++; }
        size_t end = inner.find(p_close, value_start);
        if (end == std::string::npos) { return false; }
        std::string value = inner.substr(value_start, end - value_start);
        if (!value.empty() && value.back() == '\n') { value.pop_back(); }
        size_t after = end + p_close.size();
        if (after < inner.size() && inner[after] == '\n') { after++; }
        at = after;
        std::string key_trim = PyStrip(key);
        if (key_trim.empty()) { return false; }
        args[key_trim] = ReadValue(value, ParamType(tools, name, key_trim));
        read++;
    }
    if (opens != read) { return false; }
    out = {name, args.dump()};
    return true;
}

Reply ParseQwen35Reply(const std::string &raw, const ojson *tools)
{
    std::string written = StripThinkAnswer(raw);
    Reply out;
    std::string rest;
    size_t at = 0;
    const std::string open = "<tool_call>";
    const std::string close = "</tool_call>";
    while (at < written.size()) {
        size_t o = written.find(open, at);
        if (o == std::string::npos) {
            rest += written.substr(at);
            break;
        }
        size_t c = written.find(close, o + open.size());
        size_t end = c == std::string::npos ? written.size() : c + close.size();
        std::string body = PyStrip(written.substr(o + open.size(), (c == std::string::npos ? written.size() : c) - (o + open.size())));
        std::pair<std::string, std::string> call;
        bool ok = ReadCall35(body, tools, call);
        rest += written.substr(at, o - at);
        if (ok) {
            out.calls.push_back(call);
        } else {
            rest += written.substr(o, end - o);
        }
        at = end;
    }
    out.content = !out.calls.empty() ? PyStrip(rest) : rest;
    return out;
}

std::string DefaultSystem()
{
    return "You are Qwen, created by Alibaba Cloud. You are a helpful assistant.";
}

std::string RenderQwenPrompt(const ojson &messages, const ojson *tools)
{
    const std::string IM_START = "<|im_start|>";
    const std::string IM_END = "<|im_end|>";
    const std::string TOOLS_HEAD = "\n\n# Tools\n\nYou may call one or more functions to assist with the user query.\n\n"
        "You are provided with function signatures within <tools></tools> XML tags:\n<tools>";
    const std::string TOOLS_TAIL = "\n</tools>\n\nFor each function call, return a json object with function name and arguments "
        "within <tool_call></tool_call> XML tags:\n<tool_call>\n{\"name\": <function-name>, \"arguments\": <args-json-object>}\n"
        "</tool_call>" + IM_END + "\n";
    const std::string CALL_OPEN = "<tool_call>";
    const std::string CALL_CLOSE = "</tool_call>";
    std::string out;
    bool firstIsSystem = messages.is_array() && !messages.empty() && Role(messages[0]) == "system";
    if (tools != nullptr && !tools->empty()) {
        out += IM_START + "system\n";
        out += firstIsSystem ? GetText(messages[0], "content") : DefaultSystem();
        out += TOOLS_HEAD;
        for (const auto &tool : *tools) { out += "\n" + PyJson(tool); }
        out += TOOLS_TAIL;
    } else if (firstIsSystem) {
        out += IM_START + "system\n" + GetText(messages[0], "content") + IM_END + "\n";
    } else {
        out += IM_START + "system\n" + DefaultSystem() + IM_END + "\n";
    }
    for (size_t i = 0; i < messages.size(); i++) {
        const auto &m = messages[i];
        std::string r = Role(m);
        const ojson *calls = ToolCallsOf(m);
        size_t call_count = calls == nullptr ? 0 : calls->size();
        if (r == "user" || (r == "system" && i > 0) || (r == "assistant" && call_count == 0)) {
            out += IM_START + r + "\n" + GetText(m, "content") + IM_END + "\n";
        } else if (r == "assistant") {
            out += IM_START + r;
            std::string content = GetText(m, "content");
            if (!content.empty()) { out += "\n" + content; }
            for (const auto &raw : *calls) {
                const ojson &fn = raw.contains("function") ? raw["function"] : raw;
                ojson args = ArgumentsOf(fn);
                out += "\n" + CALL_OPEN + "\n{\"name\": \"" + GetText(fn, "name") + "\", \"arguments\": " + PyJson(args) + "}\n" + CALL_CLOSE;
            }
            out += IM_END + "\n";
        } else if (r == "tool") {
            if (i == 0 || Role(messages[i - 1]) != "tool") { out += IM_START + "user"; }
            out += "\n<tool_response>\n" + GetText(m, "content") + "\n</tool_response>";
            if (i == messages.size() - 1 || Role(messages[i + 1]) != "tool") { out += IM_END + "\n"; }
        }
    }
    out += IM_START + "assistant\n";
    return out;
}

int LastQuery(const ojson &messages)
{
    for (int i = static_cast<int>(messages.size()) - 1; i >= 0; i--) {
        const auto &m = messages[static_cast<size_t>(i)];
        if (Role(m) != "user") { continue; }
        std::string c = PyStrip(GetText(m, "content"));
        const std::string close = "</tool_response>";
        if (!(c.rfind("<tool_response>", 0) == 0 && c.size() >= close.size() && c.substr(c.size() - close.size()) == close)) {
            return i;
        }
    }
    return -1;
}

std::string RenderQwen35Prompt(const ojson &messages, const ojson *tools)
{
    const std::string IM_START = "<|im_start|>";
    const std::string IM_END = "<|im_end|>";
    const std::string TOOLS_HEAD = "# Tools\n\nYou have access to the following functions:\n\n<tools>";
    const std::string TOOLS_TAIL = "\n</tools>\n\nIf you choose to call a function ONLY reply in the following format with NO "
        "suffix:\n\n<tool_call>\n<function=example_function_name>\n<parameter=example_parameter_1>\nvalue_1\n</parameter>\n"
        "<parameter=example_parameter_2>\nThis is the value for the second parameter\nthat can span\nmultiple lines\n"
        "</parameter>\n</function>\n</tool_call>\n\n<IMPORTANT>\nReminder:\n- Function calls MUST follow the specified format: "
        "an inner <function=...></function> block must be nested within <tool_call></tool_call> XML tags\n- Required "
        "parameters MUST be specified\n- You may provide optional reasoning for your function call in natural language "
        "BEFORE the function call, but NOT after\n- If there is no function call available, answer the question like normal "
        "with your current knowledge and do not tell the user about function calls\n</IMPORTANT>";
    const std::string THINK_OPEN = "<think>";
    const std::string THINK_CLOSE = "</think>";
    const std::string CALL_OPEN = "<tool_call>";
    const std::string CALL_CLOSE = "</tool_call>";
    std::string out;
    bool firstIsSystem = messages.is_array() && !messages.empty() && Role(messages[0]) == "system";
    if (tools != nullptr && !tools->empty()) {
        out += IM_START + "system\n" + TOOLS_HEAD;
        for (const auto &tool : *tools) { out += "\n" + PyJson(tool); }
        out += TOOLS_TAIL;
        if (firstIsSystem) {
            std::string system = PyStrip(GetText(messages[0], "content"));
            if (!system.empty()) { out += "\n\n" + system; }
        }
        out += IM_END + "\n";
    } else if (firstIsSystem) {
        out += IM_START + "system\n" + PyStrip(GetText(messages[0], "content")) + IM_END + "\n";
    }
    int query = LastQuery(messages);
    for (size_t i = 0; i < messages.size(); i++) {
        const auto &m = messages[i];
        std::string r = Role(m);
        std::string content = PyStrip(GetText(m, "content"));
        if (r == "system") {
            if (i > 0) { out += IM_START + "system\n" + GetText(m, "content") + IM_END + "\n"; }
        } else if (r == "user") {
            out += IM_START + "user\n" + content + IM_END + "\n";
        } else if (r == "assistant") {
            std::string reasoning;
            if (m.contains("reasoning_content") && m["reasoning_content"].is_string()) {
                reasoning = m["reasoning_content"].get<std::string>();
            } else if (content.find(THINK_CLOSE) != std::string::npos) {
                std::string before = content.substr(0, content.find(THINK_CLOSE));
                while (!before.empty() && before.back() == '\n') { before.pop_back(); }
                size_t p = before.rfind(THINK_OPEN);
                if (p != std::string::npos) { reasoning = before.substr(p + THINK_OPEN.size()); }
                while (!reasoning.empty() && reasoning.front() == '\n') { reasoning.erase(0, 1); }
                content = content.substr(content.rfind(THINK_CLOSE) + THINK_CLOSE.size());
                while (!content.empty() && content.front() == '\n') { content.erase(0, 1); }
            }
            reasoning = PyStrip(reasoning);
            if (static_cast<int>(i) > query) {
                out += IM_START + "assistant\n" + THINK_OPEN + "\n" + reasoning + "\n" + THINK_CLOSE + "\n\n" + content;
            } else {
                out += IM_START + "assistant\n" + content;
            }
            const ojson *calls = ToolCallsOf(m);
            if (calls != nullptr) {
                int cidx = 0;
                for (const auto &raw : *calls) {
                    const ojson &fn = raw.contains("function") ? raw["function"] : raw;
                    std::string lead = cidx > 0 ? "\n" : (!PyStrip(content).empty() ? "\n\n" : "");
                    out += lead + CALL_OPEN + "\n<function=" + GetText(fn, "name") + ">\n";
                    ojson args = ArgumentsOf(fn);
                    if (args.is_object()) {
                        for (auto it = args.begin(); it != args.end(); ++it) {
                            out += "<parameter=" + it.key() + ">\n" + PyValue(it.value()) + "\n</parameter>\n";
                        }
                    }
                    out += "</function>\n" + CALL_CLOSE;
                    cidx++;
                }
            }
            out += IM_END + "\n";
        } else if (r == "tool") {
            if (i > 0 && Role(messages[i - 1]) != "tool") { out += IM_START + "user"; }
            out += "\n<tool_response>\n" + content + "\n</tool_response>";
            if (i == messages.size() - 1 || Role(messages[i + 1]) != "tool") { out += IM_END + "\n"; }
        }
    }
    out += IM_START + "assistant\n" + THINK_OPEN + "\n\n" + THINK_CLOSE + "\n\n";
    return out;
}

bool IsQwen35(const std::string &name)
{
    return name == "qwen3.5";
}

std::string RenderPrompt(const LocalModelSpec &spec, const ojson &messages, const ojson *tools)
{
    return IsQwen35(spec.template_name) ? RenderQwen35Prompt(messages, tools) : RenderQwenPrompt(messages, tools);
}

Reply ParseReply(const LocalModelSpec &spec, const std::string &raw, const ojson *tools)
{
    return IsQwen35(spec.template_name) ? ParseQwen35Reply(raw, tools) : ParseQwenReply(raw);
}

ojson DealerMessages(const dealer_chat_request &req)
{
    ojson messages = ojson::array();
    std::string system = Text(req.context.system);
    if (!system.empty()) {
        messages.push_back({{"role", "system"}, {"content", system}});
    }
    for (size_t i = 0; i < req.context.message_count; i++) {
        const auto &m = req.context.messages[i];
        if (m.kind == DEALER_CONTEXT_MESSAGE_USER) {
            std::string content;
            for (size_t k = 0; k < m.data.user.content.count; k++) {
                const auto &part = m.data.user.content.items[k];
                if (part.kind == DEALER_CONTENT_TEXT) { content += Text(part.data); }
            }
            messages.push_back({{"role", "user"}, {"content", content}});
        } else if (m.kind == DEALER_CONTEXT_MESSAGE_ASSISTANT) {
            ojson msg = ojson::object();
            msg["role"] = "assistant";
            std::string content;
            std::string reasoning;
            ojson calls = ojson::array();
            for (size_t k = 0; k < m.data.assistant.block_count; k++) {
                const auto &b = m.data.assistant.blocks[k];
                if (b.kind == DEALER_ASSISTANT_BLOCK_CONTENT && b.data.content.kind == DEALER_CONTENT_TEXT) {
                    content += Text(b.data.content.data);
                } else if (b.kind == DEALER_ASSISTANT_BLOCK_REASONING) {
                    reasoning += Text(b.data.reasoning);
                } else if (b.kind == DEALER_ASSISTANT_BLOCK_TOOL_CALL) {
                    ojson fn = ojson::object();
                    fn["name"] = Text(b.data.tool_call.name);
                    fn["arguments"] = Text(b.data.tool_call.arguments_json);
                    ojson call = ojson::object();
                    call["id"] = Text(b.data.tool_call.id);
                    call["type"] = "function";
                    call["function"] = fn;
                    calls.push_back(call);
                }
            }
            msg["content"] = content;
            if (!reasoning.empty()) { msg["reasoning_content"] = reasoning; }
            if (!calls.empty()) { msg["tool_calls"] = calls; }
            messages.push_back(msg);
        } else if (m.kind == DEALER_CONTEXT_MESSAGE_TOOL_RESULT) {
            std::string content;
            for (size_t k = 0; k < m.data.tool_result.content.count; k++) {
                const auto &part = m.data.tool_result.content.items[k];
                if (part.kind == DEALER_CONTENT_TEXT) { content += Text(part.data); }
            }
            if (m.data.tool_result.is_error) { content = "Tool error: " + content; }
            ojson msg = ojson::object();
            msg["role"] = "tool";
            msg["tool_call_id"] = Text(m.data.tool_result.call_id);
            msg["content"] = content;
            messages.push_back(msg);
        }
    }
    return messages;
}

ojson DealerTools(const dealer_tool_definitions &defs)
{
    ojson tools = ojson::array();
    for (size_t i = 0; i < defs.count; i++) {
        const auto &d = defs.items[i];
        std::string schema = Text(d.input_schema_json);
        ojson params = ojson::object();
        if (!schema.empty()) {
            try { params = ojson::parse(schema); } catch (...) { params = ojson::object(); }
        }
        ojson fn = ojson::object();
        fn["name"] = Text(d.name);
        fn["description"] = Text(d.description);
        fn["parameters"] = params;
        ojson tool = ojson::object();
        tool["type"] = "function";
        tool["function"] = fn;
        tools.push_back(tool);
    }
    return tools;
}

struct Options {
    float temperature = 0.2f;
    float top_p = 0.95f;
    int max_tokens = 4096;
    uint32_t seed = 42;
    std::string adapter;
    std::string tool_choice;
    bool tools_callable = true;
};

Options ReadOptions(const std::string &json)
{
    Options o;
    o.seed = static_cast<uint32_t>(std::random_device{}() % 2147483647U);
    if (json.empty()) { return o; }
    try {
        ojson j = ojson::parse(json);
        if (!j.is_object()) { return o; }
        if (j.contains("temperature") && j["temperature"].is_number()) { o.temperature = j["temperature"].get<float>(); }
        if (j.contains("top_p") && j["top_p"].is_number()) { o.top_p = j["top_p"].get<float>(); }
        if (j.contains("max_tokens") && j["max_tokens"].is_number()) { o.max_tokens = std::max(1, static_cast<int>(std::llround(j["max_tokens"].get<double>()))); }
        if (j.contains("seed") && j["seed"].is_number()) { o.seed = static_cast<uint32_t>(j["seed"].get<double>()); }
        if (j.contains("local_adapter") && j["local_adapter"].is_string()) { o.adapter = j["local_adapter"].get<std::string>(); }
        if (j.contains("tool_choice")) {
            if (j["tool_choice"].is_string()) { o.tool_choice = j["tool_choice"].get<std::string>(); }
        }
        o.tools_callable = o.tool_choice != "none";
    } catch (...) {
    }
    return o;
}

void SetError(dealer_instance *instance, uint8_t **error, const std::string &message)
{
    if (error == nullptr) { return; }
    *error = nullptr;
    if (instance == nullptr) { return; }
    uint8_t *buf = nullptr;
    if (instance->vtable->allocate(instance, message.size() + 1, &buf) == DEALER_API_OK && buf != nullptr) {
        std::memcpy(buf, message.c_str(), message.size() + 1);
        *error = buf;
    }
}

bool emitter_cancelled(const std::function<bool()> &cancelled)
{
    return cancelled && cancelled();
}

}  // namespace

struct LocalRuntime::Impl {
    LocalModelSpec spec;
    std::timed_mutex gate;
    bool loaded = false;
#ifndef VERA_LLAMA_STUB
    ChatSession session;
#endif
    explicit Impl(LocalModelSpec s) : spec(std::move(s)) {}

    bool EnsureLoaded(std::string &why)
    {
        if (loaded) { return true; }
        if (spec.model_path.empty()) { why = "no on-device model configured"; return false; }
#ifndef VERA_LLAMA_STUB
        if (!session.load(spec.model_path, spec.n_ctx, spec.n_threads, spec.adapters)) {
            why = "the on-device model did not load";
            return false;
        }
        loaded = true;
        return true;
#else
        why = "this build has no llama.cpp";
        return false;
#endif
    }

    void UnloadLocked()
    {
#ifndef VERA_LLAMA_STUB
        session.unload();
#endif
        loaded = false;
    }

    bool Lock(const std::function<bool()> &cancelled)
    {
        for (;;) {
            if (cancelled && cancelled()) { return false; }
            if (gate.try_lock_for(std::chrono::milliseconds(20))) { return true; }
        }
    }
};

LocalRuntime::LocalRuntime(LocalModelSpec spec) : impl_(new Impl(std::move(spec))) {}
LocalRuntime::~LocalRuntime()
{
    if (impl_) {
        std::unique_lock<std::timed_mutex> lock(impl_->gate);
        impl_->UnloadLocked();
    }
}

void LocalRuntime::Unload()
{
    std::unique_lock<std::timed_mutex> lock(impl_->gate);
    impl_->UnloadLocked();
}

std::string LocalRuntime::RunDirect(const std::string &request_json,
    const std::function<void(const std::string &)> &on_piece,
    const std::function<bool()> &cancelled)
{
    ojson out = ojson::object();
    auto fail = [&](const std::string &why, bool is_cancel = false) {
        out["text"] = "";
        out["content"] = "";
        out["finish"] = is_cancel ? "cancelled" : "error";
        out["error"] = why;
        out["inputTokens"] = 0;
        out["cachedTokens"] = 0;
        out["outputTokens"] = 0;
        out["prefillMs"] = 0.0;
        out["decodeMs"] = 0.0;
        out["toolCalls"] = ojson::array();
        return out.dump();
    };
    try {
        ojson req = ojson::parse(request_json);
        ojson messages = req.value("messages", ojson::array());
        ojson tools = req.value("tools", ojson::array());
        bool has_tools = tools.is_array() && !tools.empty();
        const ojson *tools_ptr = has_tools ? &tools : nullptr;
        Options opts = ReadOptions(request_json);
        if (req.contains("adapter") && req["adapter"].is_string()) { opts.adapter = req["adapter"].get<std::string>(); }
        std::string prompt = RenderPrompt(impl_->spec, messages, tools_ptr);
        if (!impl_->Lock(cancelled)) { return fail("cancelled", true); }
        std::unique_lock<std::timed_mutex> lock(impl_->gate, std::adopt_lock);
        std::string why;
        if (!impl_->EnsureLoaded(why)) { return fail(why); }
#ifndef VERA_LLAMA_STUB
        ChatParams params;
        params.prompt = prompt;
        params.adapter = opts.adapter;
        params.max_tokens = opts.max_tokens;
        params.temperature = opts.temperature;
        params.top_p = opts.top_p;
        params.seed = opts.seed;
        std::string written;
        int start = -1;
        int shown = 0;
        bool started = false;
        ChatResult result = impl_->session.run(params, [&](const std::string &piece) {
            if (emitter_cancelled(cancelled)) { return; }
            written += piece;
            if (!started) {
                start = IsQwen35(impl_->spec.template_name) ? AnswerStart(written) : 0;
                if (start < 0) { return; }
                shown = start;
                started = true;
            }
            int up_to = ShownSoFar(written);
            if (up_to > shown && on_piece) {
                on_piece(written.substr(static_cast<size_t>(shown), static_cast<size_t>(up_to - shown)));
            }
            if (up_to > shown) { shown = up_to; }
        }, [&]() { return cancelled && cancelled(); });
        if (result.finish == "error") { return fail(result.error); }
        if (result.finish == "cancelled") { return fail("cancelled", true); }
        Reply parsed = ParseReply(impl_->spec, result.text, tools_ptr);
        std::string content = parsed.content;
        if (!(has_tools && opts.tools_callable) && !parsed.calls.empty()) {
            parsed.calls.clear();
            content = IsQwen35(impl_->spec.template_name) ? StripThinkAnswer(result.text) : result.text;
        }
        std::string before;
        if (start >= 0 && shown >= start) {
            before = written.substr(static_cast<size_t>(start), static_cast<size_t>(shown - start));
        }
        if (on_piece && content.size() > before.size() && content.compare(0, before.size(), before) == 0) {
            on_piece(content.substr(before.size()));
        }
        ojson calls = ojson::array();
        for (const auto &c : parsed.calls) {
            calls.push_back({{"name", c.first}, {"arguments", c.second}});
        }
        out["text"] = result.text;
        out["content"] = content;
        out["finish"] = result.finish;
        out["error"] = "";
        out["inputTokens"] = result.input_tokens;
        out["cachedTokens"] = result.cached_tokens;
        out["outputTokens"] = result.output_tokens;
        out["prefillMs"] = result.prefill_ms;
        out["decodeMs"] = result.decode_ms;
        out["toolCalls"] = calls;
        return out.dump();
#else
        (void)prompt;
        (void)tools_ptr;
        return fail("this build has no llama.cpp");
#endif
    } catch (const std::exception &e) {
        return fail(e.what());
    }
}

dealer_status LocalRuntime::Stream(dealer_instance *instance, const dealer_chat_request *request,
    dealer_cancel *cancel, dealer_chat_event_visitor visit, uint8_t **error)
{
    auto cancelled = [&]() {
        return cancel != nullptr && instance != nullptr && instance->vtable->is_cancelled(instance, cancel) != 0;
    };
    if (cancelled()) { return DEALER_API_CANCELLED; }
    std::string options = Text(request->options_json);
    Options opts = ReadOptions(options);
    if (request->max_output_tokens > 0 && (options.empty() || options.find("\"max_tokens\"") == std::string::npos)) {
        opts.max_tokens = static_cast<int>(request->max_output_tokens);
    }
    ojson messages = DealerMessages(*request);
    ojson tools = DealerTools(request->tools);
    const ojson *tools_ptr = !tools.empty() ? &tools : nullptr;
    bool tools_callable = tools_ptr != nullptr && opts.tools_callable;
    std::string prompt = RenderPrompt(impl_->spec, messages, tools_ptr);

    if (!impl_->Lock(cancelled)) { return DEALER_API_CANCELLED; }
    std::unique_lock<std::timed_mutex> lock(impl_->gate, std::adopt_lock);
    std::string why;
    if (!impl_->EnsureLoaded(why)) {
        SetError(instance, error, why);
        return DEALER_API_ERROR;
    }

    struct Emitter {
        dealer_instance *instance = nullptr;
        dealer_chat_event_visitor visit{};
        int32_t status = DEALER_API_OK;
        size_t next_index = 0;
        bool content_open = false;
        size_t content_index = 0;

        dealer_status Emit(const dealer_chat_event &event)
        {
            if (status != DEALER_API_OK) { return status; }
            if (visit.visit == nullptr) { return status; }
            status = visit.visit(instance, visit.user_data, &event);
            return status;
        }
        dealer_status StartContent()
        {
            if (content_open) { return status; }
            content_open = true;
            content_index = next_index++;
            dealer_chat_event event{};
            event.kind = DEALER_CHAT_EVENT_START;
            event.data.start.index = content_index;
            event.data.start.block.kind = DEALER_ASSISTANT_BLOCK_CONTENT;
            std::string empty;
            event.data.start.block.data.content = {DEALER_CONTENT_TEXT, S(empty), {}};
            return Emit(event);
        }
        dealer_status Text(const std::string &piece)
        {
            if (piece.empty()) { return status; }
            if (StartContent() != DEALER_API_OK) { return status; }
            dealer_chat_event event{};
            event.kind = DEALER_CHAT_EVENT_DELTA;
            event.data.delta.index = content_index;
            event.data.delta.kind = DEALER_CHAT_DELTA_TEXT;
            event.data.delta.text = S(piece);
            return Emit(event);
        }
        dealer_status EndContent()
        {
            if (!content_open) { return status; }
            content_open = false;
            dealer_chat_event event{};
            event.kind = DEALER_CHAT_EVENT_END;
            event.data.end.index = content_index;
            return Emit(event);
        }
    } emitter;
    emitter.instance = instance;
    emitter.visit = visit;

    std::string written;
    int start = -1;
    int shown = 0;
    bool started = false;
    auto on_piece = [&](const std::string &piece) {
        if (emitter.status != DEALER_API_OK) { return; }
        if (cancelled()) { emitter.status = DEALER_API_CANCELLED; return; }
        written += piece;
        if (!started) {
            start = IsQwen35(impl_->spec.template_name) ? AnswerStart(written) : 0;
            if (start < 0) { return; }
            shown = start;
            started = true;
        }
        int up_to = ShownSoFar(written);
        if (up_to > shown) {
            emitter.Text(written.substr(static_cast<size_t>(shown), static_cast<size_t>(up_to - shown)));
            shown = up_to;
        }
    };

#ifndef VERA_LLAMA_STUB
    ChatParams params;
    params.prompt = prompt;
    params.adapter = opts.adapter;
    params.max_tokens = opts.max_tokens;
    params.temperature = opts.temperature;
    params.top_p = opts.top_p;
    params.seed = opts.seed;
    ChatResult result = impl_->session.run(params, on_piece, cancelled);
    if (cancelled() || result.finish == "cancelled") { return DEALER_API_CANCELLED; }
    if (result.finish == "error") {
        SetError(instance, error, result.error);
        return DEALER_API_ERROR;
    }
    if (emitter.status != DEALER_API_OK) { return emitter.status; }
    Reply parsed = ParseReply(impl_->spec, result.text, tools_ptr);
    std::string content = parsed.content;
    if (!tools_callable && !parsed.calls.empty()) {
        parsed.calls.clear();
        content = IsQwen35(impl_->spec.template_name) ? StripThinkAnswer(result.text) : result.text;
    }
    std::string before;
    if (start >= 0 && shown >= start) {
        before = written.substr(static_cast<size_t>(start), static_cast<size_t>(shown - start));
    }
    if (content.size() > before.size() && content.compare(0, before.size(), before) == 0) {
        emitter.Text(content.substr(before.size()));
    }
    if (emitter.EndContent() != DEALER_API_OK) { return emitter.status; }
    static std::atomic<uint64_t> call_counter{0};
    uint64_t serial = ++call_counter;
    for (size_t i = 0; i < parsed.calls.size(); i++) {
        std::string id = "call_local_" + std::to_string(serial) + "_" + std::to_string(i);
        size_t index = emitter.next_index++;
        dealer_chat_event start_event{};
        start_event.kind = DEALER_CHAT_EVENT_START;
        start_event.data.start.index = index;
        start_event.data.start.block.kind = DEALER_ASSISTANT_BLOCK_TOOL_CALL;
        start_event.data.start.block.data.tool_call = {S(id), S(parsed.calls[i].first)};
        if (emitter.Emit(start_event) != DEALER_API_OK) { return emitter.status; }
        dealer_chat_event delta_event{};
        delta_event.kind = DEALER_CHAT_EVENT_DELTA;
        delta_event.data.delta.index = index;
        delta_event.data.delta.kind = DEALER_CHAT_DELTA_TOOL_ARGUMENTS;
        delta_event.data.delta.text = S(parsed.calls[i].second);
        if (emitter.Emit(delta_event) != DEALER_API_OK) { return emitter.status; }
        dealer_chat_event end_event{};
        end_event.kind = DEALER_CHAT_EVENT_END;
        end_event.data.end.index = index;
        if (emitter.Emit(end_event) != DEALER_API_OK) { return emitter.status; }
    }
    dealer_chat_event usage_event{};
    usage_event.kind = DEALER_CHAT_EVENT_USAGE;
    usage_event.data.usage.input_tokens = static_cast<uint64_t>(std::max(0, result.input_tokens));
    usage_event.data.usage.output_tokens = static_cast<uint64_t>(std::max(0, result.output_tokens));
    usage_event.data.usage.total_tokens = static_cast<uint64_t>(std::max(0, result.input_tokens + result.output_tokens));
    usage_event.data.usage.cache_read_tokens = static_cast<uint64_t>(std::max(0, result.cached_tokens));
    usage_event.data.usage.present = DEALER_USAGE_INPUT_TOKENS | DEALER_USAGE_OUTPUT_TOKENS | DEALER_USAGE_TOTAL_TOKENS |
        DEALER_USAGE_CACHE_READ_TOKENS;
    if (emitter.Emit(usage_event) != DEALER_API_OK) { return emitter.status; }
    dealer_chat_event finished{};
    finished.kind = DEALER_CHAT_EVENT_FINISHED;
    finished.data.finished.reason = !parsed.calls.empty() ? DEALER_FINISH_TOOL_CALLS :
        (result.finish == "length" ? DEALER_FINISH_LENGTH : DEALER_FINISH_STOP);
    std::string metadata = "{}";
    finished.data.finished.metadata_json = S(metadata);
    if (emitter.Emit(finished) != DEALER_API_OK) { return emitter.status; }
    return DEALER_API_OK;
#else
    (void)prompt;
    (void)tools_ptr;
    (void)tools_callable;
    SetError(instance, error, "this build has no llama.cpp");
    return DEALER_API_ERROR;
#endif
}
