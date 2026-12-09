#!/usr/bin/env bash
# SPDX-License-Identifier: AGPL-3.0-or-later
# SPDX-FileCopyrightText: 2026 Brian Grant
#
# SOL-FINAL-03 host guard: valid fence fixtures + truthful terminal-refusal
# oracle. This is the host oracle/fixture-sensitivity half of the integration
# fence repair; it NEVER runs the integration script or Docker.
#
# What is real here (and what is a pinned seam):
#   * the ACTUAL pure validator (lib/palwarden_wake.validate_fence/
#     _validate_fields) is called with injected clocks — precondition
#     validation happens BEFORE any targeted perturbation;
#   * the ACTUAL worker boundary functions (_wake_fence_refusal,
#     _persist_wake_fence_refusal, _persist_wake_result) are AST-extracted
#     from sbin/palwarden-jobd and AST-compared against a full-module load of
#     the same source, then executed against fake wake/lc/jobs modules. The
#     fake jobs.update_job recorder is the ONLY final-effect sink:
#     _argv_server_wake/_collect_wake_result are not even present in the
#     extracted namespace, so no production helper can execute even if a
#     mutated guard let a tuple through;
#   * the fixture-binding cases extract the 4f/4g python snippets from
#     tests/integration/test_idle_knock.sh and run them against fake
#     time/os/open, then validate the captured tuples with the ACTUAL
#     validator — an invalid interval or a masked subcause fails here.
#
# Mutation sensitivity runs against OWN scratch copies of the validator
# source (never the repo file): disabling the BOOTTIME expiry guard must make
# the intended expiry case fail, and widening the 15s interval guard must make
# the old 300s tuple stop being refused as interval-invalid.
#
# No product daemon, no sockets, no Docker, no network, no notifications.
set -u
DIR="$(cd "$(dirname "$0")" && pwd)"
source "$DIR/../lib/assert.sh"
ROOT="${ROOT:-$(cd "$DIR/../.." && pwd)}"
export ROOT

WORK="$(mktemp -d)"
export WORK
trap 'cp -f "$WORK/driver.out" "${F03_DRIVER_OUT:-/dev/null}" 2>/dev/null || true; rm -rf "$WORK"' EXIT
mkdir -p "$WORK/pycache"

cat > "$WORK/driver.py" <<'PY'
"""SOL-FINAL-03 host driver: real validator + AST-extracted jobd boundary.

Every case prints exactly one `name=result` line; the bash wrapper asserts
each one so every case counts in the suite tally. Fake seams are pinned
BEFORE any invocation; nothing here touches real jobs/state/clock paths.
"""
import ast
import importlib.machinery
import importlib.util
import inspect
import json
import os
import sys
import textwrap
import types

ROOT = os.environ["ROOT"]
WORK = os.environ["WORK"]
LIB = os.path.join(ROOT, "lib")
sys.path.insert(0, LIB)

import palwarden_wake as wake  # the ACTUAL validator module


def res(name, cond, extra=""):
    print("%s=%s" % (name, "ok" if cond else "WRONG:" + str(extra)))
    return bool(cond)


def src(path):
    with open(path, "r", encoding="utf-8") as fh:
        return fh.read()


# --- expected bounded texts: extracted from the ACTUAL source table by AST,
# never hand-copied (mirrors the coordinator preflight's ast.literal_eval).
wake_src = src(os.path.join(LIB, "palwarden_wake.py"))
wake_tree = ast.parse(wake_src)
REFUSAL = None
for node in wake_tree.body:
    if isinstance(node, ast.Assign) and any(
            isinstance(t, ast.Name) and t.id == "_REFUSAL_TEXT"
            for t in node.targets):
        REFUSAL = ast.literal_eval(node.value)
assert isinstance(REFUSAL, dict) and "fence_expired" in REFUSAL, \
    "could not extract _REFUSAL_TEXT from source"
TXT = {code: "refused: " + text + "\n" for code, text in REFUSAL.items()}

# --- the actual EX_DATAERR, read from the real lifecycle module.
import palwarden_lifecycle as lc_real
EX_DATAERR = lc_real.EX_DATAERR

# --- AST-extract the ACTUAL worker boundary functions from jobd source.
JOBD_SRC = src(os.path.join(ROOT, "sbin", "palwarden-jobd"))
jobd_tree = ast.parse(JOBD_SRC)
WANT = ("_wake_fence_refusal", "_persist_wake_fence_refusal",
        "_persist_wake_result")
