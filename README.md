# infra-iac

**Headless WordPress + PostgreSQL + Redis + Nginx + Certbot**  
風俗グループ向け高レジリエンスインフラ構成 — Docker Compose IaC

---

## 概要

大手クラウド（AWS・Cloudflare）を使用できない業界において、  
**法令を遵守しながら高可用性・高ポータビリティなWebインフラを構築する**ための  
Infrastructure as Code です。

```
目標復旧時間（RTO）: 30分以内
目標復旧地点（RPO）: 24時間以内
BANリスク:          最小化（アダルト許容VPS + Bunny.net 使用）
```

---

## アーキテクチャ

```
Internet
    │
    ▼
┌─────────────┐
│    Nginx    │  ← リバースプロキシ・SSL終端・レートリミット
│ (Port 80/443)│    wp-admin: 管理者IPのみ / xmlrpc.php: 完全ブロック
└──────┬──────┘
       │ PHP-FPM (Port 9000)
       ▼
┌─────────────┐    ┌──────────────┐    ┌──────────┐
│  WordPress  │───▶│  PostgreSQL  │    │  Redis   │
│  (Headless) │    │  (永続データ) │    │ (トークン│
└─────────────┘    └──────────────┘    │ /レート  │
       │                               │  リミット)│
       │ REST API (/wp-json/)          └──────────┘
       ▼
┌─────────────┐
│   Next.js   │  ← Vercelにデプロイ（静的ファイルのみ = BAN対象外）
│  (Frontend) │
└─────────────┘

【画像・動画配信】
WordPress ─▶ Bunny.net CDN ─▶ ユーザー
              （アダルトOK / EU拠点 / AWS比コスト約1/10）
```

---

## 技術選定の理由

### なぜWordPressをヘッドレス化するのか

WordPressはCMSとして世界シェア40%超を占める。現場スタッフの操作習熟度という「人的資産」も含めたシステムであり、管理画面を別のツールに置き換えると教育コストが発生する。

一方、WordPressをそのまま公開するとセキュリティリスクが高い。  
**解決策:** フロントエンドをNext.jsに分離し、WordPressはREST APIサーバとして内部で動作させる。管理画面はWordPressのままなので教育コストはゼロ。

### なぜMySQLではなくPostgreSQLなのか

| 観点 | MySQL | PostgreSQL |
|------|-------|-----------|
| Next.js/Prisma親和性 | △ | ◎ |
| JSON型・全文検索 | △ | ◎ |
| 業務ツールとの統合 | 分離が面倒 | 同一DBで管理可能 |

### なぜRedisを追加するのか

| 用途 | 変更前 | 変更後 | 理由 |
|------|--------|--------|------|
| リフレッシュトークン | PostgreSQL | Redis | O(1)ルックアップ・TTL自動管理 |
| ログインレートリミット | メモリ | Redis | 複数プロセス間で共有可能 |

### なぜDockerで管理するのか

VPSのBANは予告なく発生する。「環境をコードとして管理する」ことで、新規VPSへの移行を**コマンド数回と30分**で完了できる。

```bash
git clone https://github.com/grayzone-eng/infra-iac.git
cd infra-iac && cp .env.example .env
sudo ./scripts/setup.sh
./scripts/restore.sh db latest
```

---

## セキュリティ設計

### 攻撃面の最小化

```
外部に公開するエンドポイント:
  ✓ /wp-json/          — REST API（レートリミット付き）
  ✓ /.well-known/      — Let's Encrypt認証

制限するエンドポイント:
  ⚠ /wp-admin/         — 管理者IPのみ
  ⚠ /wp-login.php      — 管理者IP + レートリミット（5回/分）

完全ブロック:
  ✗ /xmlrpc.php        — 403
  ✗ /wp-config.php     — 403
  ✗ /uploads/*.php     — 403（シェルアップロード攻撃対策）
  ✗ /.env              — 403
```

### セキュリティヘッダー

```nginx
Strict-Transport-Security: max-age=63072000; includeSubDomains
X-Frame-Options: SAMEORIGIN
X-Content-Type-Options: nosniff
Referrer-Policy: strict-origin-when-cross-origin
```

---

## ディレクトリ構成

```
infra-iac/
├── docker-compose.yml       # メイン構成（Nginx / WordPress / PostgreSQL / Redis / Certbot）
├── .env.example             # 環境変数テンプレート
├── nginx/
│   └── default.conf         # リバースプロキシ・SSL・セキュリティ設定
├── postgres/
│   └── init.sql             # DB初期化・業務ツール用スキーマ
├── scripts/
│   ├── setup.sh             # 初回セットアップ自動化
│   ├── backup.sh            # DB・メディアバックアップ
│   └── restore.sh           # リストア・BAN発生時Runbook
└── backups/                 # バックアップ保存先（.gitignore済み）
```

---

## セットアップ

### 前提

- Ubuntu 22.04 LTS のVPS（推奨: **FlokiNET**（本番）/ **Hetzner**（開発））
- ドメインのAレコードがVPSのIPに向いていること
- SSH接続できること

### 手順

```bash
git clone https://github.com/grayzone-eng/infra-iac.git
cd infra-iac
cp .env.example .env
nano .env   # ドメイン・DBパスワード・Redisパスワード・WordPressキーを設定
chmod +x scripts/*.sh
sudo ./scripts/setup.sh
```

---

## バックアップとリストア

```bash
./scripts/backup.sh db       # DBバックアップ
./scripts/backup.sh media    # メディアをBunny.netにアップロード
./scripts/restore.sh db latest   # 最新バックアップでリストア
./scripts/restore.sh runbook     # BAN発生時の復旧手順を確認
```

---

## 関連リポジトリ

- [headless-wp](../headless-wp) — Next.js フロントエンド（ISR）
- [media-pipeline](../media-pipeline) — EXIF除去・HLS変換 CLI
- [shift-api](../shift-api) — シフト管理バックエンドAPI
