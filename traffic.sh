# 限速脚本，重点应用于阿里云 CDT


#!/usr/bin/env bash

set -euo pipefail

export PATH=/usr/local/sbin:/usr/local/bin:/usr/sbin:/usr/bin:/sbin:/bin
export LC_ALL=C

if [[ $EUID -ne 0 ]]; then
    echo "错误：请使用 root 用户运行。"
    exit 1
fi

if ! command -v apt-get >/dev/null 2>&1; then
    echo "错误：当前系统不支持 apt。"
    exit 1
fi

if ! command -v systemctl >/dev/null 2>&1; then
    echo "错误：当前系统不支持 systemd。"
    exit 1
fi

echo "正在安装依赖..."
apt-get update
apt-get install -y --no-install-recommends iproute2 util-linux

install -d -m 700 /etc/traffic
install -d -m 700 /var/lib/traffic

cat > /usr/local/sbin/traffic <<'SCRIPT'
#!/usr/bin/env bash

set -euo pipefail

export PATH=/usr/local/sbin:/usr/local/bin:/usr/sbin:/usr/bin:/sbin:/bin
export LC_ALL=C

CONF="/etc/traffic/config"
STATE="/var/lib/traffic/state"
LOCK="/var/lib/traffic/lock"
SERVICE="traffic.service"
IFB="ifbtraffic0"

if [[ $EUID -ne 0 ]]; then
    echo "错误：请使用 root 用户运行。"
    exit 1
fi

