#!/bin/bash
# linekeeper 管理腳本
# 安裝：建議 git clone 後 checkout 一個審查過的 commit，再以 root 執行本地 lk.sh（見 README）
# 安裝後直接輸入 lk 打開選單
VERSION="0.6.0"
# 中文顯示需要 UTF-8 locale（很多 VPS 預設是 C/POSIX，會亂碼）
if locale -a 2>/dev/null | grep -qiE '^c\.utf-?8$'; then export LC_ALL=C.UTF-8 LANG=C.UTF-8
elif locale -a 2>/dev/null | grep -qiE '^en_US\.utf-?8$'; then export LC_ALL=en_US.UTF-8 LANG=en_US.UTF-8; fi
REPO="zhaolu1206/linekeeper"
BRANCH="main"
RAW="https://raw.githubusercontent.com/$REPO/$BRANCH"
ETC=/etc/linekeeper; OPT=/opt/linekeeper; ST=/var/lib/linekeeper; LOG=/var/log/linekeeper.log
CONF=$ETC/config; BIN=/usr/local/bin/lk
TIMERS="linekeeper-nurture.timer linekeeper-check.timer linekeeper-daily.timer"
BOTTIMER="linekeeper-bot.timer"

G='\033[32m'; Y='\033[33m'; R='\033[31m'; B='\033[36m'; N='\033[0m'
ok(){ echo -e "${G}[OK]${N} $*"; }
warn(){ echo -e "${Y}[!]${N} $*"; }
err(){ echo -e "${R}[X]${N} $*"; }
pause(){ read -rp "按 Enter 返回選單..." _; }
installed(){ [ -f "$CONF" ] && [ -x "$OPT/linekeeper.sh" ]; }

[ "$(id -u)" = 0 ] || { err "請用 root 執行"; exit 1; }