extracted = {}
for node in jobd_tree.body:
    if isinstance(node, ast.FunctionDef) and node.name in WANT:
        extracted[node.name] = node
assert set(extracted) == set(WANT), "jobd boundary functions not found"

# --- extraction fidelity: a full-module load of the SAME source must carry
# AST-identical definitions (module import is side-effect-free at top level;
# every path env var points into $WORK first).
os.environ["PALWARDEN_JOBS_DIR"] = os.path.join(WORK, "never-created-jobs")
os.environ["PALWARDEN_LIFECYCLE_LOCK"] = os.path.join(WORK, "never.lock")
os.environ["PALWARDEN_LIFECYCLE_STATE_DIR"] = os.path.join(WORK, "never-state")
os.environ["PALWARDEN_PARSER_BIN"] = os.path.join(ROOT, "bin",
                                                  "palworld-config-parser")
loader = importlib.machinery.SourceFileLoader(
    "jobd_f03", os.path.join(ROOT, "sbin", "palwarden-jobd"))
spec = importlib.util.spec_from_loader(loader.name, loader)
jobd_mod = importlib.util.module_from_spec(spec)
sys.modules[loader.name] = jobd_mod
loader.exec_module(jobd_mod)
for name in WANT:
    mod_src = inspect.getsource(getattr(jobd_mod, name))
    same = (ast.dump(extracted[name])
            == ast.dump(ast.parse(textwrap.dedent(mod_src)).body[0]))
    res("extract_ast_matches_fullload." + name, same)
del sys.modules[loader.name]

# --- fake seams, pinned BEFORE any invocation.
STATE = {"status": "idle", "generation": "a" * 32, "operation": None,
         "updated_at": None}
BOOT = "deadbeef-2222-3333-4444-555555555555"
E0 = 1_700_000_000
BT0 = 500 * 10 ** 9
S = 10 ** 9
clock = {"epoch": E0, "bt": BT0}
REC = []


class FakeLifecycle(types.ModuleType):
    def read_state(self):
        return dict(STATE)


lc_fake = FakeLifecycle("lc_fake")
lc_fake.EX_DATAERR = EX_DATAERR
jobs_fake = types.ModuleType("jobs_fake")


def _update_job(job_id, **fields):
    REC.append({"id": job_id, "fields": fields})
    return fields


jobs_fake.update_job = _update_job

_real_readers = (wake.read_boot_id, wake.read_epoch_seconds,
                 wake.read_boottime_ns)
wake.read_boot_id = lambda: BOOT
wake.read_epoch_seconds = lambda: clock["epoch"]
wake.read_boottime_ns = lambda: clock["bt"]

NS = {"time": __import__("time"), "wake": wake, "lc": lc_fake,
      "jobs": jobs_fake}
for name in WANT:
    code = compile(ast.Module(body=[extracted[name]], type_ignores=[]),
                   os.path.join(ROOT, "sbin", "palwarden-jobd"), "exec")
    exec(code, NS)
wake_fence_refusal = NS["_wake_fence_refusal"]
persist_fence_refusal = NS["_persist_wake_fence_refusal"]

# The final-effect seam is pinned: the extracted namespace's ONLY sink is the
# recorder; the spawn-side callees are not even defined there.
res("seam.pinned",
    NS.get("_argv_server_wake") is None
    and NS.get("_collect_wake_result") is None
    and callable(jobs_fake.update_job))

ENV = dict(now_epoch=E0, now_boottime_ns=BT0, current_boot_id=BOOT,
           current_generation=STATE["generation"], lifecycle_status="idle")


def fresh_tuple(generation=None):
    return wake.mint_fence(generation or STATE["generation"],
                           interval_seconds=10, boot_id=BOOT,
                           boottime_ns=BT0, epoch_seconds=E0)


def params_for(tup, reason):
    p = dict(tup)
    p["reason"] = reason
    return p


# --- positive control: a fully valid tuple validates clean.
t = fresh_tuple()
res("positive.valid_tuple_passes",
    wake.validate_fence(t, **ENV) is None,
    wake.validate_fence(t, **ENV))
res("positive.boundary_valid_refuses_nothing",
    wake_fence_refusal(params_for(fresh_tuple(), "itest-ok")) is None)

# --- expiry isolation (the property 4f names). Validate the full tuple
# FIRST, then perturb ONLY the boottime pair; the epoch deadline stays fresh,
# so the refusal can only be the BOOTTIME (elapsed-window) branch.
te = fresh_tuple()
te["wake_admitted_boottime_ns"] = BT0 - 2 * S
te["wake_expires_boottime_ns"] = BT0 - 1 * S
res("precondition.expiry_tuple_shape_valid",
    wake._validate_fields(te) is not None)
