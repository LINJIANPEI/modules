
#!/system/bin/sh
# ============================================================================
# /data/adb/modules/Linlin/scripts/dns.sh
# IPv4 DNS REDIRECT + IPv6 DNS REDIRECT/DROP
# IPv4/IPv6 DoT(853) + DoQ(853) + QUIC/DoH3(UDP443) blocking
# ============================================================================

source /data/adb/modules/Linlin/fun.conf
mkdir -p "${log_dir}" 2>/dev/null

LOG_FILE="${log_dir}/dns.log"
CONF_FILE="/data/adb/modules/Linlin/fun.conf"
CONFIG_FILE="/data/adb/modules/Linlin/config.conf"
IPV6_STATE_FILE="/data/adb/modules/Linlin/ipv6_stack_state"

# AdGuardHome 配置
AGH_CONF="/data/adb/modules/Linlin/conf/AdGuardHome.yaml"
YAMLCI_BIN="/data/adb/modules/Linlin/bin/yamlcli"

exec 2>>"$LOG_FILE" 2>/dev/null || true

# ============================================================================
# 变量兜底
# ============================================================================
: "${uid:=root}"
: "${gid:=net_raw}"
: "${redir_port:=5591}"
: "${block_ipv6:=$(grep '^block_ipv6=' "$CONFIG_FILE" 2>/dev/null | cut -d'=' -f2 | tr -d '"')}"
: "${block_ipv6:=false}"
block_ipv6_dns="$block_ipv6"
: "${daemon_interval:=15}"
: "${dns_state_port:=}"
: "${DNS_PORT_ENV:=}"

# ============================================================================
# fun.conf 状态读写
# ============================================================================
conf_set() {
    _k="$1"
    _v="$2"

    [ -f "$CONF_FILE" ] || return 1

    [ -n "$(tail -c 1 "$CONF_FILE" 2>/dev/null)" ] && echo "" >> "$CONF_FILE"

    sed -i "/^${_k}=/d" "$CONF_FILE" 2>/dev/null
    printf '%s=%s\n' "$_k" "$_v" >> "$CONF_FILE"

    return 0
}

conf_unset() {
    _k="$1"

    [ -f "$CONF_FILE" ] || return 1
    grep -q "^${_k}=" "$CONF_FILE" 2>/dev/null || return 0

    sed -i "/^${_k}=/d" "$CONF_FILE" 2>/dev/null
    return 0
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
CHAIN6="REDIRECT_DNS6"
CHAIN_BLK6="BLOCK_DNS6"
CHAIN_BLK="BLOCK_ENC_DNS"

# IPv6 测试链使用独立名称
LL6_TEST_FILTER="LL6_DNS_CAP_TEST"
LL6_TEST_NAT="LL6_DNS_NAT_TEST"

# ============================================================================
# IPv6 能力状态
# ============================================================================
IPV6_CMD_OK=false
IPV6_NAT_OK=false
IPV6_FILTER_OK=false
IPV6_MODE=""

BLOCK4_ACT=""
BLOCK6_ACT=""

# ============================================================================
# IPv6 网络栈禁用 / 恢复
# ============================================================================
block_ipv6_stack() {
    _reason="${1:-未指定原因}"

    log Warn "${_reason} → 尝试禁用 IPv6 网络栈兜底" "$LOG_FILE"

    _all=$(cat /proc/sys/net/ipv6/conf/all/disable_ipv6 2>/dev/null)
    _default=$(cat /proc/sys/net/ipv6/conf/default/disable_ipv6 2>/dev/null)

    # 只接受有效的原始状态
    case "$_all" in
        0|1) ;;
        *)
            log Warn "无法读取有效的 IPv6 all 原始状态，拒绝保存错误状态" "$LOG_FILE"
            return 1
            ;;
    esac

    case "$_default" in
        0|1) ;;
        *)
            log Warn "无法读取有效的 IPv6 default 原始状态，拒绝保存错误状态" "$LOG_FILE"
            return 1
            ;;
    esac

    # 只在第一次禁用前保存原始状态
    if [ ! -f "$IPV6_STATE_FILE" ]; then
        mkdir -p "${IPV6_STATE_FILE%/*}" 2>/dev/null

        {
            printf 'all=%s\n' "$_all"
            printf 'default=%s\n' "$_default"
        } > "$IPV6_STATE_FILE" 2>/dev/null

        if [ ! -s "$IPV6_STATE_FILE" ]; then
            log Warn "IPv6 原始状态保存失败" "$LOG_FILE"
            return 1
        fi
    fi

    _ok=false

    if [ -w /proc/sys/net/ipv6/conf/all/disable_ipv6 ]; then
        echo 1 > /proc/sys/net/ipv6/conf/all/disable_ipv6 2>/dev/null
    fi

    if [ -w /proc/sys/net/ipv6/conf/default/disable_ipv6 ]; then
        echo 1 > /proc/sys/net/ipv6/conf/default/disable_ipv6 2>/dev/null
    fi

    _cur_all=$(cat /proc/sys/net/ipv6/conf/all/disable_ipv6 2>/dev/null)
    _cur_default=$(cat /proc/sys/net/ipv6/conf/default/disable_ipv6 2>/dev/null)

    [ "$_cur_all" = "1" ] && [ "$_cur_default" = "1" ] && _ok=true

    if [ "$_ok" != "true" ] && command -v sysctl >/dev/null 2>&1; then
        sysctl -w net.ipv6.conf.all.disable_ipv6=1 >/dev/null 2>&1
        sysctl -w net.ipv6.conf.default.disable_ipv6=1 >/dev/null 2>&1

        _cur_all=$(cat /proc/sys/net/ipv6/conf/all/disable_ipv6 2>/dev/null)
        _cur_default=$(cat /proc/sys/net/ipv6/conf/default/disable_ipv6 2>/dev/null)

        [ "$_cur_all" = "1" ] && [ "$_cur_default" = "1" ] && _ok=true
    fi

    if [ "$_ok" = "true" ]; then
        log Warn "IPv6 网络栈已禁用并通过校验" "$LOG_FILE"
        return 0
    fi

    log Warn "严重：IPv6 网络栈禁用失败，IPv6 DNS 仍可能泄漏" "$LOG_FILE"
    return 1
}