detect_interface() {
    local dev

    dev=$(ip -4 route show default | awk '
        {for(i=1;i<=NF;i++) if($i=="dev"){print $(i+1);exit}}
    ')

    if [[ -z "$dev" ]]; then
        dev=$(ip -6 route show default | awk '
            {for(i=1;i<=NF;i++) if($i=="dev"){print $(i+1);exit}}
        ')
    fi

    echo "$dev"
}

input_number() {
    local prompt="$1"
    local default="$2"
    local min="$3"
    local max="$4"
    local value

    while true; do
        read -r -p "$prompt [$default]：" value
        value="${value:-$default}"

        if [[ "$value" =~ ^[0-9]+([.][0-9]+)?$ ]] &&
            awk -v n="$value" -v a="$min" -v b="$max" \
                'BEGIN{exit !(n>=a && n<=b)}'; then
            RESULT="$value"
            return
        fi

        echo "输入错误，请输入 $min 至 $max 之间的数字。"
    done
}

input_choice() {
    local prompt="$1"
    local default="$2"
    local max="$3"
    local value

    while true; do
        read -r -p "$prompt [$default]：" value
        value="${value:-$default}"

        if [[ "$value" =~ ^[1-9][0-9]*$ ]] &&
            [[ ${#value} -le 3 ]] &&
            (( value <= max )); then
            RESULT="$value"
            return
        fi

        echo "输入错误，请重新选择。"
    done
}

gib_to_bytes() {
    awk -v n="$1" 'BEGIN{printf "%.0f",n*1073741824}'
}

bytes_to_gib() {
    awk -v n="$1" 'BEGIN{printf "%.4f",n/1073741824}'
}

format_speed() {
    awk -v n="$1" 'BEGIN{
        if(n==0){
            printf "不限速"
        }else if(n>=1000000){
            printf "%g Mbps (%g MB/s)",n/1000000,n/8000000
        }else{
            printf "%g Kbps (%g KB/s)",n/1000,n/8000
        }
    }'
}

input_speed() {
    local name="$1"
    local default_bps="$2"
    local default_unit=1
    local default_value
    local unit
    local factor

    if (( default_bps > 0 && default_bps < 1000000 )); then
        default_unit=2
    fi

    echo "$name"
    echo "1. Mbps"
    echo "2. Kbps"

    input_choice "请选择速度单位" "$default_unit" 2
    unit="$RESULT"

    if [[ "$unit" == 1 ]]; then
        factor=1000000
    else
        factor=1000
    fi

    default_value=$(awk -v n="$default_bps" -v f="$factor" \
        'BEGIN{printf "%.6f",n/f}')

    input_number "请输入速度（0 表示不限速）" \
        "$default_value" 0 1000000

    SPEED=$(awk -v n="$RESULT" -v f="$factor" \
        'BEGIN{printf "%.0f",n*f}')

    echo "设置速度：$(format_speed "$SPEED")"
}

load_config() {
    if [[ ! -f "$CONF" ]]; then
        echo "尚未配置流量管理，请先进行初始化。"
        return 1
    fi

    source "$CONF"
}

read_counters() {
    RX=$(cat "/sys/class/net/$DEV/statistics/rx_bytes")
    TX=$(cat "/sys/class/net/$DEV/statistics/tx_bytes")
    BOOT=$(cat /proc/sys/kernel/random/boot_id)
    IDX=$(cat "/sys/class/net/$DEV/ifindex")
}

cycle_key() {
    local day
    local month

    day=$(date +%-d)
    month=$(date +%Y-%m)

    if (( day < RESET_DAY )); then
        date -d "$(date +%Y-%m-01) -1 month" +%Y-%m
    else
        echo "$month"
    fi
}

save_state() {
    local tmp

    tmp=$(mktemp /var/lib/traffic/state.XXXXXX)

    cat > "$tmp" <<EOF
USED=$USED
LAST_RX=$LAST_RX
LAST_TX=$LAST_TX
LAST_BOOT=$LAST_BOOT
LAST_IDX=$LAST_IDX
LAST_DEV=$LAST_DEV
PERIOD=$PERIOD
EOF

    chmod 600 "$tmp"
    mv -f "$tmp" "$STATE"
}

init_state() {
    read_counters

    USED="${1:-0}"
    LAST_RX="$RX"
    LAST_TX="$TX"
    LAST_BOOT="$BOOT"
    LAST_IDX="$IDX"
    LAST_DEV="$DEV"
    PERIOD=$(cycle_key)

    save_state
}

update_usage() {
    local delta_rx=0
    local delta_tx=0
    local current_period

    if [[ ! -f "$STATE" ]]; then
        init_state 0
        return
    fi

    source "$STATE"
    read_counters

    current_period=$(cycle_key)

    if [[ "$LAST_DEV" != "$DEV" ]]; then
        delta_rx=0
        delta_tx=0

    elif [[ "$BOOT" != "$LAST_BOOT" ||
            "$IDX" != "$LAST_IDX" ]]; then

        delta_rx="$RX"
        delta_tx="$TX"

    else
        if (( RX >= LAST_RX )); then
            delta_rx=$((RX - LAST_RX))
        else
            delta_rx="$RX"
        fi

        if (( TX >= LAST_TX )); then
            delta_tx=$((TX - LAST_TX))
        else
            delta_tx="$TX"
        fi
    fi

    if [[ "$current_period" != "$PERIOD" ]]; then
        USED=0
        PERIOD="$current_period"
    fi

    case "$DIRECTION" in
        1) USED=$((USED + delta_rx)) ;;
        2) USED=$((USED + delta_tx)) ;;
        3) USED=$((USED + delta_rx + delta_tx)) ;;
    esac

    LAST_RX="$RX"
    LAST_TX="$TX"
    LAST_BOOT="$BOOT"
    LAST_IDX="$IDX"
    LAST_DEV="$DEV"

    save_state
}

clear_limit() {
    local dev="$1"

    if [[ -d "/sys/class/net/$dev" ]]; then
        if tc qdisc show dev "$dev" |
            grep -q 'qdisc cake 7a00:'; then

            tc qdisc del dev "$dev" root 2>/dev/null || true
        fi

        if tc qdisc show dev "$dev" |
            grep -q 'qdisc ingress ffff:'; then

            tc filter del dev "$dev" parent ffff: \
                protocol all pref 49150 2>/dev/null || true
        fi
    fi

    if [[ -d "/sys/class/net/$IFB" ]]; then
        ip link del "$IFB" 2>/dev/null || true
    fi

    rm -f /run/traffic-applied
}

apply_limit() {
    local speed="$1"
    local key="$DEV:$speed"

    if [[ -f /run/traffic-applied ]] &&
        [[ "$(cat /run/traffic-applied)" == "$key" ]]; then

        if (( speed == 0 )); then
            return 0
        fi

        if tc qdisc show dev "$DEV" |
            grep -q 'qdisc cake 7a00:' &&
            tc qdisc show dev "$IFB" 2>/dev/null |
            grep -q 'qdisc cake'; then
            return 0
        fi
    fi

    if (( speed == 0 )); then
        clear_limit "$DEV"
        echo "$key" > /run/traffic-applied
        return
    fi

    if command -v modprobe >/dev/null 2>&1; then
        modprobe sch_cake 2>/dev/null || true
        modprobe ifb 2>/dev/null || true
    fi

    if [[ ! -d "/sys/class/net/$IFB" ]]; then
        if ! ip link add "$IFB" type ifb; then
            echo "错误：无法创建 IFB 网卡，可能缺少内核权限。" >&2
            return 1
        fi
    fi

    ip link set "$IFB" up

    if ! tc qdisc replace dev "$DEV" root \
        handle 7a00: cake bandwidth "${speed}bit"; then

        echo "错误：当前系统不支持 CAKE 出站限速。" >&2
        clear_limit "$DEV"
        return 1
    fi

    if ! tc qdisc replace dev "$IFB" root \
        cake bandwidth "${speed}bit"; then

        echo "错误：无法设置入站限速。" >&2
        clear_limit "$DEV"
        return 1
    fi

    if ! tc qdisc show dev "$DEV" |
        grep -q 'qdisc ingress ffff:'; then

        if ! tc qdisc add dev "$DEV" handle ffff: ingress; then
            echo "错误：无法创建入站队列。" >&2
            clear_limit "$DEV"
            return 1
        fi
    fi

    if ! tc filter replace dev "$DEV" parent ffff: \
        protocol all pref 49150 matchall \
        action mirred egress redirect dev "$IFB"; then

        echo "错误：无法设置入站流量重定向。" >&2
        clear_limit "$DEV"
        return 1
    fi

    echo "$key" > /run/traffic-applied
}

current_speed() {
    if (( USED >= QUOTA )); then
        ACTIVE_SPEED="$OVER_SPEED"
    else
        ACTIVE_SPEED="$NORMAL_SPEED"
    fi
}

run_once() {
    (
        flock -x 9

        load_config
        update_usage
        current_speed
        apply_limit "$ACTIVE_SPEED"

    ) 9>"$LOCK"
}

daemon() {
    while true; do
        if ! run_once; then
            echo "流量管理执行失败，稍后重试。" >&2
        fi

        sleep 10
    done
}

configure() {
    local old_dev=""
    local old_used=0
    local old_direction=3
    local old_quota=1073741824000
    local old_normal=1000000000
    local old_over=1000000
    local old_day=1
    local default_dev
    local value
    local confirm

    if [[ -f "$CONF" ]]; then
        load_config

        old_dev="$DEV"
        old_direction="$DIRECTION"
        old_quota="$QUOTA"
        old_normal="$NORMAL_SPEED"
        old_over="$OVER_SPEED"
        old_day="$RESET_DAY"

        (
            flock -x 9
            update_usage
        ) 9>"$LOCK"

        source "$STATE"
        old_used="$USED"
    fi

    default_dev="${old_dev:-$(detect_interface)}"

    echo
    echo "========== 流量管理设置 =========="
    echo

    echo "当前可用网卡："
    ip -br link
    echo

    while true; do
        read -r -p "统计网卡 [$default_dev]：" value
        DEV="${value:-$default_dev}"

        if [[ "$DEV" =~ ^[a-zA-Z0-9_.:-]+$ ]] &&
            [[ "$DEV" != "lo" && "$DEV" != "$IFB" ]] &&
            [[ -d "/sys/class/net/$DEV" ]]; then
            break
        fi

        echo "网卡不存在或不适用，请重新输入。"
    done

    echo
    echo "流量统计方式（阿里云仅统计出站流量）"
    echo "1. 仅入站流量"
    echo "2. 仅出站流量"
    echo "3. 入站 + 出站流量"

    input_choice "请选择" "$old_direction" 3
    DIRECTION="$RESULT"

    echo

    input_number "总流量（GiB）" \
        "$(bytes_to_gib "$old_quota")" 0.0001 100000000

    QUOTA=$(gib_to_bytes "$RESULT")

    input_number "已使用流量（GiB）" \
        "$(bytes_to_gib "$old_used")" 0 100000000

    USED=$(gib_to_bytes "$RESULT")

    echo

    input_choice "每月流量重置日期（1-28日）" \
        "$old_day" 28

    RESET_DAY="$RESULT"

    echo
    input_speed "正常速度设置" "$old_normal"
    NORMAL_SPEED="$SPEED"

    echo
    input_speed "超额速度设置" "$old_over"
    OVER_SPEED="$SPEED"

    echo
    echo "========== 配置确认 =========="
    echo "统计网卡：$DEV"
    echo "总流量：$(bytes_to_gib "$QUOTA") GiB"
    echo "已使用：$(bytes_to_gib "$USED") GiB"
    echo "重置日期：每月 ${RESET_DAY} 日"
    echo "正常速度：$(format_speed "$NORMAL_SPEED")"
    echo "超额速度：$(format_speed "$OVER_SPEED")"
    echo
    echo "注意：限速将替换指定网卡现有的根队列规则。"
    echo "入站和出站分别执行相同的带宽限制。"

    read -r -p "确认保存配置？[Y/n]：" confirm

    if [[ ! "${confirm:-y}" =~ ^[Yy]$ ]]; then
        echo "已取消。"
        return
    fi

    systemctl stop "$SERVICE" 2>/dev/null || true

    (
        flock -x 9

        if [[ -n "$old_dev" ]]; then
            clear_limit "$old_dev"
        fi

        cat > "$CONF" <<EOF
DEV='$DEV'
DIRECTION=$DIRECTION
QUOTA=$QUOTA
RESET_DAY=$RESET_DAY
NORMAL_SPEED=$NORMAL_SPEED
OVER_SPEED=$OVER_SPEED
EOF

        chmod 600 "$CONF"

        init_state "$USED"

    ) 9>"$LOCK"

    systemctl enable --now "$SERVICE"

    echo "配置保存成功，流量管理服务已启动。"

    if ! run_once; then
        echo "警告：限速未成功应用，请检查内核支持。"
    fi
}

show_status() {
    if ! load_config; then
        return
    fi

    (
        flock -x 9

        if systemctl is-active --quiet "$SERVICE"; then
            update_usage
        else
            source "$STATE"
        fi

        local remaining
        local percent
        local direction_text
        local next_reset
        local today

        remaining=$((QUOTA - USED))

        if (( remaining < 0 )); then
            remaining=0
        fi

        percent=$(awk -v u="$USED" -v q="$QUOTA" \
            'BEGIN{printf "%.2f",u/q*100}')

        case "$DIRECTION" in
            1) direction_text="仅入站" ;;
            2) direction_text="仅出站" ;;
            3) direction_text="入站 + 出站" ;;
        esac

        today=$(date +%-d)

        if (( today < RESET_DAY )); then
            next_reset=$(printf '%s-%02d' \
                "$(date +%Y-%m)" "$RESET_DAY")
        else
            next_reset=$(printf '%s-%02d' \
                "$(date -d "$(date +%Y-%m-01) +1 month" +%Y-%m)" \
                "$RESET_DAY")
        fi

        current_speed

        echo
        echo "========== 流量管理状态 =========="
        echo

        if systemctl is-active --quiet "$SERVICE"; then
            echo "服务状态：运行中"
        else
            echo "服务状态：已停止"
        fi

        echo "统计网卡：$DEV"
        echo "统计方式：$direction_text"
        echo "总流量：$(bytes_to_gib "$QUOTA") GiB"
        echo "已使用：$(bytes_to_gib "$USED") GiB"
        echo "剩余流量：$(bytes_to_gib "$remaining") GiB"
        echo "使用比例：${percent}%"
        echo "下次重置：$next_reset 00:00"
        echo
        echo "正常速度：$(format_speed "$NORMAL_SPEED")"
        echo "超额速度：$(format_speed "$OVER_SPEED")"
        echo "目标速度：$(format_speed "$ACTIVE_SPEED")"

        if (( USED >= QUOTA )); then
            echo "流量状态：已达到流量额度"
        else
            echo "流量状态：未达到流量额度"
        fi

        if systemctl is-active --quiet "$SERVICE" &&
            [[ -f /run/traffic-applied ]] &&
            [[ "$(cat /run/traffic-applied)" == "$DEV:$ACTIVE_SPEED" ]]; then
            echo "限速状态：规则已应用"
        else
            echo "限速状态：未应用或等待更新"
        fi

        echo

    ) 9>"$LOCK"
}

