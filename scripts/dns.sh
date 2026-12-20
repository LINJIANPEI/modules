#!/system/bin/sh
# ============================================================================
# /data/adb/modules/Linlin/scripts/dns.sh
# IPv4 DNS REDIRECT（nat）+ IPv6 DNS DROP（filter）
# IPv4/IPv6 DoT(853) + DoQ(853) + QUIC/DoH3(UDP443) blocking
# ============================================================================

source /data/adb/modules/Linlin/fun.conf
mkdir -p "${log_dir}" 2>/dev/null

LOG_FILE="${log_dir}/dns.log"
CONF_FILE="/data/adb/modules/Linlin/fun.conf"
CONFIG_FILE="/data/adb/modules/Linlin/config.conf"

exec 2>>"$LOG_FILE" 2>/dev/null || true

# ============================================================================
# 变量兜底
# ============================================================================
: "${uid:=root}"
: "${gid:=net_raw}"
: "${redir_port:=5591}"

: "${daemon_interval:=5}"
: "${dns_state_port:=}"
: "${DNS_PORT_ENV:=}"

# ============================================================================
# fun.conf 状态写入
# ============================================================================
set_config() {
    local key="$1"
    local value="$2"

    if [ ! -f "$CONF_FILE" ]; then
        touch "$CONF_FILE"
        chmod 644 "$CONF_FILE" 2>/dev/null
    fi

    if grep -q "^[[:space:]]*${key}=" "$CONF_FILE" 2>/dev/null; then
        sed -i "s|^[[:space:]]*${key}=.*|${key}=${value}|" "$CONF_FILE" 2>/dev/null
    else
        echo >> "$CONF_FILE"
        echo "${key}=${value}" >> "$CONF_FILE"
    fi
}

# ============================================================================
# DNS 端口
# ============================================================================
calc_dns_port() {
    _ov="$1"

    if [ -n "$_ov" ]; then
        DNS_PORT="$_ov"
    elif [ "${enable_mihomo}" = "true" ] &&
         [ "${MIHOMO_DNS_ENABLE}" = "true" ]; then
        DNS_PORT="${MIHOMO_DNS_PORT:-$redir_port}"
    else
        DNS_PORT="$redir_port"
    fi
}

if [ -n "$DNS_PORT_ENV" ]; then
    DNS_PORT="$DNS_PORT_ENV"
else
    calc_dns_port "$2"
fi

# ============================================================================
# 链名
# ============================================================================
CHAIN4="REDIRECT_DNS"
CHAIN_BLK6="BLOCK_DNS6"
CHAIN_BLK="BLOCK_ENC_DNS"

LL6_TEST_FILTER="LL6_DNS_CAP_TEST"

# ============================================================================
# IPv6 能力状态
# ============================================================================
IPV6_CMD_OK=false
IPV6_FILTER_OK=false

BLOCK4_ACT=""
BLOCK6_ACT=""

# ============================================================================
# IPv6 能力探测（仅 filter）
# ============================================================================
detect_ipv6() {
    IPV6_CMD_OK=false
    IPV6_FILTER_OK=false

    if ! command -v ip6tables >/dev/null 2>&1; then
        log Warn "ip6tables 不存在，IPv6 防火墙不可用" "$LOG_FILE"
        return 1
    fi

    _tf="$LL6_TEST_FILTER"

    ip6tables -w 2 -t filter -D OUTPUT -j "$_tf" 2>/dev/null
    ip6tables -w 2 -t filter -F "$_tf" 2>/dev/null
    ip6tables -w 2 -t filter -X "$_tf" 2>/dev/null

    if ip6tables -w 2 -t filter -N "$_tf" 2>/dev/null ||
       ip6tables -w 2 -t filter -L "$_tf" >/dev/null 2>&1; then

        ip6tables -w 2 -t filter -F "$_tf" 2>/dev/null

        if ip6tables -w 2 -t filter -A "$_tf" \
            -p udp --dport 53 -j DROP 2>/dev/null &&
           ip6tables -w 2 -t filter -A "$_tf" \
            -p tcp --dport 53 -j DROP 2>/dev/null &&
           ip6tables -w 2 -t filter -C "$_tf" \
            -p udp --dport 53 -j DROP 2>/dev/null &&
           ip6tables -w 2 -t filter -C "$_tf" \
            -p tcp --dport 53 -j DROP 2>/dev/null; then
            IPV6_FILTER_OK=true
        fi
    fi

    ip6tables -w 2 -t filter -F "$_tf" 2>/dev/null
    ip6tables -w 2 -t filter -X "$_tf" 2>/dev/null

    if [ "$IPV6_FILTER_OK" = "true" ]; then
        IPV6_CMD_OK=true
        log Info "IPv6 filter DROP 可用，IPv6 DNS 直接阻断" "$LOG_FILE"
    else
        log Warn "IPv6 filter DROP 不可用，跳过 IPv6 DNS 规则" "$LOG_FILE"
        return 1
    fi

    return 0
}

