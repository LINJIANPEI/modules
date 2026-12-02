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

: "${block_ipv6:=false}"

: "${daemon_interval:=15}"
: "${dns_state_port:=}"
: "${DNS_PORT_ENV:=}"

# IPv6 原始状态（保存在 fun.conf）
: "${IPV6_STATE_SAVED:=false}"
: "${IPV6_ORIGINAL_ALL:=}"
: "${IPV6_ORIGINAL_DEFAULT:=}"

# ============================================================================
# fun.conf 状态写入
# ============================================================================
set_config() {
    local key="$1"
    local value="$2"

    # 如果配置文件不存在，创建它
    if [ ! -f "$CONF_FILE" ]; then
        touch "$CONF_FILE"
        chmod 644 "$CONF_FILE" 2>/dev/null
    fi

    # 如果 key 存在则修改，不存在则添加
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
CHAIN6="REDIRECT_DNS6"
CHAIN_BLK6="BLOCK_DNS6"
CHAIN_BLK="BLOCK_ENC_DNS"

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
# IPv6 网络栈禁用
# 原始状态保存在 fun.conf，不创建独立状态文件
# ============================================================================
block_ipv6_stack() {
    local reason current_all current_default

    reason="${1:-未指定原因}"

    log Warn "${reason} → 尝试禁用 IPv6 网络栈兜底" "$LOG_FILE"

    # 只在第一次禁用前保存原始状态
    if [ "$IPV6_STATE_SAVED" != "true" ]; then

        current_all=$(cat /proc/sys/net/ipv6/conf/all/disable_ipv6 2>/dev/null)
        current_default=$(cat /proc/sys/net/ipv6/conf/default/disable_ipv6 2>/dev/null)

        case "$current_all:$current_default" in
            0:0|0:1|1:0|1:1)
                ;;
            *)
                log Warn "无法读取有效 IPv6 原始状态，拒绝保存错误状态" "$LOG_FILE"
                return 1
                ;;
        esac

        # 保存原始状态到 fun.conf
        set_config IPV6_ORIGINAL_ALL "$current_all" || {
            log Warn "保存 IPv6 all 原始状态失败" "$LOG_FILE"
            return 1
        }

        set_config IPV6_ORIGINAL_DEFAULT "$current_default" || {
            log Warn "保存 IPv6 default 原始状态失败" "$LOG_FILE"
            return 1
        }

        set_config IPV6_STATE_SAVED true || {
            log Warn "保存 IPv6 状态标记失败" "$LOG_FILE"
            return 1
        }

        # 同步当前 Shell 变量
        IPV6_ORIGINAL_ALL="$current_all"
        IPV6_ORIGINAL_DEFAULT="$current_default"
        IPV6_STATE_SAVED=true

        log Info "IPv6 原始状态已保存到 fun.conf（all=$current_all，default=$current_default）" "$LOG_FILE"
    fi

    # 禁用 IPv6
    echo 1 > /proc/sys/net/ipv6/conf/all/disable_ipv6 2>/dev/null
    echo 1 > /proc/sys/net/ipv6/conf/default/disable_ipv6 2>/dev/null

    current_all=$(cat /proc/sys/net/ipv6/conf/all/disable_ipv6 2>/dev/null)
    current_default=$(cat /proc/sys/net/ipv6/conf/default/disable_ipv6 2>/dev/null)

    if [ "$current_all" = "1" ] && [ "$current_default" = "1" ]; then
        log Warn "IPv6 网络栈已禁用并通过校验" "$LOG_FILE"
        return 0
    fi

    # sysctl 备用方式
    if command -v sysctl >/dev/null 2>&1; then
        sysctl -w net.ipv6.conf.all.disable_ipv6=1 >/dev/null 2>&1
        sysctl -w net.ipv6.conf.default.disable_ipv6=1 >/dev/null 2>&1
    fi

    current_all=$(cat /proc/sys/net/ipv6/conf/all/disable_ipv6 2>/dev/null)
    current_default=$(cat /proc/sys/net/ipv6/conf/default/disable_ipv6 2>/dev/null)

    if [ "$current_all" = "1" ] && [ "$current_default" = "1" ]; then
        log Warn "IPv6 网络栈已禁用并通过校验" "$LOG_FILE"
        return 0
    fi

    log Warn "严重：IPv6 网络栈禁用失败，IPv6 DNS 仍可能泄漏" "$LOG_FILE"
    return 1
}

