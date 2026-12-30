#!/bin/bash

# ==========================================
# 哪吒面板 V2 自动备份与管理脚本
# v1.5.2: P0 修复 + python3 快照兜底 + tar 文件变化警告不再误判失败
# ==========================================

# 强制本脚本运行环境为北京时间 (东八区)
export TZ='Asia/Shanghai'

CURRENT_VERSION="1.5.2"
CONFIG_FILE="${NEZHA_BACKUP_CONFIG:-/root/.nezha_backup_config}"
NEZHA_DIR="${NEZHA_DIR:-/opt/nezha}"
BACKUP_LOCAL_DIR="${NEZHA_BACKUP_LOCAL_DIR:-/root}"
LOCK_FILE="${NEZHA_BACKUP_LOCK:-/root/.nezha_backup.lock}"
RCLONE_DIR="${NEZHA_RCLONE_DIR:-/root/.config/rclone}"
UPDATE_URL="https://raw.githubusercontent.com/ioiy/nezha_backup/main/bf.sh"
OPENSSL_ITER=600000
WORK_DIR=""
LOCK_HELD=0

# 保存配置: 用 %q 转义, 密码含引号/$/反引号也不会破坏配置或被 source 执行
save_config() {
    local quiet="${1:-}"
    local config_dir tmp_file
    config_dir=$(dirname "$CONFIG_FILE")
    mkdir -p "$config_dir" 2>/dev/null || return 1
    tmp_file=$(mktemp "${CONFIG_FILE}.tmp.XXXXXX") || return 1
    {
        printf 'TG_TOKEN=%q\n' "${TG_TOKEN:-}"
        printf 'TG_CHAT_ID=%q\n' "${TG_CHAT_ID:-}"
        printf 'NOTIFY_MODE=%q\n' "${NOTIFY_MODE:-ALL}"
        printf 'RETENTION_DAYS=%q\n' "${RETENTION_DAYS:-14}"
        printf 'S3_BUCKET=%q\n' "${S3_BUCKET:-}"
        printf 'CRON_RULE=%q\n' "${CRON_RULE:-0 3 * * *}"
        printf 'ENCRYPT_PASS=%q\n' "${ENCRYPT_PASS:-}"
        printf 'RETAIN_FIRST_DAY=%q\n' "${RETAIN_FIRST_DAY:-false}"
        printf 'NEZHA_DIR=%q\n' "${NEZHA_DIR:-/opt/nezha}"
    } > "$tmp_file" || { rm -f "$tmp_file"; return 1; }
    chmod 600 "$tmp_file" 2>/dev/null
    mv -f "$tmp_file" "$CONFIG_FILE" || { rm -f "$tmp_file"; return 1; }
    chmod 600 "$CONFIG_FILE" 2>/dev/null
    if [ "$quiet" != "quiet" ]; then
        echo -e "\n\033[32m[OK]\033[0m 配置已保存！"
        sleep 1
    fi
}

# 默认配置初始化
init_config() {
    TG_TOKEN=""; TG_CHAT_ID=""; NOTIFY_MODE="ALL"; RETENTION_DAYS="14"
    S3_BUCKET=""; CRON_RULE="0 3 * * *"; ENCRYPT_PASS=""; RETAIN_FIRST_DAY="false"
    if [ ! -f "$CONFIG_FILE" ]; then
        save_config quiet || return 1
    fi
    # 配置文件由 save_config 以 %q 转义写入, 且权限为 600
    # shellcheck disable=SC1090
    source "$CONFIG_FILE"
    # 兼容旧版本配置文件, 缺项补默认值
    : "${TG_TOKEN:=}" "${TG_CHAT_ID:=}" "${S3_BUCKET:=}" "${ENCRYPT_PASS:=}"
    : "${NOTIFY_MODE:=ALL}" "${RETENTION_DAYS:=14}"
    : "${CRON_RULE:=0 3 * * *}" "${RETAIN_FIRST_DAY:=false}"
    : "${NEZHA_DIR:=/opt/nezha}"
    chmod 600 "$CONFIG_FILE" 2>/dev/null
}

# 互斥锁: 防止手动备份、定时备份、恢复同时运行互相覆盖
acquire_lock() {
    if [ "$LOCK_HELD" = "1" ]; then return 0; fi
    mkdir -p "$(dirname "$LOCK_FILE")" 2>/dev/null
    if command -v flock >/dev/null 2>&1; then
        exec 9>"$LOCK_FILE" || return 1
        if ! flock -n 9; then
            echo -e "\033[31m[错误]\033[0m 已有备份/恢复任务正在运行, 本次已跳过。"
            exec 9>&-
            return 1
        fi
    else
        if ! mkdir "${LOCK_FILE}.d" 2>/dev/null; then
            echo -e "\033[31m[错误]\033[0m 已有备份/恢复任务正在运行, 本次已跳过。"
            return 1
        fi
    fi
    LOCK_HELD=1
    return 0
}

release_lock() {
    if [ "$LOCK_HELD" != "1" ]; then return 0; fi
    if command -v flock >/dev/null 2>&1; then
        flock -u 9 2>/dev/null
        exec 9>&- 2>/dev/null
    else
        rmdir "${LOCK_FILE}.d" 2>/dev/null
    fi
    LOCK_HELD=0
}

cleanup_work_dir() {
    if [ -n "$WORK_DIR" ] && [ -d "$WORK_DIR" ]; then
        rm -rf "$WORK_DIR"
    fi
    WORK_DIR=""
}

escape_html() {
    printf '%s' "$1" | sed 's/&/\&amp;/g; s/</\&lt;/g; s/>/\&gt;/g'
}

# 保留天数必须是 >=1 的整数, 防止填 0 把刚上传的备份删掉
valid_retention_days() {
    [[ "$1" =~ ^[0-9]+$ ]] && [ "$1" -ge 1 ] && [ "$1" -le 3650 ]
}

# ----------------- 核心重试机制 -----------------
# 用法: execute_with_retry <最大重试次数> <重试间隔秒数> <具体命令...>
execute_with_retry() {
    local max_attempts=$1
    local interval=$2
    shift 2
    local attempt=1
    local exit_code=0
    
    while [ $attempt -le $max_attempts ]; do
        "$@"
        exit_code=$?
        if [ $exit_code -eq 0 ]; then
            return 0
        fi
        
        if [ $attempt -ge $max_attempts ]; then
            break
        fi
        # 仅在非 cron 模式下打印重试警告到终端，避免 cron 产生多余邮件/日志
        if [ "${run_mode:-}" != "cron" ]; then
            echo -e "\033[33m[警告]\033[0m 命令执行失败 (退出码: $exit_code)，将在 $interval 秒后进行第 $((attempt + 1))/$max_attempts 次重试..."
        fi
        sleep $interval
        attempt=$((attempt + 1))
    done
    return $exit_code
}

# TG 通知发送函数: 消息做 URL 编码和 HTML 转义, 错误信息带 & 或 < 也不会丢通知
send_tg() {
    local status=$1
    local message=$2

    if [ "$NOTIFY_MODE" == "NONE" ]; then return 0; fi
    if [ "$NOTIFY_MODE" == "FAIL_ONLY" ] && [ "$status" == "SUCCESS" ]; then return 0; fi
    if [ -z "$TG_TOKEN" ] || [ -z "$TG_CHAT_ID" ]; then return 0; fi

    local current_time
    current_time=$(date "+%Y-%m-%d %H:%M:%S")
    local safe_message
    safe_message=$(escape_html "$message")
    local text="🤖 <b>哪吒面板备份通知</b>
⏰ 北京时间: ${current_time}
"

    if [ "$status" == "SUCCESS" ]; then
        local disk_usage mem_usage
        disk_usage=$(df -Ph "$BACKUP_LOCAL_DIR" 2>/dev/null | awk 'NR==2 {print $5}')
        mem_usage=$(free -m 2>/dev/null | awk 'NR==2 && $2>0 {printf "%.2f%%", $3*100/$2}')
        text="${text}✅ <b>状态: 备份成功</b>
📄 ${safe_message}

🖥 <b>服务器状态</b>
💾 磁盘占用: ${disk_usage:-未知}
🧠 内存占用: ${mem_usage:-未知}"
    else
        text="${text}❌ <b>状态: 备份失败</b>
⚠️ 原因: ${safe_message}"
    fi

    # Token 通过 curl 配置从 stdin 传入, 不出现在进程列表里; 设超时防止卡住定时任务
    printf 'url = "https://api.telegram.org/bot%s/sendMessage"\n' "$TG_TOKEN" | \
        curl -s --max-time 15 -K - \
            --data-urlencode "chat_id=${TG_CHAT_ID}" \
            --data-urlencode "parse_mode=HTML" \
            --data-urlencode "text=${text}" > /dev/null 2>&1
    return 0
}


