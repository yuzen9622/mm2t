# Mac 端來源與測試追溯索引

2026-12-20 依 development 的 03283e2 盤點 macos/App、macos/Sources 及 macos/Tests 內 430 個 Swift 檔案。前兩者 262 檔，測試目錄 168 檔，含支援工具。表內宣告數只計以 @Test 起始的原始碼宣告，合計 1384 處，含參數化、條件及實驗案例。這是可追查的來源清單，並非執行數或通過數。主要 Q 供移植分組；功能欄只列[功能表](features.md)直接引用該檔的組別。其他檔案保留作相關行為與輔助依賴的追查入口。

## 非 Swift 入口

- [主程式字串](../../macos/App/MM2T/Localizable.xcstrings) 共 957 鍵，[小工具](../../macos/App/Widget/Localizable.xcstrings) 14 鍵，[權限與 App 名稱](../../macos/App/MM2T/InfoPlist.xcstrings) 9 鍵。以現有鍵和插值為移植對照，保留繁中與英文，作業系統用語獨立調整。桌面及小工具共 971 鍵含 zh-Hant 目錄項，需另驗畫面。
- [Google Meet 擴充](../../macos/App/MM2T/MeetExtension/add-mbot.js) 與 [測試](../../macos/App/Tools/meet-extension.test.mjs)、[Swift 依賴](../../macos/Package.swift)、[AEC3](../../macos/App/Tools/build-aec3.sh)、[聲紋原生層](../../macos/App/Tools/speaker.cpp)、[CI](../../.github/workflows/ci.yml)、[發布](../../.github/workflows/release.yml)。
- 開發工具、測試支援、展示資料、評測跑器、低階平台配接與公開 UI 分開看。資料夾清單不證明每一項均為使用者可見功能。比對功能時先追到可用入口及授權條件，再查相應斷言。

## macos/App/MM2T

|檔案|功能表直接引用|
|---|---|
|[AppDelegate.swift](../../macos/App/MM2T/AppDelegate.swift)|—|
|[AssistantScenarioRunner.swift](../../macos/App/MM2T/AssistantScenarioRunner.swift)|—|
|[BackgroundSession.swift](../../macos/App/MM2T/BackgroundSession.swift)|—|

## macos/App/MM2T/Design

|檔案|功能表直接引用|
|---|---|
|[AccountAvatar.swift](../../macos/App/MM2T/Design/AccountAvatar.swift)|—|
|[AvatarCropEditor.swift](../../macos/App/MM2T/Design/AvatarCropEditor.swift)|F072|
|[Controls.swift](../../macos/App/MM2T/Design/Controls.swift)|—|
|[Dropdown.swift](../../macos/App/MM2T/Design/Dropdown.swift)|—|
|[FadingScrollView.swift](../../macos/App/MM2T/Design/FadingScrollView.swift)|—|
|[Icon.swift](../../macos/App/MM2T/Design/Icon.swift)|—|
|[PersonSigil.swift](../../macos/App/MM2T/Design/PersonSigil.swift)|—|
|[PlaybackGlass.swift](../../macos/App/MM2T/Design/PlaybackGlass.swift)|—|
|[SpeakerPortrait.swift](../../macos/App/MM2T/Design/SpeakerPortrait.swift)|—|
|[Tokens.swift](../../macos/App/MM2T/Design/Tokens.swift)|—|

## macos/App/MM2T

|檔案|功能表直接引用|
|---|---|
|[LiveLanguage.swift](../../macos/App/MM2T/LiveLanguage.swift)|—|
|[MCPBridge.swift](../../macos/App/MM2T/MCPBridge.swift)|F098|
|[MainApp.swift](../../macos/App/MM2T/MainApp.swift)|F007|
|[MeetingAudioReplay.swift](../../macos/App/MM2T/MeetingAudioReplay.swift)|—|
|[ReplayBenchmarkRunner.swift](../../macos/App/MM2T/ReplayBenchmarkRunner.swift)|—|
|[Updates.swift](../../macos/App/MM2T/Updates.swift)|F107|

## macos/App/MM2T/Views

|檔案|功能表直接引用|
|---|---|
|[AboutView.swift](../../macos/App/MM2T/Views/AboutView.swift)|F108|
|[AccountMenu.swift](../../macos/App/MM2T/Views/AccountMenu.swift)|—|
|[AccountSettings.swift](../../macos/App/MM2T/Views/AccountSettings.swift)|F102|
|[AssistantAnswer.swift](../../macos/App/MM2T/Views/AssistantAnswer.swift)|—|
|[AssistantCanvas.swift](../../macos/App/MM2T/Views/AssistantCanvas.swift)|—|
|[AssistantComposer.swift](../../macos/App/MM2T/Views/AssistantComposer.swift)|—|
|[AssistantCopy.swift](../../macos/App/MM2T/Views/AssistantCopy.swift)|—|
|[AssistantFilingCard.swift](../../macos/App/MM2T/Views/AssistantFilingCard.swift)|—|
|[AssistantMemoryView.swift](../../macos/App/MM2T/Views/AssistantMemoryView.swift)|—|
|[CaptionTranslationRow.swift](../../macos/App/MM2T/Views/CaptionTranslationRow.swift)|—|
|[CollabCapsuleRows.swift](../../macos/App/MM2T/Views/CollabCapsuleRows.swift)|F083|
|[CollabHostPage.swift](../../macos/App/MM2T/Views/CollabHostPage.swift)|—|
|[Copy.swift](../../macos/App/MM2T/Views/Copy.swift)|—|
|[ExportMenu.swift](../../macos/App/MM2T/Views/ExportMenu.swift)|F069|
|[FloatingContent.swift](../../macos/App/MM2T/Views/FloatingContent.swift)|F021|
|[FolderSidebar.swift](../../macos/App/MM2T/Views/FolderSidebar.swift)|F058|
|[HomeView.swift](../../macos/App/MM2T/Views/HomeView.swift)|F012|
|[InlineMeetingDocument.swift](../../macos/App/MM2T/Views/InlineMeetingDocument.swift)|—|
|[LiveMeetingComponents.swift](../../macos/App/MM2T/Views/LiveMeetingComponents.swift)|—|
|[LivePage.swift](../../macos/App/MM2T/Views/LivePage.swift)|F029|
|[LyricTranscript.swift](../../macos/App/MM2T/Views/LyricTranscript.swift)|—|
|[MainWindow.swift](../../macos/App/MM2T/Views/MainWindow.swift)|F005|
|[MbotAvatar.swift](../../macos/App/MM2T/Views/MbotAvatar.swift)|F095|
|[MbotConnectionsPage.swift](../../macos/App/MM2T/Views/MbotConnectionsPage.swift)|F088|
|[MbotLivePage.swift](../../macos/App/MM2T/Views/MbotLivePage.swift)|F090|
|[MbotSheet.swift](../../macos/App/MM2T/Views/MbotSheet.swift)|F089|
|[MeetingDetailView.swift](../../macos/App/MM2T/Views/MeetingDetailView.swift)|F061|
|[MeetingDocumentPage.swift](../../macos/App/MM2T/Views/MeetingDocumentPage.swift)|—|
|[MeetingListView.swift](../../macos/App/MM2T/Views/MeetingListView.swift)|F056|
|[MenuBar.swift](../../macos/App/MM2T/Views/MenuBar.swift)|F008|
|[ModelsServicesEditors.swift](../../macos/App/MM2T/Views/ModelsServicesEditors.swift)|—|
|[ModelsServicesView.swift](../../macos/App/MM2T/Views/ModelsServicesView.swift)|F041|
|[OnboardingGlow.swift](../../macos/App/MM2T/Views/OnboardingGlow.swift)|—|
|[OnboardingView.swift](../../macos/App/MM2T/Views/OnboardingView.swift)|F002|
|[PromptRulesView.swift](../../macos/App/MM2T/Views/PromptRulesView.swift)|F020|
|[SearchPalette.swift](../../macos/App/MM2T/Views/SearchPalette.swift)|—|
|[SearchPaletteCopy.swift](../../macos/App/MM2T/Views/SearchPaletteCopy.swift)|—|
|[SearchSnippet.swift](../../macos/App/MM2T/Views/SearchSnippet.swift)|—|
|[SettingsView.swift](../../macos/App/MM2T/Views/SettingsView.swift)|F006|
|[SpeakerPanel.swift](../../macos/App/MM2T/Views/SpeakerPanel.swift)|F070|
|[StorageSettings.swift](../../macos/App/MM2T/Views/StorageSettings.swift)|—|
|[TodoSection.swift](../../macos/App/MM2T/Views/TodoSection.swift)|F017|
|[TranscriptContent.swift](../../macos/App/MM2T/Views/TranscriptContent.swift)|F065|
|[VocabularyView.swift](../../macos/App/MM2T/Views/VocabularyView.swift)|F073|
|[VoiceprintsView.swift](../../macos/App/MM2T/Views/VoiceprintsView.swift)|—|
|[WordCloud.swift](../../macos/App/MM2T/Views/WordCloud.swift)|—|

