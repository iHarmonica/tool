#!/bin/sh
# LXC Debian / Alpine 纯净重装脚本
# 仅适用于 uzumaru，SSH端口默认22即可，别的lxc不适用
# License: GPLv3

set -e
umask 022

export LC_ALL=C
export PATH=/usr/local/sbin:/usr/local/bin:/usr/sbin:/usr/bin:/sbin:/bin
export DEBIAN_FRONTEND=noninteractive

SERVER="https://images.linuxcontainers.org"
WORK="/x"
MIN_ALPINE_DEBIAN=512
MIN_DEBIAN_DEBIAN=780

CREATED=0
REPLACING=0
KEEP_TMP=0
DOWNLOAD_PID=""

die() {
    echo "错误：$*" >&2
    exit 1
}

check_lxc() {
    [ "$(id -u)" = 0 ] ||
        die "请使用 root 权限运行。"

    echo "正在检测虚拟化环境……"

    if command -v virt-what >/dev/null 2>&1; then
        VIRT=$(virt-what 2>/dev/null) ||
            die "虚拟化环境检测失败。"

        echo "$VIRT" | grep -qx lxc ||
            die "当前环境不是 LXC，禁止运行本脚本。"

    elif command -v systemd-detect-virt >/dev/null 2>&1; then
        VIRT=$(systemd-detect-virt 2>/dev/null || true)

        [ "$VIRT" = "lxc" ] ||
            die "当前虚拟化类型：${VIRT:-未知}，禁止运行本脚本。"

    elif [ -r /proc/1/environ ]; then
        tr '\000' '\n' < /proc/1/environ |
            grep -qx 'container=lxc' ||
            die "无法确认当前环境为 LXC，禁止运行本脚本。"

    else
        die "无法检测虚拟化环境，禁止运行本脚本。"
    fi

    echo "虚拟化类型：LXC"
}

print_help() {
    echo
    echo "========================================"
    echo "LXC Debian / Alpine 纯净重装工具"
    echo "========================================"
    echo
    echo "严禁在小于 ${MIN_ALPINE_DEBIAN} MiB 的机器上执行 Alpine → Debian。"
    echo "严禁在小于 ${MIN_DEBIAN_DEBIAN} MiB 的机器上执行 Debian → Debian。"
    echo
    echo "警告：重装将永久删除旧系统数据，不提供备份。"
    echo "仅支持普通单网卡 LXC 环境。"
    echo "========================================"
    echo
}

confirm() {
    while true; do
        printf '%s（回车/yes/y 确认，no/n 取消）[yes]：' "$1"
        read -r ans </dev/tty || return 1

        case "$ans" in
            ""|[Yy]|[Yy][Ee][Ss]) return 0 ;;
            [Nn]|[Nn][Oo]) return 1 ;;
            *) echo "输入错误，请重新输入。" ;;
        esac
    done
}

cleanup() {
    [ "$CREATED" = 1 ] || return 0

    if [ "$REPLACING" = 1 ]; then
        echo "系统替换阶段发生错误，请勿重启。"
        return 0
    fi

    if [ -n "$DOWNLOAD_PID" ]; then
        kill "$DOWNLOAD_PID" 2>/dev/null || true
        wait "$DOWNLOAD_PID" 2>/dev/null || true
    fi

    if awk '$5=="/x" || index($5,"/x/")==1{f=1}
        END{exit !f}' /proc/self/mountinfo; then
        echo "/x 存在挂载点，禁止自动清理。"
        return 0
    fi

    rm -rf "$WORK"
    echo "临时文件已清理，旧系统未被替换。"
}

trap cleanup EXIT
trap 'exit 130' INT
trap 'exit 143' TERM

apt_minimal() {
    apt-get \
        -o Acquire::Languages=none \
        -o Acquire::GzipIndexes=true \
        -o APT::Update::Error-Mode=any \
        -o APT::Install-Recommends=false \
        -o APT::Install-Suggests=false \
        -o Dir::Cache::pkgcache="" \
        -o Dir::Cache::srcpkgcache="" \
        "$@"
}

