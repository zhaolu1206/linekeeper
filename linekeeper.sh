#!/bin/bash
# linekeeper 核心：nurture（養線）| check（檢測）| daily（日報）| test（測試）| geo/report/signals/stats（v0.6 診斷）
# 設定：/etc/linekeeper/config；地區資料：/etc/linekeeper/{keywords,sites}.txt
CONF=/etc/linekeeper/config
# 中文顯示需要 UTF-8 locale（很多 VPS 預設是 C/POSIX，會亂碼）
if locale -a 2>/dev/null | grep -qiE '^c\.utf-?8$'; then export LC_ALL=C.UTF-8 LANG=C.UTF-8
elif locale -a 2>/dev/null | grep -qiE '^en_US\.utf-?8$'; then export LC_ALL=en_US.UTF-8 LANG=en_US.UTF-8; fi
[ -f "$CONF" ] || { echo "未安裝：找不到 $CONF"; exit 1; }
. "$CONF"
HL=${HL:-en}; GL=${GL:-us}; ACCEPT_LANG=${ACCEPT_LANG:-en-US,en;q=0.9}
# v0.6：舊設定沒有 TZ_NAME 時按地區補上（養線作息用）
if [ -z "$TZ_NAME" ]; then case "$REGION" in
  us-los-angeles|us-san-jose|us-seattle) TZ_NAME=America/Los_Angeles;; us-phoenix) TZ_NAME=America/Phoenix;;
  jp-tokyo) TZ_NAME=Asia/Tokyo;; kr-seoul) TZ_NAME=Asia/Seoul;; sg-singapore) TZ_NAME=Asia/Singapore;;
  tw-taipei) TZ_NAME=Asia/Taipei;; esac; fi
NIGHT_PAUSE=${NIGHT_PAUSE:-on}
ST=/var/lib/linekeeper; LOG=/var/log/linekeeper.log; JAR=$ST/cookies.txt
KW=/etc/linekeeper/keywords.txt; SITES=/etc/linekeeper/sites.txt
mkdir -p "$ST"

