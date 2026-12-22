# Rot

**Say it, and see it.** Rot is a voice assistant that floats on your Mac. Ask for a 3D model of almost anything and it builds one in front of you, piece by piece, then shows you round. It also sees your screen, talks back, and works in your apps when you ask.

Free, open source, and we think the best thing of its kind you'll find for a Mac.

[![An oil rig, a jet engine and a bicycle building themselves, each from one spoken sentence.](images/rot.gif)](images/rot.mp4)

*[Watch it with sound](images/rot.mp4). The three models are ones Rot really built from one sentence each, re-lit in Blender and sped up. A detailed one takes about half a minute.*

## What it does

- **3D models.** "Make me a 3D model of an oil rig and explain how it works" builds one piece by piece, with a guided tour. Ask for changes while you look at it.
- **Talk to it.** Tap Control+Option and speak. Replies are spoken and shown as captions. Tap again to interrupt.
- **It works for you.** It clicks, types and scrolls in your apps. It asks before sending, buying, posting or deleting, and only a click approves.
- **It points things out** with circles, arrows and notes on your screen.
- **Dictation.** Hold Control+Fn, speak, and let go.

![An oil rig from two sides and a bicycle, built from one sentence each.](images/models.jpg)

## Choose who you talk to

You pick one when you first open Rot, and can change it in Settings.

| | What you need | Good to know |
|---|---|---|
| **Claude Code** (recommended) | [Claude Code](https://code.claude.com), signed in | What Rot is built and tuned for, and the quickest to use |
| **Gemini Live** | A [Google API key](https://aistudio.google.com/apikey) | Answers in Gemini's own live voice. No other app to install. New, so tell us how it goes |
| **Codex** | [Codex CLI](https://developers.openai.com/codex/cli), signed in | Takes a few seconds longer to start each reply |

Rot runs Claude Code and Codex as they come. You sign in to them yourself, in their own window, and Rot never sees your login. What you do counts towards your own limits or bill. API keys are kept in your Mac's Keychain. Rot is not made or endorsed by Anthropic, Google or OpenAI.

## Get started

You need an Apple Silicon Mac, Xcode with Swift 6, and Python 3.9 or later. The build targets macOS 14.2; it has only been run on macOS 27.

```sh
git clone https://github.com/agamveerkhurana/rot && cd rot
./Scripts/get-voice.sh                                    # voice and transcriber, about 350 MB from Hugging Face
ROT_SIGNING_IDENTITY=- ./Scripts/refresh-app.sh           # build, install in /Applications and open
```

Without the downloads it uses the voice and speech recogniser built into macOS. With an ad hoc signature (`-`), macOS may ask for permissions again after each build; use your own signing identity to avoid that.

Rot then takes you through the permissions, who you talk to, and what may be sent. Choose **Talk live** for the conversation in the video. To let it work in your apps, turn on "Let Rot click and type for you" in Settings.

## Privacy

- Your speech is turned into words on your Mac. No recording leaves it.
- In a live conversation your words, a picture of your screen and the names of the controls on it go to the company you chose, with each request.
- Password managers are blocked, password fields are never read, and you can block more apps in Settings.
- It is an experiment. Watch it when it works in your apps.

![A card asking before an e-mail is sent.](images/approval.png)

## For developers

```sh
./Scripts/check.sh      # all offline tests; needs pytest
```

| Folder | What is in it |
|---|---|
| `App` | The app's entry point |
| `Packages/RotRuntime` | Joins everything; the live session is in `LiveController.swift` |
| `Packages/RotBrain` | Claude, Gemini and other models, and the 3D designer |
| `Packages/RotVoice` | Microphone, transcriber, voice, shortcuts |
| `Packages/RotVision` | Looking at the screen |
| `Packages/RotDrive` | Mouse and keyboard, and the safety rules |
| `Packages/RotUI` | Windows, captions and the 3D stage |

Want to help? Start with [CONTRIBUTING.md](CONTRIBUTING.md).

## Licences

The code is under the [MIT licence](LICENSE). The models are downloaded separately and have their own: [Supertonic 3](https://huggingface.co/Supertone/supertonic-3) (OpenRAIL-M) and [Parakeet Redux](https://huggingface.co/moondream/parakeet-redux) (CC BY 4.0).
