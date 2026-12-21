# Voice Notes

Turns WhatsApp voice messages into text on your Mac. Point your mouse at a voice message in WhatsApp and press **⌥T** (Option + T). That message is transcribed into a small window, ready to copy. If the mouse isn't over WhatsApp, ⌥T takes the newest voice message.

- It works in English and French and picks whichever language it hears. If it picks wrong, click the other language at the bottom of the window.
- Transcription runs on your Mac with Apple's own speech recognition. It's free, needs no API key, and your voice messages never leave the computer.
- The menu bar icon (〰) lists your 15 most recent voice messages with who sent them, when, and how long they are.
- You can also drag any audio file onto the window, or choose **Transcribe a File…**.

## Install

1. Download **Voice-Notes.zip** from the [latest release](../../releases/latest) and unzip it.
2. Drag **Voice Notes** into your **Applications** folder.
3. Open it. The first time, macOS will say it can't verify the developer (the app isn't notarized by Apple): go to **System Settings → Privacy & Security**, scroll down, click **Open Anyway** next to Voice Notes, then open it again.

Or build it yourself (needs the Xcode Command Line Tools, `xcode-select --install`):

```bash
./build.sh install   # build, copy to /Applications, launch
./build.sh zip       # build Voice-Notes.zip for sharing
```

Needs macOS 26 or newer and ffmpeg (`brew install ffmpeg`), which is used to read WhatsApp's .opus files.

The first time:
- macOS asks whether Voice Notes can read WhatsApp's data. Click **Allow**. If you don't see the question, turn on Voice Notes in System Settings → Privacy & Security → **Full Disk Access**.
- macOS asks to let Voice Notes use **Accessibility**. Turn it on. That's how it sees which voice message is under your mouse.
- macOS downloads its English and French speech models. This happens once and takes a minute.

If pointing at a message picks the wrong one, `~/Library/Logs/Voice Notes.log` shows what Voice Notes read under the mouse the last time you pressed ⌥T.

A voice message only shows up once WhatsApp has downloaded it. If the newest one is missing, play it once in WhatsApp.
