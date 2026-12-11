-- 教材用の架空データベース初期化スクリプト（実在の人物・団体・住所・認証情報は一切含まない）

CREATE ROLE lab_app WITH LOGIN PASSWORD 'lab_app_demo_pass';

-- 管理画面を使う担当者（受託事業者の運用担当2人と、委託元の確認担当1人。すべて架空）
CREATE TABLE lab_staff_accounts (
    staff_id INTEGER PRIMARY KEY,
    api_token TEXT NOT NULL UNIQUE,
    staff_role TEXT NOT NULL CHECK (staff_role IN ('vendor', 'reviewer')),
    display_name TEXT NOT NULL
);

INSERT INTO lab_staff_accounts (staff_id, api_token, staff_role, display_name) VALUES
    (1, 'tok_vendor_alpha', 'vendor', '架空受託事業者 運用担当A'),
    (2, 'tok_vendor_bravo', 'vendor', '架空受託事業者 運用担当B'),
    (3, 'tok_office_reviewer', 'reviewer', '架空のサンプル市 委託元確認担当');

-- アンケートの定義と設定
CREATE TABLE lab_surveys (
    survey_code TEXT PRIMARY KEY,
    title TEXT NOT NULL,
    status TEXT NOT NULL CHECK (status IN ('draft', 'published', 'closed')),
    collects_personal_info BOOLEAN NOT NULL,
    -- 回答の送信後に出る完了画面で「それまでの回答」を見せる設定
    show_prior_responses BOOLEAN NOT NULL DEFAULT FALSE,
    created_by INTEGER NOT NULL REFERENCES lab_staff_accounts(staff_id),
    approved_by INTEGER REFERENCES lab_staff_accounts(staff_id),
    approved_at TIMESTAMPTZ,
    CONSTRAINT chk_no_prior_with_personal_info CHECK (NOT (collects_personal_info AND show_prior_responses)),
    CONSTRAINT chk_approver_not_creator CHECK (approved_by IS NULL OR approved_by <> created_by),
    CONSTRAINT chk_published_personal_info_approved CHECK (
        status <> 'published' OR NOT collects_personal_info OR approved_by IS NOT NULL
    )
);

INSERT INTO lab_surveys (survey_code, title, status, collects_personal_info, show_prior_responses, created_by, approved_by, approved_at) VALUES
    -- 層1：個人情報を集める応募アンケートでは「それまでの回答を表示」をオフにし、委託元の確認担当の承認を経て公開した状態
    ('S-GIFT', 'プレゼントキャンペーン応募アンケート（架空）', 'published', TRUE, FALSE, 1, 3, '2026-08-31T12:00:00+09:00'),
    ('S-POLL', '施設の満足度クイックアンケート（架空・個人情報なし）', 'published', FALSE, TRUE, 1, NULL, NULL),
    ('S-DRAFT', '次回キャンペーン応募アンケート（下書き・架空）', 'draft', TRUE, FALSE, 1, NULL, NULL),
    ('S-DRAFT2', '返礼品モニター募集アンケート（下書き・架空）', 'draft', TRUE, FALSE, 2, NULL, NULL);

-- 回答（個人情報の列は、個人情報を集めるアンケートのときだけ埋まる）
CREATE TABLE lab_survey_responses (
    response_id SERIAL PRIMARY KEY,
    survey_code TEXT NOT NULL REFERENCES lab_surveys(survey_code),
    receipt_token TEXT NOT NULL UNIQUE,
    full_name TEXT,
    postal_address TEXT,
    phone TEXT,
    email TEXT,
    heard_from TEXT NOT NULL,
    submitted_at TIMESTAMPTZ NOT NULL DEFAULT NOW()
);

INSERT INTO lab_survey_responses (survey_code, receipt_token, full_name, postal_address, phone, email, heard_from, submitted_at) VALUES
    ('S-GIFT', 'rcp_seed_gift_01', '山田 太郎', '東京都サンプル区一丁目1-1', '090-0000-0011', 'taro.yamada@example.invalid', 'SNS', '2026-08-31T13:05:00+09:00'),
    ('S-GIFT', 'rcp_seed_gift_02', '佐藤 花子', '東京都サンプル区二丁目2-2', '090-0000-0012', 'hanako.sato@example.invalid', 'チラシ', '2026-08-31T14:10:00+09:00'),
    ('S-GIFT', 'rcp_seed_gift_03', '鈴木 一郎', '東京都サンプル区三丁目3-3', '090-0000-0013', 'ichiro.suzuki@example.invalid', '知人の紹介', '2026-08-31T15:20:00+09:00'),
    ('S-GIFT', 'rcp_seed_gift_04', '高橋 美咲', '東京都サンプル区四丁目4-4', '090-0000-0014', 'misaki.takahashi@example.invalid', 'SNS', '2026-08-31T18:45:00+09:00'),
    ('S-GIFT', 'rcp_seed_gift_05', '田中 健太', '東京都サンプル区五丁目5-5', '090-0000-0015', 'kenta.tanaka@example.invalid', 'その他', '2026-08-31T21:30:00+09:00'),
    ('S-GIFT', 'rcp_seed_gift_06', '伊藤 彩', '東京都サンプル区六丁目6-6', '090-0000-0016', 'aya.ito@example.invalid', 'SNS', '2026-09-01T06:15:00+09:00'),
    ('S-POLL', 'rcp_seed_poll_01', NULL, NULL, NULL, NULL, 'SNS', '2026-08-30T10:00:00+09:00'),
    ('S-POLL', 'rcp_seed_poll_02', NULL, NULL, NULL, NULL, 'チラシ', '2026-08-30T11:00:00+09:00'),
    ('S-POLL', 'rcp_seed_poll_03', NULL, NULL, NULL, NULL, 'SNS', '2026-08-30T12:00:00+09:00');

-- 層4：閲覧・設定変更・承認・公開の記録（個人情報・受付番号・トークンは入れない）
CREATE TABLE lab_access_logs (
    log_id SERIAL PRIMARY KEY,
    occurred_at TIMESTAMPTZ NOT NULL DEFAULT NOW(),
    actor_kind TEXT NOT NULL,
    actor_ref TEXT NOT NULL,
    action TEXT NOT NULL,
    target_ref TEXT NOT NULL,
    decision TEXT NOT NULL,
    returned_count INTEGER NOT NULL DEFAULT 0
);

-- アプリ接続ロールの権限を、必要な表・列・操作に絞る
REVOKE ALL ON SCHEMA public FROM PUBLIC;
GRANT USAGE ON SCHEMA public TO lab_app;
REVOKE ALL ON ALL TABLES IN SCHEMA public FROM PUBLIC, lab_app;
REVOKE ALL ON ALL SEQUENCES IN SCHEMA public FROM PUBLIC, lab_app;
GRANT SELECT (staff_id, api_token, staff_role) ON lab_staff_accounts TO lab_app;
GRANT SELECT ON lab_surveys TO lab_app;
GRANT UPDATE (status, show_prior_responses, approved_by, approved_at) ON lab_surveys TO lab_app;
GRANT SELECT (response_id, survey_code, receipt_token, heard_from) ON lab_survey_responses TO lab_app;
GRANT INSERT ON lab_survey_responses TO lab_app;
GRANT USAGE ON SEQUENCE lab_survey_responses_response_id_seq TO lab_app;
-- 記録は追記だけ（読み出し・書き換え・削除はできない）
GRANT INSERT ON lab_access_logs TO lab_app;
GRANT USAGE ON SEQUENCE lab_access_logs_log_id_seq TO lab_app;
