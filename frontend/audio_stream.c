/* 輕量立體聲 44100Hz PCM 串流輸出 (Windows winmm waveOut)
   無 callback 鎖競爭，主執行緒每幀直接寫入已播完的 ring buffer slot */

#include <stdint.h>
#include <string.h>

#pragma pack(push, 1)
typedef struct {
    const float *data;
    int64_t len;
} gb_f32_slice;
#pragma pack(pop)

#ifdef _WIN32
#define WIN32_LEAN_AND_MEAN
#include <windows.h>
#include <mmsystem.h>

#define AUDIO_SLOTS 8
#define SLOT_MAX_SAMPLES 2048 /* 最多 1024 組立體聲樣本 (約 23ms / slot) */

static HWAVEOUT g_wave = NULL;
static WAVEHDR  g_hdrs[AUDIO_SLOTS];
static int16_t  g_bufs[AUDIO_SLOTS][SLOT_MAX_SAMPLES];
static int      g_next_slot = 0;

static int16_t float_to_i16(float s) {
    if (s > 1.0f) s = 1.0f;
    if (s < -1.0f) s = -1.0f;
    return (int16_t)(s * 32767.0f);
}

uint8_t gb_audio_open(int64_t sample_rate) {
    if (g_wave != NULL) return 1;
    WAVEFORMATEX wf;
    memset(&wf, 0, sizeof(wf));
    wf.wFormatTag      = WAVE_FORMAT_PCM;
    wf.nChannels       = 2;
    wf.nSamplesPerSec  = (DWORD)sample_rate;
    wf.wBitsPerSample  = 16;
    wf.nBlockAlign     = (wf.nChannels * wf.wBitsPerSample) / 8;
    wf.nAvgBytesPerSec = wf.nSamplesPerSec * wf.nBlockAlign;

    if (waveOutOpen(&g_wave, WAVE_MAPPER, &wf, 0, 0, CALLBACK_NULL) != MMSYSERR_NOERROR) {
        g_wave = NULL;
        return 0;
    }

    memset(g_hdrs, 0, sizeof(g_hdrs));
    for (int i = 0; i < AUDIO_SLOTS; i++) {
        g_hdrs[i].lpData = (LPSTR)g_bufs[i];
        g_hdrs[i].dwBufferLength = SLOT_MAX_SAMPLES * sizeof(int16_t);
        waveOutPrepareHeader(g_wave, &g_hdrs[i], sizeof(WAVEHDR));
        g_hdrs[i].dwFlags |= WHDR_DONE;
    }
    g_next_slot = 0;
    return 1;
}

void gb_audio_push(gb_f32_slice samples) {
    if (g_wave == NULL || samples.data == NULL || samples.len < 2) return;

    int64_t offset = 0;
    int64_t total = samples.len & ~((int64_t)1);

    while (offset < total) {
        WAVEHDR *hdr = &g_hdrs[g_next_slot];
        /* 若所有 slot 都還在播放中，直接丟棄過量樣本避免阻塞主執行緒 */
        if ((hdr->dwFlags & WHDR_DONE) == 0) {
            break;
        }
        int64_t chunk = total - offset;
        if (chunk > SLOT_MAX_SAMPLES) chunk = SLOT_MAX_SAMPLES;
        chunk &= ~((int64_t)1);

        int16_t *dst = g_bufs[g_next_slot];
        for (int64_t i = 0; i < chunk; i++) {
            dst[i] = float_to_i16(samples.data[offset + i]);
        }
        hdr->dwBufferLength = (DWORD)(chunk * sizeof(int16_t));
        waveOutWrite(g_wave, hdr, sizeof(WAVEHDR));

        g_next_slot = (g_next_slot + 1) % AUDIO_SLOTS;
        offset += chunk;
    }
}

void gb_audio_close(void) {
    if (g_wave == NULL) return;
    waveOutReset(g_wave);
    for (int i = 0; i < AUDIO_SLOTS; i++) {
        waveOutUnprepareHeader(g_wave, &g_hdrs[i], sizeof(WAVEHDR));
    }
    waveOutClose(g_wave);
    g_wave = NULL;
}

#else
uint8_t gb_audio_open(int64_t sample_rate) { (void)sample_rate; return 0; }
void gb_audio_push(gb_f32_slice samples) { (void)samples; }
void gb_audio_close(void) {}
#endif
