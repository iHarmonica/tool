在1的基础上精简，固定IP可以完成安装

ssh -p 17236 root@ip
进入busybox后执行：
export TERM=xterm
screen -d -r

NETWORK_MODE="dhcp"
SSH_PORT="17236"





#!/bin/bash

set -euo pipefail
umask 077

export PATH=/usr/local/sbin:/usr/local/bin:/usr/sbin:/usr/bin:/sbin:/bin

# ==================== 参数配置 ====================

# 网络模式：dhcp 或 static
NETWORK_MODE="static"

# 静态网络参数（DHCP 模式下忽略）
IP="61.13.236.53"
NETMASK="255.255.255.0"
GATEWAY="61.13.236.1"
DNS="1.1.1.1 8.8.8.8"

# 安装器及新系统 SSH 端口
SSH_PORT="17236"

# Debian 官方镜像
MIRROR="https://deb.debian.org/debian"
URL="$MIRROR/dists/trixie/main/installer-amd64/current/images/netboot/debian-installer/amd64"

# ==================== 安装准备 ====================

apt update
apt install -y --no-install-recommends \
    curl cpio gzip xz-utils kexec-tools openssl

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
d-i netcfg/hostname string localhost
d-i netcfg/get_domain string

d-i base-installer/kernel/image string linux-image-cloud-amd64
d-i base-installer/install-recommends boolean false

tasksel tasksel/first multiselect ssh-server
d-i pkgsel/upgrade select safe-upgrade

d-i preseed/late_command string \
    rm -f /target/etc/apt/apt.conf.d/00InstallRecommends; \
    mkdir -p /target/etc/ssh/sshd_config.d; \
    echo "Port $SSH_PORT" > /target/etc/ssh/sshd_config.d/01-port.conf; \
    mkdir -p /target/run/sshd; \
    in-target /usr/sbin/sshd -t
EOF

# ==================== 网络模式 ====================

case "$NETWORK_MODE" in
    dhcp)
        cat >> preseed.cfg <<'EOF'
d-i netcfg/disable_autoconfig boolean false
d-i netcfg/disable_dhcp boolean false
EOF
        ;;

    static)
        cat >> preseed.cfg <<EOF
d-i netcfg/disable_autoconfig boolean true
d-i netcfg/disable_dhcp boolean true
d-i netcfg/get_ipaddress string $IP
d-i netcfg/get_netmask string $NETMASK
d-i netcfg/get_gateway string $GATEWAY
d-i netcfg/get_nameservers string $DNS
d-i netcfg/confirm_static boolean true
EOF
        ;;

    *)
        echo "错误：网络模式只能是 dhcp 或 static。"
        exit 1
        ;;
esac

# ==================== 重新打包 ====================

find . | cpio --quiet -o -H newc -R 0:0 \
    | gzip -1 > ../initrd-custom.gz

cd ..

gzip -t initrd-custom.gz

# ==================== 确认安装 ====================

echo
echo "安装器准备完成。"
echo "网络模式：$NETWORK_MODE"
echo "SSH 端口：$SSH_PORT"

if [[ "$NETWORK_MODE" == "static" ]]; then
    echo "IPv4：$IP"
    echo "子网掩码：$NETMASK"
    echo "网关：$GATEWAY"
    echo "DNS：$DNS"
    echo "连接命令：ssh -p $SSH_PORT root@$IP"
else
    echo "连接命令：ssh -p $SSH_PORT root@服务器IP"
    echo "注意：DHCP 分配的地址可能发生变化。"
fi

echo "进入 BusyBox 后执行：screen -d -r"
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

# ==================== 启动安装器 ====================

kexec -l linux --initrd=initrd-custom.gz \
    --append="auto=true priority=critical console=ttyS0,115200n8 console=tty0 panic=0"

test "$(cat /sys/kernel/kexec_loaded)" = "1"

sync
kexec -e