unblock_ipv6_stack() {
    # 没有本脚本保存的状态，不擅自开启 IPv6
    [ -f "$IPV6_STATE_FILE" ] || return 0

    _old_all=$(sed -n 's/^all=//p' "$IPV6_STATE_FILE" 2>/dev/null | head -n 1)
    _old_default=$(sed -n 's/^default=//p' "$IPV6_STATE_FILE" 2>/dev/null | head -n 1)

    # 状态文件异常时不擅自恢复
    case "$_old_all" in
        0|1) ;;
        *)
            log Warn "IPv6 状态文件 all 值无效，保留状态文件，不执行恢复" "$LOG_FILE"
            return 1
            ;;
    esac

    case "$_old_default" in
        0|1) ;;
        *)
            log Warn "IPv6 状态文件 default 值无效，保留状态文件，不执行恢复" "$LOG_FILE"
            return 1
            ;;
    esac

    if [ -w /proc/sys/net/ipv6/conf/all/disable_ipv6 ]; then
        echo "$_old_all" > /proc/sys/net/ipv6/conf/all/disable_ipv6 2>/dev/null
    fi

    if [ -w /proc/sys/net/ipv6/conf/default/disable_ipv6 ]; then
        echo "$_old_default" > /proc/sys/net/ipv6/conf/default/disable_ipv6 2>/dev/null
    fi

    _cur_all=$(cat /proc/sys/net/ipv6/conf/all/disable_ipv6 2>/dev/null)
    _cur_default=$(cat /proc/sys/net/ipv6/conf/default/disable_ipv6 2>/dev/null)

    if [ "$_cur_all" = "$_old_all" ] &&
       [ "$_cur_default" = "$_old_default" ]; then
        rm -f "$IPV6_STATE_FILE"
        log Info "IPv6 已恢复原始状态（all=$_old_all，default=$_old_default）" "$LOG_FILE"
        return 0
    fi

    if command -v sysctl >/dev/null 2>&1; then
        sysctl -w "net.ipv6.conf.all.disable_ipv6=$_old_all" >/dev/null 2>&1
        sysctl -w "net.ipv6.conf.default.disable_ipv6=$_old_default" >/dev/null 2>&1
    fi

    _cur_all=$(cat /proc/sys/net/ipv6/conf/all/disable_ipv6 2>/dev/null)
    _cur_default=$(cat /proc/sys/net/ipv6/conf/default/disable_ipv6 2>/dev/null)

    if [ "$_cur_all" = "$_old_all" ] &&
       [ "$_cur_default" = "$_old_default" ]; then
        rm -f "$IPV6_STATE_FILE"
        log Info "IPv6 已恢复原始状态" "$LOG_FILE"
        return 0
    fi

    log Warn "IPv6 恢复失败，状态文件保留" "$LOG_FILE"
    return 1
}