got = wake.validate_fence(te, **ENV)
res("expiry.isolation.boottime_only", got == "fence_expired", got)
res("expiry.epoch_deadline_still_fresh",
    clock["epoch"] < te["wake_expires_at"])

# --- epoch-expiry branch isolated (distinct code, distinct text).
tp = fresh_tuple()
tp["wake_expires_at"] = E0 - 1
got = wake.validate_fence(tp, **ENV)
res("epoch.isolation", got == "fence_epoch_expired", got)
res("epoch.text_distinct_from_elapsed",
    TXT["fence_epoch_expired"] != TXT["fence_expired"])

# --- generation isolation (the property 4g names): fresh valid clocks,
# ONLY the generation wrong.
tg = fresh_tuple(generation="f" * 32)
res("precondition.generation_tuple_shape_valid",
    wake._validate_fields(tg) is not None)
got = wake.validate_fence(tg, **ENV)
res("generation.isolation", got == "fence_generation_rotated", got)

# --- the old 300s interval: refused as interval-invalid BEFORE the targeted
# properties can run, even with a wrong generation (no fallback masking).
told = fresh_tuple(generation="b" * 32)
told["wake_expires_boottime_ns"] = BT0 + 300 * S
got = wake.validate_fence(told, **ENV)
res("interval.old300_is_interval_invalid", got == "fence_interval_invalid",
    got)
res("interval.guard_15s_boundary",
    wake.validate_fence(
        dict(fresh_tuple(), wake_expires_boottime_ns=BT0 + 15 * S), **ENV)
    is None
    and wake.validate_fence(
        dict(fresh_tuple(), wake_expires_boottime_ns=BT0 + 15 * S + 1),
        **ENV) == "fence_interval_invalid")

# --- the ACTUAL extracted worker boundary with fake seams.
res("boundary.expired_tuple_refused",
    wake_fence_refusal(params_for(te, "itest-expired")) == "fence_expired")
res("boundary.generation_mismatch_refused",
    wake_fence_refusal(params_for(tg, "itest-stalegen"))
    == "fence_generation_rotated")
res("boundary.old300_tuple_refused_as_interval",
    wake_fence_refusal(params_for(told, "itest-expired"))
    == "fence_interval_invalid")

# --- the ACTUAL persistence boundary, both real production call shapes:
# the execution path writes the typed slots non-terminally (run_job's finally
# then makes the job terminal failed/65 — asserted end-to-end by the
# integration fixture); the validation branch passes terminal=True directly.
REC.clear()
rc = persist_fence_refusal("f" * 32, "fence_expired")
f = REC[-1]["fields"] if REC else {}
wr = f.get("wake_result") or {}
res("persist.rc_is_ex_dataerr", rc == EX_DATAERR, rc)
res("persist.typed_result",
    wr.get("status") == "refused" and wr.get("code") == "refused_fence"
    and wr.get("version") == 1, wr)
res("persist.diagnostic", f.get("wake_diagnostic") == "wake_fence_refused")
res("persist.exact_output", f.get("output") == TXT["fence_expired"],
    repr(f.get("output")))
res("persist.execution_write_is_nonterminal",
    "state" not in f and "exit_code" not in f, sorted(f))
REC.clear()
rc = persist_fence_refusal("f" * 32, "fence_expired", terminal=True)
f = REC[-1]["fields"] if REC else {}
res("persist.terminal_write_failed_65",
    f.get("state") == "failed" and f.get("exit_code") == EX_DATAERR
    and f.get("finished_at") is not None, f.get("exit_code"))
res("persist.texts_distinguish_subcauses",
    len({TXT["fence_expired"], TXT["fence_epoch_expired"],
         TXT["fence_generation_rotated"], TXT["fence_interval_invalid"]})
    == 4)


# --- the terminal-refusal oracle (the shape the integration fixture uses).
def oracle(body, expected_output):
    """True only for a terminal failed refusal with the exact typed result,
    diagnostic and bounded output. Never greps echoed params."""
    try:
        envelope = json.loads(body)
    except (ValueError, TypeError):
        return False
    if not isinstance(envelope, dict):
        return False
    job = envelope.get("data")
    if not isinstance(job, dict):
        return False
    result = job.get("wake_result")
    return (job.get("state") == "failed"
            and job.get("exit_code") == EX_DATAERR
            and isinstance(result, dict)
            and result.get("status") == "refused"
            and result.get("code") == "refused_fence"
            and job.get("wake_diagnostic") == "wake_fence_refused"
            and job.get("output") == expected_output)


