// Abra push-to-talk extension appended to tinyasr/src/ffi.rs by scripts/build-tinyasr.sh.
// Exposes direct full-context decoding without Silero VAD or end-of-turn gating so short
// push-to-talk clips are never dropped or suffixed with "...", while trimming long edge
// silences and falling back to chunked decoding for clips > 20 s to bound attention RAM.

fn trim_edge_silence(audio: &[f32]) -> &[f32] {
    // 20 ms windows at 16 kHz = 320 samples; keep 300 ms (15 windows) margin on each side.
    const WIN: usize = 320;
    const MARGIN: usize = 15;
    let n_win = audio.len() / WIN;
    if n_win <= MARGIN * 2 + 2 {
        return audio;
    }
    let mut max_rms_sq: f32 = 0.0;
    for w in 0..n_win {
        let slice = &audio[w * WIN..(w + 1) * WIN];
        let mut sq: f32 = 0.0;
        for &v in slice {
            sq += v * v;
        }
        let mean_sq = sq / (WIN as f32);
        if mean_sq > max_rms_sq {
            max_rms_sq = mean_sq;
        }
    }
    // Scale threshold to clip loudness so quiet/whispered speech is never clipped.
    let thresh_sq = (max_rms_sq * (0.15 * 0.15)).min(0.004 * 0.004).max(0.0005 * 0.0005);
    let mut first: Option<usize> = None;
    let mut last: usize = 0;
    for w in 0..n_win {
        let slice = &audio[w * WIN..(w + 1) * WIN];
        let mut sq: f32 = 0.0;
        for &v in slice {
            sq += v * v;
        }
        if sq / (WIN as f32) >= thresh_sq {
            if first.is_none() {
                first = Some(w);
            }
            last = w;
        }
    }
    let Some(f) = first else {
        return audio;
    };
    let start_w = f.saturating_sub(MARGIN);
    let end_w = (last + 1 + MARGIN).min(n_win);
    let s = start_w * WIN;
    let e = (end_w * WIN).min(audio.len());
    if e > s { &audio[s..e] } else { audio }
}

/// Direct full-context decode for push-to-talk audio (16 kHz mono float32 in [-1, 1]).
/// Skips Silero VAD and end-of-turn detection for clips <= 20 s (after trimming long edge
/// silences), and uses bounded-memory chunked `Transcription` for clips > 20 s.
/// `phrases_nl` is an optional newline-separated hotword list (`score <= 0` uses default).
/// Returns a heap-allocated UTF-8 JSON object `{"text":"...","avg_logp":...,"word_count":...}`
/// that the caller must free with `tinyasr_free_string`, or NULL on invalid inputs.
#[unsafe(no_mangle)]
pub unsafe extern "C" fn tinyasr_ptt_decode(
    m: *const Models,
    lang: *const c_char,
    pcm: *const f32,
    n: usize,
    beam: u32,
    phrases_nl: *const c_char,
    score: f32,
) -> *mut c_char {
    // SAFETY: m is null or came from tinyasr_load / tinyasr_load_file.
    let Some(m) = (unsafe { m.as_ref() }) else {
        return core::ptr::null_mut();
    };
    let lang_str = unsafe { text(lang) };
    let Ok(lang_idx) = m.one_lang(lang_str) else {
        return core::ptr::null_mut();
    };
    let raw_audio = unsafe { samples(pcm, n) };
    if raw_audio.is_empty() {
        let empty = alloc::ffi::CString::new("{\"text\":\"\",\"avg_logp\":0.0,\"word_count\":0}").ok();
        return empty.map_or(core::ptr::null_mut(), |c| c.into_raw());
    }

    let audio = trim_edge_silence(raw_audio);
    let raw_phrases = unsafe { text(phrases_nl) };
    let phrase_list: Vec<&str> = raw_phrases
        .lines()
        .map(str::trim)
        .filter(|s| !s.is_empty())
        .collect();
    let beam_w = if beam == 0 { crate::DEFAULT_BEAM } else { beam as usize };

    // Clips over 20 s use the bounded sliding-window Transcription API so attention stays O(1) RAM.
    const MAX_DIRECT_SAMPLES: usize = 16_000 * 20;
    let mut joined = String::new();
    let mut word_count: usize = 0;
    let mut avg_lp: f32 = 0.0;

    if audio.len() > MAX_DIRECT_SAMPLES {
        if let Ok(mut tr) = Transcription::new(m, lang_str, beam_w) {
            if !phrase_list.is_empty() {
                tr.set_context_phrases(&phrase_list, score);
            }
            tr.push(audio);
            tr.finish();
            while let Some(ws) = tr.next() {
                for w in ws {
                    if word_count > 0 && !w.join {
                        joined.push(' ');
                    }
                    joined.push_str(&w.text);
                    word_count += 1;
                }
            }
        }
        if joined.ends_with("...") {
            joined.truncate(joined.len() - 3);
            let trimmed = joined.trim_end().len();
            joined.truncate(trimmed);
        }
    } else {
        let cg = if phrase_list.is_empty() {
            None
        } else {
            m.asr.build_context_phrases(lang_idx, &phrase_list, score)
        };
        let tk = m.with_threads(|| m.asr.full(audio, lang_idx, beam_w, false, cg.as_ref()));
        let ws = crate::text::words(&m.asr.pieces, &tk, 0.0);
        word_count = ws.len();

        let mut lp_sum: f64 = 0.0;
        let mut lp_cnt: usize = 0;
        for (i, w) in ws.iter().enumerate() {
            if i > 0 && !w.join {
                joined.push(' ');
            }
            joined.push_str(&w.w);
            if w.lp.is_finite() {
                lp_sum += w.lp as f64;
                lp_cnt += 1;
            }
        }
        if lp_cnt > 0 {
            avg_lp = (lp_sum / lp_cnt as f64) as f32;
        }
    }

    let mut o = String::with_capacity(joined.len() + 64);
    o.push_str("{\"text\":");
    esc(&joined, &mut o);
    o.push_str(",\"avg_logp\":");
    if avg_lp.is_finite() {
        push_fixed(&mut o, avg_lp, 3);
    } else {
        o.push_str("0.000");
    }
    o.push_str(",\"word_count\":");
    o.push_str(&alloc::format!("{}", word_count));
    o.push('}');

    // Escaped JSON never contains interior NUL bytes.
    alloc::ffi::CString::new(o).map_or(core::ptr::null_mut(), |c| c.into_raw())
}

/// Free a string returned by `tinyasr_ptt_decode`.
#[unsafe(no_mangle)]
pub unsafe extern "C" fn tinyasr_free_string(ptr: *mut c_char) {
    if !ptr.is_null() {
        // SAFETY: ptr came from CString::into_raw in tinyasr_ptt_decode.
        drop(unsafe { alloc::ffi::CString::from_raw(ptr) });
    }
}
