// AudioHook.xm — runs inside mediaserverd (rootless, iPhone 7 / iOS 15).
//
// Purpose: move 16 kHz mono PCM16 call audio between the SIM Relay bridge
// and the cellular call audio unit.
//
//   Apple call audio unit -> bridge : downlink (what the caller says)
//   bridge -> Apple call audio unit : uplink   (what you say)
//
// The bridge opens /var/jb/tmp/simrelay_audio.sock. Framing is raw 640-byte
// chunks (320 samples x 16-bit signed little-endian mono @ 16 kHz = 20 ms)
// in each direction. AudioHook is the server; the bridge is the client.
//
// Narrowband calls can deliver/expect 8 kHz. The helpers below resample
// linearly 8 kHz <-> 16 kHz (and 48 kHz -> 16 kHz if a device delivers
// that). AudioUnitRender carries 32-bit float on iOS, so samples are
// converted on the way in and out.
//
// This hooks private daemon code. It is best-effort and must be tested on
// the real device; if call audio is wrong, the daemon still runs.

#import <Foundation/Foundation.h>
#include <AudioToolbox/AudioToolbox.h>
#include <substrate.h>
#include <sys/socket.h>
#include <sys/stat.h>
#include <sys/un.h>
#include <netinet/in.h>
#include <arpa/inet.h>
#include <unistd.h>
#include <errno.h>
#include <pthread.h>
#include <stdatomic.h>
#include <math.h>
#import "RingBuffer.h"
#import "HookLog.h"

#define AUDIO_SOCK "/var/jb/tmp/simrelay_audio.sock"
#define AUDIO_SOCK_ALT "/tmp/simrelay_audio.sock"
#define FRAME_SAMPLES 320          // 20 ms @ 16 kHz
#define FRAME_BYTES (FRAME_SAMPLES * 2)

static SRLockFreeRing gUpRing;     // bridge -> call (uplink)
static SRLockFreeRing gDownRing;   // call -> bridge (downlink)
static pthread_mutex_t gSockLock = PTHREAD_MUTEX_INITIALIZER;
static int gClientFd = -1;
static int gListenFd = -1;
static _Atomic int gActive = 0;
static _Atomic int gHwRate = 16000;
static _Atomic int gUplinkSeen = 0;
static _Atomic long gDownFrames = 0;
static _Atomic long gUpFrames = 0;
static _Atomic int gDownPeakMilli = 0;
static _Atomic int gUpPeakMilli = 0;
static _Atomic int gGainMilli = 1000;
static _Atomic int gFmtRate = 0;
static _Atomic int gFmtChannels = 0;
static _Atomic int gFmtBits = 0;
static _Atomic int gFmtFlags = 0;

// ---------------------------------------------------------------------------
// Socket side: server for the bridge
// ---------------------------------------------------------------------------

static void send_all(int fd, const uint8_t *p, size_t left) {
    while (left > 0) {
        ssize_t n = write(fd, p, left);
        if (n <= 0) return;
        p += n;
        left -= (size_t)n;
    }
}

static void *sender_loop(void *arg) {
    (void)arg;
    int16_t frame[FRAME_SAMPLES];
    uint32_t filled = 0;
    for (;;) {
        uint32_t got = sr_ring_read(&gDownRing, frame + filled, FRAME_SAMPLES - filled);
        filled += got;
        if (filled < FRAME_SAMPLES) {
            usleep(5 * 1000);
            continue;
        }
        filled = 0;
        long df = atomic_fetch_add(&gDownFrames,1)+1;
        if (df % 250 == 0) sr_hook_log("audio","downlink frames=%ld uplink frames=%ld peak=%d/1000 gain=%d/1000 fmt rate=%d ch=%d bits=%d flags=0x%x",df,atomic_load(&gUpFrames),atomic_load(&gDownPeakMilli),atomic_load(&gGainMilli),atomic_load(&gFmtRate),atomic_load(&gFmtChannels),atomic_load(&gFmtBits),atomic_load(&gFmtFlags));
        pthread_mutex_lock(&gSockLock);
        int fd = gClientFd;
        if (fd >= 0) send_all(fd, (const uint8_t *)frame, FRAME_BYTES);
        pthread_mutex_unlock(&gSockLock);
    }
    return NULL;
}

