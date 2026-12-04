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
C=(curl -s -m 25 -A "$UA" -H "Accept-Language: $ACCEPT_LANG" -b "$JAR" -c "$JAR")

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

detect(){  # 輸出：狀態 YouTube地區 Google是否跳港區
  local yt gr hk st
  yt=$("${C[@]}" https://www.youtube.com/premium | grep -oE '"INNERTUBE_CONTEXT_GL":"[A-Z]{2}"' | head -1 | grep -oE '[A-Z]{2}"$' | tr -d '"')
  gr=$(curl -s -m 20 -A "$UA" -o /dev/null -w '%{redirect_url}' https://www.google.com/)
  hk=no; [[ "$gr" == *google.com.hk* || "$gr" == *google.cn* ]] && hk=yes
  if [ "$hk" = yes ] || [ "$yt" = CN ] || [ "$yt" = HK ]; then st=SENT
  elif [ -z "$yt" ]; then st=UNKNOWN
  elif [ "$yt" = "$COUNTRY" ]; then st=OK
  else st=OTHER; fi
  echo "$st ${yt:-?} $hk"
}

label(){ case "$1" in OK) echo "正常";; SENT) echo "送中";; OTHER) echo "地區偏移";; *) echo "未知";; esac; }

check(){
  local st yt hk last prev
  read -r st yt hk < <(detect)
  log "check: $st yt=$yt hk=$hk"
  echo "$(date -u +%FT%TZ) $st $yt $hk" >> "$ST/history"
  [ "$st" = UNKNOWN ] && return
  last=$(cat "$ST/state" 2>/dev/null || echo NONE)
  prev=$(cat "$ST/pending" 2>/dev/null)
  if [ "$st" = "$last" ]; then rm -f "$ST/pending"; return; fi
  # 連續兩次相同才算變化，避免抖動誤報（首次直接記錄）
  if [ "$last" != NONE ] && [ "$prev" != "$st" ]; then echo "$st" > "$ST/pending"; return; fi
  echo "$st" > "$ST/state"; rm -f "$ST/pending"; date -u +%FT%TZ > "$ST/since"
  if [ "$last" = NONE ]; then
    tg "ℹ️ $NAME 開始監測：目前$(label $st)（YouTube $yt，目標 $COUNTRY）"; return
  fi
  case "$st" in
    SENT)  tg "🔴 $NAME 被送中了！YouTube 地區 $yt，Google 跳港區：$hk（$(now)）";;
    OK)    tg "🟢 $NAME 已恢復正常：YouTube 地區 $yt（$(now)）";;
    OTHER) tg "🟡 $NAME 地區變成 $yt，目標是 $COUNTRY（$(now)）";;
  esac
}

daily(){
  local f s v c st yt hk since
  f="$ST/count.$(date -u -d yesterday +%F)"
  s=$(grep -c search "$f" 2>/dev/null); v=$(grep -c visit "$f" 2>/dev/null); c=$(grep -c captcha "$f" 2>/dev/null)
  read -r st yt hk < <(detect)
  since=$(cat "$ST/since" 2>/dev/null)
  tg "📋 $NAME 日報：$(label $st)，YouTube $yt，Google 跳港區 $hk
昨日：搜尋 ${s:-0} 次、瀏覽 ${v:-0} 次、驗證碼 ${c:-0} 次${since:+
此狀態始於 $since}$([ -f "$ST/paused" ] && echo '
⏸ 養線已暫停')"
  find "$ST" -name 'count.*' -mtime +14 -delete
  [ -f "$ST/history" ] && tail -n 3000 "$ST/history" > "$ST/h.tmp" && mv "$ST/h.tmp" "$ST/history"
}

case "$1" in
  nurture) nurture "$2";;
  check)   check;;
  daily)   daily;;
  detect)  detect;;
  test)    read -r st yt hk < <(detect)
           echo "狀態：$(label $st)  YouTube 地區：$yt  Google 跳港區：$hk"
           if [ -z "$TG_TOKEN" ] || [ -z "$TG_CHAT" ]; then echo "Telegram 未設定"
           else r=$(curl -s -m 15 "https://api.telegram.org/bot$TG_TOKEN/sendMessage" --data-urlencode "chat_id=$TG_CHAT" \
                     --data-urlencode "text=✅ $NAME linekeeper 測試：$(label $st)（YouTube $yt）")
                [[ "$r" == *'"ok":true'* ]] && echo "已發送 Telegram 測試訊息" || echo "Telegram 發送失敗：${r:0:200}"; fi;;
  *) echo "用法：$0 nurture|check|daily|detect|test";;
esac