# ============================================================================
# AdGuardHome IPv6 监听同步
#
# 只有同时满足以下条件才添加 ::1：
# 1. IPv6 DNS 最终模式为 REDIRECT
# 2. IPv6 DNS 规则部署成功
# 3. block_ipv6=false
# 4. IPv6 网络栈实际启用
#
# 其他情况只保留 127.0.0.1
# ============================================================================
update_agh_bind_hosts() {
    [ -f "$AGH_CONF" ] || {
        log Warn "AGH 配置文件不存在，跳过 IPv6 监听同步：$AGH_CONF" "$LOG_FILE"
        return 1
    }

    [ -x "$YAMLCI_BIN" ] || {
        log Warn "yamlcli 不存在或不可执行，跳过 AGH IPv6 监听同步" "$LOG_FILE"
        return 1
    }

    _want_ipv6=false

    _all=$(cat /proc/sys/net/ipv6/conf/all/disable_ipv6 2>/dev/null)
    _default=$(cat /proc/sys/net/ipv6/conf/default/disable_ipv6 2>/dev/null)

    if [ "$IPV6_MODE" = "redirect" ] &&
       [ "$IPV6_CMD_OK" = "true" ] &&
       [ "$block_ipv6_dns" != "true" ] &&
       [ "$_all" = "0" ] &&
       [ "$_default" = "0" ]; then
        _want_ipv6=true
    fi

    _current=$("$YAMLCI_BIN" -f "$AGH_CONF" get 'dns.bind_hosts' 2>/dev/null)

    if [ "$_want_ipv6" = "true" ]; then
        if echo "$_current" | grep -q '::1'; then
            return 0
        fi

        log Info "IPv6 DNS REDIRECT 已生效，添加 AGH ::1 监听" "$LOG_FILE"

        if "$YAMLCI_BIN" -f "$AGH_CONF" set \
            'dns.bind_hosts' '["127.0.0.1", "::1"]' >/dev/null 2>&1; then
            log Info "AGH IPv6 监听已添加" "$LOG_FILE"
            return 0
        fi

        log Warn "AGH IPv6 监听同步失败" "$LOG_FILE"
        return 1
    fi

    if echo "$_current" | grep -q '::1'; then
        log Info "IPv6 DNS 未使用 REDIRECT，移除 AGH ::1 监听" "$LOG_FILE"

        if "$YAMLCI_BIN" -f "$AGH_CONF" set \
            'dns.bind_hosts' '["127.0.0.1"]' >/dev/null 2>&1; then
            log Info "AGH IPv6 监听已移除" "$LOG_FILE"
            return 0
        fi

        log Warn "AGH IPv6 监听移除失败" "$LOG_FILE"
        return 1
    fi

    return 0
}

