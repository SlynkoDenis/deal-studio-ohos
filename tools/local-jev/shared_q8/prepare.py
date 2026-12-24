"""Verify the archived sources and reproduce the historical split files."""

from argparse import ArgumentParser
import gzip
from hashlib import sha256
import json
from pathlib import Path
import zlib

ARCHIVE = Path(__file__).resolve().parent


def verify_digest(name, raw, expected):
    actual = sha256(raw).hexdigest()
    if actual != expected:
        raise ValueError(f"{name}: expected SHA-256 {expected}, got {actual}")


def normalized_state(request):
    return " ".join(request["state"].casefold().split())


def states(rows):
    return {normalized_state(row["request"]) for row in rows}


def groups(rows):
    return {row["split_group"] for row in rows}


def jsonl(rows):
    return "".join(json.dumps(row, ensure_ascii=False) + "\n" for row in rows).encode("utf-8")


def prepare(out):
    manifest_bytes = (ARCHIVE / "manifest.json").read_bytes()
    manifest = json.loads(manifest_bytes)
    sources = {}
    for name, source in manifest["sources"].items():
        raw = (ARCHIVE / "inputs" / name).read_bytes()
        if name.endswith(".gz"):
            try:
                raw = gzip.decompress(raw)
            except (OSError, EOFError, zlib.error) as error:
                raise ValueError(f"{name}: invalid gzip input: {error}") from error
        verify_digest(name, raw, source["sha256"])
        sources[name] = raw

    benchmark = manifest["benchmark"]
    request_bodies = {}
    for row in json.loads(sources["requests.json"]):
        body = row["body"].encode("utf-8")
        verify_digest("archived request body", body, row["sha256"])
        request_bodies[row["sha256"]] = body
    request_sha = benchmark["request_sha256"]
    if len(request_bodies) != benchmark["requests"] or request_sha not in request_bodies:
        raise ValueError("Expected seven distinct timing requests including request22.json")
    benchmark_states = {normalized_state(json.loads(body)) for body in request_bodies.values()}
    request22 = request_bodies[request_sha]
    questions = json.loads(request22)["questions"]
    reference = (ARCHIVE / "inputs" / "saved-jev.json").read_bytes()
    verify_digest("saved-jev.json", reference, benchmark["saved_jev_sha256"])
    saved = json.loads(reference)
    if (len(questions) != benchmark["questions"] or saved["sha256"] != request_sha
            or saved["answers"].keys() != questions.keys()):
        raise ValueError("The 22-question request and its saved answers do not match")

    def rows(name):
        return [json.loads(line) for line in sources[name].splitlines()]

    test_bytes = sources["corpus-v3-test.jsonl.gz"]
    test = rows("corpus-v3-test.jsonl.gz")
    selection_exclusions = states(test) | benchmark_states
    selection1 = [row for row in rows("corpus-v3-calibration.jsonl.gz")
                  if normalized_state(row["request"]) not in selection_exclusions]
    selection2 = [row for row in rows("cycle3-calibration.jsonl.gz")
                  if normalized_state(row["request"]) not in selection_exclusions]
    held_out = selection1 + selection2 + test
    fit_states = states(held_out) | benchmark_states
    fit_groups = groups(held_out)
    fit = [row for row in rows("corpus-v3-train.jsonl.gz") + rows("cycle3-train.jsonl.gz")
           if normalized_state(row["request"]) not in fit_states and row["split_group"] not in fit_groups]

    outputs = {
        "fit.jsonl": (fit, jsonl(fit)),
        "selection1.jsonl": (selection1, jsonl(selection1)),
        "selection2.jsonl": (selection2, jsonl(selection2)),
        "test.jsonl": (test, test_bytes),
    }
    seen_ids = set()
    seen_groups = set()
    seen_states = benchmark_states.copy()
    for name, (split, raw) in outputs.items():
        expected = manifest["splits"][name]
        ids = {row["id"] for row in split}
        split_groups = groups(split)
        split_states = states(split)
        decisions = sum(len(row["gold"]) for row in split)
        if len(split) != expected["requests"] or decisions != expected["labeled_decisions"]:
            raise ValueError(f"{name}: unexpected request or labeled decision count")
        if any(not row["gold"] or row["gold"].keys() - row["request"]["questions"].keys() for row in split):
            raise ValueError(f"{name}: empty labels or a label for an unknown question")
        if (len(ids) != len(split) or seen_ids & ids or seen_groups & split_groups
                or seen_states & split_states):
            raise ValueError(f"{name}: repeated ID or overlap between splits or timing requests")
        seen_ids.update(ids)
        seen_groups.update(split_groups)
        seen_states.update(split_states)
        verify_digest(name, raw, expected["sha256"])

    fit_noul = sum(
        question["type"] == "noul" and bool(question.get("criteria"))
        for row in fit for key, question in row["request"]["questions"].items() if key in row["gold"]
    )
    if fit_noul != manifest["fit_explicit_noul"]:
        raise ValueError("Unexpected count of labeled fit questions with explicit noul criteria")

    out.mkdir(mode=0o700)
    for name, (_, raw) in outputs.items():
        (out / name).write_bytes(raw)
    (out / "request22.json").write_bytes(request22)
    (out / "saved-jev.json").write_bytes(reference)
    (out / "inputs.json").write_bytes(manifest_bytes)


def main():
    parser = ArgumentParser(description=__doc__)
    parser.add_argument("--out", type=Path, required=True, help="fresh output directory")
    args = parser.parse_args()
    if args.out.exists() or args.out.is_symlink():
        parser.error(f"output directory already exists: {args.out}")
    try:
        prepare(args.out)
    except (OSError, ValueError) as error:
        parser.error(str(error))


if __name__ == "__main__":
    main()