deps(){
  local miss=()
  for c in curl shuf systemctl jq; do command -v $c >/dev/null || miss+=($c); done
  [ ${#miss[@]} -eq 0 ] && return
  if command -v apt-get >/dev/null; then apt-get update -qq || warn "apt-get update 有錯誤（多半是某個第三方源），仍嘗試安裝"; apt-get install -y -qq curl coreutils jq
  elif command -v dnf >/dev/null; then dnf install -y -q curl coreutils jq
  elif command -v yum >/dev/null; then yum install -y -q epel-release >/dev/null 2>&1; yum install -y -q curl coreutils jq
  else err "缺少：${miss[*]}，請手動安裝"; exit 1; fi
  command -v systemctl >/dev/null || { err "需要 systemd"; exit 1; }
  command -v jq >/dev/null || warn "jq 安裝失敗：Telegram 指令無法使用，請手動 apt-get install -y jq"
}

fetch(){ curl -fsSL -m 30 "$RAW/$1" -o "$2" || { err "下載失敗：$1"; return 1; }; }

load(){ [ -f "$CONF" ] && . "$CONF"; }

save_conf(){
  umask 077
  cat > "$CONF" <<EOF
# linekeeper 設定（由 lk 生成，含 Telegram token，勿外傳）
NAME="$NAME"
REGION="$REGION"
COUNTRY="$COUNTRY"
CITY="$CITY"
HL="$HL"
GL="$GL"
ACCEPT_LANG="$ACCEPT_LANG"
TG_TOKEN="$TG_TOKEN"
TG_CHAT="$TG_CHAT"
NOTIFY_TZ="${NOTIFY_TZ:-Asia/Taipei}"
TG_CMD="${TG_CMD:-off}"
TZ_NAME="$TZ_NAME"
NIGHT_PAUSE="${NIGHT_PAUSE:-on}"
WARP_PROXY="$WARP_PROXY"
EXPECT_IP="$EXPECT_IP"
EOF
  chmod 600 "$CONF"; umask 022
}

mask(){ local t="$1"; [ -z "$t" ] && echo "(未設定)" || echo "${t:0:6}…${t: -4}"; }

choose_region(){
  local tmp=$(mktemp) i=1 line sel
  fetch regions/index.txt "$tmp" || return 1
  echo; echo "選擇要養成的地區（應與機房實際位置一致）："
  mapfile -t RL < "$tmp"; rm -f "$tmp"
  for line in "${RL[@]}"; do echo "  $i) ${line#*|}"; i=$((i+1)); done
  echo "  0) 自訂（自己填國家代碼，之後自己編輯關鍵詞與網站）"
  read -rp "請選擇 [1]: " sel; sel=${sel:-1}
  if [ "$sel" = 0 ]; then
    REGION=custom
    read -rp "國家代碼（兩位大寫，如 US）: " COUNTRY
    read -rp "城市名稱: " CITY
    read -rp "Google 語言 hl [en]: " HL; HL=${HL:-en}
    GL=$(echo "$COUNTRY" | tr A-Z a-z)
    read -rp "Accept-Language [en-US,en;q=0.9]: " ACCEPT_LANG; ACCEPT_LANG=${ACCEPT_LANG:-en-US,en;q=0.9}
    read -rp "機房時區（如 America/Los_Angeles，用於養線作息）: " TZ_NAME
    [ -s $ETC/keywords.txt ] || echo "weather today" > $ETC/keywords.txt
    [ -s $ETC/sites.txt ] || echo "https://www.wikipedia.org/" > $ETC/sites.txt
    return 0
  fi
  [[ "$sel" =~ ^[0-9]+$ ]] && [ "$sel" -ge 1 ] && [ "$sel" -le ${#RL[@]} ] || { err "選擇無效"; return 1; }
  REGION=${RL[$((sel-1))]%%|*}
  local rc=$(mktemp)
  fetch "regions/$REGION/region.conf" "$rc" && . "$rc"; rm -f "$rc"
  fetch "regions/$REGION/keywords.txt" $ETC/keywords.txt
  fetch "regions/$REGION/sites.txt" $ETC/sites.txt
  ok "地區：$COUNTRY $CITY"
}

set_tg(){
  echo; echo "Telegram 通知（只推送，不接收指令）"
  echo "  1. 在 Telegram 找 @BotFather 建 bot，拿到 token"
  echo "  2. 給你的 bot 發一句 /start"
  echo "  3. 找 @userinfobot 拿到你的 Chat ID"
  local t c
  read -rsp "Bot Token（輸入不顯示，直接 Enter 保留原值）: " t; echo
  [ -n "$t" ] && TG_TOKEN="$t"
  read -rp "Chat ID [${TG_CHAT:-無}]: " c; [ -n "$c" ] && TG_CHAT="$c"
}

write_units(){
  mk(){ # 名稱 子命令 OnCalendar 隨機延遲
cat > /etc/systemd/system/linekeeper-$1.service <<EOF
[Unit]
Description=linekeeper $1
After=network-online.target
Wants=network-online.target
[Service]
Type=oneshot
Nice=10
ExecStart=$OPT/linekeeper.sh $2
EOF
cat > /etc/systemd/system/linekeeper-$1.timer <<EOF
[Unit]
Description=linekeeper $1 timer
[Timer]
OnCalendar=$3
RandomizedDelaySec=$4
Persistent=true
[Install]
WantedBy=timers.target
EOF
  }
  mk nurture nurture '*:0/40' 30min          # 約每 40 分鐘一次（隨機），每次 1–3 個動作
  mk check   check   'hourly' 10min          # 每小時檢測
  mk daily   daily   '*-*-* 01:00:00 UTC' 5min   # 每天台北 09:00 日報
  cat > /etc/systemd/system/linekeeper-bot.service <<EOF
[Unit]
Description=linekeeper telegram commands
After=network-online.target
[Service]
Type=oneshot
ExecStart=$OPT/linekeeper.sh bot
EOF
  cat > /etc/systemd/system/linekeeper-bot.timer <<EOF
[Unit]
Description=linekeeper telegram commands timer
[Timer]
OnBootSec=1min
OnUnitActiveSec=30s
AccuracySec=5s
[Install]
WantedBy=timers.target
EOF
  cat > /etc/logrotate.d/linekeeper <<EOF
$LOG {
  weekly
  rotate 4
  compress
  missingok
  notifempty
}
EOF
  systemctl daemon-reload
  systemctl enable --now $TIMERS >/dev/null 2>&1
  apply_bot
}

apply_bot(){
  load
  if [ "$TG_CMD" = on ]; then
    systemctl enable --now $BOTTIMER >/dev/null 2>&1
    curl -s -m 15 "https://api.telegram.org/bot$TG_TOKEN/setMyCommands" -H 'Content-Type: application/json' -d '{"commands":[
{"command":"menu","description":"顯示中文按鈕菜單"},
{"command":"status","description":"查看狀態（可加機器名稱）"},
{"command":"list","description":"列出所有機器"},
{"command":"check","description":"立即檢測：/check 名稱 或 all"},
{"command":"nurture","description":"立即養線：/nurture 名稱 或 all"},
{"command":"pause","description":"暫停自動養線：/pause 名稱 或 all"},
{"command":"resume","description":"恢復自動養線：/resume 名稱 或 all"},
{"command":"geo","description":"定位庫對比：/geo 名稱 或 all"},
{"command":"report","description":"Google 更正表單內容：/report 名稱"},
{"command":"help","description":"指令說明"}]}' >/dev/null
  else
    systemctl disable --now $BOTTIMER >/dev/null 2>&1
  fi
}

ask_cmd(){
  echo; echo "Telegram 指令：在 bot 裡用 /status、/pause 等指令管理這台機器"
  echo "（只接受你的 Chat ID，只能執行固定指令，不能執行任意命令；同一個 bot 可以給多台機器共用）"
  read -rp "啟用？[Y/n]: " a; [[ "$a" =~ ^[Nn]$ ]] && TG_CMD=off || TG_CMD=on
}

get_core(){
  mkdir -p $OPT $ETC $ST
  fetch linekeeper.sh $OPT/linekeeper.sh.new && mv $OPT/linekeeper.sh.new $OPT/linekeeper.sh && chmod 700 $OPT/linekeeper.sh
  fetch lk.sh $BIN.new && mv $BIN.new $BIN && chmod 700 $BIN
}

do_install(){
  deps
  if installed; then
    read -rp "已安裝，要重新安裝嗎？設定會保留 [y/N]: " a; [[ "$a" =~ ^[Yy]$ ]] || return
  fi
  load
  get_core || return
  local def=${NAME:-$(hostname)}
  read -rp "機器名稱（通知裡顯示）[$def]: " NAME; NAME=${NAME:-$def}
  if [ -z "$COUNTRY" ] || { read -rp "重新選擇地區？[y/N]: " a; [[ "$a" =~ ^[Yy]$ ]]; }; then choose_region || return; fi
  [ -z "$TG_TOKEN" ] && set_tg
  [ -z "$TG_CMD" ] && ask_cmd
  save_conf
  write_units
  ok "安裝完成，以後輸入 lk 打開管理選單"
  echo; $OPT/linekeeper.sh test; $OPT/linekeeper.sh check
}

do_status(){
  load
  echo -e "\n${B}== linekeeper v$VERSION 狀態 ==${N}"
  echo "機器：$NAME   目標：$COUNTRY $CITY（$REGION）"
  echo "Telegram：token $(mask "$TG_TOKEN")  chat $TG_CHAT"
  local st=$(cat $ST/state 2>/dev/null || echo 尚未檢測) since=$(cat $ST/since 2>/dev/null)
  echo "上次判定（直連 IP $(cat $ST/ip 2>/dev/null)）：$st${since:+（始於 $since）}"
  $OPT/linekeeper.sh stats 2>/dev/null
  [ -n "$WARP_PROXY" ] && echo "用戶路徑（WARP）：$(cat $ST/warp_state 2>/dev/null || echo 尚未檢測)，代理 $WARP_PROXY"
  [ -f $ST/paused ] && warn "養線已暫停（檢測與通知照常）"
  if [ -f $ST/backoff ]; then
    local left=$(( 21600 - ($(date +%s) - $(cat $ST/backoff)) ))
    [ $left -gt 0 ] && warn "Google 要求驗證，退避中，還剩 $((left/60)) 分鐘"
  fi
  local f=$ST/count.$(date -u +%F)
  local a b c; a=$(grep -c search $f 2>/dev/null); b=$(grep -c visit $f 2>/dev/null); c=$(grep -c captcha $f 2>/dev/null)
  echo "今天(UTC)：搜尋 ${a:-0}、瀏覽 ${b:-0}、驗證碼 ${c:-0}"
  echo "Telegram 指令：${TG_CMD:-off}"; echo; systemctl list-timers $TIMERS $BOTTIMER --no-pager 2>/dev/null | head -6
  echo; echo "最近日誌："; tail -n 6 $LOG 2>/dev/null
}

do_config(){
  load
  while true; do
    echo -e "\n${B}== 修改設定 ==${N}"
    echo "  1) 機器名稱        [$NAME]"
    echo "  2) 養成地區        [$COUNTRY $CITY]（會覆蓋關鍵詞與網站）"
    echo "  3) Telegram        [token $(mask "$TG_TOKEN")，chat $TG_CHAT]"
    echo "  4) 通知時區        [${NOTIFY_TZ:-Asia/Taipei}]"
    echo "  5) 編輯搜尋關鍵詞  ($(wc -l < $ETC/keywords.txt 2>/dev/null || echo 0) 條)"
    echo "  6) 編輯瀏覽網站    ($(wc -l < $ETC/sites.txt 2>/dev/null || echo 0) 個)"
    echo "  7) Telegram 指令   [${TG_CMD:-off}]"
    echo "  8) WARP 代理（檢測用戶經 warp 的 Google 判定）[${WARP_PROXY:-未設定}]"
    echo "  9) 深夜暫停養線    [${NIGHT_PAUSE:-on}]（機房當地 01–07 點）"
    echo "  0) 返回"
    read -rp "請選擇: " c
    case $c in
      1) read -rp "新名稱: " v; [ -n "$v" ] && NAME="$v" && save_conf && ok 已保存;;
      2) choose_region && save_conf && rm -f $ST/state $ST/pending && ok "已保存，下次檢測重新判定";;
      3) set_tg; save_conf; $OPT/linekeeper.sh test;;
      4) read -rp "時區（如 Asia/Taipei）: " v; [ -n "$v" ] && NOTIFY_TZ="$v" && save_conf && ok 已保存;;
      5) ${EDITOR:-$(command -v nano || echo vi)} $ETC/keywords.txt;;
      6) ${EDITOR:-$(command -v nano || echo vi)} $ETC/sites.txt;;
      7) ask_cmd; save_conf; apply_bot; ok "Telegram 指令：$TG_CMD";;
      8) echo "填本機 WARP 的本地代理，例如 socks5h://127.0.0.1:40000（warp-svc 代理模式）或 socks5h://127.0.0.1:40001（wireproxy）；留空 = 關閉"
         read -rp "WARP_PROXY: " v; WARP_PROXY="$v"; save_conf
         [ -n "$v" ] && { curl -s -m 12 -x "$v" https://www.cloudflare.com/cdn-cgi/trace | grep -E '^(ip|loc|warp)=' || warn "代理不通，請確認地址"; }; ok 已保存;;
      9) [ "${NIGHT_PAUSE:-on}" = on ] && NIGHT_PAUSE=off || NIGHT_PAUSE=on; save_conf; ok "深夜暫停：$NIGHT_PAUSE";;
      0) return;;
    esac
  done
}