UAS=(
"Mozilla/5.0 (Windows NT 10.0; Win64; x64) AppleWebKit/537.36 (KHTML, like Gecko) Chrome/131.0.0.0 Safari/537.36"
"Mozilla/5.0 (Macintosh; Intel Mac OS X 10_15_7) AppleWebKit/605.1.15 (KHTML, like Gecko) Version/18.1 Safari/605.1.15"
"Mozilla/5.0 (iPhone; CPU iPhone OS 18_1 like Mac OS X) AppleWebKit/605.1.15 (KHTML, like Gecko) Version/18.1 Mobile/15E148 Safari/604.1"
)
# 每台機器固定一個 UA，看起來像同一個人
UA=${UAS[$(( $(cksum <<<"$(cat /etc/machine-id 2>/dev/null)$NAME" | cut -d' ' -f1) % ${#UAS[@]} ))]}
C=(curl -s --compressed -m 25 -A "$UA" -H "Accept-Language: $ACCEPT_LANG" -b "$JAR" -c "$JAR")

log(){ echo "$(date -u '+%F %T') $*" >> "$LOG"; }
tg(){
  [ -n "$TG_TOKEN" ] && [ -n "$TG_CHAT" ] || return 0
  curl -s -m 15 "https://api.telegram.org/bot$TG_TOKEN/sendMessage" \
    --data-urlencode "chat_id=$TG_CHAT" --data-urlencode "text=$1" >/dev/null
}
cnt(){ echo "$1" >> "$ST/count.$(date -u +%F)"; }
now(){ TZ=${NOTIFY_TZ:-Asia/Taipei} date '+%F %H:%M'; }

# 直連出口：輸出「IP warp狀態 地區」。warp 應為 off，否則檢測與養線的都不是本機直連 IP
egress(){
  local t ip w loc
  t=$(curl -4 -s -m 12 https://www.cloudflare.com/cdn-cgi/trace)
  ip=$(grep -m1 '^ip=' <<<"$t" | cut -d= -f2); w=$(grep -m1 '^warp=' <<<"$t" | cut -d= -f2); loc=$(grep -m1 '^loc=' <<<"$t" | cut -d= -f2)
  echo "${ip:-?} ${w:-?} ${loc:-?}"
}
# 出口守衛：直連才繼續；出口 IP 變了推送一次
direct_ok(){
  local ip w loc old
  read -r ip w loc < <(egress)
  EIP=$ip
  if [ "$w" != off ]; then
    log "egress: warp=$w ip=$ip，出站不是直連，跳過（檢測/養線只對直連 IP 有意義）"
    if [ ! -f "$ST/warn.$(date -u +%F)" ]; then touch "$ST/warn.$(date -u +%F)"
      tg "⚠️ $NAME 出站經過 WARP 或讀不到出口（warp=$w，ip=$ip）。linekeeper 已暫停檢測與養線，請確認 WARP 只給節點分流用，不是全局。"; fi
    return 1
  fi
  if [ -n "$EXPECT_IP" ] && [ "$ip" != "$EXPECT_IP" ]; then log "egress: 出口 $ip 不是設定的 EXPECT_IP $EXPECT_IP"; fi
  old=$(cat "$ST/ip" 2>/dev/null)
  if [ -n "$old" ] && [ "$old" != "$ip" ]; then
    tg "🔁 $NAME 出口 IP 變了：$old → $ip（$(now)）
送中天數統計從新 IP 重新計算。"; rm -f "$ST/state" "$ST/pending" "$ST/since"; fi
  echo "$ip" > "$ST/ip"
  return 0
}

nurture(){
  [ -f "$ST/paused" ] && return
  if [ -f "$ST/backoff" ] && [ $(( $(date +%s) - $(cat "$ST/backoff") )) -lt 21600 ]; then
    log "nurture: 驗證碼退避中，跳過"; return
  fi
  [ "$1" != force ] && (( RANDOM % 4 == 0 )) && { log "nurture: 隨機跳過"; return; }
  # 作息與機房當地一致：當地 01:00–06:59 不養線（NIGHT_PAUSE=off 可關閉）
  if [ "$1" != force ] && [ "$NIGHT_PAUSE" = on ] && [ -n "$TZ_NAME" ]; then
    local h=$((10#$(TZ=$TZ_NAME date +%H))); [ $h -ge 1 ] && [ $h -lt 7 ] && { log "nurture: 當地深夜（$TZ_NAME ${h} 點），跳過"; return; }
  fi
  direct_ok || return
  local n=$(( RANDOM % 3 + 1 )) i q s out tail code
  for i in $(seq $n); do
    if (( RANDOM % 2 )) && [ -s "$KW" ]; then
      q=$(shuf -n1 "$KW")
      out=$("${C[@]}" -L -G -w '\n%{http_code} %{url_effective}' \
            --data-urlencode "q=$q" --data-urlencode "hl=$HL" --data-urlencode "gl=$GL" \
            https://www.google.com/search)
      tail=$(tail -1 <<<"$out")
      if [[ "$tail" == *"/sorry/"* ]] || [ "${tail%% *}" = 429 ]; then
        date +%s > "$ST/backoff"; cnt captcha; log "search: 被要求驗證，暫停 6 小時"; return
      fi
      cnt search; log "search [$q] ${tail%% *}"
    elif [ -s "$SITES" ]; then
      s=$(shuf -n1 "$SITES")
      code=$("${C[@]}" -L -o /dev/null -w '%{http_code}' "$s"); cnt visit; log "visit $s $code"
    fi
    [ "$i" -lt "$n" ] && sleep $(( RANDOM % 90 + 20 ))
  done
}

detect(){  # 輸出：狀態 YouTube地區 Google跳港區 Play地區 Gemini地區 Premium可用
  # $1 為空：走直連（帶養線 cookie）；$1=代理地址（如 socks5h://127.0.0.1:40000）：走 WARP，模擬用戶實際的 Google 路徑，不帶 cookie
  local yp yt ytp gr hk play gem st CC P=()
  if [ -n "$1" ]; then P=(-x "$1"); CC=(curl -s --compressed -m 25 -A "$UA" -H "Accept-Language: $ACCEPT_LANG" "${P[@]}")
  else CC=("${C[@]}"); fi
  yp=$("${CC[@]}" -L https://www.youtube.com/premium)
  yt=$(grep -oE '"INNERTUBE_CONTEXT_GL":"[A-Z]{2}"' <<<"$yp" | head -1 | grep -oE '[A-Z]{2}"$' | tr -d '"')
  grep -q 'www.google.cn' <<<"$yp" && yt=CN
  ytp=unk; grep -qi 'Premium is not available in your country' <<<"$yp" && ytp=no; grep -qi 'ad-free' <<<"$yp" && [ "$ytp" = unk ] && ytp=yes
  gr=$(curl -s -m 20 -A "$UA" "${P[@]}" -o /dev/null -w '%{redirect_url}' https://www.google.com/)
  hk=no; [[ "$gr" == *google.com.hk* || "$gr" == *google.cn* ]] && hk=yes
  play=$(curl -sL --compressed -m 20 -A "$UA" "${P[@]}" -H 'accept-language: en-US;q=0.9' -H 'sec-fetch-mode: navigate' -H 'sec-fetch-dest: document' \
         https://play.google.com/ | grep -oE '<div class="yVZQTb">[^<(]+' | head -1 | sed 's/.*>//; s/ *$//')
  gem=$("${CC[@]}" -L https://gemini.google.com/ | grep -oE ',2,1,200,"[A-Z]{3}"' | head -1 | grep -oE '[A-Z]{3}')
  if [ "$hk" = yes ] || [ "$yt" = CN ] || [ "$yt" = HK ] || [ "$gem" = CHN ] || [ "$gem" = HKG ] \
     || [ "$play" = "Hong Kong" ] || [ "$play" = China ]; then st=SENT
  elif [ -z "$yt" ]; then st=UNKNOWN
  elif [ "$yt" = "$COUNTRY" ]; then st=OK
  else st=OTHER; fi
  play=${play// /_}
  echo "$st ${yt:-?} $hk ${play:-?} ${gem:-?} $ytp"
}

# 用戶實際路徑：經 WARP_PROXY 檢測 Google 判定（面板讓 Google 走 warp 時，用戶看到的是這個）
# 狀態另存 warp_state，同樣連續兩次相同才通知；沒設 WARP_PROXY 就跳過
check_warp(){
  [ -n "$WARP_PROXY" ] || return 0
  local st yt hk play gem ytp last prev wip d
  wip=$(curl -4 -s -m 12 -x "$WARP_PROXY" https://www.cloudflare.com/cdn-cgi/trace | grep -m1 '^ip=' | cut -d= -f2)
  [ -z "$wip" ] && wip=$(curl -s -m 12 -x "$WARP_PROXY" https://www.cloudflare.com/cdn-cgi/trace | grep -m1 '^ip=' | cut -d= -f2)
  if [ -z "$wip" ]; then log "warp: 代理 $WARP_PROXY 不通"; st=DOWN
  else read -r st yt hk play gem ytp < <(detect "$WARP_PROXY"); fi
  d=$(detail $st ${yt:-?} ${hk:-?} ${play:-?} ${gem:-?} ${ytp:-?})
  log "warp: $st yt=$yt hk=$hk play=$play gemini=$gem premium=$ytp ip=$wip"
  echo "$(date -u +%FT%TZ) $st ${yt:-?} ${hk:-?} ${play:-?} ${gem:-?} ${ytp:-?} ${wip:-?}" >> "$ST/history_warp"
  [ "$st" = UNKNOWN ] && return
  last=$(cat "$ST/warp_state" 2>/dev/null || echo NONE); prev=$(cat "$ST/warp_pending" 2>/dev/null)
  if [ "$st" = "$last" ]; then rm -f "$ST/warp_pending"; return; fi
  if [ "$last" != NONE ] && [ "$prev" != "$st" ]; then echo "$st" > "$ST/warp_pending"; return; fi
  echo "$st" > "$ST/warp_state"; rm -f "$ST/warp_pending"
  [ "$last" = NONE ] && return
  case "$st" in
    SENT) tg "🔴 $NAME 的 WARP 出口（用戶實際走的 Google 路徑）也被判送中！（$(now)）
$d
用戶會受影響，請在機場專案處理分流。";;
    DOWN) tg "🔴 $NAME 的 WARP 代理 $WARP_PROXY 不通（$(now)），走 warp 的節點 Google 會打不開。";;
    OK)   tg "🟢 $NAME 的 WARP 路徑恢復正常（$(now)）
$d";;
    OTHER) tg "🟡 $NAME 的 WARP 路徑地區變成 $yt（$(now)）";;
  esac
}
warp_line(){
  [ -n "$WARP_PROXY" ] || return 0
  local h t st yt hk play gem ytp wip
  h=$(tail -n1 "$ST/history_warp" 2>/dev/null); [ -z "$h" ] && { echo "用戶路徑（WARP）：尚未檢測"; return; }
  read -r t st yt hk play gem ytp wip <<<"$h"
  [ "$st" = DOWN ] && { echo "用戶路徑（WARP）：代理不通"; return; }
  echo "用戶路徑（WARP $wip）：$(label $st)｜YouTube $yt｜Gemini $gem"
}

detail(){ echo "YouTube $2｜Premium $6｜Google 跳港區 $3｜Play ${4//_/ }｜Gemini $5"; }

label(){ case "$1" in OK) echo "正常";; SENT) echo "送中";; OTHER) echo "地區偏移";; DOWN) echo "不通";; *) echo "未知";; esac; }

check(){ check_direct; check_warp; }
check_direct(){
  local st yt hk play gem ytp last prev d
  direct_ok || return
  read -r st yt hk play gem ytp < <(detect)
  d=$(detail $st $yt $hk $play $gem $ytp)
  log "check: $st yt=$yt hk=$hk play=$play gemini=$gem premium=$ytp"
  echo "$(date -u +%FT%TZ) $st $yt $hk $play $gem $ytp ${EIP:-?}" >> "$ST/history"
  [ "$st" = UNKNOWN ] && return
  last=$(cat "$ST/state" 2>/dev/null || echo NONE)
  prev=$(cat "$ST/pending" 2>/dev/null)
  if [ "$st" = "$last" ]; then rm -f "$ST/pending"; return; fi
  # 連續兩次相同才算變化，避免抖動誤報（首次直接記錄）
  if [ "$last" != NONE ] && [ "$prev" != "$st" ]; then echo "$st" > "$ST/pending"; return; fi
  echo "$st" > "$ST/state"; rm -f "$ST/pending"; date -u +%FT%TZ > "$ST/since"
  if [ "$last" = NONE ]; then
    tg "ℹ️ $NAME 開始監測：目前$(label $st)，目標 $COUNTRY
$d"; return
  fi
  case "$st" in
    SENT)  tg "🔴 $NAME 被送中了！（$(now)）
$d";;
    OK)    tg "🟢 $NAME 已恢復正常（$(now)）
$d";;
    OTHER) tg "🟡 $NAME 地區變成 $yt，目標是 $COUNTRY（$(now)）
$d";;
  esac
}

daily(){
  local f s v c st yt hk play gem ytp since
  f="$ST/count.$(date -u -d yesterday +%F)"
  s=$(grep -c search "$f" 2>/dev/null); v=$(grep -c visit "$f" 2>/dev/null); c=$(grep -c captcha "$f" 2>/dev/null)
  if direct_ok; then read -r st yt hk play gem ytp < <(detect); else st=UNKNOWN; fi
  since=$(cat "$ST/since" 2>/dev/null)
  tg "📋 $NAME 日報（直連 IP）：$(label $st)
$(detail $st $yt $hk $play $gem $ytp)
昨日：搜尋 ${s:-0} 次、瀏覽 ${v:-0} 次、驗證碼 ${c:-0} 次${since:+
此狀態始於 $since}
$(stats_line)
$(warp_line)$([ -f "$ST/paused" ] && echo '
⏸ 養線已暫停')"
  find "$ST" \( -name 'count.*' -o -name 'warn.*' \) -mtime +14 -delete
  [ -f "$ST/history" ] && tail -n 3000 "$ST/history" > "$ST/h.tmp" && mv "$ST/h.tmp" "$ST/history"
}


# 送中天數統計（直連 IP，按 history 每小時記錄；出口 IP 換了只算新 IP）
stats_line(){
  [ -s "$ST/history" ] || return 0
  local ip cut30 out since cur=""
  ip=$(cat "$ST/ip" 2>/dev/null); cut30=$(date -u -d '30 days ago' +%F)
  out=$(awk -v ip="$ip" -v cut="$cut30" '
    { d=substr($1,1,10); if (ip!="" && $8!="" && $8!="?" && $8!=ip) next; if (d<cut) next
      n++; if ($2=="SENT") { s++; sd[d]=1; if (first=="") first=d } }
    END { k=0; for (x in sd) k++; printf "%d %d %d %s", n, s, k, (first==""?"-":first) }' "$ST/history")
  set -- $out
  [ "$(cat "$ST/state" 2>/dev/null)" = SENT ] && { since=$(cat "$ST/since" 2>/dev/null); [ -n "$since" ] && cur=$(( ($(date +%s) - $(date -d "$since" +%s)) / 86400 )); }
  echo "近 30 天：送中 $3 天（$2/$1 次檢測）${cur:+，本次已持續 $cur 天}$([ "$4" != - ] && echo "，最早 $4")"
}

# 多個公開定位庫對比；Google 自己的判定看 detect。輸出「來源|國家|城市」
geo_rows(){
  local ip=$1 j
  j=$(curl -s -m 12 "https://ipinfo.io/$ip/json");                 echo "ipinfo|$(jq -r '.country//"?"' <<<"$j" 2>/dev/null)|$(jq -r '.city//""' <<<"$j" 2>/dev/null)"
  j=$(curl -s -m 15 "https://stat.ripe.net/data/maxmind-geo-lite/data.json?resource=$ip")
  echo "MaxMind GeoLite|$(jq -r '.data.located_resources[0].locations[0].country//"?"' <<<"$j" 2>/dev/null)|$(jq -r '.data.located_resources[0].locations[0].city//""' <<<"$j" 2>/dev/null)"
  j=$(curl -s -m 12 "https://api.db-ip.com/v2/free/$ip");          echo "DB-IP|$(jq -r '.countryCode//"?"' <<<"$j" 2>/dev/null)|$(jq -r '.city//""' <<<"$j" 2>/dev/null)"
  j=$(curl -s -m 12 "http://ip-api.com/json/$ip?fields=countryCode,city"); echo "ip-api|$(jq -r '.countryCode//"?"' <<<"$j" 2>/dev/null)|$(jq -r '.city//""' <<<"$j" 2>/dev/null)"
  j=$(curl -s -m 12 "https://ipwho.is/$ip");                       echo "ipwho.is|$(jq -r '.country_code//"?"' <<<"$j" 2>/dev/null)|$(jq -r '.city//""' <<<"$j" 2>/dev/null)"
  j=$(curl -s -m 12 "https://api.iplocation.net/?ip=$ip");         echo "iplocation.net|$(jq -r '.country_code2//"?"' <<<"$j" 2>/dev/null)|"
}
geo(){
  local ip=${1:-$(cat "$ST/ip" 2>/dev/null)} r src cc city bad=""
  [ -z "$ip" ] && read -r ip _ _ < <(egress)
  echo "🌐 $NAME 直連 IP $ip 定位對比（目標 $COUNTRY）"
  while IFS='|' read -r src cc city; do
    if [ "$cc" = CN ] || [ "$cc" = HK ]; then r="🔴"; bad="$bad $src"; elif [ "$cc" = "$COUNTRY" ]; then r="🟢"; else r="🟡"; fi
    echo "$r $src：$cc $city"
  done < <(geo_rows "$ip")
  local h; h=$(tail -n1 "$ST/history" 2>/dev/null); set -- $h
  [ -n "$h" ] && echo "Google（最近一次檢測 $1）：$(label $2)｜YouTube $3｜Gemini $6"
  [ -n "$bad" ] && echo "說 CN/HK 的公開庫：$bad（可到各自網站自助更正）" || echo "公開庫都沒有判 CN/HK；送中只在 Google 自己的資料裡，要靠 Google 更正表單"
}

cname(){ case "$1" in US) echo "United States";; JP) echo Japan;; KR) echo "South Korea";; SG) echo Singapore;; TW) echo Taiwan;; *) echo "$1";; esac; }
# 生成 Google「Report IP problems」表單可貼上的內容（不提交，不含任何憑據）
report(){
  local ip=${1:-$(cat "$ST/ip" 2>/dev/null)} j org h t st yt hk play gem ytp since dbs
  [ -z "$ip" ] && read -r ip _ _ < <(egress)
  j=$(curl -s -m 12 "https://ipinfo.io/$ip/json"); org=$(jq -r '.org//""' <<<"$j" 2>/dev/null)
  # 用最近一次「送中」的檢測當證據；沒有送中紀錄就不需要提交
  h=$(awk -v ip="$ip" '$2=="SENT" && ($8=="" || $8=="?" || $8==ip)' "$ST/history" 2>/dev/null | tail -n1)
  [ -z "$h" ] && { echo "ℹ️ $NAME（$ip）沒有送中紀錄，不需要提交 Google 更正。"; return; }
  read -r t st yt hk play gem ytp _ <<<"$h"
  [ "$(cat "$ST/state" 2>/dev/null)" = SENT ] && since=$(cat "$ST/since" 2>/dev/null)
  dbs=$(geo_rows "$ip" | awk -F'|' -v c="$COUNTRY" '$2==c{printf "%s%s (%s%s)", (n++?", ":""), $1, $2, ($3==""?"":" "$3)}')
  cat <<EOF
📝 Google 定位更正表單：https://support.google.com/websearch/workflow/9308722
（用 Google 帳號登入填寫；表單是英文，下面整段可直接貼上。Google 表示更新可能超過一個月、不會個別回覆。）

IP address: $ip
Correct country: $(cname "$COUNTRY")${CITY:+ ($CITY)}

Description:
$ip${org:+ ($org)} is a server in a data center in ${CITY:+$CITY, }$(cname "$COUNTRY"). Google products treat this IP as China/Hong Kong (checked ${t%%T*}): YouTube region ${yt:-?}, Gemini region ${gem:-?}, google.com redirects to google.com.hk: ${hk:-?}, Google Play country: ${play//_/ }.${since:+ This started around ${since%%T*}.}${dbs:+
Third-party geolocation databases place it in $(cname "$COUNTRY"): ${dbs}.}
Please update the country for this IP to $(cname "$COUNTRY").
EOF
}