set_usage() {
    load_config || return

    (
        flock -x 9

        update_usage

        input_number "已使用流量（GiB）" \
            "$(bytes_to_gib "$USED")" 0 100000000

        init_state "$(gib_to_bytes "$RESULT")"

        echo "已使用流量修改成功。"

    ) 9>"$LOCK"

    if systemctl is-active --quiet "$SERVICE"; then
        run_once
    fi
}

reset_usage() {
    local confirm

    load_config || return

    read -r -p "确认将已使用流量清零？[y/N]：" confirm

    if [[ ! "$confirm" =~ ^[Yy]$ ]]; then
        echo "已取消。"
        return
    fi

    (
        flock -x 9
        init_state 0
    ) 9>"$LOCK"

    if systemctl is-active --quiet "$SERVICE"; then
        run_once
    fi

    echo "流量已清零。"
}

start_service() {
    load_config || return

    systemctl enable --now "$SERVICE"

    if run_once; then
        echo "流量管理已启动。"
    else
        echo "服务已启动，但限速应用失败。"
    fi
}

stop_service() {
    load_config || return

    systemctl disable --now "$SERVICE"

    (
        flock -x 9
        update_usage
        clear_limit "$DEV"
    ) 9>"$LOCK"

    echo "流量管理已停止，限速已解除。"
}

