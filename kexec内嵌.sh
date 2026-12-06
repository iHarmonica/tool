
说明：
Linode执行后可以进入安装程序，但是在磁盘分区和引导部分出现问题，两个盘，sda sdb


apt update && apt install -y kexec-tools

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
