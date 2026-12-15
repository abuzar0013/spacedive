# Spacedive

A voice agent for macOS. Talk to it and it works the Mac for you: clicks, types, scrolls, opens apps and sites. It runs on the Gemini Live API (`gemini-4-live`) with your own key.

## Run

Needs macOS 14+ and the Xcode command line tools.

```sh
./scripts/make-signing-cert.sh   # once, so macOS keeps permissions between builds
./scripts/build.sh               # installs /Applications/Spacedive.app
open /Applications/Spacedive.app
```

The first launch asks for a Gemini API key, then for Microphone, Accessibility and Screen Recording. After that there is only a pointer next to your own and an icon in the menu bar.

Without the certificate the app still works, but every build counts as a new app and macOS asks for its permissions again.

## Use

The assistant is called Juno. Opening the app starts a call with it.

- **Disconnect / Connect** in the menu bar panel ends and starts calls without quitting. Saying goodbye ends one too.
- Disconnecting turns the mic off. With **"Hey Juno" to connect** switched on, the mic stays on instead and saying the name starts a call; a request in the same breath is carried over. macOS shows its mic indicator for as long as that is on. It needs the Speech Recognition permission.
- **Replies:** Voice, in one of six voices, or Text under the pointer.
- **Pointer:** there only during a call. Blue is ready, green with bars is hearing you, violet with a spinner is working.
- **Esc** stops the running task.
- **Language:** it starts in English and follows the language you speak.

## What leaves the Mac

During a call the microphone is checked on the Mac and audio goes to Gemini only when there is sound, plus a tenth of a second every minute to keep the connection open. Screenshots are sent when someone starts speaking, when the screen changes while they speak, and after each action, along with the names of the controls on screen.

While disconnected nothing is sent, and the mic is off unless "Hey Juno" is switched on. The name is recognized on the Mac, and once it is heard, at most the last three seconds before it go along. The API key is stored in the Keychain.

## Code

| File | Role |
| --- | --- |
| `Agent.swift` | Session lifecycle, tool loop, captions |
| `LiveClient.swift` | Live API WebSocket protocol |
| `WakeWord.swift` | "Hey Juno", recognized on the Mac |
| `AudioIO.swift` | Mic capture, echo cancellation, playback |
| `Toolbox.swift` | Tool declarations and dispatch |
| `Computer.swift` | Mouse, keyboard, apps |
| `Screen.swift`, `UIElements.swift` | Screenshots, on-device OCR, exact positions of controls |
| `Overlay.swift`, `Panel.swift`, `Windows.swift` | Pointer and captions, menu bar panel, setup |
| `Brand.swift`, `scripts/make-icon.swift` | Pointer shape, colors, app icon |
| `Prompt.swift` | System instruction |

`swift test` runs the tests. One of them checks that the real endpoint rejects a fake key.

## Learned from testing against `gemini-4-live`

- A screenshot sent on the video stream during a tool call never reaches the model. It has to be in the tool response's `parts`.
- The model understands those images but misjudges positions in them, so every tool response also lists the on-screen controls with exact coordinates.
- It accepts only the `AUDIO` response modality; `TEXT`, alone or with `AUDIO`, is refused at setup. For Text replies the app asks for `TEXT` first and, when refused, shows the transcript of the audio instead, which is still billed as audio.
- Tool results pull replies toward English, and an example sentence in the prompt pulls them toward the example's language. Sending the user's own words back with each tool result fixes both.
- Every tool step bills the whole context again. Compressing at 25k tokens instead of 40k cut a heavy 14-step task from about 212k to 132k input tokens with the same result.
- Audio chunks of 30 ms were no faster than 100 ms, and macOS doesn't deliver less than 100 ms from a tap anyway.
- A resumed session keeps the voice it started with, whatever the new setup says. Changing the voice therefore starts a fresh session and hands it the recent conversation as text.
- After a burst of buffered audio the server needs to hear about a second of silence; `audioStreamEnd` alone doesn't end the turn.
