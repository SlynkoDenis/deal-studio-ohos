"""Measure the archived 22-question request on one persistent Rust process."""

from argparse import ArgumentParser
from hashlib import file_digest
import json
from math import ceil
import os
from pathlib import Path
from statistics import median
import subprocess
from time import perf_counter_ns

from prepare import ARCHIVE, verify_digest


def digest(path):
    with path.open("rb") as stream:
        return file_digest(stream, "sha256").hexdigest()


def benchmark(runner, bundle, prepared):
    manifest = json.loads((ARCHIVE / "manifest.json").read_bytes())["benchmark"]
    raw = (prepared / "request22.json").read_bytes()
    request_sha = manifest["request_sha256"]
    verify_digest("request22.json", raw, request_sha)
    request = json.loads(raw)
    questions = request["questions"]
    reference = (prepared / "saved-jev.json").read_bytes()
    verify_digest("saved-jev.json", reference, manifest["saved_jev_sha256"])
    saved = json.loads(reference)
    if (request_sha != saved["sha256"] or len(questions) != manifest["questions"]
            or questions.keys() != saved["answers"].keys()):
        raise ValueError("The 22-question request and its saved answers do not match")

    env = os.environ | {"RAYON_NUM_THREADS": "8", "VECLIB_MAXIMUM_THREADS": "1"}
    reply = None
    samples = []
    with subprocess.Popen([runner, bundle], text=True, encoding="utf-8",
                          stdin=subprocess.PIPE, stdout=subprocess.PIPE, env=env) as worker:
        ready = json.loads(worker.stdout.readline())
        if ready.get("kind") != "ready" or not ready.get("ready") or ready.get("protocol") != 1:
            raise ValueError("Expected a Rust protocol 1 ready frame")
        for index in range(31):
            frame = json.dumps({"id": str(index), "request": request}, ensure_ascii=False) + "\n"
            start = perf_counter_ns()
            worker.stdin.write(frame)
            worker.stdin.flush()
            line = worker.stdout.readline()
            wall_ms = (perf_counter_ns() - start) / 1e6
            result = json.loads(line)
            if result.get("kind") != "result" or result.get("id") != str(index):
                raise ValueError(f"Unexpected result frame for call {index}")
            response = result["response"]
            answers = response["answers"]
            if answers.keys() != questions.keys():
                raise ValueError(f"Wrong answer keys for call {index}")
            for key, question in questions.items():
                answer = answers[key]
                if (answer.get("type") != question["type"] or question["type"] != "choice"
                        or answer.get("choice") not in question["criteria"]):
                    raise ValueError(f"Invalid typed answer for {key} on call {index}")
            if reply is not None and response != reply:
                raise ValueError(f"Rust reply changed on call {index}")
            reply = response
            samples.append({"wall_ms": wall_ms, "rust_ms": result["inference_ms"]})
        worker.stdin.close()
        if worker.wait(timeout=15):
            raise ValueError("The Rust process exited with an error")

    warm = sorted(sample["wall_ms"] for sample in samples[1:])
    model = json.loads((bundle / "model.json").read_bytes())
    return {
        "request_sha256": request_sha,
        "questions": len(questions),
        "calls": len(samples),
        "runner_sha256": digest(runner),
        "model_manifest_sha256": digest(bundle / "model.json"),
        "asset_sha256": model["asset_sha256"],
        "startup_ms": ready["startup_ms"],
        "first_call": samples[0],
        "warm_p50_ms": median(warm),
        "warm_p95_ms": warm[ceil(0.95 * len(warm)) - 1],
        "raw_warm": samples[1:],
        "saved_jev_agreement": {
            "matched": sum(
                answer["choice"] == saved["answers"][key]["choice"]
                for key, answer in reply["answers"].items()
            ),
            "total": len(questions),
        },
        "reply": reply,
    }


def main():
    parser = ArgumentParser(description=__doc__)
    parser.add_argument("runner", type=Path)
    parser.add_argument("bundle", type=Path)
    parser.add_argument("prepared", type=Path)
    args = parser.parse_args()
    print(json.dumps(benchmark(args.runner.resolve(), args.bundle, args.prepared), indent=2))


if __name__ == "__main__":
    main()
