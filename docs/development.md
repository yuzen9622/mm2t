# 開發指南

給想從原始碼建置、修改或參與 mm2t 開發的人。一般使用者請看 [README](../README.md)。

[macOS 原始碼](../macos/)與 [Windows 版目錄規劃](../windows/README.md)分開管理。[自架轉錄伺服器](../server/README.md)位於根目錄的 `server/`。

## 從原始碼建置 macOS 版

以下指令與檔案路徑以 `macos/` 為基準。

需求：

- macOS 14.2 以上
- Xcode 26 以上（Swift 6.2 工具鏈）
- Python 3（只有重新建置翻譯引擎時才需要；平常直接使用 `Vendor/Bergamot.xcframework.zip`）。更新引擎時，執行 `App/Tools/build-bergamot.sh` 建置兩種架構，再以輸出的 zip 更新 `Vendor/` 下的套件。

```bash
git clone https://github.com/yuzen9622/mm2t.git
cd mm2t/macos

# 執行 Swift package 的測試
swift test

# 建置 App（以 ad-hoc 簽章，只能在自己的 Mac 上執行）
xcodebuild -project App/MM2T.xcodeproj -scheme mm2t -configuration Debug \
  -derivedDataPath .build/xcode build \
  CODE_SIGN_IDENTITY=- DEVELOPMENT_TEAM=
open .build/xcode/Build/Products/Debug/mm2t.app
```

ad-hoc 簽章沒有 Team ID，hardened runtime 的 library validation 會拒絕載入同樣是 ad-hoc 簽章的 llama、whisper、Sparkle 等 framework。所以 Debug 版改用 `App/Config/MM2TDebug.entitlements`，多加了 `com.apple.security.cs.disable-library-validation`；`crispasr` 在 ad-hoc 建置時則不開 hardened runtime。

macOS 依程式碼簽章記住權限。用 ad-hoc 簽章時，每次重新建置都可能需要重新授權。如果你有 Apple Development 憑證，改傳 `CODE_SIGN_IDENTITY="Apple Development" DEVELOPMENT_TEAM=<你的 Team ID>`，權限就能保留。

Debug 版的 bundle id 是 `dev.mm2t.app.debug`（名稱顯示為「mm2t Dev」，app group 為 `<Team ID>.dev.mm2t.debug`），和正式版的 `dev.mm2t.app` 分開，所以系統權限、偏好設定和 widget 資料互不影響。兩者仍共用 `~/Library/Application Support/mm2t` 資料夾和 `mm2t://` 網址。

Debug 和 Release 都會用 Sparkle 檢查正式版的更新。Debug 預設只檢查，Release 預設會在背景下載並於結束時安裝。開發時不想讓它檢查，把 `App/Config/Info.plist` 的 `SUPublicEDKey` 清空即可（不要 commit 這個改動）。

在 **設定** 按 **下載**，App 會從 Hugging Face 取得 Nemotron-3 分群模型，從 GitHub Releases 取得 ERes2NetV2 聲紋模型，合計約 270 MB，存放在 `~/Library/Application Support/mm2t/Models`。已有分群模型的使用者更新後，App 會自動補齊聲紋模型並從錄音重建聲紋。

## Google Calendar 的 OAuth 設定

App 沒有後端，任何放進 App bundle 的 client secret 都能被取出，所以 Google 改用不需要 secret 的 **iOS 類型** OAuth client（Google 官方給 macOS App 的做法），流程是 PKCE S256 + state 驗證。

1. Google Cloud Console → API 和服務 → 憑證 → 建立 OAuth 用戶端 ID，應用程式類型選 **iOS**，軟體包 ID 填 `dev.mm2t.app`。
2. 確認已啟用 Google Calendar API，OAuth 同意畫面加入 `https://www.googleapis.com/auth/calendar.events.readonly`。
3. 把用戶端 ID 填進 `App/Config/Info.plist` 的 `MM2TGoogleClientID`，照一般方式建置即可。