# 数据库快照与完整性检查: 优先 sqlite3 命令, 没有时自动用 python3 自带的 sqlite3 模块
# 这样最小化安装的服务器不用额外装包也能备份
db_snapshot() {
    local src="$1" dst="$2"
    if command -v sqlite3 >/dev/null 2>&1 && sqlite3 --version >/dev/null 2>&1; then
        sqlite3 "$src" ".backup '${dst}'"
        return $?
    fi
    if command -v python3 >/dev/null 2>&1; then
        python3 - "$src" "$dst" <<'PYEOF'
import sqlite3, sys
src = sqlite3.connect("file:%s?mode=ro" % sys.argv[1], uri=True)
dst = sqlite3.connect(sys.argv[2])
with dst:
    src.backup(dst)
dst.close(); src.close()
PYEOF
        return $?
    fi
    return 127
}

db_integrity_ok() {
    local db_file="$1"
    if command -v sqlite3 >/dev/null 2>&1 && sqlite3 --version >/dev/null 2>&1; then
        [ "$(sqlite3 "$db_file" "PRAGMA integrity_check;" 2>&1)" = "ok" ]
        return $?
    fi
    if command -v python3 >/dev/null 2>&1; then
        python3 - "$db_file" <<'PYEOF'
import sqlite3, sys
con = sqlite3.connect("file:%s?mode=ro" % sys.argv[1], uri=True)
rows = [r[0] for r in con.execute("PRAGMA integrity_check")]
con.close()
sys.exit(0 if rows == ["ok"] else 1)
PYEOF
        return $?
    fi
    return 127
}

# 解密备份文件: 先按新迭代次数尝试, 失败再按旧版默认迭代次数尝试 (兼容旧备份)
decrypt_archive() {
    local in_file="$1" out_file="$2" pass="$3"
    if openssl enc -d -aes-256-cbc -pbkdf2 -iter "$OPENSSL_ITER" -salt \
            -pass fd:3 -in "$in_file" -out "$out_file" 3<<<"$pass" 2>/dev/null; then
        return 0
    fi
    rm -f "$out_file"
    openssl enc -d -aes-256-cbc -pbkdf2 -salt \
        -pass fd:3 -in "$in_file" -out "$out_file" 3<<<"$pass" 2>/dev/null
}

# 验证 tar.gz 备份包: 能列出内容、包含脚本配置、数据库快照完整性为 ok
# 参数: <tar.gz文件> <数据库在包内的相对路径, 无数据库时留空> <配置在包内的相对路径>
verify_archive() {
    local archive="$1" db_rel="$2" config_rel="$3"
    local entries_file="${WORK_DIR}/entries.txt"
    tar -tzf "$archive" > "$entries_file" 2>/dev/null || return 1
    if [ -n "$config_rel" ]; then
        grep -qx "$config_rel" "$entries_file" || return 1
    fi
    if [ -n "$db_rel" ]; then
        grep -qx "$db_rel" "$entries_file" || return 1
        tar -xzf "$archive" -O "$db_rel" > "${WORK_DIR}/verify.db" 2>/dev/null || return 1
        db_integrity_ok "${WORK_DIR}/verify.db" || return 1
    fi
    return 0
}

# 清理旧备份: 只删本脚本生成的 nezha_backup_* 文件, 结果如实返回
# GFS 开启时保留每个月第一份成功备份 (不依赖 1 号当天开机)
cleanup_old_backups() {
    local remote="nezha_s3:${S3_BUCKET}/nezha_backups/"
    local file_list
    if ! file_list=$(execute_with_retry 3 10 rclone lsf "$remote" --files-only --s3-no-check-bucket 2>/dev/null); then
        return 1
    fi

    local today_epoch
    today_epoch=$(date -d "$(date +%F)" +%s 2>/dev/null)
    if [ -z "$today_epoch" ]; then
        # 系统 date 不支持 -d 时的兜底: 仍只匹配本脚本的文件名
        local -a delete_args=(--include 'nezha_backup_*.tar.gz' --include 'nezha_backup_*.tar.gz.enc'
            --min-age "${RETENTION_DAYS}d" --s3-no-check-bucket)
        if [ "$RETAIN_FIRST_DAY" = "true" ]; then
            delete_args+=(--exclude '*_*-01_*.*')
        fi
        execute_with_retry 3 10 rclone delete "$remote" "${delete_args[@]}" > /dev/null 2>&1
        return $?
    fi

    local -a files=()
    local f
    while IFS= read -r f; do
        [ -n "$f" ] && files+=("$f")
    done <<EOF
$(printf '%s\n' "$file_list" | sort)
EOF

    # 第一遍: 找出每个月第一份备份
    local -A monthly_keep=()
    local re='^nezha_backup_([0-9]{4})-([0-9]{2})-([0-9]{2})_([0-9]{4})([0-9]{2})?\.tar\.gz(\.enc)?$'
    if [ "$RETAIN_FIRST_DAY" = "true" ]; then
        for f in "${files[@]}"; do
            if [[ "$f" =~ $re ]]; then
                local month_key="${BASH_REMATCH[1]}-${BASH_REMATCH[2]}"
                if [ -z "${monthly_keep[$month_key]:-}" ]; then
                    monthly_keep["$month_key"]="$f"
                fi
            fi
        done
    fi

    # 第二遍: 删除超过保留天数且不是月度保留份的文件
    local fail_count=0
    for f in "${files[@]}"; do
        if [[ ! "$f" =~ $re ]]; then
            continue
        fi
        local file_date="${BASH_REMATCH[1]}-${BASH_REMATCH[2]}-${BASH_REMATCH[3]}"
        local month_key="${BASH_REMATCH[1]}-${BASH_REMATCH[2]}"
        if [ "$RETAIN_FIRST_DAY" = "true" ] && [ "${monthly_keep[$month_key]:-}" = "$f" ]; then
            continue
        fi
        local file_epoch
        file_epoch=$(date -d "$file_date" +%s 2>/dev/null)
        [ -z "$file_epoch" ] && continue
        local age_days=$(( (today_epoch - file_epoch) / 86400 ))
        if [ "$age_days" -gt "$RETENTION_DAYS" ]; then
            if ! execute_with_retry 3 5 rclone deletefile "${remote}${f}" --s3-no-check-bucket > /dev/null 2>&1; then
                fail_count=$((fail_count + 1))
            fi
        fi
    done
    [ "$fail_count" -eq 0 ]
}

