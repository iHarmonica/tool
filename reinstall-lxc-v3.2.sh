#!/bin/sh
# LXC V3.2 | Debian 12/13 与 Alpine，单网卡 amd64/arm64 | GPLv3
# --check 只读；--test 下载验证、生成配置后退出；无参数才可切换。
# 仅适用于可丢弃的独立容器根目录。切换不是快照，断电或强杀无法自动恢复。
set -e
umask 022
unset CDPATH ENV BASH_ENV
export PATH=/usr/sbin:/usr/bin:/sbin:/bin LC_ALL=C DEBIAN_FRONTEND=noninteractive
SERVER=https://images.linuxcontainers.org
WORK=/x/new
CREATED=0

die() { echo "错误：$*" >&2; exit 1; }
ask() { printf '%s' "$1" >/dev/tty; IFS= read -r reply </dev/tty || exit 1; }

# 拒绝未确认的虚拟化环境，避免误操作宿主机。
check_system() {
    [ "$(id -u)" = 0 ] || die "请用 root 执行。"
    if command -v systemd-detect-virt >/dev/null; then
        [ "$(systemd-detect-virt --container || :)" = lxc ] || die "未确认 LXC。"
    elif ! tr '\000' '\n' </proc/1/environ | grep -qx container=lxc; then
        command -v virt-what >/dev/null && virt-what | grep -qx lxc || die "未确认 LXC。"
    fi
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

    echo "当前系统 $SOURCE，架构 $ARCH，磁盘容量 $((DISK_KIB / 1024)) MiB"
    df -h /
}

# 仅跳过内核挂载与临时文件系统。发现数据盘或额外绑定目录时中止。
check_mounts() {
    KEEP_TMP=0
    KEEP_RUN=0; nested=0

    mounts=$(awk -F' - ' '{
        split($1,a," "); split($2,b," ")
        print a[5],b[1]
    }' /proc/self/mountinfo)

    [ -n "$mounts" ] || die "无法核实挂载点。"
    while read -r path type; do
        case "$path" in
            /|/dev|/dev/*|/proc|/proc/*|/sys|/sys/*)
                ;;
            /run) [ "$type" = tmpfs ] || die "/run 不是 tmpfs"; KEEP_RUN=1 ;;
            /run/*) nested=1 ;;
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
    [ "$nested" = 0 ] || [ "$KEEP_RUN" = 1 ] || die "/run 下存在独立挂载。"
}


# 旧系统依赖不会复制到目标系统。静态 BusyBox 负责切换与恢复。
install_requirement() {
    if [ "$SOURCE" = alpine ]; then
        apk add --no-cache curl ca-certificates tar xz iproute2-minimal busybox-static
        STATIC_BB=/bin/busybox.static
    else
        apt-get -o Acquire::Languages=none -o APT::Update::Error-Mode=any update
        apt-get -y --no-install-recommends install curl ca-certificates tar xz-utils iproute2 busybox-static
        STATIC_BB=/bin/busybox
    fi
    [ -x "$STATIC_BB" ] || STATIC_BB=/usr/bin/${STATIC_BB##*/}
    [ -x "$STATIC_BB" ] || die "缺少静态 BusyBox。"
}

