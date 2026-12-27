# mm2t for Windows

目前已建立目錄與[完整移植規格](docs/README.md)，尚無可建置的 Windows 專案。實作前請先依 [TDD 規格](docs/11-tdd.md)建立失敗案例，再按[功能](docs/features.md)、[隱私](docs/privacy.md)與[品質](docs/quality.md)明細驗收。以下為現有目錄的預定用途。

| 目錄 | 功能 | 技術 |
| --- | --- | --- |
| `App/` | 主程式與使用者介面 | C#、.NET 10、WinUI 3 |
| `Sources/MM2T.Audio/` | 音訊擷取與回音消除 | C++、WASAPI、WebRTC AEC3 |
| `Sources/MM2T.Providers/` | 即時字幕、轉錄、翻譯 | 本機引擎、自架及雲端服務，依工作類型選擇 |
| `Sources/MM2T.Providers/` | 摘要與 AI 助理 | mm2t API、第三方 API、相容服務及 CLI |
| `Sources/MM2T.Storage/` | 本機儲存 | SQLite |
| `Tests/` | Windows 版測試 | 依受測模組安排 |

本機評測資料可放在 `windows/Evaluation/`，Git 會略過這個目錄。
