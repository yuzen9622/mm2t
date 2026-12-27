
<div align="center">
  <img src="docs/assets/icon.png" alt="mm2t" width="128"/>

  <h1>mm2t</h1>

  <p>
    <a href="https://github.com/yuzen9622/mm2t/actions/workflows/ci.yml?query=branch%3Adevelopment"><img src="https://img.shields.io/github/actions/workflow/status/yuzen9622/mm2t/ci.yml?branch=development&amp;label=CI%20(development)" alt="development 分支 CI"/></a>
    <a href="https://github.com/yuzen9622/mm2t/releases/latest"><img src="https://img.shields.io/github/v/release/yuzen9622/mm2t" alt="最新正式版"/></a>
    <a href="#安裝"><img src="https://img.shields.io/badge/macOS-14.2%2B-555555" alt="macOS 14.2+"/></a>
    <a href="LICENSE"><img src="https://img.shields.io/badge/license-AGPL--3.0-blue" alt="AGPL-3.0"/></a>
  </p>

  <p><a href="README.md">English</a> · <a href="README.zh-TW.md">繁體中文</a></p>

  <p><strong>開會時專心說話，紀錄交給 mm2t。</strong></p>

  <p>常駐 Mac 選單列的會議記錄工具。開會時看即時字幕，會後依說話者查閱逐字稿與摘要。登入即可使用免費雲端額度，Standard 與 Pro 方案還能開設協作房間。</p>

  <p>
    <a href="https://github.com/yuzen9622/mm2t/releases/latest"><strong>下載 mm2t</strong></a>
    &nbsp;·&nbsp; macOS 14.2 以上 &nbsp;·&nbsp; App 免費下載、開放原始碼
  </p>
</div>

<p align="center">
  <img src="docs/assets/hero.gif" alt="在 mm2t 中確認說話者名字並查看會議摘要" width="880"/>
</p>

## 不需要邀請任何人進會議

mm2t 直接在你的 Mac 上錄音，不會有 Bot 加入會議，也不錄畫面。支援 Google Meet、Microsoft Teams、Zoom 與 Webex，會議一開始，螢幕頂端就會詢問要不要記錄；會議結束後倒數幾秒自動停止。

分享簡報時，可在隱私設定中開啟「隱藏 mm2t」選項，避免 App 視窗出現在分享畫面。

<p align="center">
  <img src="docs/assets/feature-recording-capsule.png" alt="偵測到 Zoom 會議時的提示，以及會議結束時的倒數" width="720"/>
</p>

## 在會議中一起協作

Standard 與 Pro 方案的主持人可在錄音畫面開啟協作房間，複製連結給與會者。在討論中口述 AI 指令，或採用即時字幕提供的建議，就能在房間裡建立共享白板、時程、待辦清單或文件。會後可從已儲存的會議重新開啟主持人頁面。

## 知道每一句話是誰說的

現場會議只錄麥克風。線上會議將你的麥克風和通話對方的聲音分成兩條音軌錄製，再由 Mac 本機辨識不同的說話者。命名時可選擇儲存聲紋，供日後的會議自動比對。

<p align="center">
  <img src="docs/assets/feature-speakers.png" alt="標好說話者名字的逐字稿" width="880"/>
</p>

每個人的聲紋都存在「人物」頁，會分別記住他在會議室現場和線上通話時的聲音。

<p align="center">
  <img src="docs/assets/feature-voiceprints.png" alt="人物頁：每個人的聲紋與錄音情境" width="880"/>
</p>

## 會議結束，紀錄就整理好了

完成轉錄後就能閱讀逐字稿。設定摘要模型後，還能產生整理版逐字稿、依人彙整與摘要。

| | |
| --- | --- |
| 逐字稿 | 依時間排列，標示說話者 |
| 整理版逐字稿 | 去掉贅字與口頭禪，方便閱讀 |
| 依人彙整 | 每個人說了哪些重點 |
| 摘要 | 決議、討論重點與待辦事項，每一條都附上時間點 |

<p align="center">
  <img src="docs/assets/feature-summary.png" alt="會議摘要：決議、討論重點與待辦事項" width="880"/>
</p>

你可以用資料夾整理會議，依標題、內容或與會者搜尋，也可以請 AI 助理找出先前的決議，從回答開啟逐字稿原句。摘要與依人彙整支援 Markdown 編輯及 Word（.docx）匯出。

## 錄音與共享內容存在哪裡？

錄音、聲紋與會議紀錄儲存在 Mac，聲紋也在本機比對。即時字幕、會後轉錄與摘要可分別選擇服務。使用本機模型時，該步驟在 Mac 上執行；使用 mm2t 方案、自架伺服器或第三方服務時，處理所需的音訊或文字會傳到所選服務。開啟協作房間後，共享元件的內容與更新會傳到 mm2t 協作服務，讓房內的與會者查看。

## 一分鐘看懂 mm2t


https://github.com/user-attachments/assets/9b72ccfb-d3c0-4535-afa1-5475223d5fee


## 安裝

需求：macOS 14.2 以上（Core Audio Process Tap 的最低版本）。

