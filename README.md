
<div align="center">
  <img src="docs/assets/icon.png" alt="mm2t" width="128"/>

  <h1>mm2t</h1>

  <p>
    <a href="https://github.com/yuzen9622/mm2t/actions/workflows/ci.yml?query=branch%3Adevelopment"><img src="https://img.shields.io/github/actions/workflow/status/yuzen9622/mm2t/ci.yml?branch=development&amp;label=CI%20(development)" alt="Development branch CI"/></a>
    <a href="https://github.com/yuzen9622/mm2t/releases/latest"><img src="https://img.shields.io/github/v/release/yuzen9622/mm2t" alt="Latest release"/></a>
    <a href="#installation"><img src="https://img.shields.io/badge/macOS-14.2%2B-555555" alt="macOS 14.2+"/></a>
    <a href="LICENSE"><img src="https://img.shields.io/badge/license-AGPL--3.0-blue" alt="AGPL-3.0"/></a>
  </p>

  <p><a href="README.md">English</a> · <a href="README.zh-TW.md">繁體中文</a></p>

  <p><strong>Focus on the conversation. Let mm2t take the notes.</strong></p>

  <p>A meeting recorder that lives in your Mac's menu bar. Follow live captions during a meeting and review a speaker-labeled transcript and summary afterward. Sign in for a free cloud allowance, or host a collaboration room with Standard or Pro.</p>

  <p>
    <a href="https://github.com/yuzen9622/mm2t/releases/latest"><strong>Download mm2t</strong></a>
    &nbsp;·&nbsp; macOS 14.2 or later &nbsp;·&nbsp; Free app download · Open source
  </p>
</div>

<p align="center">
  <img src="docs/assets/en/hero.gif" alt="Confirming speaker names and viewing a meeting summary in mm2t" width="880"/>
</p>

## No extra guests in your meeting

mm2t records directly on your Mac. No bot joins the meeting, and no screen video is recorded. It supports Google Meet, Microsoft Teams, Zoom, and Webex. When a meeting starts, a prompt at the top of your screen asks whether to record; when it ends, recording stops automatically after a short countdown.

When presenting, turn on **Hide mm2t from screen sharing and screenshots** in privacy settings to keep app windows out of your screen share.

<p align="center">
  <img src="docs/assets/en/feature-recording-capsule.png" alt="A prompt when a Zoom meeting is detected, and a countdown when the meeting ends" width="720"/>
</p>

## Collaborate during a meeting

Standard and Pro subscribers can start a room from the recording controls and copy the link for participants. Give a spoken AI command or accept a suggestion from the live captions to create a shared whiteboard, timeline, task list, or document. Afterward, open the saved meeting to return to the host page.

## Know who said every word

In-person recordings use your microphone. Online recordings keep your microphone and the other side of the call on separate tracks. Speaker identification then runs locally on your Mac. When you name a speaker, you can save their voiceprint so mm2t can recognize them in future meetings.

<p align="center">
  <img src="docs/assets/en/feature-speakers.png" alt="A transcript with named speakers" width="880"/>
</p>

Everyone's voiceprints live on the People page, with separate profiles for how they sound in a meeting room and on a call.

<p align="center">
  <img src="docs/assets/en/feature-voiceprints.png" alt="The People page, showing each person's voiceprints and recording contexts" width="880"/>
</p>

## Meeting over. Notes ready.

Once transcription finishes, you can read the transcript. Configure a summary model to generate the other three views.

| | |
| --- | --- |
| Transcript | In chronological order, with speaker labels |
| Cleaned transcript | Filler words and verbal tics removed for easier reading |
| By person | The key points each person made |
| Summary | Decisions, discussion points, and action items, each with a timestamp |

<p align="center">
  <img src="docs/assets/en/feature-summary.png" alt="A meeting summary with decisions, discussion points, and action items" width="880"/>
</p>

Organize meetings into folders and search by title, content, or participant. Ask the AI assistant about a past decision and open the transcript passage it cites. You can edit summaries and per-person notes in Markdown and export them to Word (.docx).

## Where recordings and shared content go

Your Mac stores recordings, voiceprints, and meeting notes, and matches voiceprints locally. You can choose a service separately for live captions, transcription, and summaries. A local model processes its step on your Mac. If you choose the mm2t plan, a self-hosted server, or a third-party service, mm2t sends the audio or text that step needs to the selected service. When you open a collaboration room, mm2t sends shared components and their updates to its collaboration service so participants in the room can see them.

## mm2t in a minute










## Installation

Requires macOS 14.2 or later (the minimum version for Core Audio Process Tap).

