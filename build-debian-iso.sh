#!/bin/bash
# Debian 13 amd64：生成 BIOS Netboot 无人值守 ISO，不重装制作机器。
set -eo pipefail
umask 077
export PATH=/usr/local/sbin:/usr/local/bin:/usr/sbin:/usr/bin:/sbin:/bin
export DEBIAN_FRONTEND=noninteractive
[ "$EUID" = 0 ] || { echo '请使用 root 运行'; exit 1; }
apt-get update
apt-get install -y --no-install-recommends curl ca-certificates cpio gzip openssl grub-common grub-pc-bin xorriso
KERNEL=linux-image-cloud-amd64
# SSH 始终监听 22，可额外指定多个端口（空格分隔）。
read -rp '请输入额外 SSH 端口（空格分隔，回车仅使用22）：' -a EXTRA_PORTS
SSH_PORTS=(22)
for port in "${EXTRA_PORTS[@]}"; do
    [[ $port =~ ^[0-9]{1,5}$ ]] && (( 10#$port >= 1 && 10#$port <= 65535 )) || { echo "无效 SSH 端口：$port"; exit 1; }
    port=$((10#$port))
    [[ " ${SSH_PORTS[*]} " == *" $port "* ]] || SSH_PORTS+=("$port")
done
echo "新系统 SSH 端口：${SSH_PORTS[*]}"

# 隐藏输入，使用 SHA-512 crypt 哈希，不将明文写入 preseed。
read -rsp '请输入新系统 root 密码（至少12字符；仅用于目标 ECS）：' ROOT_PASSWORD; echo
[ "${#ROOT_PASSWORD}" -ge 12 ] || { echo '密码太短'; exit 1; }
ROOT_HASH=$(printf '%s\n' "$ROOT_PASSWORD" | openssl passwd -6 -stdin)
unset ROOT_PASSWORD

# 每次创建独立目录，不覆盖已有文件。
WORKDIR=$(mktemp -d /root/debian-iso.XXXXXXXX)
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

# 沿用原版低内存警告处理，避免自动安装启动时等待交互。
# 不关闭低内存检测，也不能解决实际内存不足。
LOWMEM=$(find . -name S38lowmemwarn -type f -print -quit)
if [[ -n "$LOWMEM" ]]; then
    sed -i 's/lowmem_debconf lowmem\/low.*/:/' "$LOWMEM"
fi

# 写入安装器预配置；自动分区规则在下方追加。
cat > preseed.cfg <<'EOF'
# 安装器语言和键盘。
d-i debian-installer/locale string en_US.UTF-8
d-i keyboard-configuration/xkb-keymap select us
# 自动选择网卡；具体网络模式在下方追加。
d-i netcfg/choose_interface select auto
d-i netcfg/hostname string localhost
d-i netcfg/get_domain string
# 无人值守模式不加载 network-console，避免等待 SSH 登录。
d-i passwd/root-login boolean true
d-i passwd/make-user boolean false
d-i clock-setup/utc boolean true
d-i time/zone string Etc/UTC
d-i clock-setup/ntp boolean true
d-i mirror/country string manual
d-i mirror/http/hostname string deb.debian.org
d-i mirror/http/directory string /debian
d-i mirror/http/proxy string
d-i apt-setup/cdrom/set-first boolean false
d-i finish-install/reboot_in_progress note
d-i cdrom-detect/eject boolean false
# 不自动安装推荐包；目标内核在下方追加。
d-i base-installer/install-recommends boolean false
d-i localechooser/supported-locales multiselect en_US.UTF-8
# 跳过标准工具集，仅显式安装 SSH 和 CA 证书。
d-i pkgsel/run_tasksel boolean false
d-i pkgsel/include string openssh-server ca-certificates bash curl wget openssl socat cron procps iproute2 vim-tiny iputils-ping less htop tmux mtr-tiny zram-tools bind9-dnsutils tar gzip tcpdump util-linux-extra
# 禁止软件包使用统计，保留官方更新和安全更新。
popularity-contest popularity-contest/participate boolean false
d-i apt-setup/services-select multiselect security, updates
# 禁用源码软件源（deb-src），保留二进制软件源及安全更新。
d-i apt-setup/enable-source-repositories boolean false
# 小磁盘优先完成安装；首次登录后及时执行安全更新。
d-i pkgsel/upgrade select none
EOF

# 写入所选目标内核，不改变 netboot 安装器自身的内核。
printf 'd-i base-installer/kernel/image string %s\n' "$KERNEL" >> preseed.cfg

# 写入 root 密码哈希及自动分区规则。
printf 'd-i passwd/root-password-crypted password %s\n' "$ROOT_HASH" >> preseed.cfg
unset ROOT_HASH
mkdir -p scripts
# 将 SSH 配置写入 initrd，供安装结束时复制到新系统。
{
    printf 'Port %s\n' "${SSH_PORTS[@]}"
    printf '%s\n' 'PermitRootLogin yes' 'PasswordAuthentication yes'
} > scripts/ssh-config
# 在 partman 开始前重新识别磁盘；不依赖旧系统的 vda/sda/nvme 名称。
cat > scripts/check-disk.sh <<'HOOK'
#!/bin/sh
set -e
# 不匹配时停在安装器，禁止继续清盘；需要控制台重启恢复。
stop() { echo "$*" >/dev/console; while :; do sleep 3600; done; }
set -- $(list-devices disk)
[ "$#" = 1 ] || stop 'Disk count mismatch; installation stopped.'
disk=$1
[ ! -d /sys/firmware/efi ] || stop 'UEFI detected; installation stopped.'
[ "$(cat /sys/class/block/${disk##*/}/queue/logical_block_size)" = 512 ] || stop 'Sector size mismatch; installation stopped.'
# 同一个整盘设备用于分区及 GRUB，而不是某个分区。
debconf-set partman-auto/disk "$disk" || stop 'Cannot set disk.'
debconf-set grub-installer/bootdev "$disk" || stop 'Cannot set GRUB disk.'
HOOK
chmod 700 scripts/check-disk.sh
cat >> preseed.cfg <<EOF
# 自动分区：普通分区，不使用 LVM、加密或 swap。
d-i partman/early_command string /bin/sh /scripts/check-disk.sh
d-i partman-auto/method string regular
d-i partman-auto/purge_lvm_from_device boolean true
d-i partman-lvm/device_remove_lvm boolean true
d-i partman-md/device_remove_md boolean true
d-i partman-partitioning/default_label string msdos
d-i partman-partitioning/choose_label select msdos
d-i partman-partitioning/confirm_write_new_label boolean true
d-i partman-auto/choose_recipe select single-root
EOF
cat >> preseed.cfg <<'EOF'
d-i partman-auto/expert_recipe string single-root :: \
EOF
cat >> preseed.cfg <<'EOF'
  256 10000 -1 ext4 $primary{ } $bootable{ } method{ format } format{ } use_filesystem{ } filesystem{ ext4 } mountpoint{ / } .
d-i partman-basicfilesystems/no_swap boolean false
d-i partman/choose_partition select finish
d-i partman/confirm boolean true
d-i partman/confirm_nooverwrite boolean true
d-i grub-installer/only_debian boolean true
d-i grub-installer/with_other_os boolean true
EOF

# ==================== 精简钩子 ====================
# 官方 base-installer.d 在 debootstrap 后、APT 配置前运行。
mkdir -p usr/lib/base-installer.d usr/lib/post-base-installer.d usr/lib/finish-install.d scripts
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
# 在官方微码安装和 initramfs 更新之后、保存安装日志之前执行。
cat > usr/lib/finish-install.d/93minimal-cleanup <<'HOOK'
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
# 将预先生成的 SSH 配置复制到目标系统。
mkdir -p /target/etc/ssh/sshd_config.d
cp /scripts/ssh-config /target/etc/ssh/sshd_config.d/00-root-login.conf
chmod 600 /target/etc/ssh/sshd_config.d/00-root-login.conf
mkdir -p /target/run/sshd
in-target /usr/sbin/sshd -t
in-target /bin/sh -ec '
    # 避免清理过程中继续使用安装器继承的 locale。
    export LANG=C.UTF-8
    export LC_ALL=C.UTF-8
    unset LANGUAGE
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
# 将已格式化的 ext4 根分区保留块设为 0%，不修改其他文件系统。
ROOTDEV=$(awk '$2=="/target" && $3=="ext4" {print $1; exit}' /proc/mounts)
[ -b "$ROOTDEV" ] || exit 1
in-target tune2fs -m 0 "$ROOTDEV"
HOOK
chmod 755 usr/lib/base-installer.d/90-minimal \
    usr/lib/post-base-installer.d/90-minimal-initramfs \
    usr/lib/finish-install.d/93minimal-cleanup

# 阿里云 ECS 使用 DHCP。
cat >> preseed.cfg <<'EOF'
d-i netcfg/disable_autoconfig boolean false
d-i netcfg/disable_dhcp boolean false
EOF

# 将修改后的安装器重新打包为 initrd。
find . | cpio --quiet -o -H newc -R 0:0 | gzip -1 > ../initrd-custom.gz
cd ..
# 检查压缩文件是否完整。
gzip -t initrd-custom.gz
# 封装 BIOS 光盘引导镜像，不修改制作机器的 GRUB 或磁盘分区。
mkdir -p iso/boot/grub
cp linux initrd-custom.gz iso/boot/
cat > iso/boot/grub/grub.cfg <<'EOF'
set default=0
set timeout=0
menuentry "Debian 13 Minimal Auto Install" {
    linux /boot/linux auto=true priority=critical console=tty0
    initrd /boot/initrd-custom.gz
}
EOF
# 明确使用 BIOS 模块，避免额外生成 UEFI 引导。
grub-mkrescue -d /usr/lib/grub/i386-pc -o debian-13-minimal-auto.iso iso
# 验证 ISO 包含 El Torito 启动记录及所需文件。
xorriso -indev debian-13-minimal-auto.iso -report_el_torito plain
xorriso -indev debian-13-minimal-auto.iso -ls /boot
chmod 600 debian-13-minimal-auto.iso
rm -rf -- initrd initrd.gz iso linux initrd-custom.gz
printf '\n生成完成：%s\n' "$WORKDIR"
ls -lh debian-13-minimal-auto.iso
echo '请上传至私有 OSS；安装完成后卸载 ISO，避免重复安装。'
echo '首次 SSH 登录后请执行 apt update && apt upgrade。' 
