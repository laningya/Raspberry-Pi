#!/bin/bash

# ==================== 配置区域 ====================
REMOTE_USER="root"
REMOTE_HOST="你的生产机IP"
REMOTE_PORT="22"
REMOTE_BACKUP_ROOT="/root/docker_backups"  # 与生产机 BACKUP_ROOT 一致
LOCAL_BACKUP_ROOT="/home/backup/docker"    # 本机保存目录
KEEP_DAYS_LOCAL=365             # 含今天，按源文件修改日期计算
LOG_DIR="/var/log/docker-backup"
LOG_KEEP_DAYS=30
# ==================================================

if [[ ! $KEEP_DAYS_LOCAL =~ ^[1-9][0-9]*$ || ! $LOG_KEEP_DAYS =~ ^[1-9][0-9]*$ ]]; then
    echo "备份和日志保留天数必须为正整数" >&2
    exit 1
fi

LOG_FILE="$LOG_DIR/rsync-$(date +%F).log"
mkdir -p "$LOG_DIR" "$LOCAL_BACKUP_ROOT" || exit 1
exec 2>>"$LOG_FILE" || exit 1

log() {
    printf '%(%F %T)T %s\n' -1 "$*" | tee -a "$LOG_FILE"
}

result=0
log "开始从 $REMOTE_HOST 拉取备份"
if ! find "$LOG_DIR" -maxdepth 1 -daystart -type f -regextype posix-extended \
    -regex '.*/rsync-[0-9]{4}-[0-9]{2}-[0-9]{2}\.log' -mtime "+$((LOG_KEEP_DAYS - 1))" -delete; then
    log "清理同步旧日志失败"
    result=1
fi

# 压缩包无需再次压缩。中断的文件单独保存，下次可复用已传输的部分。
# 不使用 --delete，生产机清理历史备份不会影响本机的保留期。
rsync -a --stats --exclude='*.tmp' --partial-dir=.rsync-partial \
    -e "ssh -p $REMOTE_PORT -o Compression=no" \
    "$REMOTE_USER@$REMOTE_HOST:$REMOTE_BACKUP_ROOT/" \
    "$LOCAL_BACKUP_ROOT/" >>"$LOG_FILE"
sync_status=$?
if (( sync_status != 0 )); then
    log "同步失败，rsync 退出码 $sync_status，跳过备份清理。详见 $LOG_FILE"
    exit "$sync_status"
fi

# 只清理本脚本对应的 服务名/服务名-backup-日期.tar.gz，保留手工归档。
archive_pattern='.*/([^/]+)/\1-backup-[0-9]{4}-[0-9]{2}-[0-9]{2}\.tar\.gz'
if removed=$(find "$LOCAL_BACKUP_ROOT" -mindepth 2 -maxdepth 2 -daystart -type f \
    -regextype posix-extended -regex "$archive_pattern" \
    -mtime "+$((KEEP_DAYS_LOCAL - 1))" -delete -printf '.'); then
    log "清理过期备份 ${#removed} 份，保留最近 $KEEP_DAYS_LOCAL 天"
else
    log "清理本地过期备份失败"
    result=1
fi

# 同步成功后清除一周未更新的断点文件，避免源文件下线后长期占用空间。
if ! find "$LOCAL_BACKUP_ROOT" -mindepth 3 -maxdepth 3 -type f \
    -path '*/.rsync-partial/*.tar.gz' -mtime +6 -delete; then
    log "清理过期断点文件失败"
    result=1
fi

log "异地同步结束，耗时 $SECONDS 秒，退出码 $result"
exit "$result"
