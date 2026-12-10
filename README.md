# XTranslate

Clear, simple Modern Standard Arabic subtitles for videos inside the X (Twitter) app, without leaving the app.

## What it does

- Adds a compact circular glass button with a translate glyph over the video; it appears only when a video is opened (not on the home timeline) and shows a tiny status chip only while it is working.
- Reads the audio of the video that is currently playing (MP4, HLS, TS or a local file) through AVFoundation.
- Splits long audio into safe chunks, transcribes each chunk with Groq Whisper, translates the segments into clear, simple Modern Standard Arabic (فصحى بسيطة), and shows them synchronised with playback. The wording stays literal and faithful to what was said, without heavy classical language or dialect.
- Caches the result per video, so the second run is instant and does not call the API again.

## Requirements

- iOS 16 or newer, jailbroken (rootless / RootHide build).
- The X app bundle `com.atebits.Tweetie2`.
- A Groq API key from <https://console.groq.com/keys>. The key is stored in the iOS Keychain; if Keychain is unavailable, a local defaults fallback is used.

## Usage

1. Open a video in X. The translate button appears only while a video is open, in the top-right corner of the video image; it is hidden on the home timeline.
2. Tap the translate button. A tiny status chip under it shows the current stage: `تجهيز`, `بحث عن الصوت`, `استخراج`, `تصدير`, `استماع`, `ترجمة`.
3. Subtitles appear over the video. Open another video and tap the button again to translate it.
4. **Long-press** the button for the menu:
   - تعيين / تغيير مفتاح Groq
   - اختبار المفتاح
   - مسح الكاش
   - إعادة تعيين موضع الزر
   - إلغاء العملية (while working)
5. Drag the button inside the video; its position is remembered relative to the video frame.

## How it works

- Audio is decoded from the same `AVAsset` that X is playing, using `AVAssetReader` (mono, 16 kHz, 16-bit PCM WAV). This avoids re-downloading video, inherits X's headers/cookies, and works with HLS/TS without a manual playlist parser.
- If X exposes the audio as a separate HLS rendition (`#EXT-X-MEDIA:TYPE=AUDIO`), the tweak resolves the audio playlist and reads that asset instead. This covers the common X case where the video variant has no audio track of its own.
- If the player exposes an audio track that the asset does not list (common with X HLS), the tweak reads the player's own `AVPlayerItemTrack` directly. It also tries the media playlist itself and each muxed `#EXT-X-STREAM-INF` variant when the source is a master playlist.
- When the separate audio rendition is fMP4 (`#EXT-X-MAP` + `.m4s`), the tweak downloads its init segment and media segments, concatenates them into a local MP4, and reads that. This avoids AVFoundation refusing to load a remote audio-only HLS playlist.
- If the stream cannot be read in place (common with HLS), the tweak exports the audio to a local M4A with `AVAssetExportSession`, then reads that local file. The status chip shows `تصدير` during this step.
- The button and subtitles use `AVPlayerLayer.videoRect`, so they stay inside the actual video image, not the letterbox bars. The button is shown only for an opened/full-screen video and is hidden on the home timeline.
- Small up/down swipes in the video pager no longer clear the subtitles: the current video is kept while it is still visible, a different video must stay stable for ~0.9s before it is adopted, and the overlay gets a 1.5s grace period during layout transitions.
- Audio is split into ~8-minute WAV chunks (about 15 MB each), which stay below Groq's 25 MB free-tier limit.
- Transcription uses `whisper-large-v3` (fallback `whisper-large-v3-turbo`) with `verbose_json`. The visible post caption is sent as a short Whisper prompt (Latin text only, max 400 characters) to bias names and technical terms.
- Translation uses `openai/gpt-oss-120b` with a strict JSON schema and per-item indices, so the Arabic text cannot be reordered silently. It falls back to `json_object` if the schema is rejected. The prompt asks for clear, simple Modern Standard Arabic (فصحى بسيطة) with straightforward modern vocabulary, not colloquial Arabic or heavy classical style, and for literal wording without summarizing or embellishing.
- Short Whisper segments are merged into sentences before translation, and each translation batch receives four neighboring lines on each side plus the visible post caption as context. Translation runs at low temperature (0.1) for consistency.
- The translation prompt treats the transcript as potentially misheard: it corrects similar-sounding words (for example `breathe` vs `breed`) from the post context and refuses to translate nonsense literally.
- Each translation item also carries its speaker id and estimated voice gender, so Arabic pronouns and verb agreement stay consistent in dialogue.
- The normal path makes two Groq calls per video (transcription and translation). Missing, short, mixed-script, or still-English lines are retried individually; if a whole batch fails to parse, it is recovered line by line instead of leaving the batch in English. A 429 backoff shows `حد Groq — انتظار Ns` instead of an unexplained countdown.
- Translation responses are mapped by item index. If the model omits an item, that item is retried on its own; if it still fails, the original line is shown and the final alert reports how many lines could not be translated.
- Subtitle timing uses absolute audio presentation timestamps (not timestamps relative to the first sample) plus a 0.25s display delay. Long-press the button and choose `تأخير الترجمة` to tune it if subtitles still lead or lag the speech.
- Subtitles use a 14–16 pt medium font, at most three lines, and a compact translucent background.
- `فصل المتحدثين` clusters a pitch/zero-crossing fingerprint from each spoken segment across the whole video. Speaker ids are global, so a line keeps its color and never flips to the other speaker on a pause. Rapid two-person exchanges become movie-style cues with `-` prefixes and distinct colors; a single speaker keeps one plain line. Long-press the button to toggle it off if the assignment is wrong.
- Transient HTTP failures (429/5xx/timeouts) are retried with exponential backoff. A 401 shows the key dialog.
- Results are cached in `Library/Caches/XTranslate/`.