# 只显示当前架构的稳定系列 default 镜像。
select_image() {
    index=$(fetch "$SERVER/meta/1.0/index-system") || die "无法获取镜像列表。"
    images=$(printf '%s\n' "$index" | awk -F';' -v a="$ARCH" '
        $3==a && $4=="default" && (($1=="debian" && $2~/^(bookworm|trixie)$/) ||
        ($1=="alpine" && $2~/^3[.][0-9]+$/)) {print $1,$2,$NF}')
    [ -n "$images" ] || die "没有匹配的镜像。"
    printf '%s\n' "$images" | awk '{print NR".",$1,$2}'
    ask "目标系统编号："
    case "$reply" in ""|0*|*[!0-9]*) die "编号无效";; esac
    row=$(printf '%s\n' "$images" | awk -v n="$reply" 'NR==n')
    [ -n "$row" ] || die "编号超出范围。"
    read -r TARGET RELEASE path <<EOF
$row
EOF
    case "$path" in /images/*) URL="$SERVER${path%/}/rootfs.tar.xz";; *) die "镜像路径异常";; esac
    case "$SOURCE:$TARGET" in
        alpine:debian) min=512 ;;
        debian:debian) min=780 ;;
        *) min=0 ;;
    esac
    [ "$DISK_KIB" -ge "$((min*1024))" ] || die "此方向要求磁盘至少 $min MiB。"
    echo "$TARGET $RELEASE  $URL"
}

fetch() {
    curl -q --retry 2 --proto '=https' --proto-redir '=https' -fsSL --connect-timeout 15 --max-time 300 "$@"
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

# 仅清理由本次创建且无任何挂载的工作目录。
cleanup() {
    [ "$CREATED" = 1 ] || return 0
    if awk '$5=="/x" || index($5,"/x/")==1{bad=1} END{exit (!NR || bad)}' /proc/self/mountinfo; then
        rm -rf /x
    else
        echo "无法安全清理 /x，请核实挂载。"
    fi
}

# 仅采集当前容器网络状态，不释放租约、不重启网卡。
collect() {
    all_addr=$(ip -o addr show scope global) || die "获取网卡失败。"
    DEV=$(printf '%s\n' "$all_addr" | awk '{split($2,a,"@");print a[1]}' | sort -u)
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
}

valid_addresses() {
    printf '%s\n' "$1" | awk 'NF && !/ (temporary|tentative|deprecated|dadfailed)( |$)/ {print $4}'
}
# 运行状态和配置有冲突时不给静态默认值；单凭 IPv6 dynamic 无法区分 DHCPv6 和 SLAAC。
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
    case "$M4:$M6" in
        static:off|off:static|static:static)
            routes=""
            [ "$M4" = off ] || routes=$R4
            [ "$M6" = off ] || routes=$routes$R6
            [ -n "$routes" ] || die "所选静态网络没有默认路由，无法确认重启后可达。"
            ;;
    esac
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
# 不复制旧 interfaces、解析器、租约或 SSH 配置。动态协议只管选定地址族。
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

# chroot 仅执行离线结构检查和解析测试；绝不挂载 /dev、/proc 或在其中运行包管理器。
stage() {
    mkdir -m 700 /x
    CREATED=1
    mkdir /x/new /x/old /x/failed /x/tools
    cp "$STATIC_BB" /x/tools/busybox
    chmod 700 /x/tools/busybox
    chroot /x/tools /busybox sh -ec 'for c in mv rm sync awk env mkdir rmdir grep; do
        /busybox --list | /busybox grep -qx "$c" || exit 1
    done' || die "静态工具检查失败。"
    digest=$(fetch "${URL%/*}/SHA256SUMS" | awk '$2~/^([*]|\.\/)?rootfs[.]tar[.]xz$/{print $1}')
    case "$digest" in *[!a-fA-F0-9]*) die "SHA256 格式异常";; esac
    [ "${#digest}" = 64 ] || die "未取得镜像校验值。"
    archive=/x/rootfs.tar.xz
    fetch "$URL" -o "$archive"
    printf '%s  %s\n' "$digest" "$archive" | sha256sum -c -
    bytes=$(xz -l --robot "$archive" | awk '$1=="totals"{printf "%.0f",$5}')
    case "$bytes" in ''|*[!0-9]*) die "无法估计解压空间";; esac
    space "$(((bytes+1048575)/1048576+12))" "$inode_min"
    tar --numeric-owner -xJpf "$archive" -C "$WORK"
    rm -f "$archive"
    space 12 1000
    for d in dev proc run etc; do
        [ -d "$WORK/$d" ] && [ ! -L "$WORK/$d" ] || die "镜像缺少独立目录 $d"
    done
    chroot "$WORK" /bin/sh -ec '
        command -v passwd
        case "$1" in
            debian) command -v apt-get; command -v systemctl ;;
            alpine) command -v apk; command -v rc-update ;;
        esac
        [ -x /bin/sync ] && [ -x /sbin/reboot ] || exit 1
        . /etc/os-release
        [ "$ID" = "$1" ] && [ -x /sbin/init ] && [ -s /etc/shadow ]
    ' sh "$TARGET" >/dev/null || die "镜像类型或结构异常。"
}

# 使用新系统 Cloudflare DNS 试解析，不更改当前网络，也不发送 DHCP 请求。
probe() {
    if [ "$TARGET" = debian ]; then
        chroot "$WORK" getent hosts deb.debian.org >/dev/null || die "目标系统 DNS 解析失败。"
    else
        chroot "$WORK" /bin/busybox nslookup dl-cdn.alpinelinux.org >/dev/null || die "目标系统 DNS 解析失败。"
    fi
    cp "$WORK/etc/network/interfaces" /x/interfaces
    cp "$WORK/etc/resolv.conf" /x/dns
}

# 该脚本在文件已就位后直接由新 /bin/sh 执行。任何关键步骤失败都会返回给静态外壳。
prepare_setup() {
    cat >/x/setup <<'SETUP'
#!/bin/sh
set -eu
target=$1
dynamic=$2
port=$3
extra=""
mkdir -p /run/sshd /tmp
chmod 1777 /tmp
if [ "$target" = alpine ]; then
    [ "$dynamic" = no ] || extra=dhcpcd
    apk add --no-cache openssh-server openssh-server-common-openrc ifupdown-ng iproute2-minimal $extra
    rc-update add networking boot
    rc-update add sshd default
    test -x /etc/init.d/sshd && test -x /etc/init.d/networking || exit 1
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
    # 禁止包安装脚本启动服务，保留 APT 原生签名验证。
    apt-get -o Acquire::Retries=2 -o APT::Update::Error-Mode=any update
    apt-get -y -o Acquire::Retries=2 -o Dpkg::Options::=--force-confold install openssh-server ifupdown iproute2 $extra
    apt-get check
    apt-get clean
    rm -rf /var/lib/apt/lists/*
    rm -f /usr/sbin/policy-rc.d
    for unit in systemd-networkd.service systemd-networkd.socket systemd-networkd-wait-online.service systemd-resolved.service ssh.socket dhcpcd.service; do
        if systemctl --root=/ is-enabled --quiet "$unit" 2>/dev/null; then
            systemctl --root=/ disable "$unit"
        fi
    done
    systemctl --root=/ enable ssh.service networking.service
    for unit in networking.service ssh.service; do
        systemctl --root=/ is-enabled "$unit"
    done
fi
rm -f /etc/resolv.conf
cp /x/dns /etc/resolv.conf
cp /x/interfaces /etc/network/interfaces
if [ "$dynamic" = yes ]; then command -v dhcpcd; fi
command -v ip
command -v ifup
test -s /etc/shadow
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
# 复核最终生效的端口与登录策略，不启动第二个 sshd。
effective=$(/usr/sbin/sshd -T)
printf '%s\n' "$effective" | awk -v p="$port" '
    $1=="port" && $2==p{a=1}
    $1=="permitrootlogin" && $2=="yes"{b=1}
    $1=="passwordauthentication" && $2=="yes"{c=1}
    END{exit !(a && b && c)}'
ssh-keygen -lf /etc/ssh/ssh_host_ed25519_key.pub
# 包安装完成后清空镜像身份，由首次启动生成；不复制旧主机密钥或 machine-id。
rm -f /etc/machine-id /var/lib/dbus/machine-id
if [ "$target" = debian ]; then touch /etc/machine-id; fi
# 不保留 passwd 生成的账户备份、安装包缓存或临时安装策略。
rm -f /etc/shadow- /etc/passwd- /etc/group- /etc/gshadow-
test -s /etc/ssh/ssh_host_ed25519_key
test -x /sbin/init
test -x /sbin/reboot
SETUP
}

# 由独立静态 shell 接管，避免移动 /lib 后旧系统动态命令失效。
prepare_switch() {
    cat >/x/switch <<'SWITCH'
#!/bin/sh
set -eu
cd /
bb=/x/tools/busybox
run=$1 tmp=$2 mode=$3
shift 3
phase=saving

# 切换前后都检查挂载。设备、内核接口和已挂载的临时目录始终留在原位。
guard() {
    "$bb" awk -v r="$run" -v t="$tmp" '
        $5=="/" {root=1; next}
        $5~/^\/(dev|proc|sys)(\/|$)/ {next}
        r && $5~/^\/run(\/|$)/ {next}
        t && $5=="/tmp" {next}
        {bad=1} END{exit (!root || bad)}' /proc/self/mountinfo
}

# 预检和实际移动共用同一套排除规则。空前缀表示容器根目录。
# 正常 lost+found 由文件系统管理，保存、部署、回滚时均不移动或清空。
move_tree() {
    for p in "$1"/* "$1"/.[!.]* "$1"/..?*; do
        [ -e "$p" ] || [ -L "$p" ] || continue
        name=${p##*/}
        case "$name" in
            dev|proc|sys|x) continue ;;
            lost+found)
                if [ -L "$p" ] || [ ! -d "$p" ]; then
                    echo "$p 并非独立目录，停止切换。" >&2
                    return 1
                fi
                continue ;;
            run) [ "$run" = 0 ] || continue ;;
            tmp) [ "$tmp" = 0 ] || continue ;;
        esac
        if [ "$2" = check ]; then
            if [ ! -L "$p" ] && [ -d "$p" ] && ! [ -w "$p" ]; then
                echo "目录不可写，无法保证能跨父目录移动：$p" >&2
                return 1
            fi
            continue
        fi
        if [ -e "$2/$name" ] || [ -L "$2/$name" ]; then
            echo "目标已有同名项目：$2/$name" >&2
            return 1
        fi
        "$bb" mv -- "$p" "$2/" || return 1
    done
}

