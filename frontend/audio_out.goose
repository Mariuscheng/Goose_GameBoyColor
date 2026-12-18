// 前端立體聲 44100Hz 串流輸出封裝 (綁定 frontend/audio_stream.c)

namespace frontend;

extern fn audio_stream_open(sample_rate: i64) -> bool = "gb_audio_open";
extern fn audio_stream_push(samples: const f32[:]) = "gb_audio_push";
extern fn audio_stream_close() = "gb_audio_close";
