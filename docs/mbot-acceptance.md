# Mbot 整合驗收紀錄

2026-12-14，以 Mac 的 `feat/mbot-app` 和服務端的 `feat/mbot` 工作樹驗證。Mac 使用獨立簽章識別碼、合成聲紋與測試帳號，連到本機 API 和獨立的 PostgreSQL。實際入會使用服務端的 Mbot 帳號。這份紀錄涵蓋下表的情境，完整產品條件見 [Mbot SDD](mbot-sdd.md)。

## 合入 development 後的本機驗證

2026-12-14，Mac 分支以 `c297d8b` 合入 `development` 的 `2b6ab17`，再以 `121e0a0` 修正遠端編輯後的畫面更新。這一輪使用本機 API、隔離版 Mac 與已有的 Teams 測試錄音。下節的真人入會結果來自前一輪。下一輪由主持人放行，重驗 Meet、Teams 與外部代理後再決定是否合回。

| 項目 | 結果 |
|---|---|
| 合併 | 保留 development 的 758 筆字串與 Mbot 新增的 39 筆。Mbot 變更列在 Unreleased，1.8.1 起的既有紀錄完整保留。摘要解析遇到無效日期時保留其他欄位，只有星期幾時移除推測的時刻。整場更正從 `TermPropagation.meeting` 取得結果。 |
| Mac 建置 | 隔離 Debug 簽章通過。檢查 App 797 筆與 Widget 14 筆本地化字串。未簽章 Release Archive 成功，App 與 Widget 都包含 arm64、x86_64。 |
| Swift | 合併後執行 `swift test`，1,229 項通過、56 項略過，含 AliMeeting 四人分離與跨片段辨識。畫面修正後執行 `swift test --skip RealAudioTests`，1,228 項通過、55 項略過。兩輪有重複案例。 |
| 服務端與網頁 | 型別檢查與 lint 通過。Mbot 9 項含本機 Chrome 6 項、共用 schema 8 項、API 252 項、Web 111 項通過，另略過 1 項付費模型測試。並行執行時曾出現 Meet 等待逾時、API 啟動與降級清理測試失敗。Mbot 重新執行通過，API 與 Web 以 `--no-file-parallelism` 重跑通過。 |
| 隔離版 Mac | MCP 分兩段送入 29 秒 Teams 測試音訊，重送仍只有一場會議。mm2t 雲端轉錄與摘要均回傳 HTTP 200。以回傳連結開啟同一場，已開啟的摘要、逐字稿、推測姓名與未分類清單均顯示更正後的姓名。待辦重送只建立一次。單場更名後可指派負責人，新講者聲紋樣本為 0。 |
| 權限與離線 | 唯讀代理寫入回傳 `permission_denied`，限資料夾的代理修改未分類會議回傳 `not_found`。退出隔離版並等候在線狀態過期後回傳 `mac_offline`。三次拒絕後會議檔 SHA-256 均未改變。測試排程及交辦均已取消，測試權杖均已撤銷。 |

## 平台與 Mac

| 情境 | 實際觀察 | 還需要的證據 |
|---|---|---|
| Teams 具名入會 | 放行後，Mbot 先貼出公告，再收音。聊天室提問與回覆相隔約 2 秒。Mac 暫停、恢復、離會與查看會後成果都成功。 | 這次測試後另有重連與回執重試修正，已用本機 Chrome 測試。 |
| Teams 原音與字幕 | Mac 匯出的 WebM 與 API 回傳的 962,802 位元組完全一致，可解碼 12 分 57 秒，峰值 −2.9 dB。這場使用較早的錄音程式，解碼時出現一次無效音軌警告。 | 中文測試句被平台字幕誤辨為英文，會後成果漏掉交稿決議。英文對照講者未獲放行。需在發言語言正確的會議重測語音呼叫與決議。 |
| Google Meet | 先前入會的聊天室與成果可在 Mac 查閱。本次從 Mac 重新派遣，等候放行 10 分鐘後逾時，已取消會後交辦。 | 需主持人放行，重驗新版實際收音、呼叫、交辦及公開回覆。 |
| Zoom | 保留具名 Mbot 的要求。App 和 MCP 會在建立出席與更動行事曆前拒絕派遣。 | 等待官方支援的具名入會授權。 |
| MCP 操作 Mac | 使用 MCP SDK 用戶端向實際 Mac 查詢錄音狀態、加入詞彙並重送。App 只有一筆新詞彙。 | Hermes 背景代理、持續任務與跨場次流程仍待驗收。 |
| MCP 匯入 | 實際 Mac 接收 6 段合成 WAV，建立一筆 29 秒的未分類會議。重送第一段回到同一工作。缺少講者分離模型時顯示「等待設定」，可播放、暫停。加入已授權的講者分離模型後，第二次匯入與雲端轉錄成功。 | 仍需驗證行事曆場次關聯及跨場次交辦。 |