check_system() {
    [ ! -e "$WORK" ] && [ ! -L "$WORK" ] ||
        die "/x 已存在，请检查后重新运行。"

    SOURCE=$(awk -F= '$1=="ID"{
        gsub(/"/,"",$2); print $2; exit
    }' /etc/os-release)

    case "$SOURCE" in
        alpine|debian) ;;
        *) die "仅支持 Debian 和 Alpine。" ;;
    esac

    case "$(uname -m)" in
        x86_64) ARCH=amd64 ;;
        aarch64) ARCH=arm64 ;;
        i386|i486|i586|i686) ARCH=i386 ;;
        *) die "不支持当前 CPU 架构。" ;;
    esac

    DISK_KIB=$(df -Pk / | awk 'NR==2{print $2}')

    case "$DISK_KIB" in
        ""|*[!0-9]*) die "无法检测磁盘容量。" ;;
    esac

    echo "当前系统：$SOURCE"
    echo "系统架构：$ARCH"
    echo "磁盘容量：$((DISK_KIB / 1024)) MiB"
    df -h /
}

check_mounts() {
    KEEP_TMP=0

    mounts=$(awk -F' - ' '{
        split($1,a," "); split($2,b," ")
        print a[5],b[1]
    }' /proc/self/mountinfo)

    while read -r path type; do
        case "$path" in
            /|/dev|/dev/*|/proc|/proc/*|/sys|/sys/*|/run|/run/*)
                ;;
            /tmp)
                [ "$type" = tmpfs ] ||
                    die "/tmp 存在非 tmpfs 挂载。"
                KEEP_TMP=1
                ;;
            *) die "发现不支持的挂载点：$path" ;;
        esac
    done <<EOF
$mounts
EOF
}

install_requirement() {
    echo
    echo "正在安装必要依赖……"

    if [ "$SOURCE" = alpine ]; then
        apk add --no-cache \
            virt-what curl ca-certificates tar xz \
            iproute2 busybox-static
    else
        apt_minimal update
        apt_minimal install -y \
            virt-what curl ca-certificates tar xz-utils \
            iproute2 busybox-static

        apt-get clean
        rm -rf /var/lib/apt/lists/*
    fi

    VIRT=$(virt-what) || die "虚拟化检测失败。"

    echo "$VIRT" | grep -qx lxc ||
        die "LXC 二次检测未通过，禁止继续执行。"

    echo "LXC 二次检测通过。"

    STATIC_BB=""

    for p in /bin/busybox.static /usr/bin/busybox.static \
             /bin/busybox /usr/bin/busybox; do
        [ -x "$p" ] || continue

        if [ "$SOURCE" = alpine ]; then
            case "$p" in
                *.static) STATIC_BB="$p"; break ;;
            esac
        else
            STATIC_BB="$p"
            break
        fi
    done

    [ -n "$STATIC_BB" ] ||
        die "未找到静态 BusyBox。"

    echo "静态 BusyBox：$STATIC_BB"
}

select_image() {
    echo
    echo "正在获取官方镜像列表……"

    index=$(curl -fsSL "$SERVER/meta/1.0/index-system") ||
        die "获取镜像列表失败。"

    images=$(echo "$index" | awk -F';' -v a="$ARCH" '
        ($1=="debian" || $1=="alpine") &&
        $2!="edge" && $3==a && $4=="default"')

    [ -n "$images" ] || die "未找到可用镜像。"

    echo "$images" | awk -F';' '{print NR ". " $1 " " $2 " " $3}'
    count=$(echo "$images" | wc -l)

    while true; do
        printf "请选择目标系统编号："
        read -r n </dev/tty || exit 1

        case "$n" in
            ""|*[!0-9]*|0*)
                echo "编号无效，请重新输入。"
                continue ;;
        esac

        if [ "${#n}" -le 4 ] &&
           [ "$n" -ge 1 ] && [ "$n" -le "$count" ]; then
            break
        fi

        echo "编号无效，请重新输入。"
    done

    selected=$(echo "$images" | sed -n "${n}p")
    TARGET=$(echo "$selected" | cut -d';' -f1)
    RELEASE=$(echo "$selected" | cut -d';' -f2)
    path=$(echo "$selected" | awk -F';' '{print $NF}')

    case "$path" in
        /images/*) ;;
        *) die "镜像路径异常。" ;;
    esac

    URL="$SERVER${path%/}/rootfs.tar.xz"

    case "$SOURCE:$TARGET" in
        alpine:debian) min=$MIN_ALPINE_DEBIAN ;;
        debian:debian) min=$MIN_DEBIAN_DEBIAN ;;
        *) min=0 ;;
    esac

    [ "$DISK_KIB" -ge "$((min * 1024))" ] ||
        die "磁盘容量不足 ${min} MiB，禁止执行 $SOURCE → $TARGET。"

    echo
    echo "目标系统：$TARGET $RELEASE"
    echo "磁盘容量检查通过。"
    echo "镜像地址：$URL"
}

download_rootfs() {
    mkdir "$WORK"
    CREATED=1

    echo
    echo "正在下载并解压系统镜像……"

    mkfifo "$WORK/download.pipe"
    curl -fL "$URL" > "$WORK/download.pipe" &
    DOWNLOAD_PID=$!

    if tar --numeric-owner -xJpf "$WORK/download.pipe" -C "$WORK"; then
        wait "$DOWNLOAD_PID" ||
            die "镜像下载失败。"
    else
        die "镜像解压失败，请检查磁盘空间。"
    fi

    DOWNLOAD_PID=""
    rm -f "$WORK/download.pipe"

    chroot "$WORK" /bin/sh -ec '
        test -x /sbin/init
        test -f /etc/shadow
        test -f /etc/os-release
    ' || die "新系统完整性检查失败。"

    mkdir "$WORK/.reinstall"
    cp "$STATIC_BB" "$WORK/.reinstall/busybox"
    chmod 700 "$WORK/.reinstall/busybox"

    # 验证 BusyBox 可以脱离动态链接库独立运行。
    mkdir "$WORK/.reinstall/test"
    cp "$WORK/.reinstall/busybox" "$WORK/.reinstall/test/busybox"

    chroot "$WORK/.reinstall/test" /busybox true ||
        die "BusyBox 不是可独立运行的静态程序。"

    rm -rf "$WORK/.reinstall/test"

    echo "镜像解压完成。"
    df -h /
}

save_ssh() {
    echo
    echo "正在迁移 SSH 登录凭证……"

    hash=$(awk -F: '$1=="root"{print $2}' /etc/shadow)

    case "$hash" in
        ""|"!"*|"*"*) die "root 密码不可用，请先设置密码。" ;;
    esac

    (
        umask 077

        awk -F: -v OFS=: -v h="$hash" '
            $1=="root"{$2=h} 1
        ' "$WORK/etc/shadow" > "$WORK/etc/shadow.new"

        cat "$WORK/etc/shadow.new" > "$WORK/etc/shadow"
        rm -f "$WORK/etc/shadow.new"
    )

    if [ -s /root/.ssh/authorized_keys ]; then
        mkdir -p "$WORK/root/.ssh"
        cp /root/.ssh/authorized_keys "$WORK/root/.ssh/"
        chmod 700 "$WORK/root/.ssh"
        chmod 600 "$WORK/root/.ssh/authorized_keys"
    fi

    PORT=$(echo "${SSH_CONNECTION:-}" | awk '{print $4}')

    if [ -z "$PORT" ] && command -v sshd >/dev/null 2>&1; then
        PORT=$(sshd -T 2>/dev/null |
            awk '$1=="port"{print $2;exit}' || true)
    fi

    PORT=${PORT:-22}

    while true; do
        printf "SSH 端口 [%s]：" "$PORT"
        read -r p </dev/tty || exit 1
        p=${p:-$PORT}

        case "$p" in
            ""|*[!0-9]*|0*)
                echo "端口无效，请重新输入。"
                continue ;;
        esac

        if [ "${#p}" -le 5 ] && [ "$p" -le 65535 ]; then
            PORT=$p
            break
        fi

        echo "端口无效，请重新输入。"
    done
}

save_network() {
    echo
    echo "正在迁移网络配置……"

    DEV=$(ip -o addr show scope global |
        awk '{print $2}' | sed 's/@.*//' | sort -u)

    [ "$(echo "$DEV" | grep -c . || true)" = 1 ] ||
        die "仅支持单网卡环境。"

    case "$DEV" in
        ""|*[!a-zA-Z0-9_.-]*) die "网卡名称异常。" ;;
    esac

    IP4=$(ip -o -4 addr show dev "$DEV" scope global |
        awk '{print $4}')

    IP6=$(ip -o -6 addr show dev "$DEV" scope global |
        awk '!/ temporary | tentative | deprecated /{print $4}')

    [ -n "$IP4$IP6" ] ||
        die "未检测到有效 IP 地址。"

    mkdir -p "$WORK/etc/network"

    {
        echo "auto lo"
        echo "iface lo inet loopback"
        echo
        echo "auto $DEV"

        for family in 4 6; do
            if [ "$family" = 4 ]; then
                addresses="$IP4"
                inet="inet"
            else
                addresses="$IP6"
                inet="inet6"
            fi

            [ -n "$addresses" ] || continue

            route=$(ip -"$family" route show default dev "$DEV")

            [ "$(echo "$route" | grep -c . || true)" -le 1 ] ||
                die "存在多个 IPv${family} 默认路由。"

            gateway=$(echo "$route" | awk '{
                for(i=1;i<=NF;i++)
                    if($i=="via") print $(i+1)
            }')

            echo "iface $DEV $inet static"
            echo "    address $(echo "$addresses" | head -n1)"

            for addr in $(echo "$addresses" | sed '1d'); do
                echo "    up ip -$family addr replace $addr dev $DEV"
            done

            if [ -n "$gateway" ]; then
                echo "    up ip -$family route replace default via $gateway dev $DEV onlink"
            elif [ -n "$route" ]; then
                echo "    up ip -$family route replace default dev $DEV"
            fi

            echo
        done
    } > "$WORK/etc/network/interfaces"

    rm -f "$WORK/etc/resolv.conf"

    awk '$1=="nameserver" && $2!~/^127\./ && $2!="::1"' \
        /etc/resolv.conf > "$WORK/etc/resolv.conf"

    if [ ! -s "$WORK/etc/resolv.conf" ]; then
        if [ -n "$IP4" ]; then
            echo "nameserver 1.1.1.1" >> "$WORK/etc/resolv.conf"
        fi

        if [ -n "$IP6" ]; then
            echo "nameserver 2606:4700:4700::1111" >> "$WORK/etc/resolv.conf"
        fi
    fi

    echo localhost > "$WORK/etc/hostname"

    printf '127.0.0.1 localhost\n::1 localhost\n' \
        > "$WORK/etc/hosts"

    mkdir -p "$WORK/tmp"
    chmod 1777 "$WORK/tmp"
}

