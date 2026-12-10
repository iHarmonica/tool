#!/bin/sh

export LC_ALL=C

# ==================== 依赖检测 ====================

for cmd in mtr curl jq; do
    if ! command -v "$cmd" >/dev/null 2>&1; then
        echo "缺少依赖：$cmd"
        echo "Alpine: apk add mtr curl jq"
        echo "Debian: apt install mtr-tiny curl jq"
        exit 1
    fi
done

# ==================== 基本设置 ====================

COUNT=1
TOTAL=230
CURRENT=0
SUCCESS=0
FAILED=0

START_TIME=$(date +%s)

section() {
    printf '\n============================================================\n'
    printf '  %s\n' "$1"
    printf '============================================================\n'
}

# ==================== 网络环境 ====================

section "网络环境（真实对外 IP）"

echo "主机名称：$(hostname)"
echo "检测时间：$(date)"
echo "系统内核：$(uname -r)"

# IP 回显接口

IP_APIS="
https://api.ip.sb/ip
https://ipinfo.io/ip
https://icanhazip.com
https://api64.ipify.org
https://checkip.amazonaws.com
https://ifconfig.me/ip
"

check_ip() {
    family="$1"
    seen_ips=""

    printf '\n--- IPv%s 真实对外 IP ---\n\n' "$family"

    for url in $IP_APIS; do
        ip=$(curl "-$family" -fsS \
            --noproxy '*' \
            --connect-timeout 3 \
            --max-time 5 \
            "$url" 2>/dev/null)

        ip=$(printf '%s' "$ip" | tr -d '[:space:]')

        if [ -n "$ip" ]; then
            printf '%-38s %s\n' "$url" "$ip"

            case " $seen_ips " in
                *" $ip "*) ;;
                *) seen_ips="$seen_ips $ip" ;;
            esac
        else
            printf '%-38s %s\n' "$url" "不可用"
        fi
    done

    if [ -z "$seen_ips" ]; then
        echo
        echo "IPv${family} 未检测到可用公网出口"
        return
    fi

    echo
    echo "公网出口 IP 及运营商："

    for ip in $seen_ips; do

        info=$(curl "-$family" -fsS \
            --noproxy '*' \
            --max-time 5 \
            "https://ipinfo.io/$ip/json" 2>/dev/null)

        echo
        echo "  IP：$ip"

        if [ -n "$info" ] && \
           printf '%s' "$info" | jq -e . >/dev/null 2>&1; then

            printf '%s\n' "$info" | jq -r '
                "  ASN / 运营商：" + (.org // "Unknown"),
                "  国家 / 地区：" + (.country // "Unknown"),
                "  城市：" + (.city // "Unknown")
            '
        else
            echo "  ASN / 运营商：查询失败"
        fi

    done

    ip_count=$(printf '%s\n' $seen_ips | wc -l)

    echo
    echo "不同公网出口 IP 数量：$ip_count"

    if [ "$ip_count" -gt 1 ]; then
        echo "提示：不同回显请求使用了不同的公网 IP"
    fi
}

# 默认 HTTPS 出口

echo
echo "--- 默认 HTTPS 出口 ---"

default_ip=$(curl -fsS \
    --noproxy '*' \
    --max-time 5 \
    https://api64.ipify.org 2>/dev/null)

case "$default_ip" in
    *:*) echo "默认连接：IPv6" ;;
    *.*) echo "默认连接：IPv4" ;;
    *)   echo "默认连接：无法判定" ;;
esac

echo "默认出口 IP：${default_ip:-不可用}"

check_ip 4
check_ip 6

# ==================== MTR 检测函数 ====================

probe() {
    target="$1"

    CURRENT=$((CURRENT + 1))

    printf '\n------------------------------------------------------------\n'
    printf '  [%s/%s] %s\n' "$CURRENT" "$TOTAL" "$target"
    printf '%s\n' '------------------------------------------------------------'

    if mtr -4 -rwnz -c "$COUNT" "$target"; then
        SUCCESS=$((SUCCESS + 1))
    else
        FAILED=$((FAILED + 1))
        echo "探测命令执行失败：$target"
    fi
}

test_group() {
    category="$1"
    shift

    domain_count=$#
    target_count=$((domain_count * 2))

    section "$category | $domain_count 个域名 | $target_count 个地址"

    for domain in "$@"; do
        probe "$domain"
        probe "www.$domain"
    done
}