# 核心备份逻辑 (Cron 调用的部分)
_run_backup_impl() {
    local run_mode="$1"
    init_config || return 1

    if [ -z "$S3_BUCKET" ]; then
        send_tg "FAIL" "未配置 S3 存储桶名称，请进入控制面板配置。"
        [ "$run_mode" != "cron" ] && echo -e "\033[31m[错误]\033[0m 未配置 S3 存储桶名称。"
        return 1
    fi
    if ! valid_retention_days "$RETENTION_DAYS"; then
        send_tg "FAIL" "保留天数配置无效 (${RETENTION_DAYS})，应为 1 到 3650 的整数，已终止备份以防误删。"
        [ "$run_mode" != "cron" ] && echo -e "\033[31m[错误]\033[0m 保留天数配置无效: ${RETENTION_DAYS}"
        return 1
    fi
    if [ ! -d "$NEZHA_DIR" ]; then
        send_tg "FAIL" "哪吒目录不存在: ${NEZHA_DIR}，已终止备份。"
        [ "$run_mode" != "cron" ] && echo -e "\033[31m[错误]\033[0m 哪吒目录不存在: ${NEZHA_DIR}"
        return 1
    fi
    if ! command -v rclone >/dev/null 2>&1; then
        send_tg "FAIL" "未安装 rclone，无法上传备份。"
        [ "$run_mode" != "cron" ] && echo -e "\033[31m[错误]\033[0m 未安装 rclone。"
        return 1
    fi

    # Cron 定时后台运行: 极致静默低优先级模式
    if [ "$run_mode" = "cron" ]; then
        renice -n 19 -p $$ >/dev/null 2>&1
        if command -v ionice >/dev/null 2>&1; then
            ionice -c 2 -n 7 -p $$ >/dev/null 2>&1
        fi
    fi

    mkdir -p "$BACKUP_LOCAL_DIR" 2>/dev/null
    WORK_DIR=$(mktemp -d "${BACKUP_LOCAL_DIR}/.nezha_backup_tmp.XXXXXX") || return 1
    chmod 700 "$WORK_DIR" 2>/dev/null

    local db_path="${NEZHA_DIR}/dashboard/data/sqlite.db"
    local db_rel="${NEZHA_DIR#/}/dashboard/data/sqlite.db"
    local config_rel="${CONFIG_FILE#/}"
    local has_db=0
    [ -f "$db_path" ] && has_db=1

    # --- 预检: 磁盘空间 (按备份文件实际落盘的目录计算) ---
    [ "$run_mode" != "cron" ] && echo "正在进行磁盘空间预检..."
    local nezha_size_kb avail_kb db_size_kb=0
    nezha_size_kb=$(du -sk "$NEZHA_DIR" 2>/dev/null | awk '{print $1}')
    avail_kb=$(df -Pk "$BACKUP_LOCAL_DIR" 2>/dev/null | awk 'NR==2 {print $4}')
    if [ "$has_db" = "1" ]; then
        db_size_kb=$(du -sk "$db_path" 2>/dev/null | awk '{print $1}')
    fi
    if [ -n "$avail_kb" ] && [ -n "$nezha_size_kb" ]; then
        local req_kb=$((nezha_size_kb + ${db_size_kb:-0} + 102400))
        if [ "$avail_kb" -lt "$req_kb" ]; then
            send_tg "FAIL" "服务器磁盘空间严重不足！打包需要约 $((req_kb/1024))MB，当前仅剩 $((avail_kb/1024))MB。为防止宕机，已终止备份。"
            [ "$run_mode" != "cron" ] && echo -e "\033[31m[错误]\033[0m 磁盘可用空间不足以完成打包！"
            return 1
        fi
    fi

    # --- 数据库一致性快照: 用 SQLite 在线备份, 不直接复制运行中的库文件 ---
    if [ "$has_db" = "1" ]; then
        [ "$run_mode" != "cron" ] && echo "正在生成数据库一致性快照并校验..."
        db_snapshot "$db_path" "${WORK_DIR}/sqlite.db" 2>"${WORK_DIR}/sqlite.log"
        local snapshot_rc=$?
        if [ "$snapshot_rc" -eq 127 ]; then
            send_tg "FAIL" "服务器上既没有 sqlite3 命令也没有 python3，无法生成数据库一致性快照，已终止备份。请安装其中任意一个。"
            [ "$run_mode" != "cron" ] && echo -e "\033[31m[错误]\033[0m 没有 sqlite3 也没有 python3，无法生成一致性快照。"
            return 1
        fi
        if [ "$snapshot_rc" -ne 0 ]; then
            send_tg "FAIL" "数据库快照生成失败，已终止备份。诊断信息: $(tail -n 1 "${WORK_DIR}/sqlite.log" 2>/dev/null)"
            [ "$run_mode" != "cron" ] && echo -e "\033[31m[错误]\033[0m 数据库快照生成失败。"
            return 1
        fi
        if ! db_integrity_ok "${WORK_DIR}/sqlite.db"; then
            send_tg "FAIL" "数据库完整性预检失败！数据可能已损坏，已终止备份以防覆盖云端正常存档。"
            [ "$run_mode" != "cron" ] && echo -e "\033[31m[错误]\033[0m 数据库完整性校验未通过。"
            return 1
        fi
    fi

    # --- 打包: 排除运行中的库文件/WAL, 放入一致性快照; pipefail 防止 tar 失败被吞 ---
    local date_str
    date_str=$(date +%Y-%m-%d_%H%M%S)
    local backup_file
    local -a tar_args=(
        --exclude="$db_rel"
        --exclude="${db_rel}-wal"
        --exclude="${db_rel}-shm"
        --exclude="${db_rel}-journal"
        -C / "${NEZHA_DIR#/}" "$config_rel"
    )
    if [ "$has_db" = "1" ]; then
        tar_args+=(-C "$WORK_DIR" --transform "s|^sqlite\\.db$|${db_rel}|" sqlite.db)
    fi

    if [ -n "$ENCRYPT_PASS" ]; then
        backup_file="${BACKUP_LOCAL_DIR}/nezha_backup_${date_str}.tar.gz.enc"
        [ "$run_mode" != "cron" ] && echo "开始打包并加密 ${NEZHA_DIR} 目录与脚本配置..."
        # 分别拿到 tar 和 openssl 的退出码: tar=1 是"文件边读边变"的警告 (面板运行中很常见),
        # 后面还有完整性验证兜底, 不算失败; tar>=2 或 openssl 失败才是真失败
        ( tar -czf - "${tar_args[@]}" 2>"${WORK_DIR}/tar.log" | \
              openssl enc -aes-256-cbc -pbkdf2 -iter "$OPENSSL_ITER" -salt \
                  -pass fd:3 3<<<"$ENCRYPT_PASS" > "$backup_file"
          printf '%s %s\n' "${PIPESTATUS[0]}" "${PIPESTATUS[1]}" > "${WORK_DIR}/pack_rc" )
        local tar_rc=2 ssl_rc=1
        read -r tar_rc ssl_rc < "${WORK_DIR}/pack_rc" 2>/dev/null
        if [ "$ssl_rc" -ne 0 ] || [ "$tar_rc" -ge 2 ]; then
            local diag
            diag=$(tail -n 3 "${WORK_DIR}/tar.log" 2>/dev/null)
            send_tg "FAIL" "打包并加密失败 (tar=${tar_rc}, openssl=${ssl_rc})，已终止备份。诊断信息: ${diag}"
            if [ "$run_mode" != "cron" ]; then
                echo -e "\033[31m[错误]\033[0m 打包并加密失败 (tar=${tar_rc}, openssl=${ssl_rc})。"
                [ -n "$diag" ] && echo "$diag"
            fi
            rm -f "$backup_file"
            return 1
        fi
        if [ "$tar_rc" -eq 1 ] && [ "$run_mode" != "cron" ]; then
            echo -e "\033[33m[提示]\033[0m 打包时有文件正在变化 (面板运行中属正常)，将以完整性验证结果为准。"
        fi
    else
        backup_file="${BACKUP_LOCAL_DIR}/nezha_backup_${date_str}.tar.gz"
        [ "$run_mode" != "cron" ] && echo "开始打包 ${NEZHA_DIR} 目录与脚本配置..."
        tar -czf "$backup_file" "${tar_args[@]}" 2>"${WORK_DIR}/tar.log"
        local tar_rc=$?
        if [ "$tar_rc" -ge 2 ]; then
            local diag
            diag=$(tail -n 3 "${WORK_DIR}/tar.log" 2>/dev/null)
            send_tg "FAIL" "打包目录失败 (tar=${tar_rc})，已终止备份。诊断信息: ${diag}"
            if [ "$run_mode" != "cron" ]; then
                echo -e "\033[31m[错误]\033[0m 打包目录失败 (tar=${tar_rc})。"
                [ -n "$diag" ] && echo "$diag"
            fi
            rm -f "$backup_file"
            return 1
        fi
        if [ "$tar_rc" -eq 1 ] && [ "$run_mode" != "cron" ]; then
            echo -e "\033[33m[提示]\033[0m 打包时有文件正在变化 (面板运行中属正常)，将以完整性验证结果为准。"
        fi
    fi
    chmod 600 "$backup_file" 2>/dev/null

    # --- 上传前验证成品: 解密、列包、校验包内数据库 ---
    [ "$run_mode" != "cron" ] && echo "正在验证备份文件完整性..."
    local verify_target="$backup_file"
    if [ -n "$ENCRYPT_PASS" ]; then
        verify_target="${WORK_DIR}/verify.tar.gz"
        if ! decrypt_archive "$backup_file" "$verify_target" "$ENCRYPT_PASS"; then
            send_tg "FAIL" "备份文件生成后解密验证失败，已终止上传，云端旧备份未受影响。"
            [ "$run_mode" != "cron" ] && echo -e "\033[31m[错误]\033[0m 备份文件解密验证失败。"
            rm -f "$backup_file"
            return 1
        fi
    fi
    local verify_db_rel=""
    [ "$has_db" = "1" ] && verify_db_rel="$db_rel"
    if ! verify_archive "$verify_target" "$verify_db_rel" "$config_rel"; then
        send_tg "FAIL" "备份文件完整性验证失败，已终止上传，云端旧备份未受影响。"
        [ "$run_mode" != "cron" ] && echo -e "\033[31m[错误]\033[0m 备份文件完整性验证失败。"
        rm -f "$backup_file"
        return 1
    fi

    local file_size
    file_size=$(du -sh "$backup_file" | awk '{print $1}')

    # --- 上传到 S3 并核对云端文件大小 ---
    [ "$run_mode" != "cron" ] && echo "开始上传至 S3 (启用重试机制)..."
    local -a rclone_opts=(--transfers 1 --buffer-size 0 --use-mmap --s3-no-check-bucket)
    if [ "$run_mode" != "cron" ] && [ -t 0 ]; then
        rclone_opts+=(-P)
    fi
    if ! execute_with_retry 3 10 rclone copy "$backup_file" "nezha_s3:${S3_BUCKET}/nezha_backups/" "${rclone_opts[@]}"; then
        send_tg "FAIL" "经过 3 次重试，上传到 S3 依然失败。本地备份文件保留在 ${backup_file}，请检查 Rclone 配置和网络。"
        [ "$run_mode" != "cron" ] && echo -e "\033[31m[错误]\033[0m 上传失败，本地文件保留在 ${backup_file}"
        return 1
    fi
    local local_size remote_size
    local_size=$(stat -c %s "$backup_file" 2>/dev/null || wc -c < "$backup_file")
    remote_size=$(rclone lsl "nezha_s3:${S3_BUCKET}/nezha_backups/$(basename "$backup_file")" \
        --s3-no-check-bucket 2>/dev/null | awk 'NR==1 {print $1}')
    if [ -z "$remote_size" ] || [ "$remote_size" != "$local_size" ]; then
        send_tg "FAIL" "上传后核对失败：本地 ${local_size} 字节，云端 ${remote_size:-未知} 字节。本地文件保留在 ${backup_file}，旧备份未清理。"
        [ "$run_mode" != "cron" ] && echo -e "\033[31m[错误]\033[0m 上传后大小核对失败，旧备份未清理。"
        return 1
    fi

    # --- 清理旧备份: 新备份验证通过后才清理, 结果如实汇报 ---
    [ "$run_mode" != "cron" ] && echo "清理 ${RETENTION_DAYS} 天前的旧备份..."
    local cleanup_ok=1
    if ! cleanup_old_backups; then
        cleanup_ok=0
    fi

    rm -f "$backup_file"
    if [ "$cleanup_ok" != "1" ]; then
        send_tg "FAIL" "新备份已成功上传并验证，但清理旧备份时有文件删除失败，请检查 S3 删除权限。"
        [ "$run_mode" != "cron" ] && echo -e "\033[33m[警告]\033[0m 备份成功，但旧备份清理有失败项。"
        return 1
    fi

    local notify_msg="数据与脚本配置已成功打包、验证并上传！
📦 文件大小: ${file_size}
🧹 已清理 ${RETENTION_DAYS} 天前的旧文件。"
    [ "$RETAIN_FIRST_DAY" = "true" ] && notify_msg="${notify_msg}
🛡️ 已保留每月第一份长效备份。"
    [ -n "$ENCRYPT_PASS" ] && notify_msg="${notify_msg}
🔒 数据已进行 AES-256 强加密。"
    send_tg "SUCCESS" "$notify_msg"

    if [ "$run_mode" != "cron" ] && [ -t 0 ]; then
        echo -e "\n\033[32m[OK]\033[0m 备份流程执行完毕！"
        read -n 1 -s -r -p "按任意键返回主菜单..."
    fi
    return 0
}