static void *audio_client_reader(void *arg) {
    int fd = (int)(intptr_t)arg;
    uint8_t buf[FRAME_BYTES];
    size_t filled = 0;
    for (;;) {
        ssize_t n = read(fd, buf + filled, FRAME_BYTES - filled);
        if (n <= 0) break;
        filled += (size_t)n;
        if (filled < FRAME_BYTES) continue;
        filled = 0;
        int16_t *pcm = (int16_t *)buf;
        sr_ring_write(&gUpRing, pcm, FRAME_SAMPLES);
        long uf = atomic_fetch_add(&gUpFrames,1)+1;
        if (uf % 250 == 0) sr_hook_log("audio","uplink frames=%ld downlink frames=%ld",uf,atomic_load(&gDownFrames));
        atomic_store(&gUplinkSeen, 1);
    }
    atomic_store(&gUplinkSeen, 0);
    pthread_mutex_lock(&gSockLock);
    if (gClientFd == fd) gClientFd = -1;
    pthread_mutex_unlock(&gSockLock);
    close(fd);
    return NULL;
}

static void *accept_loop(void *arg) {
    int listenFd = arg ? *(int*)arg : gListenFd;
    for (;;) {
        int fd = accept(listenFd, NULL, NULL);
        if (fd < 0) {
            if (errno == EINTR) continue;
            usleep(200 * 1000);
            continue;
        }
        pthread_mutex_lock(&gSockLock);
        if (gClientFd >= 0) close(gClientFd);
        gClientFd = fd;
        pthread_mutex_unlock(&gSockLock);
        pthread_t th;
        if (pthread_create(&th, NULL, audio_client_reader, (void *)(intptr_t)fd) == 0)
            pthread_detach(th);
    }
    return NULL;
}

static int bind_one(const char *path){
 unlink(path); int fd=socket(AF_UNIX,SOCK_STREAM,0);
 if(fd<0){sr_hook_log("audio","socket() failed errno=%d %s",errno,strerror(errno));return -1;}
 struct sockaddr_un addr;memset(&addr,0,sizeof(addr));addr.sun_family=AF_UNIX;strncpy(addr.sun_path,path,sizeof(addr.sun_path)-1);
 if(bind(fd,(struct sockaddr*)&addr,sizeof(addr))!=0){sr_hook_log("audio","bind %s failed errno=%d %s (sandbox?)",path,errno,strerror(errno));close(fd);return -1;}
 chmod(path,0666); if(listen(fd,2)!=0){close(fd);return -1;} sr_hook_log("audio","listening on %s",path); return fd;}
static int bind_tcp(int port){
 int fd=socket(AF_INET,SOCK_STREAM,0); if(fd<0){sr_hook_log("audio","tcp socket failed errno=%d %s",errno,strerror(errno));return -1;}
 int one=1; setsockopt(fd,SOL_SOCKET,SO_REUSEADDR,&one,sizeof(one));
 struct sockaddr_in a;memset(&a,0,sizeof(a));a.sin_family=AF_INET;a.sin_port=htons(port);a.sin_addr.s_addr=htonl(INADDR_LOOPBACK);
 if(bind(fd,(struct sockaddr*)&a,sizeof(a))!=0){sr_hook_log("audio","tcp bind 127.0.0.1:%d failed errno=%d %s",port,errno,strerror(errno));close(fd);return -1;}
 if(listen(fd,4)!=0){close(fd);return -1;} sr_hook_log("audio","listening tcp 127.0.0.1:%d",port); return fd;}
static void start_audio_server(void) {
 int started=0; int tfd=bind_tcp(18766);
 if(tfd>=0){gListenFd=tfd;int *arg=(int*)malloc(sizeof(int));*arg=tfd;pthread_t th;if(pthread_create(&th,NULL,accept_loop,arg)==0)pthread_detach(th);started=1;}
 mkdir("/var/jb/tmp",0777); const char *paths[]={AUDIO_SOCK,AUDIO_SOCK_ALT};
 for(int i=0;i<2;i++){int fd=bind_one(paths[i]); if(fd<0)continue; int *arg=(int*)malloc(sizeof(int));*arg=fd; pthread_t th; if(pthread_create(&th,NULL,accept_loop,arg)==0)pthread_detach(th); started=1;}
 if(started){pthread_t th; if(pthread_create(&th,NULL,sender_loop,NULL)==0)pthread_detach(th);}
}
// ---------------------------------------------------------------------------
// Resampling + format helpers
// ---------------------------------------------------------------------------

