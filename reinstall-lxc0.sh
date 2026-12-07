
#!/bin/sh
# LXC Debian / Alpine 纯净重装脚本
# 基于 LloydAsp/OsMutation 修改
# License: GPLv3

set -e
umask 022

export LC_ALL=C
export PATH=/usr/local/sbin:/usr/local/bin:/usr/sbin:/usr/bin:/sbin:/bin
export DEBIAN_FRONTEND=noninteractive

SERVER="https://images.linuxcontainers.org"
WORK="/x"
CREATED=0
REPLACING=0
KEEP_TMP=0
DOWNLOAD_PID=""

MIN_ALPINE_DEBIAN=512
MIN_DEBIAN_DEBIAN=780

die() {
    echo "错误：$*" >&2
    exit 1
}

print_help() {
    echo "========================================"
    echo "LXC Debian / Alpine 纯净重装工具"
    echo "小容量磁盘优化版"
    echo "========================================"
    echo
    echo "【重要警告】"
    echo "严禁在磁盘容量小于 ${MIN_ALPINE_DEBIAN} MiB 的机器上执行 Alpine → Debian。"
    echo "严禁在磁盘容量小于 ${MIN_DEBIAN_DEBIAN} MiB 的机器上执行 Debian → Debian。"
    echo
    echo "重装将永久删除旧系统数据，不提供备份。"
    echo "达到最低磁盘容量不代表一定能够成功重装。"
    echo "========================================"
    echo
}

confirm() {
    while true; do
        printf '%s（yes/y 确认，no/n 取消）：' "$1"
        read -r ans </dev/tty || return 1

        case "$ans" in
            [Yy]|[Yy][Ee][Ss]) return 0 ;;
            [Nn]|[Nn][Oo]) return 1 ;;
            *) echo "输入错误，请重新输入。" ;;
        esac
    done
}

cleanup() {
    [ "$CREATED" = 1 ] || return 0

    if [ "$REPLACING" = 1 ]; then
        echo "系统已进入替换阶段，禁止自动清理。"
        echo "请勿重启，先检查当前系统状态。"
        return 0
    fi

    if [ -n "$DOWNLOAD_PID" ]; then
        kill "$DOWNLOAD_PID" 2>/dev/null || true
        wait "$DOWNLOAD_PID" 2>/dev/null || true
    fi

    if awk '$5=="/x" || index($5,"/x/")==1{f=1}
        END{exit !f}' /proc/self/mountinfo; then
        echo "/x 存在挂载点，禁止自动删除。"
        return 0
    fi

    rm -rf "$WORK"
    echo "临时目录已清理，旧系统未被替换。"
}

trap cleanup EXIT
trap 'exit 130' INT
trap 'exit 143' TERM

apt_minimal() {
    apt-get \
        -o Acquire::Languages=none \
        -o Acquire::GzipIndexes=true \
        -o Acquire::IndexTargets::deb::DEP-11::DefaultEnabled=false \
        -o APT::Install-Recommends=false \
        -o APT::Install-Suggests=false \
        -o Dir::Cache::pkgcache="" \
        -o Dir::Cache::srcpkgcache="" \
        "$@"
}