run_backup() {
    acquire_lock || return 1
    trap 'cleanup_work_dir; release_lock' EXIT
    _run_backup_impl "$1"
    local rc=$?
    cleanup_work_dir
    trap - EXIT
    release_lock
    return $rc
}

# ----------------- UI 交互部分 -----------------

setup_s3() {
    clear
    echo "=========================================="
    echo "          配置 S3 存储桶 (Rclone)         "
    echo "=========================================="

    if ! command -v rclone &> /dev/null; then
        echo "检测到未安装 Rclone，正在自动安装..."
        curl -s https://rclone.org/install.sh | sudo bash
        if ! command -v rclone &> /dev/null; then
            echo -e "\033[31m[错误]\033[0m Rclone 安装失败，请手动安装后重试。"
            sleep 2
            return 1
        fi
    fi

    echo ""
    local s3_endpoint s3_region s3_ak s3_sk input_bucket
    read -r -p "请输入 Endpoint (例如: https://ny-1s.enzonix.com): " s3_endpoint
    read -r -p "请输入 地区 (例如 us-east-1，直接回车默认为 us-east-1): " s3_region
    s3_region=${s3_region:-us-east-1}
    read -r -s -p "请输入 访问密钥 Id (输入不回显): " s3_ak; echo ""
    read -r -s -p "请输入 安全访问密钥 (输入不回显): " s3_sk; echo ""
    read -r -p "请输入 存储桶 (Bucket) 名称: " input_bucket

    if [ -z "$s3_endpoint" ] || [ -z "$s3_ak" ] || [ -z "$s3_sk" ] || [ -z "$input_bucket" ]; then
        echo -e "\033[31m[错误]\033[0m Endpoint、密钥和存储桶都不能为空，未做任何修改。"
        sleep 2
        return 1
    fi
    case "$s3_endpoint" in
        https://*) ;;
        http://*)
            echo -e "\033[33m[警告]\033[0m Endpoint 是 http 明文连接，密钥和数据可能被窃听，建议改用 https。"
            ;;
        *)
            echo -e "\033[31m[错误]\033[0m Endpoint 必须以 https:// 或 http:// 开头，未做任何修改。"
            sleep 2
            return 1
            ;;
    esac
    if [[ "$input_bucket" =~ [[:space:]/] ]] || [[ "$s3_endpoint" =~ [[:space:]] ]]; then
        echo -e "\033[31m[错误]\033[0m 存储桶名称或 Endpoint 含有空格/斜杠等非法字符，未做任何修改。"
        sleep 2
        return 1
    fi
    S3_BUCKET="$input_bucket"

    # 只替换 [nezha_s3] 这一节, 保留用户原有的其他 rclone 配置
    local rclone_dir="$RCLONE_DIR"
    local rclone_conf="${rclone_dir}/rclone.conf"
    mkdir -p "$rclone_dir" || return 1
    chmod 700 "$rclone_dir" 2>/dev/null
    local tmp_conf
    tmp_conf=$(mktemp "${rclone_conf}.tmp.XXXXXX") || return 1
    if [ -f "$rclone_conf" ]; then
        awk '
            /^\[nezha_s3\][[:space:]]*$/ { skip=1; next }
            /^\[.*\][[:space:]]*$/ { skip=0 }
            !skip { print }
        ' "$rclone_conf" > "$tmp_conf"
    fi
    {
        echo "[nezha_s3]"
        echo "type = s3"
        echo "provider = Other"
        echo "env_auth = false"
        echo "access_key_id = ${s3_ak}"
        echo "secret_access_key = ${s3_sk}"
        echo "endpoint = ${s3_endpoint}"
        echo "region = ${s3_region}"
        echo "force_path_style = true"
        echo "no_check_bucket = true"
    } >> "$tmp_conf"
    chmod 600 "$tmp_conf" 2>/dev/null
    mv -f "$tmp_conf" "$rclone_conf" || { rm -f "$tmp_conf"; return 1; }
    chmod 600 "$rclone_conf" 2>/dev/null

    save_config
    echo -e "\n\033[32m[OK]\033[0m Rclone 和 S3 配置已生成！名称为 [nezha_s3] (原有其他配置已保留)"
    sleep 2
    quick_check_s3
}

# 快速检测 S3 连接状态 (无 UI，用于主菜单显示)
quick_check_s3() {
    if [ -z "$S3_BUCKET" ]; then
        S3_CONN_STATUS="\033[31m[未配置]\033[0m"
    else
        # 检测连接也使用重试，避免偶尔的网络抖动造成误判
        if execute_with_retry 2 3 rclone lsf "nezha_s3:${S3_BUCKET}" --s3-no-check-bucket --contimeout 5s --timeout 10s --retries 1 > /dev/null 2>&1; then
            S3_CONN_STATUS="\033[32m[✅ 正常]\033[0m"
        else
            S3_CONN_STATUS="\033[31m[❌ 异常]\033[0m"
        fi
    fi
}

