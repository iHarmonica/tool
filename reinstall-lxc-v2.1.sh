#!/bin/sh
# LXC Debian / Alpine 纯净重装脚本
# 仅适用于 uzumaru，别的lxc不适用
# License: GPLv3

set -e
umask 022

export LC_ALL=C
export PATH=/usr/sbin:/usr/bin:/sbin:/bin
export DEBIAN_FRONTEND=noninteractive

SERVER="https://images.linuxcontainers.org"
WORK="/x"
MIN_ALPINE_DEBIAN=512
MIN_DEBIAN_DEBIAN=780


CREATED=0
BOUND=""
unset CDPATH ENV BASH_ENV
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
    KEEP_RUN=0

    mounts=$(awk -F' - ' '{
        split($1,a," "); split($2,b," ")
        print a[5],b[1]
    }' /proc/self/mountinfo)

    [ -n "$mounts" ] || die "无法核实挂载点。"
    while read -r path type; do
        case "$path" in
            /|/dev|/dev/*|/proc|/proc/*|/sys|/sys/*)
                ;;
            /run|/run/*) KEEP_RUN=1 ;;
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
            curl ca-certificates tar xz \
            iproute2-minimal busybox-static
    else
        apt_minimal update
        apt_minimal install -y \
            curl ca-certificates tar xz-utils \
            iproute2 busybox-static
    fi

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

    index=$(fetch "$SERVER/meta/1.0/index-system") ||
        die "获取镜像列表失败。"

    images=$(echo "$index" | awk -F';' -v a="$ARCH" '
        ($1=="debian" || $1=="alpine") &&
        (($1=="debian" && $2~/^(bookworm|trixie)$/) || ($1=="alpine" && $2~/^3[.][0-9]+$/)) && $3==a && $4=="default"')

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


fetch() {
    curl --proto '=https' --proto-redir '=https' -fsSL --connect-timeout 15 --max-time 300 "$@"
}

space() {
    free_k=$(df -Pk / | awk 'NR==2{print $4}')
    nodes=$(df -Pi / | awk 'NR==2 && $2>0{print $4}')
    case "$free_k" in ''|*[!0-9]*) die "无法读取剩余空间";; esac
    echo "剩余空间 $((free_k/1024)) MiB，剩余 inode ${nodes:-未知}"
    [ "$free_k" -ge "$(($1*1024))" ] || die "此阶段至少预留 $1 MiB。"
    case "$nodes" in
        ''|*[!0-9]*) echo "inode 配额未知，请核实文件系统限制。" ;;
        *) [ "$nodes" -ge "$2" ] || die "剩余 inode 不足 $2。" ;;
    esac
}

# /x 是本次专用的临时目录。挂载未解除时绝不递归删除。
has_mount() {
    status=$(awk -v dir="$1" '$5==dir || index($5,dir"/")==1 {seen=1}
        END{if(NR) print seen+0}' /proc/self/mountinfo) || return 0
    [ "$status" != 0 ]
}
detach() {
    for d in $BOUND; do
        if has_mount "$WORK/$d"; then
            umount "$WORK/$d" || return 1
        fi
    done
    BOUND=""
    if has_mount "$WORK"; then return 1; fi
    return 0
}
cleanup() {
    [ "$CREATED" = 1 ] || return 0
    if detach; then
        rm -rf "$WORK"
    else
        echo "临时挂载未清除，保留 /x，请勿手动递归删除。" >&2
    fi
}

ask() {
    printf '%s' "$1" >/dev/tty
    IFS= read -r reply </dev/tty || exit 1
}

# 仅采集当前容器网络状态，不释放租约、不重启网卡。
collect() {
    DEV=$(ip -o addr show scope global | awk '{split($2,a,"@");print a[1]}' | sort -u)
    case "$DEV" in ''|-*|*[!a-zA-Z0-9_.-]*) die "仅支持一张具有全局地址的网卡。";; esac
    MTU=$(cat "/sys/class/net/$DEV/mtu")
    case "$MTU" in ''|*[!0-9]*) die "MTU 读取失败";; esac
    PORT=$(printf '%s\n' "${SSH_CONNECTION:-}" | awk '{print $4}')
    if [ -z "$PORT" ] && command -v sshd >/dev/null; then
        PORT=$(sshd -T 2>/dev/null | awk '$1=="port"{print $2;exit}')
    fi
    PORT=${PORT:-22}
    echo "当前网卡 $DEV，MTU $MTU，容器 SSH 端口参考值 $PORT"
    idx=$(cat "/sys/class/net/$DEV/ifindex")
    lease=""
    if [ -r "/run/systemd/netif/leases/$idx" ]; then
        lease=$(sed -n 's/^ADDRESS=//p' "/run/systemd/netif/leases/$idx")
    fi
    cfg=$(for f in /etc/network/interfaces /etc/network/interfaces.d/*; do
        [ -f "$f" ] || continue
        awk -v d="$DEV" '$1=="iface" && $2==d {print $3,$4}' "$f"
    done)
    # 读取 networkd 为当前网卡实际选择的配置文件。
    state="/run/systemd/netif/links/$idx"
    if [ -r "$state" ]; then
        nf=$(sed -n 's/^NETWORK_FILE=//p' "$state")
        case "$nf" in
            /*.network)
                if [ -f "$nf" ]; then
                    cfg=$(awk '
                        /^\[/{net=($0=="[Network]")}
                        net{gsub(/[ \t]/,"")}
                        net && /^DHCP=(ipv4|yes|true|both)$/ {v4="dhcp"}
                        net && /^DHCP=(ipv6|yes|true|both)$/ {v6="auto"}
                        net && /^Address=.*:/ {v6="static"}
                        net && /^Address=[0-9]+[.]/ {v4="static"}
                        END{if(v4) print "inet",v4; if(v6) print "inet6",v6}
                    ' "$nf")
                fi ;;
        esac
    fi
    A4=$(ip -o -4 addr show dev "$DEV" scope global)
    A6=$(ip -o -6 addr show dev "$DEV" scope global)
    R4=$(ip -4 route show default dev "$DEV")
    R6=$(ip -6 route show default dev "$DEV")
    detect 4 "$A4" "$R4"
    M4=$mode
    detect 6 "$A6" "$R6"
    M6=$mode
    echo "IPv4 建议 $M4，IPv6 建议 $M6。unknown 需手动选择。"
    echo "动态地址将在重启后重新申请，地址和端口映射可能改变。"
}

valid_addresses() {
    printf '%s\n' "$1" | awk 'NF && !/ (temporary|tentative|deprecated|dadfailed)( |$)/ {print $4}'
}
detect() {
    mode=unknown
    family=inet
    [ "$1" = 4 ] || family=inet6
    method=$(printf '%s\n' "$cfg" | awk -v f="$family" '$1==f{print $2}' | sort -u)
    echo "IPv$1 原配置 ${method:-未找到}，当前地址及默认路由"
    printf '%s\n' "$2" "$3"
    dyn=0
    case " $2 " in *" dynamic "*) dyn=1;; esac
    if [ "$1" = 4 ]; then
        case " $3 " in *" proto dhcp "*) dyn=1;; esac
        case "$2" in *" inet $lease/"*) dyn=1;; esac
    fi
    case "$method:$dyn" in
        static:0) mode=static ;;
        static:1) mode=unknown ;;
        dhcp:*) mode=dhcp ;;
        auto:*) [ "$1" != 6 ] || mode=auto ;;
        :*|manual:*)
            if [ -z "$2" ]; then mode=off
            elif [ "$1" = 4 ] && [ "$dyn" = 1 ]; then mode=dhcp
            elif [ "$1" = 6 ] && [ "$dyn" = 1 ]; then
                case "$2" in *" proto kernel_ra "*|*" mngtmpaddr "*) mode=slaac;; esac
            fi ;;
    esac
    if [ "$1" = 6 ] && [ "$mode" = auto ] && [ "$dyn" = 1 ]; then
        case "$2" in *" proto kernel_ra "*|*" mngtmpaddr "*) ;; *) mode=unknown;; esac
    fi
    if [ "$mode" = static ] && [ -z "$(valid_addresses "$2")" ]; then mode=unknown; fi
}

choose() {
    modes="static dhcp off"
    [ "$1" = 4 ] || modes="static dhcp slaac auto off"
    while :; do
        ask "IPv$1 模式 ($modes) [$2]："
        mode=${reply:-$2}
        case "$mode" in
            static) [ -n "$(valid_addresses "$3")" ] && break ;;
            dhcp|off) break ;;
            slaac|auto) [ "$1" = 6 ] && break ;;
        esac
        echo "请选择有效模式，静态模式需要当前存在可用地址。"
    done
    if [ "$mode" = static ]; then
        [ "$(printf '%s\n' "$4" | awk 'NF{n++} END{print n+0}')" -le 1 ] ||
            die "不支持多条 IPv$1 默认路由。"
        [ -n "$4" ] || echo "注意：IPv$1 无默认路由，仅配置地址。"
    fi
}

settings() {
    echo "IPv6 的 auto 按 RA 指示启动 DHCPv6，slaac 仅用路由通告，dhcp 主动请求地址。"
    choose 4 "$M4" "$A4" "$R4"; M4=$mode
    choose 6 "$M6" "$A6" "$R6"; M6=$mode
    [ "$M4:$M6" != off:off ] || die "不能同时关闭双栈。"
    echo "商家线路当前网卡 MTU 为 $MTU，可能已被旧系统修改。"
    ask "沿用此 MTU？[Y/n，n 交给系统管理，也可输入新数值]："
    case "$reply" in
        ''|y|Y) ;;
        n|N) MTU="" ;;
        0*|*[!0-9]*) die "MTU 输入错误" ;;
        *) MTU=$reply ;;
    esac
    if [ -n "$MTU" ]; then
        min=576; [ "$M6" = off ] || min=1280
        [ "${#MTU}" -le 5 ] && [ "$MTU" -ge "$min" ] && [ "$MTU" -le 65535 ] ||
            die "MTU 范围 $min 至 65535"
    fi
    ask "容器内部 SSH 端口 [$PORT]："
    PORT=${reply:-$PORT}
    case "$PORT" in ''|0*|*[!0-9]*) die "端口无效";; esac
    [ "${#PORT}" -le 5 ] && [ "$PORT" -le 65535 ] || die "端口无效"
}

# 静态地址与动态协议可分别接管不同地址族。
static_lines() {
    list=$(valid_addresses "$2")
    count=$(printf '%s\n' "$list" | wc -l)
    used=0
    for addr in $list; do
        case "$addr" in *[!0-9a-fA-F.:/]*) die "地址异常";; esac
        if [ "$count" -gt 1 ]; then
            ask "保留 IPv$1 地址 $addr？[y/N]："
            case "$reply" in y|Y|yes) ;; *) continue;; esac
        fi
        echo "    up ip -$1 addr replace $addr dev $DEV"
        used=1
    done
    [ "$used" = 1 ] || die "至少选择一个 IPv$1 地址。"
    [ -n "$3" ] || return 0
    gw=$(printf '%s\n' "$3" | awk '{for(i=1;i<NF;i++)if($i=="via")print $(i+1)}')
    case "$gw" in
        *[!0-9a-fA-F.:]*) die "网关异常" ;;
        '') echo "    up ip -$1 route replace default dev $DEV" ;;
        *) echo "    up ip -$1 route replace default via $gw dev $DEV onlink" ;;
    esac
}
network() {
    dir=$WORK/etc
    mkdir -p "$dir/network"
    rm -f "$dir/resolv.conf" "$dir/network/interfaces" "$dir/hostname" "$dir/hosts"
    {
        if [ "$M4" != off ]; then echo 'nameserver 1.1.1.1'; fi
        if [ "$M6" != off ]; then echo 'nameserver 2606:4700:4700::1111'; fi
        if [ "$M4" != off ]; then echo 'nameserver 1.0.0.1'; fi
        if [ "$M6" != off ]; then echo 'nameserver 2606:4700:4700::1001'; fi
    } > "$dir/resolv.conf"
    echo localhost > "$dir/hostname"
    printf '127.0.0.1 localhost\n::1 localhost\n' > "$dir/hosts"
    dynamic=no
    case "$M4:$M6" in dhcp:*|*:slaac|*:dhcp|*:auto) dynamic=yes;; esac
    {
        printf 'auto lo\niface lo inet loopback\n\nauto %s\niface %s inet manual\n' "$DEV" "$DEV"
        if [ -n "$MTU" ]; then echo "    pre-up ip link set dev $DEV mtu $MTU"; fi
        echo "    pre-up ip link set dev $DEV up"
        if [ "$M4" = static ]; then static_lines 4 "$A4" "$R4"; fi
        if [ "$M6" = static ]; then static_lines 6 "$A6" "$R6"; fi
        if [ "$dynamic" = yes ]; then
            echo "    up dhcpcd -b -f /etc/lxc-dhcpcd.conf $DEV"
            echo "    down dhcpcd -x $DEV || true"
        fi
    } > "$dir/network/interfaces"
    if [ "$dynamic" = yes ]; then
        {
            echo 'nohook resolv.conf, hostname'
            echo 'noipv4ll'
            if [ -n "$MTU" ]; then echo 'nooption interface_mtu'; fi
            if [ "$M4" != dhcp ]; then echo noipv4; fi
            case "$M6" in
                static|off) echo noipv6 ;;
                slaac) echo nodhcp6 ;;
                dhcp) echo "interface $DEV"; echo '    ia_na' ;;
                auto) echo ipv6rs ;;
            esac
        } > "$dir/lxc-dhcpcd.conf"
    fi
}

stage() {
    mkdir -m 700 "$WORK"
    CREATED=1
    mkdir -m 700 "$WORK/.reinstall"
    cp "$STATIC_BB" "$WORK/.reinstall/busybox"
    chmod 700 "$WORK/.reinstall/busybox"
    chroot "$WORK/.reinstall" /busybox sh -ec 'for c in mv rm sync mkdir awk; do
        /busybox --list | /busybox grep -qx "$c" || exit 1
    done' || die "静态 BusyBox 校验失败。"
    digest=$(fetch "${URL%/*}/SHA256SUMS" | awk '$2~/^([*]|\.\/)?rootfs[.]tar[.]xz$/{print $1}')
    case "$digest" in *[!a-fA-F0-9]*) die "SHA256 格式异常";; esac
    [ "${#digest}" = 64 ] || die "未取得镜像校验值。"
    archive=$WORK/.reinstall/rootfs.tar.xz
    fetch "$URL" -o "$archive"
    printf '%s  %s\n' "$digest" "$archive" | sha256sum -c -
    bytes=$(xz -l --robot "$archive" | awk '$1=="totals"{printf "%.0f",$5}')
    case "$bytes" in ''|*[!0-9]*) die "无法估计解压空间";; esac
    space "$(((bytes+1048575)/1048576+reserve))" "$inode_min"
    tar --numeric-owner -xJpf "$archive" -C "$WORK"
    rm -f "$archive"
    chmod 711 "$WORK"
    space "$reserve" 1000
    for d in dev proc run etc; do
        [ -d "$WORK/$d" ] && [ ! -L "$WORK/$d" ] || die "镜像缺少独立目录 $d"
    done
    chroot "$WORK" /bin/sh -ec '
        [ -x /bin/sync ] && [ -x /sbin/reboot ] || exit 1
        . /etc/os-release
        [ "$ID" = "$1" ] && [ -x /sbin/init ] && [ -s /etc/shadow ]
    ' sh "$TARGET" || die "镜像类型或结构异常。"
}

# 两种方式都仅在 /x 内准备新系统，不把旧系统的 DNS、账户或家目录映射进去。
guest() {
    case "$backend" in
        chroot) set -- chroot "$WORK" "$@" ;;
        proot) set -- proot -r "$WORK" -w / -b /dev -b /proc "$@" ;;
        *) die "预安装环境未选择。" ;;
    esac
    env -i PATH="$PATH" HOME=/root LC_ALL=C DEBIAN_FRONTEND=noninteractive "$@"
}

prepare_backend() {
    backend=chroot
    for d in dev proc; do
        BOUND="$d $BOUND"
        if ! mount -o bind "/$d" "$WORK/$d" 2>"$WORK/.reinstall/mount.log"; then
            echo "绑定 /$d 失败，先解除临时挂载，再尝试 PRoot 用户态预安装。"
            cat "$WORK/.reinstall/mount.log" >&2
            detach || die "临时挂载未能解除，不切换预安装方式。"
            backend=proot
            if ! command -v proot >/dev/null 2>&1; then
                echo "正在旧系统安装临时依赖 proot。"
                if [ "$SOURCE" = alpine ]; then
                    apk add --no-cache proot || die "旧系统无法安装 proot，请检查 Alpine community 仓库。"
                else
                    apt_minimal install -y proot || die "旧系统无法安装 proot。"
                fi
            fi
            break
        fi
    done
    echo "预安装环境：$backend"
    guest /bin/sh -ec '
        test -f /.reinstall/setup
        test -c /dev/null
        test -c /dev/urandom
        test -r /proc/self/status
        test -s /etc/resolv.conf
        test -x /sbin/init
        echo ready > /.reinstall/probe
    ' || die "预安装环境不可用，请检查上方错误。旧系统未替换。"
    [ "$(cat "$WORK/.reinstall/probe")" = ready ] || die "目标目录验证失败。"
}

preinstall() {
    cat > "$WORK/.reinstall/setup" <<'SETUP'
#!/bin/sh
set -eu
target=$1
dynamic=$2
port=$3
extra=""
mkdir -p /run/sshd /tmp
chmod 1777 /tmp
cp /etc/resolv.conf /.reinstall/dns
if [ "$target" = alpine ]; then
    [ "$dynamic" = no ] || extra=dhcpcd
    apk add --no-cache openssh-server openssh-server-common-openrc ifupdown-ng iproute2-minimal $extra
    rc-update add networking boot
    rc-update add sshd default
    for svc in dhcpcd networkmanager NetworkManager; do
        for link in /etc/runlevels/*/"$svc"; do
            if [ -L "$link" ]; then rm -f "$link"; fi
        done
    done
    rm -rf /var/cache/apk/*
else
    cat > /etc/apt/apt.conf.d/99minimal <<'APT'
APT::Install-Recommends "false";
APT::Install-Suggests "false";
Acquire::Languages "none";
Acquire::GzipIndexes "true";
Dir::Cache::pkgcache "";
Dir::Cache::srcpkgcache "";
APT
    [ "$dynamic" = no ] || extra=dhcpcd-base
    printf '#!/bin/sh\nexit 101\n' > /usr/sbin/policy-rc.d
    chmod 755 /usr/sbin/policy-rc.d
    apt-get -o APT::Update::Error-Mode=any update
    apt-get -y -o Dpkg::Options::=--force-confold install openssh-server ifupdown iproute2 $extra
    apt-get clean
    rm -rf /var/lib/apt/lists/*
    rm -f /usr/sbin/policy-rc.d
    for unit in systemd-networkd.service systemd-networkd.socket systemd-networkd-wait-online.service systemd-resolved.service ssh.socket dhcpcd.service; do
        systemctl --root=/ disable "$unit" 2>/dev/null || :
    done
    systemctl --root=/ enable ssh.service networking.service
    for unit in networking.service ssh.service; do
        systemctl --root=/ is-enabled "$unit"
    done
fi
rm -f /etc/resolv.conf
cp /.reinstall/dns /etc/resolv.conf
cp /.reinstall/interfaces /etc/network/interfaces
if [ "$dynamic" = yes ]; then command -v dhcpcd; fi
command -v ip
command -v ifup
command -v passwd
ifquery "$4" >/dev/null
rm -f /root/.ssh/authorized_keys /root/.ssh/authorized_keys2 /etc/ssh/ssh_host_*
cat > /etc/ssh/sshd_config <<EOF
Port $port
PermitRootLogin yes
PasswordAuthentication yes
PubkeyAuthentication yes
PermitEmptyPasswords no
KbdInteractiveAuthentication no
UseDNS no
Subsystem sftp internal-sftp
EOF
if [ "$target" = debian ]; then echo 'UsePAM yes' >> /etc/ssh/sshd_config; fi
ssh-keygen -A
/usr/sbin/sshd -t
ssh-keygen -lf /etc/ssh/ssh_host_ed25519_key.pub
rm -f /etc/machine-id /var/lib/dbus/machine-id
if [ "$target" = debian ]; then touch /etc/machine-id; fi
echo ready > /.reinstall/installed
SETUP
    cp "$WORK/etc/network/interfaces" "$WORK/.reinstall/interfaces"
    prepare_backend
    guest /bin/sh /.reinstall/setup "$TARGET" "$dynamic" "$PORT" "$DEV" ||
        die "目标系统预安装失败，旧系统未替换。"
    [ "$(cat "$WORK/.reinstall/installed")" = ready ] &&
        [ -x "$WORK/usr/sbin/sshd" ] && [ -s "$WORK/etc/ssh/ssh_host_ed25519_key" ] ||
        die "未能确认目标系统 SSH 安装完成。"
    echo "请在目标系统中设置新的 root 密码，需输入两遍，输入时不回显。"
    guest /bin/sh -ec 'passwd root && echo ready > /.reinstall/password-set' </dev/tty
    [ "$(cat "$WORK/.reinstall/password-set")" = ready ] || die "密码设置未完成。"
    awk -F: '$1=="root" && length($2)>10 && $2!~/^[!*]/{ok=1} END{exit !ok}' "$WORK/etc/shadow" ||
        die "新密码未生效。"
    chmod 700 "$WORK"
    detach || die "无法卸载临时挂载点。"
}

# 从此处开始只使用经过验证的静态工具，切换期间不再联网。
switch_rootfs() {
    cat > "$WORK/.reinstall/switch" <<'SWITCH'
#!/bin/sh
set -e
trap '' HUP INT TERM
trap 'echo "切换中断，请勿重启，请用控制台检查 /x 和 /x/.reinstall/old。" >&2' EXIT
cd /
bb=/x/.reinstall/busybox
old=/x/.reinstall/old
"$bb" mkdir "$old"
skip() {
    case "$1" in
        dev|proc|sys|x) return 0 ;;
        run) [ "$keep_run" = 1 ] && return 0 ;;
        tmp) [ "$keep_tmp" = 1 ] && return 0 ;;
    esac
    return 1
}
keep_run=$1
keep_tmp=$2
for p in /* /.[!.]* /..?*; do
    [ -e "$p" ] || [ -L "$p" ] || continue
    skip "${p##*/}" && continue
    "$bb" mv -- "$p" "$old/"
