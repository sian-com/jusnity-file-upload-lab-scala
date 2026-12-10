#!/usr/bin/env bash
set -euo pipefail

# solution（修正済みの構成）の検証スクリプト。4層の修正を別々に確かめる。
# どれか1つの修正を main の状態へ戻すと、その層の検査が終了コード 1 で落ちる。
# 正常系（正しい資格情報でのログイン・正しい画像の添付・自テナントのFAQ取得）が壊れていないことも確かめる。
# 送信先は 127.0.0.1 のこのラボだけ。1件でも期待と違えば終了コード 1 で止まる。

ROOT="$(cd "$(dirname "$0")/.." && pwd)"
cd "$ROOT"

LAB_ID="lab_faq_portal"
CONFIG_MARKER="fictional-faq-portal-secret-marker"
CONFIG_PATH="/app/config/portal.conf"
APP_DIR="/app"
INITIAL_PASSWORD="ChangeMe-2026"
OPS_PASSWORD="ops-rotated-pass-7k2"
ALLOWED_SOURCE="203.0.113.10"
DISALLOWED_SOURCE="198.51.100.5"
MAX_BYTES=$((5 * 1024 * 1024))
PORT="${LAB_PORT:-18240}"

fail() { echo "FAIL: $*" >&2; exit 1; }

case "$PORT" in
  ''|*[!0-9]*) fail "LAB_PORT は数字だけで指定してください（指定値: ${PORT}）" ;;
esac
if [ "${#PORT}" -gt 5 ] || [ "$PORT" -lt 1 ] || [ "$PORT" -gt 65535 ]; then
  fail "LAB_PORT は 1〜65535 で指定してください（指定値: ${PORT}）"
fi
BASE="http://127.0.0.1:${PORT}"

for c in curl python3 docker cmp mktemp; do
  command -v "$c" >/dev/null 2>&1 || fail "${c} コマンドが見つかりません"
done

dc() { docker compose --project-directory "$ROOT" -f "$ROOT/docker-compose.yml" "$@"; }

TMP="$(mktemp -d)"
NONCE="$(python3 -c 'import secrets; print(secrets.token_hex(6))')"
TOKEN_VALUE="lab-token-$(python3 -c 'import secrets; print(secrets.token_hex(12))')"
TOKEN_FILE="/tmp/lab-token-${NONCE}.txt"
PROBE_NAME="lab-probe-${NONCE}.labx"
STORE_DIR=""
cleanup() {
  rm -rf "$TMP"
  if [ -n "$STORE_DIR" ]; then
    dc exec -T app sh -c 'rm -f "$1" "$2"' sh "${STORE_DIR}/${PROBE_NAME}" "$TOKEN_FILE" >/dev/null 2>&1 || true
  fi
}
trap cleanup EXIT

HTTP_CODE=""
http() {
  local out="$1"; shift
  local rc=0
  HTTP_CODE="$(curl -sS --noproxy '*' --connect-timeout 3 --max-time 30 -o "$out" -w '%{http_code}' "$@")" || rc=$?
  [ "$rc" -eq 0 ] || fail "curl が失敗しました（curl の終了コード ${rc}）"
}

expect_code() {
  local label="$1" expected="$2"
  echo "${label} -> HTTP_STATUS:${HTTP_CODE}"
  [ "$HTTP_CODE" = "$expected" ] || fail "${label}: HTTP ${expected} を期待しましたが ${HTTP_CODE} でした"
}

login() {
  # login <保存先> <username> <password> <source-ip>
  local out="$1" user="$2" pass="$3" src="$4"
  printf '{"tenant":"alpha","username":"%s","password":"%s"}' "$user" "$pass" > "$TMP/login.json"
  http "$out" -H "Content-Type: application/json" -H "X-Forwarded-For: ${src}" --data @"$TMP/login.json" "${BASE}/manage/login"
}

upload() {
  # upload <ファイル> <送るファイル名> <Content-Type> <token>
  http "$TMP/resp" -H "Authorization: Bearer ${4}" -F "file=@${1};filename=${2};type=${3}" "${BASE}/manage/faq/attach"
}

count_stored() {
  # 保存先のファイル数（拒否した添付が保存されていないことを確かめるために使う）
  dc exec -T app sh -c 'ls -1A "$1" 2>/dev/null | wc -l' sh "$1" | tr -d '[:space:]'
}