# ============================================================================
# DNS 53：IPv4 REDIRECT（nat 表）
# ============================================================================
rebuild_dns4() {
    iptables -w 2 -t nat -N "$CHAIN4" 2>/dev/null
    iptables -w 2 -t nat -F "$CHAIN4" || return 1

    iptables -w 2 -t nat -C OUTPUT -j "$CHAIN4" 2>/dev/null || \
        iptables -w 2 -t nat -I OUTPUT 1 -j "$CHAIN4" || return 1

    iptables -w 2 -t nat -A "$CHAIN4" \
        -m owner --uid-owner "${uid}" --gid-owner "${gid}" -j RETURN || return 1

    for s in ${ignore_dest_list}; do
        case "$s" in
            *:*) continue ;;
        esac
        iptables -w 2 -t nat -A "$CHAIN4" -d "$s" -j RETURN || return 1
    done

    for s in ${ignore_src_list}; do
        case "$s" in
            *:*) continue ;;
        esac
        iptables -w 2 -t nat -A "$CHAIN4" -s "$s" -j RETURN || return 1
    done

    iptables -w 2 -t nat -A "$CHAIN4" \
        -p udp --dport 53 -j REDIRECT --to-ports "$DNS_PORT" || return 1

    iptables -w 2 -t nat -A "$CHAIN4" \
        -p tcp --dport 53 -j REDIRECT --to-ports "$DNS_PORT" || return 1

    iptables -w 2 -t nat -C OUTPUT -j "$CHAIN4" 2>/dev/null || return 1
    iptables -w 2 -t nat -C "$CHAIN4" \
        -p udp --dport 53 -j REDIRECT --to-ports "$DNS_PORT" 2>/dev/null || return 1
    iptables -w 2 -t nat -C "$CHAIN4" \
        -p tcp --dport 53 -j REDIRECT --to-ports "$DNS_PORT" 2>/dev/null || return 1

    return 0
}

# ============================================================================
# DNS 53：IPv6 DROP（filter 表）
# ============================================================================
rebuild_dns6_block() {
    ip6tables -w 2 -t filter -N "$CHAIN_BLK6" 2>/dev/null
    ip6tables -w 2 -t filter -F "$CHAIN_BLK6" || return 1

    ip6tables -w 2 -t filter -C OUTPUT -j "$CHAIN_BLK6" 2>/dev/null || \
        ip6tables -w 2 -t filter -I OUTPUT 1 -j "$CHAIN_BLK6" || return 1

    ip6tables -w 2 -t filter -A "$CHAIN_BLK6" \
        -m owner --uid-owner "${uid}" --gid-owner "${gid}" -j RETURN || return 1

    ip6tables -w 2 -t filter -A "$CHAIN_BLK6" \
        -p udp --dport 53 -j DROP || return 1

    ip6tables -w 2 -t filter -A "$CHAIN_BLK6" \
        -p tcp --dport 53 -j DROP || return 1

    ip6tables -w 2 -t filter -C OUTPUT -j "$CHAIN_BLK6" 2>/dev/null || return 1
    ip6tables -w 2 -t filter -C "$CHAIN_BLK6" \
        -p udp --dport 53 -j DROP 2>/dev/null || return 1
    ip6tables -w 2 -t filter -C "$CHAIN_BLK6" \
        -p tcp --dport 53 -j DROP 2>/dev/null || return 1

    return 0
}