prepare_post_install() {
    cat > "$WORK/.reinstall/post.sh" <<'POST'
#!/bin/sh
set -e

export LC_ALL=C
export PATH=/usr/local/sbin:/usr/local/bin:/usr/sbin:/usr/bin:/sbin:/bin
export DEBIAN_FRONTEND=noninteractive

TARGET="$1"
RELEASE="$2"
PORT="$3"

trap 'echo "收尾配置失败，请勿重启，请通过控制台修复。"' EXIT

cd /

echo "旧系统已替换。"
df -h /

echo
echo "正在安装 SSH 和网络组件……"

if [ "$TARGET" = alpine ]; then
    apk add --no-cache openssh ifupdown-ng iproute2

    rc-update add sshd default
    rc-update add mdev sysinit
    rc-update add devfs sysinit
    rc-update add networking boot

    rm -rf /var/cache/apk/*
else
    apt_minimal() {
        apt-get \
            -o Acquire::Languages=none \
            -o Acquire::GzipIndexes=true \
            -o APT::Update::Error-Mode=any \
            -o APT::Install-Recommends=false \
            -o APT::Install-Suggests=false \
            -o Dir::Cache::pkgcache="" \
            -o Dir::Cache::srcpkgcache="" \
            "$@"
    }

    printf '#!/bin/sh\nexit 101\n' > /usr/sbin/policy-rc.d
    chmod 755 /usr/sbin/policy-rc.d

    apt-get clean
    rm -rf /var/lib/apt/lists/*

    apt_minimal update
    apt_minimal install -y openssh-server ifupdown iproute2

    apt-get clean
    rm -rf /var/lib/apt/lists/*
    rm -f /usr/sbin/policy-rc.d

    systemctl --root=/ disable \
        systemd-networkd.service \
        systemd-networkd.socket \
        ssh.socket 2>/dev/null || true

    systemctl --root=/ enable ssh.service networking.service

    rm -f /etc/machine-id /var/lib/dbus/machine-id
    touch /etc/machine-id
fi

cat > /etc/ssh/sshd_config <<EOF
Port $PORT
PermitRootLogin yes
PasswordAuthentication yes
PubkeyAuthentication yes
PermitEmptyPasswords no
KbdInteractiveAuthentication no
UseDNS no
Subsystem sftp internal-sftp
EOF

if [ "$TARGET" = debian ]; then
    echo "UsePAM yes" >> /etc/ssh/sshd_config
fi

rm -f /etc/ssh/ssh_host_*
ssh-keygen -A

mkdir -p /run/sshd
chmod 1777 /tmp

/usr/sbin/sshd -t

echo
echo "========================================"
echo "系统重装完成"
echo "========================================"
echo "系统：$TARGET $RELEASE"
echo "主机名：localhost"
echo "SSH 用户：root"
echo "SSH 端口：$PORT"
echo "SSH 密码：保留原密码哈希"
echo

if awk '$5=="/x" || index($5,"/x/")==1{f=1}
    END{exit !f}' /proc/self/mountinfo; then
    echo "错误：/x 存在挂载点，禁止删除。"
    exit 1
fi

rm -rf /x

df -h /
sync

trap - EXIT

echo "正在重启系统……"

reboot -f || {
    echo "自动重启失败，请通过宿主机或商家面板重启。"
    exit 1
}
POST
}

replace_os() {
    check_mounts

    cat > "$WORK/.reinstall/switch.sh" <<'SWITCH'
#!/bin/sh
set -e

BB="/x/.reinstall/busybox"
KEEP_TMP="$1"
TARGET="$2"
RELEASE="$3"
PORT="$4"

trap 'echo "系统替换失败，请勿重启。"' EXIT

cd /

echo
echo "正在删除旧系统，请勿中断……"

for p in /* /.[!.]* /..?*; do
    [ -e "$p" ] || [ -L "$p" ] || continue

    case "${p##*/}" in
        dev|proc|sys|run|x) continue ;;
        tmp)
            [ "$KEEP_TMP" = 1 ] && continue
            ;;
    esac

    "$BB" rm -rf -- "$p"