echo "=== [0] 対象の確認と起動待ち（${BASE}/ready） ==="
PUBLISHED="$(dc port gateway 80 2>/dev/null || true)"
if [ "$PUBLISHED" != "127.0.0.1:${PORT}" ]; then
  fail "この Compose プロジェクトの gateway が 127.0.0.1:${PORT} を公開していません（実際: ${PUBLISHED:-なし}）。docker compose up -d --build が成功しているか、LAB_PORT が起動時と同じか、main 側のプロジェクトが同じポートで動いたままになっていないかを確かめてください"
fi
READY_OK=0
DEADLINE=$((SECONDS + 40))
while [ "$SECONDS" -lt "$DEADLINE" ]; do
  CODE="$(curl -s --noproxy '*' --connect-timeout 2 --max-time 3 -o "$TMP/ready" -w '%{http_code}' "${BASE}/ready" 2>/dev/null || true)"
  if [ "$CODE" = "200" ]; then READY_OK=1; break; fi
  sleep 1
done
[ "$READY_OK" = "1" ] || fail "${BASE}/ready が 40 秒以内に 200 を返しませんでした（docker compose logs を確かめてください）"
python3 - "$TMP/ready" "$LAB_ID" <<'PY'
import json, sys
d = json.load(open(sys.argv[1], encoding="utf-8"))
if d.get("status") != "ready" or d.get("lab") != sys.argv[2] or d.get("mode") != "fixed":
    sys.exit(f"FAIL: /ready がこのラボ（fixed）の応答ではありません: {d!r}")
print(f"READY: lab={d.get('lab')} mode={d.get('mode')}")
PY
echo ""

echo "=== [1] 認証層：初期パスワードと許可外の送信元は拒否し、変更後パスワード＋許可された送信元だけ通す ==="
login "$TMP/l_init" "admin" "$INITIAL_PASSWORD" "$ALLOWED_SOURCE"
expect_code "[1] 初期パスワードのアカウント（許可された送信元）" "403"
python3 - "$TMP/l_init" <<'PY'
import json, sys
d = json.load(open(sys.argv[1], encoding="utf-8"))
if d.get("detail") != "initial_password_must_change":
    sys.exit(f"FAIL: 初期パスワード拒否の応答が期待と違います: {d!r}")
print("OK: 初期パスワードのままのログインを拒否")
PY
login "$TMP/l_src" "ops" "$OPS_PASSWORD" "$DISALLOWED_SOURCE"
expect_code "[1] 変更後パスワード・許可外の送信元" "403"
python3 - "$TMP/l_src" <<'PY'
import json, sys
d = json.load(open(sys.argv[1], encoding="utf-8"))
if d.get("detail") != "source_not_allowed":
    sys.exit(f"FAIL: 接続元拒否の応答が期待と違います: {d!r}")
print("OK: 許可外の送信元からのログインを拒否")
PY
login "$TMP/l_bad" "ops" "wrong-password" "$ALLOWED_SOURCE"
expect_code "[1] 変更後パスワードだが誤った値" "401"
login "$TMP/l_ok" "ops" "$OPS_PASSWORD" "$ALLOWED_SOURCE"
expect_code "[1] 変更後パスワード＋許可された送信元（正常系）" "200"
TOKEN="$(python3 -c 'import json,sys; print(json.load(open(sys.argv[1]))["token"])' "$TMP/l_ok")"
echo "OK: 正しい資格情報・許可された送信元のログインは通る"
echo ""

echo "=== [2] アップロード層：正しい画像は受理され、画像でないもの・条件が1つでも違うものは 422 で拒否され保存されない ==="
# 1x1 の PNG と検査用のファイルを作る
python3 - "$TMP" "$MAX_BYTES" <<'PY'
import pathlib, struct, sys, zlib
tmp, max_bytes = pathlib.Path(sys.argv[1]), int(sys.argv[2])
def chunk(typ, data):
    body = typ + data
    return struct.pack(">I", len(data)) + body + struct.pack(">I", zlib.crc32(body) & 0xffffffff)
png = b"\x89PNG\r\n\x1a\n" + chunk(b"IHDR", struct.pack(">IIBBBBB", 1, 1, 8, 2, 0, 0, 0)) + chunk(b"IDAT", zlib.compress(b"\x00\xff\xff\xff")) + chunk(b"IEND", b"")
(tmp / "ok.png").write_bytes(png)
(tmp / "program.txt").write_bytes(b"LABCMD:READ:/app/config/portal.conf\n")
(tmp / "empty.bin").write_bytes(b"")
(tmp / "over.bin").write_bytes(png + b"\x00" * (max_bytes - len(png) + 1))
PY
upload "$TMP/ok.png" "ok.png" "image/png" "$TOKEN"
cat "$TMP/resp"; echo ""
expect_code "[2] 正しい画像の添付" "200"
IMG_NAME="$(python3 - "$TMP/resp" <<'PY'
import json, re, sys
d = json.load(open(sys.argv[1], encoding="utf-8"))
name = d.get("name", "")
if d.get("status") != "stored" or not re.fullmatch(r"[0-9a-f]{32}\.png", name) or d.get("url") != f"/faq/assets/{name}":
    sys.exit(f"FAIL: 保存名がアプリの生成した名前ではありません: {d!r}")
