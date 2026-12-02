// Своё описание нужного из libasound (ALSA, системная библиотека Raspberry Pi OS; заголовков в системе нет):
// открыть вывод, параметры одним вызовом, запись, задержка, восстановление после опустошения.
#pragma once

extern "C" {
typedef struct _snd_pcm snd_pcm_t;
typedef long snd_pcm_sframes_t;
typedef unsigned long snd_pcm_uframes_t;

enum { SND_PCM_STREAM_PLAYBACK = 0, SND_PCM_FORMAT_S32_LE = 10, SND_PCM_ACCESS_RW_INTERLEAVED = 3 };

int snd_pcm_open(snd_pcm_t** pcm, const char* name, int stream, int mode);
int snd_pcm_set_params(snd_pcm_t* pcm, int format, int access, unsigned int channels, unsigned int rate,
                       int soft_resample, unsigned int latency);
int snd_pcm_get_params(snd_pcm_t* pcm, snd_pcm_uframes_t* buffer_size, snd_pcm_uframes_t* period_size);
snd_pcm_sframes_t snd_pcm_writei(snd_pcm_t* pcm, const void* buffer, snd_pcm_uframes_t size);
int snd_pcm_recover(snd_pcm_t* pcm, int err, int silent);
int snd_pcm_delay(snd_pcm_t* pcm, snd_pcm_sframes_t* delayp);
int snd_pcm_close(snd_pcm_t* pcm);
const char* snd_strerror(int errnum);
}
