# linekeeper

一個輕量的 VPS IP「養線」與送中監測工具：低頻率模擬機房所在地的正常瀏覽，每小時檢測 Google / YouTube 把這台機器的 IP 判定在哪裡。被送中、恢復正常時，通過你自己的 Telegram bot 推送通知，每天還會發一份日報。

- 純 bash + curl + systemd，不依賴 Python，沒有常駐進程
- Telegram 推送通知；可選擇開啟 bot 指令（/status、/check、/pause、/resume、/nurture、/list），只接受你自己的 Chat ID，只能執行固定指令，沒有遠程執行 shell 的功能
- 沒有中心服務器，也不回傳數據；每個人的 bot token 只保存在自己伺服器的 `/etc/linekeeper/config`（權限 600）
- 碰到 Google 驗證碼自動退避 6 小時；狀態要連續兩次相同才通知，避免誤報
- 選單式管理，一鍵卸載不留任何檔案

## 安裝

建議先審查再安裝：

```bash
git clone https://github.com/zhaolu1206/linekeeper.git && cd linekeeper
git checkout <你審查過的 commit>
sudo bash lk.sh
```

也可以一鍵安裝（直接執行 main 分支，無法事先審查）：

```bash
bash <(curl -fsSL https://raw.githubusercontent.com/zhaolu1206/linekeeper/main/lk.sh)
```

在選單中選 `1` 安裝，按提示填寫機器名稱、要養成的地區（應與機房實際位置一致）以及 Telegram 資料。安裝後輸入 `lk` 就能打開管理選單。

### Telegram 準備
1. 在 Telegram 找 @BotFather，`/newbot` 建立 bot，取得 token
2. 給自己的 bot 發送 `/start`
3. 找 @userinfobot 取得自己的 Chat ID

## 管理選單

| 選項 | 功能 |
|---|---|
| 1 | 安裝 / 重新安裝（保留設定） |
| 2 | 狀態：當前判定、今天的次數、定時器、最近日誌 |
| 3 | 修改設定：名稱、地區、Telegram、通知時區、關鍵詞、網站 |
| 4 | 立即檢測 |
| 5 | 立即養線一次 |
| 6 | Telegram 測試 |
| 7 | 立即發送日報 |
| 8 | 查看日誌 |
| 9 | 暫停 / 恢復養線（檢測與通知照常） |
| 10 | 從 GitHub 更新（保留設定） |
| 11 | 完全卸載 |

也可以直接執行：`lk status`、`lk update`、`lk uninstall`。

## Telegram 指令（可選）

在 `lk → 3 → 7` 開啟。開啟後在 bot 發「菜單」或 `/menu`，輸入框下方會出現中文按鈕（📊 狀態、🔍 立即檢測、🌱 養線一次、⏸ 暫停養線、▶️ 恢復養線、🖥 機器列表），按鈕對所有機器生效；只管一台就打字「暫停 名稱」。也可用下面的 / 指令。每 30 秒去 Telegram 拉一次新訊息，不開任何端口。同一個 bot 可以給多台機器共用：

| 指令 | 作用 |
|---|---|
| `/list` | 每台機器各回覆一次 |
| `/status` 或 `/status 名稱` | 查看全部或某台的狀態 |
| `/check 名稱` | 立即檢測 |
| `/nurture 名稱` | 立即養線一次 |
| `/pause 名稱`、`/resume 名稱` | 暫停或恢復自動養線（檢測與通知照常） |

「名稱」填安裝時設定的機器名稱，填 `all` 就是全部機器。超過 10 分鐘的舊訊息會被忽略。

## 運作方式

| 定時器 | 頻率 | 做什麼 |
|---|---|---|
| linekeeper-nurture | 約每 40 分鐘（隨機），約 1/4 機率跳過 | 1–3 個動作：用當地關鍵詞搜尋 Google，或瀏覽當地網站 |
| linekeeper-check | 每小時 | YouTube 地區與 Premium 是否可用、google.com 是否跳到 .hk/.cn、Google Play 地區、Gemini 地區 |
| linekeeper-daily | 每天 01:00 UTC | 推送日報 |

判定結果：`正常`（YouTube 地區等於目標國家）、`送中`（任一項顯示 CN/HK，或 Google 跳到港區）、`地區偏移`（其他國家）、`未知`（讀不到，不通知）。

## v0.6：直連 IP 與用戶路徑分開看

很多機器的節點已經讓 Google 走 WARP（伺服器上的 warp-svc 代理或 wireproxy），這時有兩個判定要分開看：

| 判定 | 誰受影響 | linekeeper 怎麼測 |
|---|---|---|
| 直連 IP | 不走 warp 的流量；也是養線和更正的對象 | 先用 Cloudflare trace 確認出站 `warp=off`，才檢測、才養線；出站被全局 WARP 接管時暫停並推送一次 |
| 用戶路徑（WARP） | 走 warp 分流的機場用戶 | 在 `lk → 3 → 8` 填本機 WARP 代理（如 `socks5h://127.0.0.1:40000`），每次檢測同時經代理測一遍，另存狀態、另發通知 |

新增指令（選單 12、13，或 `lk geo` 等）：

- `lk geo`：ipinfo、MaxMind GeoLite、DB-IP、ip-api、ipwho.is、iplocation.net 對比，標出哪個庫說 CN/HK
- `lk report`：用最近一次送中檢測當證據，生成 Google「Report IP problems」表單可直接貼上的英文內容（只生成，不提交）
- `lk signals`：檢查養線信號與機房一致（直連、gl、語言、作息時區）
- `lk stats`：近 30 天送中天數、本次持續天數；出口 IP 變了會推送並重新計算
- 養線作息：機房當地 01:00–06:59 不養線（`lk → 3 → 9` 可關）
- Telegram：🌐 定位對比、📝 申訴內容 按鈕，或 `/geo`、`/report`

## 內建地區

美國 洛杉磯 / 聖何塞 / 西雅圖、日本 東京、韓國 首爾、新加坡、台灣 台北。也可選「自訂」後自己編輯關鍵詞與網站。歡迎在 `regions/` 下新增地區並登記到 `regions/index.txt`。

## 檔案位置

`/opt/linekeeper/`（程式）、`/etc/linekeeper/`（設定、關鍵詞、網站）、`/var/lib/linekeeper/`（狀態）、`/var/log/linekeeper.log`（日誌）、`/usr/local/bin/lk`（管理腳本）。卸載會全部刪除。

## 注意

- 養線流量直接走伺服器出口，請確認機器上沒有全局代理或 WARP 全局隧道接管出站，否則養的不是這個 IP。
- 養線只是讓 IP 慢慢趨向當地的正常使用特徵，不保證一定能糾正定位，通常需要數天到數週。養線不帶設備 GPS、不登入帳號，訊號很弱；只要還有大陸用戶開著定位直連這個 IP，養線蓋不過去。先讓用戶的 Google 流量走 warp，再配合 `lk report` 向 Google 申請更正。
- 自建出站應急方案（例如 WARP 分流）可以和本工具同時使用。

## 免責聲明

本項目僅供個人 VPS 維護與網絡原理學習使用。請遵守當地法律及相關服務條款，不得用於高頻請求或任何違法用途。使用者需自行承擔使用風險。