# 保存旧系统失败时只移回已保存的项目；部署失败时须先腾空新系统。
# 回滚也可能因挂载变化、空间耗尽或文件冲突失败，保留现场供控制台检查。
recover() {
    guard || return 1
    case "$phase" in
        saving) ;;
        installing) move_tree "" /x/failed || return 1 ;;
        *) return 1 ;;
    esac
    move_tree /x/old "" || return 1
    [ -x /bin/sh ] && [ -x /sbin/init ] || return 1
    guard && "$bb" sync && "$bb" rm -rf /x
}
failed() {
    trap - EXIT
    trap '' INT TERM HUP
    if [ "$phase" = discarded ]; then
        echo "极限模式已开始删除旧系统，无法自动恢复。勿重启，请使用控制台检查。" >&2
    elif recover; then
        echo "重装中止，已移回旧系统文件。请核实服务状态，不自动重启。" >&2
    else
        echo "未能自动恢复。请勿重启或删除 /x，请从控制台检查 /x/old 和 /x/failed。" >&2
    fi
    exit 1
}
# 试运行与正式切换共用入口；仅正式模式可以移动文件。
guard
[ -s /x/setup ] && [ -s /x/new/etc/shadow ] && [ -d /x/old ] && [ -d /x/failed ] || exit 1
# 不移动真实系统做测试。用 /x 内空目录验证静态 mv 和反向恢复。
[ -w / ] && [ -w /x/old ] && [ -w /x/failed ] || exit 1
move_tree "" check
move_tree /x/new check
case "$mode" in
    probe)
        "$bb" mkdir /x/old/.probe
        "$bb" mv -- /x/old/.probe /x/failed/
        "$bb" mv -- /x/failed/.probe /x/old/
        "$bb" rmdir /x/old/.probe
        echo "挂载、顶层权限、临时目录往返移动检查通过。保留 /lost+found。"
        exit 0 ;;
    standard|lean) ;;
    *) exit 1 ;;
