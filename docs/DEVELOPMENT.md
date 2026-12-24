# 開發筆記

給想改程式的人看。一般使用請看 [README](../README.md)。

## 檔案

| 路徑 | 內容 |
|---|---|
| `server.py` | HTTP API（:8690）、音訊 TCP（:8691）、手機管理頁（`web.py`） |
| `chat.py` | 回答（Responses API 串流、搜尋、記憶工具、標題） |
| `live.py` | Live／聽寫／錄音的音訊串流 |
| `classnotes.py` | 錄音 → 逐字稿 → 重點筆記 |
| `images.py` | 畫圖（選用，需要另外的圖片產生服務，見 `SCG_IMGGEN`） |
| `store.py` | 對話、記憶、設定、用量（`data/`） |
| `oai.py` | OpenAI HTTP |
| `prompts/` | 系統提示詞，每次請求都重讀，改完不用重啟 |
| `plugin/chatgpt.koplugin/` | KOReader 外掛：`chatgpt/ui/*`（畫面）、`chatgpt/ime.lua`、`chatgpt/zhuyin.lua`（注音）、`bin/`（藍牙與語音管線）、`fonts/`、`dict/` |
| `ime-data/build.py` | 重建注音詞庫（濾掉簡體字） |
| `deploy/sage-chatgpt.service` | systemd 單元範本 |
| `make-plugin.sh` | 打包外掛 → `chatgpt-plugin.tar` |

## 中繼的設定（環境變數）

| 變數 | 預設 | 用途 |
|---|---|---|
| `SCG_KEY` | `~/.config/things-ai/openai.key` | OpenAI API key 檔 |
| `SCG_TOKEN_FILE` | `~/.config/sage-chatgpt/token` | 閱讀器連線用的 token（沒有就自動產生） |
| `SCG_PORT` / `SCG_AUDIO_PORT` | 8690 / 8691 | HTTP 與音訊埠 |
| `SCG_BIND` | `0.0.0.0` | 監聽位址 |
| `SCG_DATA` | `data/` | 對話、記憶、用量的存放位置 |
| `SCG_FAKE` | 不設 | 設成 1 就用假的回答，不花錢 |

允許連線的網段寫在 `server.py` 的 `ALLOWED`。手機管理頁是 `http://<中繼位址>:8690/?t=<token>`；閱讀器上的 QR 已經帶好 token。

## 外掛怎麼找到中繼

`chatgpt/api.lua` 依序讀 `CHATGPT_HOSTS`（逗號分隔）、`koreader/settings/chatgpt_hosts`、外掛資料夾裡的 `hosts.txt`（git 不追蹤）。`lan` 位址先試；都不通而且有 `tailnet` 位址時，會透過 InkVT 的 `ts.sh` 把 Tailscale 叫起來再試。

## 注音輸入法

- 移植 zhuyin-native（github.com/ChiangHeHe/zhuyin-ime v1.0.9，Rust）：語言模型整句選字、按到隔壁鍵／模糊音／聲調打錯自動更正、學選過的詞。
- Kobo 版：`cargo build --release --target armv7-unknown-linux-musleabihf`（靜態、rust-lld），放進 `plugin/chatgpt.koplugin/zhuyin/bin/zhuyin-native-{armv7,aarch64}`。
- 改動：`sage <port> <學習檔>`（127.0.0.1 的一行一指令後端）、不打聲調的音節用 `*` 展開、退格一次退一個注音、從前面選字、選一次就記住（`ZHUYIN_MANUAL_BOOST` 預設 20）。
- `chatgpt/zhuyin.lua` 包住舊的 `chatgpt/ime.lua`，引擎起不來就退回舊輸入法。
- 記憶體：模型 51MB 用 mmap；私有記憶體約 12MB。閒置 15 分鐘引擎自己結束。
- 準確率（200 句口語測試句）：有打聲調 77%（舊版 42.5%），一聲不按空白 74.5%（舊版 30%）。

## 測試（不碰正式資料、不花錢）

- 假中繼：`SCG_FAKE=1 SCG_DATA=<暫存> SCG_PORT=18690 SCG_AUDIO_PORT=18691 SCG_BIND=127.0.0.1 SCG_TOKEN_FILE=<暫存> python3 server.py`。回答、搜尋、Live、聽寫、逐字稿都是假的。
- 用 KOReader 桌面模擬器跑外掛時，`CHATGPT_HOSTS=127.0.0.1` 指到假中繼，`CHATGPT_FAKE_MIC` 用錄好的音檔當麥克風。

## 坑

- 不要在 App 視窗上放名叫 `toast` 的欄位或方法：KOReader 會把它當提示泡泡，點擊會穿到底下的檔案管理員。
- LuaJIT 沒有 `//`；`bit.band` 的遮罩 ≥ 2^31 會變負數。
- 在 `bb:viewport()` 裡不要畫「x = 0 且寬度剛好等於 viewport 寬」的矩形：BlitBuffer 會塗出 viewport 外。書本頁的 viewport 因此比內文寬 1 像素。
- KOReader 會吞掉 Shift/Ctrl，按鍵碼 42/54 要改對應成 `ShiftL`/`ShiftR` 才收得到。
- 藍牙耳機麥克風走 bluealsa HFP，`bin/bt.sh` 會用 `-p hfp-ag` 重啟 bluealsa；有些機器只有 CVSD（8 kHz）。
