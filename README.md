# ChatGPT for Kobo（epaper-chatGPT）

在電子紙閱讀器上用 ChatGPT。這是一個 [KOReader](https://github.com/koreader/koreader) 外掛，在 Kobo Sage 上開發，介面照 ChatGPT App 的樣子做。

它分成兩部分：

- **外掛**：裝在閱讀器的 KOReader 裡，負責畫面、注音輸入、藍牙耳機。
- **中繼**：一個小 Python 程式，跑在家裡的電腦或樹莓派上，用你自己的 OpenAI API key 幫閱讀器去問 OpenAI。閱讀器上不放 API key。

## 截圖

> 截圖準備中。之後會放在 `docs/screenshots/`：聊天畫面、注音鍵盤、書本模式、設定頁。

## 能做什麼

- **聊天**：串流回答，Markdown 完整顯示（表格、程式碼、引用）。可以選不同模型。
- **搜尋**：需要時上網查，回答下方有來源，點來源會出現 QR code，用手機打開。
- **記憶**：說「記住…」就會記下來，在設定裡可以看、改、刪。
- **對話管理**：側欄可以切換、搜尋、改名、釘選、刪除對話。
- **注音輸入**：內建注音鍵盤（大千排列，有選字、聯想和學習）和英文鍵盤。接上藍牙或 USB 實體鍵盤時，螢幕鍵盤會自動收起。
- **語音**（需要藍牙耳機麥克風）：即時語音對話、聽寫成文字、朗讀回答。
- **錄音變筆記**：錄一段課或會議，整理成重點、考點和待辦，下面可以展開原始逐字稿。
- **書本模式**：把整段對話排成像課本的頁面閱讀。
- **用量**：看每天、每月花了多少，可以設每日上限。

## 你需要什麼

- 裝好 KOReader 的閱讀器（在 Kobo Sage 上開發和使用）。
- 一台一直開著的電腦或樹莓派，裝 Python 3 和 `ffmpeg`，跟閱讀器在同一個 Wi-Fi。
- 你自己的 OpenAI API key（用多少付多少）。
- 選用：[Tailscale](https://tailscale.com/)，在外面也能連回家裡的中繼。

## 安裝

### 1. 架中繼

1. 把這個 repo 下載到那台電腦。
2. 把 OpenAI API key 存成一個檔案，例如 `~/.config/things-ai/openai.key`（或用環境變數 `SCG_KEY` 指定別的位置）。
3. 執行 `python3 server.py`。第一次執行會在 `~/.config/sage-chatgpt/token` 產生一組 token，閱讀器要靠它連線。
4. 想開機自動跑，可以參考 `deploy/sage-chatgpt.service`（把裡面的 `YOUR_USER` 和路徑改成你的）。

中繼預設只接受本機、家裡區網和 Tailscale 的連線，而且每個請求都要帶 token。不要在路由器上把 8690、8691 埠轉發出去。

### 2. 裝外掛

1. 把 `plugin/chatgpt.koplugin` 整個資料夾，複製到閱讀器上 KOReader 的 `plugins` 資料夾（Kobo 通常是 `.adds/koreader/plugins/`）。
2. 告訴外掛中繼在哪裡：在 `koreader/settings/` 新增一個叫 `chatgpt_hosts` 的檔案，寫上中繼的區網 IP，例如：

   ```
   lan 192.168.1.20
   tailnet 100.x.y.z
   ```

   `tailnet` 那行是選填的，有裝 Tailscale 才需要。格式可以參考 `plugin/chatgpt.koplugin/hosts.example.txt`。
3. 把中繼產生的 token 檔內容，存成閱讀器上的 `koreader/settings/chatgpt_token`。
4. 重開 KOReader，在選單的「工具」裡打開「ChatGPT」。也可以把「開啟 ChatGPT」設成手勢。

## 隱私

- API key 只放在中繼那台電腦，不會進閱讀器，也不在這個 repo 裡。
- 對話、記憶、錄音和用量都存在中繼的 `data/` 資料夾，這個資料夾不會被 git 追蹤。
- 錄音做成筆記後，原始錄音就會刪掉。

## 授權與致謝

- 字型：Noto Sans TC／Noto Serif TC（SIL Open Font License，見 `plugin/chatgpt.koplugin/fonts/OFL-LICENSE.txt`）。
- 注音詞庫：McBopomofo（MIT，見 `plugin/chatgpt.koplugin/dict/McBopomofo-LICENSE.txt`）。
- 注音引擎：改自 zhuyin-native（見 `plugin/chatgpt.koplugin/zhuyin/` 裡的授權和 NOTICE）。

想看程式結構、測試方法或開發筆記，請看 [`docs/DEVELOPMENT.md`](docs/DEVELOPMENT.md)。