1. Download `mm2t-X.Y.Z.dmg` from [GitHub Releases](https://github.com/yuzen9622/mm2t/releases/latest).
2. Open the DMG and drag `mm2t.app` into Applications.
3. Open mm2t from Applications.

Apple has notarized the release DMG. By default, mm2t checks for updates at launch and about once an hour while running. When a new version is available, a message appears at the top of the main window and the update downloads in the background. Choose **Restart to Update** in the sidebar or menu bar when you're ready, or let mm2t install the update when you quit. Change these preferences in **Settings → About** or choose **Check for Updates…** from the mm2t menu to check manually.

## First launch: grant permissions

On first launch, a setup wizard explains what each permission is used for. You can return to it later through **Setup Wizard…** in the menu bar menu. All permissions are managed in **System Settings > Privacy & Security**.

| Permission | Purpose | Without it |
| --- | --- | --- |
| Microphone | Records your own audio track | Recording is unavailable |
| System Audio Recording | Records only the meeting app's audio as the remote track | The remote track is silent |
| Accessibility | Reads the foreground window's title to detect meetings | Recording must be started manually |
| Automation (per browser) | Reads the current browser tab's URL to detect web meetings | Web meetings such as Google Meet cannot be detected |

If a permission is denied, the setup wizard explains why it is needed and provides a button to open System Settings.

For Google Meet, mm2t captures audio from the entire browser. Avoid playing other audio in the same browser during a meeting, or it will be recorded too.

## Choose models and services

In the development build, open **Settings → Models and services** to configure post-meeting transcription and summaries. Under **Services**, choose **My plan**, **Transcription**, **Summary**, **OpenAI LLM server**, or **Transcription server**.

| mm2t plan | What you can use |
| --- | --- |
| Free | Sign in for free cloud minutes for post-meeting transcription. Summaries, questions, and rewrites use your AI request allowance. Live captions can use an installed local model. |
| Standard and Pro | In addition to cloud transcription and AI features, these plans include mm2t cloud live captions and let you host collaboration rooms. |

mm2t cloud captions and transcription share minutes. Overlapping audio counts once. Local processing uses no minutes. Caption usage updates after each streaming connection closes.

Open your account in the app to see usage, limits, and the reset date for the current period. For offline transcription, choose Breeze-ASR-25 on Apple Silicon or Whisper (CPU) on an Intel Mac.

To use your own key, open **Transcription** or **Summary**, choose a provider from the dropdown, enter your API key, and click **Save**. mm2t stores the key in macOS Keychain. The provider bills your account directly.

| Task | Available providers |
| --- | --- |
| Post-meeting transcription and live captions | ElevenLabs, Grok, Soniox, Microsoft Azure Speech |
| Summaries and assistant responses | Gemini, OpenAI, Claude, Grok, DeepSeek, Qwen |

Azure Speech also requires your resource name. For Qwen 3.7 Plus, enter a Singapore-region Model Studio API key. DeepSeek V4.1 Flash uses your DeepSeek API key. Grok uses the same xAI key for speech and text.

Set live captions independently under **Settings → General → Caption service**. Choose **Automatic** to follow the existing source order, **Local** to select a speech model on your Mac, or **Cloud services** to choose a caption provider from the dropdown.

- **ElevenLabs** (speech to text): Create an API key at [ElevenLabs](https://elevenlabs.io/app/settings/api-keys) with Speech to Text permission and sufficient credits. Key validation sends 0.5 seconds of silence at a minimal cost.
- **Google Gemini** (name suggestions, cleaned transcripts, per-person notes, and summaries): Create an API key at [Google AI Studio](https://aistudio.google.com/apikey). **Use a key with paid billing enabled.** Under the [Gemini API Terms](https://ai.google.dev/gemini-api/terms), content sent through the free tier may be used by Google to improve its products; content sent through the paid tier is not.

For details on third-party processing when using your own keys, see the [Privacy Policy](PRIVACY.md).

## Self-hosted transcription server

If you have a machine with an NVIDIA GPU, you can host your own transcription server. Audio travels only between your own machines, and there are no speech-to-text API fees. The server runs Breeze-ASR-25 through faster-whisper, tuned for Taiwanese Mandarin and mixed Chinese-English speech, and is available as a Docker image.

See [server/README.md](server/README.md) for deployment instructions. Once the server is running, open **Settings → Models and services → Transcription server** and save its URL (for example, `http://gpu.tailnet:8000`). Enter the token if you configured `MM2T_SERVER_TOKEN`, then select the server under **Post-meeting transcription**.

## Development

See the [macOS build and test guide](docs/development.md) for the code in [`macos/`](macos/). The [`windows/` directory](windows/README.md) contains the planned layout for the Windows app.

## License

mm2t is licensed under the [GNU Affero General Public License v3.0](LICENSE). Third-party software and models are listed in [THIRD_PARTY_NOTICES.md](THIRD_PARTY_NOTICES.md).

Please read the [Privacy Policy](PRIVACY.md) and [Terms of Use](TERMS.md) before using mm2t.
