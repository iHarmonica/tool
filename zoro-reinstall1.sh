
set -e
set -o pipefail
umask 077

export PATH=/usr/local/sbin:/usr/local/bin:/usr/sbin:/usr/bin:/sbin:/bin

# 网络参数
IP="61.13.236.53"
PREFIX="24"
NETMASK="255.255.255.0"
GATEWAY="61.13.236.1"
DNS="1.1.1.1 8.8.8.8"
SSH_PORT="17236"

# Debian 官方镜像
MIRROR="https://deb.debian.org/debian"
URL="$MIRROR/dists/trixie/main/installer-amd64/current/images/netboot/debian-installer/amd64"

apt update
apt install -y --no-install-recommends \
    curl cpio gzip xz-utils kexec-tools openssl

read -rsp "请输入安装器 root 登录密码：" PASSWORD
echo
test -n "$PASSWORD"

PASSWORD_HASH=$(printf '%s\n' "$PASSWORD" | openssl passwd -6 -stdin)
unset PASSWORD

WORKDIR=$(mktemp -d /var/tmp/debian-install.XXXXXX)
cd "$WORKDIR"

# 下载安装器
curl -fLO "$URL/linux"
curl -fLO "$URL/initrd.gz"

# 下载 UDEB 软件包索引
curl -fsSL \
    "$MIRROR/dists/trixie/main/debian-installer/binary-amd64/Packages.xz" \
    | xz -dc > Packages

mkdir initrd
cd initrd

gzip -dc ../initrd.gz | cpio -idm --quiet

# 下载并解包 UDEB
download_udeb() {
    local pkg="$1"
    local file

    file=$(awk -v pkg="$pkg" '
        BEGIN { RS=""; FS="\n" }
        $1 == "Package: " pkg {
            for (i=1; i<=NF; i++)
                if ($i ~ /^Filename: /) {
                    sub(/^Filename: /, "", $i)
                    print $i
                    exit
                }
        }
    ' ../Packages)

    if [ -z "$file" ]; then
        echo "错误：找不到 $pkg" >&2
        return 1
    fi

    curl -fsSL "$MIRROR/$file" -o "../$pkg.udeb"
    dpkg-deb -x "../$pkg.udeb" .
}

# 提前嵌入 SSH 程序
download_udeb openssh-server-udeb

# 检查必要程序
test -x usr/sbin/sshd
test -x usr/bin/ssh-keygen

# 跳过低内存警告
LOWMEM=$(find . -name S38lowmemwarn -type f -print -quit)

if [ -n "$LOWMEM" ]; then
    sed -i 's/lowmem_debconf lowmem\/low.*/:/' "$LOWMEM"
fi

# 保存安装器密码哈希
mkdir -p configs
printf '%s\n' "$PASSWORD_HASH" > configs/password
chmod 600 configs/password
unset PASSWORD_HASH

# 保存原网卡 MAC 地址
IFACE=$(ip -4 route show default | awk 'NR==1 {
    for(i=1;i<=NF;i++)
        if($i=="dev") print $(i+1)
}')

test -n "$IFACE"
MAC=$(cat "/sys/class/net/$IFACE/address")

# 保存网络配置
cat > configs/network <<EOF
IP='$IP'
PREFIX='$PREFIX'
GATEWAY='$GATEWAY'
DNS='$DNS'
MAC='$MAC'
SSH_PORT='$SSH_PORT'
EOF

# 安装器独立 SSH 服务
cat > start-ssh.sh <<'EOF'
#!/bin/sh

set -e

. /configs/network

mkdir -p /run/sshd /etc/ssh /root
chmod 755 /run/sshd

# 配置 root 账户密码
HASH=$(cat /configs/password)

touch /etc/shadow

sed -i '/^root:/d' /etc/shadow
printf 'root:%s:1:0:99999:7:::\n' "$HASH" >> /etc/shadow

grep -q '^nogroup:' /etc/group ||
    echo 'nogroup:x:65534:' >> /etc/group

grep -q '^sshd:' /etc/passwd ||
    echo 'sshd:x:100:65534::/run/sshd:/bin/false' >> /etc/passwd

# 配置 SSH
cat > /etc/ssh/sshd_config <<CONFIG
Port $SSH_PORT
AddressFamily inet
ListenAddress 0.0.0.0
PermitRootLogin yes
PasswordAuthentication yes
KbdInteractiveAuthentication no
UsePAM no
PidFile /run/sshd.pid
CONFIG

# 生成 SSH 主机密钥
/usr/bin/ssh-keygen -A

# 检查配置
/usr/sbin/sshd -t

# 启动 SSH
/usr/sbin/sshd

echo "SSH server started on port $SSH_PORT" >> /var/log/syslog
EOF

chmod 755 start-ssh.sh

# 网络初始化脚本
cat > setup-network.sh <<'EOF'
#!/bin/sh

set -e

. /configs/network

IFACE=""

# 根据原网卡 MAC 地址识别网卡
for n in /sys/class/net/*; do
    [ -f "$n/address" ] || continue

    if [ "$(cat "$n/address")" = "$MAC" ]; then
        IFACE="${n##*/}"
        break
    fi
