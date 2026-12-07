#!/bin/bash
# Reinstall LXC VPS to Debian/Alpine using official Linux Containers images
# WARNING: A fresh system will be installed and all old data will be wiped.
# License: GPLv3; Partly based on https://gist.github.com/trimsj/c1fefd650b5f49ceb8f3efc1b6a1404d

function print_help(){
    echo -e "\e[1;32m========================================\e[m"
    echo -e "\e[1;32mLXC VPS 原地重装脚本（Debian / Alpine）\e[m"
    echo -e "\e[1;31m[警告] 将安装全新系统并清空当前所有数据！\e[m"
    echo -e "\e[1;32m========================================\e[m"
}

function check_lxc(){
    local arch cttype confirm_ans

    arch=$(uname -m)
    echo -e "\e[1;36m当前系统架构：${arch}\e[m"

    if ! command -v virt-what >/dev/null 2>&1; then
        echo -e "\e[1;31m未安装 virt-what，无法自动检测虚拟化类型。\e[m"
        exit 1
    fi

    cttype=$(virt-what | sed -n 1p)
    if [[ "$cttype" == "lxc" ]]; then
        echo -e '\e[1;33m检测到虚拟化类型：lxc\e[m'
    else
        [ -z "$cttype" ] && cttype="unknown"
        echo -e "\e[1;31m检测到虚拟化类型：${cttype}。本脚本只适用于 LXC。\e[m"
        exit 1
    fi

    confirm_ans=""
    while [[ "$confirm_ans" != "yes" && "$confirm_ans" != "no" ]]; do
        echo -ne "\e[1;33m确认要清空当前数据并重装 LXC 系统吗？(yes/no):\e[m"
        read confirm_ans < /dev/tty
    done

    if [[ "$confirm_ans" != "yes" ]]; then
        echo -e "\e[1;33m已取消重装。\e[m"
        exit 0
    fi
}

function install(){
    if [ -n "$(command -v apt)" ] ; then
        cmd1="apt-get"
        cmd2="apt-get install -y"
    elif [ -n "$(command -v apk)" ] ; then
        cmd1="apk"
        cmd2="apk add"
    else
        echo "错误：不支持当前系统包管理器"
        exit 1
    fi
    $cmd1 update
    $cmd2 "$@"
}

function read_lxc_template(){
    local server="https://images.linuxcontainers.org"
    local index_data path os_list os_index

    index_data=$(wget -qO- "${server}/meta/1.0/index-system")
    if [ -z "$index_data" ]; then
        echo -e "\e[1;31m无法从官方镜像源 ${server} 获取镜像列表\e[m"
        exit 1
    fi

    if [ "$(uname -m)" == "aarch64" ]; then
        path=$(echo "$index_data" | grep -v edge | grep ";default;" | \
            awk -F';' '($1=="debian" || $1=="alpine") && ($3=="arm64") {print $NF}')
    else
        path=$(echo "$index_data" | grep -v edge | grep ";default;" | \
            awk -F';' '($1=="debian" || $1=="alpine") && ($3=="amd64" || $3=="i386") {print $NF}')
    fi

    if [ -z "$path" ]; then
        echo -e "\e[1;31m未找到当前架构（$(uname -m)）可用的 Debian/Alpine LXC 镜像\e[m"
        exit 1
    fi

    os_list=$(echo "$path" | sed -E 's%^/images/(.*)/default/.*/%\1%g' | sed 's%/%-%g')
    echo "$os_list" | nl

    os_index=""
    while [ -z "${os_index##*[!0-9]*}" ] || [ -z "$os_index" ]; do
        echo -ne "\e[1;33m请选择要安装的系统（输入编号）:\e[m"
        read os_index < /dev/tty
    done

    path=$(echo "$path" | sed -n "${os_index}p")
    if [ -z "$path" ]; then
        echo -e "\e[1;31m输入编号无效，已退出。\e[m"
        exit 1
    fi

    download_link="${server}${path}/rootfs.tar.xz"
    echo -e "\e[1;32m已选择镜像：${download_link}\e[m"
}

function download_rootfs(){
    cd /
    mkdir /x
    wget -qO- "$download_link" | tar -C /x -xJv
}

