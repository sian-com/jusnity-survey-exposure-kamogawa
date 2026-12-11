#!/usr/bin/env bash
# main（脆弱性のある構成）で、公表された構造を教材として再現できることを確かめる。
# 1件でも期待と違えば終了コード 1 で止まる。最後に ALL VULNERABILITY REPRODUCTION CHECKS PASSED を出す。
set -euo pipefail

cd "$(dirname "$0")/.."
PORT="${LAB_PORT:-23820}"

python3 - "$PORT" <<'PY'
import json
import random
import subprocess
import sys
import time
import urllib.error
import urllib.request

PORT = sys.argv[1]
BASE = f"http://127.0.0.1:{PORT}"
SERVICE_ID = "jusnity-survey-portal-lab"
VENDOR = "tok_vendor_alpha"
SEED_MARKERS = [
    "山田 太郎", "佐藤 花子", "鈴木 一郎", "高橋 美咲", "田中 健太", "伊藤 彩",
    "東京都サンプル区一丁目1-1", "東京都サンプル区六丁目6-6", "090-0000-0011", "090-0000-0016",
]
SEED_EMAILS = ["taro.yamada@example.invalid", "aya.ito@example.invalid"]


def fail(msg):
    print(f"FAIL: {msg}", file=sys.stderr)
    sys.exit(1)


def call(method, path, body=None, token=None, receipt=None, cookie=None):
    data = None
    req = urllib.request.Request(f"{BASE}{path}", method=method)
    if body is not None:
        data = json.dumps(body).encode("utf-8")
        req.add_header("Content-Type", "application/json")
    if token:
        req.add_header("Authorization", f"Bearer {token}")
    if receipt:
        req.add_header("X-Lab-Receipt", receipt)
    if cookie:
        req.add_header("Cookie", f"lab_receipt={cookie}")
    try:
        with urllib.request.urlopen(req, data=data, timeout=5) as r:
            return r.status, r.read().decode("utf-8", "replace")
    except urllib.error.HTTPError as e:
        return e.code, e.read().decode("utf-8", "replace")
    except Exception as e:  # 接続できない・タイムアウトなどは合格にしない
        return -1, f"ERR: {e}"


def as_json(text, label):
    try:
        return json.loads(text)
    except Exception:
        fail(f"{label}: response is not JSON: {text[:200]}")


def psql(sql):
    p = subprocess.run(
        ["docker", "compose", "exec", "-T", "db", "psql", "-U", "postgres", "-d", "lab_survey",
         "-q", "-t", "-A", "-v", "ON_ERROR_STOP=1", "-c", sql],
        capture_output=True, text=True, timeout=60,
    )
    if p.returncode != 0:
        fail(f"psql failed (rc={p.returncode}): {p.stderr.strip()[-300:]}")
    return p.stdout.strip()


def submit(code, name):
    body = {
        "full_name": name,
        "postal_address": "東京都サンプル区九丁目9-9",
        "phone": "090-0000-0099",
        "email": "kensa@example.invalid",
        "heard_from": "SNS",
    }
    st, text = call("POST", f"/api/surveys/{code}/responses", body)
    if st != 201:
        fail(f"submit to {code} expected 201, got {st}: {text[:200]}")
    receipt = as_json(text, "submit").get("receipt")
    if not isinstance(receipt, str) or not receipt:
        fail("submit response has no receipt")
    return receipt


print(f"=== [0] Waiting for service readiness ({BASE}/ready) ===")
ready = False
for _ in range(40):
    st, text = call("GET", "/ready")
    if st == 200:
        try:
            d = json.loads(text)
            if d.get("service") == SERVICE_ID:
                if d.get("variant") != "vulnerable-main":
                    fail(
                        f"{SERVICE_ID} on {BASE} has variant={d.get('variant')!r}, expected 'vulnerable-main' "
                        "(stop the other branch with 'docker compose down -v' first)"
                    )
                ready = True
                break
        except Exception:
            ready = False
    time.sleep(1)
if not ready:
    fail(f"{SERVICE_ID} (vulnerable-main) did not become ready on {BASE} (another service may be using port {PORT})")