// Linear resampler between inRate and outRate, mono.
static uint32_t resample_mono(const float *in, uint32_t inCount, int inRate,
                              float *out, uint32_t outCap, int outRate) {
    if (inRate <= 0 || outRate <= 0 || inCount == 0) return 0;
    if (inRate == outRate) {
        uint32_t n = inCount < outCap ? inCount : outCap;
        memcpy(out, in, n * sizeof(float));
        return n;
    }
    uint32_t outCount = (uint32_t)(((uint64_t)inCount * outRate) / inRate);
    if (outCount > outCap) outCount = outCap;
    for (uint32_t i = 0; i < outCount; i++) {
        double pos = (double)i * inRate / outRate;
        uint32_t i0 = (uint32_t)pos;
        float frac = (float)(pos - i0);
        if (i0 + 1 < inCount)
            out[i] = in[i0] * (1.0f - frac) + in[i0 + 1] * frac;
        else
            out[i] = in[inCount - 1];
    }
    return outCount;
}


static OSStatus (*orig_AudioUnitGetProperty)(AudioUnit, AudioUnitPropertyID, AudioUnitScope, AudioUnitElement, void *, UInt32 *);
static OSStatus hook_AudioUnitGetProperty(AudioUnit u,AudioUnitPropertyID i,AudioUnitScope sc,AudioUnitElement e,void*d,UInt32*z){return orig_AudioUnitGetProperty(u,i,sc,e,d,z);}
// Per-unit/bus format: global rate was overwritten by unrelated 48kHz
// mediaserverd units, resampling 16kHz call audio by 3x (silent/garbled).
static int query_format(AudioUnit unit, UInt32 bus, AudioStreamBasicDescription *out) {
    memset(out,0,sizeof(*out)); UInt32 size=sizeof(*out);
    if (!orig_AudioUnitGetProperty) return 0;
    AudioUnitScope scopes[2]={kAudioUnitScope_Output,kAudioUnitScope_Input};
    for(int i=0;i<2;i++){ size=sizeof(*out);
      if(orig_AudioUnitGetProperty(unit,kAudioUnitProperty_StreamFormat,scopes[i],bus,out,&size)==noErr && out->mSampleRate>0) return 1; }
    return 0;
}
static float read_sample(const uint8_t *p, const AudioStreamBasicDescription *f) {
    if (f->mFormatFlags & kAudioFormatFlagIsFloat) {
        if (f->mBitsPerChannel==64) { double v; memcpy(&v,p,8); return (float)v; }
        float v; memcpy(&v,p,4); return v;
    }
    if (f->mBitsPerChannel==16) { int16_t v; memcpy(&v,p,2); return v/32768.0f; }
    if (f->mBitsPerChannel==32) { int32_t v; memcpy(&v,p,4); return v/2147483648.0f; }
    if (f->mBitsPerChannel==24) { int32_t v=(p[0]|(p[1]<<8)|(p[2]<<16)); if(v&0x800000)v-=0x1000000; return v/8388608.0f; }
    return 0;
}
static void write_sample(uint8_t *p, const AudioStreamBasicDescription *f, float v) {
    if(v>1)v=1; if(v<-1)v=-1;
    if (f->mFormatFlags & kAudioFormatFlagIsFloat) {
        if (f->mBitsPerChannel==64) { double d=v; memcpy(p,&d,8); } else memcpy(p,&v,4); return;
    }
    if (f->mBitsPerChannel==16) { int16_t x=(int16_t)lrintf(v*32767); memcpy(p,&x,2); }
    else if (f->mBitsPerChannel==32) { int32_t x=(int32_t)lrint((double)v*2147483647.0); memcpy(p,&x,4); }
    else if (f->mBitsPerChannel==24) { int32_t x=(int32_t)lrintf(v*8388607); p[0]=x;p[1]=x>>8;p[2]=x>>16; }
}
// Downmix any interleaved/non-interleaved float/int format to mono float.
static uint32_t buffer_to_mono(AudioBufferList *io, UInt32 frames, const AudioStreamBasicDescription *f, float *out, uint32_t cap, float *peakOut) {
    uint32_t ch=f->mChannelsPerFrame; if(ch==0)ch=io->mNumberBuffers; if(ch==0||ch>8)ch=1;
    uint32_t bytes=(f->mBitsPerChannel+7)/8; if(bytes==0)bytes=4;
    uint32_t n=frames<cap?frames:cap; float peak=0;
    int nonInter=(f->mFormatFlags & kAudioFormatFlagIsNonInterleaved)!=0 || io->mNumberBuffers>=ch;
    for(uint32_t i=0;i<n;i++){ float sum=0; uint32_t used=0;
      for(uint32_t c=0;c<ch;c++){ const uint8_t *base=NULL; uint32_t off=0;
        if(nonInter && c<io->mNumberBuffers){base=(uint8_t*)io->mBuffers[c].mData; off=i*bytes; if(off+bytes>io->mBuffers[c].mDataByteSize)continue;}
        else {base=(uint8_t*)io->mBuffers[0].mData; off=(i*ch+c)*bytes; if(off+bytes>io->mBuffers[0].mDataByteSize)continue;}
        if(!base)continue; sum+=read_sample(base+off,f); used++; }
      out[i]=used?sum/used:0; float a=fabsf(out[i]); if(a>peak)peak=a; }
    *peakOut=peak; return n;
}
static void mono_to_buffer(AudioBufferList *io, UInt32 frames, const AudioStreamBasicDescription *f, const float *in, uint32_t inCount) {
    uint32_t ch=f->mChannelsPerFrame; if(ch==0)ch=io->mNumberBuffers; if(ch==0||ch>8)ch=1;
    uint32_t bytes=(f->mBitsPerChannel+7)/8; if(bytes==0)bytes=4;
    int nonInter=(f->mFormatFlags & kAudioFormatFlagIsNonInterleaved)!=0 || io->mNumberBuffers>=ch;
    for(uint32_t i=0;i<frames;i++){ float v=i<inCount?in[i]:0;
      for(uint32_t c=0;c<ch;c++){ uint8_t *base=NULL; uint32_t off=0;
        if(nonInter && c<io->mNumberBuffers){base=(uint8_t*)io->mBuffers[c].mData; off=i*bytes; if(off+bytes>io->mBuffers[c].mDataByteSize)continue;}
        else {base=(uint8_t*)io->mBuffers[0].mData; off=(i*ch+c)*bytes; if(off+bytes>io->mBuffers[0].mDataByteSize)continue;}
        if(base)write_sample(base+off,f,v); } }
}