# ============================================================================
# 清理 IPv6 DNS 规则
# ============================================================================
_clear_dns6_blk() {
    ip6tables -w 2 -t filter -D OUTPUT -j "$CHAIN_BLK6" 2>/dev/null
    ip6tables -w 2 -t filter -F "$CHAIN_BLK6" 2>/dev/null
    ip6tables -w 2 -t filter -X "$CHAIN_BLK6" 2>/dev/null
}

# ============================================================================
# 应用 IPv6 DNS 规则
# ============================================================================
apply_ipv6_dns() {
    if rebuild_dns6_block; then
        log Info "IPv6 DNS 已 filter DROP（校验通过）" "$LOG_FILE"
        return 0
    fi

    log Warn "IPv6 filter DROP 建立或校验失败" "$LOG_FILE"

    _clear_dns6_blk
    return 1
}

# ============================================================================
# 853 TCP/UDP + UDP443：IPv4
# ============================================================================
rebuild_block4() {
    iptables -w 2 -t filter -N "$CHAIN_BLK" 2>/dev/null
    iptables -w 2 -t filter -F "$CHAIN_BLK" || return 1

    iptables -w 2 -t filter -C OUTPUT -j "$CHAIN_BLK" 2>/dev/null || \
        iptables -w 2 -t filter -I OUTPUT 1 -j "$CHAIN_BLK" || return 1

    iptables -w 2 -t filter -A "$CHAIN_BLK" \
        -m owner --uid-owner "${uid}" --gid-owner "${gid}" -j RETURN || return 1

    if iptables -w 2 -t filter -A "$CHAIN_BLK" \
        -p tcp --dport 853 -j DROP 2>/dev/null &&
       iptables -w 2 -t filter -A "$CHAIN_BLK" \
        -p udp --dport 853 -j DROP 2>/dev/null &&
       iptables -w 2 -t filter -A "$CHAIN_BLK" \
        -p udp --dport 443 -j DROP 2>/dev/null; then
        _act="DROP"
    else
        iptables -w 2 -t filter -F "$CHAIN_BLK"
        iptables -w 2 -t filter -A "$CHAIN_BLK" \
            -m owner --uid-owner "${uid}" --gid-owner "${gid}" -j RETURN || return 1

        iptables -w 2 -t filter -A "$CHAIN_BLK" \
            -p tcp --dport 853 -j REJECT 2>/dev/null || return 1

        iptables -w 2 -t filter -A "$CHAIN_BLK" \
            -p udp --dport 853 -j REJECT \
            --reject-with icmp-port-unreachable 2>/dev/null || return 1

        iptables -w 2 -t filter -A "$CHAIN_BLK" \
            -p udp --dport 443 -j REJECT \
            --reject-with icmp-port-unreachable 2>/dev/null || return 1

        _act="REJECT"
    fi

    iptables -w 2 -t filter -C OUTPUT -j "$CHAIN_BLK" 2>/dev/null || return 1

    if [ "$_act" = "DROP" ]; then
        iptables -w 2 -t filter -C "$CHAIN_BLK" \
            -p tcp --dport 853 -j DROP 2>/dev/null || return 1
        iptables -w 2 -t filter -C "$CHAIN_BLK" \
            -p udp --dport 853 -j DROP 2>/dev/null || return 1
        iptables -w 2 -t filter -C "$CHAIN_BLK" \
            -p udp --dport 443 -j DROP 2>/dev/null || return 1
    else
        iptables -w 2 -t filter -C "$CHAIN_BLK" \
            -p tcp --dport 853 -j REJECT 2>/dev/null || return 1
        iptables -w 2 -t filter -C "$CHAIN_BLK" \
            -p udp --dport 853 -j REJECT \
            --reject-with icmp-port-unreachable 2>/dev/null || return 1
        iptables -w 2 -t filter -C "$CHAIN_BLK" \
            -p udp --dport 443 -j REJECT \
            --reject-with icmp-port-unreachable 2>/dev/null || return 1
    fi

    BLOCK4_ACT="$_act"
    return 0
}

