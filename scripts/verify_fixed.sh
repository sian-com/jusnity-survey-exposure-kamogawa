#!/usr/bin/env bash
# solution（多層修正済み）で、各層の修正を別々に確かめる。
# 1件でも期待と違えば終了コード 1 で止まる。最後に ALL FIXED VERIFICATION CHECKS PASSED を出す。
# 設定層を直すと攻撃そのものが止まるため、層2・層3の検査では DB の管理ロールで設定を一時的にオンへ戻してから確かめ、
# 終了時（失敗時を含む）に元へ戻す。
set -euo pipefail

cd "$(dirname "$0")/.."
PORT="${LAB_PORT:-23820}"

python3 - "$PORT" <<'PY'
import atexit
import json
import random
import signal
import subprocess
import sys
import time
import urllib.error
import urllib.request

PORT = sys.argv[1]
BASE = f"http://127.0.0.1:{PORT}"
SERVICE_ID = "jusnity-survey-portal-lab"
VENDOR_A, VENDOR_B, REVIEWER = "tok_vendor_alpha", "tok_vendor_bravo", "tok_office_reviewer"
SEED_MARKERS = [
    "山田 太郎", "佐藤 花子", "鈴木 一郎", "高橋 美咲", "田中 健太", "伊藤 彩",
    "サンプル区一丁目", "サンプル区二丁目", "サンプル区三丁目", "サンプル区四丁目", "サンプル区五丁目", "サンプル区六丁目",
    "090-0000-0011", "090-0000-0012", "090-0000-0013", "090-0000-0014", "090-0000-0015", "090-0000-0016",
    "taro.yamada@example.invalid", "hanako.sato@example.invalid", "aya.ito@example.invalid",
]
PERSONAL_KEYS = ("full_name", "postal_address", "phone", "email", "prior_responses")
restore_sql = []


def fail(msg):
    print(f"FAIL: {msg}", file=sys.stderr)
    cleanup()
    sys.exit(1)


def call(method, path, body=None, token=None, receipt=None, cookie=None, raw_body=None):
    data = None
    req = urllib.request.Request(f"{BASE}{path}", method=method)
    if body is not None or raw_body is not None:
        data = raw_body if raw_body is not None else json.dumps(body).encode("utf-8")
        req.add_header("Content-Type", "application/json")
    if token:
        req.add_header("Authorization", f"Bearer {token}")
    if receipt:
        req.add_header("X-Lab-Receipt", receipt)
    if cookie:
        req.add_header("Cookie", f"lab_receipt={cookie}")
    try:
        with urllib.request.urlopen(req, data=data, timeout=5) as r:
            return r.status, {k.lower(): v for k, v in r.headers.items()}, r.read().decode("utf-8", "replace")
    except urllib.error.HTTPError as e:
        return e.code, {k.lower(): v for k, v in e.headers.items()}, e.read().decode("utf-8", "replace")
    except Exception as e:  # 接続できない・タイムアウトなどは合格にしない
        return -1, {}, f"ERR: {e}"


def as_json(text, label):
    try:
        return json.loads(text)
    except Exception:
        fail(f"{label}: response is not JSON: {text[:200]}")


def psql(sql, check=True):
    p = subprocess.run(
        ["docker", "compose", "exec", "-T", "db", "psql", "-U", "postgres", "-d", "lab_survey",
         "-q", "-t", "-A", "-v", "ON_ERROR_STOP=1", "-c", sql],
        capture_output=True, text=True, timeout=60,
    )
    if p.returncode != 0:
        if check:
            fail(f"psql failed (rc={p.returncode}): {p.stderr.strip()[-300:]}")
        return None
    return p.stdout.strip()


def cleanup():
    while restore_sql:
        psql(restore_sql.pop(), check=False)


atexit.register(cleanup)


def _on_signal(signum, _frame):
    cleanup()
    sys.exit(128 + signum)


signal.signal(signal.SIGINT, _on_signal)
signal.signal(signal.SIGTERM, _on_signal)


