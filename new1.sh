cat > /root/vps-init.sh <<'VPS_INIT_SCRIPT'
#!/usr/bin/env bash

set -u
set -o pipefail
umask 077

export PATH=/usr/local/sbin:/usr/local/bin:/usr/sbin:/usr/bin:/sbin:/bin

# ============================================================
# 公共变量
# ============================================================

GREEN='\033[0;32m'
YELLOW='\033[1;33m'
RED='\033[0;31m'
CYAN='\033[0;36m'
NC='\033[0m'

DNS4="1.1.1.1 1.0.0.1"
DNS6="2606:4700:4700::1111 2606:4700:4700::1001"

REPO="https://raw.githubusercontent.com/iHarmonica/tool/main"
CERT_EMAIL="i@admin.com"

SUCCESS=()
FAILED=()
SKIPPED=()

# ============================================================
# 公共函数
# ============================================================

info() {
    echo -e "${CYAN}$*${NC}"
}

success() {
    echo -e "${GREEN}$*${NC}"
}

warn() {
    echo -e "${YELLOW}$*${NC}"
}

error() {
    echo -e "${RED}$*${NC}" >&2
}

section() {
    echo
    echo "------------------------------------------------------------"
    info "$1"
    echo "------------------------------------------------------------"
}

confirm() {
    local ans

    while true; do
        read -r -p "$1 [y/N/q]: " ans </dev/tty || exit 1

        case "${ans,,}" in
            y|yes)
                return 0
                ;;
            n|no|"")
                return 1
                ;;
            q|quit)
                echo "已退出脚本。"
                exit 0
                ;;
            *)
                error "输入无效，请输入 y、n 或 q。"
                ;;
        esac
    done
}

backup() {
    local file="$1"

    if [[ -e "$file" || -L "$file" ]]; then
        mkdir -p "$BACKUP_DIR$(dirname "$file")"
        cp -a "$file" "$BACKUP_DIR$file"
    fi
}

restore() {
    local file="$1"

    if [[ -e "$BACKUP_DIR$file" || -L "$BACKUP_DIR$file" ]]; then
        cp -a --remove-destination "$BACKUP_DIR$file" "$file"
    fi
}

install_packages() {
    apt-get install -y --no-install-recommends "$@"
}

run_module() {
    local name="$1"
    local func="$2"

    section "$name"

    if ! confirm "是否执行？"; then
        SKIPPED+=("$name")
        return 0
    fi

    if "$func"; then
        SUCCESS+=("$name")
        success "执行完成。"
    else
        FAILED+=("$name")
        error "执行失败，请检查以上信息。"
    fi
}

valid_domain() {
    [[ "$1" =~ ^[a-zA-Z0-9]([a-zA-Z0-9-]*[a-zA-Z0-9])?(\.[a-zA-Z0-9]([a-zA-Z0-9-]*[a-zA-Z0-9])?)+$ ]]
}