// ---------------------------------------------------------------------------
// AudioUnitRender hook
// ---------------------------------------------------------------------------

static OSStatus (*orig_AudioUnitRender)(AudioUnit, AudioUnitRenderActionFlags *,
                                        const AudioTimeStamp *, UInt32, UInt32,
                                        AudioBufferList *);

static OSStatus hook_AudioUnitRender(AudioUnit unit, AudioUnitRenderActionFlags *flags,
                                     const AudioTimeStamp *ts, UInt32 bus,
                                     UInt32 frames, AudioBufferList *ioData) {
    OSStatus st = orig_AudioUnitRender(unit, flags, ts, bus, frames, ioData);
    if (st != noErr || ioData == NULL || frames == 0 || ioData->mNumberBuffers < 1) return st;
    AudioStreamBasicDescription fmt;
    if (!query_format(unit,bus,&fmt)) {
        memset(&fmt,0,sizeof(fmt)); fmt.mSampleRate=atomic_load(&gHwRate);
        fmt.mChannelsPerFrame=ioData->mNumberBuffers; fmt.mBitsPerChannel=32;
        fmt.mFormatFlags=kAudioFormatFlagIsFloat|kAudioFormatFlagIsPacked;
        // Heuristic: int16 misread as float is near-zero; detect it.
        int16_t *raw=(int16_t*)ioData->mBuffers[0].mData; int ip=0; float fp=0;
        uint32_t cnt=ioData->mBuffers[0].mDataByteSize/2; if(cnt>2048)cnt=2048;
        for(uint32_t i=0;i<cnt;i++){int a=abs(raw[i]); if(a>ip)ip=a;}
        float *fr=(float*)ioData->mBuffers[0].mData; uint32_t fc=cnt/2;
        for(uint32_t i=0;i<fc;i++){float a=fabsf(fr[i]); if(a>fp&&a<10)fp=a;}
        if(fp<0.0001f && ip>100){fmt.mBitsPerChannel=16; fmt.mFormatFlags=kAudioFormatFlagIsSignedInteger|kAudioFormatFlagIsPacked;}
    }
    int rate=(int)fmt.mSampleRate; if(rate<=0)rate=16000;
    if(bus==0){atomic_store(&gFmtRate,rate);atomic_store(&gFmtChannels,fmt.mChannelsPerFrame);
      atomic_store(&gFmtBits,fmt.mBitsPerChannel);atomic_store(&gFmtFlags,(int)fmt.mFormatFlags);}
    if (bus == 0) {
        float src[4096], tmp[4096], peak=0;
        uint32_t count=buffer_to_mono(ioData,frames,&fmt,src,4096,&peak);
        if(count==0)return st;
        atomic_store(&gDownPeakMilli,(int)(peak*1000));
        // AGC: cellular float can sit at -30dB; lift toward 0.5 peak, max 12x.
        float gain=atomic_load(&gGainMilli)/1000.0f;
        if(peak>0.002f){float want=0.5f/peak; if(want<1)want=1; if(want>12)want=12;
          gain = want<gain ? gain*0.7f+want*0.3f : gain*0.95f+want*0.05f;
          atomic_store(&gGainMilli,(int)(gain*1000));}
        for(uint32_t i=0;i<count;i++){float v=src[i]*gain; src[i]=v/(1+fabsf(v)*0.25f);} // soft limit
        uint32_t got=resample_mono(src,count,rate,tmp,4096,16000);
        int16_t pcm[4096];
        for(uint32_t i=0;i<got;i++){float v=tmp[i]; if(v>1)v=1; if(v<-1)v=-1; pcm[i]=(int16_t)lrintf(v*32767.0f);}
        if(got>0)sr_ring_write(&gDownRing,pcm,got);
        if(atomic_load(&gUplinkSeen)) for(uint32_t i=0;i<ioData->mNumberBuffers;i++)
            if(ioData->mBuffers[i].mData)memset(ioData->mBuffers[i].mData,0,ioData->mBuffers[i].mDataByteSize);
    } else if (bus == 1) {
        if(!atomic_load(&gUplinkSeen))return st;
        uint32_t need=(uint32_t)(((uint64_t)frames*16000)/rate)+4; if(need>4096)need=4096;
        int16_t pcm[4096]; uint32_t have=sr_ring_read(&gUpRing,pcm,need); if(have==0)return st;
        float src[4096],dst[4096],peak=0;
        for(uint32_t i=0;i<have;i++){src[i]=pcm[i]/32768.0f; float a=fabsf(src[i]); if(a>peak)peak=a;}
        atomic_store(&gUpPeakMilli,(int)(peak*1000));
        uint32_t got=resample_mono(src,have,16000,dst,4096,rate);
        mono_to_buffer(ioData,frames,&fmt,dst,got);
    }
    return st;
}