## macos/App/MM2T/Windows

|檔案|功能表直接引用|
|---|---|
|[CaptionBar.swift](../../macos/App/MM2T/Windows/CaptionBar.swift)|F030|
|[FloatingPanel.swift](../../macos/App/MM2T/Windows/FloatingPanel.swift)|F022|
|[WindowSharing.swift](../../macos/App/MM2T/Windows/WindowSharing.swift)|F010|

## macos/App/Widget

|檔案|功能表直接引用|
|---|---|
|[UpcomingWidget.swift](../../macos/App/Widget/UpcomingWidget.swift)|F015|

## macos/Sources/MM2TApp

|檔案|功能表直接引用|
|---|---|
|[AppController.swift](../../macos/Sources/MM2TApp/AppController.swift)|—|
|[AssistantArchiveReview.swift](../../macos/Sources/MM2TApp/AssistantArchiveReview.swift)|—|
|[AssistantContext.swift](../../macos/Sources/MM2TApp/AssistantContext.swift)|—|
|[AssistantConversations.swift](../../macos/Sources/MM2TApp/AssistantConversations.swift)|F078|
|[AssistantEngine.swift](../../macos/Sources/MM2TApp/AssistantEngine.swift)|F075|
|[AssistantMarkdownBlocks.swift](../../macos/Sources/MM2TApp/AssistantMarkdownBlocks.swift)|—|
|[AssistantModel.swift](../../macos/Sources/MM2TApp/AssistantModel.swift)|F074|
|[AssistantPreferences.swift](../../macos/Sources/MM2TApp/AssistantPreferences.swift)|F079|
|[AssistantPresentation.swift](../../macos/Sources/MM2TApp/AssistantPresentation.swift)|F080|
|[AssistantTasks.swift](../../macos/Sources/MM2TApp/AssistantTasks.swift)|F076|
|[AvatarPhoto.swift](../../macos/Sources/MM2TApp/AvatarPhoto.swift)|—|
|[Calendars.swift](../../macos/Sources/MM2TApp/Calendars.swift)|—|
|[CaptionArrivals.swift](../../macos/Sources/MM2TApp/CaptionArrivals.swift)|—|
|[CaptionClusters.swift](../../macos/Sources/MM2TApp/CaptionClusters.swift)|—|
|[CaptionLines.swift](../../macos/Sources/MM2TApp/CaptionLines.swift)|—|
|[CaptionStream.swift](../../macos/Sources/MM2TApp/CaptionStream.swift)|F031|
|[CaptureController.swift](../../macos/Sources/MM2TApp/CaptureController.swift)|F023、F026|
|[CloudEndpoints.swift](../../macos/Sources/MM2TApp/CloudEndpoints.swift)|—|
|[CloudModels.swift](../../macos/Sources/MM2TApp/CloudModels.swift)|F036|
|[CloudSync.swift](../../macos/Sources/MM2TApp/CloudSync.swift)|F104|
|[CloudSyncDocument.swift](../../macos/Sources/MM2TApp/CloudSyncDocument.swift)|F105|
|[CollabAccount.swift](../../macos/Sources/MM2TApp/CollabAccount.swift)|F101|
|[CollabErrorMessage.swift](../../macos/Sources/MM2TApp/CollabErrorMessage.swift)|—|
|[CollabGeneration.swift](../../macos/Sources/MM2TApp/CollabGeneration.swift)|—|
|[CollabPendingEnds.swift](../../macos/Sources/MM2TApp/CollabPendingEnds.swift)|F086|
|[CollabSession.swift](../../macos/Sources/MM2TApp/CollabSession.swift)|F082|
|[Dashboard.swift](../../macos/Sources/MM2TApp/Dashboard.swift)|F011|
|[DesktopWidget.swift](../../macos/Sources/MM2TApp/DesktopWidget.swift)|—|
|[FolderOrganizer.swift](../../macos/Sources/MM2TApp/FolderOrganizer.swift)|F077|
|[KaraokeTiming.swift](../../macos/Sources/MM2TApp/KaraokeTiming.swift)|F063|
|[LinkedGoogleCalendar.swift](../../macos/Sources/MM2TApp/LinkedGoogleCalendar.swift)|F014|
|[LiveAssistant.swift](../../macos/Sources/MM2TApp/LiveAssistant.swift)|F081|
|[LiveCaptions.swift](../../macos/Sources/MM2TApp/LiveCaptions.swift)|—|
|[LiveRecordingProcessor.swift](../../macos/Sources/MM2TApp/LiveRecordingProcessor.swift)|F032|
|[LiveRoomAgent.swift](../../macos/Sources/MM2TApp/LiveRoomAgent.swift)|F085|
|[LiveTranscript.swift](../../macos/Sources/MM2TApp/LiveTranscript.swift)|—|
|[LiveTranscription.swift](../../macos/Sources/MM2TApp/LiveTranscription.swift)|F033|
|[LiveTranslation.swift](../../macos/Sources/MM2TApp/LiveTranslation.swift)|F034|
|[MCPConnections.swift](../../macos/Sources/MM2TApp/MCPConnections.swift)|F097|
|[MCPSetup.swift](../../macos/Sources/MM2TApp/MCPSetup.swift)|F096|
|[MbotActivity.swift](../../macos/Sources/MM2TApp/MbotActivity.swift)|F093|
|[MbotImports.swift](../../macos/Sources/MM2TApp/MbotImports.swift)|F094|
|[MbotLocalRead.swift](../../macos/Sources/MM2TApp/MbotLocalRead.swift)|F099|
|[MbotLocalSpeech.swift](../../macos/Sources/MM2TApp/MbotLocalSpeech.swift)|F091|
|[MbotPlanner.swift](../../macos/Sources/MM2TApp/MbotPlanner.swift)|F087|
|[MbotRecording.swift](../../macos/Sources/MM2TApp/MbotRecording.swift)|F100|
|[MbotRelay.swift](../../macos/Sources/MM2TApp/MbotRelay.swift)|F092|
|[MeetingDetailModel.swift](../../macos/Sources/MM2TApp/MeetingDetailModel.swift)|F067|
|[MeetingFolders.swift](../../macos/Sources/MM2TApp/MeetingFolders.swift)|F057|
|[MeetingListModel.swift](../../macos/Sources/MM2TApp/MeetingListModel.swift)|—|
|[MeetingMarkdown.swift](../../macos/Sources/MM2TApp/MeetingMarkdown.swift)|F066|
|[MeetingPresentation.swift](../../macos/Sources/MM2TApp/MeetingPresentation.swift)|F068|
|[NotchHover.swift](../../macos/Sources/MM2TApp/NotchHover.swift)|—|
|[OnboardingFlow.swift](../../macos/Sources/MM2TApp/OnboardingFlow.swift)|F001|
|[OnlineCalendars.swift](../../macos/Sources/MM2TApp/OnlineCalendars.swift)|F013|
|[PipelineSetup.swift](../../macos/Sources/MM2TApp/PipelineSetup.swift)|F037|
|[Playback.swift](../../macos/Sources/MM2TApp/Playback.swift)|F062|
|[ProcessingQueue.swift](../../macos/Sources/MM2TApp/ProcessingQueue.swift)|F054|
|[Recovery.swift](../../macos/Sources/MM2TApp/Recovery.swift)|F027|
|[Reminders.swift](../../macos/Sources/MM2TApp/Reminders.swift)|F018|
|[RoomAgentPlan.swift](../../macos/Sources/MM2TApp/RoomAgentPlan.swift)|—|
|[SearchIndexSync.swift](../../macos/Sources/MM2TApp/SearchIndexSync.swift)|—|
|[SearchPaletteModel.swift](../../macos/Sources/MM2TApp/SearchPaletteModel.swift)|F060|
|[Settings.swift](../../macos/Sources/MM2TApp/Settings.swift)|F035|
|[SetupModels.swift](../../macos/Sources/MM2TApp/SetupModels.swift)|F003|
|[StorageUsage.swift](../../macos/Sources/MM2TApp/StorageUsage.swift)|F106|
|[SystemBoundary.swift](../../macos/Sources/MM2TApp/SystemBoundary.swift)|—|
|[TodoStatus.swift](../../macos/Sources/MM2TApp/TodoStatus.swift)|F016|
|[VoiceEnrollment.swift](../../macos/Sources/MM2TApp/VoiceEnrollment.swift)|F004|
|[VoiceprintsModel.swift](../../macos/Sources/MM2TApp/VoiceprintsModel.swift)|F071|

