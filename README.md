# iOS background recording test

A small test app: does a microphone recording survive 90 minutes with a locked iPhone,
other apps, alarms and phone calls when the app is sideloaded?

- GitHub Actions builds an unsigned IPA (see the workflow artifacts); a sideloading tool signs it.
- Audio is written as AAC/ADTS parts, one per engine start, so a killed app loses only the last buffer.
- `log.txt` next to the audio lists interruptions, restarts, gaps and unexpected exits.
- Nothing leaves the phone unless you share it.
