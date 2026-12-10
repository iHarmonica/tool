#!/bin/bash
# Debian 13 Cloud amd64：KVM VPS 静态 IPv4 重装，SSH Installer 手动分区。
# 执行后自动进入安装器；不适用于 LXC。

# 任一命令失败立即停止，管道中的错误也不忽略。
set -eo pipefail
# 限制临时文件权限，避免泄露安装器密码。
umask 077
# 确保 root 管理命令可以找到。
export PATH=/usr/local/sbin:/usr/local/bin:/usr/sbin:/usr/bin:/sbin:/bin
# 禁止 APT 安装依赖时弹出交互配置。
export DEBIAN_FRONTEND=noninteractive

# 更新当前系统的软件包索引。
apt-get update
# 安装下载、解包、压缩和 kexec 所需工具。
apt-get install -y --no-install-recommends curl ca-certificates cpio gzip kexec-tools

# 创建临时工作目录，脚本退出时自动清理。
WORKDIR=$(mktemp -d /tmp/debian-install.XXXXXX)
trap 'cd /; rm -rf -- "$WORKDIR"' EXIT
cd "$WORKDIR"

# Debian 官方 amd64 网络安装器地址。
URL=https://deb.debian.org/debian/dists/trixie/main/installer-amd64/current/images/netboot/debian-installer/amd64
# 下载官方安装器内核及初始内存文件系统。
curl -fLO "$URL/linux"
curl -fLO "$URL/initrd.gz"
# 解包 initrd，以便注入自动配置和精简钩子。
mkdir initrd
cd initrd
gzip -dc ../initrd.gz | cpio -idm --quiet

# 写入安装器预配置；不设置自动分区规则。
cat > preseed.cfg <<'EOF'
# 安装器语言和键盘。
d-i debian-installer/locale string en_US.UTF-8
d-i keyboard-configuration/xkb-keymap select us
# 自动选择网卡，使用固定 IPv4，不使用 DHCP。
d-i netcfg/choose_interface select auto
d-i netcfg/disable_autoconfig boolean true
d-i netcfg/disable_dhcp boolean true
d-i netcfg/get_ipaddress string 154.31.157.61
d-i netcfg/get_netmask string 255.255.255.0
d-i netcfg/get_gateway string 154.31.157.1
d-i netcfg/get_nameservers string 1.1.1.1 1.0.0.1
d-i netcfg/confirm_static boolean true
d-i netcfg/hostname string localhost
d-i netcfg/get_domain string
# 启用 SSH Installer，默认端口 22。
d-i anna/choose_modules string network-console
d-i network-console/password password abc12345
d-i network-console/password-again password abc12345
# 安装 Cloud 内核，不自动安装推荐包。
d-i base-installer/kernel/image string linux-image-cloud-amd64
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
echo 'SSH Installer: ssh -p 22 installer@154.31.157.61'
# 将缓存写入磁盘，立即切换至安装器。
sync
kexec -e