# 交互式管理 S3 中的备份
manage_backups() {
    if [ -z "$S3_BUCKET" ]; then
        clear
        echo "=========================================="
        echo "        可视化 S3 备份管理中心            "
        echo "=========================================="
        echo -e "\033[31m[错误]\033[0m 尚未配置 S3 存储桶名称，请先配置！"
        echo ""
        read -n 1 -s -r -p "按任意键返回主菜单..."
        return
    fi

    while true; do
        clear
        echo "=========================================="
        echo "        可视化 S3 备份管理中心            "
        echo "=========================================="
        echo -e "正在获取云端备份数据，请稍候...\n"
        
        # 将文件列表抓取到 Bash 数组中，按时间倒序
        mapfile -t FILES < <(rclone lsf "nezha_s3:${S3_BUCKET}/nezha_backups/" --files-only --s3-no-check-bucket 2>/dev/null | grep -E '\.tar\.gz$|\.enc$' | sort -r)
        
        if [ ${#FILES[@]} -eq 0 ]; then
            echo -e "\033[33m[提示]\033[0m 当前存储桶中还没有任何备份文件。"
            echo ""
            read -n 1 -s -r -p "按任意键返回主菜单..."
            break
        fi
        
        # 打印带序号的列表
        for i in "${!FILES[@]}"; do
            echo -e " [\033[36m$i\033[0m] ${FILES[$i]}"
        done
        
        echo -e "\n------------------------------------------"
        echo "操作说明："
        echo " - 输入数字 (如 0)     可 🗑️ 永久删除对应备份"
        echo " - 输入 r+数字 (如 r0) 可 🚑 定点恢复对应备份"
        echo " - 直接回车 或 输入 q  可退出管理中心返回主菜单"
        echo "------------------------------------------"
        read -p "请输入操作指令: " action
        
        if [ -z "$action" ] || [ "$action" == "q" ] || [ "$action" == "Q" ]; then
            break
        elif [[ "$action" =~ ^r([0-9]+)$ ]]; then
            local idx="${BASH_REMATCH[1]}"
            if [ -n "${FILES[$idx]}" ]; then
                restore_backup "${FILES[$idx]}"
                break
            else
                echo -e "\033[31m[错误]\033[0m 无效的序号！" && sleep 1
            fi
        elif [[ "$action" =~ ^[0-9]+$ ]]; then
            local idx="$action"
            if [ -n "${FILES[$idx]}" ]; then
                read -p "⚠️ 确定要永久删除 ${FILES[$idx]} 吗？[y/N]: " del_confirm
                if [[ "$del_confirm" =~ ^[Yy]$ ]]; then
                    echo "正在向 S3 发送删除请求..."
                    execute_with_retry 3 5 rclone deletefile "nezha_s3:${S3_BUCKET}/nezha_backups/${FILES[$idx]}" --s3-no-check-bucket
                    if [ $? -eq 0 ]; then
                        echo -e "\033[32m[成功]\033[0m 备份文件已删除！"
                    else
                        echo -e "\033[31m[错误]\033[0m 删除失败，请重试。"
                    fi
                    sleep 1
                fi
            else
                echo -e "\033[31m[错误]\033[0m 无效的序号！" && sleep 1
            fi
        else
            echo -e "\033[31m[错误]\033[0m 未知指令，请重新输入！" && sleep 1
        fi
    done
    quick_check_s3
}

setup_tg() {
    clear
    echo "=========================================="
    echo "          配置 Telegram Bot 通知          "
    echo "=========================================="
    read -r -s -p "请输入 TG Bot Token (输入不回显, 留空不修改): " input_token; echo ""
    read -r -p "请输入 接收通知的 Chat ID (留空不修改): " input_chat_id
    
    [ -n "$input_token" ] && TG_TOKEN="$input_token"
    [ -n "$input_chat_id" ] && TG_CHAT_ID="$input_chat_id"
    
    echo "选择通知模式:"
    echo "1. 全部通知 (成功和失败都发)"
    echo "2. 仅失败时通知 (适合不希望被打扰)"
    echo "3. 关闭通知"
    read -p "请选择 [1-3]: " mode_choice
    
    case $mode_choice in
        1) NOTIFY_MODE="ALL" ;;
        2) NOTIFY_MODE="FAIL_ONLY" ;;
        3) NOTIFY_MODE="NONE" ;;
        *) echo "输入无效，保持原有配置" ;;
    esac
    save_config
}

setup_retention() {
    clear
    echo "=========================================="
    echo "          配置历史备份保留天数            "
    echo "=========================================="
    echo "当前保留天数: ${RETENTION_DAYS} 天"
    read -p "请输入你想保留的天数 (纯数字，例如 14): " input_days
    
    if valid_retention_days "$input_days"; then
        RETENTION_DAYS="$input_days"
    else
        echo -e "\033[31m[错误]\033[0m 请输入 1 到 3650 之间的整数天数！(填 0 会把刚上传的备份也删掉)"
        sleep 2
        return
    fi

    echo ""
    echo "【长效白名单策略 (GFS)】"
    echo "开启后，系统将永久保留每月 1 号的备份文件，不受 ${RETENTION_DAYS} 天规则限制。"
    echo -e "当前状态: $( [ "$RETAIN_FIRST_DAY" == "true" ] && echo -e "\033[32m已开启\033[0m" || echo -e "\033[31m未开启\033[0m" )"
    read -p "是否开启长效保留策略？[y/N]: " confirm_gfs
    if [[ "$confirm_gfs" =~ ^[Yy]$ ]]; then
        RETAIN_FIRST_DAY="true"
    else
        RETAIN_FIRST_DAY="false"
    fi
    
    save_config
}

setup_cron() {
    clear
    echo "=========================================="
    echo "             配置自动备份定时任务             "
    echo "=========================================="
    
    echo "正在确保系统时区为北京时间以保障定时执行精准..."
    if command -v timedatectl >/dev/null 2>&1; then
        timedatectl set-timezone Asia/Shanghai 2>/dev/null
    else
        ln -sf /usr/share/zoneinfo/Asia/Shanghai /etc/localtime 2>/dev/null
    fi
    echo -e "当前服务器系统时间: \033[36m$(date "+%Y-%m-%d %H:%M:%S")\033[0m"
    echo "------------------------------------------"
    echo -e "当前定时规则: \033[33m${CRON_RULE}\033[0m"
    echo "------------------------------------------"
    echo " 1. 每天凌晨 3:00 (0 3 * * *) [基于北京时间]"
    echo " 2. 每 12 小时一次 (0 */12 * * *)"
    echo " 3. 每周日凌晨 3:00 (0 3 * * 0) [基于北京时间]"
    echo " 4. 自定义 Cron 表达式"
    echo " 5. 🛑 关闭/删除定时任务"
    read -p "请选择 [1-5]: " cron_choice
    
    SCRIPT_PATH=$(readlink -f "$0")
    CRON_CMD="$SCRIPT_PATH cron > /dev/null 2>&1"
    
    if [ "$cron_choice" == "5" ]; then
        crontab -l 2>/dev/null | grep -v "$SCRIPT_PATH" | crontab -
        echo -e "\033[32m[OK]\033[0m 定时任务已关闭！"
        sleep 2
        return
    fi
    
    case $cron_choice in
        1) CRON_RULE="0 3 * * *" ;;
        2) CRON_RULE="0 */12 * * *" ;;
        3) CRON_RULE="0 3 * * 0" ;;
        4) 
            read -p "请输入自定义 Cron 表达式 (例如 30 4 * * *): " input_cron
            CRON_RULE="$input_cron"
            ;;
        *) echo "输入无效，保持原有配置" && sleep 1 && return ;;
    esac
    
    save_config
    (crontab -l 2>/dev/null | grep -v "$SCRIPT_PATH"; echo "$CRON_RULE $CRON_CMD") | crontab -
    echo -e "\033[32m[OK]\033[0m 定时任务已更新为: ${CRON_RULE}"
    sleep 2
}

