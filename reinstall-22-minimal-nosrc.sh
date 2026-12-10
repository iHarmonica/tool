#!/bin/bash

# Debian 13 amd64 KVM VPS / SSH Installer 22 / 手动分区
# 不适用于独立服务器或 LXC；不自动修改磁盘分区。
set -e
set -o pipefail
umask 077

export PATH=/usr/local/sbin:/usr/local/bin:/usr/sbin:/usr/bin:/sbin:/bin

[[ $EUID -eq 0 ]] || { echo '请使用 root 执行。'; exit 1; }
[[ $(uname -m) == x86_64 ]] || { echo '仅支持 amd64。'; exit 1; }
if command -v systemd-detect-virt >/dev/null && systemd-detect-virt --container --quiet; then
    echo '不支持容器内 kexec 重装。'; exit 1
fi
command -v apt-get >/dev/null || { echo '当前系统需要支持 APT。'; exit 1; }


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
# 临时安装器密码：不沿用公开固定密码
INSTALLER_PASSWORD=$(od -An -N16 -tx1 /dev/urandom | tr -d ' \n')
echo "SSH 密码：$INSTALLER_PASSWORD"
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
trap 'cd /; rm -rf -- "$WORKDIR"' EXIT
cd "$WORKDIR"

URL="https://deb.debian.org/debian/dists/trixie/main/installer-amd64/current/images/netboot/debian-installer/amd64"

curl -fLO "$URL/linux"
curl -fLO "$URL/initrd.gz"

mkdir initrd
cd initrd

gzip -dc ../initrd.gz | cpio -idm --quiet

# 保留官方低内存检测，不屏蔽内存不足警告。

# ==================== 基础 Preseed ====================

cat > preseed.cfg <<'EOF'
d-i debian-installer/locale string en_US.UTF-8
d-i keyboard-configuration/xkb-keymap select us

d-i netcfg/choose_interface select auto
d-i netcfg/hostname string localhost
d-i netcfg/get_domain string

d-i anna/choose_modules string network-console

d-i base-installer/kernel/image string linux-image-cloud-amd64
d-i base-installer/install-recommends boolean false

d-i localechooser/supported-locales multiselect en_US.UTF-8
# 跳过标准工具集，显式安装 SSH 与 HTTPS 证书。
d-i pkgsel/run_tasksel boolean false
d-i pkgsel/include string openssh-server ca-certificates
popularity-contest popularity-contest/participate boolean false
d-i apt-setup/services-select multiselect security, updates
# 禁用源码软件源（deb-src），保留二进制软件源及安全更新。
d-i apt-setup/enable-source-repositories boolean false
d-i pkgsel/upgrade select safe-upgrade

d-i preseed/late_command string /bin/sh /scripts/minimal-cleanup.sh
EOF

# 临时 SSH 密码仅使用十六进制，避免 preseed 转义问题。
printf 'd-i network-console/password password %s\nd-i network-console/password-again password %s\n' \
    "$INSTALLER_PASSWORD" "$INSTALLER_PASSWORD" >> preseed.cfg

# ==================== 精简钩子 ====================
# 官方 base-installer.d 在 debootstrap 后、APT 配置前运行。
mkdir -p usr/lib/base-installer.d usr/lib/post-base-installer.d scripts
cat > usr/lib/base-installer.d/90-minimal <<'HOOK'
#!/bin/sh
set -e
mkdir -p /target/etc/dpkg/dpkg.cfg.d /target/etc/apt/apt.conf.d
cat > /target/etc/dpkg/dpkg.cfg.d/01-minimal <<'EOF'
path-exclude=/usr/share/doc/*
path-include=/usr/share/doc/*/copyright
path-exclude=/usr/share/man/*
path-exclude=/usr/share/info/*
path-exclude=/usr/share/locale/*
path-include=/usr/share/locale/locale.alias
EOF
cat > /target/etc/apt/apt.conf.d/99minimal <<'EOF'
APT::Install-Recommends "false";
APT::Install-Suggests "false";
Acquire::Languages "none";
Acquire::GzipIndexes "true";
Dir::Cache::pkgcache "";
Dir::Cache::srcpkgcache "";
EOF
HOOK

# 内核安装前设置 initramfs；保留 Debian 默认 MODULES 策略。
cat > usr/lib/post-base-installer.d/90-minimal-initramfs <<'HOOK'
#!/bin/sh
set -e
mkdir -p /target/etc/initramfs-tools/conf.d
printf '%s\n' 'COMPRESS=gzip' > /target/etc/initramfs-tools/conf.d/99minimal
HOOK

# 安装结束后清理基础系统已解包的资源；在目标系统内运行，
# 避免绝对符号链接意外指向安装器自身。保留目录及版权链接。
cat > scripts/minimal-cleanup.sh <<'HOOK'
#!/bin/sh
set -e
[ -f /target/etc/debian_version ] || exit 1
# 再次写入持久配置，防止安装器后续覆盖。
/bin/sh /usr/lib/base-installer.d/90-minimal
mkdir -p /target/etc/systemd/journald.conf.d
cat > /target/etc/systemd/journald.conf.d/99minimal.conf <<'EOF'
[Journal]
SystemMaxUse=32M
RuntimeMaxUse=32M
EOF
in-target /bin/sh -ec '
    printf "%s\n" "LANG=C.UTF-8" > /etc/default/locale
    # Debian 13 的 PAM locale 路径也可能使用 /etc/locale.conf。
    printf "%s\n" "LANG=C.UTF-8" > /etc/locale.conf
    # 不卸载 locales 或强行删除 glibc 数据；只停止生成额外 locale。
    if [ -f /etc/locale.gen ]; then
        sed -i "/^[[:space:]]*#/! s/^[[:space:]]*[^[:space:]#]/# &/" /etc/locale.gen
        if command -v locale-gen >/dev/null 2>&1; then locale-gen; fi
    fi
    # 保留版权文件、符号链接以及软件包目录。
    if [ -d /usr/share/doc ]; then
        find /usr/share/doc -type f ! -name copyright -delete
    fi
    for dir in /usr/share/man /usr/share/info /usr/share/locale; do
        [ -d "$dir" ] || continue
        find "$dir" -type f ! -name locale.alias -delete
    done
    apt-get clean
    rm -f /var/cache/apt/pkgcache.bin /var/cache/apt/srcpkgcache.bin
    # 保留 lists/partial、lock 等目录结构，只清理索引文件。
    find /var/lib/apt/lists -maxdepth 1 -type f ! -name lock -delete
'
HOOK
chmod 755 usr/lib/base-installer.d/90-minimal \
    usr/lib/post-base-installer.d/90-minimal-initramfs scripts/minimal-cleanup.sh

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

echo "登录密码：$INSTALLER_PASSWORD"
echo
echo "警告：执行后当前 SSH 连接将断开。"
echo "请在 SSH Installer 中手动选择分区、用户、密码和 GRUB。"
echo "新系统不含 APT 索引，首次安装软件前请执行 apt update。"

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