def terminal_body(code, params=None, **over):
    job = {"id": "a" * 32, "action": "server_wake",
           "params": params if params is not None
           else {"reason": "itest-expired", "wake_generation": "f" * 32},
           "state": "failed", "exit_code": EX_DATAERR,
           "wake_result": {"version": 1, "status": "refused",
                           "code": "refused_fence"},
           "wake_diagnostic": "wake_fence_refused", "output": TXT[code]}
    job.update(over)
    return json.dumps({"ok": True, "data": job})


want = TXT["fence_expired"]
res("oracle.accepts_true_expired", oracle(terminal_body("fence_expired"),
                                          want))
wrong = terminal_body("fence_interval_invalid")
res("oracle.rejects_wrong_subcause", not oracle(wrong, want))
res("oracle.rejects_interval_invalid_echoed_params",
    not oracle(wrong, want) and "expired" in wrong
    and "wake_generation" in wrong)
res("oracle.rejects_nonterminal",
    not oracle(terminal_body("fence_expired", state="running"), want))
res("oracle.rejects_missing_output",
    not oracle(terminal_body("fence_expired", output=None), want))
res("oracle.rejects_missing_response", not oracle("", want))
res("oracle.rejects_malformed", not oracle("{", want))
res("oracle.rejects_envelope_only",
    not oracle(json.dumps({"ok": True}), want))
res("oracle.rejects_wrong_exit_code",
    not oracle(terminal_body("fence_expired", exit_code=1), want))
res("oracle.rejects_wrong_diagnostic",
    not oracle(terminal_body("fence_expired",
                             wake_diagnostic="wake_orphaned"), want))
res("oracle.epoch_is_not_elapsed",
    not oracle(terminal_body("fence_epoch_expired"), want))
res("oracle.generation_is_not_elapsed",
    not oracle(terminal_body("fence_generation_rotated"), want))

# --- the OLD fixture oracle (whole-body substring) is unsound: it accepts
# the interval-invalid refusal because the echoed params carry the needle.
def old_oracle(body, needle):
    return needle in body


res("old_oracle.would_accept_interval_invalid_as_expired",
    old_oracle(wrong, "expired"))
res("old_oracle.would_accept_interval_invalid_as_generation",
    old_oracle(wrong, "generation"))

# --- mutation sensitivity in OWN scratch copies (never the repo file).
mut_dir = os.path.join(WORK, "mutants")
os.makedirs(mut_dir, exist_ok=True)


def load_mutated(name, patches):
    text = wake_src
    for old, new in patches:
        assert old in text, "mutation anchor missing: " + old
        text = text.replace(old, new, 1)
    path = os.path.join(mut_dir, name + ".py")
    with open(path, "w", encoding="utf-8") as fh:
        fh.write(text)
    compile(text, path, "exec")  # in-memory syntax check, no bytecode
    mloader = importlib.machinery.SourceFileLoader(name, path)
    ms = importlib.util.spec_from_loader(mloader.name, mloader)
    mod = importlib.util.module_from_spec(ms)
    mloader.exec_module(mod)
    mod.read_boot_id = lambda: BOOT
    mod.read_epoch_seconds = lambda: clock["epoch"]
    mod.read_boottime_ns = lambda: clock["bt"]
    return mod


mut_no_expiry = load_mutated("wake_mut_no_expiry", [(
    '    if now_boottime_ns >= values["wake_expires_boottime_ns"]:\n'
    '        return "fence_expired"\n', "")])
got = mut_no_expiry.validate_fence(te, **ENV)
res("mutant.expiry_guard_disabled_falls_through", got is None, got)

mut_wide = load_mutated("wake_mut_wide", [(
    "    if not 0 < interval <= WAKE_MAX_INTERVAL_NS:",
    "    if not 0 < interval <= 300 * _NS_PER_SECOND:")])
got = mut_wide.validate_fence(told, **ENV)
res("mutant.widened_interval_guard_hides_old300",
    got != "fence_interval_invalid", got)

# --- generation-guard removal mutant (F03-R01 acceptance property): the
# SAME intended generation predicates that pass under the real module must
# fail under a scratch copy with the ACTUAL validate_fence generation branch
# removed, while the valid matching-generation control still passes and the
# expiry/interval refusals survive the SAME mutant (targeted removal, not
# accept-everything; a later duplicate guard would surface as WRONG:<code>
# on the fall-through case, never as a pass). The boundary cases temporarily
# inject the mutant into the extracted namespace and restore it in finally;
# _wake_fence_refusal is a pure gate (reads fake state/readers, returns a
# code) and the recorder stays the only final-effect sink — no spawn path is
# reachable even while the guard is removed.
GEN_ANCHOR = ('    if values["wake_generation"] != current_generation:\n'
              '        return "fence_generation_rotated"\n')