setup_encryption() {
    clear
    echo "=========================================="
    echo "         🔒 配置备份文件加密              "
    echo "=========================================="
    echo -e "启用加密后，您的数据在 S3 中将以密文形式存放，极大地提升安全性。"
    echo -e "当前状态: $( [ -n "$ENCRYPT_PASS" ] && echo -e "\033[32m已开启\033[0m" || echo -e "\033[31m未开启\033[0m" )\n"

    local input_pass confirm_pass
    read -r -s -p "请输入备份加密密码 (输入不回显, 留空则关闭加密): " input_pass; echo ""

    if [ -z "$input_pass" ]; then
        if [ -n "$ENCRYPT_PASS" ]; then
            local confirm_disable
            read -r -p "⚠️ 确定要关闭加密吗？之后上传的备份将是明文，包含面板全部密钥。[y/N]: " confirm_disable
            if [[ ! "$confirm_disable" =~ ^[Yy]$ ]]; then
                echo "已取消，加密保持开启。"
                sleep 2
                return 0
            fi
        fi
        ENCRYPT_PASS=""
        save_config
        echo -e "\033[33m[OK]\033[0m 备份加密已关闭。"
        sleep 2
        return 0
    fi

    if [ ${#input_pass} -lt 8 ]; then
        echo -e "\033[31m[错误]\033[0m 密码至少 8 位，未做任何修改。建议 12 位以上并存入密码管理器。"
        sleep 2
        return 1
    fi
    read -r -s -p "请再次输入密码确认: " confirm_pass; echo ""
    if [ "$input_pass" != "$confirm_pass" ]; then
        echo -e "\033[31m[错误]\033[0m 两次输入不一致，未做任何修改。"
        sleep 2
        return 1
    fi

    ENCRYPT_PASS="$input_pass"
    save_config
    echo -e "\033[32m[OK]\033[0m 备份加密已开启！请务必牢记您的密码，忘记后备份无法恢复。"
    echo -e "提示: 修改密码只影响之后的新备份，旧备份仍需旧密码恢复。"
    sleep 2
}

uninstall_script() {
    clear
    echo "=========================================="
    echo "          🗑️ 一键卸载备份脚本             "
    echo "=========================================="
    echo -e "\033[31m⚠️ 警告：此操作将删除备份脚本的配置文件、定时任务以及脚本本身！\033[0m"
    echo "说明：S3 云端备份文件和哪吒面板本身的数据不会受影响，请放心。"
    echo ""
    read -p "确定要彻底卸载本脚本吗？[y/N]: " confirm_uninstall
    
    if [[ "$confirm_uninstall" =~ ^[Yy]$ ]]; then
        echo -e "\n1. 正在移除定时任务..."
        SCRIPT_PATH=$(readlink -f "$0")
        crontab -l 2>/dev/null | grep -v "$SCRIPT_PATH" | crontab -
        
        echo "2. 正在删除本地配置文件..."
        rm -f "$CONFIG_FILE"
        
        echo "3. 正在清理本地可能残留的临时打包文件..."
        rm -f "${BACKUP_LOCAL_DIR}"/nezha_backup_*.tar.gz*
        rm -rf "${BACKUP_LOCAL_DIR}"/.nezha_backup_tmp.* "${BACKUP_LOCAL_DIR}"/.nezha_restore_tmp.*
        
        echo "4. Rclone 配置处理提示..."
        echo "   (为避免误删您的其他网盘配置，请后续需要时输入 rclone config 手动删除 nezha_s3 节点)"
        
        echo "5. 正在执行自我销毁..."
        rm -f "$SCRIPT_PATH"
        
        echo -e "\n\033[32m[成功]\033[0m 脚本及相关配置已彻底卸载！感谢您的使用，再见 👋"
        exit 0
    else
        echo -e "\n已取消卸载操作。"
        sleep 2
    fi
}

update_script() {
    clear
    echo "=========================================="
    echo "             检查脚本更新版本             "
    echo "=========================================="
    
    SCRIPT_PATH=$(readlink -f "$0")
    TMP_FILE="/tmp/nezha_backup_update.sh"

    echo -e "正在从 GitHub 获取最新版本信息..."
    curl -L -s "${UPDATE_URL}?t=$(date +%s)" -o "$TMP_FILE"

    if [ $? -eq 0 ] && grep -q "^CURRENT_VERSION=" "$TMP_FILE"; then
        NEW_VERSION=$(grep "^CURRENT_VERSION=" "$TMP_FILE" | cut -d'"' -f2 | head -n 1)
        
        echo -e "\n当前版本: \033[33mv${CURRENT_VERSION}\033[0m"
        echo -e "最新版本: \033[32mv${NEW_VERSION}\033[0m"
        
        if [ "$CURRENT_VERSION" == "$NEW_VERSION" ]; then
            echo -e "\n当前已是最新版本，无需更新！"
            rm -f "$TMP_FILE"
            read -n 1 -s -r -p "按任意键返回主菜单..."
            return
        fi

        echo ""
        read -p "发现新版本，是否立即覆盖更新？[Y/n]: " confirm_update
        case "$confirm_update" in
            [yY][eE][sS]|[yY]|"")
                cat "$TMP_FILE" > "$SCRIPT_PATH"
                chmod +x "$SCRIPT_PATH"
                rm -f "$TMP_FILE"
                echo -e "\n\033[32m[OK]\033[0m 脚本更新成功！"
                echo -e "请按任意键重启面板..."
                read -n 1 -s -r
                exec "$SCRIPT_PATH"
                ;;
            *)
                echo -e "\n已取消更新。"
                rm -f "$TMP_FILE"
                sleep 2
                ;;
        esac
    else
        echo -e "\n\033[31m[错误]\033[0m 下载失败或文件不完整，无法获取版本信息。"
        rm -f "$TMP_FILE"
        sleep 3
    fi
}

# ----------------- 部署方式识别 (Docker / systemd / OpenRC) -----------------
DEPLOY_TYPE="none"
COMPOSE_FILE=""
COMPOSE_SERVICE="dashboard"

compose_cmd() {
    if docker compose version >/dev/null 2>&1; then
        docker compose -f "$COMPOSE_FILE" "$@"
    else
        docker-compose -f "$COMPOSE_FILE" "$@"
    fi
}

detect_deployment() {
    DEPLOY_TYPE="none"; COMPOSE_FILE=""; COMPOSE_SERVICE="dashboard"
    local f
    for f in "${NEZHA_DIR}/dashboard/docker-compose.yaml" \
             "${NEZHA_DIR}/dashboard/docker-compose.yml" \
             "${NEZHA_DIR}/docker-compose.yaml" \
             "${NEZHA_DIR}/docker-compose.yml"; do
        if [ -f "$f" ] && command -v docker >/dev/null 2>&1; then
            DEPLOY_TYPE="docker"
            COMPOSE_FILE="$f"
            local services
            services=$(compose_cmd config --services 2>/dev/null)
            if [ -n "$services" ] && ! printf '%s\n' "$services" | grep -qx "dashboard"; then
                COMPOSE_SERVICE=$(printf '%s\n' "$services" | head -n 1)
            fi
            return 0
        fi
    done
    if command -v systemctl >/dev/null 2>&1 && \
       systemctl cat nezha-dashboard.service >/dev/null 2>&1; then
        DEPLOY_TYPE="systemd"
        return 0
    fi
    if command -v rc-service >/dev/null 2>&1 && [ -f /etc/init.d/nezha-dashboard ]; then
        DEPLOY_TYPE="openrc"
        return 0
    fi
    return 0
}

stop_panel() {
    case "$DEPLOY_TYPE" in
        docker)  compose_cmd stop "$COMPOSE_SERVICE" ;;
        systemd) systemctl stop nezha-dashboard ;;
        openrc)  rc-service nezha-dashboard stop ;;
        *)       return 0 ;;
    esac
}

start_panel() {
    case "$DEPLOY_TYPE" in
        docker)  compose_cmd up -d "$COMPOSE_SERVICE" ;;
        systemd) systemctl start nezha-dashboard ;;
        openrc)  rc-service nezha-dashboard start ;;
        *)       return 0 ;;
    esac
}

panel_healthy() {
    case "$DEPLOY_TYPE" in
        docker)
            local cid
            cid=$(compose_cmd ps -q "$COMPOSE_SERVICE" 2>/dev/null | head -n 1)
            [ -n "$cid" ] && [ "$(docker inspect -f '{{.State.Running}}' "$cid" 2>/dev/null)" = "true" ]
            ;;
        systemd) systemctl is-active --quiet nezha-dashboard ;;
        openrc)  rc-service nezha-dashboard status >/dev/null 2>&1 ;;
        *)       return 0 ;;
    esac
}