valid_port() {
    [[ "$1" =~ ^[0-9]{1,5}$ ]] &&
    (( 10#$1 >= 1 && 10#$1 <= 65535 ))
}

input_domain() {
    local domain

    while true; do
        read -r -p "$1" domain </dev/tty

        [[ "${domain,,}" == q ]] && return 1

        domain="${domain,,}"

        if valid_domain "$domain"; then
            printf '%s\n' "$domain"
            return 0
        fi

        error "域名格式错误，请重新输入。"
    done
}

input_port() {
    local prompt="$1"
    local default="${2:-}"
    local port

    while true; do
        read -r -p "$prompt" port </dev/tty

        [[ "${port,,}" == q ]] && return 1

        port="${port:-$default}"

        if valid_port "$port"; then
            printf '%s\n' "$((10#$port))"
            return 0
        fi

        error "端口必须为 1-65535。"
    done
}

get_timezone() {
    timedatectl show -p Timezone --value 2>/dev/null ||
    date +%Z
}

download_run() {
    local url="$1"
    local name="$2"
    local file="$BACKUP_DIR/$name"

    curl -fsSL --retry 2 "$url" -o "$file" || return 1

    bash "$file" </dev/tty
}

# ============================================================
# 00 | 环境初始化
# ============================================================

initialize() {
    [[ "$EUID" -eq 0 ]] || {
        error "请使用 root 用户运行。"
        exit 1
    }

    [[ -f /etc/os-release ]] || exit 1

    source /etc/os-release

    [[ "${ID:-}" == debian ]] || {
        error "本脚本仅支持 Debian。"
        exit 1
    }

    if [[ "${VERSION_ID:-}" != 13 ]]; then
        warn "当前不是 Debian 13，部分功能可能不兼容。"
        confirm "是否继续？" || exit 0
    fi

    [[ -t 0 || -r /dev/tty ]] || {
        error "需要交互式终端。"
        exit 1
    }

    BACKUP_DIR=$(mktemp -d /root/vps-init-backup.XXXXXX)

    VIRT=$(systemd-detect-virt 2>/dev/null || true)
    VIRT="${VIRT:-unknown}"

    section "VPS 新系统初始化"

    echo "系统：${PRETTY_NAME:-Debian}"
    echo "主机：$(hostname)"
    echo "架构：$(uname -m)"
    echo "内核：$(uname -r)"
    echo "虚拟化：$VIRT"
    echo "时区：$(get_timezone)"
    echo "时间：$(date '+%F %T %Z')"
    echo "备份目录：$BACKUP_DIR"

    local path_line
    path_line='export PATH=/usr/local/sbin:/usr/local/bin:/usr/sbin:/usr/bin:/sbin:/bin'

    grep -qxF "$path_line" /root/.bashrc 2>/dev/null ||
        printf '\n%s\n' "$path_line" >> /root/.bashrc

    if ! command -v python3 >/dev/null ||
       ! command -v curl >/dev/null ||
       ! command -v ip >/dev/null; then

        info "安装基础检测工具..."

        apt-get update &&
        install_packages python3 curl iproute2 ca-certificates ||
        exit 1
    fi
}

# ============================================================
# 01 | 网络检测
# ============================================================

network_status() {
    local family
    local addresses
    local routes
    local public_ip

    echo
    info "网络接口："
    ip -br address

    for family in 4 6; do
        echo
        info "IPv${family} 网络状态"

        addresses=$(ip -"$family" -o addr show scope global |
            awk '{print $2, $4}')

        routes=$(ip -"$family" route show default)

        if [[ -n "$addresses" ]]; then
            echo "地址："
            echo "$addresses"
        else
            warn "地址：未检测到全局作用域地址"
        fi

        if [[ -n "$routes" ]]; then
            echo "默认路由："
            echo "$routes"
        else
            warn "默认路由：未配置"
        fi

        public_ip=$(
            curl -"$family" -fsS \
                --connect-timeout 4 \
                --max-time 8 \
                https://www.cloudflare.com/cdn-cgi/trace \
                2>/dev/null |
            awk -F= '$1=="ip"{print $2}'
        ) || public_ip=""

        if [[ -n "$public_ip" ]]; then
            success "联网：正常"
            echo "公网出口：$public_ip"
        else
            warn "联网：HTTPS 探测失败"
        fi
    done

    echo
    info "当前 DNS："

    if command -v resolvectl >/dev/null &&
       systemctl is-active --quiet systemd-resolved; then
        resolvectl dns
    else
        grep '^nameserver' /etc/resolv.conf || true
    fi
}

# ============================================================
# 静态 IP 格式验证
# ============================================================

normalize_ip() {
    python3 - "$1" "$2" <<'PYTHON'
import ipaddress
import sys

try:
    family = int(sys.argv[1])
    addr = ipaddress.ip_interface(sys.argv[2])

    if addr.version != family:
        raise ValueError()

    if addr.ip.is_unspecified or addr.ip.is_multicast:
        raise ValueError()

    if addr.version == 4 and addr.network.prefixlen < 31:
        if addr.ip in (
            addr.network.network_address,
            addr.network.broadcast_address
        ):
            raise ValueError()

    print(addr)

except ValueError:
    sys.exit(1)
PYTHON
}

suggest_gateway() {
    python3 - "$1" <<'PYTHON'
import ipaddress
import sys

addr = ipaddress.ip_interface(sys.argv[1])
net = addr.network

if net.num_addresses > 2:
    gateway = net.network_address + 1

    if gateway != addr.ip:
        print(gateway)
PYTHON
}

validate_gateway() {
    python3 - "$1" "$2" <<'PYTHON'
import ipaddress
import sys

try:
    addr = ipaddress.ip_interface(sys.argv[1])
    gateway = sys.argv[2]

    if gateway == "none":
        sys.exit(0)

    gw = ipaddress.ip_address(gateway)

    if gw.version != addr.version:
        raise ValueError()

    if gw == addr.ip or gw.is_unspecified or gw.is_multicast:
        raise ValueError()

    if gw not in addr.network:
        if not (gw.version == 6 and gw.is_link_local):
            raise ValueError()

    if gw.version == 4 and addr.network.prefixlen < 31:
        if gw in (
            addr.network.network_address,
            addr.network.broadcast_address
        ):
            raise ValueError()

except ValueError:
    sys.exit(1)
PYTHON
}

# ============================================================
# 增加 IPv4 / IPv6 静态地址
# ============================================================

configure_ip() {
    local family="$1"
    local nic default_nic
    local address mask normalized
    local gateway suggested
    local proto
    local conf="/etc/network/interfaces"
    local rollback_file rollback_unit
    local keep

    if ! command -v ifquery >/dev/null ||
       ! systemctl is-active --quiet networking; then

        error "当前网络不是由 ifupdown 管理。"
        warn "不自动修改 Netplan、networkd 或宿主机网络。"
        return 1
    fi

    if [[ "$VIRT" == lxc || "$VIRT" == openvz ]]; then
        warn "容器网络可能由宿主机控制。"
        confirm "是否继续配置？" || return 1
    fi

    default_nic=$(
        ip -"$family" route show default |
        awk '/dev/{
            for(i=1;i<=NF;i++)
                if($i=="dev"){print $(i+1);exit}
        }'
    )

    if [[ -z "$default_nic" ]]; then
        default_nic=$(
            ip route show default |
            awk '/dev/{
                for(i=1;i<=NF;i++)
                    if($i=="dev"){print $(i+1);exit}
            }'
        )
    fi

    ip -br link

    while true; do
        read -r -p "网卡名称 [${default_nic:-手动输入}]：" nic </dev/tty

        nic="${nic:-$default_nic}"

        [[ "$nic" == q ]] && return 1

        if [[ "$nic" =~ ^[a-zA-Z0-9_.:-]+$ ]] &&
           ip link show dev "$nic" >/dev/null 2>&1 &&
           ifquery "$nic" >/dev/null 2>&1; then
            break
        fi

        error "网卡不存在或未由 ifupdown 管理。"
    done

    while true; do
        read -r -p "IPv${family} 地址（支持 CIDR，q 取消）：" address </dev/tty

        [[ "$address" == q ]] && return 1

        if [[ "$address" != */* ]]; then
            read -r -p "子网掩码或前缀长度：" mask </dev/tty
            address="$address/${mask#/}"
        fi

        if normalized=$(normalize_ip "$family" "$address"); then
            break
        fi

        error "IP 地址或子网掩码无效。"
    done

    suggested=$(
        ip -"$family" route show default dev "$nic" |
        awk '/via/{print $3;exit}'
    )

    if [[ -z "$suggested" ]]; then
        suggested=$(suggest_gateway "$normalized")
    fi

    while true; do
        echo "网关建议仅供参考，请以商家提供的参数为准。"

        read -r -p "网关 [${suggested:-无建议}，none 不添加]：" gateway </dev/tty

        gateway="${gateway:-$suggested}"

        [[ "$gateway" == q ]] && return 1

        if ! validate_gateway "$normalized" "$gateway"; then
            error "网关无效或不在子网内。"
            continue
        fi

        if [[ "$gateway" != none ]] &&
           [[ -n "$(ip -"$family" route show default)" ]]; then

            warn "已有 IPv${family} 默认路由。"
            warn "增加地址时请选择 none，避免默认路由冲突。"
            continue
        fi

        break
    done

    proto=inet
    [[ "$family" == 6 ]] && proto=inet6

    if grep -Fq "# VPS-INIT $nic IPv$family" "$conf"; then
        error "该网卡已有本脚本生成的同族配置，请手动检查。"
        return 1
    fi

    echo
    echo "网卡：$nic"
    echo "地址：$normalized"
    echo "网关：$gateway"

    warn "重启网络可能导致 SSH 断开。"
    warn "120 秒内未确认，将尝试恢复原配置。"

    confirm "确认写入配置并重启网络？" || return 1

    rollback_file="$BACKUP_DIR/interfaces-ipv${family}-$(date +%s)"

    cp -a "$conf" "$rollback_file" || return 1

    rollback_unit="vps-net-rollback-${family}-$$"

    systemd-run --quiet \
        --unit="$rollback_unit" \
        --on-active=120s \
        /bin/sh -c \
        'cp -a "$1" /etc/network/interfaces && systemctl restart networking' \
        sh "$rollback_file" || {
            error "无法建立自动回滚任务。"
            return 1
        }

    {
        echo
        echo "# VPS-INIT $nic IPv$family"
        echo "iface $nic $proto static"
        echo "    address $normalized"

        if [[ "$gateway" != none ]]; then
            echo "    gateway $gateway"
        fi
    } >> "$conf"

    if systemctl restart networking &&
       ip -"$family" -o addr show dev "$nic" |
       grep -Fq " $normalized "; then

        network_status

        read -r -t 45 \
            -p "网络正常，保留配置？[y/N]：" keep </dev/tty ||
            keep=n

        if [[ "${keep,,}" == y ]]; then
            systemctl stop "$rollback_unit.timer" || return 1
            success "网络配置已保存。"
            return 0
        fi
    fi

    systemctl stop "$rollback_unit.timer" || true
    cp -a "$rollback_file" "$conf"
    systemctl restart networking

    warn "已尝试恢复原网络配置。"

    return 1
}

network_setup() {
    section "01 | 网络检测与配置"

    network_status

    local family

    for family in 4 6; do
        if confirm "是否增加 IPv${family} 静态地址？"; then
            if configure_ip "$family"; then
                SUCCESS+=("IPv${family} 配置")
            else
                FAILED+=("IPv${family} 配置")
            fi
        else
            SKIPPED+=("IPv${family} 配置")
        fi
    done
}

# ============================================================
# 02 | SSH 设置
# ============================================================

setup_ssh() {
    local conf="/etc/ssh/sshd_config"
    local tmp

    if ! command -v sshd >/dev/null; then
        install_packages openssh-server || return 1
    fi

    warn "允许 root 密码登录，并开放 22、10022 端口。"
    warn "请确保 root 使用高强度密码。"

    backup "$conf" || return 1

    tmp=$(mktemp)

    {
        cat <<'EOF'
# VPS-INIT SSH BEGIN
PermitRootLogin yes
PasswordAuthentication yes
Port 22
Port 10022
# VPS-INIT SSH END

EOF

        sed '/^# VPS-INIT SSH BEGIN$/,/^# VPS-INIT SSH END$/d' "$conf"

    } > "$tmp"

    cat "$tmp" > "$conf"
    rm -f "$tmp"

    mkdir -p /run/sshd

    if ! sshd -t; then
        restore "$conf"
        error "SSH 配置语法错误，已恢复。"
        return 1
    fi

    if ! systemctl restart ssh; then
        restore "$conf"
        systemctl restart ssh
        return 1
    fi

    sshd -T |
        grep -E '^(port|permitrootlogin|passwordauthentication) '

    echo
    info "SSH 实际监听端口："

    ss -lntp | grep sshd || true

    if confirm "是否设置或修改 root 密码？"; then
        passwd root || return 1
    fi

    warn "请另开终端测试 10022 端口。"
    warn "如使用云防火墙，请同步放行 TCP 10022。"

    return 0
}

# ============================================================
# 03 | 时区设置
# ============================================================

setup_timezone() {
    local choice tz

    echo "当前时区：$(get_timezone)"
    echo "当前时间：$(date '+%F %T %Z')"

    while true; do
        echo
        echo "1. 东京"
        echo "2. 香港"
        echo "3. 新加坡"
        echo "4. 伦敦"
        echo "5. 纽约"
        echo "6. 洛杉矶"
        echo "7. 上海"
        echo "8. UTC"
        echo "9. 手动输入"
        echo "q. 取消"

        read -r -p "请选择：" choice </dev/tty

        case "$choice" in
            1) tz="Asia/Tokyo" ;;
            2) tz="Asia/Hong_Kong" ;;
            3) tz="Asia/Singapore" ;;
            4) tz="Europe/London" ;;
            5) tz="America/New_York" ;;
            6) tz="America/Los_Angeles" ;;
            7) tz="Asia/Shanghai" ;;
            8) tz="Etc/UTC" ;;
            9)
                read -r -p "时区名称：" tz </dev/tty
                ;;
            q|Q) return 0 ;;
            *)
                error "选项无效。"
                continue
                ;;
        esac

        if timedatectl set-timezone "$tz"; then
            success "当前时区：$(get_timezone)"
            echo "当前时间：$(date '+%F %T %Z')"
            return 0
        fi

        error "时区设置失败，请重新输入。"
    done
}

# ============================================================
# 04 | AWS 专项设置
# ============================================================

is_aws() {
    grep -qiE 'amazon|aws|ec2' \
        /sys/class/dmi/id/sys_vendor \
        /sys/class/dmi/id/product_name \
        /sys/class/dmi/id/bios_version \
        2>/dev/null ||
    find /var/lib/cloud/instances \
        -maxdepth 1 -name 'i-*' \
        2>/dev/null | grep -q .
}

setup_aws() {
    if is_aws; then
        info "检测到 AWS 环境特征。"
    else
        warn "未检测到明显 AWS 特征。"
        confirm "仍然执行 AWS 专项设置？" || return 0
    fi

    hostnamectl set-hostname localhost || return 1

    if [[ -d /etc/cloud/cloud.cfg.d ]]; then
        backup /etc/cloud/cloud.cfg.d/99-vps-hostname.cfg

        cat > /etc/cloud/cloud.cfg.d/99-vps-hostname.cfg <<'EOF'
preserve_hostname: true
EOF
    fi

    if systemctl is-active --quiet systemd-resolved; then
        mkdir -p /etc/systemd/resolved.conf.d

        backup /etc/systemd/resolved.conf.d/99-vps-dns.conf

        cat > /etc/systemd/resolved.conf.d/99-vps-dns.conf <<EOF
[Resolve]
DNS=$DNS4 $DNS6
FallbackDNS=
Domains=~.
EOF

        systemctl restart systemd-resolved || return 1

        resolvectl dns

    else
        warn "systemd-resolved 未运行，未修改 DNS。"
    fi

    echo "主机名：$(hostname)"

    return 0
}

# ============================================================
# 05 | 系统更新与软件安装
# ============================================================

setup_packages() {
    apt-get update || return 1

    apt-get upgrade -y || return 1

    install_packages \
        curl \
        wget \
        vim \
        unzip \
        zip \
        htop \
        tmux \
        tree \
        lsof \
        nginx \
        certbot \
        python3-certbot-nginx \
        whois \
        cron \
        mtr-tiny \
        iputils-ping \
        procps \
        socat \
        sudo \
        iftop \
        git \
        openssl || return 1

    systemctl enable --now cron || return 1

    return 0
}

# ============================================================
# 06 | BBR 网络优化
# ============================================================

setup_bbr() {
    local conf="/etc/sysctl.d/99-bbr.conf"

    if [[ "$VIRT" == lxc || "$VIRT" == openvz ]]; then
        warn "容器可能不允许修改内核拥塞控制参数。"
        confirm "是否继续？" || return 0
    fi

    modprobe tcp_bbr 2>/dev/null || true

    if ! sysctl -n net.ipv4.tcp_available_congestion_control |
         grep -qw bbr; then

        error "当前内核不支持 BBR，或宿主机未开放。"
        return 1
    fi

    backup "$conf"

    cat > "$conf" <<'EOF'
net.core.default_qdisc=fq
net.ipv4.tcp_congestion_control=bbr
net.ipv4.tcp_fastopen=3
EOF

    if ! sysctl -p "$conf"; then
        restore "$conf"

        if [[ ! -e "$BACKUP_DIR$conf" ]]; then
            rm -f "$conf"
        fi

        return 1
    fi

    echo
    sysctl \
        net.core.default_qdisc \
        net.ipv4.tcp_congestion_control \
        net.ipv4.tcp_fastopen

    [[ "$(sysctl -n net.ipv4.tcp_congestion_control)" == bbr ]]
}

# ============================================================
# 07 | zram 内存优化
# ============================================================

setup_zram() {
    local percent swappiness algorithm

    if [[ "$VIRT" == lxc || "$VIRT" == openvz ]]; then
        error "容器通常不支持自行配置 zram。"
        return 1
    fi

    free -h
    swapon --show

    while true; do
        read -r -p "zram 容量占物理内存比例 (%) [50]：" percent </dev/tty
        percent="${percent:-50}"

        if [[ "$percent" =~ ^[0-9]{1,3}$ ]] &&
           (( 10#$percent >= 1 && 10#$percent <= 200 )); then
            percent=$((10#$percent))
            break
        fi

        error "请输入 1-200。"
    done

    while true; do
        read -r -p "swappiness [100]：" swappiness </dev/tty
        swappiness="${swappiness:-100}"

        if [[ "$swappiness" =~ ^[0-9]{1,3}$ ]] &&
           (( 10#$swappiness <= 200 )); then
            swappiness=$((10#$swappiness))
            break
        fi

        error "请输入 0-200。"
    done

    while true; do
        read -r -p "压缩算法 [lz4/zstd，默认 lz4]：" algorithm </dev/tty
        algorithm="${algorithm:-lz4}"

        case "$algorithm" in
            lz4|zstd) break ;;
            *) error "请选择 lz4 或 zstd。" ;;
        esac
    done

    install_packages zram-tools || return 1

    backup /etc/default/zramswap
    backup /etc/sysctl.d/99-swappiness.conf

    cat > /etc/default/zramswap <<EOF
ALGO=$algorithm
PERCENT=$percent
PRIORITY=100
EOF

    echo "vm.swappiness=$swappiness" \
        > /etc/sysctl.d/99-swappiness.conf

    sysctl -p /etc/sysctl.d/99-swappiness.conf || return 1

    systemctl enable zramswap || return 1
    systemctl restart zramswap || return 1

    zramctl
    swapon --show
    free -h

    return 0
}

# ============================================================
# 08 | 日志容量限制
# ============================================================

setup_journal() {
    local system_max runtime_max retention

    while true; do
        read -r -p "持久化日志容量 (MiB) [128]：" system_max </dev/tty
        system_max="${system_max:-128}"

        [[ "$system_max" =~ ^[1-9][0-9]{0,5}$ ]] && break

        error "请输入正整数。"
    done

    while true; do
        read -r -p "运行时日志容量 (MiB) [64]：" runtime_max </dev/tty
        runtime_max="${runtime_max:-64}"

        [[ "$runtime_max" =~ ^[1-9][0-9]{0,5}$ ]] && break

        error "请输入正整数。"
    done

    while true; do
        read -r -p "日志保留天数 [7]：" retention </dev/tty
        retention="${retention:-7}"

        [[ "$retention" =~ ^[1-9][0-9]{0,3}$ ]] && break

        error "请输入正整数。"
    done

    mkdir -p /etc/systemd/journald.conf.d

    backup /etc/systemd/journald.conf.d/99-vps-log.conf

    cat > /etc/systemd/journald.conf.d/99-vps-log.conf <<EOF
[Journal]
SystemMaxUse=${system_max}M
RuntimeMaxUse=${runtime_max}M
MaxRetentionSec=${retention}day
EOF

    systemctl restart systemd-journald || return 1

    journalctl --disk-usage

    return 0
}

# ============================================================
# 09 | 域名证书与 DDNS
# ============================================================

certificate_valid() {
    local domain="$1"
    local dir="/etc/letsencrypt/live/$domain"

    [[ -s "$dir/cert.pem" ]] || return 1
    [[ -s "$dir/fullchain.pem" ]] || return 1
    [[ -s "$dir/privkey.pem" ]] || return 1

    openssl x509 \
        -in "$dir/cert.pem" \
        -noout \
        -checkend 0 >/dev/null || return 1

    openssl x509 \
        -in "$dir/cert.pem" \
        -noout \
        -checkhost "$domain" |
        grep -q 'does match certificate'
}

setup_ddns() {
    local domain="$1"
    local password
    local result
    local conf="/etc/vps-init/ddns/$domain.conf"

    install -d -m 700 /etc/vps-init/ddns

    while true; do
        read -rs -p "Dynu DDNS 更新密码：" password </dev/tty
        echo

        [[ -n "$password" ]] && break

        error "密码不能为空。"
    done

    backup "$conf"

    printf '%s' "$password" |
        python3 -c '
import sys
import urllib.parse

domain = sys.argv[1]
password = urllib.parse.quote(sys.stdin.read(), safe="")

print(
    "url = \"https://api.dynu.com/nic/update?"
    "hostname=" + domain +
    "&password=" + password + "\""
)
' "$domain" > "$conf"

    unset password

    chmod 600 "$conf"

    result=$(
        curl -4 -fsS \
            --connect-timeout 5 \
            --max-time 20 \
            --config "$conf"
    ) || {
        error "无法连接 Dynu API。"
        return 1
    }

    echo "Dynu 返回：$result"

    if [[ "$result" =~ ^(good|nochg)([[:space:]]|$) ]]; then
        success "DDNS 更新成功。"
        return 0
    fi

    error "DDNS 更新失败，请检查域名及密码。"

    return 1
}

enable_ddns_cron() {
    local domain="$1"
    local conf="/etc/vps-init/ddns/$domain.conf"
    local job
    local existing

    if ! certificate_valid "$domain"; then
        error "证书验证失败，不添加 DDNS 定时任务。"
        return 1
    fi

    [[ -s "$conf" ]] || return 1

    install_packages cron || return 1

    systemctl enable --now cron || return 1

    job="* * * * * /usr/bin/curl -4 -fsS --max-time 20 --config $conf >/dev/null 2>&1"

    existing=$(crontab -l 2>/dev/null || true)

    {
        printf '%s\n' "$existing" |
            grep -vF -- "--config $conf " || true

        printf '%s\n' "$job"

    } | awk 'NF' | crontab - || return 1

    success "已设置 DDNS 每分钟更新一次。"

    return 0
}

request_certificate() {
    local domain mode ip_type
    local dynamic=0

    while true; do
        echo
        echo "1. 固定 IP"
        echo "2. 动态 IPv4（Dynu DDNS）"
        echo "q. 返回"

        read -r -p "请选择 IP 类型：" ip_type </dev/tty

        case "$ip_type" in
            1) break ;;
            2) dynamic=1; break ;;
            q|Q) return 0 ;;
            *) error "选项无效。" ;;
        esac
    done

    if (( dynamic == 1 )); then

        while true; do
            read -r -p "DDNS 域名 [.ddnsfree.com]：" domain </dev/tty

            [[ "${domain,,}" == q ]] && return 0

            domain="${domain,,}"

            if [[ "$domain" != *.* ]]; then
                domain="${domain}.ddnsfree.com"
            fi

            if [[ "$domain" == *.ddnsfree.com ]] &&
               valid_domain "$domain"; then
                break
            fi

            error "DDNS 域名格式错误。"
        done

        echo "完整域名：$domain"

        setup_ddns "$domain" || return 1

        echo
        info "当前域名 IPv4 解析："

        getent ahostsv4 "$domain" |
            awk '{print $1}' |
            sort -u || true

        read -r -p "请确认域名解析生效，按回车继续。" </dev/tty

    else
        domain=$(input_domain "请输入域名：") || return 0
    fi

    install_packages nginx certbot python3-certbot-nginx openssl ||
        return 1

    systemctl enable --now nginx || return 1

    if certificate_valid "$domain"; then
        success "检测到有效证书：$domain"

        if ! confirm "是否重新申请或配置证书？"; then
            if (( dynamic == 1 )); then
                enable_ddns_cron "$domain"
                return $?
            fi

            return 0
        fi
    fi

    while true; do
        echo
        echo "1. 申请证书并启用 HTTPS"
        echo "2. 仅申请证书（Nginx 验证）"
        echo "3. 仅申请证书（手动 DNS TXT 验证）"
        echo "q. 返回"

        read -r -p "请选择：" mode </dev/tty

        case "$mode" in
            1|2|3) break ;;
            q|Q) return 0 ;;
            *) error "选项无效。" ;;
        esac
    done

    case "$mode" in
        1)
            certbot --nginx \
                --email "$CERT_EMAIL" \
                --agree-tos \
                --no-eff-email \
                --redirect \
                -d "$domain" </dev/tty || return 1
            ;;

        2)
            certbot certonly --nginx \
                --email "$CERT_EMAIL" \
                --agree-tos \
                --no-eff-email \
                -d "$domain" </dev/tty || return 1
            ;;

        3)
            certbot certonly --manual \
                --preferred-challenges dns \
                --email "$CERT_EMAIL" \
                --agree-tos \
                --no-eff-email \
                -d "$domain" </dev/tty || return 1

            warn "手动 DNS 验证证书不能直接无人值守续期。"
            ;;
    esac

    if ! certificate_valid "$domain"; then
        error "未找到有效证书，或证书与域名不匹配。"
        return 1
    fi

    success "证书验证通过。"

    echo "证书目录：/etc/letsencrypt/live/$domain/"

    openssl x509 \
        -in "/etc/letsencrypt/live/$domain/cert.pem" \
        -noout -dates

    if (( dynamic == 1 )); then
        enable_ddns_cron "$domain" || return 1
    fi

    return 0
}

certificate_setup() {
    section "09 | 域名证书与 DDNS"

    while confirm "是否申请或配置域名证书？"; do
        if request_certificate; then
            SUCCESS+=("域名证书处理")
        else
            FAILED+=("域名证书处理")
        fi
    done
}

# ============================================================
# 10 | 安装及配置 3x-ui
# ============================================================

setup_xui() {
    local username password port webpath

    download_run \
        "https://raw.githubusercontent.com/mhsanaei/3x-ui/master/install.sh" \
        "3x-ui-install.sh" || return 1

    [[ -x /usr/local/x-ui/x-ui ]] || {
        error "未找到 3x-ui 程序。"
        return 1
    }

    success "3x-ui 安装完成。"

    if ! confirm "是否重新设置面板用户名、密码、端口及路径？"; then
        return 0
    fi

    while true; do
        read -r -p "面板用户名：" username </dev/tty

        [[ -n "$username" ]] && break

        error "用户名不能为空。"
    done

    while true; do
        read -rs -p "面板密码：" password </dev/tty
        echo

        if (( ${#password} >= 8 )); then
            break
        fi

        error "密码至少需要 8 个字符。"
    done

    port=$(input_port "面板端口 [8000]：" 8000) ||
        return 1

    while true; do
        read -r -p "面板路径 [/xui/]：" webpath </dev/tty

        webpath="${webpath:-/xui/}"
        webpath="/${webpath#/}"
        webpath="${webpath%/}/"

        if [[ "$webpath" =~ ^/[a-zA-Z0-9_-]+(/[a-zA-Z0-9_-]+)*/$ ]]; then
            break
        fi

        error "路径格式错误，例如 /xui/。"
    done

    /usr/local/x-ui/x-ui setting \
        -username "$username" \
        -password "$password" \
        -port "$port" \
        -webBasePath "$webpath" || return 1

    unset password

    x-ui restart || return 1

    echo
    success "3x-ui 面板设置完成。"
    echo "用户名：$username"
    echo "端口：$port"
    echo "路径：$webpath"
    echo "访问格式：服务器IP:$port$webpath"

    warn "请确认面板已配置 HTTPS 证书及防火墙规则。"

    return 0
}