show_rules() {
    load_config || return

    echo "出站限速规则："
    tc -s qdisc show dev "$DEV"

    echo
    echo "入站限速规则："

    if [[ -d "/sys/class/net/$IFB" ]]; then
        tc -s qdisc show dev "$IFB"
    else
        echo "未启用入站限速。"
    fi
}

uninstall() {
    local confirm

    read -r -p "确认卸载并删除全部流量记录？[y/N]：" confirm

    if [[ ! "$confirm" =~ ^[Yy]$ ]]; then
        echo "已取消。"
        return
    fi

    systemctl disable --now "$SERVICE" 2>/dev/null || true

    if [[ -f "$CONF" ]]; then
        load_config
        clear_limit "$DEV"
    fi

    rm -f /etc/systemd/system/traffic.service
    rm -rf /etc/traffic /var/lib/traffic
    rm -f /run/traffic-applied

    systemctl daemon-reload

    rm -f /usr/local/sbin/traffic

    echo "流量管理工具已卸载。"
    exit 0
}

menu() {
    local choice

    while true; do
        echo
        echo "========== VPS 流量管理 =========="
        echo
        echo "1. 查看流量管理状态"
        echo "2. 设置流量管理"
        echo "3. 修改已使用流量"
        echo "4. 手动重置流量"
        echo "5. 启动流量管理"
        echo "6. 停止流量管理"
        echo "7. 查看实际限速规则"
        echo "8. 卸载流量管理"
        echo "0. 退出"
        echo

        read -r -p "请选择：" choice

        case "$choice" in
            1) show_status ;;
            2) configure ;;
            3) set_usage ;;
            4) reset_usage ;;
            5) start_service ;;
            6) stop_service ;;
            7) show_rules ;;
            8) uninstall ;;
            0) exit 0 ;;
            *) echo "输入错误，请重新选择。" ;;
        esac
    done
}