## Limits

- DRM/FairPlay content and live streams are rejected with a clear message.
- Videos that are silent, or that expose no audio track or resolvable HLS audio rendition, cannot be translated.
- HLS audio protected with DRM/SAMPLE-AES cannot be exported by AVFoundation.
- Groq free-tier limits apply (25 MB per request, daily/minute quotas). The chunking keeps requests under the size limit; rate-limit errors are retried, then reported.
- The translation model must be available on your Groq account. If not, the alert shows the HTTP error; change the `@"model"` value in `Tweak.xm` if needed.
- Speaker separation clusters pitch and zero-crossing fingerprints, not voice biometrics. Two speakers with very similar pitch (for example two men, or two women with close voices) may be treated as one speaker; overlapping speech or loud music can still move a line. Long-press the button and turn `فصل المتحدثين` off if needed.

## Build

```bash
make package FINALPACKAGE=1 THEOS_PACKAGE_SCHEME=roothide
```

GitHub Actions also builds the `.deb` on every push.

## Troubleshooting

- **"لم أجد فيديو يعمل الآن"**: start playback first; the tweak looks for a visible `AVPlayerLayer` with a ready item.
- **The button is not visible**: it appears only when a video is opened/full-screen, not on the home timeline. If it is missing on an opened video, the tweak may not be loaded (respring and force-close X), the video may not be detected as full-screen, or no window was available; check the `[XTranslate]` log for `overlay starting` / `overlay host` / `selected player ... full=... ratio=...`.
- **"لم أجد مساراً صوتياً لهذا الفيديو"**: the video may be silent, DRM-protected, or its HLS audio rendition could not be loaded. Check the log for `resolved audio playlist` / `no separate audio rendition`.
- **"البث المباشر ... غير مدعوم"**: use a recorded video, not a live stream.
- **"مفتاح Groq غير صالح"**: open the long-press menu → تعيين المفتاح, paste a fresh key, then اختبار المفتاح.
- **No subtitles but the button returns to its idle icon**: check the alert text; the video may have no speech, DRM, or an unsupported audio track.
- **Rate limit**: wait and tap again; the request is retried automatically, then the original text is kept for the affected batch.