# 養線信號與機房是否一致（只檢查、不修改）
signals(){
  local ip w loc sys ok=1
  read -r ip w loc < <(egress)
  echo "🔎 $NAME 養線信號檢查（目標 $COUNTRY $CITY）"
  [ "$w" = off ] && echo "🟢 直連出口 $ip，warp=off，Cloudflare 看到的位置 $loc" || { echo "🔴 出口 warp=$w：養的不是直連 IP"; ok=0; }
  [ "$GL" = "$(tr A-Z a-z <<<"$COUNTRY")" ] && echo "🟢 搜尋 gl=$GL" || { echo "🟡 搜尋 gl=$GL 與目標 $COUNTRY 不一致"; ok=0; }
  [[ "$ACCEPT_LANG" == *-"$COUNTRY"* || "$ACCEPT_LANG" == "$HL"* ]] && echo "🟢 語言 hl=$HL，Accept-Language=$ACCEPT_LANG" || { echo "🟡 Accept-Language=$ACCEPT_LANG 與地區不符"; ok=0; }
  [[ "$ACCEPT_LANG" == *zh* ]] && { echo "🔴 Accept-Language 含中文"; ok=0; }
  if [ -n "$TZ_NAME" ]; then echo "🟢 養線作息時區 $TZ_NAME，當地現在 $(TZ=$TZ_NAME date +%H:%M)，深夜暫停 $NIGHT_PAUSE"
  else echo "🟡 沒有地區時區，養線 24 小時平均分佈"; ok=0; fi
  sys=$(timedatectl show -p Timezone --value 2>/dev/null); echo "ℹ️ 系統時區 ${sys:-?}（HTTP 請求不帶時區，只影響日誌時間）"
  [ -n "$WARP_PROXY" ] && echo "ℹ️ 用戶路徑檢測：經 $WARP_PROXY" || echo "ℹ️ 沒設 WARP_PROXY，不檢測用戶經 warp 的 Google 判定"
  [ $ok = 1 ] && echo "結論：信號一致" || echo "結論：有不一致，見上"
}

