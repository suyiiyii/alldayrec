#include "codec.h"

#include <zephyr/logging/log.h>

#include "config.h"
#include "hpf.h"
#include "lr_store.h"
#include "mic_health.h"
#include "mic_ring.h"
#include "transport.h"
#include "utils.h"
#if defined(CONFIG_LR_PRECODEC_VAD)
#include "lr_vad.h"
#endif
#ifdef CODEC_OPUS
#include "lib/opus-1.2.1/opus.h"
#endif

LOG_MODULE_REGISTER(codec, CONFIG_LOG_DEFAULT_LEVEL);

//
// Output
//

static volatile codec_callback _callback = NULL;

void set_codec_callback(codec_callback callback)
{
    _callback = callback;
}

//
// Input
//

BUILD_ASSERT(MIC_BUFFER_SAMPLES == MIC_RING_SAMPLES && CODEC_PACKAGE_SAMPLES == MIC_RING_SAMPLES, "a mic buffer is a codec frame");
static struct mic_ring mic_ring;  // 1 s
static K_SEM_DEFINE(codec_sem, 0, 1);  // given with each mic buffer
extern uint32_t transport_frame_no;  // transport.c: the codec's frames, numbered as they are sent on
int codec_receive_pcm(int16_t *data, size_t len) // this gets called after mic data is finished
{
    bool kept = mic_ring_put(&mic_ring, data);
    k_sem_give(&codec_sem);
    if (!kept) {
        LOG_ERR("mic ring full: a buffer left out");
        return -1;
    }
    return 0;
}

//
// Thread
//

int16_t codec_input_samples[CODEC_PACKAGE_SAMPLES];
#ifdef CONFIG_LR_POWER_DEBUG
bool lr_debug_codec_off;
bool lr_debug_online_vad_off;
#endif
static struct hpf hpf[2];
struct mic_health mic_health;  // lr_log.c logs it every 10 minutes (HEALTH)
#if defined(CONFIG_LR_PRECODEC_VAD)
static struct lr_vad lr_vad;
#elif defined(CONFIG_LR_OFFLINE_VAD)
uint16_t codec_frame_mad;
uint16_t codec_frame_peak;
#endif
uint8_t codec_output_bytes[CODEC_OUTPUT_MAX_BYTES];
// phone mode's RAM ring (lr_store.c) takes 8 KB of it: STACKS on LR-P3 never saw more than 10.6 KB of it used.
// Pre-codec VAD's 300 ms lossless PCM pre-roll (9.6 KB) takes 5.5 KB more, still leaving ~7.4 KB headroom over 10.6 KB;
// when pre-codec VAD is off (including A/B baseline LR_ONLINE_VAD=0), codec_stack restores to 24 KB.
#if IS_ENABLED(CONFIG_LR_STORE_PHONE) && IS_ENABLED(CONFIG_LR_PRECODEC_VAD)
#define CODEC_STACK_SIZE 18432
#elif IS_ENABLED(CONFIG_LR_STORE_PHONE)
#define CODEC_STACK_SIZE 24000
#else
#define CODEC_STACK_SIZE 32000
#endif
K_THREAD_STACK_DEFINE(codec_stack, CODEC_STACK_SIZE);
struct k_thread codec_thread;  // lr_log.c watches its stack
uint16_t execute_codec();
static uint16_t encode_pcm_frame(const int16_t *pcm, bool reset_encoder);

#if CODEC_OPUS
#if (CONFIG_OPUS_MODE == CONFIG_OPUS_MODE_CELT)
#define OPUS_ENCODER_SIZE 7180
#endif
#if (CONFIG_OPUS_MODE == CONFIG_OPUS_MODE_HYBRID)
#define OPUS_ENCODER_SIZE 10916
#endif
__ALIGN(4)
static uint8_t m_opus_encoder[OPUS_ENCODER_SIZE];
static OpusEncoder *const m_opus_state = (OpusEncoder *) m_opus_encoder;
#endif

#if defined(CONFIG_LR_PRECODEC_VAD)
static void vad_emit_pcm(void *ctx, uint32_t frame_no, const int16_t *pcm, bool after_gap, bool reset_encoder)
{
    (void)ctx;
    uint16_t output_size = encode_pcm_frame(pcm, reset_encoder);
    if (output_size > 0) {
        int err = transport_queue_audio_frame(frame_no, codec_output_bytes, output_size, after_gap);
        if (err) {
            LOG_ERR("Failed to queue VAD audio frame %u: %d", frame_no, err);
        }
    }
}
#endif

