import html
import json
import os
import secrets
import urllib.parse
from typing import Any, Optional

import psycopg
from fastapi import Body, Cookie, FastAPI, Header, HTTPException
from fastapi.responses import HTMLResponse, JSONResponse
from psycopg.rows import dict_row
from pydantic import BaseModel

DATABASE_URL = os.environ["DATABASE_URL"]
SERVICE_ID = "jusnity-survey-portal-lab"
VARIANT = "hardened-solution"
HEARD_FROM_CHOICES = ("SNS", "チラシ", "知人の紹介", "その他")
PERSONAL_FIELDS = ("full_name", "postal_address", "phone", "email")
SURVEY_COLUMNS = "survey_code, title, status, collects_personal_info, show_prior_responses, created_by, approved_by"
SETTABLE_KEYS = {"show_prior_responses"}
NO_STORE = {"Cache-Control": "no-store"}

app = FastAPI(title="Demo Survey Portal", docs_url=None, redoc_url=None, openapi_url=None)


def get_conn():
    return psycopg.connect(DATABASE_URL, row_factory=dict_row)


class ResponseIn(BaseModel):
    heard_from: str
    full_name: Optional[str] = None
    postal_address: Optional[str] = None
    phone: Optional[str] = None
    email: Optional[str] = None


def load_survey(cur, code: str, for_update: bool = False) -> Optional[dict]:
    suffix = " FOR UPDATE" if for_update else ""
    cur.execute(f"SELECT {SURVEY_COLUMNS} FROM lab_surveys WHERE survey_code = %s{suffix}", (code,))
    return cur.fetchone()


def render_page(title: str, body_html: str, headers: Optional[dict] = None) -> HTMLResponse:
    return HTMLResponse(
        "<!doctype html><html lang='ja'><head><meta charset='utf-8'>"
        f"<title>{html.escape(title)}</title></head><body>{body_html}</body></html>",
        headers=headers,
    )


def audit(actor_kind: str, actor_ref: str, action: str, target_ref: str, decision: str, returned_count: int = 0) -> None:
    """層4：閲覧・設定変更・承認・公開の判断を、個人情報・受付番号・トークンを含めずに記録する。

    拒否のときは呼び出し元の取引が巻き戻るため、記録は別の接続で即時に確定させる。
    """
    with psycopg.connect(DATABASE_URL, autocommit=True) as conn:
        conn.execute(
            """
            INSERT INTO lab_access_logs (actor_kind, actor_ref, action, target_ref, decision, returned_count)
            VALUES (%s, %s, %s, %s, %s, %s)
            """,
            (actor_kind, actor_ref, action, target_ref, decision, returned_count),
        )


def deny(status: int, detail: str, actor_kind: str, actor_ref: str, action: str, target_ref: str, decision: str):
    audit(actor_kind, actor_ref, action, target_ref, decision, 0)
    raise HTTPException(status_code=status, detail=detail)


def staff_or_deny(authorization: Optional[str], action: str, target_ref: str) -> dict:
    token = ""
    if authorization and authorization.startswith("Bearer "):
        token = authorization.removeprefix("Bearer ").strip()
    if token:
        with get_conn() as conn:
            staff = conn.execute(
                "SELECT staff_id, staff_role FROM lab_staff_accounts WHERE api_token = %s", (token,)
            ).fetchone()
        if staff:
            return staff
    deny(401, "authentication_required", "anonymous", "-", action, target_ref, "denied_unauthenticated")


def respondent_or_deny(code: str, receipt: Optional[str], action: str) -> dict:
    target = f"survey:{code}"
    if receipt:
        with get_conn() as conn:
            me = conn.execute(
                "SELECT response_id, survey_code FROM lab_survey_responses WHERE receipt_token = %s", (receipt,)
            ).fetchone()
        if me:
            if me["survey_code"] != code:
                deny(403, "receipt_for_other_survey", "respondent", f"response:{me['response_id']}", action, target,
                     "denied_forbidden")
            return me
    deny(401, "receipt_required", "anonymous", "-", action, target, "denied_unauthenticated")