res("mutant.generation_anchor_unique",
    wake_src.count(GEN_ANCHOR) == 1, wake_src.count(GEN_ANCHOR))
mut_no_generation = load_mutated("wake_mut_no_generation", [(GEN_ANCHOR, "")])
got = mut_no_generation.validate_fence(tg, **ENV)
res("mutant.generation_guard_disabled_falls_through", got is None, got)
res("mutant.generation_positive_control_passes",
    mut_no_generation.validate_fence(fresh_tuple(), **ENV) is None)
res("mutant.generation_other_guards_intact",
    mut_no_generation.validate_fence(te, **ENV) == "fence_expired"
    and mut_no_generation.validate_fence(told, **ENV)
    == "fence_interval_invalid")
try:
    NS["wake"] = mut_no_generation
    gotb = wake_fence_refusal(params_for(tg, "itest-stalegen"))
    gotb2 = wake_fence_refusal(params_for(te, "itest-expired"))
    res("mutant.boundary_generation_refusal_lost", gotb is None, gotb)
    res("mutant.boundary_expiry_still_refused_under_mutant",
        gotb2 == "fence_expired", gotb2)
finally:
    NS["wake"] = wake
res("mutant.boundary_seam_restored",
    NS["wake"] is wake
    and wake_fence_refusal(params_for(tg, "itest-stalegen"))
    == "fence_generation_rotated")

# The repo module is untouched by the scratch mutants.
res("mutant.repo_module_untouched",
    wake.validate_fence(te, **ENV) == "fence_expired"
    and wake.validate_fence(told, **ENV) == "fence_interval_invalid")

# --- fixture binding: run the 4f/4g snippet against fake time/os/open and
# validate the CAPTURED tuple with the ACTUAL validator.
fixture_path = os.path.join(ROOT, "tests", "integration",
                            "test_idle_knock.sh")
fixture = src(fixture_path)


class FakeStat:
    st_uid = os.getuid()
    st_gid = os.getgid()


class FakeOS(types.ModuleType):
    @staticmethod
    def stat(path):
        return FakeStat()

    @staticmethod
    def chown(path, uid, gid):
        pass

    @staticmethod
    def chmod(path, mode):
        pass


class FakeTime(types.ModuleType):
    CLOCK_BOOTTIME = 7

    @staticmethod
    def clock_gettime(clk):
        return BT0 / S

    @staticmethod
    def time():
        return E0

    @staticmethod
    def time_ns():
        return E0 * S


CAPTURED = {}


class FakeOpen:
    def __init__(self, path, mode="r"):
        self.path, self.mode = path, mode

    def __enter__(self):
        return self

    def __exit__(self, *a):
        return False

    def read(self):
        if self.path.endswith("state.json"):
            return json.dumps(STATE)
        return BOOT + "\n"

    def write(self, text):
        CAPTURED[self.path] = CAPTURED.get(self.path, "") + text


def run_snippet(snippet):
    CAPTURED.clear()
    fake_mods = {"json": json, "os": FakeOS("fakeos"),
                 "time": FakeTime("faketime")}

    def _import(name, *a, **k):
        if name in fake_mods:
            return fake_mods[name]
        raise ImportError("sandboxed: " + name)

    g = {"__builtins__": {"open": FakeOpen, "int": int, "str": str,
                          "print": print, "len": len, "Exception": Exception,
                          "__import__": _import},
         "json": json, "os": fake_mods["os"], "time": fake_mods["time"]}
    exec(compile(snippet, "<fixture-snippet>", "exec"), g)
    for path, text in CAPTURED.items():
        if path.endswith(".json"):
            return json.loads(text)
    raise AssertionError("snippet wrote no job file")


def extract_snippet(marker, delim):
    i = fixture.index(marker)
    j = fixture.index("python3 -c " + delim, i) + len("python3 -c ")
    k = fixture.index(delim + "\n", j + 1)
    return fixture[j + 1:k]


