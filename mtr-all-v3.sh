#!/bin/sh
export LC_ALL=C
COUNT=1
MAX_HOPS=15
INTERVAL=0.2
GRACE=1
CONCURRENT=10
TIMEOUT=15
for cmd in mtr curl jq timeout awk; do
    command -v "$cmd" >/dev/null 2>&1 || { echo "缺少依赖: $cmd"; exit 1; }
done
WORK=$(mktemp -d) || exit 1
PIDS=""
cleanup() { for p in $PIDS; do kill "$p" 2>/dev/null || :; done; for p in $PIDS; do wait "$p" 2>/dev/null || :; done; rm -rf "$WORK"; }
trap cleanup EXIT
trap 'exit 130' INT
trap 'exit 143' TERM
START=$(date +%s)
section() { printf '\n========== %s ==========\n' "$1"; }
BASE4=""
BASE6=""
FAMILIES=""
section '网络环境（真实对外 IP）'
echo "主机: $(hostname) | 时间: $(date)"
for family in 4 6; do
    section "IPv$family"
    seen=""
    for url in https://api.ip.sb/ip https://ipinfo.io/ip https://icanhazip.com https://api64.ipify.org https://checkip.amazonaws.com https://ifconfig.me/ip; do
        ip=$(curl -"$family" -fsS --noproxy '*' --connect-timeout 2 --max-time 4 "$url" 2>/dev/null | tr -d '[:space:]')
        case "$family:$ip" in 4:*.*|6:*:*) ;; *) ip="";; esac
        printf '%-38s %s\n' "$url" "${ip:-不可用}"
        [ -n "$ip" ] || continue
        case " $seen " in *" $ip "*) ;; *) seen="$seen $ip";; esac
    done
    [ -z "$seen" ] || FAMILIES="$FAMILIES $family"
    BASE_ASNS=""
    for ip in $seen; do
        info=$(curl -"$family" -fsS --noproxy '*' --max-time 5 "https://ipinfo.io/$ip/json" 2>/dev/null)
        org=$(printf '%s' "$info" | jq -r '.org // empty' 2>/dev/null)
        country=$(printf '%s' "$info" | jq -r '.country // empty' 2>/dev/null)
        printf '%s | %s | %s\n' "$ip" "${org:-未知}" "${country:-未知}"
        asn=$(printf '%s\n' "$org" | awk '$1 ~ /^AS[1-9][0-9]*$/ {print $1}')
        if [ -n "$asn" ]; then
            case " $BASE_ASNS " in *" $asn "*) ;; *) BASE_ASNS="$BASE_ASNS $asn";; esac
        fi
    done
    case "$family" in 4) BASE4="$BASE_ASNS";; 6) BASE6="$BASE_ASNS";; esac
