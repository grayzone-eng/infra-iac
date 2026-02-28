#!/bin/bash
# =============================================================================
# setup.sh — VPS初回セットアップスクリプト
#
# 実行順序:
#   1. 前提パッケージのインストール（Docker, Docker Compose）
#   2. ファイアウォール設定
#   3. .envファイルの確認
#   4. コンテナの起動
#   5. Let's Encrypt SSL証明書の取得
#   6. cronの設定（証明書自動更新・バックアップ）
#
# 使い方:
#   chmod +x scripts/setup.sh
#   sudo ./scripts/setup.sh
# =============================================================================

set -euo pipefail  # エラー・未定義変数・パイプエラーで即座に停止

# ── カラー出力 ────────────────────────────────────────────────────────────────
RED='\033[0;31m'
GREEN='\033[0;32m'
YELLOW='\033[1;33m'
BLUE='\033[0;34m'
NC='\033[0m' # No Color

log_info()    { echo -e "${BLUE}[INFO]${NC} $1"; }
log_success() { echo -e "${GREEN}[OK]${NC} $1"; }
log_warn()    { echo -e "${YELLOW}[WARN]${NC} $1"; }
log_error()   { echo -e "${RED}[ERROR]${NC} $1"; exit 1; }

# ── root確認 ──────────────────────────────────────────────────────────────────
if [[ $EUID -ne 0 ]]; then
    log_error "このスクリプトはrootで実行してください: sudo ./scripts/setup.sh"
fi

# ── .env確認 ──────────────────────────────────────────────────────────────────
if [[ ! -f .env ]]; then
    log_error ".envファイルが見つかりません。.env.exampleをコピーして設定してください:
    cp .env.example .env && nano .env"
fi

source .env
log_info ".envを読み込みました"

# ── 必須変数チェック ───────────────────────────────────────────────────────────
required_vars=(DOMAIN POSTGRES_USER POSTGRES_PASSWORD POSTGRES_DB WP_AUTH_KEY)
for var in "${required_vars[@]}"; do
    if [[ -z "${!var:-}" ]]; then
        log_error "必須の環境変数 $var が設定されていません"
    fi
done

# ── OS確認 ────────────────────────────────────────────────────────────────────
if ! grep -q "Ubuntu\|Debian" /etc/os-release 2>/dev/null; then
    log_warn "Ubuntu/Debian以外のOSです。動作確認はUbuntu 22.04 LTSで行っています"
fi

# =============================================================================
# Step 1: システムアップデートとDockerインストール
# =============================================================================
log_info "Step 1: システムアップデート..."
apt-get update -qq
apt-get upgrade -y -qq

log_info "Dockerをインストール中..."
if ! command -v docker &>/dev/null; then
    curl -fsSL https://get.docker.com | bash
    systemctl enable docker
    systemctl start docker
    log_success "Dockerをインストールしました"
else
    log_success "Dockerはインストール済みです: $(docker --version)"
fi

# =============================================================================
# Step 2: ファイアウォール設定（ufw）
# =============================================================================
log_info "Step 2: ファイアウォール設定..."

apt-get install -y -qq ufw

# デフォルト設定
ufw default deny incoming
ufw default allow outgoing

# 許可するポート
ufw allow 22/tcp   comment 'SSH'
ufw allow 80/tcp   comment 'HTTP (Let\'s Encrypt + redirect)'
ufw allow 443/tcp  comment 'HTTPS'

# PostgreSQLとWordPressはDockerネットワーク内のみ（外部公開しない）
# ufwでDocker内部ネットワークを明示的に許可
ufw allow from 172.16.0.0/12 comment 'Docker internal'

# SSH以外のポートを全拒否（安全のため確認メッセージ）
log_warn "ファイアウォールを有効化します。SSHポート(22)が開いていることを確認してください"
echo "y" | ufw enable

log_success "ファイアウォール設定完了"
ufw status