# ============================================================================
# IPv6 网络栈恢复
# 从 fun.conf 读取原始状态
# ============================================================================
unblock_ipv6_stack() {
    local original_all original_default
    local current_all current_default

    # 没有保存状态，不擅自开启 IPv6
    if [ "$IPV6_STATE_SAVED" != "true" ]; then
        log Info "fun.conf 中没有保存的 IPv6 原始状态，跳过恢复" "$LOG_FILE"
        return 0
    fi

    original_all="$IPV6_ORIGINAL_ALL"
    original_default="$IPV6_ORIGINAL_DEFAULT"

    # 验证保存的数据
    case "$original_all:$original_default" in
        0:0|0:1|1:0|1:1)
            ;;
        *)
            log Warn "fun.conf 中的 IPv6 原始状态无效，保留状态，不执行恢复" "$LOG_FILE"
            return 1
            ;;
    esac

    # 恢复原始状态
    echo "$original_all" > /proc/sys/net/ipv6/conf/all/disable_ipv6 2>/dev/null
    echo "$original_default" > /proc/sys/net/ipv6/conf/default/disable_ipv6 2>/dev/null

    current_all=$(cat /proc/sys/net/ipv6/conf/all/disable_ipv6 2>/dev/null)
    current_default=$(cat /proc/sys/net/ipv6/conf/default/disable_ipv6 2>/dev/null)

    # sysctl 备用恢复
    if [ "$current_all" != "$original_all" ] ||
       [ "$current_default" != "$original_default" ]; then

        if command -v sysctl >/dev/null 2>&1; then
            sysctl -w "net.ipv6.conf.all.disable_ipv6=$original_all" >/dev/null 2>&1
            sysctl -w "net.ipv6.conf.default.disable_ipv6=$original_default" >/dev/null 2>&1
        fi
    fi

    # 再次校验
    current_all=$(cat /proc/sys/net/ipv6/conf/all/disable_ipv6 2>/dev/null)
    current_default=$(cat /proc/sys/net/ipv6/conf/default/disable_ipv6 2>/dev/null)

    if [ "$current_all" = "$original_all" ] &&
       [ "$current_default" = "$original_default" ]; then

        # 恢复成功后清除临时状态
        set_config IPV6_STATE_SAVED false
        set_config IPV6_ORIGINAL_ALL ""
        set_config IPV6_ORIGINAL_DEFAULT ""

        IPV6_STATE_SAVED=false
        IPV6_ORIGINAL_ALL=""
        IPV6_ORIGINAL_DEFAULT=""

        log Info "IPv6 已恢复原始状态（all=$original_all，default=$original_default）" "$LOG_FILE"
        return 0
    fi

    log Warn "IPv6 恢复失败，fun.conf 中的原始状态保留" "$LOG_FILE"
    return 1
}

# ============================================================================
# AdGuardHome IPv6 监听同步
# 只根据 IPv6 网络栈实际状态决定 bind_hosts
# ============================================================================
update_agh_bind_hosts() {
    [ -f "$AGH_CONF" ] || {
        log Warn "AGH 配置文件不存在，跳过监听同步：$AGH_CONF" "$LOG_FILE"
        return 1
    }

    [ -x "$YAMLCI_BIN" ] || {
        log Warn "yamlcli 不存在或不可执行，跳过 AGH 监听同步" "$LOG_FILE"
        return 1
    }

    local ipv6_all ipv6_default bind_hosts description current

    ipv6_all=$(cat /proc/sys/net/ipv6/conf/all/disable_ipv6 2>/dev/null)
    ipv6_default=$(cat /proc/sys/net/ipv6/conf/default/disable_ipv6 2>/dev/null)

    if [ "$ipv6_all" = "1" ] || [ "$ipv6_default" = "1" ]; then
        bind_hosts='["127.0.0.1"]'
        description="仅 127.0.0.1"
    elif [ "$ipv6_all" = "0" ] && [ "$ipv6_default" = "0" ]; then
        bind_hosts='["127.0.0.1", "::1"]'
        description="127.0.0.1 和 ::1"
    else
        log Warn "无法确认 IPv6 栈状态（all=$ipv6_all，default=$ipv6_default），跳过 AGH 监听同步" "$LOG_FILE"
        return 1
    fi

    current=$("$YAMLCI_BIN" -f "$AGH_CONF" get 'dns.bind_hosts' 2>/dev/null)

    if [ -z "$current" ]; then
        log Warn "无法读取 AGH dns.bind_hosts，跳过监听同步" "$LOG_FILE"
        return 1
    fi

    if [ "$current" = "$bind_hosts" ]; then
        log Info "AGH 监听地址已经正确：$description" "$LOG_FILE"
        return 0
    fi

    log Info "IPv6 栈状态对应 AGH 监听地址：$description" "$LOG_FILE"

    if "$YAMLCI_BIN" -f "$AGH_CONF" set \
        'dns.bind_hosts' "$bind_hosts" >/dev/null 2>&1; then
        log Info "AGH 监听地址同步成功：$description" "$LOG_FILE"
        return 0
    fi

    log Warn "AGH 监听地址同步失败" "$LOG_FILE"
    return 1
}

