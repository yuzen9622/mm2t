# SDD-05　模型、轉錄、分群與文字產生

範圍 F003–004、F031–055、F065–071。對照 [模型目錄](../../macos/Sources/MM2TApp/CloudModels.swift)、[設定](../../macos/Sources/MM2TApp/Settings.swift)、[執行組裝](../../macos/Sources/MM2TApp/PipelineSetup.swift) 和 [模型來源](../../macos/Sources/MM2TLocal)。下表區分可選服務和執行時路由。供應商即時可用性、硬體速度及 Windows 等效性須實測。

## 服務與選項

|工作|Mac 基準|Windows 驗收|
|---|---|---|
|即時字幕|自動、支援即時的本機模型、四家自備服務。方案與自架只由自動模式組裝|使用選定語言、帳號與模型。自動模式按同一設定及可用性測路由，明選不得偷偷切至別家|
|會後轉錄|方案、前述四家、自架伺服器與六種離線選擇|每種服務測標點、詞彙、人名、起訖、分段與完整音檔。依下方會後轉錄表決定實際來源，未登入方案另驗本機可用性|
|自備語音型號|ElevenLabs Scribe v3 Live／v2 Realtime 與 v2／v3；Grok Realtime STT／Voice Transcribe 2.0；Soniox RT v6／Async v6；Azure Speech、MAI 2.5／2.0|即時和會後 ID 分開，舊設定缺值依目錄解碼。Azure 資源名必填，Grok 語音及文字共用同一帳號金鑰|
|摘要與助理|mm2t、Gemini、OpenAI、Claude、Grok、DeepSeek、Qwen、OpenAI 相容端點、Claude Code／Codex／Antigravity CLI|逐列核對 CloudModels 內所有型號；保留自選模型、Qwen 工作區、相容網址與手動測試，CLI 已安裝及登入分別驗|
|本機模型|Breeze-ASR-25、Whisper Base CPU、Parakeet TDT v3、Nemotron 3.5 Multilingual、Qwen3-ASR 1.7B Q8、Cohere Transcribe 2 2B Q8|按原本工作種類區分。先驗相同模型、可支援的格式及推論引擎；替代品顯示真實名稱、大小、限制與測試差異，不把會後模型假列為即時|
|翻譯|Apple Translation、Bergamot、Hy-MT2；會中與整理版分開|Apple 能力選用離線等效引擎，保持語言與資料邊界；無等效結果須列阻塞，不能自動送雲端|
|講者|本機 Nemotron 分群、ERes2NetV2 向量、本人與情境比對|本機辨識、學習、忘記、模型遷移及實際音訊評測逐一驗收；訂閱權限不取代本機選項|

### 即時字幕選單