wait_panel_healthy() {
    local i
    for i in $(seq 1 15); do
        if panel_healthy; then return 0; fi
        sleep 1
    done
    panel_healthy
}

# 校验备份包条目: 只允许哪吒目录和脚本配置, 拒绝绝对路径/目录穿越/链接/设备文件
validate_archive_entries() {
    local archive="$1" nezha_rel="$2" config_rel="$3"
    local entries_file="${WORK_DIR}/restore_entries.txt"
    tar -tzf "$archive" > "$entries_file" 2>/dev/null || return 1
    local entry
    while IFS= read -r entry; do
        [ -z "$entry" ] && continue
        case "$entry" in
            /*|../*|*/../*|*/..)
                echo -e "\033[31m[错误]\033[0m 备份包含有非法路径: ${entry}"
                return 1
                ;;
        esac
        case "$entry" in
            "$nezha_rel"|"$nezha_rel"/*|"$config_rel") ;;
            *)
                echo -e "\033[31m[错误]\033[0m 备份包含有预期外路径: ${entry}"
                echo "若备份时的哪吒目录与现在不同，请先把配置中的 NEZHA_DIR 改回备份时的路径再恢复。"
                return 1
                ;;
        esac
    done < "$entries_file"
    # 条目类型只允许普通文件和目录, 拒绝符号链接/硬链接/设备/FIFO
    local bad_types
    bad_types=$(tar -tvzf "$archive" 2>/dev/null | awk '{print substr($1,1,1)}' | grep -vE '^[-d]$' | head -n 1)
    if [ -n "$bad_types" ]; then
        echo -e "\033[31m[错误]\033[0m 备份包含有链接或特殊文件条目，已拒绝恢复。"
        return 1
    fi
    return 0
}

# 从 S3 恢复指定或最新备份: 先在暂存区验证, 再停服务换目录, 失败自动回滚
_restore_impl() {
    local target_file="$1"
    init_config || return 1
    clear
    echo "=========================================="
    echo "          从 S3 恢复备份数据              "
    echo "=========================================="
    if [ -z "$S3_BUCKET" ]; then
        echo -e "\033[31m[错误]\033[0m 尚未配置 S3 存储桶，请先配置！"
        sleep 2; return 1
    fi

    if [ -z "$target_file" ]; then
        echo "正在连接 S3 获取最新的备份列表..."
        local file_list
        if ! file_list=$(execute_with_retry 3 5 rclone lsf "nezha_s3:${S3_BUCKET}/nezha_backups/" \
                --files-only --s3-no-check-bucket 2>/dev/null); then
            echo -e "\n\033[31m[失败]\033[0m 连接 S3 失败，请检查配置和网络！"
            [ -t 0 ] && read -n 1 -s -r -p "按任意键返回主菜单..."
            return 1
        fi
        target_file=$(printf '%s\n' "$file_list" | grep -E '\.tar\.gz$|\.enc$' | sort -r | head -n 1)
        if [ -z "$target_file" ]; then
            echo -e "\n\033[31m[失败]\033[0m 未在 S3 存储桶中找到任何备份文件！"
            [ -t 0 ] && read -n 1 -s -r -p "按任意键返回主菜单..."
            return 1
        fi
    fi

    echo -e "\n准备恢复备份: \033[32m${target_file}\033[0m"
    echo -e "\033[31m⚠️ 警告：恢复将停止面板服务，并用备份覆盖当前的 ${NEZHA_DIR} 及本脚本配置！\033[0m"
    echo "当前数据会先保留为同级目录下的 .pre-restore 副本，恢复失败自动回滚。"
    local confirm_restore
    read -r -p "确定要继续吗？[y/N]: " confirm_restore
    if [[ ! "$confirm_restore" =~ ^[Yy]$ ]]; then
        echo -e "\n已取消恢复操作。"
        [ -t 0 ] && read -n 1 -s -r -p "按任意键返回主菜单..."
        return 0
    fi

    mkdir -p "$BACKUP_LOCAL_DIR" 2>/dev/null
    WORK_DIR=$(mktemp -d "${BACKUP_LOCAL_DIR}/.nezha_restore_tmp.XXXXXX") || return 1
    chmod 700 "$WORK_DIR" 2>/dev/null

    echo -e "\n1. 正在从 S3 下载备份文件 (最大重试 3 次)..."
    local -a dl_opts=(--transfers 1 --buffer-size 0 --use-mmap --s3-no-check-bucket)
    [ -t 0 ] && dl_opts+=(-P)
    if ! execute_with_retry 3 10 rclone copy \
            "nezha_s3:${S3_BUCKET}/nezha_backups/${target_file}" "${WORK_DIR}/" "${dl_opts[@]}"; then
        echo -e "\n\033[31m[错误]\033[0m 下载备份文件失败，现有数据未受影响。"
        [ -t 0 ] && read -n 1 -s -r -p "按任意键返回主菜单..."
        return 1
    fi
    local downloaded="${WORK_DIR}/${target_file}"
    if [ ! -s "$downloaded" ]; then
        echo -e "\n\033[31m[错误]\033[0m 下载到的备份文件为空，现有数据未受影响。"
        return 1
    fi

    # 解密到暂存区 (不在这里直接解压覆盖)
    local archive_tgz="$downloaded"
    if [[ "$target_file" == *.enc ]]; then
        archive_tgz="${WORK_DIR}/archive.tar.gz"
        local input_pass="$ENCRYPT_PASS"
        if [ -z "$input_pass" ]; then
            read -r -s -p "🔒 此备份已加密，请输入解密密码: " input_pass; echo ""
        else
            echo "🔒 检测到预设了加密密码，正在尝试解密..."
        fi
        if ! decrypt_archive "$downloaded" "$archive_tgz" "$input_pass"; then
            if [ -n "$ENCRYPT_PASS" ] && [ -t 0 ]; then
                echo -e "\033[33m[提示]\033[0m 预设密码解密失败，可能是旧备份用了不同密码。"
                read -r -s -p "🔒 请手动输入这份备份的解密密码: " input_pass; echo ""
                if ! decrypt_archive "$downloaded" "$archive_tgz" "$input_pass"; then
                    echo -e "\n\033[31m[错误]\033[0m 解密失败！密码错误或文件已损坏，现有数据未受影响。"
                    read -n 1 -s -r -p "按任意键返回主菜单..."
                    return 1
                fi
            else
                echo -e "\n\033[31m[错误]\033[0m 解密失败！密码错误或文件已损坏，现有数据未受影响。"
                [ -t 0 ] && read -n 1 -s -r -p "按任意键返回主菜单..."
                return 1
            fi
        fi
    fi

    # 在暂存区验证备份包, 全部通过后才动现有数据
    echo "2. 正在验证备份包内容..."
    local nezha_rel="${NEZHA_DIR#/}"
    local config_rel="${CONFIG_FILE#/}"
    local db_rel="${nezha_rel}/dashboard/data/sqlite.db"
    if ! validate_archive_entries "$archive_tgz" "$nezha_rel" "$config_rel"; then
        echo -e "\033[31m[错误]\033[0m 备份包验证未通过，现有数据未受影响。"
        [ -t 0 ] && read -n 1 -s -r -p "按任意键返回主菜单..."
        return 1
    fi
    local has_config_entry=0
    grep -qx "$config_rel" "${WORK_DIR}/restore_entries.txt" && has_config_entry=1
    local verify_config_rel=""
    [ "$has_config_entry" = "1" ] && verify_config_rel="$config_rel"
    local verify_db_rel=""
    grep -qx "$db_rel" "${WORK_DIR}/restore_entries.txt" && verify_db_rel="$db_rel"
    if ! verify_archive "$archive_tgz" "$verify_db_rel" "$verify_config_rel"; then
        echo -e "\033[31m[错误]\033[0m 备份包完整性验证失败 (文件损坏或数据库异常)，现有数据未受影响。"
        [ -t 0 ] && read -n 1 -s -r -p "按任意键返回主菜单..."
        return 1
    fi

    echo "3. 正在解压到暂存区..."
    mkdir -p "${WORK_DIR}/extract"
    if ! tar -xzf "$archive_tgz" -C "${WORK_DIR}/extract"; then
        echo -e "\033[31m[错误]\033[0m 解压失败，现有数据未受影响。"
        [ -t 0 ] && read -n 1 -s -r -p "按任意键返回主菜单..."
        return 1
    fi
    if [ ! -d "${WORK_DIR}/extract/${nezha_rel}" ]; then
        echo -e "\033[31m[错误]\033[0m 备份包中没有 ${NEZHA_DIR} 目录，现有数据未受影响。"
        return 1
    fi

    # 识别部署方式并停面板
    detect_deployment
    echo "4. 部署方式: ${DEPLOY_TYPE}，正在停止面板服务..."
    if [ "$DEPLOY_TYPE" = "none" ]; then
        echo -e "\033[33m[警告]\033[0m 未识别到 Docker/systemd/OpenRC 部署，无法确认面板已停止。"
        local confirm_no_stop
        read -r -p "请先手动停止面板。已停止并继续恢复？[y/N]: " confirm_no_stop
        if [[ ! "$confirm_no_stop" =~ ^[Yy]$ ]]; then
            echo "已取消恢复，现有数据未受影响。"
            return 0
        fi
    elif ! stop_panel; then
        echo -e "\033[31m[错误]\033[0m 停止面板服务失败，已取消恢复，现有数据未受影响。"
        start_panel >/dev/null 2>&1
        return 1
    fi

    # 换目录: 当前数据保留为 .pre-restore 副本
    local pre_restore_dir="${NEZHA_DIR}.pre-restore.$(date +%Y%m%d%H%M%S)"
    [ -e "$pre_restore_dir" ] && pre_restore_dir="${pre_restore_dir}.$$"
    echo "5. 正在保留当前数据到 ${pre_restore_dir} 并换入备份数据..."
    if [ -d "$NEZHA_DIR" ]; then
        if ! mv "$NEZHA_DIR" "$pre_restore_dir"; then
            echo -e "\033[31m[错误]\033[0m 保留当前数据失败，已取消恢复。"
            start_panel >/dev/null 2>&1
            return 1
        fi
    else
        mkdir -p "$pre_restore_dir"
    fi
    # 旧脚本配置也留一份在副本里, 回滚时用
    [ -f "$CONFIG_FILE" ] && cp -a "$CONFIG_FILE" "${pre_restore_dir}/.nezha_backup_config.before" 2>/dev/null

    if ! mv "${WORK_DIR}/extract/${nezha_rel}" "$NEZHA_DIR"; then
        echo -e "\033[31m[错误]\033[0m 换入备份数据失败，正在回滚..."
        mv "$pre_restore_dir" "$NEZHA_DIR" 2>/dev/null
        start_panel >/dev/null 2>&1
        return 1
    fi
    if [ "$has_config_entry" = "1" ] && [ -f "${WORK_DIR}/extract/${config_rel}" ]; then
        mkdir -p "$(dirname "$CONFIG_FILE")" 2>/dev/null
        cp -f "${WORK_DIR}/extract/${config_rel}" "$CONFIG_FILE" && chmod 600 "$CONFIG_FILE" 2>/dev/null
    fi

    # Docker 部署的 compose 文件可能随备份一起恢复, 重新识别一次
    detect_deployment
    echo "6. 正在启动面板服务并做健康检查..."
    start_panel
    if ! wait_panel_healthy; then
        echo -e "\033[31m[错误]\033[0m 面板启动后健康检查未通过，正在回滚到恢复前数据..."
        stop_panel >/dev/null 2>&1
        local failed_dir="${NEZHA_DIR}.failed-restore.$(date +%Y%m%d%H%M%S)"
        mv "$NEZHA_DIR" "$failed_dir" 2>/dev/null
        mv "$pre_restore_dir" "$NEZHA_DIR" 2>/dev/null
        if [ -f "${NEZHA_DIR}/.nezha_backup_config.before" ]; then
            cp -f "${NEZHA_DIR}/.nezha_backup_config.before" "$CONFIG_FILE" 2>/dev/null
            chmod 600 "$CONFIG_FILE" 2>/dev/null
        fi
        detect_deployment
        start_panel
        echo -e "\033[33m[提示]\033[0m 已回滚。恢复失败的数据保留在 ${failed_dir} 供排查。"
        [ -t 0 ] && read -n 1 -s -r -p "按任意键返回主菜单..."
        return 1
    fi

    # 重载恢复后的配置并重建定时任务
    init_config
    echo "7. 正在还原脚本定时任务..."
    if [[ "$CRON_RULE" =~ ^[0-9*,/-]+(\ [0-9*,/-]+){4}$ ]]; then
        local script_path
        script_path=$(readlink -f "$0")
        if (crontab -l 2>/dev/null | grep -v "$script_path"; echo "$CRON_RULE $script_path cron > /dev/null 2>&1") | crontab - 2>/dev/null; then
            echo "   ✅ 已挂载定时任务: $CRON_RULE"
        else
            echo "   ⚠️ 定时任务挂载失败 (系统可能没有 crontab)，请在菜单中重新配置。"
        fi
    else
        echo "   ⚠️ 恢复出的定时规则格式异常 (${CRON_RULE})，已跳过挂载，请在菜单中重新配置。"
    fi
    echo "   ⚠️ 提醒: S3 密钥 (rclone 配置) 不在备份包内，迁移到新服务器时请在菜单选 2 重新配置 S3，否则定时备份会失败。"

    echo -e "\n\033[32m[成功]\033[0m 数据及配置恢复完毕，哪吒面板已重新启动！"
    echo -e "恢复前的数据保留在: \033[33m${pre_restore_dir}\033[0m"
    echo "确认面板一切正常后，可手动删除该目录释放空间。"
    [ -t 0 ] && read -n 1 -s -r -p "按任意键返回主菜单..."
    return 0
}

restore_backup() {
    acquire_lock || return 1
    trap 'cleanup_work_dir; release_lock' EXIT
    _restore_impl "${1:-}"
    local rc=$?
    cleanup_work_dir
    trap - EXIT
    release_lock
    return $rc
}

# 主菜单
show_menu() {
    init_config
    clear
    echo -e "正在初始化并检测 S3 连接状态，请稍候..."
    quick_check_s3

    while true; do
        clear
        echo -e "=========================================="
        echo -e "   \033[36m哪吒面板 V2 数据备份控制台 \033[32m[v${CURRENT_VERSION}]\033[0m"
        echo -e "=========================================="
        echo -e " S3 存储桶  : \033[33m${S3_BUCKET:-未配置}\033[0m ${S3_CONN_STATUS}"
        echo -e " 定时规则   : \033[33m${CRON_RULE}\033[0m $(crontab -l 2>/dev/null | grep "$0" > /dev/null && echo "[\033[32m运行中\033[0m]" || echo "[\033[31m未开启\033[0m]")"
        echo -e " 保留天数   : \033[33m${RETENTION_DAYS} 天\033[0m $( [ "$RETAIN_FIRST_DAY" == "true" ] && echo "[+每月1号长效保留]" )"
        echo -e " 数据加密   : $( [ -n "$ENCRYPT_PASS" ] && echo "\033[32m已开启\033[0m" || echo "\033[31m未开启\033[0m" )"
        echo -e "=========================================="
        echo " 1. 🚀 立即执行一次备份"
        echo " 2. 🪣  配置 S3 存储桶参数 (Rclone)"
        echo " 3. 🗂️  可视化管理 (查看/删除/定点恢复)"
        echo " 4. 🤖 配置 Telegram Bot 通知"
        echo " 5. 📅 设置旧备份保留天数与长效白名单"
        echo " 6. ⏰ 配置自动备份定时任务"
        echo " 7. 🔄 检查并从 GitHub 更新脚本"
        echo " 8. 🚑 从 S3 一键恢复最新备份"
        echo " 9. 🔒 配置备份文件加密"
        echo " 10. 🗑️ 一键卸载脚本与相关配置"
        echo " 0. 退出面板"
        echo "=========================================="
        read -p "请输入选项 [0-10]: " choice
        
        case $choice in
            1) run_backup "manual" ;;
            2) setup_s3 ;;
            3) manage_backups ;;
            4) setup_tg ;;
            5) setup_retention ;;
            6) setup_cron ;;
            7) update_script ;;
            8) restore_backup ;;
            9) setup_encryption ;;
            10) uninstall_script ;;
            0) exit 0 ;;
            *) echo "无效选项，请重新输入" && sleep 1 ;;
        esac
    done
}

# 脚本入口点判断: 被 source 时只加载函数, 直接执行时才运行
if [[ "${BASH_SOURCE[0]}" == "$0" ]]; then
    if [ "$1" == "cron" ]; then
        run_backup "cron"
        exit $?
    else
        show_menu
    fi
fi