# ============================================================================
# 853 TCP/UDP + UDP443：IPv6
# ============================================================================
rebuild_block6() {
    ip6tables -w 2 -t filter -N "$CHAIN_BLK" 2>/dev/null
    ip6tables -w 2 -t filter -F "$CHAIN_BLK" || return 1

    ip6tables -w 2 -t filter -C OUTPUT -j "$CHAIN_BLK" 2>/dev/null || \
        ip6tables -w 2 -t filter -I OUTPUT 1 -j "$CHAIN_BLK" || return 1

    ip6tables -w 2 -t filter -A "$CHAIN_BLK" \
        -m owner --uid-owner "${uid}" --gid-owner "${gid}" -j RETURN || return 1

    if ip6tables -w 2 -t filter -A "$CHAIN_BLK" \
        -p tcp --dport 853 -j DROP 2>/dev/null &&
       ip6tables -w 2 -t filter -A "$CHAIN_BLK" \
        -p udp --dport 853 -j DROP 2>/dev/null &&
       ip6tables -w 2 -t filter -A "$CHAIN_BLK" \
        -p udp --dport 443 -j DROP 2>/dev/null; then
        _act="DROP"
    else
        ip6tables -w 2 -t filter -F "$CHAIN_BLK"
        ip6tables -w 2 -t filter -A "$CHAIN_BLK" \
            -m owner --uid-owner "${uid}" --gid-owner "${gid}" -j RETURN || return 1

        ip6tables -w 2 -t filter -A "$CHAIN_BLK" \
            -p tcp --dport 853 -j REJECT 2>/dev/null || return 1

        ip6tables -w 2 -t filter -A "$CHAIN_BLK" \
            -p udp --dport 853 -j REJECT \
            --reject-with icmp6-port-unreachable 2>/dev/null || return 1

        ip6tables -w 2 -t filter -A "$CHAIN_BLK" \
            -p udp --dport 443 -j REJECT \
            --reject-with icmp6-port-unreachable 2>/dev/null || return 1

        _act="REJECT"
    fi

    ip6tables -w 2 -t filter -C OUTPUT -j "$CHAIN_BLK" 2>/dev/null || return 1

    if [ "$_act" = "DROP" ]; then
        ip6tables -w 2 -t filter -C "$CHAIN_BLK" \
            -p tcp --dport 853 -j DROP 2>/dev/null || return 1
        ip6tables -w 2 -t filter -C "$CHAIN_BLK" \
            -p udp --dport 853 -j DROP 2>/dev/null || return 1
        ip6tables -w 2 -t filter -C "$CHAIN_BLK" \
            -p udp --dport 443 -j DROP 2>/dev/null || return 1
    else
        ip6tables -w 2 -t filter -C "$CHAIN_BLK" \
            -p tcp --dport 853 -j REJECT 2>/dev/null || return 1
        ip6tables -w 2 -t filter -C "$CHAIN_BLK" \
            -p udp --dport 853 -j REJECT \
            --reject-with icmp6-port-unreachable 2>/dev/null || return 1
        ip6tables -w 2 -t filter -C "$CHAIN_BLK" \
            -p udp --dport 443 -j REJECT \
            --reject-with icmp6-port-unreachable 2>/dev/null || return 1
    fi

    BLOCK6_ACT="$_act"
    return 0
}

