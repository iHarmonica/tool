# 不适用于独立服务器，本脚本为 cloud 内核，独立服务器需要标准内核
# 适用于 SSH 22 端口可用的 kexec 方式重装，SSH 非 22 端口，需使用 reinstall-non22.sh 脚本
# grub /dev/nvme0n1
# kurun grub /dev/vda 安全完cloud内核：727MB（保号一个旧内核，删除旧内核后：672MB）
# Cloudnium grub /dev/sda

#!/bin/bash

set -e
set -o pipefail
umask 077

export PATH=/usr/local/sbin:/usr/local/bin:/usr/sbin:/usr/bin:/sbin:/bin

# ==================== 自动检测网络 ====================

echo "正在检测当前网络配置……"

get_route_field() {
    awk -v key="$1" '{
        for(i=1;i<NF;i++)
            if($i==key) {
                print $(i+1)
                exit
            }
    }'
}

# 检测 IPv4
ROUTE4=$(ip -4 route get 1.1.1.1 2>/dev/null || true)

IFACE4=$(get_route_field dev <<< "$ROUTE4")
IPV4=$(get_route_field src <<< "$ROUTE4")
GATEWAY4=$(get_route_field via <<< "$ROUTE4")

PREFIX4=""
NETMASK4=""

if [[ -n "$IFACE4" && -n "$IPV4" ]]; then
    PREFIX4=$(ip -o -4 addr show dev "$IFACE4" |
        awk -v ip="$IPV4" '{
            split($4,a,"/")
            if(a[1]==ip) {
                print a[2]
                exit
            }
        }')
fi

if [[ -n "$PREFIX4" ]]; then
    MASK=$(( (0xffffffff << (32 - PREFIX4)) & 0xffffffff ))

    NETMASK4=$(printf '%d.%d.%d.%d' \
        "$(( (MASK >> 24) & 255 ))" \
        "$(( (MASK >> 16) & 255 ))" \
        "$(( (MASK >> 8) & 255 ))" \
        "$(( MASK & 255 ))")
fi

# 检测 IPv6
ROUTE6=$(ip -6 route get 2606:4700:4700::1111 2>/dev/null || true)

IFACE6=$(get_route_field dev <<< "$ROUTE6")
IPV6=$(get_route_field src <<< "$ROUTE6")
GATEWAY6=$(get_route_field via <<< "$ROUTE6")

PREFIX6=""

if [[ -n "$IFACE6" && -n "$IPV6" ]]; then
    PREFIX6=$(ip -o -6 addr show dev "$IFACE6" |
        awk -v ip="$IPV6" '{
            split($4,a,"/")
            if(a[1]==ip) {
                print a[2]
                exit
            }
        }')
fi

# ==================== 检测 DNS ====================

get_dns() {
    awk -v family="$1" '
        $1=="nameserver" {
            if(family==4 &&
               $2 ~ /^[0-9]+\.[0-9]+\.[0-9]+\.[0-9]+$/ &&
               $2 !~ /^127\./ &&
               $2 != "0.0.0.0" &&
               !seen[$2]++)
                print $2

            if(family==6 &&
               $2 ~ /:/ &&
               $2 != "::1" &&
               $2 != "::" &&
               tolower($2) !~ /^fe80:/ &&
               !seen[$2]++)
                print $2
        }
    ' "$2" | paste -sd ' ' -
}

DNS4=$(get_dns 4 /etc/resolv.conf)
DNS6=$(get_dns 6 /etc/resolv.conf)

if [[ -f /run/systemd/resolve/resolv.conf ]]; then
    if [[ -z "$DNS4" ]]; then
        DNS4=$(get_dns 4 /run/systemd/resolve/resolv.conf)
    fi

    if [[ -z "$DNS6" ]]; then
        DNS6=$(get_dns 6 /run/systemd/resolve/resolv.conf)
    fi
fi

DNS4="${DNS4:-1.1.1.1 1.0.0.1}"
DNS6="${DNS6:-2606:4700:4700::1111 2606:4700:4700::1001}"

# ==================== 显示检测结果 ====================

echo
echo "当前网络配置："
echo

if [[ -n "$IPV4" ]]; then
    echo "IPv4 网卡：$IFACE4"
    echo "IPv4 地址：$IPV4"
    echo "IPv4 前缀：/${PREFIX4:-未知}"
    echo "IPv4 掩码：${NETMASK4:-未知}"
    echo "IPv4 网关：${GATEWAY4:-未检测到}"
    echo "IPv4 DNS：$DNS4"
else
    echo "IPv4：未检测到可用路由地址"
fi

echo

if [[ -n "$IPV6" ]]; then
    echo "IPv6 网卡：$IFACE6"
    echo "IPv6 地址：$IPV6"
    echo "IPv6 前缀：/${PREFIX6:-未知}"
    echo "IPv6 网关：${GATEWAY6:-未检测到}"
    echo "IPv6 DNS：$DNS6"
else
    echo "IPv6：未检测到可用路由地址"
fi

# ==================== 选择网络模式 ====================

while true; do
    echo
    echo "请选择安装器网络配置方式，本脚本【不适用于独立服务器】："
    echo "1. DHCP / 自动网络配置 [适用于大多数机器，例如：阿里云/AWS]"
    echo "2. 静态 IPv4 [适用于：Kurun/Cloudnium]"
    echo "3. 静态 IPv6 [适用于IPv6网络，例如：Kumo/BIGLOBE]"
    echo "0. 退出"
    echo

    read -rp "请输入选项 [0-3]：" CHOICE

    case "$CHOICE" in
        1)
            NETWORK_MODE="dhcp"
            break
            ;;

        2)
            if [[ -z "$IPV4" || -z "$NETMASK4" ||
                  -z "$GATEWAY4" ]]; then
                echo "错误：IPv4 网络参数不完整。"
                continue
            fi

            NETWORK_MODE="ipv4"
            break
            ;;

        3)
            if [[ -z "$IPV6" || -z "$PREFIX6" ||
                  -z "$GATEWAY6" ]]; then
                echo "错误：IPv6 网络参数不完整。"
                continue
            fi

            NETWORK_MODE="ipv6"
            break
            ;;

        0)
            exit 0
            ;;

        *)
            echo "输入错误，请重新选择。"
            ;;
    esac