try:
    job4f = run_snippet(extract_snippet("(4f)", "'"))
    p = job4f["params"]
    interval = p["wake_expires_boottime_ns"] - p["wake_admitted_boottime_ns"]
    res("fixture.4f_interval_valid", 0 < interval <= wake.WAKE_MAX_INTERVAL_NS,
        interval)
    res("fixture.4f_generation_is_live",
        p["wake_generation"] == STATE["generation"], p["wake_generation"][:8])
    res("fixture.4f_boot_id_is_live", p["wake_boot_id"] == BOOT)
    res("fixture.4f_epoch_fresh", p["wake_expires_at"] > clock["epoch"])
    got = wake.validate_fence(p, **ENV)
    res("fixture.4f_isolates_boottime_expiry", got == "fence_expired", got)
except Exception as exc:  # noqa: BLE001 - setup failure is a WRONG result
    res("fixture.4f_snippet", False, "setup-failure:" + repr(exc))

try:
    job4g = run_snippet(extract_snippet("(4g)", '"'))
    p = job4g["params"]
    interval = p["wake_expires_boottime_ns"] - p["wake_admitted_boottime_ns"]
    res("fixture.4g_interval_valid", 0 < interval <= wake.WAKE_MAX_INTERVAL_NS,
        interval)
    res("fixture.4g_clocks_fresh",
        p["wake_expires_at"] > clock["epoch"]
        and p["wake_admitted_boottime_ns"] <= clock["bt"]
        and p["wake_expires_boottime_ns"] > clock["bt"])
    res("fixture.4f_and_4g_not_same_generation",
        job4f["params"]["wake_generation"] != p["wake_generation"])
    got = wake.validate_fence(p, **ENV)
    res("fixture.4g_isolates_generation", got == "fence_generation_rotated",
        got)
except Exception as exc:  # noqa: BLE001
    res("fixture.4g_snippet", False, "setup-failure:" + repr(exc))

# --- fixture text: typed oracle present, old substring oracle gone, exact
# bounded texts pinned from the ACTUAL source table.
res("fixture.no_stale_substring_assertions",
    'assert_contains "$body" "expired"' not in fixture
    and 'assert_contains "$body" "generation"' not in fixture)
res("fixture.no_300s_intervals", "300 * 1000000000" not in fixture)
res("fixture.asserts_exact_elapsed_text",
    TXT["fence_expired"].strip() in fixture)
res("fixture.asserts_exact_generation_text",
    TXT["fence_generation_rotated"].strip() in fixture)
res("fixture.asserts_typed_fields",
    "wake_fence_refused" in fixture and "refused_fence" in fixture)
# The sentinel capture is what makes the exact-text assertion truthful:
# command substitution strips trailing newlines, so the expected literal
# must end "<refusal text>\n." fed by `json_field ...; echo .`.
res("fixture.exact_text_captures_trailing_newline",
    'json_field "$body" data.output; echo .' in fixture
    and TXT["fence_expired"].strip() + "\n.\"" in fixture
    and TXT["fence_generation_rotated"].strip() + "\n.\"" in fixture)
res("source.interval_guard_intact",
    "if not 0 < interval <= WAKE_MAX_INTERVAL_NS:" in wake_src)

# --- no final effects escaped the recorder.
res("custody.no_jobs_dir_created",
    not os.path.exists(os.environ["PALWARDEN_JOBS_DIR"]))
res("custody.no_state_dir_created",
    not os.path.exists(os.environ["PALWARDEN_LIFECYCLE_STATE_DIR"]))

# restore the real readers (driver hygiene; nothing runs after this)
wake.read_boot_id, wake.read_epoch_seconds, wake.read_boottime_ns = \
    _real_readers
print("done=ok")
PY

out="$(python3 -B "$WORK/driver.py" 2>&1)"; drv_rc=$?
printf '%s\ndriver_rc=%s\n' "$out" "$drv_rc" > "$WORK/driver.out"
get() { printf '%s\n' "$out" | grep "^$1=" | head -1 | cut -d= -f2-; }

assert_eq "$(get "done")" "ok" "the driver ran to completion (setup failure would stop it)"

# extraction fidelity
for fn in _wake_fence_refusal _persist_wake_fence_refusal _persist_wake_result; do
  assert_eq "$(get extract_ast_matches_fullload.$fn)" "ok" \
    "AST-extracted $fn is identical to the full-module definition"
done
assert_eq "$(get seam.pinned)" "ok" \
  "the extracted namespace pins the recorder as the only final-effect sink"

# real validator: preconditions then one isolated property per case
assert_eq "$(get positive.valid_tuple_passes)" "ok" \
  "a fully valid v2 tuple validates clean (positive control)"
assert_eq "$(get positive.boundary_valid_refuses_nothing)" "ok" \
  "the worker boundary accepts a valid tuple"
