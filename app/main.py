import html
import os
import secrets
from typing import Optional

import psycopg
from fastapi import Cookie, FastAPI, Header, HTTPException
from fastapi.responses import HTMLResponse, JSONResponse
from psycopg.rows import dict_row
from pydantic import BaseModel

DATABASE_URL = os.environ["DATABASE_URL"]
SERVICE_ID = "jusnity-survey-portal-lab"
VARIANT = "vulnerable-main"
HEARD_FROM_CHOICES = ("SNS", "チラシ", "知人の紹介", "その他")
PERSONAL_FIELDS = ("full_name", "postal_address", "phone", "email")
SURVEY_COLUMNS = "survey_code, title, status, collects_personal_info, show_prior_responses, created_by, approved_by"

app = FastAPI(title="Demo Survey Portal", docs_url=None, redoc_url=None, openapi_url=None)


def get_conn():
    return psycopg.connect(DATABASE_URL, row_factory=dict_row)


class ResponseIn(BaseModel):
    heard_from: str
    full_name: Optional[str] = None
    postal_address: Optional[str] = None
    phone: Optional[str] = None
    email: Optional[str] = None


class SettingsIn(BaseModel):
    show_prior_responses: Optional[bool] = None
    collects_personal_info: Optional[bool] = None


def load_survey(cur, code: str) -> Optional[dict]:
    cur.execute(f"SELECT {SURVEY_COLUMNS} FROM lab_surveys WHERE survey_code = %s", (code,))
    return cur.fetchone()


def render_page(title: str, body_html: str) -> HTMLResponse:
    return HTMLResponse(
        "<!doctype html><html lang='ja'><head><meta charset='utf-8'>"
        f"<title>{html.escape(title)}</title></head><body>{body_html}</body></html>"
    )


def authenticate_staff(authorization: Optional[str]) -> dict:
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
    raise HTTPException(status_code=401, detail="authentication_required")


def resolve_receipt(code: str, receipt: Optional[str]) -> dict:
    # 受付番号（回答の送信時に発行）を持つ人だけが完了画面を開ける。
    if receipt:
        with get_conn() as conn:
            me = conn.execute(
                "SELECT response_id, survey_code FROM lab_survey_responses WHERE receipt_token = %s", (receipt,)
            ).fetchone()
        if me:
            if me["survey_code"] != code:
                raise HTTPException(status_code=403, detail="receipt_for_other_survey")
            return me
    raise HTTPException(status_code=401, detail="receipt_required")


def respondent_view(cur, survey: dict, me: dict) -> tuple[dict, int]:
    # 設定の確認不足（層1）と、完了画面に返す内容の作り（層2）：
    # 「それまでの回答を表示」がオンだと、自分より前に回答した人の行を、
    # 氏名・住所・電話番号の列ごとそのまま完了画面へ返している（メールアドレスの列は返していない）。
    view = {"show_prior_responses": survey["show_prior_responses"], "prior_responses": []}
    if survey["show_prior_responses"]:
        cur.execute(
            """
            SELECT response_id, full_name, postal_address, phone, heard_from
            FROM lab_survey_responses
            WHERE survey_code = %s AND response_id < %s
            ORDER BY response_id
            """,
            (survey["survey_code"], me["response_id"]),
        )
        view["prior_responses"] = cur.fetchall()
    return view, len(view["prior_responses"])


def complete_payload(code: str, receipt: Optional[str]) -> dict:
    me = resolve_receipt(code, receipt)
    with get_conn() as conn, conn.cursor() as cur:
        survey = load_survey(cur, code)
        view, _shown = respondent_view(cur, survey, me)
    # 記録の欠落（層4）：誰が完了画面を開き、何人分の回答が表示されたかを記録していない。
    return {"survey_code": code, "title": survey["title"], "message": "ご回答ありがとうございました。", **view}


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
    script = (
        "<script>document.getElementById('f').addEventListener('submit',async e=>{e.preventDefault();"
        "const d=Object.fromEntries(new FormData(e.target));"
        f"const r=await fetch('/api/surveys/{html.escape(code)}/responses',{{method:'POST',"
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
    return JSONResponse(complete_payload(code, x_lab_receipt or lab_receipt))


@app.get("/surveys/{code}/complete", response_class=HTMLResponse)
def complete_page(
    code: str,
    x_lab_receipt: Optional[str] = Header(default=None),
    lab_receipt: Optional[str] = Cookie(default=None),
):
    payload = complete_payload(code, x_lab_receipt or lab_receipt)
    rows = "".join(
        "<tr>"
        + "".join(f"<td>{html.escape(str(r[k]))}</td>" for k in ("full_name", "postal_address", "phone", "heard_from"))
        + "</tr>"
        for r in payload["prior_responses"]
    )
    table = ""
    if payload["show_prior_responses"]:
        table = (
            "<h2>これまでの回答</h2><table><tr><th>氏名</th><th>住所</th><th>電話番号</th><th>きっかけ</th></tr>"
            f"{rows}</table>"
        )
    return render_page(
        payload["title"],
        f"<h1>{html.escape(payload['title'])}</h1><p>{html.escape(payload['message'])}</p>{table}",
    )


@app.get("/api/admin/surveys/{code}")
def admin_get_survey(code: str, authorization: Optional[str] = Header(default=None)):
    authenticate_staff(authorization)
    with get_conn() as conn, conn.cursor() as cur:
        survey = load_survey(cur, code)
    if not survey:
        raise HTTPException(status_code=404, detail="survey_not_found")
    return survey


@app.put("/api/admin/surveys/{code}/settings")
def update_settings(code: str, body: SettingsIn, authorization: Optional[str] = Header(default=None)):
    # 設定の確認不足（層1）：個人情報を集めるアンケートでも「それまでの回答を表示」をオンにでき、
    # 個人情報を集めるかどうかの区分まで、どの担当者でも点検なしに書き換えられる。
    authenticate_staff(authorization)
    changes = body.model_dump(exclude_none=True)
    with get_conn() as conn, conn.cursor() as cur:
        if not load_survey(cur, code):
            raise HTTPException(status_code=404, detail="survey_not_found")
        for column in ("show_prior_responses", "collects_personal_info"):
            if column in changes:
                cur.execute(f"UPDATE lab_surveys SET {column} = %s WHERE survey_code = %s", (changes[column], code))
        survey = load_survey(cur, code)
    return survey


@app.post("/api/admin/surveys/{code}/publish")
def publish_survey(code: str, authorization: Optional[str] = Header(default=None)):
    # 公開前確認の欠落（層3）：作成した受託担当1人だけで、設定の点検も委託元の確認もなしに公開できる。
    authenticate_staff(authorization)
    with get_conn() as conn, conn.cursor() as cur:
        if not load_survey(cur, code):
            raise HTTPException(status_code=404, detail="survey_not_found")
        cur.execute("UPDATE lab_surveys SET status = 'published' WHERE survey_code = %s", (code,))
        survey = load_survey(cur, code)
    return survey