## macos/Sources/MM2TCore

|檔案|功能表直接引用|
|---|---|
|[ActionDeadline.swift](../../macos/Sources/MM2TCore/ActionDeadline.swift)|—|
|[AgentEdit.swift](../../macos/Sources/MM2TCore/AgentEdit.swift)|—|
|[Alignment.swift](../../macos/Sources/MM2TCore/Alignment.swift)|—|
|[CaptionEngine.swift](../../macos/Sources/MM2TCore/CaptionEngine.swift)|F047|
|[CaptionTranslation.swift](../../macos/Sources/MM2TCore/CaptionTranslation.swift)|—|
|[CleanedParagraphs.swift](../../macos/Sources/MM2TCore/CleanedParagraphs.swift)|—|
|[CollabOp.swift](../../macos/Sources/MM2TCore/CollabOp.swift)|F084|
|[CollabPKCE.swift](../../macos/Sources/MM2TCore/CollabPKCE.swift)|—|
|[CollabPolicies.swift](../../macos/Sources/MM2TCore/CollabPolicies.swift)|—|
|[DetectionRules.swift](../../macos/Sources/MM2TCore/DetectionRules.swift)|F019|
|[Hotkey.swift](../../macos/Sources/MM2TCore/Hotkey.swift)|F009|
|[InterfaceLanguage.swift](../../macos/Sources/MM2TCore/InterfaceLanguage.swift)|—|
|[LLMStreaming.swift](../../macos/Sources/MM2TCore/LLMStreaming.swift)|—|
|[LiveTranscript.swift](../../macos/Sources/MM2TCore/LiveTranscript.swift)|—|
|[Meeting.swift](../../macos/Sources/MM2TCore/Meeting.swift)|—|
|[MeetingDetector.swift](../../macos/Sources/MM2TCore/MeetingDetector.swift)|—|
|[MeetingIndex.swift](../../macos/Sources/MM2TCore/MeetingIndex.swift)|F059|
|[MeetingLibrary.swift](../../macos/Sources/MM2TCore/MeetingLibrary.swift)|—|
|[MeetingProcessingPipeline.swift](../../macos/Sources/MM2TCore/MeetingProcessingPipeline.swift)|F053|
|[MeetingRenderer.swift](../../macos/Sources/MM2TCore/MeetingRenderer.swift)|—|
|[MeetingSearch.swift](../../macos/Sources/MM2TCore/MeetingSearch.swift)|—|
|[MeetingSpeakerTurn.swift](../../macos/Sources/MM2TCore/MeetingSpeakerTurn.swift)|—|
|[OutputRouteChanges.swift](../../macos/Sources/MM2TCore/OutputRouteChanges.swift)|—|
|[PlaybackTranscript.swift](../../macos/Sources/MM2TCore/PlaybackTranscript.swift)|—|
|[Primitives.swift](../../macos/Sources/MM2TCore/Primitives.swift)|—|
|[Providers.swift](../../macos/Sources/MM2TCore/Providers.swift)|—|
|[QuietSpeechBoundary.swift](../../macos/Sources/MM2TCore/QuietSpeechBoundary.swift)|—|
|[ReadAloud.swift](../../macos/Sources/MM2TCore/ReadAloud.swift)|—|
|[SourceCorrection.swift](../../macos/Sources/MM2TCore/SourceCorrection.swift)|—|
|[SpeakerAppearance.swift](../../macos/Sources/MM2TCore/SpeakerAppearance.swift)|—|
|[SpeakerEditing.swift](../../macos/Sources/MM2TCore/SpeakerEditing.swift)|—|
|[SpeakerGate.swift](../../macos/Sources/MM2TCore/SpeakerGate.swift)|—|
|[SpeakerWordDeletion.swift](../../macos/Sources/MM2TCore/SpeakerWordDeletion.swift)|—|
|[StreamingDiarization.swift](../../macos/Sources/MM2TCore/StreamingDiarization.swift)|—|
|[StreamingTranscription.swift](../../macos/Sources/MM2TCore/StreamingTranscription.swift)|—|
|[Subtitles.swift](../../macos/Sources/MM2TCore/Subtitles.swift)|—|
|[SummaryCitations.swift](../../macos/Sources/MM2TCore/SummaryCitations.swift)|—|
|[TraditionalChinese.swift](../../macos/Sources/MM2TCore/TraditionalChinese.swift)|F048|
|[TranscriptEditing.swift](../../macos/Sources/MM2TCore/TranscriptEditing.swift)|F064|
|[TranscriptionChain.swift](../../macos/Sources/MM2TCore/TranscriptionChain.swift)|—|
|[Vocabulary.swift](../../macos/Sources/MM2TCore/Vocabulary.swift)|—|
|[VoiceprintMigration.swift](../../macos/Sources/MM2TCore/VoiceprintMigration.swift)|F052|
|[VoiceprintStore.swift](../../macos/Sources/MM2TCore/VoiceprintStore.swift)|—|
|[WindowedStreamingTranscription.swift](../../macos/Sources/MM2TCore/WindowedStreamingTranscription.swift)|—|