# ============================================================================
# IPv6 能力探测
# 同时检测 UDP/TCP 53 的 filter DROP 和 nat REDIRECT
# ============================================================================
detect_ipv6() {
    IPV6_CMD_OK=false
    IPV6_NAT_OK=false
    IPV6_FILTER_OK=false
    IPV6_MODE=""

    if ! command -v ip6tables >/dev/null 2>&1; then
        log Warn "ip6tables 不存在，IPv6 防火墙不可用" "$LOG_FILE"
        block_ipv6_stack "ip6tables 不可用，无法保护 IPv6 DNS"
        return 1
    fi

    _tf="$LL6_TEST_FILTER"
    _tn="$LL6_TEST_NAT"

    # 清理本脚本遗留测试链
    ip6tables -w 2 -t filter -D OUTPUT -j "$_tf" 2>/dev/null
    ip6tables -w 2 -t filter -F "$_tf" 2>/dev/null
    ip6tables -w 2 -t filter -X "$_tf" 2>/dev/null

    ip6tables -w 2 -t nat -D OUTPUT -j "$_tn" 2>/dev/null
    ip6tables -w 2 -t nat -F "$_tn" 2>/dev/null
    ip6tables -w 2 -t nat -X "$_tn" 2>/dev/null

    # ------------------------------------------------------------------------
    # 1. filter / DROP：UDP 53 + TCP 53
    # ------------------------------------------------------------------------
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

    # ------------------------------------------------------------------------
    # 2. nat / REDIRECT：UDP 53 + TCP 53
    # ------------------------------------------------------------------------
    if ip6tables -w 2 -t nat -N "$_tn" 2>/dev/null ||
       ip6tables -w 2 -t nat -L "$_tn" >/dev/null 2>&1; then

        ip6tables -w 2 -t nat -F "$_tn" 2>/dev/null

        if ip6tables -w 2 -t nat -A "$_tn" \
            -p udp --dport 53 -j REDIRECT --to-ports 65534 2>/dev/null &&
           ip6tables -w 2 -t nat -A "$_tn" \
            -p tcp --dport 53 -j REDIRECT --to-ports 65534 2>/dev/null &&
           ip6tables -w 2 -t nat -C "$_tn" \
            -p udp --dport 53 -j REDIRECT --to-ports 65534 2>/dev/null &&
           ip6tables -w 2 -t nat -C "$_tn" \
            -p tcp --dport 53 -j REDIRECT --to-ports 65534 2>/dev/null; then
            IPV6_NAT_OK=true
        fi
    fi

    ip6tables -w 2 -t nat -F "$_tn" 2>/dev/null
    ip6tables -w 2 -t nat -X "$_tn" 2>/dev/null

    # ------------------------------------------------------------------------
    # 3. 根据 block_ipv6 策略选择模式
    # ------------------------------------------------------------------------
    if [ "$block_ipv6_dns" = "true" ]; then
        if [ "$IPV6_FILTER_OK" = "true" ]; then
            IPV6_MODE="drop"
            IPV6_CMD_OK=true
            log Info "block_ipv6=true：filter DROP 可用，保留 IPv6 栈" "$LOG_FILE"
        else
            log Warn "block_ipv6=true：filter DROP 不可用" "$LOG_FILE"
        fi
    else
        if [ "$IPV6_NAT_OK" = "true" ]; then
            IPV6_MODE="redirect"
            IPV6_CMD_OK=true
            log Info "block_ipv6=false：nat REDIRECT 可用" "$LOG_FILE"
        elif [ "$IPV6_FILTER_OK" = "true" ]; then
            IPV6_MODE="drop"
            IPV6_CMD_OK=true
            log Warn "IPv6 nat REDIRECT 不可用，降级 filter DROP" "$LOG_FILE"
        else
            log Warn "IPv6 nat 和 filter 均不可用" "$LOG_FILE"
        fi
    fi

    # 两种 DNS 防护能力都失败才禁用 IPv6 栈
    if [ "$IPV6_CMD_OK" != "true" ]; then
        block_ipv6_stack "IPv6 DNS 防护能力检测失败"
        return 1
    fi

    log Info "IPv6 能力：filter=$IPV6_FILTER_OK nat=$IPV6_NAT_OK mode=$IPV6_MODE" "$LOG_FILE"
    return 0
}

# ============================================================================
# DNS 53：IPv4 REDIRECT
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
# DNS 53：IPv6 REDIRECT
# ============================================================================
rebuild_dns6() {
    ip6tables -w 2 -t nat -N "$CHAIN6" 2>/dev/null
    ip6tables -w 2 -t nat -F "$CHAIN6" || return 1

    ip6tables -w 2 -t nat -C OUTPUT -j "$CHAIN6" 2>/dev/null || \
        ip6tables -w 2 -t nat -I OUTPUT 1 -j "$CHAIN6" || return 1

    ip6tables -w 2 -t nat -A "$CHAIN6" \
        -m owner --uid-owner "${uid}" --gid-owner "${gid}" -j RETURN || return 1

    for s in ${ignore_dest_list}; do
        case "$s" in
            *:*) ip6tables -w 2 -t nat -A "$CHAIN6" -d "$s" -j RETURN || return 1 ;;
        esac
    done

    for s in ${ignore_src_list}; do
        case "$s" in
            *:*) ip6tables -w 2 -t nat -A "$CHAIN6" -s "$s" -j RETURN || return 1 ;;
        esac
    done

    ip6tables -w 2 -t nat -A "$CHAIN6" \
        -p udp --dport 53 -j REDIRECT --to-ports "$DNS_PORT" || return 1

    ip6tables -w 2 -t nat -A "$CHAIN6" \
        -p tcp --dport 53 -j REDIRECT --to-ports "$DNS_PORT" || return 1

    ip6tables -w 2 -t nat -C OUTPUT -j "$CHAIN6" 2>/dev/null || return 1
    ip6tables -w 2 -t nat -C "$CHAIN6" \
        -p udp --dport 53 -j REDIRECT --to-ports "$DNS_PORT" 2>/dev/null || return 1
    ip6tables -w 2 -t nat -C "$CHAIN6" \
        -p tcp --dport 53 -j REDIRECT --to-ports "$DNS_PORT" 2>/dev/null || return 1

    return 0
}