install() {
    if command -v apk >/dev/null 2>&1; then
        apk add --no-cache "$@"
    else
        apt_minimal update
        apt_minimal install -y "$@"

        apt-get clean
        rm -rf /var/lib/apt/lists/*
    fi
}

check_lxc() {
    [ "$(id -u)" = 0 ] ||
        die "请使用 root 权限运行。"

    [ ! -e "$WORK" ] && [ ! -L "$WORK" ] ||
        die "/x 已存在，请检查后重新运行。"

    case "$(uname -m)" in
        x86_64) ARCH=amd64 ;;
        aarch64) ARCH=arm64 ;;
        i386|i486|i586|i686) ARCH=i386 ;;
        *) die "不支持当前系统架构。" ;;
    esac

    SOURCE=$(awk -F= '$1=="ID" {
        gsub(/"/, "", $2)
        print $2
        exit
    }' /etc/os-release)

    case "$SOURCE" in
        alpine|debian) ;;
        *) die "不支持当前源系统：$SOURCE" ;;
    esac

    if ! command -v virt-what >/dev/null 2>&1; then
        echo "正在安装 virt-what……"
        install virt-what
    fi

    VIRT=$(virt-what) ||
        die "虚拟化类型检测失败。"

    echo "$VIRT" | grep -qx lxc ||
        die "当前环境不是 LXC。"

    DISK_KIB=$(df -Pk / | awk 'NR==2 {print $2}')

    case "$DISK_KIB" in
        ""|*[!0-9]*)
            die "无法检测根文件系统容量。"
            ;;
    esac

    echo "当前系统：$SOURCE"
    echo "虚拟化类型：LXC"
    echo "系统架构：$ARCH"
    echo "磁盘总容量：$((DISK_KIB / 1024)) MiB"
    echo

    df -h /
}

check_mounts() {
    KEEP_TMP=0

    mounts=$(awk -F' - ' '{
        split($1,a," ")
        split($2,b," ")
        print a[5],b[1]
    }' /proc/self/mountinfo)

    while read -r path type; do
        case "$path" in
            /|/dev|/dev/*|/proc|/proc/*|/sys|/sys/*|/run|/run/*)
                ;;
            /tmp)
                [ "$type" = tmpfs ] ||
                    die "/tmp 不是 tmpfs 挂载。"

                KEEP_TMP=1
                ;;
            *)
                die "发现不支持的挂载点：$path"
                ;;
        esac
    done <<EOF
$mounts
EOF
}

install_requirement() {
    echo "正在安装必要依赖……"

    if command -v apk >/dev/null 2>&1; then
        install curl ca-certificates tar xz iproute2
    else
        install curl ca-certificates tar xz-utils iproute2
    fi
}

select_image() {
    echo "正在获取官方镜像列表……"

    index=$(curl -fsSL "$SERVER/meta/1.0/index-system") ||
        die "获取镜像列表失败。"

    images=$(echo "$index" |
        awk -F';' -v a="$ARCH" '
        ($1=="debian" || $1=="alpine") &&
        $2!="edge" && $3==a && $4=="default"')

    [ -n "$images" ] ||
        die "没有找到可用镜像。"

    echo
    echo "$images" |
        awk -F';' '{print NR ". " $1 " " $2 " " $3}'

    count=$(echo "$images" | wc -l)

    while true; do
        printf "请选择目标系统编号："
        read -r n </dev/tty

        case "$n" in
            ""|*[!0-9]*|0*)
                echo "编号无效，请重新输入。"
                continue
                ;;
        esac

        if [ "${#n}" -le 4 ] &&
           [ "$n" -ge 1 ] &&
           [ "$n" -le "$count" ]; then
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

    echo
    echo "目标系统：$TARGET $RELEASE"
    echo "镜像地址：$URL"
}

check_disk_capacity() {
    echo
    echo "正在检查磁盘容量……"
    echo "当前系统：$SOURCE"
    echo "目标系统：$TARGET"
    echo "磁盘总容量：$((DISK_KIB / 1024)) MiB"

    case "$SOURCE:$TARGET" in
        alpine:debian)
            MIN_MIB=$MIN_ALPINE_DEBIAN
            ;;
        debian:debian)
            MIN_MIB=$MIN_DEBIAN_DEBIAN
            ;;
        *)
            echo "当前重装方向无最低磁盘容量限制。"
            echo
            return 0
            ;;
    esac

    echo "最低磁盘容量要求：${MIN_MIB} MiB"

    if [ "$DISK_KIB" -lt "$((MIN_MIB * 1024))" ]; then
        echo
        echo "========================================"
        echo "磁盘容量不足，禁止执行重装！"
        echo "当前磁盘：$((DISK_KIB / 1024)) MiB"
        echo "最低要求：${MIN_MIB} MiB"
        echo "重装方向：$SOURCE → $TARGET"
        echo "========================================"
        exit 1
    fi

    echo "磁盘容量检查通过。"
    echo
}

download_rootfs() {
    mkdir "$WORK"
    CREATED=1

    mkdir "$WORK/test"

    mount --bind "$WORK/test" "$WORK/test" ||
        die "当前容器不允许 bind mount。"

    umount "$WORK/test"
    rmdir "$WORK/test"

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

    echo "镜像解压完成。"
    df -h /
}

save_ssh() {
    echo "正在迁移 SSH 登录凭证……"

    hash=$(awk -F: '$1=="root"{print $2}' /etc/shadow)

    case "$hash" in
        ""|"!"*|"*"*)
            die "root 密码不可用，请先设置有效密码。"
            ;;
    esac

    (
        umask 077

        awk -F: -v OFS=: -v h="$hash" '
            $1=="root"{$2=h}
            1
        ' "$WORK/etc/shadow" > "$WORK/etc/shadow.new"

        cat "$WORK/etc/shadow.new" > "$WORK/etc/shadow"
        rm -f "$WORK/etc/shadow.new"
    )

    if [ -s /root/.ssh/authorized_keys ]; then
        mkdir -p "$WORK/root/.ssh"

        cp /root/.ssh/authorized_keys \
            "$WORK/root/.ssh/authorized_keys"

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
        read -r p </dev/tty
        p=${p:-$PORT}

        case "$p" in
            ""|*[!0-9]*|0*)
                echo "端口无效，请重新输入。"
                continue
                ;;
        esac

        if [ "${#p}" -le 5 ] && [ "$p" -le 65535 ]; then
            PORT=$p
            break
        fi

        echo "端口无效，请重新输入。"
    done
}

save_network() {
    echo "正在迁移网络配置……"

    DEV=$(ip -o addr show scope global |
        awk '{print $2}' | sed 's/@.*//' | sort -u)

    [ "$(echo "$DEV" | grep -c . || true)" = 1 ] ||
        die "仅支持单网卡环境。"

    case "$DEV" in
        ""|*[!a-zA-Z0-9_.-]*)
            die "网卡名称异常。"
            ;;
    esac

    IP4=$(ip -o -4 addr show dev "$DEV" scope global |
        awk '{print $4}')

    IP6=$(ip -o -6 addr show dev "$DEV" scope global |
        awk '!/ temporary | tentative | deprecated /{print $4}')

    [ -n "$IP4$IP6" ] ||
        die "未检测到有效 IP 地址。"

    for family in 4 6; do
        routes=$(ip -"$family" route show default)

        [ "$(echo "$routes" | grep -c . || true)" -le 1 ] ||
            die "存在多个 IPv${family} 默认路由。"

        rules=$(ip -"$family" rule show |
            grep -Ev '^[0-9]+:[[:space:]]+from all lookup (local|main|default)[[:space:]]*$' ||
            true)

        [ -z "$rules" ] ||
            die "暂不支持复杂策略路由。"
    done

    ROUTE4=$(ip -4 route show default dev "$DEV")
    ROUTE6=$(ip -6 route show default dev "$DEV")

    GW4=$(echo "$ROUTE4" |
        awk '{for(i=1;i<=NF;i++)if($i=="via")print $(i+1)}')

    GW6=$(echo "$ROUTE6" |
        awk '{for(i=1;i<=NF;i++)if($i=="via")print $(i+1)}')

    mkdir -p "$WORK/etc/network"

    {
        echo "auto lo"
        echo "iface lo inet loopback"
        echo
        echo "auto $DEV"

        if [ -n "$IP4" ]; then
            echo "iface $DEV inet static"
            echo "    address $(echo "$IP4" | head -n1)"

            for addr in $(echo "$IP4" | sed '1d'); do
                echo "    up ip -4 addr replace $addr dev $DEV"
            done

            if [ -n "$GW4" ]; then
                echo "    up ip -4 route replace default via $GW4 dev $DEV onlink"
            elif [ -n "$ROUTE4" ]; then
                echo "    up ip -4 route replace default dev $DEV"
            fi
        else
            echo "iface $DEV inet manual"
        fi

        if [ -n "$IP6" ]; then
            echo
            echo "iface $DEV inet6 static"
            echo "    address $(echo "$IP6" | head -n1)"

            for addr in $(echo "$IP6" | sed '1d'); do
                echo "    up ip -6 addr replace $addr dev $DEV"
            done

            if [ -n "$GW6" ]; then
                echo "    up ip -6 route replace default via $GW6 dev $DEV onlink"
            elif [ -n "$ROUTE6" ]; then
                echo "    up ip -6 route replace default dev $DEV"
            fi
        fi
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
    cat > "$WORK/reinstall-post.sh" <<'POST'
#!/bin/sh

set -e
umask 022

export LC_ALL=C
export PATH=/usr/local/sbin:/usr/local/bin:/usr/sbin:/usr/bin:/sbin:/bin
export DEBIAN_FRONTEND=noninteractive

TARGET="$1"
RELEASE="$2"
PORT="$3"

trap 'echo "收尾配置失败，请勿重启，请检查错误并手动完成安装。"' EXIT

cd /

echo "正在清理临时目录……"

umount /x/oldroot

if awk '$5=="/x" || index($5,"/x/")==1{f=1}
    END{exit !f}' /proc/self/mountinfo; then
    echo "错误：/x 存在挂载点，禁止删除。"
    exit 1
fi

rm -rf /x
chmod 1777 /tmp
sync

echo
echo "旧系统已替换，当前磁盘使用情况："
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
    cat > /etc/apt/apt.conf.d/99-reinstall-minimal <<'EOF'
Acquire::Languages "none";
Acquire::GzipIndexes "true";
Acquire::IndexTargets::deb::DEP-11::DefaultEnabled "false";
APT::Install-Recommends "false";
APT::Install-Suggests "false";
Dir::Cache::pkgcache "";
Dir::Cache::srcpkgcache "";
EOF

    printf '#!/bin/sh\nexit 101\n' > /usr/sbin/policy-rc.d
    chmod 755 /usr/sbin/policy-rc.d

    apt-get clean
    rm -rf /var/lib/apt/lists/*

    apt-get update

    apt-get install -y --no-install-recommends \
        openssh-server ifupdown iproute2

    apt-get clean
    rm -rf /var/lib/apt/lists/*

    rm -f /usr/sbin/policy-rc.d
    rm -f /etc/apt/apt.conf.d/99-reinstall-minimal

    systemctl --root=/ disable \
        systemd-networkd.service \
        systemd-networkd.socket \
        ssh.socket 2>/dev/null || true

    systemctl --root=/ enable \
        ssh.service networking.service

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

rm -f /etc/ssh/ssh_host_*
ssh-keygen -A

mkdir -p /run/sshd

/usr/sbin/sshd -t

echo
echo "SSH 主机公钥指纹："
ssh-keygen -lf /etc/ssh/ssh_host_ed25519_key.pub

echo
echo "========================================"
echo "系统重装完成"
echo "========================================"
echo "目标系统：$TARGET $RELEASE"
echo "主机名：localhost"
echo "SSH 用户：root"
echo "SSH 端口：$PORT"
echo "SSH 密码：保留原密码哈希"
echo

df -h /

rm -f /reinstall-post.sh

sync

trap - EXIT

echo "正在重启系统……"

if ! reboot -f; then
    echo "自动重启失败，请通过宿主机或商家面板重启。"
    exit 1
fi
POST

    chmod 700 "$WORK/reinstall-post.sh"
}

replace_os() {
    check_mounts

    mkdir "$WORK/oldroot"
    mount --bind / "$WORK/oldroot"

    if awk 'index($5,"/x/oldroot/")==1{f=1}
        END{exit !f}' /proc/self/mountinfo; then
        umount "$WORK/oldroot"
        die "绑定目录内存在额外挂载点。"
    fi

    REPLACING=1

    echo "正在删除旧系统，请勿中断……"

    chroot "$WORK" /bin/sh -ec '
        keep_tmp="$1"
        cd /

        for p in /oldroot/* /oldroot/.[!.]* /oldroot/..?*; do
            [ -e "$p" ] || [ -L "$p" ] || continue

            case "${p##*/}" in
                dev|proc|sys|run|x) continue ;;
                tmp)
                    [ "$keep_tmp" = 1 ] && continue
                    ;;
            esac

            rm -rf -- "$p"
        done

        set --

        for p in /* /.[!.]* /..?*; do
            [ -e "$p" ] || [ -L "$p" ] || continue

            case "${p##*/}" in
                dev|proc|sys|run|oldroot) continue ;;
                tmp)
                    [ "$keep_tmp" = 1 ] && continue
                    ;;
            esac

            set -- "$@" "$p"
        done

        exec mv -- "$@" /oldroot/
    ' sh "$KEEP_TMP"

    exec /bin/sh /reinstall-post.sh \
        "$TARGET" "$RELEASE" "$PORT"
}

main() {
    print_help

    check_lxc
    check_mounts

    confirm "是否继续准备重装" || exit 0

    install_requirement
    select_image
    check_disk_capacity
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
    echo "磁盘总容量：$((DISK_KIB / 1024)) MiB"
    echo "主机名：localhost"
    echo "SSH 用户：root"
    echo "SSH 端口：$PORT"
    echo "SSH 密码：保留原密码哈希"
    echo "网卡：$DEV"
    echo "IPv4：${IP4:-无}"
    echo "IPv4 网关：${GW4:-无}"
    echo "IPv6：${IP6:-无}"
    echo "IPv6 网关：${GW6:-无}"
    echo
    echo "DNS："
    cat "$WORK/etc/resolv.conf"
    echo
    echo "网络配置："
    cat "$WORK/etc/network/interfaces"
    echo
    df -h /
    echo
    echo "旧系统将被永久删除，不提供备份。"
    echo "删除旧系统后才安装 SSH 和网络组件。"
    echo "如果收尾安装失败，可能需要通过控制台修复。"
    echo "重装成功后自动重启。"
    echo

    confirm "是否确认重装系统" || exit 0

    replace_os
}

main "$@"