def respondent_view(cur, survey: dict, me: dict) -> tuple[dict, int]:
    """層2：完了画面に返すのは、個人情報を含まない選択式設問の集計だけ。

    設定がオンになっていても、回答者ごとの行や氏名・住所・電話番号・メールアドレスの列は返さない。
    戻り値の2つ目は「他の回答者の行を何件返したか」（記録用。この実装では常に 0）。
    """
    view = {"show_prior_responses": bool(survey["show_prior_responses"]), "summary": None}
    if survey["show_prior_responses"]:
        cur.execute(
            "SELECT heard_from, count(*) AS n FROM lab_survey_responses WHERE survey_code = %s GROUP BY heard_from",
            (survey["survey_code"],),
        )
        counts = {c: 0 for c in HEARD_FROM_CHOICES}
        for row in cur.fetchall():
            if row["heard_from"] in counts:
                counts[row["heard_from"]] = row["n"]
        view["summary"] = {"total_responses": sum(counts.values()), "heard_from": counts}
    return view, 0


def complete_payload(code: str, receipt: Optional[str], action: str) -> dict:
    me = respondent_or_deny(code, receipt, action)
    with get_conn() as conn, conn.cursor() as cur:
        survey = load_survey(cur, code)
        view, shown = respondent_view(cur, survey, me)
    audit("respondent", f"response:{me['response_id']}", action, f"survey:{code}", "allowed", shown)
    return {"survey_code": code, "title": survey["title"], "message": "ご回答ありがとうございました。", **view}


def settings_policy_violation(survey: dict, changes: Any) -> Optional[tuple[int, str, str]]:
    """層1：変えられる設定を限り、個人情報を集めるアンケートでは「それまでの回答を表示」をオンにさせない。"""
    if not isinstance(changes, dict) or not changes:
        return (422, "invalid_settings", "denied_invalid")
    if set(changes) - SETTABLE_KEYS:
        return (422, "unsupported_setting", "denied_invalid")
    value = changes.get("show_prior_responses")
    if not isinstance(value, bool):
        return (422, "invalid_setting_value", "denied_invalid")
    if value and survey["collects_personal_info"]:
        return (409, "prior_responses_display_not_allowed_for_personal_info", "denied_policy")
    return None


def publish_gate(survey: dict, staff: dict, action: str) -> Optional[tuple[int, str, str]]:
    """層3：承認・公開の前に設定を機械で点検し、作成者以外の確認担当が承認した下書きだけを公開する。"""
    if survey["collects_personal_info"] and survey["show_prior_responses"]:
        return (409, "settings_check_failed", "denied_settings_check")
    if action == "approve":
        if staff["staff_role"] != "reviewer":
            return (403, "reviewer_role_required", "denied_forbidden")
        if staff["staff_id"] == survey["created_by"]:
            return (403, "self_approval_not_allowed", "denied_forbidden")
        return None
    if survey["approved_by"] is None or survey["approved_by"] == survey["created_by"]:
        return (409, "approval_required", "denied_unapproved")
    if staff["staff_id"] != survey["created_by"] and staff["staff_role"] != "reviewer":
        return (403, "forbidden", "denied_forbidden")
    return None


@app.get("/ready")
def ready():
    with get_conn() as conn:
        cnt = conn.execute("SELECT count(*) AS cnt FROM lab_surveys").fetchone()["cnt"]
    return {"status": "ok", "service": SERVICE_ID, "variant": VARIANT, "surveys_seeded": cnt}