assert_eq "$(get precondition.expiry_tuple_shape_valid)" "ok" \
  "the expiry tuple passes full shape validation before perturbation counts"
assert_eq "$(get expiry.isolation.boottime_only)" "ok" \
  "expired BOOTTIME with a fresh epoch isolates fence_expired"
assert_eq "$(get expiry.epoch_deadline_still_fresh)" "ok" \
  "the expiry case keeps the epoch deadline fresh (pinned expiry type)"
assert_eq "$(get epoch.isolation)" "ok" \
  "expired epoch with fresh BOOTTIME isolates fence_epoch_expired"
assert_eq "$(get epoch.text_distinct_from_elapsed)" "ok" \
  "epoch and elapsed refusals carry distinct bounded texts"
assert_eq "$(get precondition.generation_tuple_shape_valid)" "ok" \
  "the generation tuple passes full shape validation"
assert_eq "$(get generation.isolation)" "ok" \
  "fresh clocks with only a wrong generation isolates fence_generation_rotated"
assert_eq "$(get interval.old300_is_interval_invalid)" "ok" \
  "the old 300s interval is refused as interval-invalid before any fallback"
assert_eq "$(get interval.guard_15s_boundary)" "ok" \
  "the 15s interval guard is intact at its exact boundary"

# actual extracted worker/persistence boundary
assert_eq "$(get boundary.expired_tuple_refused)" "ok" \
  "the actual worker boundary refuses the expired tuple as fence_expired"
assert_eq "$(get boundary.generation_mismatch_refused)" "ok" \
  "the actual worker boundary refuses the generation mismatch"
assert_eq "$(get boundary.old300_tuple_refused_as_interval)" "ok" \
  "the actual worker boundary refuses the old tuple as interval-invalid"
assert_eq "$(get persist.rc_is_ex_dataerr)" "ok" \
  "the refusal returns EX_DATAERR (65)"
assert_eq "$(get persist.typed_result)" "ok" \
  "the persisted wake_result is refused/refused_fence (version 1)"
assert_eq "$(get persist.diagnostic)" "ok" \
  "the persisted diagnostic is wake_fence_refused"
assert_eq "$(get persist.exact_output)" "ok" \
  "the persisted output is exactly the bounded refusal text"
assert_eq "$(get persist.execution_write_is_nonterminal)" "ok" \
  "the execution-path refusal write stays non-terminal (run_job finalizes)"
assert_eq "$(get persist.terminal_write_failed_65)" "ok" \
  "the terminal refusal write is failed/65 with finished_at"
assert_eq "$(get persist.texts_distinguish_subcauses)" "ok" \
  "the four refusal texts are pairwise distinct"

# oracle truthfulness
assert_eq "$(get oracle.accepts_true_expired)" "ok" \
  "the oracle accepts a true terminal expired refusal"
assert_eq "$(get oracle.rejects_wrong_subcause)" "ok" \
  "a wrong refusal text fails the oracle"
assert_eq "$(get oracle.rejects_interval_invalid_echoed_params)" "ok" \
  "interval-invalid with echoed expired/generation params fails the oracle"
assert_eq "$(get oracle.rejects_nonterminal)" "ok" \
  "a nonterminal job fails the oracle"
assert_eq "$(get oracle.rejects_missing_output)" "ok" \
  "a missing diagnostic output fails the oracle"
assert_eq "$(get oracle.rejects_missing_response)" "ok" \
  "a missing response fails the oracle"
assert_eq "$(get oracle.rejects_malformed)" "ok" \
  "a malformed response fails the oracle"
assert_eq "$(get oracle.rejects_envelope_only)" "ok" \
  "an envelope without job data fails the oracle"
assert_eq "$(get oracle.rejects_wrong_exit_code)" "ok" \
  "a wrong exit code fails the oracle"
assert_eq "$(get oracle.rejects_wrong_diagnostic)" "ok" \
  "a wrong diagnostic token fails the oracle"
assert_eq "$(get oracle.epoch_is_not_elapsed)" "ok" \
  "an epoch refusal does not satisfy the elapsed-window oracle"
assert_eq "$(get oracle.generation_is_not_elapsed)" "ok" \
  "a generation refusal does not satisfy the elapsed-window oracle"
assert_eq "$(get old_oracle.would_accept_interval_invalid_as_expired)" "ok" \
  "the old substring oracle demonstrably accepts the wrong refusal (expired)"
assert_eq "$(get old_oracle.would_accept_interval_invalid_as_generation)" "ok" \
  "the old substring oracle demonstrably accepts the wrong refusal (generation)"