依 [ModelsServicesView](../../macos/App/MM2T/Views/ModelsServicesView.swift#L271) 建立選單。選擇與會後轉錄獨立保存。

|使用者可選項目|實際行為|
|---|---|
|自動|依下表組裝候選，不把 mm2t 方案或自架伺服器列成獨立選項|
|本機模型|只取 captionModelChoices 內指定的即時模型，無法建立時提示，不轉雲端|
|ElevenLabs、Grok、Soniox、Microsoft|各列自備服務的即時型號，只建立明選服務。缺必要金鑰或端點即提示，不改用其他服務|

### 自動模式實際執行順序

依 [buildCaptions](../../macos/Sources/MM2TApp/PipelineSetup.swift#L223) 依序加入可用路由，第三順位最多一條。候選為空時提示字幕不可用，不中止錄音。

|順位|條件|加入的路由|
|---|---|---|
|1|hostedCaptionsAllowed 為真且有帳號 URL 與可取得的權杖|mm2t 方案|
|2|effectiveCaptionModel 可建立本機即時提供者|本機，不受方案開關限制|
|3a|允許方案、會後轉錄設定為 server、自架 URL 有效且讀取憑證未拋錯|自架串流，權杖可為空。已選此路徑就不加入 3b|
|3b|允許方案但 3a 條件不滿足|先查會後選定的自備語音服務，再依 ElevenLabs、Grok、Soniox、Microsoft 去重查找，只取第一個可用者|

hostedCaptionsAllowed 為假時自動模式只檢查第 2 順位。明選自備服務仍依其自身憑證驗證。此開關不代替對外送音的授權。即時停止後不再送串流音訊。封存後另建會後工作，先決定實際轉錄路徑，再依當時有效授權處理，不能沿用即時串流權限。

### 會後轉錄與延後 AI

依 [轉錄路徑](../../macos/Sources/MM2TApp/PipelineSetup.swift#L192) 和 [工作組裝](../../macos/Sources/MM2TApp/PipelineSetup.swift#L131)，語音與摘要服務獨立判定。以下假設分群等其他必要模型已就緒。未登入指缺少帳號服務 URL，或沒有可供該 URL 使用的帳號權杖。憑證讀取拋錯、已送出後斷線、配額不足分別走錯誤處理，不能直接套用未登入分支。

|會後轉錄條件|實際路徑與可見結果|
|---|---|
|一般會議選 mm2t，帳號 URL 與相符權杖齊全|採方案轉錄，保留同場識別。即使另有離線模型也不並送|
|一般會議選 mm2t，未登入，有可用本機模型|以已選的 localSpeechModel 建立本機轉錄器，保留 mm2t 偏好，標示本次實際為本機。完成逐字稿與分群，方案語音請求為零|
|一般會議選 mm2t，未登入，未選本機模型或無法建立轉錄器|保留錄音，佇列顯示 needsSetup，缺項為 transcriptionServiceNotConfigured(.mm2t)，會議停於 pending(next: .transcribe)。不呼叫供應者或擅自下載其他模型|
|帶 mbotAttendance 的 mm2t 轉錄|必須取得可綁定該出席的代管轉錄器，否則等待設定。即使可本機轉錄也不能代替此工作|
|其他明選服務|只依該服務設定建立轉錄器。缺必要條件時提示修復，不套用字幕自動路由或跨供應商重送|

若摘要也選 mm2t 且未登入，[本機轉錄完成](../../macos/Tests/MM2TAppTests/ProcessingTests.swift#L119) 後會議狀態為 completed，顯示「逐字稿已完成，AI 待登入」，保存 deferredAIStep = .inferNames，整理版、依人彙整及摘要留空。若另選已就緒的摘要服務，依其授權處理必要文字。未配置的其他必要服務仍列缺項。[沒有可用模型](../../macos/Tests/MM2TAppTests/ProcessingTests.swift#L246) 時，不能先標記逐字稿完成。

[登入或啟動時恢復帳號](../../macos/Tests/MM2TAppTests/ProcessingTests.swift#L143) 且 AI 就緒後，只續跑仍有延後標記的 AI 步驟，保留人工修文，不重傳音軌或重跑語音辨識。成功或手動重建成功即清標記，失敗保留標記及失敗步驟。

### 離線模型的生命週期

未選擇 → 已選擇並下載 → 驗證快照 → 可載入 → 使用中 → 釋放。下載錯誤顯示已完成大小、錯誤及重試。快照按引擎、模型、版本、必要檔案、雜湊、授權和架構管理。使用中不得移除。無網路且資料齊全時可直接載入。重新下載新版本須保留可用舊版到驗證完成。

候選執行路徑為可攜式 whisper.cpp、既有 GGML／GGUF 相容引擎及 [Windows ML／ONNX Runtime](https://learn.microsoft.com/en-us/windows/ai/new-windows-ml/overview)。每一模型分 CPU、可用 GPU、可用 NPU 量測，記錄實際執行提供者與是否回退。Core ML 編譯產物不能直接列入 Windows 模型清單。記錄轉換來源、算子、量化、音訊特徵、詞表、語言提示與解碼差異。只有經 Q12、Q13 驗收的組合可宣告支援。

### 語言、聲紋與路由

- [基本翻譯目標](../../macos/Sources/MM2TCore/CaptionTranslation.swift) 為繁中、簡中、韓、日、英、德、捷克語。Firefox 中文到其他非英文語種需測英文樞紐，繁中到簡中走轉換。英文原文、純數字及同語不做無意義處理。
- [擴充語言表](../../macos/Sources/MM2TCore/CaptionEngine.swift) 另含 fr、pt、es、tr、ru、ar、th、it、vi、ms、id、tl、hi、pl、nl、km、my、fa、gu、ur、te、mr、he、bn、ta、uk、bo、kk、mn、ug、yue。保留 lang: 識別及 fil／tl、繁簡映射。系統引擎動態清單須從對照機匯出並逐對驗證。介面語言、辨識語言、翻譯目標、助理回覆語言獨立。
- [現行 ERes2NetV2 參數](../../macos/Sources/MM2TDiarization/Thresholds.swift) 為自動命名 0.70、候選 0.36、本人 0.62、線上麥克風錨點 0.60。保留實際判定附加條件。替代向量空間另做校準；相同維度不足以判斷相容。只在模型身分、前處理與版本相容時共用向量。
- [分段處理](../../macos/Sources/MM2TCore/MeetingProcessingPipeline.swift) 各步成功才持久化。清理回音、檢測靜音、分軌辨識與分群、對齊、本人及人物解析，文字就緒後才做名字推測與各視圖。CPU／模型資源有競爭時排隊。未配置摘要來源仍需保留可讀文字。改名、重建、改寫後更新引用及索引，人工編輯以版本保護。
- 即時字幕和會後作業共用同場識別，方案授權、重疊分鐘、語言提示及 Soniox 握手需用受控服務與獲授權的實際串流雙測。切換服務後先取消舊任務，晚結果按版本丟棄。停止、重試和失敗清楚區分「未送出」「已送出待回覆」「已完成」避免重複成本。

發版證據依 [Q09–Q14](quality.md) 按每一工作與模型留原始評測、選擇理由與兩架構結果。禁止將開發中的本機 LLM 類別直接宣告為正式選單功能。

## 可重現的設定與邊界

- [AppSettings](../../macos/Sources/MM2TApp/Settings.swift) 初始為線上錄音、隱藏擷取開啟、即時字幕及翻譯關閉。開字幕後依上列選單與路由表驗收。會後另測方案已登入、未登入可本機處理、未登入須等待設定及 Mbot 出席限制。
- 本機字幕與會後模型分欄。Mac 的 Breeze 會後選擇在無字幕指定值時依支援度改用 Nemotron 或 Whisper CPU；字幕欄不得顯示 Breeze 正在做串流。Qwen、Cohere 分開驗會後服務。對不可用組合顯示實際限制。
- [ElevenLabs 會後](../../macos/Sources/MM2TProviders/ElevenLabsScribe.swift) 提示上限 100 個，每個預設最多 50 字。[即時](../../macos/Sources/MM2TProviders/ElevenLabsRealtime.swift) 上限 50 個、每個 20 字，前文最多 50 字。所有邊界測上限加一，確認過長、重複與無效詞不污染請求。已結束的字幕連線不回補中斷時遺失的即時音訊，會後使用原音。
- [即時字幕](../../macos/Sources/MM2TApp/LiveCaptions.swift) 只保留最近 200 個完成片段的顯示緩衝；段距以 2 秒分組，測第 201 段與界線兩側。顯示上限不得截短正式逐字稿。
- [會後進度](../../macos/Sources/MM2TCore/Meeting.swift#L585) 須能表達 transcribe、diarize、matchVoiceprints、align、inferNames、cleanTranscript、digestPerPerson、summarize。每步測 pending、failed、重開和完成。支援並行的工作依結果相依關係提交，晚到回覆不覆寫手動內容。
- 摘要預設有自動、重點、依主題、決議與待辦。自訂範本含穩定 ID、名稱與 Markdown。兩欄去空白後任一為空即不能儲存；新增或修改後選中該範本。不存在的 ID 回到自動。測自訂範本不改寫既有會議內容。