do_pause(){
  if [ -f $ST/paused ]; then rm -f $ST/paused; ok "已恢復養線"
  else touch $ST/paused; ok "已暫停養線（檢測與 Telegram 通知照常）"; fi
}

do_update(){
  local cur=$VERSION new
  new=$(curl -fsSL -m 20 "$RAW/lk.sh" | grep -m1 '^VERSION=' | cut -d'"' -f2)
  [ -z "$new" ] && { err "讀不到遠端版本"; return; }
  echo "目前 v$cur，遠端 v$new"
  read -rp "更新程式？設定、關鍵詞、網站都會保留 [Y/n]: " a; [[ "$a" =~ ^[Nn]$ ]] && return
  load; get_core && deps && write_units && { [ "$TG_CMD" = on ] && apply_bot; ok "已更新到 v$new，請重新輸入 lk"; }
  [ "$TG_CMD" != on ] && warn "新功能：Telegram 指令，在 lk → 3 → 7 啟用"
  [ -z "$WARP_PROXY" ] && warn "v0.6 新功能：同時檢測用戶經 WARP 的 Google 判定，在 lk → 3 → 8 填本機 WARP 代理"; exit 0
}

do_uninstall(){
  read -rp "確定完全卸載 linekeeper？設定和記錄都會刪除 [y/N]: " a; [[ "$a" =~ ^[Yy]$ ]] || return
  systemctl disable --now $TIMERS $BOTTIMER >/dev/null 2>&1
  rm -f /etc/systemd/system/linekeeper-* /etc/logrotate.d/linekeeper
  systemctl daemon-reload
  rm -rf $OPT $ETC $ST $LOG ${LOG}.*
  rm -f $BIN
  ok "linekeeper 已完全移除，沒有留下任何檔案"; exit 0
}