done
echo "IPv4 比较基准: ${BASE4:-未知}"
echo "IPv6 比较基准: ${BASE6:-未知}"
[ -n "$FAMILIES" ] || { echo "未检测到可用公网出口，停止探测"; exit 1; }
# 每行：分类|原始域名；沿用上一版列表
cat > "$WORK/domains" <<'DOMAINS'
AI|openai.com
AI|chatgpt.com
AI|anthropic.com
AI|claude.ai
AI|gemini.google.com
AI|ai.google.dev
AI|perplexity.ai
AI|grok.com
AI|x.ai
AI|pixtv.ai
AI|copilot.microsoft.com
AI|huggingface.co
Social|x.com
Social|twitter.com
Social|facebook.com
Social|instagram.com
Social|threads.net
Social|whatsapp.com
Social|tiktok.com
Social|telegram.org
Social|discord.com
Social|reddit.com
Social|linkedin.com
Social|pinterest.com
Social|line.me
Social|zoom.us
Streaming|netflix.com
Streaming|youtube.com
Streaming|disneyplus.com
Streaming|hulu.com
Streaming|primevideo.com
Streaming|max.com
Streaming|spotify.com
Streaming|twitch.tv
Streaming|static-cdn.jtvnw.net
Streaming|linetv.tw
Streaming|bilibili.com
Streaming|iq.com
Streaming|crunchyroll.com
Streaming|tv.apple.com
Search|google.com
Search|bing.com
Search|duckduckgo.com
Search|yahoo.com
Search|baidu.com
Search|yandex.com
Search|brave.com
Developer|github.com
Developer|gitlab.com
Developer|npmjs.com
Developer|pypi.org
Developer|docker.com
Developer|stackoverflow.com
Developer|cloudflare.com
Developer|vercel.com
Developer|netlify.com
Cloud|aws.amazon.com
Cloud|azure.microsoft.com
Cloud|cloud.google.com
Cloud|digitalocean.com
Cloud|linode.com
Cloud|vultr.com
Cloud|hetzner.com
Crypto|binance.com
Crypto|coinbase.com
Crypto|okx.com
Crypto|kraken.com
Crypto|bybit.com
Crypto|bitget.com
Crypto|coingecko.com
Crypto|etherscan.io
Gaming|steampowered.com
Gaming|steamcommunity.com
Gaming|steamcdn-a.akamaihd.net
Gaming|epicgames.com
Gaming|battle.net
Gaming|ea.com
Gaming|playstation.com
Gaming|xbox.com
Gaming|nintendo.com
Ecommerce|amazon.com
Ecommerce|ebay.com
Ecommerce|aliexpress.com
Ecommerce|taobao.com
Ecommerce|tmall.com
Ecommerce|jd.com
Ecommerce|temu.com
Ecommerce|shein.com
Ecommerce|walmart.com
Ecommerce|target.com
Ecommerce|etsy.com
Ecommerce|rakuten.co.jp
Ecommerce|coupang.com
Ecommerce|mercadolibre.com
Ecommerce|shopee.com
Ecommerce|shopee.sg
Ecommerce|shopee.tw
Ecommerce|shopee.co.id
Ecommerce|shopee.vn
Ecommerce|shopee.com.br
Ecommerce|lazada.com
Ecommerce|lazada.sg
Ecommerce|lazada.co.id
Ecommerce|lazada.com.my
Ecommerce|lazada.co.th
Ecommerce|lazada.vn
Ecommerce|lazada.com.ph
China|qq.com
China|wechat.com
China|weibo.com
China|douyin.com
China|zhihu.com
China|163.com
China|sina.com.cn
China|aliyun.com
DOMAINS
# 以下四个域名不生成 www 检测任务
awk -F'|' '
{
    print ++n "|" $1 "|NONWWW|" $2
    if ($2 != "gemini.google.com" &&
        $2 != "static-cdn.jtvnw.net" &&
        $2 != "tv.apple.com" &&
        $2 != "steamcdn-a.akamaihd.net")
        print ++n "|" $1 "|WWW|www." $2
}' "$WORK/domains" > "$WORK/tasks"
TOTAL=$(wc -l < "$WORK/tasks" | tr -d ' ')
first_public() {
    awk -v family="$2" '
    function public(ip,a,n,i) {
        if(family==6) {
            ip=tolower(ip)
            if(ip !~ /^[23][0-9a-f][0-9a-f][0-9a-f]:/ || ip !~ /^[0-9a-f:]+$/) return 0
            if(ip ~ /^2001:0?db8:/ || ip ~ /^3fff:/) return 0
            return 1
        }
        n=split(ip,a,"."); if(n!=4)return 0
        for(i=1;i<=4;i++)if(a[i]!~/^[0-9]+$/ || a[i]>255)return 0
        if(a[1]==0||a[1]==10||a[1]==127||a[1]>=224)return 0
        if(a[1]==100&&a[2]>=64&&a[2]<=127)return 0
        if(a[1]==169&&a[2]==254)return 0
        if(a[1]==172&&a[2]>=16&&a[2]<=31)return 0
        if(a[1]==192&&(a[2]==168||(a[2]==0&&(a[3]==0||a[3]==2))))return 0
        if(a[1]==198&&(a[2]==18||a[2]==19||(a[2]==51&&a[3]==100)))return 0
        if(a[1]==203&&a[2]==0&&a[3]==113)return 0
        return 1
    }
    $1 ~ /^[0-9]+\./ {
        for(j=2;j<=NF;j++) if(public($j)) {
            asn="Unknown"; for(k=2;k<j;k++)if($k~/^AS[0-9]+$/)asn=$k
            print asn, $j; exit
        }
    }' "$1"
}
# 按用户指定规则，仅比较时将两个 ASN 视为等效
asn_matches() {
    for base in $BASE_ASNS; do
        [ "$base" = "$1" ] && return 0
        case "$base:$1" in
            AS139883:AS23856|AS23856:AS139883) return 0 ;;
        esac
    done
    return 1
}
worker() {
    slot=$1
    while IFS='|' read -r id category variant target; do
        [ $(( (id - 1) % CONCURRENT + 1 )) -eq "$slot" ] || continue
        rc=0
        timeout "$TIMEOUT" mtr -"$family" -rwnz -c "$COUNT" -m "$MAX_HOPS" -i "$INTERVAL" -G "$GRACE" "$target" > "$WORK/$id.out" 2>&1 || rc=$?
        hop=$(first_public "$WORK/$id.out" "$family")
        asn=$(printf '%s\n' "$hop" | awk '{print $1}')
        ip=$(printf '%s\n' "$hop" | awk '{print $2}')
        status=UNKNOWN
        if [ "$rc" -eq 0 ] && [ -n "$BASE_ASNS" ] && [ -n "$ip" ] && [ -n "$asn" ] && [ "$asn" != Unknown ] && [ "$asn" != AS0 ]; then
            if asn_matches "$asn"; then status=SAME; else status=DIFFERENT; fi
        fi
        printf '%s|%s|%s|%s|%s|%s\n' "$variant" "$target" "$status" "${asn:-Unknown}" "${ip:-Unknown}" "$rc" > "$WORK/$id.result"
        touch "$WORK/$id.done"
    done < "$WORK/tasks"
}
run_family() {
family="$1"
case "$family" in 4) BASE_ASNS="$BASE4";; 6) BASE_ASNS="$BASE6";; esac
rm -f "$WORK"/*.done "$WORK"/*.out "$WORK"/*.result "$WORK/results"
section "IPv$family MTR | $TOTAL 地址 | $CONCURRENT 并发 | $MAX_HOPS 跳 | $COUNT 轮"
slot=1
while [ "$slot" -le "$CONCURRENT" ]; do
    worker "$slot" & PIDS="$PIDS $!"
    slot=$((slot+1))
done
previous=""
while IFS='|' read -r id category variant target; do
    if [ "$category" != "$previous" ]; then section "$category"; previous=$category; fi
    while [ ! -f "$WORK/$id.done" ]; do
        alive=0
        for p in $PIDS; do if kill -0 "$p" 2>/dev/null; then alive=1; fi; done
        if [ "$alive" -eq 0 ]; then echo '后台任务异常结束'; exit 1; fi
        sleep 0.2
    done
    printf '\n--- [%s/%s] %s ---\n' "$id" "$TOTAL" "$target"
    cat "$WORK/$id.out"
    IFS='|' read -r v d status asn ip rc < "$WORK/$id.result"
    printf '首个可见公网节点: %s %s | %s | MTR rc=%s\n' "$ip" "$asn" "$status" "$rc"
    cat "$WORK/$id.result" >> "$WORK/results"
done < "$WORK/tasks"
for p in $PIDS; do wait "$p"; done
PIDS=""
section '首个公网节点 ASN 汇总'
echo "本机 IPv$family 出口 ASN: ${BASE_ASNS:-未知}"
echo "等效 ASN 规则: AS139883 = AS23856（仅用于比较）"
echo "跳过 www 变体: 4 个"
for variant in NONWWW WWW; do
    section "$variant"
    awk -F'|' -v v="$variant" '$1==v {n++; c[$3]++} END {printf "总数: %d | 相同: %d | 不同: %d | 无法判定: %d\n",n,c["SAME"],c["DIFFERENT"],c["UNKNOWN"]}' "$WORK/results"
    echo 'ASN 不同的域名:'
    awk -F'|' -v v="$variant" '$1==v&&$3=="DIFFERENT" {printf "%-40s %-12s %s\n",$2,$4,$5;n++} END {if(!n)print "无"}' "$WORK/results"
    echo '无法判定的域名:'
    awk -F'|' -v v="$variant" '$1==v&&$3=="UNKNOWN" {print $2,$4,$5; n++} END {if(!n)print "无"}' "$WORK/results"
done
section "IPv$family 综合统计"
awk -F'|' '{n++;c[$3]++;if($6!=0)fail++} END {printf "总数: %d | 相同: %d | 不同: %d | 无法判定: %d | 命令失败: %d\n",n,c["SAME"],c["DIFFERENT"],c["UNKNOWN"],fail}' "$WORK/results"
cp "$WORK/results" "$WORK/results.$family"
}
for family in $FAMILIES; do run_family "$family"; done
section "全部协议综合统计"
awk -F'|' '{n++;c[$3]++} END {printf "总数: %d | 相同: %d | 不同: %d | 无法判定: %d\n",n,c["SAME"],c["DIFFERENT"],c["UNKNOWN"]}' "$WORK"/results.[46]
echo "耗时: $(($(date +%s)-START)) 秒"
echo '注意: 首个可见公网 ASN 不是实际 NAT 出口 ASN；隐藏节点可能使目标成为首个可见公网节点。'
