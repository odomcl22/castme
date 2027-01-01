# CastMe

**Turn a short story into a captioned video, acted out by two characters. It all runs on your Mac.**

> **Prototype 0.12.** This is an early version for trying out and giving feedback. It isn't finished and isn't on the App Store.

![Four moments from a CastMe scene, with a cat and a rabbit talking](media/scene-frames.png)

**Watch:** [a flirty scene](media/flirty-scene.mp4) · [a scene with singing](media/singing-scene.mp4). Both voices in each video are AI-generated, and the stories are invented.

## What it does

- Turns a typed story, or a recording of you telling it, into lines for two characters
- Lets you change every line, speaker and name
- Makes AI voices, or uses your own recordings
- Has both characters perform a whole scene together, with laughs, sighs and singing (not in this download yet, see below)
- Saves a vertical 1080 × 1920 video with captions, plus a separate caption file

There are no accounts, ads or subscriptions. Stories and voices are processed on your Mac.

![The CastMe editor, with the script on the left and the stage on the right](media/editor.png)

## Try it

You need a Mac with Apple silicon, macOS 15 or newer and Apple's command line tools (`xcode-select --install`).

```sh
git clone https://github.com/odomcl22/castme.git
cd castme/CastMe
bash build.command
open build/CastMe.app
```

For story suggestions and AI voices, also install [Ollama](https://ollama.com) and get the model, about 2.4 GB:

```sh
ollama pull lfm3-omni:2b
```

Without it, you can still write lines, import your own recordings and make videos.

### Make your first video

1. Choose **Story** and type what happened between two characters. Lines in quotation marks are kept word for word.
2. Choose **Suggest dialogue**, then fix anything you don't like.
3. Pick a voice for each character and choose **Use lines and make voices**.
4. Play each line. Choose **New voice** for another take.
5. Choose **Make preview**, watch it, then **Save MP4**.

### What's not in this download

**Perform**, which acts out the whole scene in the sample videos, needs a separate 4 GB voice engine. It isn't included while its license terms are being reviewed. The button is there, but it will ask for a folder you don't have.

![The Perform window, with mood, pace and two versions to choose from](media/perform.png)

## Known limits

- English only, two characters and up to eight lines
- The characters are still pictures, and their mouths don't move
- The small AI model can mix up facts or speakers, so check every line
- It has been tested on one 8 GB Mac
- Setup is harder than it should be. That's first on the [roadmap](ROADMAP.md)

## Feedback

Open an issue and say what you tried, what you expected and what happened. Please don't post private recordings or stories.

## More

[Version history](CHANGELOG.md) · [Roadmap to 1.0](ROADMAP.md) · [Credits and licenses](CREDITS.md)

Copyright © 2026 Christian Odom. All rights reserved. You're welcome to read the code and to build and try CastMe for yourself. Please ask before reusing or redistributing it.

CastMe was developed with AI coding tools, Claude and Codex.
