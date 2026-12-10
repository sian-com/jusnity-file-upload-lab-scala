import hashlib
import os
import pathlib
import secrets

import psycopg
from fastapi import FastAPI, File, HTTPException, Request, UploadFile
from fastapi.responses import FileResponse, HTMLResponse, JSONResponse

app = FastAPI(title="lab_faq_portal (fixed lab)")

LAB_ID = "lab_faq_portal"
MODE = "fixed"
DATABASE_URL = os.environ["DATABASE_URL"]

# 修正（アップロード・配信層）：添付の保存先を、アプリのコードと設定がある /app の外に置く。
UPLOAD_DIR = pathlib.Path(os.environ.get("LAB_UPLOAD_DIR", "/var/lab/assets"))
UPLOAD_DIR.mkdir(parents=True, exist_ok=True)

# 受け付ける画像の形式。形式ごとに拡張子と Content-Type を1組で持つ。
IMAGE_FORMATS = {
    "png": ({".png"}, "image/png"),
    "jpeg": ({".jpg", ".jpeg"}, "image/jpeg"),
    "gif": ({".gif"}, "image/gif"),
    "webp": ({".webp"}, "image/webp"),
}
MAX_BYTES = 5 * 1024 * 1024

SESSIONS: dict[str, dict] = {}


def sha256_hex(text: str) -> str:
    return hashlib.sha256(text.encode("utf-8")).hexdigest()


def detect_format(head: bytes) -> str | None:
    if head.startswith(b"\x89PNG\r\n\x1a\n"):
        return "png"
    if head.startswith(b"\xff\xd8\xff"):
        return "jpeg"
    if head.startswith((b"GIF87a", b"GIF89a")):
        return "gif"
    if head[:4] == b"RIFF" and head[8:12] == b"WEBP":
        return "webp"
    return None


def client_source_ip(request: Request) -> str:
    """教材用の送信元の見方：X-Forwarded-For の先頭（クライアントが名乗る値）を送信元とみなす。
    実運用では送信元の確認はネットワーク境界やプロキシの信頼できる値で行う必要がある。"""
    xff = request.headers.get("x-forwarded-for", "")
    if xff:
        return xff.split(",")[0].strip()
    return request.client.host if request.client else ""


def current_session(request: Request) -> dict | None:
    auth = request.headers.get("authorization", "")
    if auth.lower().startswith("bearer "):
        return SESSIONS.get(auth[7:].strip())
    return None


@app.get("/health")
def health():
    return {"status": "ok", "lab": LAB_ID, "mode": MODE}


@app.get("/ready")
def ready():
    return {"status": "ready", "lab": LAB_ID, "mode": MODE}


@app.get("/", response_class=HTMLResponse)
def index():
    return (
        "<h1>lab_faq_portal</h1>"
        "<p>fictional multi-tenant FAQ management portal (local teaching lab).</p>"
    )


@app.get("/faq/list")
async def faq_list(tenant: str = "alpha"):
    # 公開FAQの正常系。RLS を効かせるため、照会するテナントを app.tenant に設定してから読む。
    with psycopg.connect(DATABASE_URL, autocommit=True) as conn:
        with conn.cursor() as cur:
            cur.execute("SELECT set_config('app.tenant', %s, false)", (tenant,))
            cur.execute(
                "SELECT entry_id, question, answer FROM faq_entries WHERE tenant_code = %s ORDER BY entry_id",
                (tenant,),
            )
            items = [{"entry_id": r[0], "question": r[1], "answer": r[2]} for r in cur.fetchall()]
    return {"tenant": tenant, "items": items}


@app.post("/manage/login")
async def manage_login(request: Request):
    body = await request.json()
    tenant = str(body.get("tenant", ""))
    username = str(body.get("username", ""))
    password = str(body.get("password", ""))

    with psycopg.connect(DATABASE_URL, autocommit=True) as conn:
        with conn.cursor() as cur:
            cur.execute("SELECT mgmt_source_allow FROM tenants WHERE tenant_code = %s", (tenant,))
            trow = cur.fetchone()
            cur.execute(
                "SELECT password_sha256, must_change FROM manage_accounts WHERE tenant_code = %s AND username = %s",
                (tenant, username),
            )
            arow = cur.fetchone()

    # 修正（認証層）その1：管理サイトの接続元を許可リストで確認する。
    if not trow or client_source_ip(request) != trow[0]:
        return JSONResponse(status_code=403, content={"detail": "source_not_allowed"})

    # パスワードの確認（存在しないアカウント・不一致は同じ 401）
    if not arow or arow[0] != sha256_hex(password):
        return JSONResponse(status_code=401, content={"detail": "authentication_failed"})

    # 修正（認証層）その2：初期パスワードのまま（must_change=true）はログインを拒否する。
    if arow[1] is True:
        return JSONResponse(status_code=403, content={"detail": "initial_password_must_change"})

    token = "sess_" + secrets.token_hex(24)
    SESSIONS[token] = {"tenant": tenant, "username": username}
    return {"status": "ok", "tenant": tenant, "token": token}


@app.post("/manage/faq/attach")
async def faq_attach(request: Request, file: UploadFile = File(...)):
    session = current_session(request)
    if session is None:
        return JSONResponse(status_code=401, content={"detail": "authentication_required"})
    # 修正（アップロード層）：拡張子・Content-Type・中身のシグネチャを検証し、画像以外を拒否する。
    data = await file.read(MAX_BYTES + 1)
    ext = pathlib.Path(file.filename or "").suffix.lower()
    content_type = (file.content_type or "").split(";")[0].strip().lower()
    fmt = detect_format(data[:16])
    if (
        len(data) > MAX_BYTES
        or fmt is None
        or ext not in IMAGE_FORMATS[fmt][0]
        or content_type != IMAGE_FORMATS[fmt][1]
    ):
        raise HTTPException(status_code=422, detail="画像ファイル（png/jpeg/gif/webp）だけを添付できます")
    # 保存名はアプリが作る（送られたファイル名は使わない。拡張子も判定した形式から決める）。
    safe_name = f"{secrets.token_hex(16)}.{fmt}"
    (UPLOAD_DIR / safe_name).write_bytes(data)
    return {"status": "stored", "name": safe_name, "url": f"/faq/assets/{safe_name}"}


@app.get("/faq/assets/{name}")
def faq_asset(name: str):
    # 修正（配信・実行層）：保存したファイルを解釈せず、常に添付（ダウンロード）としてそのまま返す。
    path = UPLOAD_DIR / os.path.basename(name)
    if not path.is_file():
        return JSONResponse(status_code=404, content={"error": "not_found"})
    return FileResponse(
        path,
        media_type="application/octet-stream",
        filename=path.name,
        headers={"X-Content-Type-Options": "nosniff"},
    )