# ============================================================================
# DNS 53：IPv6 DROP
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
_clear_dns6() {
    ip6tables -w 2 -t nat -D OUTPUT -j "$CHAIN6" 2>/dev/null
    ip6tables -w 2 -t nat -F "$CHAIN6" 2>/dev/null
    ip6tables -w 2 -t nat -X "$CHAIN6" 2>/dev/null
}

_clear_dns6_blk() {
    ip6tables -w 2 -t filter -D OUTPUT -j "$CHAIN_BLK6" 2>/dev/null
    ip6tables -w 2 -t filter -F "$CHAIN_BLK6" 2>/dev/null
    ip6tables -w 2 -t filter -X "$CHAIN_BLK6" 2>/dev/null
}

# ============================================================================
# 应用 IPv6 DNS 规则
# ============================================================================
apply_ipv6_dns() {
    case "$IPV6_MODE" in
        drop)
            if rebuild_dns6_block; then
                _clear_dns6
                log Info "IPv6 DNS 已 filter DROP（校验通过）" "$LOG_FILE"
                return 0
            fi

            log Warn "IPv6 filter DROP 建立或校验失败" "$LOG_FILE"
            ;;

        redirect)
            if rebuild_dns6; then
                _clear_dns6_blk
                log Info "IPv6 DNS 已 nat REDIRECT（校验通过）" "$LOG_FILE"
                return 0
            fi

            log Warn "IPv6 nat REDIRECT 建立或校验失败，尝试 filter DROP" "$LOG_FILE"

            if [ "$IPV6_FILTER_OK" = "true" ]; then
                if rebuild_dns6_block; then
                    IPV6_MODE="drop"
                    _clear_dns6
                    log Warn "IPv6 DNS 已降级 filter DROP" "$LOG_FILE"
                    return 0
                fi
            fi
            ;;
        *)
            log Warn "IPV6_MODE 为空，无法应用 IPv6 DNS 规则" "$LOG_FILE"
            ;;
    esac

    _clear_dns6
    _clear_dns6_blk

    block_ipv6_stack "IPv6 DNS 规则建立失败，禁用 IPv6 栈兜底"
    IPV6_MODE=""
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
    log Info "重建规则（DNS_PORT=$DNS_PORT，block_ipv6=$block_ipv6_dns）" "$LOG_FILE"

    BLOCK4_ACT=""
    BLOCK6_ACT=""

    detect_ipv6

    # IPv4 DNS 始终部署
    if rebuild_dns4; then
        log Info "IPv4 DNS REDIRECT 规则已部署" "$LOG_FILE"
    else
        log Warn "IPv4 DNS REDIRECT 规则部署失败" "$LOG_FILE"
    fi

    # IPv6 DNS
    if [ "$IPV6_CMD_OK" = "true" ]; then
        if apply_ipv6_dns; then
            if rebuild_block6; then
                log Info "IPv6 DNS=$IPV6_MODE，853/UDP443=$BLOCK6_ACT（校验通过）" "$LOG_FILE"
            else
                log Warn "IPv6 853/UDP443 规则建立或校验失败，DoT/DoQ/DoH3 可能绕过" "$LOG_FILE"
            fi

            # DNS 规则成功后才恢复之前由脚本禁用的 IPv6
            unblock_ipv6_stack
        else
            _cur=$(cat /proc/sys/net/ipv6/conf/all/disable_ipv6 2>/dev/null)

            if [ "$_cur" != "1" ]; then
                log Warn "严重：IPv6 DNS 规则失败且 IPv6 栈禁用未生效，存在 DNS 泄漏风险" "$LOG_FILE"
            else
                log Warn "IPv6 DNS 规则失败，IPv6 栈已禁用兜底" "$LOG_FILE"
            fi

            IPV6_CMD_OK=false
        fi
    else
        log Warn "IPv6 DNS 防护不可用，跳过 IPv6 规则" "$LOG_FILE"
    fi

    # IPv4 加密 DNS / QUIC 阻断
    if rebuild_block4; then
        log Info "IPv4 853/UDP443=$BLOCK4_ACT（校验通过）" "$LOG_FILE"
    else
        log Warn "IPv4 853/UDP443 规则建立或校验失败，DoT/DoQ/DoH3 可能绕过" "$LOG_FILE"
    fi

    # IPv6 加密 DNS / QUIC 阻断仅在 IPv6 DNS 防护模式有效时部署
    if [ "$IPV6_CMD_OK" = "true" ]; then
        if rebuild_block6; then
            log Info "IPv6 853/UDP443=$BLOCK6_ACT（校验通过）" "$LOG_FILE"
        else
            log Warn "IPv6 853/UDP443 规则建立或校验失败，DoT/DoQ/DoH3 可能绕过" "$LOG_FILE"
        fi
    fi

    # 最后根据实际生效状态同步 AGH
    update_agh_bind_hosts
}

