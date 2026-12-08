# XTranslate

Arabic subtitles for videos inside the X (Twitter) app, without leaving the app.

## What it does

- Adds a small draggable **ترجم** button over the video.
- Reads the audio of the video that is currently playing (MP4, HLS, TS or a local file) through AVFoundation.
- Splits long audio into safe chunks, transcribes each chunk with Groq Whisper, translates the segments to Arabic, and shows them synchronised with playback.
- Caches the result per video, so the second run is instant and does not call the API again.

## Requirements

- iOS 16 or newer, jailbroken (rootless / RootHide build).
- The X app bundle `com.atebits.Tweetie2`.
- A Groq API key from <https://console.groq.com/keys>. The key is stored in the iOS Keychain; if Keychain is unavailable, a local defaults fallback is used.

## Usage

1. Open a video in X and let it start playing.
2. Tap **ترجم**. The button shows the current stage: `تجهيز`, `استخراج`, `استماع`, `ترجمة`.
3. Subtitles appear over the video. Tap again after changing the video.
4. **Long-press** the button for the menu:
   - تعيين / تغيير مفتاح Groq
   - اختبار المفتاح
   - مسح الكاش
   - إعادة تعيين موضع الزر
   - إلغاء العملية (while working)
5. Drag the button anywhere; its position is remembered.

## How it works

- Audio is decoded from the same `AVAsset` that X is playing, using `AVAssetReader` (mono, 16 kHz, 16-bit PCM WAV). This avoids re-downloading video, inherits X's headers/cookies, and works with HLS/TS without a manual playlist parser.
- Audio is split into ~8-minute WAV chunks (about 15 MB each), which stay below Groq's 25 MB free-tier limit.
- Transcription uses `whisper-large-v3-turbo` (fallback `whisper-large-v3`) with `verbose_json`.
- Translation uses `openai/gpt-oss-120b` with a strict JSON schema and per-item indices, so the Arabic text cannot be reordered silently. It falls back to `json_object` if the schema is rejected.
- Transient HTTP failures (429/5xx/timeouts) are retried with exponential backoff. A 401 shows the key dialog.
- Results are cached in `Library/Caches/XTranslate/`.

## Limits

- DRM/FairPlay content and live streams are rejected with a clear message.
- Videos without an audio track cannot be translated.
- Groq free-tier limits apply (25 MB per request, daily/minute quotas). The chunking keeps requests under the size limit; rate-limit errors are retried, then reported.
- The translation model must be available on your Groq account. If not, the alert shows the HTTP error; change the `@"model"` value in `Tweak.xm` if needed.

## Build

```bash
make package FINALPACKAGE=1 THEOS_PACKAGE_SCHEME=roothide
```

GitHub Actions also builds the `.deb` on every push.

## Troubleshooting

- **"لم أجد فيديو يعمل الآن"**: start playback first; the tweak looks for a visible `AVPlayerLayer` with a ready item.
- **"البث المباشر ... غير مدعوم"**: use a recorded video, not a live stream.
- **"مفتاح Groq غير صالح"**: open the long-press menu → تعيين المفتاح, paste a fresh key, then اختبار المفتاح.
- **No subtitles but the button returns to ترجم**: check the alert text; the video may have no speech, DRM, or an unsupported audio track.
- **Rate limit**: wait and tap again; the request is retried automatically, then the original text is kept for the affected batch.