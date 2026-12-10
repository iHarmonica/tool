#!/bin/bash
# Debian 13 amd64：独立服务器 / KVM VPS 自动检测网络重装，SSH Installer 手动分区。
# 执行后自动进入安装器；不适用于 LXC。

# 任一命令失败立即停止，管道中的错误也不忽略。
set -eo pipefail
# 限制临时文件权限，避免泄露安装器密码。
umask 077
# 确保 root 管理命令可以找到。
export PATH=/usr/local/sbin:/usr/local/bin:/usr/sbin:/usr/bin:/sbin:/bin
# 禁止 APT 安装依赖时弹出交互配置。
export DEBIAN_FRONTEND=noninteractive

# 禁止在非 root、非 amd64 或容器环境执行；这些是检查，不是确认询问。
[ "$EUID" = 0 ] && [ "$(uname -m)" = x86_64 ] || { echo '需要 root 和 amd64'; exit 1; }
if command -v systemd-detect-virt >/dev/null && systemd-detect-virt --container --quiet; then
    echo '不支持容器内 kexec'; exit 1
fi
# 更新当前系统的软件包索引。
apt-get update
# 安装下载、解包、压缩和 kexec 所需工具。
printf '%s\n' 'kexec-tools kexec-tools/load_kexec boolean false' | debconf-set-selections
apt-get install -y --no-install-recommends curl ca-certificates cpio gzip kexec-tools iproute2

# ==================== 网络检测与选择 ====================
# 查询内核实际选用的出口路由（不发送网络数据包）。
# 从路由中提取 dev、src、via，分别代表网卡、源地址和网关。
field() { awk -v k="$1" '{for(i=1;i<NF;i++) if($i==k){print $(i+1); exit}}'; }
# 根据源地址找到网卡上对应的 CIDR 前缀，避免误用其他地址的前缀。
for family in 4 6; do
    dest=1.1.1.1
    [ "$family" = 4 ] || dest=2606:4700:4700::1111
    route=$(ip -"$family" route get "$dest" 2>/dev/null || true)
    dev=$(field dev <<< "$route")
    addr=$(field src <<< "$route")
    gw=$(field via <<< "$route")
    prefix=
    if [ -n "$dev" ] && [ -n "$addr" ]; then
        prefix=$(ip -o -"$family" addr show dev "$dev" | awk -v a="$addr" '{split($4,p,"/"); if(p[1]==a){print p[2]; exit}}')
    fi
    # 保存两种地址族的检测结果，不要求机器同时具备双栈。
    printf -v "IPV$family" '%s' "$addr"
    printf -v "PREFIX$family" '%s' "$prefix"
    printf -v "GATEWAY$family" '%s' "$gw"
    printf -v "IFACE$family" '%s' "$dev"
done
# 将 IPv4 CIDR 前缀转换为安装器需要的点分十进制掩码。
NETMASK4=
if [ -n "$PREFIX4" ]; then
    mask=$(( (0xffffffff << (32-PREFIX4)) & 0xffffffff ))
    NETMASK4=$(printf '%d.%d.%d.%d' "$((mask>>24&255))" "$((mask>>16&255))" "$((mask>>8&255))" "$((mask&255))")
fi
# 静态模式使用固定 Cloudflare DNS；自动模式由安装器获取 DNS。
DNS4='1.1.1.1 1.0.0.1'
DNS6='2606:4700:4700::1111 2606:4700:4700::1001'
# 显示检测结果；路由存在不代表互联网一定连通。
printf 'IPv4: %s/%s  网卡: %s  掩码: %s  网关: %s\n' "$IPV4" "$PREFIX4" "$IFACE4" "$NETMASK4" "$GATEWAY4"
printf 'IPv6: %s/%s  网卡: %s  网关: %s\n' "$IPV6" "$PREFIX6" "$IFACE6" "$GATEWAY6"
# 分别查询公网出口 IPv4 和 IPv6；仅用于显示 SSH 地址，不用于网卡配置。
# 禁用代理，限制等待时间；某一地址族不可用时继续执行。
PUBLIC4=$(curl -4 --noproxy '*' -fsS --connect-timeout 4 --max-time 8 https://api64.ipify.org 2>/dev/null || true)
PUBLIC6=$(curl -6 --noproxy '*' -fsS --connect-timeout 4 --max-time 8 https://api64.ipify.org 2>/dev/null || true)
# 简单检查返回格式，避免将错误页面作为 SSH 地址。
[[ $PUBLIC4 =~ ^[0-9]+\.[0-9]+\.[0-9]+\.[0-9]+$ ]] || PUBLIC4=
[[ $PUBLIC6 == *:* && $PUBLIC6 =~ ^[0-9a-fA-F:]+$ ]] || PUBLIC6=
printf '公网 IPv4: %s\n公网 IPv6: %s\n' "${PUBLIC4:-未检测到}" "${PUBLIC6:-未检测到}"
# 选择自动配置、静态 IPv4 或静态 IPv6；无效参数直接退出。
printf '1. DHCP / 自动配置[大厂云：阿里云/AWS]\n2. 静态 IPv4[VPS/服务器]\n3. 静态 IPv6[Kumo/BIGLOBE]\n'
read -rp '请选择 [1-3]：' CHOICE
case "$CHOICE" in
    1) NETWORK_MODE=dhcp; SSH_HOST=${PUBLIC4:-$PUBLIC6} ;;
    2) NETWORK_MODE=ipv4; SSH_HOST=$PUBLIC4
       [ -n "$IPV4" ] && [ -n "$NETMASK4" ] && [ -n "$GATEWAY4" ] || { echo 'IPv4 参数不完整'; exit 1; } ;;
    3) NETWORK_MODE=ipv6; SSH_HOST=$PUBLIC6
       [ -n "$IPV6" ] && [ -n "$PREFIX6" ] && [ -n "$GATEWAY6" ] || { echo 'IPv6 参数不完整'; exit 1; } ;;
    *) echo '无效选项'; exit 1 ;;