# ============================================================================
# 忽略地址计数
# ============================================================================
_count_ignore4() {
    _ci_n=0

    for _ci_s in ${ignore_dest_list} ${ignore_src_list}; do
        case "$_ci_s" in
            *:*) ;;
            *) _ci_n=$((_ci_n+1)) ;;
        esac
    done

    echo "$_ci_n"
}

_count_ignore6() {
    _ci_n=0

    for _ci_s in ${ignore_dest_list} ${ignore_src_list}; do
        case "$_ci_s" in
            *:*) _ci_n=$((_ci_n+1)) ;;
        esac
    done

    echo "$_ci_n"
}

# ============================================================================
# 检查加密 DNS 规则
# ============================================================================
_check_enc4() {
    _t=false
    _u=false
    _q=false

    iptables -w 2 -t filter -C "$CHAIN_BLK" \
        -p tcp --dport 853 -j DROP 2>/dev/null && _t=true
    iptables -w 2 -t filter -C "$CHAIN_BLK" \
        -p tcp --dport 853 -j REJECT 2>/dev/null && _t=true

    iptables -w 2 -t filter -C "$CHAIN_BLK" \
        -p udp --dport 853 -j DROP 2>/dev/null && _u=true
    iptables -w 2 -t filter -C "$CHAIN_BLK" \
        -p udp --dport 853 -j REJECT \
        --reject-with icmp-port-unreachable 2>/dev/null && _u=true

    iptables -w 2 -t filter -C "$CHAIN_BLK" \
        -p udp --dport 443 -j DROP 2>/dev/null && _q=true
    iptables -w 2 -t filter -C "$CHAIN_BLK" \
        -p udp --dport 443 -j REJECT \
        --reject-with icmp-port-unreachable 2>/dev/null && _q=true

    [ "$_t" = "true" ] && [ "$_u" = "true" ] && [ "$_q" = "true" ]
}

_check_enc6() {
    _t=false
    _u=false
    _q=false

    ip6tables -w 2 -t filter -C "$CHAIN_BLK" \
        -p tcp --dport 853 -j DROP 2>/dev/null && _t=true
    ip6tables -w 2 -t filter -C "$CHAIN_BLK" \
        -p tcp --dport 853 -j REJECT 2>/dev/null && _t=true

    ip6tables -w 2 -t filter -C "$CHAIN_BLK" \
        -p udp --dport 853 -j DROP 2>/dev/null && _u=true
    ip6tables -w 2 -t filter -C "$CHAIN_BLK" \
        -p udp --dport 853 -j REJECT \
        --reject-with icmp6-port-unreachable 2>/dev/null && _u=true

    ip6tables -w 2 -t filter -C "$CHAIN_BLK" \
        -p udp --dport 443 -j DROP 2>/dev/null && _q=true
    ip6tables -w 2 -t filter -C "$CHAIN_BLK" \
        -p udp --dport 443 -j REJECT \
        --reject-with icmp6-port-unreachable 2>/dev/null && _q=true

    [ "$_t" = "true" ] && [ "$_u" = "true" ] && [ "$_q" = "true" ]
}