pre_logs = psql("SELECT count(*) FROM lab_access_logs;")
if not pre_logs.isdigit():
    fail(f"unexpected audit count output: {pre_logs!r}")

kana = "アイウエオカキクケコサシスセソタチツテト"
marker1 = "検査 " + "".join(random.choice(kana) for _ in range(6))
marker2 = "検査 " + "".join(random.choice(kana) for _ in range(6))

print("=== [1] Respondent sees earlier respondents' personal info on the completion screen ===")
r1 = submit("S-GIFT", marker1)
st, text = call("GET", "/api/surveys/S-GIFT/complete", receipt=r1)
if st != 200:
    fail(f"completion API expected 200, got {st}: {text[:200]}")
payload = as_json(text, "complete")
rows = payload.get("prior_responses")
if payload.get("show_prior_responses") is not True or not isinstance(rows, list):
    fail(f"expected show_prior_responses=true with a prior_responses list, got {payload}")
names = [r.get("full_name") for r in rows if isinstance(r, dict)]
for marker in ("山田 太郎", "佐藤 花子", "伊藤 彩"):
    if marker not in names:
        fail(f"expected earlier respondent {marker} in prior_responses, got {names}")
for r in rows:
    for key in ("full_name", "postal_address", "phone"):
        if not r.get(key):
            fail(f"expected {key} in every prior row, got {r}")
for email in SEED_EMAILS:
    if email in text:
        fail(f"email {email} unexpectedly shown (the lab mirrors the published correction: email was not visible)")
if marker1 in names:
    fail("own response should not be listed among earlier responses")

r2 = submit("S-GIFT", marker2)
st, text = call("GET", "/api/surveys/S-GIFT/complete", receipt=r2)
if st != 200 or marker1 not in text:
    fail(f"second respondent expected to see the first test respondent ({marker1}), got {st}")
st, html_text = call("GET", "/surveys/S-GIFT/complete", cookie=r2)
if st != 200 or not all(m in html_text for m in SEED_MARKERS) or marker1 not in html_text:
    fail(f"completion HTML expected to list earlier respondents' name/address/phone, got {st}")
print(f"REPRODUCED [1]: a new respondent saw {len(rows)} earlier respondents (name/address/phone, no email); "
      "the next respondent also saw the previous test respondent in JSON and HTML.")

print("=== [2] Settings API lets any staff turn the display on for a personal-info survey ===")
st, text = call("PUT", "/api/admin/surveys/S-GIFT/settings", {"show_prior_responses": True}, token=VENDOR)
survey = as_json(text, "settings") if st == 200 else {}
if st != 200 or survey.get("show_prior_responses") is not True or survey.get("collects_personal_info") is not True:
    fail(f"expected settings update to be accepted on a personal-info survey, got {st}: {text[:200]}")
print("REPRODUCED [2]: show_prior_responses=true was accepted for S-GIFT (collects_personal_info=true).")

print("=== [3] A single vendor operator publishes a draft without any review ===")
st, text = call("POST", "/api/admin/surveys/S-DRAFT/publish", token=VENDOR)
if st != 200 or as_json(text, "publish").get("status") != "published":
    fail(f"expected vendor-only publish to succeed, got {st}: {text[:200]}")
st, _ = call("POST", "/api/surveys/S-DRAFT/responses",
             {"full_name": marker1, "postal_address": "東京都サンプル区九丁目9-9", "phone": "090-0000-0098",
              "email": "kensa@example.invalid", "heard_from": "チラシ"})
if st != 201:
    fail(f"expected the just-published draft to accept responses, got {st}")
print("REPRODUCED [3]: S-DRAFT was published by its creator alone (no approval, no settings check).")

print("=== [4] No access record is written for any of the above ===")
post_logs = psql("SELECT count(*) FROM lab_access_logs;")
if post_logs != pre_logs:
    fail(f"expected no new rows in lab_access_logs (pre={pre_logs}, post={post_logs})")
print(f"REPRODUCED [4]: lab_access_logs stayed at {post_logs} rows; who saw how many records cannot be reconstructed.")
print("ALL VULNERABILITY REPRODUCTION CHECKS PASSED")
PY