# ============================================================================
# 全量重建
# ============================================================================
rebuild_all() {
    log Info "重建规则（DNS_PORT=$DNS_PORT）" "$LOG_FILE"

    BLOCK4_ACT=""
    BLOCK6_ACT=""

    detect_ipv6

    if rebuild_dns4; then
        log Info "IPv4 DNS REDIRECT 规则已部署" "$LOG_FILE"
    else
        log Warn "IPv4 DNS REDIRECT 规则部署失败" "$LOG_FILE"
    fi

    if [ "$IPV6_CMD_OK" = "true" ]; then
        if apply_ipv6_dns; then
            if rebuild_block6; then
                log Info "IPv6 DNS=drop，853/UDP443=$BLOCK6_ACT（校验通过）" "$LOG_FILE"
            else
                log Warn "IPv6 853/UDP443 规则建立或校验失败，DoT/DoQ/DoH3 可能绕过" "$LOG_FILE"
            fi
        else
            log Warn "IPv6 DNS 规则失败，IPv6 DNS 可能泄漏" "$LOG_FILE"
            IPV6_CMD_OK=false
        fi
    else
        log Warn "IPv6 DNS 防护不可用，跳过 IPv6 规则" "$LOG_FILE"
    fi

    if rebuild_block4; then
        log Info "IPv4 853/UDP443=$BLOCK4_ACT（校验通过）" "$LOG_FILE"
    else
        log Warn "IPv4 853/UDP443 规则建立或校验失败，DoT/DoQ/DoH3 可能绕过" "$LOG_FILE"
    fi

    if [ "$IPV6_CMD_OK" = "true" ]; then
        if rebuild_block6; then
            log Info "IPv6 853/UDP443=$BLOCK6_ACT（校验通过）" "$LOG_FILE"
        else
            log Warn "IPv6 853/UDP443 规则建立或校验失败，DoT/DoQ/DoH3 可能绕过" "$LOG_FILE"
        fi
    fi
}

# ============================================================================
# 规则快照：抓取相关链与 OUTPUT 引用规则的完整文本
# ============================================================================
saved_state=
state_ready=0
cur_state=

capture_state() {
    cur_state=

    local _nat _f4 _f6 _line

    _nat=$(iptables-save -t nat 2>/dev/null)
    _f4=$(iptables-save -t filter 2>/dev/null)
    _f6=$(ip6tables-save -t filter 2>/dev/null)

    while IFS= read -r _line; do
        case "$_line" in
            "-A REDIRECT_DNS "*|"-A BLOCK_DNS6 "*|"-A BLOCK_ENC_DNS "*) ;;
            "-A OUTPUT "*"-j REDIRECT_DNS"*) ;;
            "-A OUTPUT "*"-j BLOCK_DNS6"*) ;;
            "-A OUTPUT "*"-j BLOCK_ENC_DNS"*) ;;
            *) continue ;;
        esac
        cur_state="$cur_state$_line
"
    done <<EOF
$_nat
$_f4
$_f6
EOF
}

# ============================================================================
# 守护：单实例检测
# ============================================================================
_find_daemon_pids() {
    if command -v pgrep >/dev/null 2>&1; then
        pgrep -f "dns.sh daemon" 2>/dev/null
        return
    fi

    for _p in /proc/[0-9]*; do
        _pid="${_p#/proc/}"
        [ "$_pid" = "$$" ] && continue

        _cl=$(tr '\0' ' ' < "$_p/cmdline" 2>/dev/null)

        case "$_cl" in
            *dns.sh*daemon*) echo "$_pid" ;;
        esac
    done
}