# ============================================================================
# 守护：规则检查
# ============================================================================
check_rules() {
    _ok=true

    # IPv4 DNS
    iptables -w 2 -t nat -C OUTPUT -j "$CHAIN4" 2>/dev/null || _ok=false

    iptables -w 2 -t nat -C "$CHAIN4" \
        -p udp --dport 53 -j REDIRECT --to-ports "$DNS_PORT" 2>/dev/null || _ok=false

    iptables -w 2 -t nat -C "$CHAIN4" \
        -p tcp --dport 53 -j REDIRECT --to-ports "$DNS_PORT" 2>/dev/null || _ok=false

    _i4=$(_count_ignore4)
    _exp4=$((1 + _i4 + 2))
    _act4=$(iptables -w 2 -t nat -S "$CHAIN4" 2>/dev/null | grep -c '^-A')
    [ "$_act4" = "$_exp4" ] || _ok=false

    # IPv4 加密 DNS
    iptables -w 2 -t filter -C OUTPUT -j "$CHAIN_BLK" 2>/dev/null || _ok=false
    _check_enc4 || _ok=false

    _actb4=$(iptables -w 2 -t filter -S "$CHAIN_BLK" 2>/dev/null | grep -c '^-A')
    [ "$_actb4" = "4" ] || _ok=false

    # IPv6
    if [ "$IPV6_CMD_OK" = "true" ]; then
        case "$IPV6_MODE" in
            redirect)
                ip6tables -w 2 -t nat -C OUTPUT -j "$CHAIN6" 2>/dev/null || _ok=false

                ip6tables -w 2 -t nat -C "$CHAIN6" \
                    -p udp --dport 53 -j REDIRECT --to-ports "$DNS_PORT" 2>/dev/null || _ok=false

                ip6tables -w 2 -t nat -C "$CHAIN6" \
                    -p tcp --dport 53 -j REDIRECT --to-ports "$DNS_PORT" 2>/dev/null || _ok=false

                _i6=$(_count_ignore6)
                _exp6=$((1 + _i6 + 2))
                _act6=$(ip6tables -w 2 -t nat -S "$CHAIN6" 2>/dev/null | grep -c '^-A')
                [ "$_act6" = "$_exp6" ] || _ok=false
                ;;

            drop)
                ip6tables -w 2 -t filter -C OUTPUT -j "$CHAIN_BLK6" 2>/dev/null || _ok=false

                ip6tables -w 2 -t filter -C "$CHAIN_BLK6" \
                    -p udp --dport 53 -j DROP 2>/dev/null || _ok=false

                ip6tables -w 2 -t filter -C "$CHAIN_BLK6" \
                    -p tcp --dport 53 -j DROP 2>/dev/null || _ok=false

                _actb6d=$(ip6tables -w 2 -t filter -S "$CHAIN_BLK6" 2>/dev/null | grep -c '^-A')
                [ "$_actb6d" = "3" ] || _ok=false
                ;;

            *)
                _ok=false
                ;;
        esac

        # IPv6 加密 DNS
        ip6tables -w 2 -t filter -C OUTPUT -j "$CHAIN_BLK" 2>/dev/null || _ok=false
        _check_enc6 || _ok=false

        _actb6=$(ip6tables -w 2 -t filter -S "$CHAIN_BLK" 2>/dev/null | grep -c '^-A')
        [ "$_actb6" = "4" ] || _ok=false
    fi

    [ "$_ok" = "true" ]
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

    _fail=0
    _prev_blk6="$block_ipv6_dns"

    while true; do
        if [ -f "$CONF_FILE" ]; then
            . "$CONF_FILE" 2>/dev/null

            : "${uid:=root}"
            : "${gid:=net_raw}"
            : "${redir_port:=5591}"

            : "${block_ipv6:=$(grep '^block_ipv6=' "$CONFIG_FILE" 2>/dev/null | cut -d'=' -f2 | tr -d '"')}"
            : "${block_ipv6:=false}"

            block_ipv6_dns="$block_ipv6"

            : "${daemon_interval:=15}"

            case "$daemon_interval" in
                ''|*[!0-9]*) daemon_interval=15 ;;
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

        if [ "$block_ipv6_dns" != "$_prev_blk6" ]; then
            log Info "block_ipv6 变更（$_prev_blk6 → $block_ipv6_dns）" "$LOG_FILE"
            _prev_blk6="$block_ipv6_dns"
            _need_rebuild=true
        fi

        if [ "$_need_rebuild" = "true" ]; then
            rebuild_all
            _fail=0
            sleep "$daemon_interval"
            continue
        fi

        if check_rules; then
            _fail=0
            sleep "$daemon_interval"
        else
            log Warn "检测到规则缺失或异常，开始重建" "$LOG_FILE"

            rebuild_all

            if check_rules; then
                _fail=0
                log Info "规则重建成功" "$LOG_FILE"
                sleep "$daemon_interval"
            else
                _fail=$((_fail + 1))
                _sleep=$((daemon_interval * _fail))
                [ "$_sleep" -gt 60 ] && _sleep=60

                log Warn "重建后仍异常（连续 $_fail 次），${_sleep}s 后重试" "$LOG_FILE"
                sleep "$_sleep"
            fi
        fi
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

    # 不固定导出 DNS_PORT_ENV，让 daemon 能跟随 fun.conf 状态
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

    [ "$(settings get global private_dns_mode)" != "off" ] && \
        settings put global private_dns_mode off

    settings put global private_dns_specifier ""

    # 不再强制开启/关闭 IPv6
    # IPv6 是否保留由 detect_ipv6 + apply_ipv6_dns 统一决定
    log Info "IPv6 状态交由防火墙能力检测和 DNS 规则部署决定" "$LOG_FILE"

    # 记录端口状态，供 daemon 跟随
    conf_set dns_state_port "$DNS_PORT"
    dns_state_port="$DNS_PORT"

    # 检查是否首次部署
    _need_reload=false

    iptables -w 2 -t nat -S "$CHAIN4" >/dev/null 2>&1 || _need_reload=true

    rebuild_all

    if [ "$_need_reload" = "true" ]; then
        log Info "首次部署规则，执行飞行模式重载" "$LOG_FILE"

        for s in 1 0; do
            settings put global airplane_mode_on "$s"
            am broadcast -a android.intent.action.AIRPLANE_MODE >/dev/null 2>&1
        done
    else
        log Info "规则已存在，跳过飞行模式重载" "$LOG_FILE"
    fi

    log Info "部署完成" "$LOG_FILE"
}

