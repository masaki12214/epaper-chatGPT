# ChatGPT for Kobo Sage

ChatGPT 在 Kobo Sage 的 KOReader 裡：介面照 ChatGPT App 做，後端是這台 Pi 5 上的中繼，用 `~/.config/things-ai/openai.key` 打 OpenAI。

## 功能

- **聊天**：GPT-6.2 Sol（預設）、Sol 思考（effort high）、GPT-6 Luna（最便宜）。串流回答，Markdown 完整顯示（表格、程式碼、引用、上下標）。
- **系統提示詞**：`prompts/chat.md`，2026-12-17 重寫成自己的中文版（使用者嫌原本抄來的官方提示詞講話怪：每段附連結、一直搜尋、粗體滿版、挑語病、結尾派作業）。重點：先答、長度跟著問題、接受注音錯字不糾正、不說教、閒聊／課業／建議不搜尋、連結只放最後。改之前先用真實對話跑新舊對照（20 則，舊版搜尋 10 次／連結 21 個 → 新版 4 次／5 個）。舊版備份 `prompts/chat.md.bak-20261217`；`prompts/src/` 仍保留網路上公開的 ChatGPT 官方提示詞（asgeirtj/system_prompts_leaks）作參考。chat.md 每次請求都重讀，改完不用重啟。
- **搜尋**：OpenAI 內建的 `web_search`。回答上方顯示「已搜尋…」，下方是來源標籤；點來源會出現 QR，用手機打開。
- **記憶**：
  - 聊天中說「記住…」，或模型自己判斷該記的事。
  - 設定 → 記憶，可以看、改、刪。
  - 可從 Gemini 匯入（手機頁或在 Kobo 上貼上）。
  - 個人化：自訂指示、回答風格。
- **對話**：側欄可切換、搜尋、改名、釘選、刪除，依日期分組。
- **輸入**：
  - 內建注音（大千排列，McBopomofo 詞庫，有聯想詞和個人學習）與英文鍵盤。
  - 接上實體鍵盤（藍牙或 USB）時，螢幕鍵盤自動隱藏。實體鍵盤的操作：
    - 單按 Shift 或 Tab 切換中／英。
    - 組字時按 ↓ 叫出 1–9 號候選字，按數字選字，再按 ↓／→ 翻頁，Esc 取消。
    - Enter 送出，Shift+Enter 換行。
- **語音（藍牙耳機的麥克風）**：
  - ChatGPT Live：gpt-live-1.1，有字幕，需要查資料或想事情時交給 Luna／搜尋。
  - 聽寫：用 gpt-transcribe 轉成文字，填進輸入框。
  - 朗讀回答：TTS。
- **課堂錄音 → 重點筆記**：
  - 用耳機麥克風錄，或在手機頁上傳 DJI Mic 3 的檔案（WAV/MP3/M4A 都可以；大檔會壓縮、切段）。
  - Pi 轉成逐字稿，再用 Sol 整理成重點、考點、作業；筆記下方可展開原始逐字稿，也能接著追問。
  - 中繼重啟不會弄丟：整理到一半的筆記會重新整理；錄到一半被打斷的藍牙錄音（`recordings/<id>.<rate>.s16`）會把錄到的部分做成筆記。做完或失敗後，原始錄音和分段 MP3 都會刪掉。
- **書本模式**：
  - 整段對話排成課本頁面：明體、首行縮排、頁首書名（預設「國文　第五冊」）、KOReader 樣式的頁尾頁碼。
  - 可以隱藏自己的問題。
  - 點頁尾的頁碼列，會打開「筆記」框發問；接實體鍵盤時直接打字，字出現在頁尾。
  - 雙指輕點或點左上角離開。
- **用量**：每天、每月的花費，以及每日上限（預設 US$2，到了暫停 Live）。

## 檔案

