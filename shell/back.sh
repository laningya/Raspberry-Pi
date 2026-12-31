#!/bin/bash

# ==================== 配置区域 ====================
DOCKER_ROOT="/root/docker"       # 每个服务对应此目录下的一个 Compose 项目
SERVICES=("vaultwarden" "nginx" "nextcloud" "mysql")
BACKUP_ROOT="/root/docker_backups"  # 每个服务独立存放备份
KEEP_DAYS=7                     # 含今天，按文件修改日期计算
LOG_DIR="/var/log/docker-backup"
LOG_KEEP_DAYS=30
# ==================================================

if [[ ! $KEEP_DAYS =~ ^[1-9][0-9]*$ || ! $LOG_KEEP_DAYS =~ ^[1-9][0-9]*$ ]]; then
    echo "备份和日志保留天数必须为正整数" >&2
    exit 1
fi

DATE=$(date +%F)
LOG_FILE="$LOG_DIR/back-$DATE.log"
mkdir -p "$LOG_DIR" "$BACKUP_ROOT" || exit 1
exec 2>>"$LOG_FILE" || exit 1

log() {
    printf '%(%F %T)T %s\n' -1 "$*" | tee -a "$LOG_FILE"
}

# 每个项目在独立子 shell 中执行，切换目录和退出时的清理互不影响。
backup_service() (
    local service=$1 dir="$BACKUP_ROOT/$1" started=$SECONDS
    local archive="$dir/$service-backup-$DATE.tar.gz" tmp status=0

    log "[$service] 开始备份"
    if ! cd "$DOCKER_ROOT/$service" || ! mkdir -p "$dir"; then
        log "[$service] 无法访问服务目录或创建备份目录"
        return 1
    fi

    # 在同一目录写临时文件，打包成功后才替换正式文件。
    if ! tmp=$(mktemp "$archive.XXXXXX.tmp"); then
        log "[$service] 创建临时文件失败"
        return 1
    fi
    trap 'rm -f -- "$tmp"' EXIT
    if ! docker-compose stop >>"$LOG_FILE"; then
        log "[$service] 停止容器失败"
        return 1
    fi
    trap 'log "[$service] 备份中断，尝试重启容器"; docker-compose start >>"$LOG_FILE"; exit 1' HUP INT TERM

    if ! tar -czf "$tmp" -C "$DOCKER_ROOT" -- "$service" || ! mv -fT -- "$tmp" "$archive"; then
        log "[$service] 打包或保存失败，保留已有备份"
        status=1
    fi
    if ! docker-compose start >>"$LOG_FILE"; then
        log "[$service] 启动容器失败，请检查服务"
        status=1
    fi
    if (( status == 0 )); then
        log "[$service] 备份成功，$(stat -c %s "$archive") 字节，耗时 $((SECONDS - started)) 秒，$archive"
    fi
    return "$status"
)

result=0
log "开始生产机备份"
if ! find "$LOG_DIR" -maxdepth 1 -daystart -type f -regextype posix-extended \
    -regex '.*/back-[0-9]{4}-[0-9]{2}-[0-9]{2}\.log' -mtime "+$((LOG_KEEP_DAYS - 1))" -delete; then
    log "清理生产机旧日志失败"
    result=1
fi

skip=()
for service in "${SERVICES[@]}"; do
    if ! backup_service "$service"; then
        # 本次失败的服务保留旧备份，其他服务照常处理。
        skip+=('!' -path "$BACKUP_ROOT/$service/*")
        result=1
    fi
done

# 独立于 SERVICES 清理，覆盖已移出名单的服务。目录名必须与文件中的服务名一致。
# 同时处理断电等情况下残留的 .XXXXXX.tmp，使用相同的保留期。
archive_pattern='.*/([^/]+)/\1-backup-[0-9]{4}-[0-9]{2}-[0-9]{2}\.tar\.gz(\.[[:alnum:]]{6}\.tmp)?'
if removed=$(find "$BACKUP_ROOT" -mindepth 2 -maxdepth 2 -daystart -type f \
    -regextype posix-extended -regex "$archive_pattern" "${skip[@]}" \
    -mtime "+$((KEEP_DAYS - 1))" -delete -printf '.'); then
    log "清理过期备份文件 ${#removed} 个，保留最近 $KEEP_DAYS 天"
else
    log "清理生产机过期备份失败"
    result=1
fi

log "生产机备份结束，耗时 $SECONDS 秒，退出码 $result"
exit "$result"
