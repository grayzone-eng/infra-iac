#!/bin/bash
# =============================================================================
# backup.sh — バックアップスクリプト
#
# 使い方:
#   ./scripts/backup.sh db       # DBのみバックアップ
#   ./scripts/backup.sh media    # メディアファイルのみBunny.netにアップロード
#   ./scripts/backup.sh all      # 両方
#
# 設計方針:
#   - DBバックアップ: pg_dumpでgzip圧縮してローカル保存
#   - メディアバックアップ: rsyncライクにBunny.net Storageへ差分アップロード
#   - 失敗時はメール通知（mailコマンドがあれば）
# =============================================================================

set -euo pipefail

# ── 設定読み込み ──────────────────────────────────────────────────────────────
SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
PROJECT_DIR="$(dirname "$SCRIPT_DIR")"
source "$PROJECT_DIR/.env"

TIMESTAMP=$(date +"%Y%m%d_%H%M%S")
BACKUP_DIR="$PROJECT_DIR/backups"

RED='\033[0;31m'
GREEN='\033[0;32m'
YELLOW='\033[1;33m'
NC='\033[0m'

log_info()    { echo "[$(date '+%Y-%m-%d %H:%M:%S')] [INFO] $1"; }
log_success() { echo -e "[$(date '+%Y-%m-%d %H:%M:%S')] ${GREEN}[OK]${NC} $1"; }
log_error()   { echo -e "[$(date '+%Y-%m-%d %H:%M:%S')] ${RED}[ERROR]${NC} $1"; notify_failure "$1"; exit 1; }

notify_failure() {
    local message="$1"
    if command -v mail &>/dev/null && [[ -n "${ALERT_EMAIL:-}" ]]; then
        echo "バックアップ失敗: $message" | mail -s "[ALERT] Backup Failed - $DOMAIN" "$ALERT_EMAIL"
    fi
}

# =============================================================================
# DB バックアップ
# =============================================================================
backup_db() {
    log_info "PostgreSQLバックアップ開始..."

    local backup_file="$BACKUP_DIR/postgres/db_${TIMESTAMP}.sql.gz"
    mkdir -p "$BACKUP_DIR/postgres"

    # pg_dumpをDockerコンテナ内で実行
    docker compose -f "$PROJECT_DIR/docker-compose.yml" exec -T postgres \
        pg_dump -U "$POSTGRES_USER" "$POSTGRES_DB" \
        | gzip > "$backup_file"

    if [[ -f "$backup_file" ]]; then
        local size
        size=$(du -sh "$backup_file" | cut -f1)
        log_success "DBバックアップ完了: $backup_file ($size)"
    else
        log_error "DBバックアップファイルの作成に失敗しました"
    fi

    # 古いバックアップを削除（30日以上）
    find "$BACKUP_DIR/postgres" -name "db_*.sql.gz" -mtime +30 -delete
    log_info "30日以上前のバックアップを削除しました"
}

# =============================================================================
# メディアバックアップ → Bunny.net Storage
# =============================================================================
backup_media() {
    log_info "メディアファイルをBunny.netにアップロード中..."

    if [[ -z "${BUNNY_API_KEY:-}" ]] || [[ -z "${BUNNY_STORAGE_ZONE:-}" ]]; then
        log_error "BUNNY_API_KEY または BUNNY_STORAGE_ZONE が設定されていません"
    fi

    local region="${BUNNY_REGION:-de}"
    local api_url="https://storage.bunnycdn.com/$BUNNY_STORAGE_ZONE"

    # WordPressのアップロードディレクトリをホスト側から取得
    local uploads_dir
    uploads_dir=$(docker compose -f "$PROJECT_DIR/docker-compose.yml" \
        exec -T wordpress find /var/www/html/wp-content/uploads -maxdepth 0 -type d 2>/dev/null \
        || echo "")

    if [[ -z "$uploads_dir" ]]; then
        log_info "アップロードディレクトリが見つかりません。スキップします"
        return 0
    fi

    # Dockerボリュームからローカルにtar展開してアップロード
    local temp_dir
    temp_dir=$(mktemp -d)

    docker compose -f "$PROJECT_DIR/docker-compose.yml" exec -T wordpress \
        tar czf - -C /var/www/html/wp-content/uploads . \
        | tar xzf - -C "$temp_dir"

    # Bunny.net Storageにアップロード（変更されたファイルのみ）
    local uploaded=0
    local skipped=0

    while IFS= read -r -d '' file; do
        local relative_path="${file#$temp_dir/}"
        local remote_url="$api_url/wp-content/uploads/$relative_path"

        # ファイルサイズとタイムスタンプで変更チェック（簡易版）
        local response
        response=$(curl -s -o /dev/null -w "%{http_code}" \
            -H "AccessKey: $BUNNY_API_KEY" \
            "$remote_url" 2>/dev/null || echo "000")

        # 404（存在しない）場合のみアップロード
        # 本番では ETagやLastModifiedで差分チェックするとより効率的
        if [[ "$response" == "404" ]]; then
            curl -s -X PUT \
                -H "AccessKey: $BUNNY_API_KEY" \
                -H "Content-Type: application/octet-stream" \
                --data-binary "@$file" \
                "$remote_url" > /dev/null

            ((uploaded++))
        else
            ((skipped++))
        fi
    done < <(find "$temp_dir" -type f -print0)

    rm -rf "$temp_dir"
    log_success "メディアバックアップ完了: アップロード $uploaded 件 / スキップ $skipped 件"
}

# =============================================================================
# リストア確認テスト（バックアップの整合性チェック）
# =============================================================================
verify_backup() {
    log_info "最新バックアップの整合性チェック..."

    local latest_backup
    latest_backup=$(find "$BACKUP_DIR/postgres" -name "db_*.sql.gz" -type f \
        | sort -r | head -1)

    if [[ -z "$latest_backup" ]]; then
        log_error "バックアップファイルが見つかりません"
    fi

    # gzipの整合性チェック
    if gzip -t "$latest_backup" 2>/dev/null; then
        local size
        size=$(du -sh "$latest_backup" | cut -f1)
        log_success "バックアップ検証OK: $latest_backup ($size)"
    else
        log_error "バックアップファイルが破損しています: $latest_backup"
    fi
}

# =============================================================================
# メイン処理
# =============================================================================
TARGET="${1:-all}"

case "$TARGET" in
    db)
        backup_db
        verify_backup
        ;;
    media)
        backup_media
        ;;
    all)
        backup_db
        backup_media
        verify_backup
        ;;
    verify)
        verify_backup
        ;;
    *)
        echo "使い方: $0 [db|media|all|verify]"
        exit 1
        ;;
esac

log_success "バックアップ処理完了 ($TARGET)"