## macos/Sources/MM2TDiarization

|檔案|功能表直接引用|
|---|---|
|[DiarizationModels.swift](../../macos/Sources/MM2TDiarization/DiarizationModels.swift)|—|
|[NemotronDiarizer.swift](../../macos/Sources/MM2TDiarization/NemotronDiarizer.swift)|F049|
|[NemotronStreamingSession.swift](../../macos/Sources/MM2TDiarization/NemotronStreamingSession.swift)|F050|
|[RemoteDiarizationGain.swift](../../macos/Sources/MM2TDiarization/RemoteDiarizationGain.swift)|—|
|[SpanAudioSource.swift](../../macos/Sources/MM2TDiarization/SpanAudioSource.swift)|—|
|[SpeakerTurns.swift](../../macos/Sources/MM2TDiarization/SpeakerTurns.swift)|—|
|[Thresholds.swift](../../macos/Sources/MM2TDiarization/Thresholds.swift)|—|
|[TrackAudio.swift](../../macos/Sources/MM2TDiarization/TrackAudio.swift)|—|
|[VoiceprintCache.swift](../../macos/Sources/MM2TDiarization/VoiceprintCache.swift)|—|
|[VoiceprintEmbedder.swift](../../macos/Sources/MM2TDiarization/VoiceprintEmbedder.swift)|F051|

## macos/Sources/MM2TLocal

|檔案|功能表直接引用|
|---|---|
|[AppleCaptionTranslator.swift](../../macos/Sources/MM2TLocal/AppleCaptionTranslator.swift)|—|
|[BergamotTranslator.swift](../../macos/Sources/MM2TLocal/BergamotTranslator.swift)|—|
|[CohereTranscription.swift](../../macos/Sources/MM2TLocal/CohereTranscription.swift)|F045|
|[Grammar.swift](../../macos/Sources/MM2TLocal/Grammar.swift)|—|
|[HyCaptionTranslator.swift](../../macos/Sources/MM2TLocal/HyCaptionTranslator.swift)|—|
|[HyTranslationModels.swift](../../macos/Sources/MM2TLocal/HyTranslationModels.swift)|—|
|[LocalLLM.swift](../../macos/Sources/MM2TLocal/LocalLLM.swift)|—|
|[LocalTranscription.swift](../../macos/Sources/MM2TLocal/LocalTranscription.swift)|—|
|[ModelSnapshot.swift](../../macos/Sources/MM2TLocal/ModelSnapshot.swift)|F046|
|[NvidiaTranscription.swift](../../macos/Sources/MM2TLocal/NvidiaTranscription.swift)|F043|
|[OfflineSuitability.swift](../../macos/Sources/MM2TLocal/OfflineSuitability.swift)|—|
|[PromptEcho.swift](../../macos/Sources/MM2TLocal/PromptEcho.swift)|—|
|[QwenASR.swift](../../macos/Sources/MM2TLocal/QwenASR.swift)|F044|
|[TaiwaneseTranscript.swift](../../macos/Sources/MM2TLocal/TaiwaneseTranscript.swift)|—|
|[TranslationModels.swift](../../macos/Sources/MM2TLocal/TranslationModels.swift)|—|
|[WhisperCpp.swift](../../macos/Sources/MM2TLocal/WhisperCpp.swift)|—|

## macos/Sources/MM2TProviders

|檔案|功能表直接引用|
|---|---|
|[AssistantGeneration.swift](../../macos/Sources/MM2TProviders/AssistantGeneration.swift)|—|
|[CLILanguageModel.swift](../../macos/Sources/MM2TProviders/CLILanguageModel.swift)|F042|
|[CleanedCheckpointStore.swift](../../macos/Sources/MM2TProviders/CleanedCheckpointStore.swift)|—|
|[CleanupBrief.swift](../../macos/Sources/MM2TProviders/CleanupBrief.swift)|—|
|[CloudEndpoint.swift](../../macos/Sources/MM2TProviders/CloudEndpoint.swift)|—|
|[CloudRealtime.swift](../../macos/Sources/MM2TProviders/CloudRealtime.swift)|—|
|[CloudTranscription.swift](../../macos/Sources/MM2TProviders/CloudTranscription.swift)|—|
|[CollabOpSender.swift](../../macos/Sources/MM2TProviders/CollabOpSender.swift)|—|
|[CollabService.swift](../../macos/Sources/MM2TProviders/CollabService.swift)|—|
|[Credentials.swift](../../macos/Sources/MM2TProviders/Credentials.swift)|F103|
|[DigestUpdates.swift](../../macos/Sources/MM2TProviders/DigestUpdates.swift)|—|
|[ElevenLabsRealtime.swift](../../macos/Sources/MM2TProviders/ElevenLabsRealtime.swift)|—|
|[ElevenLabsScribe.swift](../../macos/Sources/MM2TProviders/ElevenLabsScribe.swift)|—|
|[GeminiLLM.swift](../../macos/Sources/MM2TProviders/GeminiLLM.swift)|—|
|[HTTP.swift](../../macos/Sources/MM2TProviders/HTTP.swift)|—|
|[HostedAuthorization.swift](../../macos/Sources/MM2TProviders/HostedAuthorization.swift)|—|
|[HostedCaptions.swift](../../macos/Sources/MM2TProviders/HostedCaptions.swift)|F038|
|[HostedTranscription.swift](../../macos/Sources/MM2TProviders/HostedTranscription.swift)|F037|
|[LLMPrompts.swift](../../macos/Sources/MM2TProviders/LLMPrompts.swift)|F055|
|[LLMTasks.swift](../../macos/Sources/MM2TProviders/LLMTasks.swift)|—|
|[LiveLocalization.swift](../../macos/Sources/MM2TProviders/LiveLocalization.swift)|—|
|[OpenAICompatibleLLM.swift](../../macos/Sources/MM2TProviders/OpenAICompatibleLLM.swift)|F040|
|[ProviderError.swift](../../macos/Sources/MM2TProviders/ProviderError.swift)|—|
|[Secret.swift](../../macos/Sources/MM2TProviders/Secret.swift)|—|
|[SelfHostedTranscription.swift](../../macos/Sources/MM2TProviders/SelfHostedTranscription.swift)|F039|
|[StructuredResponseCache.swift](../../macos/Sources/MM2TProviders/StructuredResponseCache.swift)|—|
|[SummaryUpdates.swift](../../macos/Sources/MM2TProviders/SummaryUpdates.swift)|—|
|[TextStreaming.swift](../../macos/Sources/MM2TProviders/TextStreaming.swift)|—|