| 路徑 | 內容 |
|---|---|
| `server.py` | HTTP API（:8690）、音訊 TCP（:8691）、手機管理頁（`web.py`） |
| `chat.py` | 回答（Responses API 串流、搜尋、記憶工具、標題） |
| `live.py` | Live／聽寫／錄音的音訊串流 |
| `classnotes.py` | 錄音 → 逐字稿 → 重點筆記 |
| `store.py` | 對話、記憶、設定、用量（`data/`） |
| `oai.py` | OpenAI HTTP |
| `plugin/chatgpt.koplugin/` | KOReader 外掛：`chatgpt/ui/*`（畫面）、`chatgpt/ime.lua`（注音）、`bin/`（藍牙與語音管線）、`fonts/`（Noto Sans/Serif TC，OFL）、`dict/`（注音詞庫，MIT） |
| `ime-data/build.py` | 重建注音詞庫（濾掉簡體字） |
| `deploy/sage-chatgpt.service` | systemd 單元 |
| `make-plugin.sh` | 打包外掛 → `chatgpt-plugin.tar` |

## 執行與部署（Pi 5）

- 服務：`sage-chatgpt.service`（masaki 身分）。
  - 監聽 0.0.0.0 的 8690（HTTP）和 8691（音訊）。
  - 只接受 127/8、區網 192.168.100.0/24 和 tailnet 的連線，而且每個請求都要帶 token。
  - 路由器沒有轉發這兩個埠。
- Token：`~/.config/sage-chatgpt/token`。安裝腳本會把它複製到 Sage 的 `koreader/settings/chatgpt_token`。
- 手機管理頁：`http://192.168.1.20:8690/?t=<token>`。`#gem` 開 Gemini 匯入，`#rec` 開錄音上傳；Kobo 上的 QR 已經帶好 token。
- 改完中繼：`sudo systemctl restart sage-chatgpt`。

## 畫圖（1.1.0，2026-12-17）

- 中繼的 `images.py`：模型的 `image_gen` 工具 → imggen（127.0.0.1:8590，source `sage`，不推播到手機）→ `/api/img?id=&w=` 給灰階 JPEG。外掛送 `images: true` 才開。
- 費用和每日上限跟 Maskir 共用 imggen 的（每天 US$1／30 張）。

## 注音輸入法（1.1.0，2026-12-17）

- 移植 zhuyin-native（github.com/ChiangHeHe/zhuyin-ime v1.0.9，Rust）：語言模型整句選字、按到隔壁鍵／模糊音／聲調打錯自動更正、學選過的詞。
- 原始碼 `~/zhuyin-port/src`（分支 `sage`）。資料從官方安裝檔解出來，放在 `~/zhuyin-port/data`。
  - Kobo 版：`cargo build --release --target armv7-unknown-linux-musleabihf`（靜態、rust-lld）。
  - 放進外掛：`plugin/chatgpt.koplugin/zhuyin/bin/zhuyin-native-{armv7,aarch64}`。
- Sage 版改了這些：
  - `sage <port> <學習檔>`：127.0.0.1:8697 的一行一指令後端。
  - 不打聲調的音節：尾巴 `*`，查詞時展開成每個聲調，學習前換成真的聲調。
  - 退格一次退一個注音。
  - 從前面選字。
  - 選一次就記住（`ZHUYIN_MANUAL_BOOST` 預設 20，Windows 版是 8）。
- 外掛：`chatgpt/zhuyin.lua` 包住舊的 `chatgpt/ime.lua`。引擎起不來或出錯就退回舊輸入法，聯想也用舊的。
- 記憶體：模型 51MB 用 mmap，是乾淨的檔案頁；私有記憶體約 12MB。閒置 15 分鐘引擎就自己結束。
- 準確率：200 句口語測試句（照正確注音打）。
  - 有打聲調：新的 77%，舊的 42.5%。
  - 一聲不按空白：新的 74.5%，舊的 30%。

## 安裝到 Sage

