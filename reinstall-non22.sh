# 说明：适用于SSH端口非22的机器，比如zorocloud，自动获取ip和端口
# 会读取IP设置，静态IP，提示设置安装起密码
# zorocloud grub：/dev/vda
# 在另个SSH中输入：ssh -p root@ip 进入busybox，然后输入下面两个命令即可进行安装
# export TERM=xterm
# screen -d -r


#!/bin/bash

set -euo pipefail
umask 077

export PATH=/usr/local/sbin:/usr/local/bin:/usr/sbin:/usr/bin:/sbin:/bin

# ==================== 参数配置 ====================

MIRROR="https://deb.debian.org/debian"
URL="$MIRROR/dists/trixie/main/installer-amd64/current/images/netboot/debian-installer/amd64"

# ==================== 权限检查 ====================

if [[ "$(id -u)" -ne 0 ]]; then
    echo "错误：请使用 root 用户运行此脚本。"
    exit 1
fi

# ==================== 自动检测网络 ====================

echo "正在检测当前网络配置……"

ROUTE=$(ip -4 route get 1.1.1.1 2>/dev/null | head -n 1 || true)

IFACE=$(awk '{
    for(i=1;i<NF;i++)
        if($i=="dev") {print $(i+1); exit}
}' <<< "$ROUTE")

IP=$(awk '{
    for(i=1;i<NF;i++)
        if($i=="src") {print $(i+1); exit}
}' <<< "$ROUTE")

GATEWAY=$(awk '{
    for(i=1;i<NF;i++)
        if($i=="via") {print $(i+1); exit}
}' <<< "$ROUTE")

if [[ -z "$IFACE" || -z "$IP" || -z "$GATEWAY" ]]; then
    echo "错误：无法完整获取 IPv4 网络配置。"
    exit 1
fi

CIDR=$(ip -o -4 addr show dev "$IFACE" |
    awk -v ip="$IP" '{
        split($4,a,"/")
        if(a[1]==ip) {
            print $4
            exit
        }
    }')

if [[ -z "$CIDR" ]]; then
    echo "错误：无法获取 IPv4 子网前缀。"
    exit 1
fi

PREFIX="${CIDR#*/}"

MASK=$(( (0xffffffff << (32 - PREFIX)) & 0xffffffff ))

NETMASK=$(printf '%d.%d.%d.%d' \
    "$(( (MASK >> 24) & 255 ))" \
    "$(( (MASK >> 16) & 255 ))" \
    "$(( (MASK >> 8) & 255 ))" \
    "$(( MASK & 255 ))")

# 自动获取 DNS
get_dns() {
    awk '
        $1=="nameserver" &&
        $2 ~ /^[0-9]+\.[0-9]+\.[0-9]+\.[0-9]+$/ &&
        $2 !~ /^127\./ &&
        $2 != "0.0.0.0" &&
        !seen[$2]++ {
            print $2
        }
    ' "$1" | paste -sd ' ' -
}

DNS=$(get_dns /etc/resolv.conf)

if [[ -z "$DNS" && -f /run/systemd/resolve/resolv.conf ]]; then
    DNS=$(get_dns /run/systemd/resolve/resolv.conf)
fi

if [[ -z "$DNS" ]]; then
    DNS="1.1.1.1 8.8.8.8"
    echo "未检测到可用的 IPv4 DNS，将使用公共 DNS。"
fi

# ==================== 自动检测 SSH 端口 ====================

SSH_PORT=$(awk '{print $4}' <<< "${SSH_CONNECTION:-}")

if [[ -z "$SSH_PORT" ]]; then
    SSH_PORT=$(sshd -T 2>/dev/null |
        awk '$1=="port" && !found++ {print $2}' || true)
fi