menu(){
  while true; do
    clear 2>/dev/null
    echo -e "${B}linekeeper 養線管理 v$VERSION${N}  ($REPO)"
    if installed; then load; echo -e "機器：$NAME  目標：$COUNTRY $CITY  判定：$(cat $ST/state 2>/dev/null || echo 未檢測)"
    else echo -e "${Y}尚未安裝${N}"; fi
    echo "-------------------------------------"
    echo "  1) 安裝 / 重新安裝"
    echo "  2) 查看狀態"
    echo "  3) 修改設定（名稱、地區、Telegram、關鍵詞）"
    echo "  4) 立即檢測一次（有變化會推送）"
    echo "  5) 立即養線一次"
    echo "  6) 發送 Telegram 測試"
    echo "  7) 立即發送日報"
    echo "  8) 查看日誌"
    echo "  9) 暫停 / 恢復養線"
    echo " 10) 更新程式"
    echo " 11) 卸載"
    echo " 12) 定位對比 + Google 更正表單內容"
    echo " 13) 養線信號一致性檢查"
    echo "  0) 退出"
    echo "-------------------------------------"
    read -rp "請選擇: " c
    if [ "$c" != 1 ] && [ "$c" != 0 ] && ! installed; then warn "請先安裝"; pause; continue; fi
    case $c in
      1) do_install; pause;;
      2) do_status; pause;;
      3) do_config;;
      4) $OPT/linekeeper.sh check; tail -n 1 $LOG; pause;;
      5) echo "養線中（1–3 個動作，可能要一兩分鐘）..."; $OPT/linekeeper.sh nurture force; tail -n 4 $LOG; pause;;
      6) $OPT/linekeeper.sh test; pause;;
      7) $OPT/linekeeper.sh daily; ok 已發送; pause;;
      8) tail -n 40 $LOG 2>/dev/null; pause;;
      9) do_pause; pause;;
      10) do_update; pause;;
      11) do_uninstall; pause;;
      12) $OPT/linekeeper.sh geo; echo; $OPT/linekeeper.sh report; pause;;
      13) $OPT/linekeeper.sh signals; pause;;
      0) exit 0;;
    esac
  done
}

case "$1" in
  install) do_install;;
  status) do_status;;
  update) do_update;;
  uninstall) do_uninstall;;
  geo|report|signals|stats|egress) installed && $OPT/linekeeper.sh "$@";;
  *) menu;;
esac