function migrate_configuration(){
    # save root password and ssh directory
    sed -i '/^root:/d' /x/etc/shadow
    grep '^root:' /etc/shadow >> /x/etc/shadow
    [ -d /root/.ssh ] && cp -a /root/.ssh /x/root/

    # save network configuration
    dev=$(awk '$2 == 00000000 { print $1 }' /proc/net/route)
    [ -d /x/etc/network/ ] || mkdir -p /x/etc/network/
    ipaddr_with_mask=$(ip addr show dev $dev | sed -nE '/global/s/.*inet (.+) brd.*$/\1/p' | head -n 1)
    hostname=$(hostname)
    route_part="$(ip route show default 0.0.0.0/0 | sed -E 's/^(.*dev [^ ]+).*$/\1/')"
    gateway_line="up ip route add $route_part"

    # manual save network
    if [ -f /etc/network/interfaces ] && grep static /etc/network/interfaces > /dev/null ; then
        cp -rf /etc/network/interfaces /x/etc/network/interfaces
    else
        cat > /x/etc/network/interfaces <<- EOF
			auto lo
			iface lo inet loopback

			auto $dev
			iface $dev inet static
			address $ipaddr_with_mask
			$gateway_line

			hostname $hostname
		EOF
    fi

    rm /x/etc/resolv.conf
	cat > /x/etc/resolv.conf <<- EOF
		nameserver 8.8.8.8
		nameserver 2001:4860:4860::8888
	EOF
}

function install_requirement(){
    # prevent no access on ipv6 only vps
    ping -c 3 images.linuxcontainers.org || echo "nameserver 2a00:1098:2c::1" > /etc/resolv.conf

    if [ -n "$(command -v apk)" ] ; then
        install curl sed gawk wget gzip xz tar virt-what
    else
        install curl sed gawk wget gzip xz-utils tar virt-what
    fi
}

function chroot_run(){
    if grep -qi alpine /x/etc/issue; then
        chroot "/x/" sh -c "[ -f /bin/bash ] || apk add bash"
    fi
    chroot "/x/" /bin/bash -c "$*"
}

function replace_os(){
    mkdir /x/oldroot
    mount --bind / /x/oldroot
    chroot_run 'cd /oldroot; '`
        `'rm -rf $(ls /oldroot | grep -vE "(^dev|^proc|^sys|^run|^x)") ; '`
        `'cd /; '`
        `'mv -f $(ls / | grep -vE "(^dev|^proc|^sys|^run|^oldroot)") /oldroot'
    umount /x/oldroot
}

function post_install(){
    export PATH="/usr/sbin:/usr/bin:/sbin:/bin"
    if grep -qi alpine /etc/issue; then
        install openssh bash
        rc-update add sshd default
        rc-update add mdev sysinit
        rc-update add devfs sysinit
        apk add ifupdown-ng
        rc-update add networking default
        sed -i 's/--auto/-a/' /etc/init.d/networking # fix bug in networking script of lxc
    elif grep -qi debian /etc/issue; then
        install ssh
        install ifupdown
        systemctl disable systemd-networkd.service
    fi
    echo PermitRootLogin yes >> /etc/ssh/sshd_config
    rm -rf /x
    sync
    while [ "$reboot_ans" != 'yes' -a "$reboot_ans" != 'no' ] ; do
        echo -ne "\e[1;33m是否立即重启？(yes/no):\e[m"
        read reboot_ans  < /dev/tty
    done

    if [ "$reboot_ans" == 'yes' ] ; then
        reboot -f
    fi
}

function main(){
    print_help
    check_lxc

    echo -e '\e[1;32m正在安装所需依赖...\e[m'
    install_requirement
    read_lxc_template

    echo -e '\e[1;32m正在下载系统镜像...\e[m'
    download_rootfs
    echo -e '\e[1;32m正在迁移配置...\e[m'
    migrate_configuration
    echo -e '\e[1;32m正在替换旧系统文件...\e[m'
    replace_os
    echo -e '\e[1;32m正在执行收尾配置...\e[m'
    post_install
}

main 2>&1 | tee reinstall.log
