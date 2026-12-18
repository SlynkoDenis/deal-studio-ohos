#!/usr/bin/env python3
"""The prompts transformers renders for chat examples, for offline harness checks of the training data.

    python qwen-template-render.py TEMPLATE IN.jsonl OUT.jsonl [LIMIT]

Each example is rendered as vera-tuning's train/prepare.py renders it for training: every message but the last (the
answer), tool calls' arguments as objects, with the generation prompt. `answer` is what the model was trained to write
after it: the whole example rendered, less the prompt and the closing <|im_end|>. Needs transformers (vera-tuning's .venv
has it).
"""
import json
import sys

from transformers.utils.chat_template_utils import render_jinja_template


def as_objects(messages):
    out = []
    for m in messages:
        m = dict(m)
        if m.get('tool_calls'):
            calls = []
            for c in m['tool_calls']:
                f = dict(c['function'])
                if isinstance(f.get('arguments'), str):
                    f['arguments'] = json.loads(f['arguments'])
                calls.append({'type': 'function', 'function': f})
            m['tool_calls'] = calls
            m['content'] = m.get('content') or ''
        out.append(m)
    return out


def main():
    template, src, dst = sys.argv[1:4]
    limit = int(sys.argv[4]) if len(sys.argv) > 4 else 0
    chat_template = open(template, encoding='utf-8').read()
    n = 0
    with open(dst, 'w', encoding='utf-8') as out:
        for line in open(src, encoding='utf-8'):
            row = json.loads(line)
            messages = row['messages'][:-1]
            tools = row.get('tools') or None
            prompt = render_jinja_template([as_objects(messages)], tools=tools,
                                           chat_template=chat_template, add_generation_prompt=True)[0][0]
            full = render_jinja_template([as_objects(row['messages'])], tools=tools, chat_template=chat_template)[0][0]
            answer = full[len(prompt):] if full.startswith(prompt) else None
            if answer is not None and '<|im_end|>' in answer:
                answer = answer[:answer.rindex('<|im_end|>')]
            out.write(json.dumps({'messages': messages, 'tools': tools, 'prompt': prompt, 'answer': answer,
                                  'last': row['messages'][-1]}, ensure_ascii=False) + '\n')
            n += 1
            if limit and n >= limit:
                break


if __name__ == '__main__':
    main()