case "${1:-}" in
    "")          menu ;;
    status)      show_status ;;
    setup)       configure ;;
    start)       start_service ;;
    stop)        stop_service ;;
    reset)       reset_usage ;;
    usage)       set_usage ;;
    rules)       show_rules ;;
    uninstall)   uninstall ;;
    daemon)      daemon ;;
    *)
        echo "使用方法："
        echo "traffic             进入管理菜单"
        echo "traffic status      查看状态"
        echo "traffic setup       修改配置"
        echo "traffic start       启动服务"
        echo "traffic stop        停止服务"
        echo "traffic reset       重置流量"
        echo "traffic usage       修改已用流量"
        echo "traffic rules       查看限速规则"
        echo "traffic uninstall   卸载工具"
        exit 1
        ;;
esac
SCRIPT

chmod 755 /usr/local/sbin/traffic

cat > /etc/systemd/system/traffic.service <<'EOF'
[Unit]
Description=VPS Traffic Management
After=network-online.target
Wants=network-online.target

[Service]
Type=simple
ExecStart=/usr/local/sbin/traffic daemon
Restart=always
RestartSec=5
UMask=0077

[Install]
WantedBy=multi-user.target
EOF

systemctl daemon-reload

echo
echo "流量管理工具安装完成。"
echo "以后输入 traffic 即可进入管理菜单。"
echo

/usr/local/sbin/traffic setup