# ============================================================
# 11 | Komari 服务端及反向代理
# ============================================================

setup_komari() {
    local domain port conf enabled

    download_run \
        "https://raw.githubusercontent.com/komari-monitor/komari/main/install-komari.sh" \
        "komari-install.sh" || return 1

    success "Komari 安装脚本执行完成。"

    confirm "是否配置 Nginx HTTPS 反向代理？" ||
        return 0

    domain=$(input_domain "请输入绑定域名：") ||
        return 1

    if ! certificate_valid "$domain"; then
        error "该域名尚未申请有效证书。"
        return 1
    fi

    port=$(input_port "后端端口 [8020]：" 8020) ||
        return 1

    install_packages nginx || return 1

    conf="/etc/nginx/sites-available/$domain"
    enabled="/etc/nginx/sites-enabled/$domain"

    backup "$conf"
    backup "$enabled"

    cat > "$conf" <<EOF
server {
    listen 443 ssl;
    listen [::]:443 ssl;

    server_name $domain;

    ssl_certificate /etc/letsencrypt/live/$domain/fullchain.pem;
    ssl_certificate_key /etc/letsencrypt/live/$domain/privkey.pem;

    location / {
        proxy_pass http://127.0.0.1:$port;

        proxy_http_version 1.1;

        proxy_set_header Host \$host;
        proxy_set_header X-Real-IP \$remote_addr;
        proxy_set_header X-Forwarded-For \$proxy_add_x_forwarded_for;
        proxy_set_header X-Forwarded-Proto \$scheme;

        proxy_set_header Upgrade \$http_upgrade;
        proxy_set_header Connection "Upgrade";

        proxy_read_timeout 3600s;
        proxy_send_timeout 3600s;

        proxy_buffering off;
        client_max_body_size 50M;
    }
}

server {
    listen 80;
    listen [::]:80;

    server_name $domain;

    return 301 https://\$host\$request_uri;
}
EOF

    ln -sfn "$conf" "$enabled"

    if ! nginx -t || ! systemctl reload nginx; then
        error "Nginx 配置失败，正在恢复。"

        rm -f "$enabled" "$conf"

        restore "$conf"
        restore "$enabled"

        nginx -t && systemctl reload nginx

        return 1
    fi

    if ! curl -fsS \
        --max-time 5 \
        "http://127.0.0.1:$port/" >/dev/null; then

        warn "Komari 后端探测失败，请检查服务及端口。"
    fi

    success "反向代理地址：https://$domain"

    warn "建议将 Komari 后端限制为本地监听，或通过防火墙限制访问。"

    return 0
}

