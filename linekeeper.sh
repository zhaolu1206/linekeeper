#!/bin/bash
# linekeeper 核心：nurture（養線）| check（檢測）| daily（日報）| test（測試）
# 設定：/etc/linekeeper/config；地區資料：/etc/linekeeper/{keywords,sites}.txt
CONF=/etc/linekeeper/config
# 中文顯示需要 UTF-8 locale（很多 VPS 預設是 C/POSIX，會亂碼）
if locale -a 2>/dev/null | grep -qiE '^c\.utf-?8$'; then export LC_ALL=C.UTF-8 LANG=C.UTF-8
elif locale -a 2>/dev/null | grep -qiE '^en_US\.utf-?8$'; then export LC_ALL=en_US.UTF-8 LANG=en_US.UTF-8; fi
[ -f "$CONF" ] || { echo "未安裝：找不到 $CONF"; exit 1; }
. "$CONF"
HL=${HL:-en}; GL=${GL:-us}; ACCEPT_LANG=${ACCEPT_LANG:-en-US,en;q=0.9}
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

nurture(){
  [ -f "$ST/paused" ] && return
  if [ -f "$ST/backoff" ] && [ $(( $(date +%s) - $(cat "$ST/backoff") )) -lt 21600 ]; then
    log "nurture: 驗證碼退避中，跳過"; return
  fi
  [ "$1" != force ] && (( RANDOM % 4 == 0 )) && { log "nurture: 隨機跳過"; return; }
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
  local yp yt ytp gr hk play gem st
  yp=$("${C[@]}" -L https://www.youtube.com/premium)
  yt=$(grep -oE '"INNERTUBE_CONTEXT_GL":"[A-Z]{2}"' <<<"$yp" | head -1 | grep -oE '[A-Z]{2}"$' | tr -d '"')
  grep -q 'www.google.cn' <<<"$yp" && yt=CN
  ytp=unk; grep -qi 'Premium is not available in your country' <<<"$yp" && ytp=no; grep -qi 'ad-free' <<<"$yp" && [ "$ytp" = unk ] && ytp=yes
  gr=$(curl -s -m 20 -A "$UA" -o /dev/null -w '%{redirect_url}' https://www.google.com/)
  hk=no; [[ "$gr" == *google.com.hk* || "$gr" == *google.cn* ]] && hk=yes
  play=$(curl -sL --compressed -m 20 -A "$UA" -H 'accept-language: en-US;q=0.9' -H 'sec-fetch-mode: navigate' -H 'sec-fetch-dest: document' \
         https://play.google.com/ | grep -oE '<div class="yVZQTb">[^<(]+' | head -1 | sed 's/.*>//; s/ *$//')
  gem=$("${C[@]}" -L https://gemini.google.com/ | grep -oE ',2,1,200,"[A-Z]{3}"' | head -1 | grep -oE '[A-Z]{3}')
  if [ "$hk" = yes ] || [ "$yt" = CN ] || [ "$yt" = HK ] || [ "$gem" = CHN ] || [ "$gem" = HKG ] \
     || [ "$play" = "Hong Kong" ] || [ "$play" = China ]; then st=SENT
  elif [ -z "$yt" ]; then st=UNKNOWN
  elif [ "$yt" = "$COUNTRY" ]; then st=OK
  else st=OTHER; fi
  play=${play// /_}
  echo "$st ${yt:-?} $hk ${play:-?} ${gem:-?} $ytp"
}

detail(){ echo "YouTube $2｜Premium $6｜Google 跳港區 $3｜Play ${4//_/ }｜Gemini $5"; }

label(){ case "$1" in OK) echo "正常";; SENT) echo "送中";; OTHER) echo "地區偏移";; *) echo "未知";; esac; }

check(){
  local st yt hk play gem ytp last prev d
  read -r st yt hk play gem ytp < <(detect)
  d=$(detail $st $yt $hk $play $gem $ytp)
  log "check: $st yt=$yt hk=$hk play=$play gemini=$gem premium=$ytp"
  echo "$(date -u +%FT%TZ) $st $yt $hk $play $gem $ytp" >> "$ST/history"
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
  read -r st yt hk play gem ytp < <(detect)
  since=$(cat "$ST/since" 2>/dev/null)
  tg "📋 $NAME 日報：$(label $st)
$(detail $st $yt $hk $play $gem $ytp)
昨日：搜尋 ${s:-0} 次、瀏覽 ${v:-0} 次、驗證碼 ${c:-0} 次${since:+
此狀態始於 $since}$([ -f "$ST/paused" ] && echo '
⏸ 養線已暫停')"
  find "$ST" -name 'count.*' -mtime +14 -delete
  [ -f "$ST/history" ] && tail -n 3000 "$ST/history" > "$ST/h.tmp" && mv "$ST/h.tmp" "$ST/history"
}


reply(){ tg "$1"; }
# 中文按鈕菜單（Telegram 回覆鍵盤，常駐在輸入框下方）
KB='{"keyboard":[[{"text":"📊 狀態"},{"text":"🖥 機器列表"}],[{"text":"🔍 立即檢測"},{"text":"🌱 養線一次"}],[{"text":"⏸ 暫停養線"},{"text":"▶️ 恢復養線"}],[{"text":"❓ 說明"}]],"resize_keyboard":true,"is_persistent":true}'
reply_kb(){
  [ -n "$TG_TOKEN" ] && [ -n "$TG_CHAT" ] || return 0
  curl -s -m 15 "https://api.telegram.org/bot$TG_TOKEN/sendMessage" --data-urlencode "chat_id=$TG_CHAT" \
    --data-urlencode "text=$1" --data-urlencode "reply_markup=$KB" >/dev/null
}
HELP_TXT="點下方按鈕即可（按鈕對所有機器生效）：
📊 狀態　🖥 機器列表　🔍 立即檢測
🌱 養線一次　⏸ 暫停養線　▶️ 恢復養線

只管某一台：打字「暫停 機器名稱」，例如：暫停 $NAME
可用的字：狀態、檢測、養線、暫停、恢復、列表、菜單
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
    *說明*|*说明*|*幫助*|*帮助*) echo help;;
    *菜單*|*菜单*|*選單*|*选单*) echo menu;;
  esac
}
status_msg(){
  local h st yt hk play gem ytp t since f a b c
  h=$(tail -n1 "$ST/history" 2>/dev/null)
  if [ -z "$h" ]; then echo "$NAME：尚未檢測"; return; fi
  read -r t st yt hk play gem ytp <<<"$h"
  since=$(cat "$ST/since" 2>/dev/null); f="$ST/count.$(date -u +%F)"
  a=$(grep -c search "$f" 2>/dev/null); b=$(grep -c visit "$f" 2>/dev/null); c=$(grep -c captcha "$f" 2>/dev/null)
  echo "📍 $NAME：$(label $st)（目標 $COUNTRY）
$(detail $st $yt $hk $play $gem $ytp)
上次檢測 $t${since:+，此狀態始於 $since}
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
    esac
  done
}

case "$1" in
  bot)     bot;;
  nurture) nurture "$2";;
  check)   check;;
  daily)   daily;;
  detect)  detect;;
  test)    read -r st yt hk play gem ytp < <(detect)
           echo "狀態：$(label $st)"; echo "$(detail $st $yt $hk $play $gem $ytp)"
           if [ -z "$TG_TOKEN" ] || [ -z "$TG_CHAT" ]; then echo "Telegram 未設定"
           else r=$(curl -s -m 15 "https://api.telegram.org/bot$TG_TOKEN/sendMessage" --data-urlencode "chat_id=$TG_CHAT" \
                     --data-urlencode "text=✅ $NAME linekeeper 測試：$(label $st)
$(detail $st $yt $hk $play $gem $ytp)")
                [[ "$r" == *'"ok":true'* ]] && echo "已發送 Telegram 測試訊息" || echo "Telegram 發送失敗：${r:0:200}"; fi;;
  *) echo "用法：$0 nurture|check|daily|detect|test|bot";;
esac
