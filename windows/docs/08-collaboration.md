# SDD-08　協作、Mbot 與 MCP

涵蓋 F082–100、P20–23、Q18–20。用語沿用 [CONTEXT.md](../../CONTEXT.md)。場次、邀請人、出席、任務與會議待辦分開。相同會議網址可能有多場與多個邀請人，禁止用 URL 當唯一識別。

## 共享與公開範圍

沿用 [CollabSession](../../macos/Sources/MM2TApp/CollabSession.swift)、[共享助理](../../macos/Sources/MM2TApp/LiveRoomAgent.swift) 和 [操作型別](../../macos/Sources/MM2TCore/CollabOp.swift)。

1. 啟用協作與字幕後，建議流程依現有規則可在開共享之前將最近三分鐘定稿交給選定模型。區分「送模型判斷」和「向訪客公開」。顯示建議、採用、略過或語音與文字指令。
2. 確認前顯示房內參與者將看到的標題。使用者確認共享，先驗方案及服務狀態。依 [建立房間](../../macos/Sources/MM2TProviders/CollabService.swift#L347) 僅送 P20 允許的 title 與 aiSource。只有取得房間後才啟用複製訪客連結、主持頁和共享分頁。房間開啟晚於停止時結束該房，記錄未完成清理供同一帳號重試。會後只讓所屬帳號重開主持入口。
3. 支援白板、卡片、群組、連線、預算、釘選、文件、甘特圖、投票與待辦。用同一模組識別連結畫布與頁籤。以已保存版本驗證建立、釘選、欄位更新、項目增刪、圖形操作、文字追加／替換、完成和移除。延續既有 Web 工作空間，驗證原生容器的身分、鍵盤、縮放、回到前景及外部瀏覽器接續。
4. 自動更新以定稿為依據，支援開始前關閉、會中暫停／恢復、主持人插入命令及連續追問。每步保存後重新讀取，版本衝突重新規劃，重複或偏離即停。公共問題、顯示名、串流回答含停止前部分與狀態可能留在房內。回答可引用共享前的會議事實，不得洩露私人問題及私人回答。完整逐字稿不直接貼進房間。

## Mbot 出席狀態

|階段|條件與行為|例外|
|---|---|---|
|發現與預約|顯示當前和未來七日 Meet／Teams，合併同場，超過兩場可展開，支援即時、預約、會議提示與 Meet 擴充入口|僅開分頁不可自動派出。會議連結可能含通行碼，禁止寫入一般日誌|
|連結與自動加入|核對平台帳號，預設關閉，明確啟用後限主辦或已接受邀請，支援系列啟停與全部停止|取消、改期、跨帳號、已拒絕、無法核對本人、錯過時間不得送出。外部邀請只採既有支援格式|
|派出與放行|以邀請人和場次去重，顯示排程、加入、等待、拒絕、已入會。送出前明示非空的會中交辦必定寫入入場公告，會議聊天室可見|Teams 告知受阻須先由邀請人確認已告知全員，未確認不開始收音。Meet 專用帳號核對失敗時停止|
|會中|自動開即時頁，顯示講者、頭像、聊天與即時內容；暫停、繼續、收合、離開。字幕依方案與本機選擇，分享音訊保持唯讀|本人聲紋只協助比對，不能授予變更權。身分不足時只允許當次核准，拒絕與逾期都停。不同出席的照片及來源不可串用|
|私人要求與共享|依出席識別取得私人請求、進度、停止、決策與白板；可要求再次開啟。回答者可選代理優先並允許遞補、只用代理、只用 mm2t|僅在允許且服務具資格時遞補。顯示回答者、失敗原因、工具、耗時、成果、會後工作及讀取紀錄。主持入口不得寫進公開訊息|
|離開與匯入|本人離開明確匹配的瀏覽器場次時只請所屬 Mbot 離開。WebM 可另存；下載後經解碼、匯入、待辦去重及轉錄|無關分頁關閉不得掛斷。失敗可重試，原出席 ID 對應同一會議。重跑分群要維持平台講者、共享音訊限制及來源|

### 交辦受眾與一次性核准

依 [隱私說明](../../PRIVACY.md#L141) 與 mm2t-backend 的 apps/api/src/mbot/service.ts 分別檢查派遣請求、公告佇列、聊天室及執行者可見內容。

|輸入|受眾與驗收|
|---|---|
|會中交辦 instructions|非空即寫入入場公告，送達後全場聊天室可見。空值不產生交辦段落。公告受阻仍須按告知規則處理|
|會後交辦 afterMeeting|限處理服務及獲該工作授權的執行者，原文不進公告或聊天室|
|私人要求|限該出席及獲授權執行者，私人原文和回條不公開。另行授權分享的成果依分享權限呈現|

無法核對身分的修改由邀請人逐次核准。服務建立要求起算 120 秒，僅同一出席、同一要求、尚未決定且服務端現在時間早於到期時間時可原子接受一次。拒絕、到期、重送及跨出席回覆不得執行。重連不展期。[離會或刪除紀錄](../../PRIVACY.md#L153) 各自觸發清除本場參與者雜湊、本人比對結果與待核准要求，晚到回覆無效，其他出席不受影響。依 mm2t-backend 的 apps/api/migrations/046_mbot_identity.sql，分別檢查 leave_requested、ended_at、record_deleted_at 觸發後 participant_key 已清空，該場 mbot_voice_matches、mbot_approvals 與 mbot_routes 均無殘留。

Mbot 畫面依 idle、thinking、working、waiting、blocked、done 呈現，錄音以音量表驅動。保留指標反應、單擊、雙擊及連線成功回應。網路、麥克風和錄音生命週期均不得依賴動畫是否完成。

## 外部代理

[目標目錄](../../macos/Sources/MM2TApp/MCPSetup.swift) 涵蓋 Codex、Claude Code、Claude Desktop、Gemini、Gemini CLI、Antigravity、Grok、Qwen Code、Hermes、Cursor、VS Code、Windsurf、Kiro、opencode、LM Studio。Windows 各自驗證實際安裝方式、設定位置、格式和檢查命令，不能直接搬 Mac 路徑。建立連線、顯示指引、使用者選擇代設、檢查、最近使用與撤銷均需可測。缺少 Windows 客戶端要列相容性缺口。

- 新完整存取依 [連線頁](../../macos/App/MM2T/Views/MbotConnectionsPage.swift) 與 [授權模型](../../macos/Sources/MM2TApp/MCPConnections.swift) 核對，未限資料夾時包含私人請求及持續發言。唯讀、僅錄音與資料夾限制逐一驗證。禁止因更新或配對自動加權。錄音綁指定裝置工作階段，離線時不可代錄。
- [MCPBridge](../../macos/App/MM2T/MCPBridge.swift) 在 UI 初始化前分流。入口只接連線 UUID，不以參數散布權杖。一般啟動與 stdio 可並存；連線失效以協定錯誤回覆。支援現有客戶端設定格式並保留其他項目。
- [既有命令](../../macos/Sources/MM2TApp/MbotRelay.swift) 逐一建契約測試：recording_import、recording_import_status、recording_start、recording_stop、recording_status、vocabulary_add、speaker_rename、speaker_learn_voice、meetings_search、transcript_read、transcript_correction_undo、transcript_correct、action_item_mark_done、action_item_create。涵蓋成功、越權、過期修訂、重送、重啟及失去回報。分段匯入是既有服務流程，與私人配對分開。
- 後端基準為 mm2t-backend 的 apps/api/src/routes/mac.ts、mbot.ts、rooms.ts、workspace.ts。現有 GET /v1/mac/commands、GET /v1/mac/commands/:id/audio/:part、POST /v1/mac/commands/:id 以 host 身分與 session 綁定。先用現況做跨端合約測試，驗舊授權 mac:record、this_mac 等欄位語義及同帳號兩台裝置選派。Windows 顯示「此裝置」而非 Mac。若需更動後端，保留舊版本相容並另作遷移測試，不假設新路由已存在。