esac

# 选择目标系统内核：独立物理服务器使用标准内核，VPS 使用 Cloud 内核。
read -rp '是否为独立物理服务器？[y/N]：' SERVER
case "${SERVER,,}" in
    y|yes) KERNEL=linux-image-amd64 ;;
    n|no|'') KERNEL=linux-image-cloud-amd64 ;;
    *) echo '无效选项'; exit 1 ;;
esac
echo "目标系统内核：$KERNEL"

# 使用固定工作目录；仅删除该专用目录中的上次重装残留。
# 不设置退出清理：成功重装后旧文件会随根分区格式化消失。
rm -rf -- /root/debian-install
mkdir -m 700 /root/debian-install
cd /root/debian-install

# Debian 官方 amd64 网络安装器地址。
URL=https://deb.debian.org/debian/dists/trixie/main/installer-amd64/current/images/netboot/debian-installer/amd64
# 下载官方安装器内核及初始内存文件系统。
curl -fLO "$URL/linux"
curl -fLO "$URL/initrd.gz"
# 解包 initrd，以便注入自动配置和精简钩子。
mkdir initrd
cd initrd
gzip -dc ../initrd.gz | cpio -idm --quiet

# 沿用原版低内存警告处理，避免 SSH Installer 启动前等待交互。
# 不关闭低内存检测，也不能解决实际内存不足。
LOWMEM=$(find . -name S38lowmemwarn -type f -print -quit)
if [[ -n "$LOWMEM" ]]; then
    sed -i 's/lowmem_debconf lowmem\/low.*/:/' "$LOWMEM"
fi

# 写入安装器预配置；不设置自动分区规则。
cat > preseed.cfg <<'EOF'
# 安装器语言和键盘。
d-i debian-installer/locale string en_US.UTF-8
d-i keyboard-configuration/xkb-keymap select us
# 自动选择网卡；具体网络模式在下方追加。
d-i netcfg/choose_interface select auto
d-i netcfg/hostname string localhost
d-i netcfg/get_domain string
# 启用 SSH Installer，默认端口 22。
d-i anna/choose_modules string network-console
d-i network-console/password password abc12345
d-i network-console/password-again password abc12345
# 不自动安装推荐包；目标内核在下方追加。
d-i base-installer/install-recommends boolean false
d-i localechooser/supported-locales multiselect en_US.UTF-8
# 跳过标准工具集，仅显式安装 SSH 和 CA 证书。
d-i pkgsel/run_tasksel boolean false
d-i pkgsel/include string openssh-server ca-certificates
# 禁止软件包使用统计，保留官方更新和安全更新。
popularity-contest popularity-contest/participate boolean false
d-i apt-setup/services-select multiselect security, updates
# 禁用源码软件源（deb-src），保留二进制软件源及安全更新。
d-i apt-setup/enable-source-repositories boolean false
d-i pkgsel/upgrade select safe-upgrade
# 安装结束时执行精简清理。
d-i preseed/late_command string /bin/sh /scripts/minimal-cleanup.sh
EOF

# 写入所选目标内核，不改变 netboot 安装器自身的内核。
printf 'd-i base-installer/kernel/image string %s\n' "$KERNEL" >> preseed.cfg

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

# 将修改后的安装器重新打包为 initrd。
find . | cpio --quiet -o -H newc -R 0:0 | gzip -1 > ../initrd-custom.gz
cd ..
# 检查压缩文件是否完整。
gzip -t initrd-custom.gz
# 加载安装器内核和 initrd，保持原有安装优先级。
kexec -l linux --initrd=initrd-custom.gz --append="auto=true priority=critical"
# 确认内核已成功加载，避免加载失败后继续执行。
test "$(cat /sys/kernel/kexec_loaded)" = 1
# 显示连接方式，不等待用户确认。
echo "SSH Installer: ssh -p 22 installer@${SSH_HOST:-服务器IP}"
# 双栈自动模式额外显示 IPv6 连接方式（如果检测成功）。
if [[ $NETWORK_MODE == dhcp && -n $PUBLIC4 && -n $PUBLIC6 ]]; then
    echo "SSH Installer IPv6: ssh -6 -p 22 installer@$PUBLIC6"
fi
# 公网出口地址不一定支持入站连接，例如共享 NAT 或端口映射。
echo '公网出口 IP 仅供参考；请确认公网入站 TCP 22 可达。'
echo 'Installer 密码：abc12345' 
[ "$NETWORK_MODE" != dhcp ] || echo '自动配置可能改变 IP，请通过 VPS 控制台确认。' 
# 将缓存写入磁盘，立即切换至安装器。
sync
kexec -e