def expect(label, got_status, want_status, text, want_detail=None):
    if got_status != want_status:
        fail(f"{label}: expected HTTP {want_status}, got {got_status}: {text[:200]}")
    if want_detail is not None:
        d = as_json(text, label)
        if d != {"detail": want_detail}:
            fail(f"{label}: expected body {{'detail': {want_detail!r}}}, got {d}")


def submit(code, name, heard_from="SNS"):
    body = {
        "full_name": name,
        "postal_address": "東京都サンプル区九丁目9-9",
        "phone": "090-0000-0099",
        "email": "kensa@example.invalid",
        "heard_from": heard_from,
    }
    st, _, text = call("POST", f"/api/surveys/{code}/responses", body)
    expect(f"submit {code}", st, 201, text)
    receipt = as_json(text, "submit").get("receipt")
    if not isinstance(receipt, str) or not receipt.startswith("rcp_"):
        fail(f"submit {code}: no receipt in response")
    return receipt


def admin_survey(code):
    st, _, text = call("GET", f"/api/admin/surveys/{code}", token=VENDOR_A)
    expect(f"admin get {code}", st, 200, text)
    return as_json(text, "admin get")


def no_leak(label, text, extra=()):
    for m in list(SEED_MARKERS) + list(extra):
        if m in text:
            fail(f"{label}: personal-info marker {m!r} leaked")


CHK_NAME = "chk_no_prior_with_personal_info"
CHK_DEF = "CHECK (NOT (collects_personal_info AND show_prior_responses))"


def force(sql_on, want, sql_off):
    psql(f"ALTER TABLE lab_surveys DROP CONSTRAINT IF EXISTS {CHK_NAME};")
    restore_sql.append(f"ALTER TABLE lab_surveys ADD CONSTRAINT {CHK_NAME} {CHK_DEF};")
    out = psql(sql_on)
    if out.splitlines()[:1] != [want]:
        fail(f"forcing setting returned {out!r}, expected first line {want!r}")
    restore_sql.append(sql_off)


