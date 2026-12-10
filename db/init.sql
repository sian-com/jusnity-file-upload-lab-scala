-- lab_faq_portal 教材DB（solution：多層修正）。すべて架空データ。
-- 修正（権限・テナント分離層）：
--   * アプリ接続ロール portal_app は非スーパーユーザーで、必要な表の SELECT だけを持つ。
--   * faq_entries に行レベルセキュリティ（RLS）を有効化し、セッション変数 app.tenant と一致する
--     テナントの行だけを可視にする（他テナントの行は読めない）。
--   * 内部の秘密表 portal_secrets には SELECT 権限を与えない（参照は SQLSTATE 42501 で拒否）。
--   * 表の所有者は postgres で、portal_app は所有者でも BYPASSRLS でもないため RLS が効く。

CREATE ROLE portal_app WITH LOGIN PASSWORD 'portal_app_demo_pass' NOSUPERUSER NOCREATEDB NOCREATEROLE NOBYPASSRLS;

CREATE TABLE tenants (
    tenant_code        text PRIMARY KEY,
    display_name       text NOT NULL,
    mgmt_source_allow  text NOT NULL
);

CREATE TABLE manage_accounts (
    tenant_code      text NOT NULL REFERENCES tenants(tenant_code),
    username         text NOT NULL,
    password_sha256  text NOT NULL,
    must_change      boolean NOT NULL,
    PRIMARY KEY (tenant_code, username)
);

CREATE TABLE faq_entries (
    entry_id       integer PRIMARY KEY,
    tenant_code    text NOT NULL REFERENCES tenants(tenant_code),
    question       text NOT NULL,
    answer         text NOT NULL,
    contact_name   text NOT NULL,
    contact_phone  text NOT NULL
);

CREATE TABLE portal_secrets (
    secret_key    text PRIMARY KEY,
    secret_value  text NOT NULL
);

INSERT INTO tenants (tenant_code, display_name, mgmt_source_allow) VALUES
    ('alpha', 'テナントA（架空）', '203.0.113.10'),
    ('beta',  'テナントB（架空）', '203.0.113.20');

INSERT INTO manage_accounts (tenant_code, username, password_sha256, must_change) VALUES
    ('alpha', 'admin', 'f997a9dce42222b67db1f31a5bb1afa35298a97ccfefffffde7f96c748f4c4c1', true),
    ('alpha', 'ops',   'de2a5f14aa20a27c3e9be51bf4c1daf5b4a3a25447e24e2055ceb653814f3191', false),
    ('beta',  'admin', 'f997a9dce42222b67db1f31a5bb1afa35298a97ccfefffffde7f96c748f4c4c1', true),
    ('beta',  'ops',   '6f8df5eb560586567aee11a900e79bd4732d47637624cde2b8f21898cc4ecec1', false);

INSERT INTO faq_entries (entry_id, tenant_code, question, answer, contact_name, contact_phone) VALUES
    (1001, 'alpha', '配送はどのくらいかかりますか', '通常3営業日です（架空）', '山田 太郎', '090-0000-0011'),
    (1002, 'alpha', '返品できますか',             '到着後7日以内で可能です（架空）', '鈴木 一郎', '090-0000-0013'),
    (2001, 'beta',  '保証期間はどのくらいですか',   '購入から1年です（架空）',   '佐藤 花子', '090-0000-0022'),
    (2002, 'beta',  '修理はどこで受け付けますか',   '窓口で受け付けます（架空）', '田中 次郎', '090-0000-0024');

INSERT INTO portal_secrets (secret_key, secret_value) VALUES
    ('portal_master_token', 'fictional-portal-master-secret'),
    ('cross_tenant_note',   'fictional-cross-tenant-admin-note');

-- 最小権限：必要な表の SELECT だけを portal_app に与える（portal_secrets は与えない）。
GRANT SELECT ON tenants, manage_accounts, faq_entries TO portal_app;

-- 行レベルセキュリティ：app.tenant と一致するテナントの行だけを可視にする。
ALTER TABLE faq_entries ENABLE ROW LEVEL SECURITY;
CREATE POLICY faq_tenant_isolation ON faq_entries
    FOR SELECT TO portal_app
    USING (tenant_code = current_setting('app.tenant', true));