# ==================== 开始检测 ====================

section "IPv4 MTR 完整路由检测"

echo "原始域名：115"
echo "检测地址：230"
echo "探测次数：1"
echo "探测协议：ICMP"
echo "检测顺序：原始域名 → www 域名"
echo "检测方式：串行"

# ==================== AI ====================

test_group "AI 人工智能" \
    openai.com \
    chatgpt.com \
    anthropic.com \
    claude.ai \
    gemini.google.com \
    ai.google.dev \
    perplexity.ai \
    grok.com \
    x.ai \
    pixtv.ai \
    copilot.microsoft.com \
    huggingface.co

# ==================== Social ====================

test_group "Social 社交平台" \
    x.com \
    twitter.com \
    facebook.com \
    instagram.com \
    threads.net \
    whatsapp.com \
    tiktok.com \
    telegram.org \
    discord.com \
    reddit.com \
    linkedin.com \
    pinterest.com \
    line.me \
    zoom.us

# ==================== Streaming ====================

test_group "Streaming 流媒体" \
    netflix.com \
    youtube.com \
    disneyplus.com \
    hulu.com \
    primevideo.com \
    max.com \
    spotify.com \
    twitch.tv \
    static-cdn.jtvnw.net \
    linetv.tw \
    bilibili.com \
    iq.com \
    crunchyroll.com \
    tv.apple.com

# ==================== Search ====================

test_group "Search 搜索引擎" \
    google.com \
    bing.com \
    duckduckgo.com \
    yahoo.com \
    baidu.com \
    yandex.com \
    brave.com

# ==================== Developer ====================

test_group "Developer 开发者服务" \
    github.com \
    gitlab.com \
    npmjs.com \
    pypi.org \
    docker.com \
    stackoverflow.com \
    cloudflare.com \
    vercel.com \
    netlify.com

# ==================== Cloud ====================

test_group "Cloud 云计算" \
    aws.amazon.com \
    azure.microsoft.com \
    cloud.google.com \
    digitalocean.com \
    linode.com \
    vultr.com \
    hetzner.com

# ==================== Crypto ====================

test_group "Crypto 加密货币" \
    binance.com \
    coinbase.com \
    okx.com \
    kraken.com \
    bybit.com \
    bitget.com \
    coingecko.com \
    etherscan.io

# ==================== Gaming ====================

test_group "Gaming 游戏平台" \
    steampowered.com \
    steamcommunity.com \
    steamcdn-a.akamaihd.net \
    epicgames.com \
    battle.net \
    ea.com \
    playstation.com \
    xbox.com \
    nintendo.com

# ==================== Ecommerce ====================

test_group "Ecommerce 电子商务" \
    amazon.com \
    ebay.com \
    aliexpress.com \
    taobao.com \
    tmall.com \
    jd.com \
    temu.com \
    shein.com \
    walmart.com \
    target.com \
    etsy.com \
    rakuten.co.jp \
    coupang.com \
    mercadolibre.com \
    shopee.com \
    shopee.sg \
    shopee.tw \
    shopee.co.id \
    shopee.vn \
    shopee.com.br \
    lazada.com \
    lazada.sg \
    lazada.co.id \
    lazada.com.my \
    lazada.co.th \
    lazada.vn \
    lazada.com.ph

# ==================== China ====================

test_group "China 中国互联网" \
    qq.com \
    wechat.com \
    weibo.com \
    douyin.com \
    zhihu.com \
    163.com \
    sina.com.cn \
    aliyun.com

# ==================== 检测统计 ====================

END_TIME=$(date +%s)
ELAPSED=$((END_TIME - START_TIME))

section "检测结果统计"

echo "原始域名：115"
echo "计划检测：$TOTAL"
echo "实际检测：$CURRENT"
echo "命令正常完成：$SUCCESS"
echo "命令执行失败：$FAILED"
echo "检测耗时：$((ELAPSED / 60)) 分 $((ELAPSED % 60)) 秒"
echo "结束时间：$(date)"

echo
echo "注意："
echo "1. MTR 可见 ASN 不等于真实出口 ASN。"
echo "2. 中间节点不响应不代表实际转发丢包。"
echo "3. 命令正常完成不代表目标一定响应。"
echo "4. IP 回显仅代表对应 HTTPS 请求的真实出口。"
echo "5. 单轮探测不适合评价长期网络稳定性。"

echo
echo "全部检测完成。"
