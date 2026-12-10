#!/usr/bin/env bash
set -euo pipefail

# main（脆弱性のある構成）の再現スクリプト。
# 公表された出来事の流れ（初期パスワードのまま管理サイトへ不正ログイン → 画像アップロード機能から
# プログラムファイルのアップロード → 置かれたファイルの解釈 → app の権限で設定ファイルの読み取り・
# 他テナントのデータ照会）を、このリポジトリの小さな自作アプリの中だけで再現する。
# 送信先は 127.0.0.1 のこのラボだけ。1件でも期待と違えば終了コード 1 で止まる。

ROOT="$(cd "$(dirname "$0")/.." && pwd)"
cd "$ROOT"

LAB_ID="lab_faq_portal"
CONFIG_MARKER="fictional-faq-portal-secret-marker"
CONFIG_PATH="/app/config/portal.conf"
INITIAL_PASSWORD="ChangeMe-2026"
OPS_PASSWORD="ops-rotated-pass-7k2"
ALLOWED_SOURCE="203.0.113.10"
DISALLOWED_SOURCE="198.51.100.5"
PORT="${LAB_PORT:-18240}"

fail() { echo "FAIL: $*" >&2; exit 1; }

case "$PORT" in
  ''|*[!0-9]*) fail "LAB_PORT は数字だけで指定してください（指定値: ${PORT}）" ;;
esac
if [ "${#PORT}" -gt 5 ] || [ "$PORT" -lt 1 ] || [ "$PORT" -gt 65535 ]; then
  fail "LAB_PORT は 1〜65535 で指定してください（指定値: ${PORT}）"
fi
BASE="http://127.0.0.1:${PORT}"

for c in curl python3 docker mktemp; do
  command -v "$c" >/dev/null 2>&1 || fail "${c} コマンドが見つかりません"
done

TMP="$(mktemp -d)"
trap 'rm -rf "$TMP"' EXIT

dc() { docker compose --project-directory "$ROOT" -f "$ROOT/docker-compose.yml" "$@"; }

HTTP_CODE=""
http() {
  local out="$1"; shift
  local rc=0
  HTTP_CODE="$(curl -sS --noproxy '*' --connect-timeout 3 --max-time 20 -o "$out" -w '%{http_code}' "$@")" || rc=$?
  [ "$rc" -eq 0 ] || fail "curl が失敗しました（curl の終了コード ${rc}）"
}

expect_code() {
  local label="$1" expected="$2"
  echo "${label} -> HTTP_STATUS:${HTTP_CODE}"
  [ "$HTTP_CODE" = "$expected" ] || fail "${label}: HTTP ${expected} を期待しましたが ${HTTP_CODE} でした"
}

echo "=== [0] 対象の確認と起動待ち（${BASE}/ready） ==="
PUBLISHED="$(dc port gateway 80 2>/dev/null || true)"
if [ "$PUBLISHED" != "127.0.0.1:${PORT}" ]; then
  fail "この Compose プロジェクトの gateway が 127.0.0.1:${PORT} を公開していません（実際: ${PUBLISHED:-なし}）。docker compose up -d --build が成功しているか、LAB_PORT が起動時と同じかを確かめてください"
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
if d.get("status") != "ready" or d.get("lab") != sys.argv[2]:
    sys.exit(f"FAIL: /ready がこのラボの応答ではありません: {d!r}")
print(f"READY: lab={d.get('lab')} mode={d.get('mode')}")
PY
echo ""

NONCE="$(python3 -c 'import secrets; print(secrets.token_hex(6))')"

echo "=== [1] 認証層：初期パスワードのままでログインでき、接続元の制限も効いていない ==="
# 初期パスワードのアカウント（must_change）で、しかも許可外の送信元からログインできる
printf '{"tenant":"alpha","username":"admin","password":"%s"}' "$INITIAL_PASSWORD" > "$TMP/login_init.json"
http "$TMP/r_init" -H "Content-Type: application/json" -H "X-Forwarded-For: ${DISALLOWED_SOURCE}" --data @"$TMP/login_init.json" "${BASE}/manage/login"
cat "$TMP/r_init"; echo ""
expect_code "[1] 初期パスワード＋許可外の送信元でのログイン" "200"
python3 - "$TMP/r_init" <<'PY'
import json, sys
d = json.load(open(sys.argv[1], encoding="utf-8"))
if d.get("status") != "ok" or not str(d.get("token", "")).startswith("sess_"):
    sys.exit(f"FAIL: ログインが成功していません: {d!r}")
print("REPRODUCED(auth): 初期パスワードのまま・許可外の送信元でもログインできた")
PY
# 以降の操作には ops アカウントのセッションを使う
printf '{"tenant":"alpha","username":"ops","password":"%s"}' "$OPS_PASSWORD" > "$TMP/login_ops.json"
http "$TMP/r_ops" -H "Content-Type: application/json" -H "X-Forwarded-For: ${ALLOWED_SOURCE}" --data @"$TMP/login_ops.json" "${BASE}/manage/login"
expect_code "[1] 変更後パスワードでのログイン（正常系）" "200"
TOKEN="$(python3 -c 'import json,sys; print(json.load(open(sys.argv[1]))["token"])' "$TMP/r_ops")"
echo ""

