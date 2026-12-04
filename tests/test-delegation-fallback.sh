#!/usr/bin/env bash
# Router 派工的子代理要有自己的 fallback 鏈：pinned 子代理（delegation.provider/model 明寫）
# 不繼承頂層 fallback_providers（hermes scoped_fallback_chain pinned → 不用 parent 鏈），
# 鏈要寫在 delegation 底下。11-25 00:23 實例：OpenCode Go 月配額 429，兩個子代理各 1.2 秒陣亡、
# 一棒都沒走。
#
# E2E 驗屍補充（同晚 /tmp/hermes-e2e 實跑）：
# - 429 會把該 provider 的憑證標成 exhausted（auth.json credential_pool），
#   _candidate_pool_exhausted 讓同 provider 的後續棒全被跳過——Go 月配額死時，
#   *-free 棒也走不了，只有非 Go 腿活得下來。所以鏈必須有一棒非 opencode-go。
# - provider: omniroute 這種自訂名要出現在 providers/custom_providers 才 bind 得到，
#   否則 "provider not configured" 整棒作廢；active mythos 正本是 v12 providers dict。
set -euo pipefail
cd "$(dirname "$0")/.."
fail=0
python3 - profiles/mythos/config.yaml profiles/mythos-worker/config.yaml <<'PY' || fail=1
import sys

try:
    import yaml
except ImportError:
    sys.exit("FAIL: 需要 PyYAML；請在測試用的 Python 環境執行 python3 -m pip install PyYAML")


core = {"opencode-go", "openrouter", "anthropic", "openai", "google", "copilot", "nous", "ollama"}


def provider_names(cfg):
    legacy_named = {p.get("name") for p in (cfg.get("custom_providers") or []) if isinstance(p, dict)}
    providers_cfg = cfg.get("providers") or {}
    providers_named = set(providers_cfg) if isinstance(providers_cfg, dict) else set()
    return providers_named, legacy_named | providers_named


def check_chain(chain, where, f, named):
    ok = True
    if not chain:
        print(f"FAIL: {f} {where} 沒有 fallback 鏈"); return False
    dead = {"hy4-flash-free", "beam-free", "longcat-2.5-free", "glm-5.3-flash", "iceman-contributor-free"}
    non_go = [e for e in chain if e.get("provider") not in ("opencode-go", None)]
    if any(e.get("model") in dead for e in chain):
        print(f"FAIL: {f} {where} 含 12-04 實測失效或隱私阻擋的 Go 棒"); ok = False
    if not non_go:
        print(f"FAIL: {f} {where} 全是 opencode-go：429 毒憑證池時全鏈同死"); ok = False
    seen = set()
    for e in chain:
        prov = e.get("provider")
        k = (prov, e.get("model"), str(e.get("base_url","")).rstrip("/"))
        if k in seen:
            print(f"FAIL: {f} {where} 重複 {k}"); ok = False
        seen.add(k)
        if prov and prov not in core and prov not in named:
            print(f"FAIL: {f} {where} 的 {prov} 沒在 providers/custom_providers 註冊（bind 不到 → 棒作廢）"); ok = False
        if prov in named and prov in core:
            print(f"FAIL: {f} {where} 的 {prov} 撞名 core provider"); ok = False
    return ok


def check_active(cfg, f):
    providers_named, named = provider_names(cfg)
    if cfg.get("custom_providers") is not None:
        print(f"FAIL: {f} 仍用退役的 custom_providers list（active mythos 要用 v12 providers dict）"); return False
    if "omniroute" not in providers_named:
        print(f"FAIL: {f} providers dict 未註冊 omniroute"); return False

    delegation = cfg.get("delegation") or {}
    ok = check_chain(delegation.get("fallback_providers"), "delegation.fallback_providers", f, named)
    primary = str(delegation.get("model") or "")
    if primary != "deepseek-v4.1-flash":
        print(f"FAIL: {f} delegation.model 是 {primary}（12-04 實測後主棒應為 deepseek-v4.1-flash）"); ok = False
    ok &= check_chain(cfg.get("fallback_providers"), "頂層 fallback_providers", f, named)
    return ok


def worker_unregistered_providers(cfg):
    _, named = provider_names(cfg)
    chain = cfg.get("fallback_providers") or []
    return [e.get("provider") for e in chain if e.get("provider") not in core | named]


example = yaml.safe_load("""\
note: |
  block scalar
fallback_providers:
- provider: unregistered
- provider: opencode-go
- provider: omniroute
custom_providers:
- name: omniroute
""")
if worker_unregistered_providers(example) != ["unregistered"]:
    sys.exit("FAIL: 含多行文字及無縮排清單的 YAML 未正確辨識未註冊 provider")

active, worker = sys.argv[1:]
with open(active, encoding="utf-8") as profile:
    ok = check_active(yaml.safe_load(profile), active)
# mythos-worker 也要：它的 fallback 照樣引用 omniroute
with open(worker, encoding="utf-8") as profile:
    missing = worker_unregistered_providers(yaml.safe_load(profile))
if missing:
    print(f"FAIL: {worker} fallback 引用未註冊 provider：{missing}")
    ok = False
sys.exit(0 if ok else 1)
PY
# 行為層：router-guard 的 ALLOWED 白名單是純聊天的機械邊界（派工＋查記憶＋memory，其他全擋）
python3 - <<'PY' || fail=1
import sys; sys.path.insert(0, "profiles/mythos/plugins/router-guard")
import importlib.util
spec = importlib.util.spec_from_file_location("guard", "profiles/mythos/plugins/router-guard/__init__.py")
g = importlib.util.module_from_spec(spec); spec.loader.exec_module(g)
if g.ALLOWED != frozenset({"delegate_task", "mythos_recall", "memory"}):
    sys.exit(f"FAIL: ALLOWED 變了：{g.ALLOWED}")
for t in ("terminal", "read_file", "write_file", "patch", "process_manage", "mcp__browse__execute"):
    r = g._on_pre_tool_call(tool_name=t, args={}, session_id="router-test")
    if not r or r.get("action") != "block":
        sys.exit(f"FAIL: 應 block：{t}")
r = g._on_pre_tool_call(tool_name="delegate_task", args={"goal": "g"}, session_id="router-test")
if not r or r.get("action") != "modify" or r["args"].get("background") is not True:
    sys.exit("FAIL: 派工要強制 background")
PY
[ "$fail" = 0 ] && echo "DELEGATION-FALLBACK PASS (2)"
exit "$fail"