done
for p in /x/* /x/.[!.]* /x/..?*; do
    [ -e "$p" ] || [ -L "$p" ] || continue
    name=${p##*/}
    [ "$name" != .reinstall ] || continue
    skip "$name" && continue
    [ ! -e "/$name" ] && [ ! -L "/$name" ] || exit 1
    "$bb" mv -- "$p" /
done
[ -x /bin/sh ] && [ -x /sbin/init ] && [ -x /usr/sbin/sshd ] || exit 1
[ -s /etc/network/interfaces ] && [ -s /etc/shadow ] || exit 1
"$bb" awk 'NR{ok=1} $5=="/x" || index($5,"/x/")==1{bad=1} END{exit (!ok || bad)}' /proc/self/mountinfo
"$bb" sync
# 让已加载的静态 shell 清理最后的临时文件。
"$bb" rm -rf /x
/bin/sync
trap - EXIT
/sbin/reboot -f || { echo "自动重启失败，请通过商家面板重启。"; exit 1; }
SWITCH
    sync
    check_mounts
    exec "$WORK/.reinstall/busybox" sh "$WORK/.reinstall/switch" "$KEEP_RUN" "$KEEP_TMP"
}

main() {
    [ "$#" -le 1 ] || die "参数过多。"
    case "${1:-}" in ''|--check|--test) ;; *) die "用法：sh reinstall-lxc-v2.1.sh [--check|--test]";; esac
    check_lxc
    check_system
    check_mounts
    space 0 0
    for f in /sys/fs/cgroup/memory.max /sys/fs/cgroup/memory/memory.limit_in_bytes; do
        if [ -r "$f" ]; then
            awk '{print "cgroup 内存上限",($1=="max" || $1>1e18?"未设限":int($1/1048576)" MiB")}' "$f"
            break
        fi
    done
    if [ "${1:-}" = --check ]; then
        ip -V 2>&1 | grep -qi iproute2 || die "只读检测需要 iproute2 的 ip 命令。"
        collect
        echo "只读检测结束。未验证挂载权限、镜像下载或 DHCP 服务。"
        return 0
    fi
    echo "仅用于单网卡 LXC。预安装会在旧系统安装依赖，最终切换将永久清除旧系统。"
    if [ "${1:-}" = --test ]; then echo "测试模式：不切换系统、不重启。"; fi
    space 48 1000
    install_requirement
    collect
    select_image
    settings
    case "$TARGET" in
        alpine) reserve=24; inode_min=1500 ;;
        debian) reserve=128; inode_min=12000 ;;
    esac
    space "$reserve" "$inode_min"
    trap cleanup EXIT
    trap 'exit 1' HUP INT TERM
    stage
    network
    preinstall
    space 8 100
    echo "预安装完成：$SOURCE → $TARGET $RELEASE，网卡 $DEV，MTU ${MTU:-自动}"
    echo "IPv4 $M4，IPv6 $M6，SSH root 端口 $PORT，新密码，不迁移旧公钥"
    cat "$WORK/etc/network/interfaces" "$WORK/etc/resolv.conf"
    if [ "$dynamic" = yes ]; then
        cat "$WORK/etc/lxc-dhcpcd.conf"
        echo "DHCP 续租地址和外部 NAT 映射无法保证，建议先确认能使用商家控制台。"
    fi
    if [ "${1:-}" = --test ]; then
        echo "预安装测试结束，清理临时系统，不执行切换或重启。旧系统新增依赖保留。"
        return 0
    fi
    ask "旧系统将被永久删除并强制重启，输入小写 yes 确认，其他输入取消："
    if [ "$reply" != yes ]; then echo "已取消，旧系统未替换。"; return 0; fi
    switch_rootfs
}

main "$@"