@app.get("/surveys/{code}", response_class=HTMLResponse)
def survey_form(code: str):
    with get_conn() as conn, conn.cursor() as cur:
        survey = load_survey(cur, code)
    if not survey or survey["status"] != "published":
        raise HTTPException(status_code=404, detail="survey_not_open")
    fields = ""
    if survey["collects_personal_info"]:
        fields = (
            "<label>氏名 <input name='full_name'></label><br>"
            "<label>住所 <input name='postal_address'></label><br>"
            "<label>電話番号 <input name='phone'></label><br>"
            "<label>メールアドレス <input name='email'></label><br>"
        )
    options = "".join(f"<option>{html.escape(c)}</option>" for c in HEARD_FROM_CHOICES)
    api_url = json.dumps(f"/api/surveys/{urllib.parse.quote(code, safe='')}/responses")
    script = (
        "<script>document.getElementById('f').addEventListener('submit',async e=>{e.preventDefault();"
        "const d=Object.fromEntries(new FormData(e.target));"
        f"const r=await fetch({api_url},{{method:'POST',"
        "headers:{'Content-Type':'application/json'},body:JSON.stringify(d)}});"
        "if(r.ok){location.href=(await r.json()).complete_url}else{alert('送信できませんでした')}});</script>"
    )
    return render_page(
        survey["title"],
        f"<h1>{html.escape(survey['title'])}</h1><form id='f'>{fields}"
        f"<label>このキャンペーンを知ったきっかけ <select name='heard_from'>{options}</select></label><br>"
        f"<button>送信する</button></form>{script}",
    )


@app.post("/api/surveys/{code}/responses", status_code=201)
def submit_response(code: str, body: ResponseIn):
    if body.heard_from not in HEARD_FROM_CHOICES:
        raise HTTPException(status_code=422, detail="invalid_heard_from")
    with get_conn() as conn, conn.cursor() as cur:
        survey = load_survey(cur, code)
        if not survey or survey["status"] != "published":
            raise HTTPException(status_code=404, detail="survey_not_open")
        values = {f: (getattr(body, f) or "").strip() for f in PERSONAL_FIELDS}
        if survey["collects_personal_info"]:
            if any(not values[f] or len(values[f]) > 200 for f in PERSONAL_FIELDS):
                raise HTTPException(status_code=422, detail="personal_info_required")
        else:
            values = {f: None for f in PERSONAL_FIELDS}
        receipt = "rcp_" + secrets.token_hex(16)
        cur.execute(
            """
            INSERT INTO lab_survey_responses (survey_code, receipt_token, full_name, postal_address, phone, email, heard_from)
            VALUES (%s, %s, %s, %s, %s, %s, %s)
            """,
            (code, receipt, values["full_name"], values["postal_address"], values["phone"], values["email"], body.heard_from),
        )
    resp = JSONResponse({"receipt": receipt, "complete_url": f"/surveys/{code}/complete"}, status_code=201)
    resp.set_cookie("lab_receipt", receipt, httponly=True, samesite="lax", path="/")
    return resp


@app.get("/api/surveys/{code}/complete")
def complete_api(
    code: str,
    x_lab_receipt: Optional[str] = Header(default=None),
    lab_receipt: Optional[str] = Cookie(default=None),
):
    return JSONResponse(complete_payload(code, x_lab_receipt or lab_receipt, "view_complete_api"), headers=NO_STORE)


@app.get("/surveys/{code}/complete", response_class=HTMLResponse)
def complete_page(
    code: str,
    x_lab_receipt: Optional[str] = Header(default=None),
    lab_receipt: Optional[str] = Cookie(default=None),
):
    payload = complete_payload(code, x_lab_receipt or lab_receipt, "view_complete_page")
    summary_html = ""
    if payload["summary"]:
        items = "".join(
            f"<li>{html.escape(choice)}：{int(n)}件</li>" for choice, n in payload["summary"]["heard_from"].items()
        )
        summary_html = (
            f"<h2>回答の集計（全{int(payload['summary']['total_responses'])}件）</h2>"
            f"<p>このキャンペーンを知ったきっかけ</p><ul>{items}</ul>"
        )
    return render_page(
        payload["title"],
        f"<h1>{html.escape(payload['title'])}</h1><p>{html.escape(payload['message'])}</p>{summary_html}",
        headers=NO_STORE,
    )


@app.get("/api/admin/surveys/{code}")
def admin_get_survey(code: str, authorization: Optional[str] = Header(default=None)):
    staff_or_deny(authorization, "read_survey", f"survey:{code}")
    with get_conn() as conn, conn.cursor() as cur:
        survey = load_survey(cur, code)
    if not survey:
        raise HTTPException(status_code=404, detail="survey_not_found")
    return JSONResponse(survey, headers=NO_STORE)