# =============================================================================
# Step 3: ディレクトリ作成・パーミッション設定
# =============================================================================
log_info "Step 3: ディレクトリ構成..."
mkdir -p backups/postgres backups/media
chmod 750 backups
log_success "バックアップディレクトリを作成しました"

# =============================================================================
# Step 4: コンテナ起動（SSL取得前はHTTPのみ）
# =============================================================================
log_info "Step 4: コンテナを起動中..."

# 初回はSSLなしで起動（certbot用にHTTPが必要）
docker compose up -d nginx certbot postgres wordpress pgbackup

log_info "コンテナの起動を待機中（30秒）..."
sleep 30

# PostgreSQLのヘルスチェック
if docker compose exec postgres pg_isready -U "$POSTGRES_USER" -d "$POSTGRES_DB" &>/dev/null; then
    log_success "PostgreSQLが起動しました"
else
    log_error "PostgreSQLの起動に失敗しました。ログを確認: docker compose logs postgres"
fi

# =============================================================================
# Step 5: Let's Encrypt SSL証明書取得
# =============================================================================
log_info "Step 5: SSL証明書を取得中..."
log_warn "ドメイン: $DOMAIN がこのサーバのIPに向いていることを確認してください"

read -p "SSL証明書を取得しますか？ [y/N]: " confirm
if [[ "$confirm" =~ ^[Yy]$ ]]; then
    docker compose run --rm certbot certonly \
        --webroot \
        -w /var/www/certbot \
        -d "$DOMAIN" \
        -d "www.$DOMAIN" \
        --email "${ALERT_EMAIL:-admin@$DOMAIN}" \
        --agree-tos \
        --no-eff-email

    log_success "SSL証明書を取得しました"

    # NginxをSSL設定で再起動
    docker compose restart nginx
    log_success "NginxをSSL設定で再起動しました"
else
    log_warn "SSL証明書の取得をスキップしました。後で手動で実行してください:"
    log_warn "docker compose run --rm certbot certonly --webroot -w /var/www/certbot -d $DOMAIN"
fi

# =============================================================================
# Step 6: cron設定（証明書自動更新・バックアップ）
# =============================================================================
log_info "Step 6: cron設定..."

CRON_FILE="/etc/cron.d/infra-iac"
COMPOSE_DIR="$(pwd)"

cat > "$CRON_FILE" << EOF
# 証明書自動更新（毎日午前3時）
0 3 * * * root cd $COMPOSE_DIR && docker compose run --rm certbot renew --quiet && docker compose restart nginx >> /var/log/certbot-renew.log 2>&1

# PostgreSQLバックアップ（毎日午前4時）
# pgbackupコンテナが自動で実行するため、ここではログのローテーションのみ
0 4 * * * root find $COMPOSE_DIR/backups/postgres -name "*.sql.gz" -mtime +30 -delete

# メディアバックアップをBunny.netにアップロード（毎日午前5時）
0 5 * * * root cd $COMPOSE_DIR && ./scripts/backup.sh media >> /var/log/media-backup.log 2>&1
EOF

chmod 644 "$CRON_FILE"
log_success "cronを設定しました"

# =============================================================================
# 完了
# =============================================================================
echo ""
echo -e "${GREEN}============================================${NC}"
echo -e "${GREEN} セットアップ完了${NC}"
echo -e "${GREEN}============================================${NC}"
echo ""
echo -e "WordPress管理画面: ${BLUE}https://$DOMAIN/wp-admin/${NC}"
echo -e "REST API:          ${BLUE}https://$DOMAIN/wp-json/wp/v2/${NC}"
echo ""
echo "次のステップ:"
echo "  1. https://$DOMAIN/wp-admin/ でWordPressの初期設定を完了する"
echo "  2. PG4WPプラグインを有効化してPostgreSQLとの接続を確認する"
echo "  3. 管理者IPの制限を nginx/default.conf に設定する"
echo "  4. scripts/backup.sh をテスト実行してバックアップを確認する"
echo ""
echo "ログ確認:"
echo "  docker compose logs -f nginx"
echo "  docker compose logs -f wordpress"
echo "  docker compose logs -f postgres"