if [[ ! "$SSH_PORT" =~ ^[0-9]{1,5}$ ]] ||
   (( 10#$SSH_PORT < 1 || 10#$SSH_PORT > 65535 )); then
    echo "错误：无法获取有效的 SSH 端口。"
    exit 1
fi

SSH_PORT=$((10#$SSH_PORT))

# ==================== 确认网络参数 ====================

echo
echo "检测到以下网络配置："
echo
echo "网络模式：静态 IPv4"
echo "网络接口：$IFACE"
echo "IPv4 地址：$IP"
echo "子网前缀：/$PREFIX"
echo "子网掩码：$NETMASK"
echo "默认网关：$GATEWAY"
echo "DNS 服务器：$DNS"
echo "SSH 端口：$SSH_PORT"
echo
echo "安装器及新系统将使用上述网络配置。"
echo "请确认 SSH 端口允许外部访问。"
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
    curl ca-certificates cpio gzip xz-utils \
    kexec-tools openssl

while true; do
    read -rsp "请输入安装器 root 登录密码：" PASSWORD
    echo

    if [[ -n "$PASSWORD" ]]; then
        break
    fi

    echo "错误：密码不能为空。"
done

PASSWORD_HASH=$(printf '%s\n' "$PASSWORD" | openssl passwd -6 -stdin)
unset PASSWORD

WORKDIR=$(mktemp -d /var/tmp/debian-install.XXXXXX)
cd "$WORKDIR"

# ==================== 下载安装器 ====================

curl -fLO "$URL/linux"
curl -fLO "$URL/initrd.gz"

curl -fsSL \
    "$MIRROR/dists/trixie/main/debian-installer/binary-amd64/Packages.xz" \
    | xz -dc > Packages

mkdir initrd
cd initrd

gzip -dc ../initrd.gz | cpio -idm --quiet

# ==================== 嵌入 SSH ====================

FILE=$(awk '
    BEGIN { RS=""; FS="\n" }
    $1 == "Package: openssh-server-udeb" {
        for (i=1; i<=NF; i++)
            if ($i ~ /^Filename: /) {
                sub(/^Filename: /, "", $i)
                print $i
                exit
            }
    }
' ../Packages)

test -n "$FILE"

curl -fsSL "$MIRROR/$FILE" -o ../openssh.udeb
dpkg-deb -x ../openssh.udeb .

test -x usr/sbin/sshd
test -x usr/bin/ssh-keygen

# ==================== 低内存优化 ====================

LOWMEM=$(find . -name S38lowmemwarn -type f -print -quit)

if [[ -n "$LOWMEM" ]]; then
    sed -i 's/lowmem_debconf lowmem\/low.*/:/' "$LOWMEM"
fi

# ==================== SSH 配置 ====================

printf '%s\n' "$PASSWORD_HASH" > ssh-password
unset PASSWORD_HASH

mkdir -p etc/ssh

cat > etc/ssh/sshd_config <<EOF
Port $SSH_PORT
PermitRootLogin yes
PasswordAuthentication yes
KbdInteractiveAuthentication no
PidFile /run/sshd.pid
EOF

# ==================== SSH 启动脚本 ====================

cat > start-ssh.sh <<'EOF'
#!/bin/sh
set -e

mkdir -p /run/sshd /root
chmod 755 /run/sshd

HASH=$(cat /ssh-password)

touch /etc/shadow
chmod 600 /etc/shadow

sed -i '/^root:/d' /etc/shadow
printf 'root:%s:1:0:99999:7:::\n' "$HASH" >> /etc/shadow

grep -q '^nogroup:' /etc/group ||
    echo 'nogroup:x:65534:' >> /etc/group

grep -q '^sshd:' /etc/passwd ||
    echo 'sshd:x:100:65534::/run/sshd:/bin/false' >> /etc/passwd

/usr/bin/ssh-keygen -A
/usr/sbin/sshd -t
/usr/sbin/sshd
EOF

chmod 755 start-ssh.sh

# ==================== 网络初始化钩子 ====================

NETCFG="var/lib/dpkg/info/netcfg.postinst"

test -f "$NETCFG"
mv "$NETCFG" "$NETCFG.original"

cat > "$NETCFG" <<'EOF'
#!/bin/sh

/bin/sh /var/lib/dpkg/info/netcfg.postinst.original "$@" || exit $?

if ! pidof sshd >/dev/null 2>&1; then
    /bin/sh /start-ssh.sh >> /var/log/custom-ssh.log 2>&1
fi

exit 0
EOF

chmod 755 "$NETCFG"

# ==================== Preseed ====================

cat > preseed.cfg <<EOF
d-i debian-installer/locale string en_US.UTF-8
d-i keyboard-configuration/xkb-keymap select us

d-i netcfg/choose_interface select auto
d-i netcfg/disable_autoconfig boolean true
d-i netcfg/disable_dhcp boolean true
d-i netcfg/get_ipaddress string $IP
d-i netcfg/get_netmask string $NETMASK
d-i netcfg/get_gateway string $GATEWAY
d-i netcfg/get_nameservers string $DNS
d-i netcfg/confirm_static boolean true
d-i netcfg/hostname string localhost
d-i netcfg/get_domain string

d-i base-installer/kernel/image string linux-image-cloud-amd64
d-i base-installer/install-recommends boolean false

tasksel tasksel/first multiselect ssh-server
d-i pkgsel/upgrade select safe-upgrade

d-i preseed/late_command string \
    rm -f /target/etc/apt/apt.conf.d/00InstallRecommends && \
    mkdir -p /target/etc/ssh/sshd_config.d && \
    echo "Port $SSH_PORT" > /target/etc/ssh/sshd_config.d/01-port.conf && \
    mkdir -p /target/run/sshd && \
    in-target /usr/sbin/sshd -t
EOF

# ==================== 重新打包 ====================

find . | cpio --quiet -o -H newc -R 0:0 \
    | gzip -1 > ../initrd-custom.gz

cd ..

gzip -t initrd-custom.gz

# ==================== 确认安装 ====================

echo
echo "安装器准备完成。"
echo
echo "网络模式：静态 IPv4"
echo "IPv4 地址：$IP"
echo "子网掩码：$NETMASK"
echo "默认网关：$GATEWAY"
echo "DNS 服务器：$DNS"
echo "SSH 端口：$SSH_PORT"
echo
echo "连接命令：ssh -p $SSH_PORT root@$IP"
echo
echo "进入 BusyBox 后执行："
echo "export TERM=xterm"
echo "screen -d -r"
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
    --append="auto=true priority=critical console=ttyS0,115200n8 console=tty0 panic=0"

test "$(cat /sys/kernel/kexec_loaded)" = "1"

sync
kexec -e