## macos/Sources/MM2TSystem

|檔案|功能表直接引用|
|---|---|
|[AEC3.swift](../../macos/Sources/MM2TSystem/AEC3.swift)|—|
|[AppOwnership.swift](../../macos/Sources/MM2TSystem/AppOwnership.swift)|—|
|[AudioLevel.swift](../../macos/Sources/MM2TSystem/AudioLevel.swift)|—|
|[AudioProcesses.swift](../../macos/Sources/MM2TSystem/AudioProcesses.swift)|—|
|[AudioRecorder.swift](../../macos/Sources/MM2TSystem/AudioRecorder.swift)|F023|
|[CaptureRing.swift](../../macos/Sources/MM2TSystem/CaptureRing.swift)|—|
|[CoreAudioObject.swift](../../macos/Sources/MM2TSystem/CoreAudioObject.swift)|—|
|[DeviceIO.swift](../../macos/Sources/MM2TSystem/DeviceIO.swift)|—|
|[EchoCanceller.swift](../../macos/Sources/MM2TSystem/EchoCanceller.swift)|—|
|[GlobalHotkey.swift](../../macos/Sources/MM2TSystem/GlobalHotkey.swift)|—|
|[Permissions.swift](../../macos/Sources/MM2TSystem/Permissions.swift)|—|
|[ProcessTap.swift](../../macos/Sources/MM2TSystem/ProcessTap.swift)|F023|
|[QuietCut.swift](../../macos/Sources/MM2TSystem/QuietCut.swift)|—|
|[RecordingImport.swift](../../macos/Sources/MM2TSystem/RecordingImport.swift)|F028|
|[RecordingManifest.swift](../../macos/Sources/MM2TSystem/RecordingManifest.swift)|—|
|[RecordingTimeline.swift](../../macos/Sources/MM2TSystem/RecordingTimeline.swift)|F025|
|[RouteAwareEchoCleaner.swift](../../macos/Sources/MM2TSystem/RouteAwareEchoCleaner.swift)|F024|
|[SignalAssembly.swift](../../macos/Sources/MM2TSystem/SignalAssembly.swift)|—|
|[SystemSignalMonitor.swift](../../macos/Sources/MM2TSystem/SystemSignalMonitor.swift)|—|
|[TrackBleed.swift](../../macos/Sources/MM2TSystem/TrackBleed.swift)|—|
|[TrackPipeline.swift](../../macos/Sources/MM2TSystem/TrackPipeline.swift)|—|
|[WAVFile.swift](../../macos/Sources/MM2TSystem/WAVFile.swift)|—|
|[WindowedFourierTransform.swift](../../macos/Sources/MM2TSystem/WindowedFourierTransform.swift)|—|

## macos/Sources/MM2TWidgetData

|檔案|功能表直接引用|
|---|---|
|[WidgetAgenda.swift](../../macos/Sources/MM2TWidgetData/WidgetAgenda.swift)|—|
|[WidgetSnapshot.swift](../../macos/Sources/MM2TWidgetData/WidgetSnapshot.swift)|—|

## macos/Tests/MM2TAppTests