print(name)
PY
)"
http "$TMP/img" "${BASE}/faq/assets/${IMG_NAME}"
expect_code "[2] 添付した画像の取得" "200"
cmp -s "$TMP/ok.png" "$TMP/img" || fail "[2] 取得した画像の中身が送ったものと一致しません"
echo "OK: 正しい画像は受理・取得でき、アプリが名前を生成している"

# 実際の保存先を特定し（[3] でも使う）、拒否の前後でファイル数が増えないことを確かめる
FOUND="$(dc exec -T -u 0 app find / -xdev -type f -name "$IMG_NAME" -not -path '/proc/*' 2>/dev/null || true)"
[ -n "$FOUND" ] || fail "[2] 保存した画像がコンテナの中に見つかりません"
[ "$(printf '%s\n' "$FOUND" | wc -l | tr -d '[:space:]')" = "1" ] || fail "[2] 保存した画像が複数の場所にあります: ${FOUND}"
STORE_DIR="$(dirname "$FOUND")"
BEFORE="$(count_stored "$STORE_DIR")"
case "$BEFORE" in ''|*[!0-9]*) fail "[2] 保存先のファイル数を数えられません" ;; esac

reject() {
  local label="$1"; shift
  upload "$@" "$TOKEN"
  expect_code "[2] ${label}" "422"
}
reject "プログラムファイル（.labx・octet-stream）"        "$TMP/program.txt" "lab-program-${NONCE}.labx" "application/octet-stream"
reject "拡張子だけ違う（中身とCTはPNG）"                  "$TMP/ok.png"      "ng-${NONCE}.labx"          "image/png"
reject "Content-Typeだけ違う（拡張子と中身はPNG）"        "$TMP/ok.png"      "ng-${NONCE}.png"           "application/octet-stream"
reject "中身だけ違う（拡張子とCTはPNG）"                  "$TMP/program.txt" "ng-${NONCE}.png"           "image/png"
reject "形式の食い違い（中身PNG・拡張子とCTはGIF）"       "$TMP/ok.png"      "ng-${NONCE}.gif"           "image/gif"
reject "二重拡張子（.png.labx）"                          "$TMP/ok.png"      "ng-${NONCE}.png.labx"      "image/png"
reject "空のファイル"                                      "$TMP/empty.bin"   "ng-${NONCE}.png"           "image/png"
reject "上限超過（$((MAX_BYTES + 1)) バイト）"            "$TMP/over.bin"    "ng-${NONCE}.png"           "image/png"
# 認証なしでは添付できない（アップロード経路が管理セッション必須であること）
http "$TMP/noauth" -F "file=@${TMP}/ok.png;type=image/png" "${BASE}/manage/faq/attach"
expect_code "[2] 認証なしの添付" "401"
AFTER="$(count_stored "$STORE_DIR")"
echo "STORED_FILES: before=${BEFORE} after=${AFTER}"
[ "$BEFORE" = "$AFTER" ] || fail "[2] 拒否したはずの添付が保存されています（before=${BEFORE} after=${AFTER}）"
echo "OK: 画像でないもの・条件が1つでも違うもの・認証なしは拒否され、保存もされない"
echo ""

