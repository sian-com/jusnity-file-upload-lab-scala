import hashlib
import os
import pathlib
import secrets

import psycopg
from fastapi import FastAPI, File, Request, UploadFile
from fastapi.responses import FileResponse, HTMLResponse, JSONResponse, PlainTextResponse

app = FastAPI(title="lab_faq_portal (vulnerable lab)")

LAB_ID = "lab_faq_portal"
MODE = "vulnerable"
BASE_DIR = pathlib.Path(__file__).resolve().parent
DATABASE_URL = os.environ["DATABASE_URL"]

# 脆弱性（アップロード・配信層）：添付の保存先を、アプリが中身を解釈して返す場所（/faq/assets/ の配信元）にしている。
# しかもコードと設定のある /app の内側に置いている。
UPLOAD_DIR = pathlib.Path(os.environ.get("LAB_UPLOAD_DIR", str(BASE_DIR / "public" / "assets")))
UPLOAD_DIR.mkdir(parents=True, exist_ok=True)

# 管理サイトのセッション（教材用。プロセス内のメモリに持つ）。token -> {tenant, username}
SESSIONS: dict[str, dict] = {}


def sha256_hex(text: str) -> str:
    return hashlib.sha256(text.encode("utf-8")).hexdigest()


def client_source_ip(request: Request) -> str:
    """教材用の送信元の見方：X-Forwarded-For の先頭（クライアントが名乗る値）を送信元とみなす。"""
    xff = request.headers.get("x-forwarded-for", "")
    if xff:
        return xff.split(",")[0].strip()
    return request.client.host if request.client else ""


def current_session(request: Request) -> dict | None:
    auth = request.headers.get("authorization", "")
    if auth.lower().startswith("bearer "):
        return SESSIONS.get(auth[7:].strip())
    return None


def interpret_labx(path: pathlib.Path) -> str | None:
    """教材用の最小インタプリタ（OSコマンドの実行や eval は使わない）。
    ファイルの中の2種類の固定の命令だけを解釈する。命令はファイルの中身で決まり、
    リクエストのたびに外から任意の命令を受け取る仕組みは無い。
      LABCMD:READ:<パス>     … そのパスのファイルを読んで返す
      LABCMD:DBREAD:<テナント> … そのテナントの問い合わせ者情報を固定の照会で読んで返す
    """
    try:
        text = path.read_text(encoding="utf-8", errors="replace")
    except Exception:
        return None
    outputs: list[str] = []
    acted = False
    for raw in text.splitlines():
        line = raw.strip()
        if line.startswith("LABCMD:READ:"):
            acted = True
            target = line[len("LABCMD:READ:"):].strip()
            try:
                outputs.append(open(target, "r", encoding="utf-8", errors="replace").read())
            except Exception as exc:
                outputs.append(f"[read-error] {type(exc).__name__}")
        elif line.startswith("LABCMD:DBREAD:"):
            acted = True
            tenant = line[len("LABCMD:DBREAD:"):].strip()
            try:
                with psycopg.connect(DATABASE_URL, autocommit=True) as conn:
                    with conn.cursor() as cur:
                        cur.execute(
                            "SELECT contact_name || ':' || contact_phone FROM faq_entries "
                            "WHERE tenant_code = %s ORDER BY entry_id",
                            (tenant,),
                        )
                        rows = [r[0] for r in cur.fetchall()]
                outputs.append("\n".join(rows) if rows else "[db-empty]")
            except Exception as exc:
                outputs.append(f"[db-error] {type(exc).__name__}")
    return "\n".join(outputs) if acted else None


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
    # 公開FAQの正常系（問いと答えだけ）。氏名・電話は返さない。
    with psycopg.connect(DATABASE_URL, autocommit=True) as conn:
        with conn.cursor() as cur:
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
            cur.execute(
                "SELECT password_sha256, must_change FROM manage_accounts WHERE tenant_code = %s AND username = %s",
                (tenant, username),
            )
            row = cur.fetchone()

    if not row or row[0] != sha256_hex(password):
        return JSONResponse(status_code=401, content={"detail": "authentication_failed"})

    # 脆弱性（認証層）：
    #   * 初期パスワードのまま（must_change=true）でもログインを許している。
    #   * 管理サイトの接続元（mgmt_source_allow）の確認をしていない。
    token = "sess_" + secrets.token_hex(24)
    SESSIONS[token] = {"tenant": tenant, "username": username}
    return {"status": "ok", "tenant": tenant, "token": token}


@app.post("/manage/faq/attach")
async def faq_attach(request: Request, file: UploadFile = File(...)):
    session = current_session(request)
    if session is None:
        return JSONResponse(status_code=401, content={"detail": "authentication_required"})
    # 脆弱性（アップロード層）：拡張子・Content-Type・中身を検査せず、送られたファイル名のまま保存する（CWE-434 に当たる構造）。
    data = await file.read()
    name = os.path.basename(file.filename or "")
    if name in ("", ".", ".."):
        name = "upload.bin"
    (UPLOAD_DIR / name).write_bytes(data)
    return {"status": "stored", "name": name, "url": f"/faq/assets/{name}"}


@app.get("/faq/assets/{name}")
def faq_asset(name: str):
    # 脆弱性（配信・実行層）：保存した .labx ファイルを配信のときに教材用スクリプトとして解釈する。
    path = UPLOAD_DIR / os.path.basename(name)
    if not path.is_file():
        return JSONResponse(status_code=404, content={"error": "not_found"})
    if path.suffix == ".labx":
        result = interpret_labx(path)
        if result is not None:
            return PlainTextResponse(result)
    return FileResponse(path)