# mutation sensitivity (own scratch copies)
assert_eq "$(get mutant.expiry_guard_disabled_falls_through)" "ok" \
  "disabling the BOOTTIME expiry guard makes the intended expiry case fall through"
assert_eq "$(get mutant.widened_interval_guard_hides_old300)" "ok" \
  "widening the interval guard hides the old 300s defect from the validator"
assert_eq "$(get mutant.repo_module_untouched)" "ok" \
  "the repo validator is unaffected by the scratch mutants"

# generation-guard mutation sensitivity (F03-R01 acceptance property): the
# intended generation predicates must flip under a scratch copy with the
# ACTUAL validate_fence generation branch removed, while the valid
# matching-generation control and the other refusals survive the same mutant.
assert_eq "$(get mutant.generation_anchor_unique)" "ok" \
  "the generation-guard removal anchor is exact and unique in the validator source"
assert_eq "$(get mutant.generation_guard_disabled_falls_through)" "ok" \
  "removing the generation guard makes the intended generation case fall through"
assert_eq "$(get mutant.generation_positive_control_passes)" "ok" \
  "the generation mutant still validates a matching-generation tuple clean"
assert_eq "$(get mutant.generation_other_guards_intact)" "ok" \
  "the generation mutant still refuses the expiry and old-300s tuples"
assert_eq "$(get mutant.boundary_generation_refusal_lost)" "ok" \
  "the actual worker boundary loses the generation refusal under the injected mutant"
assert_eq "$(get mutant.boundary_expiry_still_refused_under_mutant)" "ok" \
  "the injected mutant boundary still refuses the expired tuple (targeted removal)"
assert_eq "$(get mutant.boundary_seam_restored)" "ok" \
  "the namespace seam is restored and the real boundary refuses the generation mismatch again"

# fixture binding (RED against the archived fixture, GREEN against the repair)
assert_eq "$(get fixture.4f_interval_valid)" "ok" \
  "the 4f tuple carries a valid (0,15s] interval"
assert_eq "$(get fixture.4f_generation_is_live)" "ok" \
  "4f reads the live lifecycle generation (no hardcoded fallback)"
assert_eq "$(get fixture.4f_boot_id_is_live)" "ok" \
  "4f reads the live boot id"
assert_eq "$(get fixture.4f_epoch_fresh)" "ok" \
  "4f keeps the epoch deadline fresh (BOOTTIME expiry pinned)"
assert_eq "$(get fixture.4f_isolates_boottime_expiry)" "ok" \
  "the actual validator sees 4f as exactly fence_expired"
assert_eq "$(get fixture.4g_interval_valid)" "ok" \
  "the 4g tuple carries a valid (0,15s] interval"
assert_eq "$(get fixture.4g_clocks_fresh)" "ok" \
  "4g carries fresh clocks"
assert_eq "$(get fixture.4f_and_4g_not_same_generation)" "ok" \
  "4g's generation differs from the live one (only perturbation)"
assert_eq "$(get fixture.4g_isolates_generation)" "ok" \
  "the actual validator sees 4g as exactly fence_generation_rotated"
assert_eq "$(get fixture.no_stale_substring_assertions)" "ok" \
  "the whole-body substring assertions are gone from the fixture"
assert_eq "$(get fixture.no_300s_intervals)" "ok" \
  "no 300s fence interval remains in the fixture"
assert_eq "$(get fixture.asserts_exact_elapsed_text)" "ok" \
  "the fixture asserts the exact elapsed-window refusal text"
assert_eq "$(get fixture.asserts_exact_generation_text)" "ok" \
  "the fixture asserts the exact generation-rotation refusal text"
assert_eq "$(get fixture.asserts_typed_fields)" "ok" \
  "the fixture asserts the typed result and diagnostic"
assert_eq "$(get fixture.exact_text_captures_trailing_newline)" "ok" \
  "the exact-text assertions capture the refusal's trailing newline via sentinel"
assert_eq "$(get source.interval_guard_intact)" "ok" \
  "the 15s guard in the validator source is unchanged"

# custody
assert_eq "$(get custody.no_jobs_dir_created)" "ok" \
  "no jobs directory was created (final effects stayed in the recorder)"
assert_eq "$(get custody.no_state_dir_created)" "ok" \
  "no lifecycle state directory was created"
assert_path_absent "$WORK/never-created-jobs" "no jobs dir on disk"
assert_path_absent "$WORK/never-state" "no state dir on disk"

assert_report