done

if [ -z "$IFACE" ]; then
    echo "Cannot find original network interface" >&2
    exit 1
fi

ip link set "$IFACE" up
ip -4 addr replace "$IP/$PREFIX" dev "$IFACE"
ip -4 route replace default via "$GATEWAY" dev "$IFACE" onlink

: > /etc/resolv.conf

for server in $DNS; do
    echo "nameserver $server" >> /etc/resolv.conf
done

echo "Network configured: $IFACE $IP/$PREFIX" >> /var/log/syslog

/bin/sh /start-ssh.sh
EOF

chmod 755 setup-network.sh

# 新系统 SSH 端口配置
cat > configure-target.sh <<EOF
#!/bin/sh

set -e

rm -f /target/etc/apt/apt.conf.d/00InstallRecommends

mkdir -p /target/etc/ssh/sshd_config.d

printf 'Port %s\n' "$SSH_PORT" \
    > /target/etc/ssh/sshd_config.d/01-port.conf

mkdir -p /target/run/sshd

in-target /usr/sbin/sshd -t
EOF

chmod 755 configure-target.sh

# Debian Preseed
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

d-i preseed/late_command string /bin/sh /configure-target.sh
EOF

# 在官方网络初始化之后启动自定义网络及 SSH
NETCFG="var/lib/dpkg/info/netcfg.postinst"

test -f "$NETCFG"

mv "$NETCFG" "$NETCFG.original"

cat > "$NETCFG" <<'EOF'
#!/bin/sh

/bin/sh /var/lib/dpkg/info/netcfg.postinst.original "$@"
RESULT=$?

if [ "$RESULT" -ne 0 ]; then
    exit "$RESULT"
fi

/bin/sh /setup-network.sh >> /var/log/custom-network.log 2>&1

exit 0
EOF

chmod 755 "$NETCFG"

# 重新打包 initrd
find . | cpio --quiet -o -H newc -R 0:0 \
    | gzip -1 > ../initrd-custom.gz

cd ..

gzip -t initrd-custom.gz

echo
echo "安装器准备完成"
echo "网卡：$IFACE"
echo "MAC：$MAC"
echo "IPv4：$IP/$PREFIX"
echo "网关：$GATEWAY"
echo "DNS：$DNS"
echo "SSH 端口：$SSH_PORT"
echo
echo "安装器连接命令："
echo "ssh -p $SSH_PORT root@$IP"
echo
echo "警告：执行后当前 SSH 连接将断开。"

while true; do
    read -rp "确认进入安装器？[yes/y/no/n]：" CONFIRM

    case "$CONFIRM" in
        yes|y|YES|Y) break ;;
        no|n|NO|N) exit 0 ;;
        *) echo "输入错误，请重新输入。" ;;
    esac
done

# 加载安装器内核
kexec -l linux --initrd=initrd-custom.gz \
    --append="auto=true priority=critical console=ttyS0,115200n8 console=tty0 panic=0"

# 检查加载状态
test "$(cat /sys/kernel/kexec_loaded)" = "1"

sync
kexec -e