// Track the stream format sample rate (8 kHz narrowband vs 16/48 kHz).
static OSStatus (*orig_AudioUnitSetProperty)(AudioUnit, AudioUnitPropertyID,
                                             AudioUnitScope, AudioUnitElement,
                                             const void *, UInt32);
static OSStatus hook_AudioUnitSetProperty(AudioUnit unit, AudioUnitPropertyID id,
                                          AudioUnitScope scope, AudioUnitElement element,
                                          const void *data, UInt32 size) {
    if (id == kAudioUnitProperty_StreamFormat && data && size >= sizeof(AudioStreamBasicDescription)) {
        const AudioStreamBasicDescription *asbd = (const AudioStreamBasicDescription *)data;
        if (asbd->mSampleRate > 0) atomic_store(&gHwRate, (int)asbd->mSampleRate);
    }
    return orig_AudioUnitSetProperty(unit, id, scope, element, data, size);
}

__attribute__((constructor))
static void sr_audio_init(void) {
    if (!sr_proc_is("mediaserverd")) {
        sr_hook_log("ctor", "not mediaserverd, audio hook idle in this process");
        return;
    }
    sr_ring_init(&gUpRing, 16000);    // 1 s of uplink
    sr_ring_init(&gDownRing, 32000);  // 2 s of downlink
    start_audio_server();
    MSHookFunction((void *)AudioUnitRender, (void *)hook_AudioUnitRender,
                   (void **)&orig_AudioUnitRender);
    MSHookFunction((void *)AudioUnitSetProperty, (void *)hook_AudioUnitSetProperty,
                   (void **)&orig_AudioUnitSetProperty);
    MSHookFunction((void *)AudioUnitGetProperty, (void *)hook_AudioUnitGetProperty,
                   (void **)&orig_AudioUnitGetProperty);
    sr_hook_log("audio", "hooks installed render=%p setprop=%p",
                (void *)orig_AudioUnitRender, (void *)orig_AudioUnitSetProperty);
    (void)gActive;
}