|檔案|宣告數|主要品質組|功能表直接引用|
|---|---:|---|---|
|[AssistantArchiveLiveTests.swift](../../macos/Tests/MM2TAppTests/AssistantArchiveLiveTests.swift)|1|Q17|—|
|[AssistantFixtureTests.swift](../../macos/Tests/MM2TAppTests/AssistantFixtureTests.swift)|1|Q17|—|
|[AssistantMemoryTests.swift](../../macos/Tests/MM2TAppTests/AssistantMemoryTests.swift)|9|Q17|F078、F079|
|[AssistantReplyLanguageTests.swift](../../macos/Tests/MM2TAppTests/AssistantReplyLanguageTests.swift)|1|Q17|F080|
|[AssistantRetrievalTests.swift](../../macos/Tests/MM2TAppTests/AssistantRetrievalTests.swift)|5|Q17|F075|
|[AssistantTasksTests.swift](../../macos/Tests/MM2TAppTests/AssistantTasksTests.swift)|5|Q17|F076|
|[AssistantTests.swift](../../macos/Tests/MM2TAppTests/AssistantTests.swift)|20|Q17|F074|
|[AvatarCropTests.swift](../../macos/Tests/MM2TAppTests/AvatarCropTests.swift)|3|Q13|F072|
|[BreezeCutComparisonTests.swift](../../macos/Tests/MM2TAppTests/BreezeCutComparisonTests.swift)|2|Q12|—|
|[BreezeFinishBenchmark.swift](../../macos/Tests/MM2TAppTests/BreezeFinishBenchmark.swift)|1|Q12|—|
|[CalendarTests.swift](../../macos/Tests/MM2TAppTests/CalendarTests.swift)|19|Q04|F012、F014|
|[CaptionEngineTests.swift](../../macos/Tests/MM2TAppTests/CaptionEngineTests.swift)|4|Q10|F047|
|[CaptionLinesTests.swift](../../macos/Tests/MM2TAppTests/CaptionLinesTests.swift)|10|Q09|F030|
|[CaptureTests.swift](../../macos/Tests/MM2TAppTests/CaptureTests.swift)|32|Q06|F008、F021、F022、F026|
|[CloudServiceSelectionTests.swift](../../macos/Tests/MM2TAppTests/CloudServiceSelectionTests.swift)|5|Q11|F035|
|[CloudSyncLiveE2ETests.swift](../../macos/Tests/MM2TAppTests/CloudSyncLiveE2ETests.swift)|1|Q22|—|
|[CloudSyncTests.swift](../../macos/Tests/MM2TAppTests/CloudSyncTests.swift)|29|Q22|F058、F104、F105|
|[CollabLiveE2ETests.swift](../../macos/Tests/MM2TAppTests/CollabLiveE2ETests.swift)|1|Q18|—|
|[CollabSessionTests.swift](../../macos/Tests/MM2TAppTests/CollabSessionTests.swift)|65|Q18|F082、F101|
|[CollabWhiteboardTests.swift](../../macos/Tests/MM2TAppTests/CollabWhiteboardTests.swift)|2|Q18|F083|
|[DashboardTests.swift](../../macos/Tests/MM2TAppTests/DashboardTests.swift)|14|Q04|F011|
|[DemoLibraryTests.swift](../../macos/Tests/MM2TAppTests/DemoLibraryTests.swift)|1|Q15|—|
|[DesktopWidgetTests.swift](../../macos/Tests/MM2TAppTests/DesktopWidgetTests.swift)|3|Q03|—|
|[GoogleOAuthTests.swift](../../macos/Tests/MM2TAppTests/GoogleOAuthTests.swift)|17|Q04|F013|
|[HostedCaptionStreamTests.swift](../../macos/Tests/MM2TAppTests/HostedCaptionStreamTests.swift)|8|Q09|F031|
|[KaraokeTimingTests.swift](../../macos/Tests/MM2TAppTests/KaraokeTimingTests.swift)|6|Q16|F063|
|[LLMBackendTests.swift](../../macos/Tests/MM2TAppTests/LLMBackendTests.swift)|5|Q11|F041|
|[LiveAssistantTests.swift](../../macos/Tests/MM2TAppTests/LiveAssistantTests.swift)|7|Q17|F081|
|[LiveCaptionsTests.swift](../../macos/Tests/MM2TAppTests/LiveCaptionsTests.swift)|29|Q09|—|
|[LiveCheckpointSchedulingTests.swift](../../macos/Tests/MM2TAppTests/LiveCheckpointSchedulingTests.swift)|10|Q09|F032|
|[LiveEchoAlignmentTests.swift](../../macos/Tests/MM2TAppTests/LiveEchoAlignmentTests.swift)|7|Q07|—|
|[LiveRecordingProcessingTests.swift](../../macos/Tests/MM2TAppTests/LiveRecordingProcessingTests.swift)|5|Q09|—|
|[LiveRoomAgentTests.swift](../../macos/Tests/MM2TAppTests/LiveRoomAgentTests.swift)|6|Q18|F085|
|[LiveSpeakerReplayTests.swift](../../macos/Tests/MM2TAppTests/LiveSpeakerReplayTests.swift)|1|Q13|—|
|[LiveTranscriptTests.swift](../../macos/Tests/MM2TAppTests/LiveTranscriptTests.swift)|57|Q09|F029|
|[LiveTranscriptionTests.swift](../../macos/Tests/MM2TAppTests/LiveTranscriptionTests.swift)|15|Q09|F033|
|[LiveTranslationTests.swift](../../macos/Tests/MM2TAppTests/LiveTranslationTests.swift)|27|Q10|F034|
|[MCPConnectionsTests.swift](../../macos/Tests/MM2TAppTests/MCPConnectionsTests.swift)|26|Q20|F096、F097|
|[MbotActivityTests.swift](../../macos/Tests/MM2TAppTests/MbotActivityTests.swift)|2|Q19|F093、F095|
|[MbotDecisionSourcesTests.swift](../../macos/Tests/MM2TAppTests/MbotDecisionSourcesTests.swift)|1|Q19|—|
|[MbotIdentityTests.swift](../../macos/Tests/MM2TAppTests/MbotIdentityTests.swift)|2|Q19|F088|
|[MbotImportTests.swift](../../macos/Tests/MM2TAppTests/MbotImportTests.swift)|1|Q19|F094|
|[MbotPlannerTests.swift](../../macos/Tests/MM2TAppTests/MbotPlannerTests.swift)|22|Q19|F087、F089|
|[MbotPrivateTests.swift](../../macos/Tests/MM2TAppTests/MbotPrivateTests.swift)|2|Q19|F092|
|[MbotRelayLiveTests.swift](../../macos/Tests/MM2TAppTests/MbotRelayLiveTests.swift)|8|Q20|—|
|[MbotRelayTests.swift](../../macos/Tests/MM2TAppTests/MbotRelayTests.swift)|18|Q20|F090、F091、F098、F099、F100|
|[MeetingDeepLinkTests.swift](../../macos/Tests/MM2TAppTests/MeetingDeepLinkTests.swift)|4|Q03|F005|
|[MeetingDurationTests.swift](../../macos/Tests/MM2TAppTests/MeetingDurationTests.swift)|1|Q16|F056|
|[MeetingFoldersTests.swift](../../macos/Tests/MM2TAppTests/MeetingFoldersTests.swift)|0|Q15|F057、F077|
|[ModelsServicesWiringTests.swift](../../macos/Tests/MM2TAppTests/ModelsServicesWiringTests.swift)|1|Q11|F002|
|[OfflineModeTests.swift](../../macos/Tests/MM2TAppTests/OfflineModeTests.swift)|11|Q12|F003|
|[OnboardingFlowTests.swift](../../macos/Tests/MM2TAppTests/OnboardingFlowTests.swift)|23|Q01|F001|
|[OpenAIModelChoicesTests.swift](../../macos/Tests/MM2TAppTests/OpenAIModelChoicesTests.swift)|2|Q11|—|
|[PlaybackAudioTests.swift](../../macos/Tests/MM2TAppTests/PlaybackAudioTests.swift)|6|Q16|F062|
|[PreparedQueueTests.swift](../../macos/Tests/MM2TAppTests/PreparedQueueTests.swift)|3|Q14|—|
|[ProcessingTests.swift](../../macos/Tests/MM2TAppTests/ProcessingTests.swift)|24|Q14|F037、F054|
|[PromptRuleTests.swift](../../macos/Tests/MM2TAppTests/PromptRuleTests.swift)|9|Q06|F020|
|[RecordShortcutTests.swift](../../macos/Tests/MM2TAppTests/RecordShortcutTests.swift)|2|Q03|—|
|[RecoveryTests.swift](../../macos/Tests/MM2TAppTests/RecoveryTests.swift)|4|Q08|F027|
|[RemindersTests.swift](../../macos/Tests/MM2TAppTests/RemindersTests.swift)|19|Q05|F017、F018|
|[SearchPaletteTests.swift](../../macos/Tests/MM2TAppTests/SearchPaletteTests.swift)|9|Q15|F060|
|[ServerConnectionTests.swift](../../macos/Tests/MM2TAppTests/ServerConnectionTests.swift)|2|Q11|—|
|[ServiceMigrationTests.swift](../../macos/Tests/MM2TAppTests/ServiceMigrationTests.swift)|6|Q11|—|
|[StorageUsageTests.swift](../../macos/Tests/MM2TAppTests/StorageUsageTests.swift)|5|Q21|F106|
|[SummaryCitationTests.swift](../../macos/Tests/MM2TAppTests/SummaryCitationTests.swift)|2|Q14|F067|
|[Support.swift](../../macos/Tests/MM2TAppTests/Support.swift)|0|Q01|—|
|[TargetVoiceReplay.swift](../../macos/Tests/MM2TAppTests/TargetVoiceReplay.swift)|3|Q13|—|
|[TermPropagationTests.swift](../../macos/Tests/MM2TAppTests/TermPropagationTests.swift)|11|Q14|F065|
|[ViewModelTests.swift](../../macos/Tests/MM2TAppTests/ViewModelTests.swift)|27|Q02|F006|
|[VocabularyBatchTests.swift](../../macos/Tests/MM2TAppTests/VocabularyBatchTests.swift)|2|Q15|F073|
|[VoiceEnrollmentTests.swift](../../macos/Tests/MM2TAppTests/VoiceEnrollmentTests.swift)|5|Q01|F004|
|[WhisperCPUIntegrationTests.swift](../../macos/Tests/MM2TAppTests/WhisperCPUIntegrationTests.swift)|1|Q12|—|

## macos/Tests/MM2TCoreTests

