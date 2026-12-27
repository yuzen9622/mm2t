# SDD-02　Windows 技術架構與模組契約

延續 [Windows 骨架](../README.md) 的 C#、.NET 10、WinUI 3、C++、WASAPI、AEC3 與 SQLite 預定方向，補上本機推論、跨平台契約和測試邊界。現階段為設計。採 [WinUI 官方建議的專案工具](https://learn.microsoft.com/en-us/windows/apps/get-started/start-here)，固定 .NET SDK、MSVC、Windows SDK、Windows App SDK 的[穩定通道](https://learn.microsoft.com/en-us/windows/apps/windows-app-sdk/release-channels)與套件鎖檔。預覽工具不列為唯一建置路徑。

## 責任分工提案

|預定元件|擁有的狀態、介面與相依限制|
|---|---|
|App|XAML、資源字典、可觀察 ViewModel、導覽、視窗、系統匣與啟動分流。只接收狀態和發命令，禁止直接查 DB、寫音檔或發 HTTP|
|Core|會議、發言、講者、期限、資料夾、狀態轉移與合併規則。純 .NET，可注入時鐘及識別碼，不參照 WinUI 或供應商|
|Application|錄音、佇列、搜尋、助理、協作、匯入、同步用例。每個會議的變更依序處理；跨來源結果帶操作 ID 與預期版本|
|MM2T.Audio|原生 C++ 擷取、格式轉換、時間對齊、回音處理及磁碟寫入。輸出音軌清單、時序事件、進度和可恢復錯誤|
|MM2T.Providers|語音、字幕、翻譯、LLM、協作、帳號及既有 API 的配接器。處理服務選擇、取消、限流、結算及版本相容，禁止自行升級資料傳輸範圍|
|LocalInference|各引擎安裝快照、載入、暖機、離線推論、卸載和實際加速器回報。模型失敗不得拖垮錄音|
|MM2T.Storage|SQLite 交易、索引、音軌檔、版本、復原清單、同步佇列及備份。敏感憑證只存 OS 保管區|
|Platform.Windows|音訊裝置訊號、通話識別、日曆、通知、To Do、小工具、啟動、更新、OS 權限與系統偏好|
|DeviceSync|配對身分、變更日誌、分塊接收、驗證、衝突及撤銷。與既有 CloudSync 分開實作，兩者經 Application 寫入|
|Tests|純邏輯、C++、資料相容、UI 執行緒、UI Automation、受控後端及實機測試；可共用去識別化測資，不共用正式庫|

模組名稱是責任邊界，可先共用組件。依賴由外往內，Core 不依賴外部套件型別。UI 經命令取得結果快照。音訊回呼只送有界緩衝，分析、寫檔及 UI 更新分開排程。跨執行緒只把呈現變更投遞到 DispatcherQueue；禁止主執行緒等待網路、模型、SQLite 大量查詢或停止錄音的排空操作。

## 原生與非同步契約

- C++ 提供版本化 C ABI，固定長度整數、幀數、聲道、取樣率、單調時間戳、緩衝所有權及錯誤碼明確。開始交還唯一工作階段控制代碼，停止後等回呼結束才釋放。依 [.NET 原生互通指引](https://learn.microsoft.com/en-us/dotnet/standard/native-interop/best-practices) 採 LibraryImport 與 SafeHandle。不同架構跑 ABI 大小、欄位對齊、取消、重複關閉及壓力測試。
- 初始化先做 OS、程序架構、套件、可用空間與模型相容性檢查。兩套原生發行包使用各自的 DLL 及運行階段；[原生 Arm64 程序](https://learn.microsoft.com/en-us/windows/arm/arm64ec) 不載入純 x64 DLL。C++ 錄音、AEC、推論、SQLite 與協作嵌入依賴要各自驗證。缺少原生版本須替換實作或列阻塞。
- 每次錄音取得唯一 sessionId 和 meetingId。訊息包含來源、序號、音訊時間、是否定稿及版本。UI 只採目前工作階段，跳號要求補正；過期片段不得覆蓋正式紀錄。錄音寫入優先於可重算推論，不能靜默捨棄原音。
- 取消錄音、取消分析、關閉畫面、結束程式各有不同生命週期。已落盤的音軌由資料層管理。封存成功後才排入處理；每步提交與下一步排程具可重入識別。外部服務回報遺失時先查結果再決定重送。
- 內部錯誤分類為授權、缺模型、裝置失效、空間、檔案、網路、額度、版本衝突、已取消及服務不支援。顯示可做的動作，診斷保留去識別類別和關聯 ID；不向 UI 或日誌回傳原始憑證及回呼網址。

## 必先驗證的相容性

先寫失敗測試驗證雙架構音訊隔離、雙講、ARM64 模型、Apple 日曆讀取替代、MCP 裝置路由、原生小工具、受控重啟與跨機配對。各自必須有 Windows 可執行證據。實驗版本仍適用先測後寫。實作前記錄依賴版本、發行授權與模型再散布條件，沿用 [第三方清單](../../THIRD_PARTY_NOTICES.md) 逐項更新差異。
