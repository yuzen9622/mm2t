# mm2t for Windows

目前只建立目錄，尚無可建置的 Windows 專案。以下是各目錄預計負責的功能。

| 目錄 | 功能 | 技術 |
| --- | --- | --- |
| `App/` | 主程式與使用者介面 | C#、.NET 10、WinUI 3 |
| `Sources/MM2T.Audio/` | 音訊擷取與回音消除 | C++、WASAPI、WebRTC AEC3 |
| `Sources/MM2T.Providers/` | 即時字幕 | WebSocket API |
| `Sources/MM2T.Providers/` | 逐字稿 | 雲端 API |
| `Sources/MM2T.Providers/` | 摘要與 AI 助理 | mm2t API、第三方 API |
| `Sources/MM2T.Storage/` | 本機儲存 | SQLite |
| `Tests/` | Windows 版測試 | 依受測模組安排 |

本機評測資料可放在 `windows/Evaluation/`，Git 會略過這個目錄。