void codec_entry()
{

    uint32_t left_out;
    while (1) {

        // Read package
        if (!mic_ring_get(&mic_ring, codec_input_samples, &left_out)) {
            // woken by the next mic buffer, not polled: a frame is encoded as it comes, not up to 10 ms later
            k_sem_take(&codec_sem, K_MSEC(100));
            continue;
        }
        transport_frame_no += left_out;  // the buffers the ring had no room for: a gap in the frame numbers (mic_ring.h)
#ifdef CONFIG_LR_RAW_PCM
        void raw_pcm_put(const int16_t *pcm, size_t n, uint32_t left_out);
        raw_pcm_put(codec_input_samples, CODEC_PACKAGE_SAMPLES, left_out);  // tests: as the PDM gave it, before anything below
#endif
#ifdef CONFIG_LR_POWER_DEBUG
        extern bool lr_debug_codec_off;
        if (lr_debug_codec_off) {  // power tests: the mic's frames dropped before the codec, nothing goes on
            continue;
        }
#endif

        // High-pass here, not in the PDM interrupt: the BLE stream and the SD store both take what this encodes
        mic_health_raw(&mic_health, codec_input_samples, CODEC_PACKAGE_SAMPLES);
        hpf_run(hpf, codec_input_samples, CODEC_PACKAGE_SAMPLES);
        mic_health_out(&mic_health, codec_input_samples, CODEC_PACKAGE_SAMPLES);

#if defined(CONFIG_LR_PRECODEC_VAD)
        // Unbound or paused: skip Opus CPU while keeping HPF, health stats, and frame clock continuous
        if (!lr_capturing()) {
            transport_frame_no++;
            transport_mark_audio_skipped();
            lr_vad_on_uncaptured(&lr_vad, codec_input_samples);
            k_yield();
            continue;
        }
        {
            uint32_t frame_no = transport_frame_no++;
            bool live_on = lr_store_live_following();
            bool online_vad = IS_ENABLED(CONFIG_LR_ONLINE_VAD);
#ifdef CONFIG_LR_POWER_DEBUG
            if (lr_debug_online_vad_off) {
                online_vad = false;
            }
#endif
            bool bypass = live_on ? !online_vad : !IS_ENABLED(CONFIG_LR_OFFLINE_VAD);
            bool keepalive = live_on && online_vad;
            uint32_t ka_frames = 0;
#ifdef CONFIG_LR_VAD_KEEPALIVE_S
            ka_frames = (uint32_t)CONFIG_LR_VAD_KEEPALIVE_S * 100u;
#endif
            bool upstream_skipped = transport_take_audio_skipped();
            bool flush_now = lr_vad_feed(&lr_vad, bypass, keepalive, ka_frames, frame_no,
                                         codec_input_samples, upstream_skipped, left_out > 0,
                                         vad_emit_pcm, NULL);
            if (flush_now) {
                transport_queue_vad_flush();
            }
        }
#else
#if defined(CONFIG_LR_OFFLINE_VAD)
        {
            uint32_t sum = 0;
            uint16_t pk = 0;
            for (int i = 0; i < CODEC_PACKAGE_SAMPLES; i++) {
                int32_t s = codec_input_samples[i];
                uint16_t a = (uint16_t)(s < 0 ? -s : s);
                sum += a;
                if (a > pk) {
                    pk = a;
                }
            }
            codec_frame_mad = (uint16_t)(sum / CODEC_PACKAGE_SAMPLES);
            codec_frame_peak = pk;
        }
#endif
        // Run Codec
        uint16_t output_size = execute_codec();

        // Notify
        if (_callback) {
            _callback(codec_output_bytes, output_size);
        }
#endif

        // Yield
        k_yield();
    }
}

int codec_start()
{

// OPUS
#if CODEC_OPUS
    ASSERT_TRUE(opus_encoder_get_size(1) == sizeof(m_opus_encoder));
    ASSERT_TRUE(opus_encoder_init(m_opus_state, 16000, 1, CODEC_OPUS_APPLICATION) == OPUS_OK);
    ASSERT_TRUE(opus_encoder_ctl(m_opus_state, OPUS_SET_BITRATE(CODEC_OPUS_BITRATE)) == OPUS_OK);
    ASSERT_TRUE(opus_encoder_ctl(m_opus_state, OPUS_SET_VBR(CODEC_OPUS_VBR)) == OPUS_OK);
    ASSERT_TRUE(opus_encoder_ctl(m_opus_state, OPUS_SET_VBR_CONSTRAINT(0)) == OPUS_OK);
    ASSERT_TRUE(opus_encoder_ctl(m_opus_state, OPUS_SET_COMPLEXITY(CODEC_OPUS_COMPLEXITY)) == OPUS_OK);
    ASSERT_TRUE(opus_encoder_ctl(m_opus_state, OPUS_SET_SIGNAL(OPUS_SIGNAL_VOICE)) == OPUS_OK);
    ASSERT_TRUE(opus_encoder_ctl(m_opus_state, OPUS_SET_LSB_DEPTH(16)) == OPUS_OK);
    ASSERT_TRUE(opus_encoder_ctl(m_opus_state, OPUS_SET_DTX(0)) == OPUS_OK);
    ASSERT_TRUE(opus_encoder_ctl(m_opus_state, OPUS_SET_INBAND_FEC(0)) == OPUS_OK);
    ASSERT_TRUE(opus_encoder_ctl(m_opus_state, OPUS_SET_PACKET_LOSS_PERC(0)) == OPUS_OK);
#endif

    hpf_init(hpf, MIC_HPF_HZ, 16000);

    // Thread
    k_thread_create(&codec_thread,
                    codec_stack,
                    K_THREAD_STACK_SIZEOF(codec_stack),
                    (k_thread_entry_t) codec_entry,
                    NULL,
                    NULL,
                    NULL,
                    K_PRIO_PREEMPT(4),
                    0,
                    K_NO_WAIT);

    // Success
    return 0;
}

//
// Opus codec
//

#if CODEC_OPUS

static uint16_t encode_pcm_frame(const int16_t *pcm, bool reset_encoder)
{
    if (reset_encoder) {
        opus_encoder_ctl(m_opus_state, OPUS_RESET_STATE);
    }
    opus_int32 size = opus_encode(
        m_opus_state, pcm, CODEC_PACKAGE_SAMPLES, codec_output_bytes, sizeof(codec_output_bytes));
    if (size < 0) {
        LOG_WRN("Opus encoding failed: %d", size);
        return 0;
    }
    LOG_DBG("Opus encoding success: %i", size);
    return (uint16_t)size;
}

uint16_t execute_codec()
{
    return encode_pcm_frame(codec_input_samples, false);
}

#endif