|檔案|宣告數|主要品質組|功能表直接引用|
|---|---:|---|---|
|[ActionDeadlineTests.swift](../../macos/Tests/MM2TCoreTests/ActionDeadlineTests.swift)|3|Q05|F016|
|[AlignmentTests.swift](../../macos/Tests/MM2TCoreTests/AlignmentTests.swift)|12|Q16|—|
|[CaptionLanguageTests.swift](../../macos/Tests/MM2TCoreTests/CaptionLanguageTests.swift)|12|Q10|—|
|[CollabPKCETests.swift](../../macos/Tests/MM2TCoreTests/CollabPKCETests.swift)|1|Q21|—|
|[CollabTests.swift](../../macos/Tests/MM2TCoreTests/CollabTests.swift)|13|Q18|F084|
|[DetectionRulesTests.swift](../../macos/Tests/MM2TCoreTests/DetectionRulesTests.swift)|15|Q06|F019|
|[Fixtures.swift](../../macos/Tests/MM2TCoreTests/Fixtures.swift)|0|Q15|—|
|[HotkeyTests.swift](../../macos/Tests/MM2TCoreTests/HotkeyTests.swift)|13|Q03|F009|
|[MbotCorrectionTests.swift](../../macos/Tests/MM2TCoreTests/MbotCorrectionTests.swift)|2|Q20|—|
|[MeetIdentityTests.swift](../../macos/Tests/MM2TCoreTests/MeetIdentityTests.swift)|6|Q19|—|
|[MeetingDetectorTests.swift](../../macos/Tests/MM2TCoreTests/MeetingDetectorTests.swift)|4|Q06|—|
|[MeetingIndexTests.swift](../../macos/Tests/MM2TCoreTests/MeetingIndexTests.swift)|8|Q15|F059|
|[MeetingLibraryTests.swift](../../macos/Tests/MM2TCoreTests/MeetingLibraryTests.swift)|4|Q15|F066|
|[MeetingRendererTests.swift](../../macos/Tests/MM2TCoreTests/MeetingRendererTests.swift)|4|Q16|F061、F069|
|[PipelineTests.swift](../../macos/Tests/MM2TCoreTests/PipelineTests.swift)|14|Q14|F053|
|[RoomRecordingTests.swift](../../macos/Tests/MM2TCoreTests/RoomRecordingTests.swift)|11|Q18|—|
|[SharedRoomCallTests.swift](../../macos/Tests/MM2TCoreTests/SharedRoomCallTests.swift)|12|Q18|—|
|[SpeakerEditingTests.swift](../../macos/Tests/MM2TCoreTests/SpeakerEditingTests.swift)|14|Q13|F070|
|[SpeakerGateTests.swift](../../macos/Tests/MM2TCoreTests/SpeakerGateTests.swift)|32|Q13|—|
|[SpeakerSourceTests.swift](../../macos/Tests/MM2TCoreTests/SpeakerSourceTests.swift)|17|Q13|—|
|[SpeakerWordDeletionTests.swift](../../macos/Tests/MM2TCoreTests/SpeakerWordDeletionTests.swift)|5|Q13|—|
|[TraditionalChineseTests.swift](../../macos/Tests/MM2TCoreTests/TraditionalChineseTests.swift)|3|Q12|—|
|[TranscriptEditingTests.swift](../../macos/Tests/MM2TCoreTests/TranscriptEditingTests.swift)|18|Q16|F064|
|[TranscriptionChainTests.swift](../../macos/Tests/MM2TCoreTests/TranscriptionChainTests.swift)|4|Q11|—|
|[VoiceLearningTests.swift](../../macos/Tests/MM2TCoreTests/VoiceLearningTests.swift)|7|Q13|F071|
|[VoiceprintMigrationTests.swift](../../macos/Tests/MM2TCoreTests/VoiceprintMigrationTests.swift)|9|Q13|F052|
|[VoiceprintStoreTests.swift](../../macos/Tests/MM2TCoreTests/VoiceprintStoreTests.swift)|4|Q13|F051|
|[WindowedStreamingTranscriptionTests.swift](../../macos/Tests/MM2TCoreTests/WindowedStreamingTranscriptionTests.swift)|10|Q09|—|

## macos/Tests/MM2TDiarizationTests

|檔案|宣告數|主要品質組|功能表直接引用|
|---|---:|---|---|
|[EvaluationData.swift](../../macos/Tests/MM2TDiarizationTests/EvaluationData.swift)|0|Q13|—|
|[ModelAvailabilityTests.swift](../../macos/Tests/MM2TDiarizationTests/ModelAvailabilityTests.swift)|6|Q13|—|
|[RealAudioTests.swift](../../macos/Tests/MM2TDiarizationTests/RealAudioTests.swift)|3|Q13|F049|
|[RemoteDiarizationGainTests.swift](../../macos/Tests/MM2TDiarizationTests/RemoteDiarizationGainTests.swift)|2|Q13|—|
|[SpeakerGateEvaluation.swift](../../macos/Tests/MM2TDiarizationTests/SpeakerGateEvaluation.swift)|4|Q13|—|
|[SpeakerTurnsTests.swift](../../macos/Tests/MM2TDiarizationTests/SpeakerTurnsTests.swift)|7|Q13|—|
|[StreamingDiarizationTests.swift](../../macos/Tests/MM2TDiarizationTests/StreamingDiarizationTests.swift)|4|Q13|F050|
|[StreamingPerformanceTests.swift](../../macos/Tests/MM2TDiarizationTests/StreamingPerformanceTests.swift)|1|Q13|—|
|[Support.swift](../../macos/Tests/MM2TDiarizationTests/Support.swift)|0|Q13|—|
|[TrackAudioTests.swift](../../macos/Tests/MM2TDiarizationTests/TrackAudioTests.swift)|4|Q07|—|
|[VoiceprintCacheTests.swift](../../macos/Tests/MM2TDiarizationTests/VoiceprintCacheTests.swift)|4|Q13|—|

## macos/Tests/MM2TLocalTests

|檔案|宣告數|主要品質組|功能表直接引用|
|---|---:|---|---|
|[AssistantGrammarTests.swift](../../macos/Tests/MM2TLocalTests/AssistantGrammarTests.swift)|2|Q17|—|
|[CohereTranscriptionTests.swift](../../macos/Tests/MM2TLocalTests/CohereTranscriptionTests.swift)|2|Q12|F045|
|[ExperimentalSeparatedRecognition.swift](../../macos/Tests/MM2TLocalTests/ExperimentalSeparatedRecognition.swift)|1|Q12|—|
|[HyTranslationTests.swift](../../macos/Tests/MM2TLocalTests/HyTranslationTests.swift)|2|Q10|—|
|[LocalProviderTests.swift](../../macos/Tests/MM2TLocalTests/LocalProviderTests.swift)|6|Q12|—|
|[ModelSnapshotTests.swift](../../macos/Tests/MM2TLocalTests/ModelSnapshotTests.swift)|5|Q12|F046|
|[QwenASRTests.swift](../../macos/Tests/MM2TLocalTests/QwenASRTests.swift)|4|Q12|F044|
|[RealModelTests.swift](../../macos/Tests/MM2TLocalTests/RealModelTests.swift)|4|Q12|F043|
|[SpeechComparisonTests.swift](../../macos/Tests/MM2TLocalTests/SpeechComparisonTests.swift)|4|Q12|—|
|[Support.swift](../../macos/Tests/MM2TLocalTests/Support.swift)|0|Q12|—|
|[TaiwaneseTranscriptTests.swift](../../macos/Tests/MM2TLocalTests/TaiwaneseTranscriptTests.swift)|1|Q12|F048|
|[TranscriptComparisonControls.swift](../../macos/Tests/MM2TLocalTests/TranscriptComparisonControls.swift)|1|Q12|—|
|[TranslationModelTests.swift](../../macos/Tests/MM2TLocalTests/TranslationModelTests.swift)|10|Q10|F068|
|[VocabularyReplayTests.swift](../../macos/Tests/MM2TLocalTests/VocabularyReplayTests.swift)|1|Q12|—|
|[WhisperCPUTests.swift](../../macos/Tests/MM2TLocalTests/WhisperCPUTests.swift)|6|Q12|—|

