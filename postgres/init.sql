-- =============================================================================
-- init.sql — PostgreSQL初期化
-- WordPressはデフォルトでMySQL向けに設計されているが、
-- PG4WPプラグインを使用することでPostgreSQLで動作する
-- =============================================================================

-- タイムゾーン設定
SET timezone = 'Asia/Tokyo';

-- WordPress用の拡張機能
CREATE EXTENSION IF NOT EXISTS "uuid-ossp";

-- Next.js/Prisma用の追加スキーマ（WordPress DBと分離）
-- WordPressのテーブルはpublicスキーマ、
-- 業務ツール用テーブルはappスキーマに分ける
CREATE SCHEMA IF NOT EXISTS app;

-- 業務ツール: キャスト管理テーブル（シフト管理UIのバックエンド用）
CREATE TABLE IF NOT EXISTS app.casts (
    id          UUID PRIMARY KEY DEFAULT uuid_generate_v4(),
    name        VARCHAR(50)  NOT NULL,              -- 源氏名
    store_id    INTEGER      NOT NULL,              -- 店舗ID
    status      VARCHAR(20)  NOT NULL DEFAULT 'active',
    created_at  TIMESTAMPTZ  NOT NULL DEFAULT NOW(),
    updated_at  TIMESTAMPTZ  NOT NULL DEFAULT NOW()
);

-- 業務ツール: シフトテーブル
CREATE TABLE IF NOT EXISTS app.shifts (
    id          UUID PRIMARY KEY DEFAULT uuid_generate_v4(),
    cast_id     UUID         NOT NULL REFERENCES app.casts(id) ON DELETE CASCADE,
    store_id    INTEGER      NOT NULL,
    shift_date  DATE         NOT NULL,
    start_time  TIME         NOT NULL,
    end_time    TIME         NOT NULL,
    status      VARCHAR(20)  NOT NULL DEFAULT 'confirmed',  -- confirmed / pending / cancelled
    created_at  TIMESTAMPTZ  NOT NULL DEFAULT NOW(),
    UNIQUE(cast_id, shift_date)
);

-- インデックス（検索パフォーマンス）
CREATE INDEX IF NOT EXISTS idx_shifts_date      ON app.shifts(shift_date);
CREATE INDEX IF NOT EXISTS idx_shifts_store     ON app.shifts(store_id);
CREATE INDEX IF NOT EXISTS idx_shifts_cast      ON app.shifts(cast_id);
CREATE INDEX IF NOT EXISTS idx_casts_store      ON app.casts(store_id);

-- updated_atの自動更新トリガー
CREATE OR REPLACE FUNCTION app.update_updated_at()
RETURNS TRIGGER AS $$
BEGIN
    NEW.updated_at = NOW();
    RETURN NEW;
END;
$$ LANGUAGE plpgsql;

CREATE OR REPLACE TRIGGER trg_casts_updated_at
    BEFORE UPDATE ON app.casts
    FOR EACH ROW EXECUTE FUNCTION app.update_updated_at();