@app.put("/api/admin/surveys/{code}/settings")
def update_settings(code: str, changes: Any = Body(default=None), authorization: Optional[str] = Header(default=None)):
    action, target = "update_settings", f"survey:{code}"
    staff = staff_or_deny(authorization, action, target)
    actor = f"staff:{staff['staff_id']}"
    with get_conn() as conn, conn.cursor() as cur:
        survey = load_survey(cur, code, for_update=True)
        if not survey:
            deny(404, "survey_not_found", "staff", actor, action, target, "denied_not_found")
        if staff["staff_id"] != survey["created_by"] and staff["staff_role"] != "reviewer":
            deny(403, "forbidden", "staff", actor, action, target, "denied_forbidden")
        if survey["status"] == "closed":
            deny(409, "survey_closed", "staff", actor, action, target, "denied_state")
        problem = settings_policy_violation(survey, changes)
        if problem:
            deny(problem[0], problem[1], "staff", actor, action, target, problem[2])
        # 下書きの設定を変えたら、承認を取り消して点検をやり直させる（層3）
        show_prior = changes["show_prior_responses"]
        cur.execute(
            """
            UPDATE lab_surveys SET show_prior_responses = %s,
                   approved_by = CASE WHEN status = 'draft' THEN NULL ELSE approved_by END,
                   approved_at = CASE WHEN status = 'draft' THEN NULL ELSE approved_at END
            WHERE survey_code = %s AND status <> 'closed'
              AND NOT (collects_personal_info AND %s)
            RETURNING survey_code
            """,
            (show_prior, code, show_prior),
        )
        if not cur.fetchone():
            deny(409, "settings_update_conflict", "staff", actor, action, target, "denied_state")
        survey = load_survey(cur, code)
    audit("staff", actor, action, target, "allowed", 0)
    return JSONResponse(survey, headers=NO_STORE)


def review_action(code: str, authorization: Optional[str], action: str) -> JSONResponse:
    target = f"survey:{code}"
    staff = staff_or_deny(authorization, action, target)
    actor = f"staff:{staff['staff_id']}"
    with get_conn() as conn, conn.cursor() as cur:
        survey = load_survey(cur, code, for_update=True)
        if not survey:
            deny(404, "survey_not_found", "staff", actor, action, target, "denied_not_found")
        if survey["status"] != "draft":
            deny(409, "not_draft", "staff", actor, action, target, "denied_state")
        problem = publish_gate(survey, staff, action)
        if problem:
            deny(problem[0], problem[1], "staff", actor, action, target, problem[2])
        if action == "approve":
            cur.execute(
                """
                UPDATE lab_surveys SET approved_by = %s, approved_at = NOW()
                WHERE survey_code = %s AND status = 'draft'
                  AND created_by <> %s
                  AND NOT (collects_personal_info AND show_prior_responses)
                RETURNING survey_code
                """,
                (staff["staff_id"], code, staff["staff_id"]),
            )
        else:
            cur.execute(
                """
                UPDATE lab_surveys SET status = 'published'
                WHERE survey_code = %s AND status = 'draft'
                  AND approved_by IS NOT NULL AND approved_by <> created_by
                  AND NOT (collects_personal_info AND show_prior_responses)
                RETURNING survey_code
                """,
                (code,),
            )
        if not cur.fetchone():
            deny(409, "review_state_conflict", "staff", actor, action, target, "denied_state")
        survey = load_survey(cur, code)
    audit("staff", actor, action, target, "allowed", 0)
    return JSONResponse(survey, headers=NO_STORE)


@app.post("/api/admin/surveys/{code}/approve")
def approve_survey(code: str, authorization: Optional[str] = Header(default=None)):
    return review_action(code, authorization, "approve")


@app.post("/api/admin/surveys/{code}/publish")
def publish_survey(code: str, authorization: Optional[str] = Header(default=None)):
    return review_action(code, authorization, "publish")