## Teams 原音對照

將 Mac 匯出檔從第 105 秒起的 29 秒擷取為單聲道 16 kHz WAV，透過 MCP 以新請求匯入。轉檔使用測試環境的 FFmpeg，App 沒有自動重轉 Teams 字幕。隔離版只使用現有 Nemotron 講者分離與 ERes2NetV2 聲紋模型的副本。合成原始檔與實際入會錄音片段均透過 mm2t 雲端轉錄與摘要，服務回傳 HTTP 200。

- 兩份逐字稿均辨識出星期五交稿及由小林負責。實際入會音檔的待辦引用發言 `u1`。原始發言只提及星期五，模型曾補上 00:00、23:59 或會議開始時間。針對中文星期幾的說法，現在會檢查待辦來源，只有星期幾就保留日期。以三種回傳時刻測試，也對照原文明確指定時間的案例。修正後將相同 Teams 片段再次匯入，Mac 顯示 2026 年 12 月 18 日交稿，資料中的 `hasTime` 為 `false`。
- 工作狀態到達 `completed`，完成連結、會議與工作識別碼相符。系統預設將 `mm2t://` 交給正式安裝版，測試以隔離 Debug 版的 `-MM2TReplayMeetingURL` 將 MCP 回傳的完整連結傳給 App 的開啟網址處理方法，確認視窗直接顯示對應逐字稿與摘要。正式版的系統連結分派留待整合後驗收。
- 新版錄音程式另用本機 Chrome 的 WebRTC 音軌測試暫停與恢復。暫停跨過 10 秒分段點時沒有上傳新段，恢復後共得到 4 段。合併音檔以 FFmpeg 嚴格解碼通過，包含 22.56 秒音訊。仍需用新版重跑真人放行的會議。

## 重現錄音匯入

1. 使用已登入且在線的 Mac。代理須同時具備 `mac:record` 和 `meetings:write`。新會議歸入未分類，因此限特定資料夾的代理不能匯入。
2. 將使用者選定的音檔切成最多 512 段，每段最多 512 KiB。每次呼叫 `recording_import` 傳入相同的 `requestId`、`filename` 和總段數 `parts`，另傳從 0 起算的 `part` 與這一段的 `audioBase64`。單段檔案可省略段號和總段數。每個帳號暫存上限為 256 MiB。
3. 以回傳的 `commandId` 呼叫 `recording_import_status`。收齊前為 `uploading`，收齊後由 Mac 領取。匯入為 `done` 時，`result.meetingId` 和 `result.jobId` 指向這次建立的會議與工作。另看 `progress.result.state` 判斷轉錄進度。原 Mac 離線時會回報 `offline`。
4. 若回報 `needs_setup`，請在原 Mac 檢查轉錄服務與講者分離設定。逐字稿就緒後，`progress.result.url` 可開啟該場會議。重送相同請求不增加會議，變更同一段的內容會收到 `request_conflict`。
5. 驗證時只使用測試帳號與合成音訊。結束後確認會議已離會、排程已取消，並撤銷測試代理授權。

## 回歸測試

- 服務端執行 `MBOT_BROWSER_TESTS=1 pnpm -r test`、`pnpm -r typecheck` 和 `pnpm -r lint`。Chrome 測試使用本機頁面，覆蓋兩個平台的公告確認、收音時機、重連與回執重試。語音呼叫測試使用合成字幕事件。
- Mac 執行 `swift test --skip RealAudioTests`、Debug 簽章建置及 `python3 App/Tools/strings.py .build/xcode`。需外部設備或憑證的測試依環境略過。
- `MbotRelayLiveTests` 可搭配後端 `apps/api/scripts/mbot-live-agent.ts` 和新測試帳號執行。該套件的指令處理器採用測試替身。實際原音檢查另傳入測試帳號可讀的 `MBOT_AUDIO_ID`，單獨執行 `swift test --filter savesARecordedMeetingFromTheLiveBackend`。
