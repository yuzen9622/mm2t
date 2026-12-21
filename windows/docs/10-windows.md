# SDD-10　Windows 原生整合、安裝與更新

適用 F008–010、F012–018、F019–022、F098、F107–108。架構以 Windows 11 24H2 起、x64 與 ARM64 原生套件為前提。下列為官方能力與實作建議，系統 API 可用性和 mm2t 實際通過分開記錄。

## 應用程式生命週期

|整合|設計|先寫的驗證|
|---|---|---|
|主程序與入口|依 [AppInstance](https://learn.microsoft.com/en-us/windows/apps/develop/launch/multi-instance-apps) 分流一般啟動、[通訊協定](https://learn.microsoft.com/en-us/windows/apps/develop/launch/handle-uri-activation)、會議連結、通知及小工具。stdio 分流早於一般單一實例判定|兩次啟動、冷啟引用、無效 ID 和錯帳號，只有一個主窗；stdio 無額外 UI|
|系統匣|採 [Shell_NotifyIconW](https://learn.microsoft.com/en-us/windows/win32/api/shellapi/nf-shellapi-shell_notifyiconw)，圖示包含狀態和可讀名稱，主窗關閉保留常駐，結束前處理未完成工作|Explorer 重啟、退出、無焦點、拔螢幕和高 DPI。提交中不得強制離開|
|快捷鍵|依 [RegisterHotKey](https://learn.microsoft.com/en-us/windows/win32/api/winuser/nf-winuser-registerhotkey) 使用可註冊組合。視窗內採 [KeyboardAccelerator](https://learn.microsoft.com/en-us/windows/apps/design/input/keyboard-accelerators)。保留搜尋、文字大小、收側欄、復原與重新指派|Ctrl+K、Ctrl 加減及 0；Mac Fn 組合改用可設定的 Windows 鍵，候選衝突必須保留原值與系統匣入口，不能暗改系統設定|
|分享排除|依 [SetWindowDisplayAffinity](https://learn.microsoft.com/en-us/windows/win32/api/winuser/nf-winuser-setwindowdisplayaffinity) 對自有頂層視窗套用 WDA_EXCLUDEFROMCAPTURE，建立時與切換設定立即重套|Windows 截圖、Teams、Zoom、Meet 各測整桌面及視窗模式。API 無法保證所有工具均遮蔽；外部瀏覽器、檔案選擇器和系統通知另測，失敗說明範圍|
|小工具|提案以具套件身分的 [Widget Provider](https://learn.microsoft.com/en-us/windows/apps/develop/widgets/widget-providers) 提供近期活動，深層連結回 App|新增、卸除、切帳號、過期、無可用宿主。Windows 小工具面板位置與 Mac 桌面不同，保留查看與加入任務|
|膠囊|頂端中央無邊框視窗，滑過展開、退出收回；需要輸入時才取得鍵盤，主介面可執行同等命令|跨 DPI、Snap 拖曳、視窗切換與全螢幕，控制不遮蔽系統排列操作；拖曳膠囊不能移位|

## 身分、行事曆和待辦

採[原生應用授權流程](https://www.rfc-editor.org/rfc/rfc8252.html)，由系統瀏覽器進入，公用客戶端使用 PKCE，回呼核對 state、發起工作與目標。Google 或 Apple 登入 mm2t 不連接日曆。保留本機 Google 唯讀來源。登入後由使用者另行發起 Google Calendar 與 Meet 聯合連線。單獨連接 Meet 或 Teams、Outlook 日曆及 To Do 各依其授權，不能互相代用。桌面回呼 URI 和套件登錄需逐環境核對。祕密交由 OS 使用者範圍保護，候選 [DPAPI](https://learn.microsoft.com/en-us/windows/win32/api/dpapi/nf-dpapi-cryptprotectdata)，不使用整機共用範圍。測使用者切換、登出、憑證失效與應用更新。

### Google 聯合連線

現況依 [Mac 連線](../../macos/Sources/MM2TApp/LinkedGoogleCalendar.swift) 及 mm2t-backend 的 apps/api/src/routes/calendar.ts、calendar/google.ts、routes/mbot.ts。POST /v1/calendar/google/connect 僅接受 client 為 mac 或省略。mac 要求唯讀日曆和 Meet，省略走可寫入的網頁流程，windows 會被拒絕。下列 Windows 分支需先通過後端契約測試。

1. 登入的主持人明確連接時送 `{"client":"windows"}`。後端新增 windows 列舉值，產生一次性 windows. 前綴 state，將完整值的雜湊綁定帳號及分支，600 秒到期。只要求 calendar.events.readonly 與 Meet 所需的 openid、email、profile、meetings.space.readonly。後端未支援就顯示無法連線，禁止省略 client、冒用 mac 或改走網頁寫入流程。
2. 提案沿用 Google 已登記的 /v1/mbot/google/callback，依完整 state 驗證及單次消耗，交換碼時用同一 redirect_uri。拒收過期、跨分支、重放及缺少必要 scope 或含日曆寫入權限的回應。日曆與 Meet 同交易寫入，can_write=false。取消或失敗不覆蓋既有授權。原 mac 和網頁流程分別回歸。
3. 對有效 state，後端只回到固定的 `mm2t://calendar/{connected|cancelled|failed}?state=…`，不附授權碼或權杖。App 比對 scheme、host、結果路徑、同次 state 及目前帳號，成功再讀 GET /v1/calendar 確認連線。取消、切帳號、逾時或來源不符不更新本機。聯合連線不授予代寫行事曆或自動派遣權。

Mac 的 EventKit 日曆沒有可直接沿用的 Windows 呼叫。Apple 說明 [iCloud 行事曆可在傳統版 Outlook 檢視](https://support.apple.com/en-au/guide/icloud-windows/icwa12798053/icloud)。這僅是替代路徑調查起點。需驗實際授權、讀取、去重、斷線、ARM64 和未裝傳統 Outlook 情境。Microsoft Graph 日曆不可直接視為已支援 iCloud。若無法等效，F013 保持阻塞。

本機待辦不依賴雲端。[Windows 排程通知](https://learn.microsoft.com/en-us/windows/uwp/design/shell/tiles-and-notifications/scheduled-toast) 採穩定工作 ID，更新、完成或刪除時先取消舊排程。排程可能在關機期間逾時，重開重新計算逾期清單，避免重送過時通知。只有日期時不創造提醒時刻。

使用者明確連接並選擇加入後，依 [To Do 建立工作](https://learn.microsoft.com/en-us/graph/api/todotasklist-post-tasks?view=graph-rest-1.0) 取得委派 Tasks.ReadWrite。將關聯記為帳號、清單、工作 ID 與本機錨點。[增量查詢](https://learn.microsoft.com/en-us/graph/api/todotask-delta?view=graph-rest-1.0) 完整處理各頁後保存游標。完成狀態雙向同步；補填期限須依下列紀錄判斷。遠端工作被刪時解除關聯，不刪會議。提醒責任轉交外部服務時撤銷相同本機排程。切換帳號、授權撤回與游標過期不得誤寫。

### To Do 期限只補一次

依 [提醒測試](../../macos/Tests/MM2TAppTests/RemindersTests.swift#L222)，在上述關聯持久化期限狀態。建立時已有日期、成功補過或曾讀到使用者設定的日期，都記為「曾設定」。其後清空記為「已清除」，不得自動回填。同步完成狀態不得附帶重寫期限。

只有可確認「從未設定」、名稱仍相符、遠端仍空且本機首次有結構化期限時才補一次。尚無本機期限不消耗機會。補寫前記錄待確認狀態，逾時先重讀，結果不明或舊關聯歷史不足時不盲補。重啟、游標重建及重新摘要保留紀錄，帳號與工作間不共用。

## 發行與更新

提案採兩架構簽署 MSIX，固定套件身分、發行者和版本規則，檢驗 [App Installer 更新機制](https://learn.microsoft.com/en-us/windows/msix/app-installer/auto-update-and-repair--overview) 是否可遵守工作中禁止重啟。不得啟用會強制關閉擷取的策略。若預設部署機制無法保留原流程，須在應用層協調下載與安全安裝時機並重驗。

沿用 [Mac 更新行為](../../macos/App/MM2T/Updates.swift) 的啟動和約每小時檢查、手動檢查、背景下載偏好、頁首提示、側欄與系統匣重啟、結束安裝。核對下載來源、簽章、架構及版本。錄音、音檔處理、資料交易未完成時禁止重啟；失敗留可啟動版本。完整驗收包括安裝新機、既有庫升級、移除、回復、離線、舊捷徑、MCP 入口及更新後資料相容。版本紀錄、授權與發行檢查沿用 [現有流程](../../docs/releasing.md) 的對應要求。
## 小工具與通知的時間案例

[WidgetAgenda](../../macos/Sources/MM2TWidgetData/WidgetAgenda.swift) 中型顯示今日未結束場次最多三筆，大型今日最多四筆，今天及明天共六筆，另列未完成待辦及錄音狀態。快照未涵蓋明天時不誤顯示「明天沒有會議」。測開始前 600 秒、599 秒、開始、結束、連續兩次午夜的重新計算，加入狀態以距離開始小於 600 秒且尚未結束為準。Windows 宿主可用尺寸不同時保留內容優先序與剩餘筆數。