回呼網址是用戶端 ID 反轉後的自訂 scheme（例如 `com.googleusercontent.apps.1234-abc:/oauth2redirect`），由 `ASWebAuthenticationSession` 直接交回 App，不需在 Info.plist 註冊 URL type。如果登入顯示 `client_secret_required`，代表填的是「電腦版應用程式」client，請換成 iOS client。

## UI 字串翻譯

UI 字串以英文寫在程式碼裡，繁體中文翻譯直接維護在 `App/MM2T/Localizable.xcstrings`，這是唯一的 UI 翻譯來源。系統權限提示另由 `App/MM2T/InfoPlist.xcstrings` 管理。建置之後執行下面的唯讀檢查，它會比對編譯器擷取的字串，並在缺少繁體中文翻譯、翻譯為空或未標記為 `translated`，或 catalog 有未使用的 key 時回傳非零，不會覆寫翻譯檔：

```bash
python3 App/Tools/strings.py .build/xcode
```

## 發布新版本

在 `release` 分支上推送 `vX.Y.Z` tag 就會觸發 GitHub Actions 建置 DMG 並建立 Release，細節與一次性設定見 [releasing.md](releasing.md)。

## 架構

```
App/MM2T/          SwiftUI App：選單列、膠囊、主視窗、設定、Sparkle 更新
Sources/
  MM2TApp/         App 層的控制器與 view model：錄音流程、處理佇列、設定、權限引導
  MM2TCore/        領域模型與核心邏輯，不碰系統或網路
  MM2TProviders/   雲端與自架服務的用戶端，以及鑰匙圈
  MM2TSystem/      macOS 系統邊界：Core Audio 錄音、會議偵測訊號、權限
  MM2TDiarization/ 本機說話者分群（FluidAudio）與聲紋向量（ERes2NetV2，ONNX Runtime CPU）
  MM2TLocal/       本機轉錄與本機 LLM（開發中）
Tests/             Swift 套件測試
Tools/             Mbot 與語音評測工具
Vendor/            macOS 建置所需的第三方二進位套件
Evaluation/        本機評測資料與腳本，Git 會略過此目錄
```

會議結束後，`MeetingProcessingPipeline`（`MM2TCore`）依序執行下列步驟，每一步的結果都會存檔，失敗時可以從失敗的那一步重試，錄音不會被刪除：

1. 在 Mac 上把遠端音軌分成不同說話者，並與聲紋資料庫比對。
2. 把兩條音軌分別送去轉錄，附上已知人名和自訂詞彙作為提示（`TranscriptionChain` 依設定的順序嘗試各來源）。
3. 對齊逐字時間戳記與說話者。
4. 請 LLM 推測還沒認出的說話者名字，只當作建議。
5. 產生整理版逐字稿、依人彙整和摘要。

主要模組：

- `MeetingDetector`：輸入系統訊號快照（哪些程序在用麥克風、前景視窗標題、瀏覽器網址），輸出「偵測到會議」或「會議結束」事件。判斷邏輯是純函式。
- `AudioRecorder`：用 Core Audio Process Tap 擷取目標程序的聲音，另外錄麥克風。兩軌邊錄邊寫入磁碟，App 當掉或電腦休眠時已錄的部分不會遺失。
- `VoiceprintStore`：本機聲紋資料庫。只有使用者確認學習時才會寫入：改名時開啟更新聲紋、接受建議、「這是我」或 `learnVoice`。合併說話者不寫入，`forgetVoice` 可移除某場會議教進去的向量。
- `TranscriptionProvider` 與 `LLMProvider`：轉錄與 LLM 的介面。ElevenLabs Scribe、自架伺服器、Gemini 都實作在介面之後。
- `SpeakerEditing`：改名、接受建議、合併說話者。LLM 產出一律以說話者代號表示，顯示時才換成名字，所以改名立即生效，不用重新產生。
