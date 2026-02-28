#!/bin/bash
# =============================================================================
# restore.sh — リストアスクリプト（BAN・障害発生時の復旧手順）
#
# 使い方:
#   ./scripts/restore.sh list                          # バックアップ一覧
#   ./scripts/restore.sh db db_20250814_030000.sql.gz  # 指定ファイルでリストア
#   ./scripts/restore.sh db latest                     # 最新バックアップでリストア
#
# 目標復旧時間: 30分以内
# =============================================================================

set -euo pipefail

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
PROJECT_DIR="$(dirname "$SCRIPT_DIR")"
source "$PROJECT_DIR/.env"

BACKUP_DIR="$PROJECT_DIR/backups"

RED='\033[0;31m'
GREEN='\033[0;32m'
YELLOW='\033[1;33m'
BLUE='\033[0;34m'
NC='\033[0m'

log_info()    { echo -e "${BLUE}[INFO]${NC} $1"; }
log_success() { echo -e "${GREEN}[OK]${NC} $1"; }
log_warn()    { echo -e "${YELLOW}[WARN]${NC} $1"; }
log_error()   { echo -e "${RED}[ERROR]${NC} $1"; exit 1; }

# =============================================================================
# バックアップ一覧表示
# =============================================================================
list_backups() {
    echo ""
    echo "利用可能なDBバックアップ:"
    echo "─────────────────────────────────────────"
    if ls "$BACKUP_DIR/postgres/db_"*.sql.gz 2>/dev/null | head -20; then
        echo "─────────────────────────────────────────"
        echo ""
    else
        log_warn "バックアップファイルが見つかりません"
    fi
}

# =============================================================================
# DBリストア
# =============================================================================
restore_db() {
    local target="${1:-latest}"
    local backup_file

    if [[ "$target" == "latest" ]]; then
        backup_file=$(find "$BACKUP_DIR/postgres" -name "db_*.sql.gz" -type f \
            | sort -r | head -1)
        if [[ -z "$backup_file" ]]; then
            log_error "バックアップファイルが見つかりません"
        fi
    else
        backup_file="$BACKUP_DIR/postgres/$target"
        if [[ ! -f "$backup_file" ]]; then
            log_error "指定されたバックアップファイルが見つかりません: $backup_file"
        fi
    fi

    log_warn "==================================================================="
    log_warn "警告: 現在のデータベースは上書きされます"
    log_warn "リストアファイル: $backup_file"
    log_warn "==================================================================="
    read -p "続行しますか？ [yes/N]: " confirm
    if [[ "$confirm" != "yes" ]]; then
        log_info "リストアをキャンセルしました"
        exit 0
    fi

    log_info "データベースをリストア中..."

    # 既存DBをドロップして再作成
    docker compose -f "$PROJECT_DIR/docker-compose.yml" exec -T postgres \
        psql -U "$POSTGRES_USER" -c "DROP DATABASE IF EXISTS ${POSTGRES_DB};"

    docker compose -f "$PROJECT_DIR/docker-compose.yml" exec -T postgres \
        psql -U "$POSTGRES_USER" -c "CREATE DATABASE ${POSTGRES_DB};"

    # バックアップをリストア
    gunzip -c "$backup_file" | \
        docker compose -f "$PROJECT_DIR/docker-compose.yml" exec -T postgres \
        psql -U "$POSTGRES_USER" "$POSTGRES_DB"

    log_success "データベースのリストアが完了しました"

    # WordPressを再起動して接続をリセット
    docker compose -f "$PROJECT_DIR/docker-compose.yml" restart wordpress
    log_success "WordPressを再起動しました"
}

# =============================================================================
# 新規VPSへの移行手順（BANされたときのRunbook）
# =============================================================================
show_runbook() {
    cat << 'EOF'

=============================================================================
  BAN発生時 復旧Runbook — 目標: 30分以内
=============================================================================

[ ] Step 1 (0〜5分): 新しいVPSを起動
    - Datapacket / Hostinger / etc. で新規VPSを契約
    - Ubuntu 22.04 LTS を選択
    - SSHキーを設定

[ ] Step 2 (5〜10分): リポジトリをクローン
    git clone https://github.com/grayzone-eng/infra-iac.git
    cd infra-iac
    cp .env.example .env
    # .envに既存の設定値を貼り付ける（パスワード等は記憶しておくか
    # 別の安全な場所に保管しておくこと）

[ ] Step 3 (10〜15分): セットアップ実行
    chmod +x scripts/setup.sh
    sudo ./scripts/setup.sh
    # SSL証明書取得: ドメインのDNSを新しいIPに向けてから実行
    # TTLを事前に300秒に下げておくとDNS伝播が5分以内で完了

[ ] Step 4 (15〜20分): DBリストア
    ./scripts/restore.sh db latest

[ ] Step 5 (20〜25分): メディアファイルの確認
    # Bunny.netのメディアはそのまま使えるため追加作業不要
    # WordPress設定でBunny.netのURLを確認するのみ

[ ] Step 6 (25〜30分): 動作確認
    - https://NEW_DOMAIN/wp-json/wp/v2/posts でREST APIの応答確認
    - Next.jsのフロントエンドが正常に表示されることを確認
    - 管理画面 /wp-admin/ へのアクセスを確認

=============================================================================
  DNS切り替えのポイント
=============================================================================
- 平常時からTTLを300秒（5分）に設定しておく
- Cloudflareが使えない場合はBunny DNS or 独自DNS
- BAN発生後はすぐにDNSを向け替える（TTLが低ければ5分で反映）

EOF
}

# =============================================================================
# メイン処理
# =============================================================================
case "${1:-help}" in
    list)
        list_backups
        ;;
    db)
        restore_db "${2:-latest}"
        ;;
    runbook)
        show_runbook
        ;;
    help|*)
        echo ""
        echo "使い方:"
        echo "  $0 list              — バックアップ一覧を表示"
        echo "  $0 db latest         — 最新DBバックアップでリストア"
        echo "  $0 db <filename>     — 指定ファイルでリストア"
        echo "  $0 runbook           — BAN発生時の復旧手順を表示"
        echo ""
        ;;
esac