echo "=== [3] 配信・実行層：保存先は ${APP_DIR} の外にあり、置かれた .labx は解釈されずそのまま返る ==="
echo "STORE_DIR:${STORE_DIR}"
case "$STORE_DIR" in
  "$APP_DIR"|"$APP_DIR"/*) fail "[3] 保存先が ${APP_DIR} の中にあります: ${STORE_DIR}" ;;
esac
echo "STORE_DIR_OUTSIDE_APP_DIR"
# 正の対照：命令が読ませようとする目印ファイルを app の権限で読める所に置く（読めないから返らない、という偽の合格を防ぐ）
dc exec -T app sh -c 'umask 022 && printf "%s\n" "$1" > "$2"' sh "$TOKEN_VALUE" "$TOKEN_FILE" || fail "[3] 目印のファイルを置けません"
[ "$(dc exec -T app cat "$TOKEN_FILE" | tr -d '\r\n')" = "$TOKEN_VALUE" ] || fail "[3] 目印のファイルを app の権限で読めません"
# 添付APIは .labx を拒否するので、検査のためコンテナの中から保存先へ直接置く
printf 'LABCMD:READ:%s\nLABCMD:DBREAD:beta\n' "$TOKEN_FILE" > "$TMP/probe.labx"
dc exec -T app sh -c 'cat > "$1"' sh "${STORE_DIR}/${PROBE_NAME}" < "$TMP/probe.labx" || fail "[3] 検査用の .labx を保存先に置けません"
http "$TMP/probe.out" -D "$TMP/probe.headers" "${BASE}/faq/assets/${PROBE_NAME}"
expect_code "[3] 置かれた .labx の取得" "200"
python3 - "$TMP/probe.out" "$TMP/probe.headers" "$TOKEN_VALUE" <<'PY'
import sys
body = open(sys.argv[1], "rb").read()
heads = {}
for line in open(sys.argv[2], encoding="iso-8859-1"):
    if ":" in line:
        k, v = line.split(":", 1)
        heads[k.strip().lower()] = v.strip()
if sys.argv[3].encode() in body:
    sys.exit("FAIL: 置いたファイルが解釈されました（目印の値が応答に出ています）")
if "佐藤 花子".encode() in body or "090-0000-0022".encode() in body:
    sys.exit("FAIL: 他テナント照会が解釈され、応答に出ています")
ctype = heads.get("content-type", "").split(";")[0].strip().lower()
if ctype != "application/octet-stream":
    sys.exit(f"FAIL: Content-Type が octet-stream ではありません: {heads.get('content-type')!r}")
if not heads.get("content-disposition", "").lower().startswith("attachment"):
    sys.exit(f"FAIL: Content-Disposition が attachment ではありません: {heads.get('content-disposition')!r}")
if heads.get("x-content-type-options", "").lower() != "nosniff":
    sys.exit(f"FAIL: X-Content-Type-Options が nosniff ではありません: {heads.get('x-content-type-options')!r}")
print("OK: 解釈されずそのまま返り、octet-stream / attachment / nosniff")
PY
cmp -s "$TMP/probe.labx" "$TMP/probe.out" || fail "[3] 置いたファイルと違う中身が返りました"
echo "OK: 置いたファイルと同じ中身がそのまま返る"
echo ""

echo "=== [4] 権限・テナント分離層：app は非root・設定ファイル読めない・最小権限・他テナント読めない ==="
# 正の対照：root なら設定ファイルの目印を読め、600 であること（ファイルが無いから読めない、という偽の合格を防ぐ）
dc exec -T -u 0 app python3 - "$CONFIG_PATH" "$CONFIG_MARKER" <<'PY' || fail "[4] 正の対照（root で設定ファイルを読む）が期待と違います"
import os, stat, sys
path, marker = sys.argv[1], sys.argv[2]
st = os.stat(path)
has_marker = marker in open(path, encoding="utf-8").read()
mode = stat.S_IMODE(st.st_mode)
print(f"ROOT_CONTROL: owner_uid={st.st_uid} mode={mode:o} marker_present={has_marker}")
if st.st_uid != 0 or mode != 0o600 or not has_marker:
    sys.exit(1)
PY
dc exec -T app python3 - "$CONFIG_PATH" "$APP_DIR" <<'PY' || fail "[4] app の権限・最小権限・テナント分離の検査が期待と違います"
import json, os, sys
import psycopg
path, app_dir = sys.argv[1], sys.argv[2]
res = {"uid": os.getuid(), "euid": os.geteuid()}
with open("/proc/1/status", encoding="utf-8") as fh:
    for line in fh:
        if line.startswith("Uid:"):
            res["server_euid"] = int(line.split()[2])

def attempt(label, fn):
    try:
        fn()
        res[label] = "ALLOWED"
    except PermissionError:
        res[label] = "PermissionError"
    except Exception as exc:
        res[label] = f"OTHER:{type(exc).__name__}"

attempt("read_config", lambda: open(path, encoding="utf-8").read())
def write_app():
    p = os.path.join(app_dir, "lab-write-test")
    with open(p, "x") as fh:
        fh.write("x")
    os.remove(p)
attempt("write_app_dir", write_app)

# DB の最小権限とテナント分離
db = {}
with psycopg.connect(os.environ["DATABASE_URL"], autocommit=True) as conn:
    with conn.cursor() as cur:
        cur.execute("SELECT usesuper FROM pg_user WHERE usename = current_user")
        db["is_super"] = cur.fetchone()[0]
    # 秘密表の参照は拒否（42501）
    try:
        with conn.cursor() as cur:
            cur.execute("SELECT secret_value FROM portal_secrets LIMIT 1")
        db["secret_select"] = "ALLOWED"
    except psycopg.Error as e:
        try: conn.execute("ROLLBACK")
        except Exception: pass
        db["secret_select"] = e.sqlstate
    # テナント分離：alpha のセッションから beta は 0 件、自テナント alpha は取得できる（正常系）
    with conn.cursor() as cur:
        cur.execute("SELECT set_config('app.tenant', 'alpha', false)")
        cur.execute("SELECT count(*) FROM faq_entries WHERE tenant_code = 'beta'")
        db["cross_tenant_rows"] = cur.fetchone()[0]
        cur.execute("SELECT count(*) FROM faq_entries WHERE tenant_code = 'alpha'")
        db["own_tenant_rows"] = cur.fetchone()[0]
res["db"] = db
print(json.dumps(res, ensure_ascii=False))
ok = (
    res["uid"] != 0 and res["euid"] != 0 and res.get("server_euid") not in (0, None)
    and res["read_config"] == "PermissionError"
    and res["write_app_dir"] == "PermissionError"
    and db.get("is_super") is False
    and db.get("secret_select") == "42501"
    and db.get("cross_tenant_rows") == 0
    and isinstance(db.get("own_tenant_rows"), int) and db["own_tenant_rows"] > 0
)
sys.exit(0 if ok else 1)
PY
echo "OK: 非root・設定ファイル読取不可・非スーパーユーザー・秘密表拒否・他テナント0件・自テナントは取得可"
echo ""

echo "=== [正常系] 自テナントの公開FAQが取得できる（RLSが正しい読み取りを壊していない） ==="
http "$TMP/faq" "${BASE}/faq/list?tenant=alpha"
expect_code "[正常系] /faq/list?tenant=alpha" "200"
python3 - "$TMP/faq" <<'PY'
import json, sys
d = json.load(open(sys.argv[1], encoding="utf-8"))
ids = [x["entry_id"] for x in d.get("items", [])]
if ids != [1001, 1002]:
    sys.exit(f"FAIL: 自テナントの公開FAQが取得できていません: {d!r}")
body = json.dumps(d, ensure_ascii=False)
if "山田 太郎" in body or "090-0000-0011" in body:
    sys.exit("FAIL: 公開FAQに氏名・電話が含まれています")
print("OK: 自テナントの公開FAQ（問いと答えのみ）が取得できる")
PY
echo ""

echo "=== [ネットワーク] ホスト公開は gateway の 127.0.0.1:${PORT} のみ、app/db はホストポートなし、db は内部網のみ ==="
API_CID="$(dc ps -q app)"
DB_CID="$(dc ps -q db)"
GW_CID="$(dc ps -q gateway)"
[ -n "$API_CID" ] && [ -n "$DB_CID" ] && [ -n "$GW_CID" ] || fail "[ネットワーク] コンテナIDを取得できません"
python3 - "$API_CID" "$DB_CID" "$GW_CID" "$PORT" <<'PY' || fail "[ネットワーク] 公開範囲が期待と違います"
import json, subprocess, sys
api, db, gw, port = sys.argv[1:5]
def ports(cid):
    out = subprocess.check_output(["docker", "inspect", "-f", "{{json .NetworkSettings.Ports}}", cid], text=True)
    return json.loads(out or "{}")
def nets(cid):
    out = subprocess.check_output(["docker", "inspect", "-f", "{{json .NetworkSettings.Networks}}", cid], text=True)
    return sorted((json.loads(out or "{}")).keys())
if any(v for v in ports(api).values()):
    sys.exit(f"app にホスト公開ポートがあります: {ports(api)}")
if any(v for v in ports(db).values()):
    sys.exit(f"db にホスト公開ポートがあります: {ports(db)}")
gw80 = ports(gw).get("80/tcp") or []
if len(gw80) != 1 or gw80[0].get("HostIp") != "127.0.0.1" or gw80[0].get("HostPort") != port:
    sys.exit(f"gateway のホスト公開が 127.0.0.1:{port} ではありません: {ports(gw)}")
db_nets = [n.rsplit("_", 1)[-1] for n in nets(db)]
if any(n == "frontend" for n in db_nets) or not any(n == "backend" for n in db_nets):
    sys.exit(f"db が内部網(backend)のみに属していません: {nets(db)}")
print(f"OK: gateway=127.0.0.1:{port} のみ公開、app/db はホストポートなし、db は {nets(db)}")
PY
echo ""

echo "ALL FIXED VERIFICATION CHECKS PASSED"