def main():
    print(f"=== [0] Waiting for service readiness ({BASE}/ready) and checking host port bindings ===")
    ready = False
    for _ in range(40):
        st, _, text = call("GET", "/ready")
        if st == 200:
            try:
                d = json.loads(text)
                if d.get("service") == SERVICE_ID:
                    if d.get("variant") != "hardened-solution":
                        fail(
                            f"{SERVICE_ID} on {BASE} has variant={d.get('variant')!r}, expected 'hardened-solution' "
                            "(stop the other branch with 'docker compose down -v' first)"
                        )
                    ready = True
                    break
            except Exception:
                ready = False
        time.sleep(1)
    if not ready:
        fail(f"{SERVICE_ID} (hardened-solution) did not become ready on {BASE}")

    for svc, want in (("api", None), ("db", None), ("gateway", PORT)):
        cid = subprocess.run(["docker", "compose", "ps", "-q", svc], capture_output=True, text=True).stdout.strip()
        if not cid:
            fail(f"container for service {svc} not found")
        ports = json.loads(subprocess.check_output(["docker", "inspect", "-f", "{{json .NetworkSettings.Ports}}", cid], text=True))
        bound = [(k, b) for k, v in ports.items() for b in (v or [])]
        if want is None and bound:
            fail(f"{svc} publishes host ports: {bound}")
        if want is not None and (len(bound) != 1 or bound[0][1].get("HostIp") != "127.0.0.1" or bound[0][1].get("HostPort") != want):
            fail(f"gateway must publish only 127.0.0.1:{want}, got {bound}")

    start_max_id = psql("SELECT coalesce(max(log_id), 0) FROM lab_access_logs;")
    if not start_max_id.isdigit():
        fail(f"unexpected log id output {start_max_id!r}")

    kana = "アイウエオカキクケコサシスセソタチツテト"
    def marker():
        return "検査 " + "".join(random.choice(kana) for _ in range(6))
    m1, m2, m3, m4 = marker(), marker(), marker(), marker()
    receipts = {}

    print("=== [1] Layer 1 (settings): display is off for the personal-info survey and cannot be turned on ===")
    s = admin_survey("S-GIFT")
    if s.get("show_prior_responses") is not False or s.get("collects_personal_info") is not True:
        fail(f"S-GIFT expected show_prior_responses=false and collects_personal_info=true, got {s}")
    receipts["R1"] = submit("S-GIFT", m1)
    st, hdr, text = call("GET", "/api/surveys/S-GIFT/complete", receipt=receipts["R1"])
    expect("R1 complete", st, 200, text)
    d = as_json(text, "R1 complete")
    if d.get("show_prior_responses") is not False or d.get("summary") or d.get("prior_responses"):
        fail(f"R1 complete expected the display to be off (no prior responses, no summary), got {d}")
    no_leak("R1 complete", text)

    attempts = [
        (VENDOR_A, {"show_prior_responses": True}, 409, "prior_responses_display_not_allowed_for_personal_info"),
        (VENDOR_A, {"show_prior_responses": "true"}, 422, "invalid_setting_value"),
        (VENDOR_A, {"show_prior_responses": 1}, 422, "invalid_setting_value"),
        (VENDOR_A, {"collects_personal_info": False, "show_prior_responses": True}, 422, "unsupported_setting"),
        (REVIEWER, {"show_prior_responses": True}, 409, "prior_responses_display_not_allowed_for_personal_info"),
    ]
    for tok, body, want, detail in attempts:
        st, _, text = call("PUT", "/api/admin/surveys/S-GIFT/settings", body, token=tok)
        expect(f"PUT S-GIFT {body}", st, want, text, detail)
    st, _, text = call("PUT", "/api/admin/surveys/S-GIFT/settings", {"show_prior_responses": True})
    expect("PUT S-GIFT without token", st, 401, text, "authentication_required")
    s = admin_survey("S-GIFT")
    if s.get("show_prior_responses") is not False or s.get("collects_personal_info") is not True:
        fail(f"S-GIFT settings changed by rejected requests: {s}")

    st, _, text = call("PUT", "/api/admin/surveys/S-POLL/settings", {"show_prior_responses": False}, token=VENDOR_B)
    expect("non-creator vendor PUT S-POLL", st, 403, text, "forbidden")
    st, hdr, text = call("PUT", "/api/admin/surveys/S-POLL/settings", {"show_prior_responses": True}, token=VENDOR_A)
    expect("PUT S-POLL (no personal info)", st, 200, text)
    if hdr.get("cache-control") != "no-store":
        fail(f"PUT settings must send Cache-Control: no-store, got {hdr.get('cache-control')!r}")
    if as_json(text, "S-POLL").get("show_prior_responses") is not True:
        fail("S-POLL settings update did not take effect")
    st, _, text = call("POST", "/api/surveys/S-POLL/responses", {"heard_from": "チラシ"})
    expect("submit S-POLL", st, 201, text)
    receipts["P1"] = as_json(text, "submit S-POLL")["receipt"]
    st, _, text = call("GET", "/api/surveys/S-POLL/complete", receipt=receipts["P1"])
    expect("P1 complete", st, 200, text)
    if as_json(text, "P1 complete").get("show_prior_responses") is not True:
        fail(f"S-POLL completion expected show_prior_responses=true, got {text[:200]}")
    print("PASS [1]: S-GIFT display is off; 5 enabling variants were rejected (409/422), 1 without token (401), "
          "and non-creator update (403); S-POLL (no personal info) can still enable its summary.")

    print("=== [2] Layer 2 (response data): forced ON, the completion screen still returns only an aggregate ===")
    force("UPDATE lab_surveys SET show_prior_responses = TRUE WHERE survey_code = 'S-GIFT' RETURNING show_prior_responses;", "t",
          "UPDATE lab_surveys SET show_prior_responses = FALSE WHERE survey_code = 'S-GIFT';")
    receipts["R2"] = submit("S-GIFT", m2, "チラシ")
    receipts["R3"] = submit("S-GIFT", m3, "知人の紹介")
    gift_total = int(psql("SELECT count(*) FROM lab_survey_responses WHERE survey_code = 'S-GIFT';"))
    st, hdr, text = call("GET", "/api/surveys/S-GIFT/complete", receipt=receipts["R3"])
    expect("R3 complete API", st, 200, text)
    if hdr.get("cache-control") != "no-store":
        fail(f"completion API must send Cache-Control: no-store, got {hdr.get('cache-control')!r}")
    no_leak("R3 complete API", text, (m1, m2))
    d = as_json(text, "R3 complete API")
    if set(d) & set(PERSONAL_KEYS):
        fail(f"completion API contains per-person keys: {sorted(set(d) & set(PERSONAL_KEYS))}")
    summ = d.get("summary") or {}
    if (summ.get("total_responses") != gift_total or not isinstance(summ.get("heard_from"), dict)
            or sum(summ["heard_from"].values()) != gift_total):
        fail(f"completion API summary expected total {gift_total}, got {d}")
    st, _, text = call("GET", "/api/surveys/S-POLL/complete", receipt=receipts["P1"])
    expect("P1 complete (layer 2)", st, 200, text)
    summ = as_json(text, "P1 complete").get("summary") or {}
    if (not isinstance(summ.get("heard_from"), dict) or summ.get("total_responses", 0) < 4
            or sum(summ["heard_from"].values()) != summ["total_responses"]):
        fail(f"S-POLL completion expected an aggregate summary, got {text[:300]}")
    st, hdr, text = call("GET", "/surveys/S-GIFT/complete", cookie=receipts["R3"])
    expect("R3 complete HTML", st, 200, text)
    if hdr.get("cache-control") != "no-store" or "回答の集計" not in text:
        fail("completion HTML must be no-store and show the aggregate")
    no_leak("R3 complete HTML", text, (m1, m2))
    st, _, text = call("GET", "/api/surveys/S-GIFT/complete")
    expect("complete without receipt", st, 401, text, "receipt_required")
    st, _, text = call("GET", "/api/surveys/S-GIFT/complete", receipt="rcp_not_issued_" + str(random.randint(1000, 9999)))
    expect("complete with unknown receipt", st, 401, text, "receipt_required")
    st, _, text = call("GET", "/api/surveys/S-GIFT/complete", receipt=receipts["P1"])
    expect("complete with other survey receipt", st, 403, text, "receipt_for_other_survey")
    cleanup()
    if psql("SELECT show_prior_responses FROM lab_surveys WHERE survey_code = 'S-GIFT';") != "f":
        fail("S-GIFT setting was not restored to off")
    if psql(f"SELECT count(*) FROM pg_constraint WHERE conrelid = 'lab_surveys'::regclass AND conname = '{CHK_NAME}';") != "1":
        fail(f"DB constraint {CHK_NAME} was not restored after cleanup")
    print(f"PASS [2]: with the setting forced ON, JSON and HTML returned only an aggregate of {gift_total} responses "
          "(no names/addresses/phones/emails, no-store); 401/401/403 for missing/unknown/other-survey receipts.")

    print("=== [3] Layer 3 (pre-publish review): settings check + approval by a reviewer other than the creator ===")
    out = psql("UPDATE lab_surveys SET status = 'draft', show_prior_responses = FALSE, approved_by = NULL, approved_at = NULL "
               "WHERE survey_code IN ('S-DRAFT', 'S-DRAFT2') RETURNING survey_code;")
    if sorted(out.splitlines()) != ["S-DRAFT", "S-DRAFT2"]:
        fail(f"could not reset draft fixtures: {out!r}")
    st, _, text = call("POST", "/api/admin/surveys/S-DRAFT/publish", token=VENDOR_A)
    expect("creator publishes alone", st, 409, text, "approval_required")
    st, _, text = call("POST", "/api/surveys/S-DRAFT/responses", {"full_name": m4, "postal_address": "東京都サンプル区九丁目9-9",
                       "phone": "090-0000-0098", "email": "kensa@example.invalid", "heard_from": "SNS"})
    expect("draft must not accept responses", st, 404, text, "survey_not_open")
    st, _, text = call("GET", "/surveys/S-DRAFT")
    expect("draft form page", st, 404, text)
    st, _, text = call("POST", "/api/admin/surveys/S-DRAFT/approve", token=VENDOR_A)
    expect("creator self-approval", st, 403, text, "reviewer_role_required")
    st, _, text = call("POST", "/api/admin/surveys/S-DRAFT/approve", token=VENDOR_B)
    expect("other vendor approval", st, 403, text, "reviewer_role_required")
    st, _, text = call("POST", "/api/admin/surveys/S-DRAFT/publish", token=VENDOR_A)
    expect("publish after rejected approvals", st, 409, text, "approval_required")
    st, _, text = call("POST", "/api/admin/surveys/S-DRAFT/approve")
    expect("approve without token", st, 401, text, "authentication_required")
    st, hdr, text = call("POST", "/api/admin/surveys/S-DRAFT/approve", token=REVIEWER)
    expect("reviewer approval", st, 200, text)
    if hdr.get("cache-control") != "no-store":
        fail(f"POST approve must send Cache-Control: no-store, got {hdr.get('cache-control')!r}")
    d = as_json(text, "approve")
    if d.get("status") != "draft" or d.get("approved_by") != 3:
        fail(f"approval expected status=draft approved_by=3, got {d}")
    st, _, text = call("PUT", "/api/admin/surveys/S-DRAFT/settings", {"show_prior_responses": False}, token=VENDOR_B)
    expect("non-creator vendor PUT S-DRAFT", st, 403, text, "forbidden")
    if admin_survey("S-DRAFT").get("approved_by") != 3:
        fail("rejected non-creator settings change must not revoke approval")
    st, _, text = call("POST", "/api/admin/surveys/S-DRAFT/publish", token=VENDOR_B)
    expect("non-creator vendor publish", st, 403, text, "forbidden")
    st, hdr, text = call("POST", "/api/admin/surveys/S-DRAFT/publish", token=VENDOR_A)
    expect("creator publish after approval", st, 200, text)
    if hdr.get("cache-control") != "no-store":
        fail(f"POST publish must send Cache-Control: no-store, got {hdr.get('cache-control')!r}")
    if as_json(text, "publish").get("status") != "published":
        fail("publish did not set status=published")
    st, _, text = call("POST", "/api/surveys/S-DRAFT/responses", {"full_name": m4, "postal_address": "東京都サンプル区九丁目9-9",
                       "phone": "090-0000-0098", "email": "kensa@example.invalid", "heard_from": "SNS"})
    expect("published survey accepts responses", st, 201, text)
    st, _, text = call("GET", "/surveys/S-DRAFT")
    expect("published form page", st, 200, text)

    force("UPDATE lab_surveys SET show_prior_responses = TRUE WHERE survey_code = 'S-DRAFT2' RETURNING show_prior_responses;", "t",
          "UPDATE lab_surveys SET show_prior_responses = FALSE, approved_by = NULL, approved_at = NULL WHERE survey_code = 'S-DRAFT2';")
    st, _, text = call("POST", "/api/admin/surveys/S-DRAFT2/approve", token=REVIEWER)
    expect("approve with dangerous setting", st, 409, text, "settings_check_failed")
    out = psql("UPDATE lab_surveys SET approved_by = 3, approved_at = NOW() WHERE survey_code = 'S-DRAFT2' RETURNING approved_by;")
    if out.splitlines()[:1] != ["3"]:
        fail(f"could not simulate an earlier approval: {out!r}")
    st, _, text = call("POST", "/api/admin/surveys/S-DRAFT2/publish", token=VENDOR_B)
    expect("publish with dangerous setting (already approved)", st, 409, text, "settings_check_failed")
    st, _, text = call("POST", "/api/surveys/S-DRAFT2/responses", {"full_name": m4, "postal_address": "東京都サンプル区九丁目9-9",
                       "phone": "090-0000-0098", "email": "kensa@example.invalid", "heard_from": "SNS"})
    expect("unpublished S-DRAFT2 accepts no responses", st, 404, text, "survey_not_open")
    cleanup()
    st, _, text = call("POST", "/api/admin/surveys/S-DRAFT2/approve", token=REVIEWER)
    expect("approve S-DRAFT2 with safe setting", st, 200, text)
    st, _, text = call("PUT", "/api/admin/surveys/S-DRAFT2/settings", {"show_prior_responses": False}, token=VENDOR_B)
    expect("settings change on approved draft", st, 200, text)
    if as_json(text, "settings").get("approved_by") is not None:
        fail("changing settings of a draft must revoke the approval")
    st, _, text = call("POST", "/api/admin/surveys/S-DRAFT2/publish", token=VENDOR_B)
    expect("publish after approval was revoked", st, 409, text, "approval_required")
    print("PASS [3]: creator-only publish, self/other-vendor approval, non-creator vendor update/publish and dangerous settings were refused; "
          "reviewer approval -> creator publish works; settings changes revoke approval.")

    print("=== [4] Layer 4 (records): exact 1-to-1 records without personal info, append-only for the app role ===")
    raw = psql("SELECT coalesce(json_agg(t ORDER BY log_id)::text, '[]') FROM (SELECT log_id, actor_kind, actor_ref, action, "
               f"target_ref, decision, returned_count FROM lab_access_logs WHERE log_id > {start_max_id}) t;")
    rows = json.loads(raw or "[]")
    ids = json.loads(psql("SELECT coalesce(json_object_agg(receipt_token, response_id)::text, '{}') FROM lab_survey_responses "
                          "WHERE receipt_token IN (" + ",".join("'" + r + "'" for r in receipts.values()) + ");"))
    resp = {k: f"response:{ids[v]}" for k, v in receipts.items()}
    G, P, D, D2 = "survey:S-GIFT", "survey:S-POLL", "survey:S-DRAFT", "survey:S-DRAFT2"
    expected = [
        ("respondent", resp["R1"], "view_complete_api", G, "allowed", 0),
        ("staff", "staff:1", "update_settings", G, "denied_policy", 0),
        ("staff", "staff:1", "update_settings", G, "denied_invalid", 0),
        ("staff", "staff:1", "update_settings", G, "denied_invalid", 0),
        ("staff", "staff:1", "update_settings", G, "denied_invalid", 0),
        ("staff", "staff:3", "update_settings", G, "denied_policy", 0),
        ("anonymous", "-", "update_settings", G, "denied_unauthenticated", 0),
        ("staff", "staff:2", "update_settings", P, "denied_forbidden", 0),
        ("staff", "staff:1", "update_settings", P, "allowed", 0),
        ("respondent", resp["P1"], "view_complete_api", P, "allowed", 0),
        ("respondent", resp["R3"], "view_complete_api", G, "allowed", 0),
        ("respondent", resp["P1"], "view_complete_api", P, "allowed", 0),
        ("respondent", resp["R3"], "view_complete_page", G, "allowed", 0),
        ("anonymous", "-", "view_complete_api", G, "denied_unauthenticated", 0),
        ("anonymous", "-", "view_complete_api", G, "denied_unauthenticated", 0),
        ("respondent", resp["P1"], "view_complete_api", G, "denied_forbidden", 0),
        ("staff", "staff:1", "publish", D, "denied_unapproved", 0),
        ("staff", "staff:1", "approve", D, "denied_forbidden", 0),
        ("staff", "staff:2", "approve", D, "denied_forbidden", 0),
        ("staff", "staff:1", "publish", D, "denied_unapproved", 0),
        ("anonymous", "-", "approve", D, "denied_unauthenticated", 0),
        ("staff", "staff:3", "approve", D, "allowed", 0),
        ("staff", "staff:2", "update_settings", D, "denied_forbidden", 0),
        ("staff", "staff:2", "publish", D, "denied_forbidden", 0),
        ("staff", "staff:1", "publish", D, "allowed", 0),
        ("staff", "staff:3", "approve", D2, "denied_settings_check", 0),
        ("staff", "staff:2", "publish", D2, "denied_settings_check", 0),
        ("staff", "staff:3", "approve", D2, "allowed", 0),
        ("staff", "staff:2", "update_settings", D2, "allowed", 0),
        ("staff", "staff:2", "publish", D2, "denied_unapproved", 0),
    ]
    actual = [(r["actor_kind"], r["actor_ref"], r["action"], r["target_ref"], r["decision"], r["returned_count"]) for r in rows]
    if actual != expected:
        fail("audit rows mismatch\nexpected (%d): %s\nactual   (%d): %s" % (len(expected), expected, len(actual), actual))
    for secret in SEED_MARKERS + [m1, m2, m3, m4, "rcp_", "tok_", "090-0000", "@example.invalid", "サンプル区"]:
        if secret in raw:
            fail(f"sensitive value {secret!r} found in lab_access_logs")

    probe = r'''
import json, os, psycopg
out = {}
with psycopg.connect(os.environ["DATABASE_URL"], autocommit=True) as conn:
    out["super"] = conn.execute("SELECT usesuper FROM pg_user WHERE usename = current_user").fetchone()[0]
    for name, q in [
        ("logs_select", "SELECT * FROM lab_access_logs LIMIT 1"),
        ("logs_update", "UPDATE lab_access_logs SET decision = 'allowed'"),
        ("logs_delete", "DELETE FROM lab_access_logs"),
        ("responses_select_full_name", "SELECT full_name FROM lab_survey_responses LIMIT 1"),
        ("responses_select_postal_address", "SELECT postal_address FROM lab_survey_responses LIMIT 1"),
        ("responses_select_phone", "SELECT phone FROM lab_survey_responses LIMIT 1"),
        ("responses_select_email", "SELECT email FROM lab_survey_responses LIMIT 1"),
        ("responses_update", "UPDATE lab_survey_responses SET full_name = 'x'"),
        ("responses_delete", "DELETE FROM lab_survey_responses"),
        ("staff_display_name", "SELECT display_name FROM lab_staff_accounts LIMIT 1"),
        ("surveys_collects_update", "UPDATE lab_surveys SET collects_personal_info = FALSE"),
    ]:
        try:
            with conn.transaction():
                conn.execute(q)
                raise RuntimeError("rollback-probe")
        except psycopg.Error as e:
            out[name] = e.sqlstate
        except RuntimeError:
            out[name] = "SUCCEEDED"
print(json.dumps(out))
'''
    p = subprocess.run(["docker", "compose", "exec", "-T", "api", "python3", "-c", probe], capture_output=True, text=True, timeout=60)
    if p.returncode != 0:
        fail(f"privilege probe failed to run: {p.stderr.strip()[-300:]}")
    res = json.loads(p.stdout.strip() or "{}")
    if res.get("super") is not False:
        fail(f"app role must not be superuser: {res}")
    bad = {k: v for k, v in res.items() if k != "super" and v != "42501"}
    if bad or len(res) != 12:
        fail(f"app role privilege checks expected 42501 for all, got {res}")
    print(f"PASS [4]: {len(actual)} requests matched lab_access_logs 1-to-1 with no personal info/receipts/tokens; "
          "the app role cannot read PII columns or read/update/delete the records (42501).")
    print("ALL FIXED VERIFICATION CHECKS PASSED")


try:
    main()
finally:
    cleanup()
PY