esac
[ "$#" = 4 ] || exit 1
trap failed EXIT
trap 'exit 1' INT TERM HUP
echo "正在暂存旧系统，保留 /lost+found 及运行时挂载。"
move_tree "" /x/old
phase=installing
move_tree /x/new ""
guard
[ -x /bin/sh ] && [ -x /sbin/init ] || exit 1
# 即使空间紧张，也要等新系统成功设置密码之后才能放弃旧系统。
echo "请连续输入两次新的 root 密码，输入不回显。"
"$bb" env -i PATH=/usr/sbin:/usr/bin:/sbin:/bin HOME=/root LC_ALL=C passwd root </dev/tty ||
    { echo "密码设置失败，准备恢复旧系统。" >&2; exit 1; }
"$bb" awk -F: '$1=="root" && length($2)>10 && $2!~/^[!*]/{ok=1} END{exit !ok}' /etc/shadow
guard
if [ "$mode" = lean ]; then
    # 不可逆边界：低空间模式在安装软件前释放旧文件。
    phase=discarded
    "$bb" rm -rf /x/old
fi
"$bb" env -i PATH=/usr/sbin:/usr/bin:/sbin:/bin HOME=/root LC_ALL=C \
    SYSTEMD_OFFLINE=1 DEBIAN_FRONTEND=noninteractive /bin/sh /x/setup "$@"
guard
"$bb" sync
# 标准模式到这里才提交。清理一旦开始，不可用已部分删除的旧目录恢复。
phase=committed
trap - EXIT
trap '' HUP INT TERM
"$bb" rm -rf /x || { echo "新系统已部署，但 /x 清理失败，请检查后重启。"; exit 1; }
/bin/sync
echo "已清理旧系统暂存文件及 /x，正在重启。"
/sbin/reboot -f || { echo "请通过商家面板重启。"; exit 1; }
SWITCH
    /bin/sh -n /x/setup
    /x/tools/busybox sh -n /x/switch
}