## macos/Tests/MM2TProvidersTests

|檔案|宣告數|主要品質組|功能表直接引用|
|---|---:|---|---|
|[AssistantCLITests.swift](../../macos/Tests/MM2TProvidersTests/AssistantCLITests.swift)|1|Q11|F042|
|[AudioUploadTests.swift](../../macos/Tests/MM2TProvidersTests/AudioUploadTests.swift)|2|Q11|—|
|[CleanupBriefTests.swift](../../macos/Tests/MM2TProvidersTests/CleanupBriefTests.swift)|11|Q14|—|
|[CleanupEvalTests.swift](../../macos/Tests/MM2TProvidersTests/CleanupEvalTests.swift)|1|Q14|—|
|[CloudSpeechTests.swift](../../macos/Tests/MM2TProvidersTests/CloudSpeechTests.swift)|8|Q11|F036|
|[CollabOpSenderTests.swift](../../macos/Tests/MM2TProvidersTests/CollabOpSenderTests.swift)|5|Q18|F086|
|[CollabServiceTests.swift](../../macos/Tests/MM2TProvidersTests/CollabServiceTests.swift)|18|Q18|—|
|[CredentialStoreMigrationTests.swift](../../macos/Tests/MM2TProvidersTests/CredentialStoreMigrationTests.swift)|6|Q21|—|
|[DigestNormalizationTests.swift](../../macos/Tests/MM2TProvidersTests/DigestNormalizationTests.swift)|2|Q14|—|
|[DigestUpdateTests.swift](../../macos/Tests/MM2TProvidersTests/DigestUpdateTests.swift)|9|Q14|—|
|[ElevenLabsRealtimeTests.swift](../../macos/Tests/MM2TProvidersTests/ElevenLabsRealtimeTests.swift)|9|Q09|—|
|[ElevenLabsScribeTests.swift](../../macos/Tests/MM2TProvidersTests/ElevenLabsScribeTests.swift)|13|Q11|—|
|[GeminiLLMTests.swift](../../macos/Tests/MM2TProvidersTests/GeminiLLMTests.swift)|42|Q11|—|
|[GenerationSnapshotTests.swift](../../macos/Tests/MM2TProvidersTests/GenerationSnapshotTests.swift)|2|Q14|—|
|[HostedCaptionsTests.swift](../../macos/Tests/MM2TProvidersTests/HostedCaptionsTests.swift)|8|Q11|F038|
|[HostedPlanProviderTests.swift](../../macos/Tests/MM2TProvidersTests/HostedPlanProviderTests.swift)|2|Q11|F102|
|[HostedTranscriptionTests.swift](../../macos/Tests/MM2TProvidersTests/HostedTranscriptionTests.swift)|29|Q11|F037|
|[KeychainCredentialStoreTests.swift](../../macos/Tests/MM2TProvidersTests/KeychainCredentialStoreTests.swift)|3|Q21|F103|
|[LLMPromptsTests.swift](../../macos/Tests/MM2TProvidersTests/LLMPromptsTests.swift)|10|Q14|—|
|[LLMRecordingCacheTests.swift](../../macos/Tests/MM2TProvidersTests/LLMRecordingCacheTests.swift)|8|Q14|—|
|[LiveSmokeTests.swift](../../macos/Tests/MM2TProvidersTests/LiveSmokeTests.swift)|3|Q11|—|
|[OpenAICompatibleLLMTests.swift](../../macos/Tests/MM2TProvidersTests/OpenAICompatibleLLMTests.swift)|20|Q11|F040|
|[SelfHostedTranscriptionTests.swift](../../macos/Tests/MM2TProvidersTests/SelfHostedTranscriptionTests.swift)|9|Q11|F039|
|[StructuredResponseCacheTests.swift](../../macos/Tests/MM2TProvidersTests/StructuredResponseCacheTests.swift)|5|Q14|—|
|[SummaryFidelityTests.swift](../../macos/Tests/MM2TProvidersTests/SummaryFidelityTests.swift)|5|Q14|F055|
|[SummaryNormalizationTests.swift](../../macos/Tests/MM2TProvidersTests/SummaryNormalizationTests.swift)|11|Q14|—|
|[SummaryUpdateTests.swift](../../macos/Tests/MM2TProvidersTests/SummaryUpdateTests.swift)|6|Q14|—|
|[Support.swift](../../macos/Tests/MM2TProvidersTests/Support.swift)|0|Q11|—|
|[TextStreamingTests.swift](../../macos/Tests/MM2TProvidersTests/TextStreamingTests.swift)|8|Q11|—|
|[TranscriptionContractTests.swift](../../macos/Tests/MM2TProvidersTests/TranscriptionContractTests.swift)|7|Q11|—|
|[WholeMeetingTests.swift](../../macos/Tests/MM2TProvidersTests/WholeMeetingTests.swift)|8|Q14|—|

## macos/Tests/MM2TSystemTests

|檔案|宣告數|主要品質組|功能表直接引用|
|---|---:|---|---|
|[CaptionTrackTests.swift](../../macos/Tests/MM2TSystemTests/CaptionTrackTests.swift)|2|Q09|—|
|[EchoCancellerTests.swift](../../macos/Tests/MM2TSystemTests/EchoCancellerTests.swift)|16|Q07|F024|
|[FileTests.swift](../../macos/Tests/MM2TSystemTests/FileTests.swift)|9|Q08|F028|
|[OutputRouteChangeTests.swift](../../macos/Tests/MM2TSystemTests/OutputRouteChangeTests.swift)|2|Q07|—|
|[PhysicalEchoRegressionTests.swift](../../macos/Tests/MM2TSystemTests/PhysicalEchoRegressionTests.swift)|3|Q07|—|
|[ProcessTapTests.swift](../../macos/Tests/MM2TSystemTests/ProcessTapTests.swift)|11|Q07|F023|
|[SignalTests.swift](../../macos/Tests/MM2TSystemTests/SignalTests.swift)|9|Q07|—|
|[TimelineTests.swift](../../macos/Tests/MM2TSystemTests/TimelineTests.swift)|9|Q07|F025|
|[TrackBleedTests.swift](../../macos/Tests/MM2TSystemTests/TrackBleedTests.swift)|1|Q07|—|
|[TrackPipelineTests.swift](../../macos/Tests/MM2TSystemTests/TrackPipelineTests.swift)|4|Q07|F023|

## macos/Tests/MM2TWidgetDataTests

|檔案|宣告數|主要品質組|功能表直接引用|
|---|---:|---|---|
|[WidgetDataTests.swift](../../macos/Tests/MM2TWidgetDataTests/WidgetDataTests.swift)|8|Q03|F015|
