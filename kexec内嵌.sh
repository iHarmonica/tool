
# 说明：
# 阿里云、AWS：低内存模式可用，执行后要等待 1 分钟，再连接，grub /dev/nvme0n1
# Linode 执行后可以进入安装程序，但是在磁盘分区和引导部分出现问题，两个盘，sda sdb
# zoro：/dev/vda

echo 'export PATH=$PATH:/usr/local/sbin:/usr/local/bin:/usr/sbin:/usr/bin:/sbin:/bin' >> /root/.bashrc && source /root/.bashrc
apt update && apt install -y kexec-tools

==========第一版Linode可以过，只是分区问题，和脚本无关
set -e
umask 077

mkdir -p /tmp/debian-install
cd /tmp/debian-install

URL="https://deb.debian.org/debian/dists/trixie/main/installer-amd64/current/images/netboot/debian-installer/amd64"

curl -fLO "$URL/linux"
curl -fLO "$URL/initrd.gz"

cat > preseed.cfg <<'EOF'
d-i debian-installer/locale string en_US.UTF-8
d-i keyboard-configuration/xkb-keymap select us
d-i netcfg/choose_interface select auto
d-i netcfg/get_hostname string debian
d-i netcfg/get_domain string local
d-i anna/choose_modules string network-console
d-i network-console/password password abc123
d-i network-console/password-again password abc123

EOF

echo preseed.cfg | cpio -o -H newc | gzip -9 >> initrd.gz

kexec -l linux --initrd=initrd.gz \
    --append="auto=true priority=critical"

sync
kexec -e

=====下面适配低内存模式，aws/阿里云可以过
set -e
set -o pipefail
umask 077

mkdir -p /tmp/debian-install
cd /tmp/debian-install

URL="https://deb.debian.org/debian/dists/trixie/main/installer-amd64/current/images/netboot/debian-installer/amd64"

curl -fLO "$URL/linux"
curl -fLO "$URL/initrd.gz"

# 解压安装环境
rm -rf initrd
mkdir -p initrd

cd initrd
gzip -dc ../initrd.gz | cpio -idm --quiet

# 跳过普通低内存警告，保留低内存模式
LOWMEM_WARN="lib/debian-installer-startup.d/S38lowmemwarn"

if [ -f "$LOWMEM_WARN" ]; then
    if grep -q 'lowmem_debconf lowmem/low' "$LOWMEM_WARN"; then
        sed -i 's/lowmem_debconf lowmem\/low.*/:/' "$LOWMEM_WARN"
        echo "已跳过低内存模式确认提示。"
    else
        echo "错误：未找到低内存警告语句。"
        exit 1
    fi
else
    echo "错误：未找到低内存警告脚本。"
    exit 1
fi

# 写入 Preseed 配置
cat > preseed.cfg <<'EOF'
d-i debian-installer/locale string en_US.UTF-8
d-i keyboard-configuration/xkb-keymap select us
d-i netcfg/choose_interface select auto
d-i netcfg/get_hostname string debian
d-i netcfg/get_domain string local
d-i anna/choose_modules string network-console
d-i network-console/password password abc123
d-i network-console/password-again password abc123
d-i grub-installer/only_debian boolean true
d-i grub-installer/with_other_os boolean true
d-i grub-installer/bootdev string default
EOF

# 重新打包 initrd
find . | cpio --quiet -o -H newc -R 0:0 \
    | gzip -1 > ../initrd-custom.gz

cd ..

# 检查压缩文件完整性
gzip -t initrd-custom.gz

# 加载安装内核
kexec -l linux --initrd=initrd-custom.gz \
    --append="auto=true priority=critical"

sync
kexec -e



======精简版第二版，aws/阿里云可以，linode grub 过不去
set -e
set -o pipefail
umask 077

mkdir -p /tmp/debian-install
cd /tmp/debian-install

URL="https://deb.debian.org/debian/dists/trixie/main/installer-amd64/current/images/netboot/debian-installer/amd64"

curl -fLO "$URL/linux"
curl -fLO "$URL/initrd.gz"

rm -rf initrd
mkdir initrd
cd initrd

gzip -dc ../initrd.gz | cpio -idm --quiet

LOWMEM=$(find . -name S38lowmemwarn -type f -print -quit)
grep -q 'lowmem_debconf lowmem/low' "$LOWMEM"
sed -i 's/lowmem_debconf lowmem\/low.*/:/' "$LOWMEM"

cat > preseed.cfg <<'EOF'
d-i debian-installer/locale string en_US.UTF-8
d-i keyboard-configuration/xkb-keymap select us
d-i netcfg/choose_interface select auto
d-i netcfg/get_hostname string debian
d-i netcfg/get_domain string local
d-i anna/choose_modules string network-console
d-i network-console/password password abc123
d-i network-console/password-again password abc123
d-i grub-installer/only_debian boolean true
d-i grub-installer/with_other_os boolean true
d-i grub-installer/bootdev string default
EOF

find . | cpio --quiet -o -H newc -R 0:0 | gzip -1 > ../initrd-custom.gz

cd ..
gzip -t initrd-custom.gz

kexec -l linux --initrd=initrd-custom.gz \
    --append="auto=true priority=critical"

sync
kexec -e





=========精简安装第三版
set -e
set -o pipefail
umask 077

export PATH=/usr/local/sbin:/usr/local/bin:/usr/sbin:/usr/bin:/sbin:/bin

apt update
apt install -y --no-install-recommends curl cpio gzip kexec-tools

mkdir -p /tmp/debian-install
cd /tmp/debian-install

URL="https://deb.debian.org/debian/dists/trixie/main/installer-amd64/current/images/netboot/debian-installer/amd64"

curl -fLO "$URL/linux"
curl -fLO "$URL/initrd.gz"

rm -rf initrd
mkdir initrd
cd initrd

gzip -dc ../initrd.gz | cpio -idm --quiet

LOWMEM=$(find . -name S38lowmemwarn -type f -print -quit)
grep -q 'lowmem_debconf lowmem/low' "$LOWMEM"
sed -i 's/lowmem_debconf lowmem\/low.*/:/' "$LOWMEM"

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

find . | cpio --quiet -o -H newc -R 0:0 | gzip -1 > ../initrd-custom.gz

cd ..
gzip -t initrd-custom.gz

kexec -l linux --initrd=initrd-custom.gz \
    --append="auto=true priority=critical"

sync
kexec -e