# 只处理 V3 漏生成 switch 时的特定残留。绝不运行旧 /x 中的程序。
clean_v3() {
    [ -e /x ] || { [ ! -L /x ] || die "/x 是符号链接。"; echo "/x 不存在，无需清理。"; return 0; }
    [ "$(stat -c '%u:%a' /x)" = 0:700 ] || die "/x 所有者或权限异常。"
    for p in /x /x/old /x/failed /x/new /x/tools; do
        [ -d "$p" ] && [ ! -L "$p" ] || die "目录异常：$p"
    done
    for p in /x/setup /x/interfaces /x/dns /x/tools/busybox /x/new/etc/shadow; do
        [ -s "$p" ] && [ -f "$p" ] && [ ! -L "$p" ] || die "缺少 V3 文件：$p"
    done
    for p in /x/* /x/.[!.]* /x/..?*; do
        [ -e "$p" ] || [ -L "$p" ] || continue
        case "$p" in /x/old|/x/failed|/x/new|/x/tools|/x/setup|/x/interfaces|/x/dns) ;;
            *) die "发现额外文件 $p，保留现场。" ;;
        esac
    done
    entries=$(ls -A /x/old && ls -A /x/failed) || die "无法检查旧系统目录。"
    [ -z "$entries" ] || die "存在备份或失败文件，拒绝清理。"
    echo "deb13b1e4f6aeecfb2558eb60293aa46800ee29d12d34aec5a479fe72de8e0ab  /x/setup" |
        sha256sum -c - || die "V3 脚本指纹不匹配。"
    ask "仅删除 V3 未切换的暂存目录 /x？输入 CLEAN 确认："
    [ "$reply" = CLEAN ] || return 0
    check_mounts
    rmdir /x/old /x/failed || die "备份目录不为空，停止清理。"
    rm -rf /x
    echo "已清理 V3 暂存目录，未执行重装。"
}

main() {
    [ "$#" -le 1 ] || die "参数过多。"
    case "${1:-}" in ''|--check|--test|--clean-v3) ;; *) die "用法：sh reinstall-lxc-v3.2.sh [--check|--test|--clean-v3]";; esac
    check_system
    check_mounts
    if [ "${1:-}" = --clean-v3 ]; then clean_v3; return 0; fi
    [ ! -e /x ] && [ ! -L /x ] || die "/x 已存在，请先核实 /x/old 和 /x/failed，勿直接删除。"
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
        return 0
    fi
    echo "将安装旧系统依赖。正式切换会清除旧系统，保留 /lost+found。请先备份并确认可用商家控制台。"
    space 48 1000
    install_requirement
    collect
    select_image
    settings
    # 预留值是估算；镜像和软件仓库大小会变化。
    case "$TARGET" in
        alpine) reserve=32; inode_min=1500 ;;
        debian) reserve=160; inode_min=12000 ;;
    esac
    trap cleanup EXIT
    trap 'exit 1' HUP INT TERM
    stage
    network
    probe
    prepare_setup
    prepare_switch
    /x/tools/busybox sh /x/switch "$KEEP_RUN" "$KEEP_TMP" probe || die "切换预检失败，旧系统未移动。"
    space 12 1000
    mode=standard
    if [ "$free_k" -lt "$((reserve*1024))" ]; then mode=lean; fi
    echo "$SOURCE → $TARGET $RELEASE，IPv4 $M4，IPv6 $M6，MTU ${MTU:-自动}，root SSH 端口 $PORT"
    cat /x/interfaces /x/dns
    if [ "$dynamic" = yes ]; then
        cat "$WORK/etc/lxc-dhcpcd.conf"
        echo "重启后重新获取动态地址，不保证原地址或端口映射。"
    fi
    if [ "$mode" = lean ]; then
        echo "极限空间模式：可用空间低于 $reserve MiB，安装前删除旧系统，无法回滚。"
    else
        echo "标准模式：安装完成后删除旧系统，失败时尝试恢复。"
    fi
    if [ "${1:-}" = --test ]; then
        echo "切换前测试通过。未运行目标软件安装、密码设置或重启。清理 /x，保留旧系统新增依赖。"
        return 0
    fi
    if [ "$mode" = lean ]; then
        ask "确认放弃回滚并永久删除旧系统？输入 DELETE，否则取消："
        [ "$reply" = DELETE ] || return 0
    fi
    ask "确认永久重装？输入 yes 后请保持连接，按提示设置新密码："
    [ "$reply" = yes ] || return 0
    # 最后再次核对挂载与剩余空间，不在确认后自动降级为极限模式。
    if [ "$mode" = standard ]; then space "$reserve" 1000; else space 12 1000; fi
    sync
    check_mounts
    [ -s /x/switch ] && [ -s /x/setup ] && [ -x /x/tools/busybox ] || die "切换文件缺失。"
    # exec 成功即由静态 shell 接管，外层 EXIT 仅负责切换前的清理。
    exec /x/tools/busybox sh /x/switch "$KEEP_RUN" "$KEEP_TMP" "$mode" "$TARGET" "$dynamic" "$PORT" "$DEV"
}
main "$@"
