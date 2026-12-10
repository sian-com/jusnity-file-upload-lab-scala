-- lab_faq_portal 教材DB（main：脆弱構成）。すべて架空データ。
-- 脆弱点（権限・テナント分離層）：
--   * アプリ接続ロール portal_app を SUPERUSER にしている（最小権限ではない）。
--   * faq_entries に行レベルセキュリティ（RLS）が無く、1テナントの接続から他テナントの行まで読める。
--   * 内部の秘密表 portal_secrets も portal_app から参照できる。

CREATE ROLE portal_app WITH LOGIN PASSWORD 'portal_app_demo_pass' SUPERUSER;

CREATE TABLE tenants (
    tenant_code        text PRIMARY KEY,
    display_name       text NOT NULL,
    mgmt_source_allow  text NOT NULL   -- 管理サイトのアクセス元として許可する送信元（教材用。CIDRではなく単一IPの見本）
);

CREATE TABLE manage_accounts (
    tenant_code      text NOT NULL REFERENCES tenants(tenant_code),
    username         text NOT NULL,
    password_sha256  text NOT NULL,   -- 架空パスワードの SHA-256（平文は保存しない）
    must_change      boolean NOT NULL,-- true＝初期パスワードのまま（変更されていない）
    PRIMARY KEY (tenant_code, username)
);

CREATE TABLE faq_entries (
    entry_id       integer PRIMARY KEY,
    tenant_code    text NOT NULL REFERENCES tenants(tenant_code),
    question       text NOT NULL,
    answer         text NOT NULL,
    contact_name   text NOT NULL,   -- 問い合わせ者の氏名（架空）
    contact_phone  text NOT NULL    -- 問い合わせ者の電話番号（架空）
);

CREATE TABLE portal_secrets (
    secret_key    text PRIMARY KEY,
    secret_value  text NOT NULL
);

INSERT INTO tenants (tenant_code, display_name, mgmt_source_allow) VALUES
    ('alpha', 'テナントA（架空）', '203.0.113.10'),
    ('beta',  'テナントB（架空）', '203.0.113.20');

-- 初期パスワード 'ChangeMe-2026'（must_change=true）と、変更後パスワード（must_change=false）を見本として置く。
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

-- main（脆弱）：portal_app は SUPERUSER なので、以下の GRANT は実質無関係（どの表も読める）。
GRANT SELECT ON faq_entries, tenants, manage_accounts TO portal_app;