# ============================================================
# 12 | ocserv 安装及配置
# ============================================================

setup_ocserv_cron() {
    local input dow hour extra
    local existing job

    echo "当前时区：$(get_timezone)"
    echo "当前时间：$(date '+%F %T %Z')"

    while true; do
        echo "格式：周几 小时"
        echo "例如：1 5，表示每周一凌晨 5 点。"

        read -r -p "重启时间 [q 跳过]：" input </dev/tty

        [[ "${input,,}" == q ]] && return 0

        read -r dow hour extra <<< "$input"

        if [[ -z "${extra:-}" ]] &&
           [[ "${dow:-}" =~ ^[0-7]$ ]] &&
           [[ "${hour:-}" =~ ^([01]?[0-9]|2[0-3])$ ]]; then

            hour=$((10#$hour))
            break
        fi

        error "时间格式错误。"
    done

    job="0 $hour * * $dow /usr/bin/systemctl restart ocserv"

    existing=$(crontab -l 2>/dev/null || true)

    {
        printf '%s\n' "$existing" |
            grep -vF '/usr/bin/systemctl restart ocserv' || true

        printf '%s\n' "$job"

    } | awk 'NF' | crontab - || return 1

    success "定时重启已设置：$job"

    return 0
}

setup_ocserv_nat() {
    local nic="$1"
    local vpn_subnet="$2"
    local conf="/etc/nftables.d/vps-ocserv.nft"
    local tmp

    mkdir -p /etc/nftables.d

    backup /etc/nftables.conf
    backup "$conf"

    cat > "$conf" <<EOF
table ip vps_ocserv {
    chain postrouting {
        type nat hook postrouting priority srcnat;
        ip saddr $vpn_subnet oifname "$nic" masquerade
    }
}
EOF

    if ! grep -Fq 'include "/etc/nftables.d/vps-ocserv.nft"' \
        /etc/nftables.conf; then

        printf '\ninclude "/etc/nftables.d/vps-ocserv.nft"\n' \
            >> /etc/nftables.conf
    fi

    if ! nft -c -f /etc/nftables.conf; then
        restore /etc/nftables.conf
        restore "$conf"

        if [[ ! -e "$BACKUP_DIR$conf" ]]; then
            rm -f "$conf"
        fi

        return 1
    fi

    tmp=$(mktemp)

    if nft list table ip vps_ocserv >/dev/null 2>&1; then
        echo 'delete table ip vps_ocserv' > "$tmp"
    fi

    cat "$conf" >> "$tmp"

    if ! nft -c -f "$tmp" || ! nft -f "$tmp"; then
        rm -f "$tmp"

        restore /etc/nftables.conf
        restore "$conf"

        if [[ ! -e "$BACKUP_DIR$conf" ]]; then
            rm -f "$conf"
        fi

        return 1
    fi

    rm -f "$tmp"

    systemctl enable nftables || return 1

    nft list table ip vps_ocserv

    return 0
}

setup_ocserv() {
    local nic default_nic domain port
    local vpn_subnet normalized_subnet
    local fingerprint

    install_packages ocserv nftables cron openssl ||
        return 1

    systemctl enable --now cron || return 1

    domain=$(input_domain "ocserv 证书域名：") ||
        return 1

    if ! certificate_valid "$domain"; then
        error "未找到有效域名证书，请先申请证书。"
        return 1
    fi

    port=$(input_port "ocserv 端口 [8800]：" 8800) ||
        return 1

    default_nic=$(
        ip -4 route show default |
        awk '/dev/{
            for(i=1;i<=NF;i++)
                if($i=="dev"){print $(i+1);exit}
        }'
    )

    ip -br address

    while true; do
        read -r -p "IPv4 出站网卡 [$default_nic]：" nic </dev/tty

        nic="${nic:-$default_nic}"

        if [[ "$nic" =~ ^[a-zA-Z0-9_.:-]+$ ]] &&
           ip link show dev "$nic" >/dev/null 2>&1; then
            break
        fi

        error "网卡不存在。"
    done

    backup /etc/ocserv/ocserv.conf
    backup /etc/ocserv/ca.pem

    mkdir -p /etc/ocserv

    curl -fsSL "$REPO/ocserv.conf" \
        -o /etc/ocserv/ocserv.conf || return 1

    curl -fsSL "$REPO/ca.pem" \
        -o /etc/ocserv/ca.pem || return 1

    vpn_subnet=$(
        python3 - <<'PYTHON'
import ipaddress
import re

values = {}

with open("/etc/ocserv/ocserv.conf") as f:
    for line in f:
        m = re.match(
            r"^\s*(ipv4-network|ipv4-netmask)\s*=\s*([^#\s]+)",
            line
        )
        if m:
            values[m.group(1)] = m.group(2)

try:
    address = values["ipv4-network"]

    if "/" not in address:
        address += "/" + values["ipv4-netmask"]

    print(ipaddress.IPv4Network(address, strict=False))

except (KeyError, ValueError):
    pass
PYTHON
    )

    while true; do
        read -r -p "VPN IPv4 网段 [${vpn_subnet:-手动输入}]：" normalized_subnet </dev/tty

        normalized_subnet="${normalized_subnet:-$vpn_subnet}"

        if vpn_subnet=$(python3 - "$normalized_subnet" <<'PYTHON'
import ipaddress
import sys

try:
    print(ipaddress.IPv4Network(sys.argv[1], strict=False))
except ValueError:
    sys.exit(1)
PYTHON
        ); then
            break
        fi

        error "网段格式错误，例如 10.10.10.0/24。"
    done

    python3 - "$domain" "$port" "$vpn_subnet" <<'PYTHON'
import ipaddress
import re
import sys

domain, port, subnet = sys.argv[1:]
net = ipaddress.IPv4Network(subnet)

path = "/etc/ocserv/ocserv.conf"

values = {
    "tcp-port": port,
    "udp-port": port,
    "server-cert": f"/etc/letsencrypt/live/{domain}/fullchain.pem",
    "server-key": f"/etc/letsencrypt/live/{domain}/privkey.pem",
    "ipv4-network": str(net.network_address),
    "ipv4-netmask": str(net.netmask),
}

with open(path) as f:
    lines = f.readlines()

output = []

for line in lines:
    m = re.match(r"^\s*#?\s*([\w-]+)\s*=", line)

    if m and m.group(1) in values:
        continue

    if m and m.group(1) == "dns":
        continue

    output.append(line)

output.append("\n# VPS-INIT configuration\n")

for key, value in values.items():
    output.append(f"{key} = {value}\n")

output.append("dns = 1.1.1.1\n")
output.append("dns = 1.0.0.1\n")

with open(path, "w") as f:
    f.writelines(output)
PYTHON

    backup /etc/sysctl.d/99-forward.conf

    cat > /etc/sysctl.d/99-forward.conf <<'EOF'
net.ipv4.ip_forward=1
net.ipv6.conf.all.forwarding=1
EOF

    sysctl -p /etc/sysctl.d/99-forward.conf || return 1

    setup_ocserv_nat "$nic" "$vpn_subnet" || return 1

    if confirm "是否下载预设客户端证书 user.p12？"; then

        warn "如果源文件位于公开仓库，客户端私钥可能已经泄露。"

        install -d -m 700 /root/ocserv-client

        curl -fsSL "$REPO/user.p12" \
            -o /root/ocserv-client/user.p12 || return 1

        chmod 600 /root/ocserv-client/user.p12

        echo "客户端证书：/root/ocserv-client/user.p12"
    fi

    if ! ocserv -t -c /etc/ocserv/ocserv.conf; then
        restore /etc/ocserv/ocserv.conf
        error "ocserv 配置验证失败。"
        return 1
    fi

    systemctl enable ocserv || return 1
    systemctl restart ocserv || return 1

    if confirm "是否设置每周定时重启 ocserv？"; then
        setup_ocserv_cron || return 1
    fi

    fingerprint=$(
        openssl x509 \
            -sha1 \
            -in "/etc/letsencrypt/live/$domain/cert.pem" \
            -noout -fingerprint |
        cut -d= -f2 |
        tr -d ':' |
        tr '[:upper:]' '[:lower:]'
    )

    echo
    success "ocserv 配置完成。"
    echo "域名：$domain"
    echo "端口：$port"
    echo "出站网卡：$nic"
    echo "VPN 网段：$vpn_subnet"
    echo "SHA1 指纹：$fingerprint"

    systemctl status ocserv --no-pager

    return 0
}

# ============================================================
# 13 | 系统清理
# ============================================================

cleanup_system() {
    apt-get clean || return 1

    echo
    info "磁盘使用情况："
    df -h /

    echo
    info "内存使用情况："
    free -h

    echo
    info "日志使用情况："
    journalctl --disk-usage

    return 0
}

# ============================================================
# 14 | 执行结果汇总
# ============================================================

show_summary() {
    local item

    section "初始化结果"

    success "成功：${#SUCCESS[@]} 项"

    for item in "${SUCCESS[@]}"; do
        echo "  $item"
    done

    echo
    error "失败：${#FAILED[@]} 项"

    for item in "${FAILED[@]}"; do
        echo "  $item"
    done

    echo
    warn "跳过：${#SKIPPED[@]} 项"

    for item in "${SKIPPED[@]}"; do
        echo "  $item"
    done

    echo
    echo "配置备份：$BACKUP_DIR"

    success "所有初始化流程已结束。"
}

# ============================================================
# 主程序
# ============================================================

main() {
    initialize

    network_setup

    run_module "02 | SSH root 登录及双端口设置" setup_ssh

    run_module "03 | 系统时区设置" setup_timezone

    run_module "04 | AWS 主机名及 DNS 设置" setup_aws

    run_module "05 | 系统更新与常用软件安装" setup_packages

    run_module "06 | BBR、FQ、TCP Fast Open" setup_bbr

    run_module "07 | zram 内存优化" setup_zram

    run_module "08 | 系统日志容量限制" setup_journal

    certificate_setup

    run_module "10 | 3x-ui 安装及面板设置" setup_xui

    run_module "11 | Komari 安装及 HTTPS 反代" setup_komari

    run_module "12 | ocserv 安装及配置" setup_ocserv

    run_module "13 | APT 缓存清理" cleanup_system

    show_summary
}

main "$@"

VPS_INIT_SCRIPT

chmod 700 /root/vps-init.sh

bash -n /root/vps-init.sh && bash /root/vps-init.sh