# ============================================================================
# 清理
# ============================================================================
stop_all() {
    log Info "清理 DNS 防火墙规则" "$LOG_FILE"

    # 恢复本脚本曾经修改过的 IPv6 状态
    unblock_ipv6_stack

    conf_unset dns_state_port
    dns_state_port=""

    # IPv4 DNS
    iptables -w 2 -t nat -D OUTPUT -j "$CHAIN4" 2>/dev/null
    iptables -w 2 -t nat -F "$CHAIN4" 2>/dev/null
    iptables -w 2 -t nat -X "$CHAIN4" 2>/dev/null

    # IPv4 加密 DNS
    iptables -w 2 -t filter -D OUTPUT -j "$CHAIN_BLK" 2>/dev/null
    iptables -w 2 -t filter -F "$CHAIN_BLK" 2>/dev/null
    iptables -w 2 -t filter -X "$CHAIN_BLK" 2>/dev/null

    # IPv6 DNS
    if command -v ip6tables >/dev/null 2>&1; then
        _clear_dns6
        _clear_dns6_blk

        # IPv6 加密 DNS
        ip6tables -w 2 -t filter -D OUTPUT -j "$CHAIN_BLK" 2>/dev/null
        ip6tables -w 2 -t filter -F "$CHAIN_BLK" 2>/dev/null
        ip6tables -w 2 -t filter -X "$CHAIN_BLK" 2>/dev/null
    else
        log Warn "ip6tables 不存在，跳过 IPv6 规则清理" "$LOG_FILE"
    fi

    # 停用 DNS 重定向后，不再保留 AGH 的 ::1 监听
    IPV6_MODE=""
    IPV6_CMD_OK=false
    update_agh_bind_hosts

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
    echo "  block_ipv6     : ${block_ipv6_dns}"

    if command -v ip6tables >/dev/null 2>&1; then
        echo "  ip6tables      : 存在"

        ip6tables -w 2 -t filter -L >/dev/null 2>&1 \
            && echo "  filter 表      : 可读取" \
            || echo "  filter 表      : 不可用"

        ip6tables -w 2 -t nat -L >/dev/null 2>&1 \
            && echo "  nat 表         : 可读取" \
            || echo "  nat 表         : 不可用"
    else
        echo "  ip6tables      : 不存在"
    fi

    echo "  disable_ipv6   : $(cat /proc/sys/net/ipv6/conf/all/disable_ipv6 2>/dev/null)"
    echo "  default_ipv6   : $(cat /proc/sys/net/ipv6/conf/default/disable_ipv6 2>/dev/null)"
    echo "  IPv6 状态备份  : $([ -f "$IPV6_STATE_FILE" ] && echo 存在 || echo 不存在)"
    echo

    echo "=== DNS IPv4 ==="
    iptables -t nat -S "$CHAIN4" 2>/dev/null || echo "  不存在"
    echo

    echo "=== DNS IPv6 REDIRECT ==="
    if command -v ip6tables >/dev/null 2>&1; then
        ip6tables -t nat -S "$CHAIN6" 2>/dev/null || echo "  不存在"
    else
        echo "  ip6tables 不存在"
    fi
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
        ip6tables -t nat -L "$CHAIN6" -n -v 2>/dev/null
        ip6tables -t filter -L "$CHAIN_BLK6" -n -v 2>/dev/null
    fi

    echo
    echo "=== AGH 监听地址 ==="
    "$YAMLCI_BIN" -f "$AGH_CONF" get 'dns.bind_hosts' 2>/dev/null || echo "  无法读取"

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