done

# ==================== 确认网络配置 ====================

echo
echo "安装器将使用以下网络配置："

case "$NETWORK_MODE" in
    dhcp)
        echo "网络模式：自动网络配置"
        echo "IP 地址、网关及 DNS 由安装器自动获取。"
        ;;

    ipv4)
        echo "网络模式：静态 IPv4"
        echo "IPv4 地址：$IPV4"
        echo "子网掩码：$NETMASK4"
        echo "默认网关：$GATEWAY4"
        echo "DNS：$DNS4"
        ;;

    ipv6)
        echo "网络模式：静态 IPv6"
        echo "IPv6 地址：$IPV6"
        echo "子网前缀：/$PREFIX6"
        echo "默认网关：$GATEWAY6"
        echo "DNS：$DNS6"
        ;;
esac

echo
echo "SSH 用户：installer"
echo "SSH 端口：22"
echo "SSH 密码：abc123"
echo

while true; do
    read -rp "确认使用上述配置？[yes/y/no/n]：" CONFIRM

    case "${CONFIRM,,}" in
        yes|y) break ;;
        no|n) exit 0 ;;
        *) echo "输入错误，请重新输入。" ;;
    esac
done

# ==================== 安装准备 ====================

apt update

apt install -y --no-install-recommends \
    curl ca-certificates cpio gzip kexec-tools

WORKDIR=$(mktemp -d /tmp/debian-install.XXXXXX)
cd "$WORKDIR"

URL="https://deb.debian.org/debian/dists/trixie/main/installer-amd64/current/images/netboot/debian-installer/amd64"

curl -fLO "$URL/linux"
curl -fLO "$URL/initrd.gz"

mkdir initrd
cd initrd

gzip -dc ../initrd.gz | cpio -idm --quiet

# ==================== 低内存优化 ====================

LOWMEM=$(find . -name S38lowmemwarn -type f -print -quit)

if [[ -n "$LOWMEM" ]]; then
    sed -i 's/lowmem_debconf lowmem\/low.*/:/' "$LOWMEM"
fi

# ==================== 基础 Preseed ====================

cat > preseed.cfg <<'EOF'
d-i debian-installer/locale string en_US.UTF-8
d-i keyboard-configuration/xkb-keymap select us

d-i netcfg/choose_interface select auto
d-i netcfg/hostname string localhost
d-i netcfg/get_domain string

d-i anna/choose_modules string network-console
d-i network-console/password password abc123
d-i network-console/password-again password abc123

d-i base-installer/kernel/image string linux-image-cloud-amd64
d-i base-installer/install-recommends boolean false

tasksel tasksel/first multiselect ssh-server
d-i pkgsel/upgrade select safe-upgrade

d-i preseed/late_command string rm -f /target/etc/apt/apt.conf.d/00InstallRecommends
EOF

# ==================== 网络 Preseed ====================

case "$NETWORK_MODE" in
    dhcp)
        cat >> preseed.cfg <<'EOF'

d-i netcfg/disable_autoconfig boolean false
d-i netcfg/disable_dhcp boolean false
EOF
        ;;

    ipv4)
        cat >> preseed.cfg <<EOF

d-i netcfg/disable_autoconfig boolean true
d-i netcfg/disable_dhcp boolean true
d-i netcfg/get_ipaddress string $IPV4
d-i netcfg/get_netmask string $NETMASK4
d-i netcfg/get_gateway string $GATEWAY4
d-i netcfg/get_nameservers string $DNS4
d-i netcfg/confirm_static boolean true
EOF
        ;;

    ipv6)
        cat >> preseed.cfg <<EOF

d-i netcfg/disable_autoconfig boolean true
d-i netcfg/disable_dhcp boolean true
d-i netcfg/get_ipaddress string $IPV6/$PREFIX6
d-i netcfg/get_gateway string $GATEWAY6
d-i netcfg/get_nameservers string $DNS6
d-i netcfg/confirm_static boolean true
EOF
        ;;
esac

# ==================== 重新打包 ====================

find . | cpio --quiet -o -H newc -R 0:0 \
    | gzip -1 > ../initrd-custom.gz

cd ..

gzip -t initrd-custom.gz

# ==================== 最终确认 ====================

echo
echo "Debian 13 安装器准备完成。"
echo

case "$NETWORK_MODE" in
    dhcp)
        echo "连接命令：ssh installer@服务器IP"
        echo "注意：自动获取的 IP 地址可能发生变化。"
        ;;

    ipv4)
        echo "连接命令：ssh -4 installer@$IPV4"
        ;;

    ipv6)
        echo "连接命令：ssh -6 installer@$IPV6"
        ;;
esac

echo "登录密码：abc123"
echo
echo "警告：执行后当前 SSH 连接将断开。"

while true; do
    read -rp "确认进入安装器？[yes/y/no/n]：" CONFIRM

    case "${CONFIRM,,}" in
        yes|y) break ;;
        no|n) exit 0 ;;
        *) echo "输入错误，请重新输入。" ;;
    esac
done

# ==================== 启动安装器 ====================

kexec -l linux --initrd=initrd-custom.gz \
    --append="auto=true priority=critical"

test "$(cat /sys/kernel/kexec_loaded)" = "1"

sync
kexec -e