# ============================================================================
# 守护主循环
# ============================================================================
run_daemon() {
    for _p in $(_find_daemon_pids); do
        [ "$_p" = "$$" ] && continue
        log Warn "已有守护实例($_p)，退出" "$LOG_FILE"
        exit 0
    done

    log Info "DNS 守护启动" "$LOG_FILE"

    while true; do
        if [ -f "$CONF_FILE" ]; then
            . "$CONF_FILE" 2>/dev/null

            : "${uid:=root}"
            : "${gid:=net_raw}"
            : "${redir_port:=5591}"

            : "${daemon_interval:=5}"

            case "$daemon_interval" in
                ''|*[!0-9]*) daemon_interval=5 ;;
            esac

            [ "$daemon_interval" -lt 5 ] && daemon_interval=5
        fi

        # 端口优先级：持久状态 > 显式环境变量 > 自动计算
        if [ -n "${dns_state_port:-}" ]; then
            _want_port="$dns_state_port"
        elif [ -n "${DNS_PORT_ENV:-}" ]; then
            _want_port="$DNS_PORT_ENV"
        else
            calc_dns_port ""
            _want_port="$DNS_PORT"
        fi

        _need_rebuild=false

        if [ "$_want_port" != "$DNS_PORT" ]; then
            log Info "DNS 端口变更（$DNS_PORT → $_want_port）" "$LOG_FILE"
            DNS_PORT="$_want_port"
            _need_rebuild=true
        fi

        # 快照对比
        capture_state

        if [ "$state_ready" = "1" ] && [ "$cur_state" = "$saved_state" ]; then
            :
        else
            if [ "$state_ready" = "1" ]; then
                log Warn "规则与快照不一致，重建" "$LOG_FILE"
            fi
            _need_rebuild=true
        fi

        if [ "$_need_rebuild" = "true" ]; then
            rebuild_all
            capture_state
            saved_state=$cur_state
            state_ready=1
        fi

        sleep "$daemon_interval"
    done
}

# ============================================================================
# 守护启动 / 停止
# ============================================================================
start_daemon() {
    _existing=$(_find_daemon_pids)

    if [ -n "$_existing" ]; then
        log Info "守护已运行（PID: $(echo $_existing)）" "$LOG_FILE"
        return 0
    fi

    if command -v setsid >/dev/null 2>&1; then
        setsid sh "$0" daemon >/dev/null 2>&1 &
    else
        ( sh "$0" daemon >/dev/null 2>&1 & )
    fi

    log Info "DNS 守护已后台启动（端口 $DNS_PORT）" "$LOG_FILE"
}

stop_daemon() {
    _pids=$(_find_daemon_pids)

    [ -z "$_pids" ] && return 0

    kill $_pids 2>/dev/null
    sleep 1

    _pids=$(_find_daemon_pids)
    [ -n "$_pids" ] && kill -9 $_pids 2>/dev/null

    log Info "DNS 守护已停止" "$LOG_FILE"
}

# ============================================================================
# 部署
# ============================================================================
first_setup() {
    log Info "开始部署（DNS_PORT=$DNS_PORT）" "$LOG_FILE"

    _need_reload=false

    iptables -w 2 -t nat -S "$CHAIN4" >/dev/null 2>&1 || \
        _need_reload=true

    if [ "$_need_reload" = "true" ]; then
        log Info "首次部署：先切换飞行模式重置网络" "$LOG_FILE"

        settings put global airplane_mode_on 1
        am broadcast -a android.intent.action.AIRPLANE_MODE \
            --ez state true >/dev/null 2>&1

        log Info "飞行模式已开启，等待网络断开" "$LOG_FILE"
        sleep 2

        settings put global airplane_mode_on 0
        am broadcast -a android.intent.action.AIRPLANE_MODE \
            --ez state false >/dev/null 2>&1

        log Info "飞行模式已关闭，等待网络重新初始化" "$LOG_FILE"
        sleep 3
    else
        log Info "DNS 规则已存在，跳过飞行模式重置" "$LOG_FILE"
    fi

    [ "$(settings get global private_dns_mode)" != "off" ] && \
        settings put global private_dns_mode off

    settings put global private_dns_specifier ""

    set_config dns_state_port "$DNS_PORT"
    dns_state_port="$DNS_PORT"

    rebuild_all

    log Info "DNS 防火墙规则部署完成" "$LOG_FILE"
}