1. 到 [GitHub Releases](https://github.com/yuzen9622/mm2t/releases/latest) 下載 `mm2t-X.Y.Z.dmg`。
2. 打開 DMG，把 `mm2t.app` 拖到「應用程式」資料夾。
3. 從「應用程式」打開 mm2t。

正式版 DMG 已通過 Apple 公證。mm2t 預設每次啟動時檢查更新，保持開啟時約每小時再查一次。找到新版時，主視窗上方會顯示提示，並在背景下載更新。準備好後，按側邊欄或選單列的 **重新啟動以更新**，也可以等結束 mm2t 時自動安裝。你可以在 **設定 → 關於** 調整更新選項，或從 mm2t 選單手動 **檢查更新⋯**。

## 第一次使用：授予權限

第一次打開時會出現設定精靈，逐一說明每個權限的用途。之後可以從選單列選單的 **設定精靈⋯** 回到這個視窗。所有權限都在 **系統設定 > 隱私權與安全性** 裡管理。

| 權限 | 用途 | 沒有的話 |
| --- | --- | --- |
| 麥克風 | 錄下「我」的音軌 | 無法錄音 |
| 系統音訊錄製 | 只錄會議 App 播放的聲音，作為「遠端」音軌 | 遠端音軌是靜音 |
| 輔助使用 | 讀取前景視窗標題，判斷是否在開會 | 只能手動開始錄音 |
| 自動化（各瀏覽器） | 讀取瀏覽器目前分頁的網址，偵測網頁版會議 | 無法偵測 Google Meet 等網頁版會議 |

權限被拒絕時，設定精靈會說明原因，並提供打開系統設定的按鈕。

錄 Google Meet 時，mm2t 擷取的是整個瀏覽器的聲音。開會時不要在同一個瀏覽器播放其他聲音，否則會一起被錄進去。

## 選擇模型與服務

在開發版中，前往 **設定 → 模型與服務** 即可選擇會後逐字稿及摘要使用的服務。「服務」區包含**我的方案**、**轉錄**、**摘要**、**OpenAI 的 LLM 伺服器**、**轉錄伺服器**。

| mm2t 方案 | 可使用的功能 |
| --- | --- |
| Free | 登入後有免費的雲端轉錄分鐘數，可用於會後逐字稿。摘要、提問與改寫使用 AI 請求額度。即時字幕可使用已安裝的本機模型。 |
| Standard／Pro | 除了雲端轉錄與 AI 功能，也支援 mm2t 雲端即時字幕與主持協作房間。 |

mm2t 雲端即時字幕與轉錄共用分鐘數，同一場錄音的重疊時段只計一次。本機處理不扣額度。字幕用量會在每次串流連線結束並取得用量紀錄後更新。

在 App 內的帳號頁可查看本期用量、額度上限與重設日期。若要離線轉錄，可在 Apple Silicon 選用 Breeze-ASR-25，在 Intel Mac 選用 Whisper（CPU）。

使用自備金鑰時，點進 **轉錄** 或 **摘要**，從下拉選單選擇供應商，輸入 API 金鑰後按 **儲存**。金鑰儲存在 macOS 鑰匙圈，用量由所選供應商向你的帳戶計費。

| 用途 | 可選的供應商 |
| --- | --- |
| 會後轉錄、即時字幕 | ElevenLabs、Grok、Soniox、Microsoft Azure Speech |
| 摘要與助理 | Gemini、OpenAI、Claude、Grok、DeepSeek、Qwen |

Azure Speech 另需填入資源名稱。Qwen 3.7 Plus 使用 Model Studio 新加坡區域的 API 金鑰，DeepSeek V4.1 Flash 使用 DeepSeek API 金鑰。Grok 的語音與文字功能共用同一把 xAI 金鑰。

即時字幕可在 **設定 → 一般 → 即時字幕服務** 獨立設定。選擇 **自動** 可沿用既有的來源順序，選擇 **本機** 可指定 Mac 上的語音模型，選擇 **雲端服務** 後可從下拉選單指定字幕供應商。

- **ElevenLabs**（語音轉文字）：到 [ElevenLabs](https://elevenlabs.io/app/settings/api-keys) 建立 API 金鑰，需要有 Speech to Text 權限和足夠額度。驗證金鑰時會送出 0.5 秒的靜音，花費極少。
- **Google Gemini**（名字推測、整理版逐字稿、依人彙整、摘要）：到 [Google AI Studio](https://aistudio.google.com/apikey) 建立 API 金鑰。**請使用已啟用付費方案的金鑰。** 依 [Gemini API 條款](https://ai.google.dev/gemini-api/terms)，免費方案送出的內容可能被 Google 用來改進產品，付費方案則不會。

自行提供 API 金鑰時，請參閱[隱私權政策中的第三方服務說明](PRIVACY.md)。

## 自架轉錄伺服器

如果你有 NVIDIA GPU 主機，可以自架轉錄伺服器，讓音訊只在你自己的機器之間傳輸，也不用付語音轉文字的 API 費用。伺服器用 faster-whisper 執行 Breeze-ASR-25（針對台灣華語與中英夾雜），提供 Docker image。

部署方式見 [server/README.md](server/README.md)。部署完成後，到 **設定 → 模型與服務 → 轉錄伺服器** 儲存伺服器網址（例如 `http://gpu.tailnet:8000`）。若有設定 `MM2T_SERVER_TOKEN`，一併填入權杖，再於 **會後逐字稿** 選擇該伺服器。

## 開發

macOS 版原始碼位於 [`macos/`](macos/)，建置與測試方式見[開發指南](docs/development.md)。Windows 版目前已建立[目錄骨架與技術規劃](windows/README.md)。

## 授權

mm2t 以 [GNU Affero General Public License v3.0](LICENSE) 授權。使用的第三方軟體與模型列在 [THIRD_PARTY_NOTICES.md](THIRD_PARTY_NOTICES.md)。

使用前請閱讀 [隱私權政策](PRIVACY.md) 與 [使用條款](TERMS.md)。