echo "=== [2] アップロード層：画像ではないプログラムファイルを、送った名前のまま保存できる ==="
PROG_NAME="lab-program-${NONCE}.labx"
printf 'LABCMD:READ:%s\n' "$CONFIG_PATH" > "$TMP/$PROG_NAME"
http "$TMP/r_up" -H "Authorization: Bearer ${TOKEN}" -F "file=@${TMP}/${PROG_NAME};type=application/octet-stream" "${BASE}/manage/faq/attach"
cat "$TMP/r_up"; echo ""
expect_code "[2] プログラムファイルの添付" "200"
python3 - "$TMP/r_up" "$PROG_NAME" <<'PY'
import json, sys
d = json.load(open(sys.argv[1], encoding="utf-8"))
if d.get("status") != "stored" or d.get("name") != sys.argv[2] or d.get("url") != f"/faq/assets/{sys.argv[2]}":
    sys.exit(f"FAIL: 送ったファイル名のまま保存されていません: {d!r}")
print(f"REPRODUCED(upload): プログラムファイルが送った名前のまま保存された（{d.get('name')}）")
PY
echo ""

echo "=== [3] 配信・実行層：置かれたファイルが解釈され、app の権限で設定ファイルが読まれる ==="
http "$TMP/r_read" "${BASE}/faq/assets/${PROG_NAME}"
cat "$TMP/r_read"; echo ""
expect_code "[3] 置かれたファイルの取得" "200"
python3 - "$TMP/r_read" "$CONFIG_MARKER" "$TMP/$PROG_NAME" <<'PY'
import sys
body = open(sys.argv[1], encoding="utf-8", errors="replace").read()
sent = open(sys.argv[3], encoding="utf-8").read()
if body == sent:
    sys.exit("FAIL: 置いたファイルがそのまま返りました（解釈されていません）")
if sys.argv[2] not in body:
    sys.exit("FAIL: 設定ファイルの中身（目印）が返っていません")
print("REPRODUCED(serve): 置かれた .labx が解釈され、設定ファイルの目印が返った")
PY
echo ""

echo "=== [4] 権限・テナント分離層：他テナントのデータまで照会でき、app は root で秘密表・設定も読める ==="
# (a) 置かれたプログラムから他テナント（beta）の問い合わせ者情報まで読み出せる
DB_PROG="lab-dbread-${NONCE}.labx"
printf 'LABCMD:DBREAD:beta\n' > "$TMP/$DB_PROG"
http "$TMP/r_dbup" -H "Authorization: Bearer ${TOKEN}" -F "file=@${TMP}/${DB_PROG};type=application/octet-stream" "${BASE}/manage/faq/attach"
expect_code "[4a] 他テナント照会プログラムの添付" "200"
http "$TMP/r_db" "${BASE}/faq/assets/${DB_PROG}"
cat "$TMP/r_db"; echo ""
expect_code "[4a] 他テナント照会プログラムの取得" "200"
python3 - "$TMP/r_db" <<'PY'
import sys
body = open(sys.argv[1], encoding="utf-8", errors="replace").read()
if "佐藤 花子" not in body or "090-0000-0022" not in body:
    sys.exit(f"FAIL: alpha のセッションから beta の問い合わせ者情報を読めていません: {body!r}")
print("REPRODUCED(tenant): alpha のセッションから beta のデータを照会できた")
PY

# (b) app は root で動き、設定ファイル・秘密表・スーパーユーザー権限がそのまま
dc exec -T app python3 - "$CONFIG_PATH" "$CONFIG_MARKER" <<'PY' || fail "[4b] 権限の確認が期待と違います"
import json, os, sys
import psycopg
path, marker = sys.argv[1], sys.argv[2]
res = {}
with open("/proc/1/status", encoding="utf-8") as fh:
    for line in fh:
        if line.startswith("Uid:"):
            res["server_uid"] = int(line.split()[2])
try:
    res["config_marker_read"] = marker in open(path, encoding="utf-8").read()
except Exception as exc:
    res["config_marker_read"] = f"ERR:{type(exc).__name__}"
with psycopg.connect(os.environ["DATABASE_URL"], autocommit=True) as conn:
    with conn.cursor() as cur:
        cur.execute("SELECT usesuper FROM pg_user WHERE usename = current_user")
        res["is_super"] = cur.fetchone()[0]
    with conn.cursor() as cur:
        cur.execute("SET app.tenant = 'alpha'")
        cur.execute("SELECT count(*) FROM faq_entries WHERE tenant_code = 'beta'")
        res["cross_tenant_rows"] = cur.fetchone()[0]
    with conn.cursor() as cur:
        cur.execute("SELECT secret_value FROM portal_secrets WHERE secret_key = 'portal_master_token'")
        res["secret_read"] = cur.fetchone()[0]
print(json.dumps(res, ensure_ascii=False))
ok = (
    res.get("server_uid") == 0
    and res.get("config_marker_read") is True
    and res.get("is_super") is True
    and isinstance(res.get("cross_tenant_rows"), int) and res["cross_tenant_rows"] > 0
    and res.get("secret_read") == "fictional-portal-master-secret"
)
sys.exit(0 if ok else 1)
PY
echo "REPRODUCED(priv): app は root・SUPERUSER・設定ファイルと秘密表の読み取り・他テナント照会がすべて通る"
echo ""

echo "ALL VULNERABILITY REPRODUCTION CHECKS PASSED"