reply(){ tg "$1"; }
# 中文按鈕菜單（Telegram 回覆鍵盤，常駐在輸入框下方）
KB='{"keyboard":[[{"text":"📊 狀態"},{"text":"🖥 機器列表"}],[{"text":"🔍 立即檢測"},{"text":"🌱 養線一次"}],[{"text":"⏸ 暫停養線"},{"text":"▶️ 恢復養線"}],[{"text":"🌐 定位對比"},{"text":"📝 申訴內容"}],[{"text":"❓ 說明"}]],"resize_keyboard":true,"is_persistent":true}'
reply_kb(){
  [ -n "$TG_TOKEN" ] && [ -n "$TG_CHAT" ] || return 0
  curl -s -m 15 "https://api.telegram.org/bot$TG_TOKEN/sendMessage" --data-urlencode "chat_id=$TG_CHAT" \
    --data-urlencode "text=$1" --data-urlencode "reply_markup=$KB" >/dev/null
}
HELP_TXT="點下方按鈕即可（按鈕對所有機器生效）：
📊 狀態　🖥 機器列表　🔍 立即檢測
🌱 養線一次　⏸ 暫停養線　▶️ 恢復養線
🌐 定位對比　📝 申訴內容（Google 更正表單要填的字）

只管某一台：打字「暫停 機器名稱」，例如：暫停 $NAME
可用的字：狀態、檢測、養線、暫停、恢復、列表、定位、申訴、菜單
按鈕不見了：發「菜單」或 /menu"
# 把中文（繁/簡）或 / 指令統一成內部指令名
norm_cmd(){
  case "$1" in
    /*) local c=${1%%@*}; echo "${c#/}";;
    *狀態*|*状态*) echo status;;
    *列表*|*機器*|*机器*) echo list;;
    *檢測*|*检测*) echo check;;
    *暫停*|*暂停*) echo pause;;
    *恢復*|*恢复*) echo resume;;
    *養線*|*养线*) echo nurture;;
    *定位*) echo geo;;
    *申訴*|*申诉*) echo report;;
    *說明*|*说明*|*幫助*|*帮助*) echo help;;
    *菜單*|*菜单*|*選單*|*选单*) echo menu;;
  esac
}
status_msg(){
  local h st yt hk play gem ytp t since f a b c
  h=$(tail -n1 "$ST/history" 2>/dev/null)
  if [ -z "$h" ]; then echo "$NAME：尚未檢測"; return; fi
  read -r t st yt hk play gem ytp hip <<<"$h"
  since=$(cat "$ST/since" 2>/dev/null); f="$ST/count.$(date -u +%F)"
  a=$(grep -c search "$f" 2>/dev/null); b=$(grep -c visit "$f" 2>/dev/null); c=$(grep -c captcha "$f" 2>/dev/null)
  echo "📍 $NAME：$(label $st)（目標 $COUNTRY）
$(detail $st $yt $hk $play $gem $ytp)
上次檢測 $t（直連出口 ${hip:-?}）${since:+，此狀態始於 $since}
$(stats_line)
$(warp_line)
今天(UTC) 搜尋 ${a:-0}、瀏覽 ${b:-0}、驗證碼 ${c:-0}
養線：$([ -f "$ST/paused" ] && echo 已暫停 || echo 自動運行中)"
}
# 只接受 TG_CHAT 發來的白名單指令；不執行任何 shell 內容
bot(){
  [ "$TG_CMD" = on ] && [ -n "$TG_TOKEN" ] && [ -n "$TG_CHAT" ] || return 0
  command -v jq >/dev/null || { log "bot: 缺少 jq"; return; }
  local r last max cmd arg me now_s
  # 不帶 offset：同一個 bot 可以給多台機器共用，每台自己記錄處理到哪裡
  r=$(curl -s -m 20 "https://api.telegram.org/bot$TG_TOKEN/getUpdates?allowed_updates=%5B%22message%22%5D")
  [[ "$r" == *'"ok":true'* ]] || { log "bot: getUpdates 失敗 ${r:0:120}"; return; }
  max=$(jq '[.result[].update_id] | max // 0' <<<"$r")
  if [ ! -f "$ST/tg_last" ]; then echo "$max" > "$ST/tg_last"; return; fi   # 首次啟用，不執行舊訊息
  last=$(cat "$ST/tg_last"); now_s=$(date +%s)
  [ "$max" -gt "$last" ] && echo "$max" > "$ST/tg_last"
  jq -r --argjson last "$last" --arg chat "$TG_CHAT" --argjson now "$now_s" \
    '.result[] | select(.update_id > $last) | select((.message.chat.id|tostring) == $chat)
     | select(($now - (.message.date // 0)) < 600) | (.message.text // "") | gsub("\n";" ")' <<<"$r" |
  while read -r line; do
    set -f; set -- $line; set +f
    # 按鈕文字前面有表情符號：第一個字認不出就看第二個
    cmd=$(norm_cmd "$1"); [ -z "$cmd" ] && [ $# -gt 1 ] && { shift; cmd=$(norm_cmd "$1"); }
    arg=$2
    [ -z "$cmd" ] && continue
    # 中文按鈕不帶名稱 = 全部機器；/ 指令維持原本規則
    [ -z "$arg" ] && [[ "$1" != /* ]] && arg=all
    me=no; { [ "$arg" = "$NAME" ] || [ "$arg" = all ]; } && me=yes
    log "bot: 收到 $cmd $arg"
    case "$cmd" in
      start|menu|help) reply_kb "🖥 $NAME 在線。
$HELP_TXT";;
      list)    reply "🖥 $NAME（$COUNTRY $CITY）$([ -f "$ST/paused" ] && echo ⏸ 已暫停 || echo ▶️ 養線中)";;
      status)  { [ -z "$arg" ] || [ "$me" = yes ]; } && reply "$(status_msg)";;
      check)   [ "$me" = yes ] && { reply "🔍 $NAME 檢測中…"; check; reply "$(status_msg)"; };;
      nurture) [ "$me" = yes ] && { systemd-run --no-block --quiet "$0" nurture force >/dev/null 2>&1; reply "🌱 $NAME 開始養線一次"; };;
      pause)   [ "$me" = yes ] && { touch "$ST/paused"; reply "⏸ $NAME 已暫停自動養線（檢測與送中通知照常）"; };;
      resume)  [ "$me" = yes ] && { rm -f "$ST/paused"; reply "▶️ $NAME 已恢復自動養線"; };;
      geo)     [ "$me" = yes ] && reply "$(geo)";;
      report)  [ "$me" = yes ] && reply "$(report)";;
    esac
  done
}

case "$1" in
  bot)     bot;;
  nurture) nurture "$2";;
  check)   check;;
  daily)   daily;;
  detect)  detect "$2";;
  egress)  egress;;
  geo)     geo "$2";;
  report)  report "$2";;
  signals) signals;;
  stats)   stats_line;;
  test)    read -r st yt hk play gem ytp < <(detect)
           echo "狀態：$(label $st)"; echo "$(detail $st $yt $hk $play $gem $ytp)"
           if [ -z "$TG_TOKEN" ] || [ -z "$TG_CHAT" ]; then echo "Telegram 未設定"
           else r=$(curl -s -m 15 "https://api.telegram.org/bot$TG_TOKEN/sendMessage" --data-urlencode "chat_id=$TG_CHAT" \
                     --data-urlencode "text=✅ $NAME linekeeper 測試：$(label $st)
$(detail $st $yt $hk $play $gem $ytp)")
                [[ "$r" == *'"ok":true'* ]] && echo "已發送 Telegram 測試訊息" || echo "Telegram 發送失敗：${r:0:200}"; fi;;
  *) echo "用法：$0 nurture|check|daily|detect [代理]|egress|geo [IP]|report [IP]|signals|stats|test|bot";;
esac