# ============================================================================
# 清理
# ============================================================================
stop_all() {
    log Info "清理 DNS 防火墙规则" "$LOG_FILE"

    set_config dns_state_port ""
    dns_state_port=""

    iptables -w 2 -t nat -D OUTPUT -j "$CHAIN4" 2>/dev/null
    iptables -w 2 -t nat -F "$CHAIN4" 2>/dev/null
    iptables -w 2 -t nat -X "$CHAIN4" 2>/dev/null

    iptables -w 2 -t filter -D OUTPUT -j "$CHAIN_BLK" 2>/dev/null
    iptables -w 2 -t filter -F "$CHAIN_BLK" 2>/dev/null
    iptables -w 2 -t filter -X "$CHAIN_BLK" 2>/dev/null

    if command -v ip6tables >/dev/null 2>&1; then
        _clear_dns6_blk

        ip6tables -w 2 -t filter -D OUTPUT -j "$CHAIN_BLK" 2>/dev/null
        ip6tables -w 2 -t filter -F "$CHAIN_BLK" 2>/dev/null
        ip6tables -w 2 -t filter -X "$CHAIN_BLK" 2>/dev/null
    else
        log Warn "ip6tables 不存在，跳过 IPv6 规则清理" "$LOG_FILE"
    fi

    IPV6_CMD_OK=false

    log Info "DNS 防火墙规则清理完成" "$LOG_FILE"
}

# ============================================================================
# status
# ============================================================================
show_status() {
    echo "=== 守护 ==="

    _dpids=$(_find_daemon_pids)

    if [ -n "$_dpids" ]; then
        echo "  状态           : 运行中（PID: $(echo $_dpids)）"
    else
        echo "  状态           : 未运行"
    fi

    echo "  检测间隔       : ${daemon_interval}s"
    echo

    echo "=== 状态存储 ==="
    echo "  dns_state_port : ${dns_state_port:-（未设置）}"
    echo

    echo "=== IPv6 能力（只读检查） ==="

    if command -v ip6tables >/dev/null 2>&1; then
        echo "  ip6tables      : 存在"

        ip6tables -w 2 -t filter -L >/dev/null 2>&1 \
            && echo "  filter 表      : 可读取" \
            || echo "  filter 表      : 不可用"
    else
        echo "  ip6tables      : 不存在"
    fi

    echo "  disable_ipv6   : $(cat /proc/sys/net/ipv6/conf/all/disable_ipv6 2>/dev/null)"
    echo "  default_ipv6   : $(cat /proc/sys/net/ipv6/conf/default/disable_ipv6 2>/dev/null)"
    echo

    echo "=== DNS IPv4 ==="
    iptables -t nat -S "$CHAIN4" 2>/dev/null || echo "  不存在"
    echo

    echo "=== DNS IPv6 DROP ==="
    if command -v ip6tables >/dev/null 2>&1; then
        ip6tables -t filter -S "$CHAIN_BLK6" 2>/dev/null || echo "  不存在"
    else
        echo "  ip6tables 不存在"
    fi
    echo

    echo "=== 加密 DNS / QUIC IPv4 ==="
    iptables -t filter -S "$CHAIN_BLK" 2>/dev/null || echo "  不存在"
    echo

    echo "=== 加密 DNS / QUIC IPv6 ==="
    if command -v ip6tables >/dev/null 2>&1; then
        ip6tables -t filter -S "$CHAIN_BLK" 2>/dev/null || echo "  不存在"
    else
        echo "  ip6tables 不存在"
    fi
    echo

    echo "=== DNS 计数器 ==="
    iptables -t nat -L "$CHAIN4" -n -v 2>/dev/null

    if command -v ip6tables >/dev/null 2>&1; then
        ip6tables -t filter -L "$CHAIN_BLK6" -n -v 2>/dev/null
    fi

    echo
    echo "=== 端口监听 ==="
    ss -lunp 2>/dev/null | grep -E ":${DNS_PORT}([[:space:]]|$)" || \
        echo "  UDP ${DNS_PORT} 未监听"

    ss -ltnp 2>/dev/null | grep -E ":${DNS_PORT}([[:space:]]|$)" || \
        echo "  TCP ${DNS_PORT} 未监听"

    echo
    echo "=== 日志 ==="
    echo "  $LOG_FILE"
}

# ============================================================================
# 入口
# ============================================================================
case "$1" in
    enable|"")
        first_setup
        start_daemon
        ;;

    disable)
        stop_daemon
        stop_all
        ;;

    daemon)
        run_daemon
        ;;

    status)
        show_status
        ;;

    *)
        echo "用法: $0 {enable|disable|status|daemon} [DNS_PORT]"
        exit 1
        ;;
esac