# ============================================================================
# IPv6 能力探测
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

    ip6tables -w 2 -t filter -D OUTPUT -j "$_tf" 2>/dev/null
    ip6tables -w 2 -t filter -F "$_tf" 2>/dev/null
    ip6tables -w 2 -t filter -X "$_tf" 2>/dev/null

    ip6tables -w 2 -t nat -D OUTPUT -j "$_tn" 2>/dev/null
    ip6tables -w 2 -t nat -F "$_tn" 2>/dev/null
    ip6tables -w 2 -t nat -X "$_tn" 2>/dev/null

    # filter / DROP：UDP 53 + TCP 53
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

    # nat / REDIRECT：UDP 53 + TCP 53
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

    # 根据 block_ipv6 策略选择模式
    if [ "$block_ipv6" = "true" ]; then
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
    log Info "重建规则（DNS_PORT=$DNS_PORT，block_ipv6=$block_ipv6）" "$LOG_FILE"

    BLOCK4_ACT=""
    BLOCK6_ACT=""

    # 先检测 IPv6 能力
    detect_ipv6

    # 创建防火墙规则之前同步 AGH 监听地址
    update_agh_bind_hosts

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

    # IPv6 加密 DNS / QUIC 阻断
    if [ "$IPV6_CMD_OK" = "true" ]; then
        if rebuild_block6; then
            log Info "IPv6 853/UDP443=$BLOCK6_ACT（校验通过）" "$LOG_FILE"
        else
            log Warn "IPv6 853/UDP443 规则建立或校验失败，DoT/DoQ/DoH3 可能绕过" "$LOG_FILE"
        fi
    fi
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
            *) ;;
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
    _prev_blk6="$block_ipv6"

    while true; do
        if [ -f "$CONF_FILE" ]; then
            . "$CONF_FILE" 2>/dev/null

            : "${uid:=root}"
            : "${gid:=net_raw}"
            : "${redir_port:=5591}"

            : "${block_ipv6:=false}"

            : "${IPV6_STATE_SAVED:=false}"
            : "${IPV6_ORIGINAL_ALL:=}"
            : "${IPV6_ORIGINAL_DEFAULT:=}"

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

        if [ "$block_ipv6" != "$_prev_blk6" ]; then
            log Info "block_ipv6 变更（$_prev_blk6 → $block_ipv6）" "$LOG_FILE"
            _prev_blk6="$block_ipv6"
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

    # 检查是否首次部署
    _need_reload=false

    iptables -w 2 -t nat -S "$CHAIN4" >/dev/null 2>&1 || \
        _need_reload=true

    # ========================================================
    # 第一步：首次部署时，优先重置 Android 网络
    # ========================================================
    if [ "$_need_reload" = "true" ]; then
        log Info "首次部署：先切换飞行模式重置网络" "$LOG_FILE"

        # 开启飞行模式
        settings put global airplane_mode_on 1
        am broadcast -a android.intent.action.AIRPLANE_MODE \
            --ez state true >/dev/null 2>&1

        log Info "飞行模式已开启，等待网络断开" "$LOG_FILE"
        sleep 2

        # 关闭飞行模式
        settings put global airplane_mode_on 0
        am broadcast -a android.intent.action.AIRPLANE_MODE \
            --ez state false >/dev/null 2>&1

        log Info "飞行模式已关闭，等待网络重新初始化" "$LOG_FILE"
        sleep 3
    else
        log Info "DNS 规则已存在，跳过飞行模式重置" "$LOG_FILE"
    fi

    # ========================================================
    # 第二步：关闭 Android 私有 DNS
    # ========================================================
    [ "$(settings get global private_dns_mode)" != "off" ] && \
        settings put global private_dns_mode off

    settings put global private_dns_specifier ""

    log Info "IPv6 状态交由防火墙能力检测和 DNS 规则部署决定" "$LOG_FILE"

    # ========================================================
    # 第三步：记录 DNS 端口状态
    # ========================================================
    set_config dns_state_port "$DNS_PORT"
    dns_state_port="$DNS_PORT"

    # ========================================================
    # 第四步：部署 DNS 防火墙规则
    # ========================================================
    rebuild_all

    log Info "DNS 防火墙规则部署完成" "$LOG_FILE"
}

# ============================================================================
# 清理
# ============================================================================
stop_all() {
    log Info "清理 DNS 防火墙规则" "$LOG_FILE"

    # 恢复本脚本曾经修改过的 IPv6 状态
    unblock_ipv6_stack

    set_config dns_state_port ""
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

    # 停止时不执行 AGH 监听同步
    IPV6_MODE=""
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
    echo "  block_ipv6     : ${block_ipv6}"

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
    echo "  IPv6 状态备份  : $([ "$IPV6_STATE_SAVED" = "true" ] && echo 存在 || echo 不存在)"
    echo "  原始 all 状态  : ${IPV6_ORIGINAL_ALL:-未保存}"
    echo "  原始 default   : ${IPV6_ORIGINAL_DEFAULT:-未保存}"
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