1. Pi 5：`./make-plugin.sh`。第一次安裝前，也要讓 InkVT 的更新包裡有 `chatgpt-install.sh`（`~/kobo-inkvt/make-update.sh`，已做）。
2. Sage：打開 InkVT，依序執行：
   1. `sh update.sh`（取得安裝腳本）
   2. `sh chatgpt-install.sh`
   3. `exit`
3. 打開 KOReader → 工具 → ChatGPT。也可以把 `chatgpt_open`／`chatgpt_book` 設成手勢。

## 測試（不碰正式資料、不花錢）

- 假中繼：`SCG_FAKE=1 SCG_DATA=<暫存> SCG_PORT=18690 SCG_AUDIO_PORT=18691 SCG_BIND=127.0.0.1 SCG_TOKEN_FILE=<暫存> python3 server.py`。回答、搜尋、Live、聽寫、逐字稿都是假的。
- 模擬器在 Pi 5 的 `~/kobo-emu`（Pi 4 那份是 `~/kobo-chatgpt-test`）：
  - `drive.sh start|shot|tap|hold|swipe|type|key|stop|log`，用 xdotool 真點擊、ffmpeg 截圖。
  - `CHATGPT_FAKE_MIC` 用錄好的音檔當麥克風。
- 測模型的小腳本一律用 `SCG_DATA=<暫存>`。

## 驗證狀態（2026-12-14）

- **模擬器真點擊驗過**：
  - 所有畫面。
  - 注音（螢幕鍵盤、實體鍵盤選字）。
  - 串流、搜尋與來源。
  - Live、聽寫、課堂錄音 → 筆記（假麥克風）。
  - 書本模式、設定各頁、側欄與對話選單。
- **真 API 驗過**：串流、搜尋、記憶、Live、聽寫、錄音筆記、標題。
- **還沒在 Sage 實機驗過**：
  - 藍牙耳機麥克風：bluealsa HFP，`bin/bt.sh` 會用 `-p hfp-ag` 重啟 bluealsa。
  - DJI Mic 3 藍牙直連。
  - 藍牙鍵盤在 KOReader 裡的偵測。
  - 實機的刷新手感。

## 坑

- 不要在 App 視窗上放名叫 `toast` 的欄位或方法：KOReader 會把它當提示泡泡，點擊會穿到底下的檔案管理員。
- LuaJIT 沒有 `//`；`bit.band` 的遮罩 ≥ 2^31 會變負數。
- 在 `bb:viewport()` 裡不要畫「x = 0 且寬度剛好等於 viewport 寬」的矩形：BlitBuffer 會當成整排連續記憶體去填，塗出 viewport 外（書本模式曾出現橫跨整頁的灰線）。書本頁的 viewport 因此比內文寬 1 像素。
- KOReader 會吞掉 Shift/Ctrl，所以按鍵碼 42/54 要改對應成 `ShiftL`/`ShiftR` 才收得到。
- gpt-6.2-sol 不接受 reasoning effort `none`／`minimal`。gpt-6.1-luna、gpt-6.2-luna 都不存在，最新的 Luna 是 gpt-6-luna。

## Status 12/15 (paused until next week)

- Relay running; the plugin on the Sage works. The newest `chatgpt-plugin.tar` (12/15 01:56) is **not installed yet**:
  outside, install it from inside InkVT (`sh chatgpt-install.sh`), since Tailscale only runs while InkVT is open.
- Device facts from `data/diag/`: bluealsa v3.1.0, HFP codec CVSD only (8 kHz, no mSBC); keyboard = hereu (HID over
  hidp); earbuds = MOONDROP Pudding.
- To verify on the device: earbuds stay connected at voice start, keyboard typing when already connected, read-aloud
  connects the earbuds, dictation speed, Tailscale bring-up outside, DJI Mic 3 Bluetooth recording.
- Open decision: Live in call mode cannot beat phone quality on this Sage; the alternative is an A2DP half-duplex
  ("輪流講") mode.