done

echo "正在部署新系统……"

for p in /x/* /x/.[!.]* /x/..?*; do
    [ -e "$p" ] || [ -L "$p" ] || continue

    case "${p##*/}" in
        dev|proc|sys|run|.reinstall) continue ;;
        tmp)
            [ "$KEEP_TMP" = 1 ] && continue
            ;;
    esac

    "$BB" mv -- "$p" /
done

"$BB" sync

[ -x /bin/sh ] && [ -x /sbin/init ] ||
    exit 1

trap - EXIT

exec /bin/sh /x/.reinstall/post.sh "$TARGET" "$RELEASE" "$PORT"
SWITCH

    REPLACING=1

    exec "$WORK/.reinstall/busybox" sh \
        "$WORK/.reinstall/switch.sh" \
        "$KEEP_TMP" "$TARGET" "$RELEASE" "$PORT"
}

main() {
    check_lxc
    print_help
    check_system
    check_mounts
    install_requirement
    select_image
    download_rootfs
    save_ssh
    save_network
    prepare_post_install

    echo
    echo "========================================"
    echo "最终重装配置"
    echo "========================================"
    echo "当前系统：$SOURCE"
    echo "目标系统：$TARGET $RELEASE"
    echo "磁盘容量：$((DISK_KIB / 1024)) MiB"
    echo "主机名：localhost"
    echo "SSH 用户：root"
    echo "SSH 端口：$PORT"
    echo "SSH 密码：保留原密码哈希"
    echo
    echo "网络配置："
    cat "$WORK/etc/network/interfaces"
    echo "DNS："
    cat "$WORK/etc/resolv.conf"
    echo
    echo "警告：旧系统数据将被永久删除。"
    echo "重装完成后将自动重启。"
    echo

    if ! confirm "确认执行重装"; then
        echo "已取消重装。"
        exit 0
    fi

    replace_os
}

main "$@"
