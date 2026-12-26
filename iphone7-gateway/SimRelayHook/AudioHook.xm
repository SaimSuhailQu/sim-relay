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
#include <netinet/tcp.h>
#include <arpa/inet.h>
#include <unistd.h>
#include <errno.h>
#include <pthread.h>
#include <stdatomic.h>
#include <math.h>
#include <poll.h>
#include <dlfcn.h>
#include <time.h>
#import "RingBuffer.h"
#import "HookLog.h"

#define AUDIO_SOCK "/var/jb/tmp/simrelay_audio.sock"
#define AUDIO_SOCK_ALT "/tmp/simrelay_audio.sock"
#define FRAME_SAMPLES 320          // 20 ms @ 16 kHz
#define FRAME_BYTES (FRAME_SAMPLES * 2)

static void sr_fourcc(uint32_t s, char out[5]) {
    if (!s) { strcpy(out, "none"); return; }
    for (int i = 0; i < 4; i++) {
        unsigned char c = (unsigned char)((s >> ((3 - i) * 8)) & 0xFF);
        out[i] = (c >= 32 && c <= 126) ? (char)c : '.';
    }
    out[4] = '\0';
}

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
// Per-unit selection: mediaserverd renders MANY units (mixers, converters,
// unrelated 48kHz clients). Capturing every bus-0 and zeroing it after copy
// silenced inner graph units before the outer/final unit rendered them, so
// forwarded downlink was peak=0 while voice stayed on iPhone 7 (device proof
// 2026-12-23: down=281 peak=0). Track each unit, forward ONLY the selected
// call unit, zero ONLY that unit and only after capturing non-silent audio.
typedef struct { void *unit; UInt32 bus; int rate; int ch; int bits; uint32_t subtype;
  long renders; int peakMilli; int recentPeakMilli; long lastSeen; long lastLoud; } SRUnitStat;
static SRUnitStat gUnits[48];
static pthread_mutex_t gUnitLock = PTHREAD_MUTEX_INITIALIZER;
static void *gSelectedUnit = NULL;
static UInt32 gSelectedBus = 0;
static long gSelectedSince = 0;
static _Atomic int gSendFd = -1;      // feeder -> primary downlink
// Broken-voice fix (2026-12-23, voice broken on XS + audible on iPhone 7):
// down/up rings were written by several threads (render/process/callback/
// feeder) though the ring is SPSC -> sample corruption. Serialize ring IO.
// Duplicate capture paths interleaved the same voice offset -> broken.
// One sticky selected source + feeder arbitration forwards exactly one.
// Final output unit (defr/genr/ahal) is zeroed post-render once capture
// is proven loud, so voice is only on XS.
static pthread_mutex_t gDownLock = PTHREAD_MUTEX_INITIALIZER;
static pthread_mutex_t gUpLock = PTHREAD_MUTEX_INITIALIZER;
static pthread_mutex_t gFeederLock = PTHREAD_MUTEX_INITIALIZER;
static _Atomic long gLastLoudMs = 0;
static _Atomic long gLastAudibleMs = 0; // peak>0.0008: quiet far voice still muted locally
static _Atomic long gSpeakerZeroed = 0;
static _Atomic long gInjectFrames = 0;
static void *gInjectUnit = NULL; static int gInjectPriority = -1; static long gInjectSeenMs = 0;
static uint32_t gInjectSubtype = 0;
static _Atomic long gFeederLoudMs = 0;
static _Atomic int gFeederActiveFd = -1;
static _Atomic int gFeederSilentFd = -1;
static _Atomic int gFeederSilentFrames = 0;
static _Atomic int gBind18766Ok = 0;
static _Atomic int gBind18768Ok = 0;
static _Atomic int gBind18769Ok = 0;
static _Atomic int gBindErr18766 = 0;
static _Atomic int gBindErr18768 = 0;
static _Atomic int gBindErr18769 = 0;
static _Atomic int gHookAttempts = 0;
static _Atomic int gHookMask = 0; // bit0=render bit1=setprop bit2=getprop bit3=process bit4=init
static _Atomic int gBypassFileExists = 0;
static _Atomic int gFlagFileExists = 0;
static _Atomic long gFlagAgeSec = -999;
static _Atomic int gStatBypassErrno = 0;
static _Atomic int gStatFlagErrno = 0;
static _Atomic int gFeederCount = 0;
static _Atomic long gRenderCalls = 0;
static _Atomic long gBridgeDisconnects = 0;
static long sr_now_ms(void){ struct timespec ts; clock_gettime(CLOCK_MONOTONIC,&ts); return ts.tv_sec*1000L+ts.tv_nsec/1000000L; }
// ---------------------------------------------------------------------------
// NORMAL-CALL BYPASS (kill switch, urgent fix 2026-12-23): normal calls
// made on the iPhone 7 itself had voice broken - the hook zeroed the
// selected/final unit and injected uplink whenever gUplinkSeen was set,
// and feeder processes set gUplinkSeen merely by connecting. The hook
// must be a pure pass-through unless a relay call owned by XS is live.
// Bridge writes /var/jb/tmp/simrelay_relay_active (heartbeat touch every
// 2s) only while owner+state dialing/active/holding; flag stale >5s,
// missing, or /var/jb/tmp/simrelay_bypass present (gateway-app kill
// switch) => BYPASS: no zeroing, no inject, no capture. Fail-safe: a
// crashed bridge restores normal calls within 5s by itself.
static _Atomic int gRelayActive = 0;
static _Atomic long gGateCheckedMs = 0;
static _Atomic long gLastUplinkMs = 0;
static _Atomic int gSandboxErrLogged = 0;
// ONE downlink source at a time (mediaserverd capture OR feeder). Both
// writing the ring doubled the stream: choppy, delayed, dropped voice.
static _Atomic int gSrc = 0;              // 0 none, 1 local, 2 feeder
static _Atomic long gSrcLoudMs = 0, gLocalWriteMs = 0;
static int sr_src_claim(int who, int loud){
  long now=sr_now_ms(); int cur=atomic_load(&gSrc); int ok;
  if(loud){ ok = cur==who || cur==0 || now-atomic_load(&gSrcLoudMs)>2000;
    if(ok){ atomic_store(&gSrc,who); atomic_store(&gSrcLoudMs,now); } }
  else ok = cur ? cur==who : (who==1 || now-atomic_load(&gLocalWriteMs)>500);
  if(ok && who==1) atomic_store(&gLocalWriteMs,now);
  return ok;
}
static _Atomic int gUpPriming = 1;
static _Atomic long gUpUnderruns = 0;
static void sr_reset_call_state(void);    // counters are per call
static int sr_relay_active(void){
  long now=sr_now_ms();
  if(now-atomic_load(&gGateCheckedMs)<250) return atomic_load(&gRelayActive);
  atomic_store(&gGateCheckedMs,now);
  int active=0;
  struct stat stBypass, stFlag;
  errno = 0;
  int brc = stat("/var/jb/tmp/simrelay_bypass",&stBypass);
  int berr = (brc == 0) ? 0 : errno;
  errno = 0;
  int frc = stat("/var/jb/tmp/simrelay_relay_active",&stFlag);
  int ferr = (frc == 0) ? 0 : errno;
  atomic_store(&gBypassFileExists, brc == 0 ? 1 : 0);
  atomic_store(&gFlagFileExists, frc == 0 ? 1 : 0);
  atomic_store(&gStatBypassErrno, berr);
  atomic_store(&gStatFlagErrno, ferr);
  long age = (frc == 0) ? ((long)time(NULL)-(long)stFlag.st_mtime) : -999;
  atomic_store(&gFlagAgeSec, age);
  if((berr && berr != ENOENT) || (ferr && ferr != ENOENT)){
    if(!atomic_exchange(&gSandboxErrLogged, 1))
      sr_hook_log("audio","SANDBOX/STAT ERROR bypass_errno=%d(%s) flag_errno=%d(%s) in %s - relay gate stuck BYPASS",
        berr, strerror(berr), ferr, strerror(ferr), sr_proc_name());
  }
  if(brc!=0 && frc==0 && age>=-1 && age<=5) active=1;
  int prev=atomic_exchange(&gRelayActive,active);
  if(prev!=active){
    if(active) sr_reset_call_state();
    sr_hook_log("audio","relay gate %s (%s bypass=%d flag=%d age=%lds)",active?"ACTIVE - XS owns call, capture/inject on":"BYPASS - normal call pass-through, no zero/inject/capture",sr_proc_name(),brc==0,frc==0,age);
    if(!active){ // drain stale PCM so it can never leak into a normal call
      int16_t drop[1024];
      pthread_mutex_lock(&gUpLock); while(sr_ring_read(&gUpRing,drop,1024)){} pthread_mutex_unlock(&gUpLock);
      pthread_mutex_lock(&gDownLock); while(sr_ring_read(&gDownRing,drop,1024)){} pthread_mutex_unlock(&gDownLock);
      atomic_store(&gUplinkSeen,0); gInjectUnit=NULL; gInjectPriority=-1;
      atomic_store(&gUpPriming,1);
    }
  }
  return active;
}
static int sr_uplink_fresh(void){ return sr_now_ms()-atomic_load(&gLastUplinkMs)<2000; }
static uint32_t unit_subtype(AudioUnit u);
// DIAG MODE (branch audio-diag plan, 2026-12-23): /var/jb/tmp/simrelay_diag
// disables zero+inject (capture/forward only, local call untouched),
// dumps per-unit/bus/hook raw+format, disables IO-callback capture.
// /var/jb/tmp/simrelay_diag_tone injects a clean 880Hz tone into the
// uplink instead of XS mic: caller hears clean tone = inject format/rate
// OK, fault is XS PCM/framing; tone bzumm = inject format/rate fault.
static _Atomic int gDiag = 0; static _Atomic int gDiagTone = 0;
static _Atomic long gDiagCheckedMs = 0;
static int sr_diag(void){
  long now=sr_now_ms();
  if(now-atomic_load(&gDiagCheckedMs)<500) return atomic_load(&gDiag);
  atomic_store(&gDiagCheckedMs,now);
  struct stat st;
  int d=(stat("/var/jb/tmp/simrelay_diag",&st)==0);
  int t=(stat("/var/jb/tmp/simrelay_diag_tone",&st)==0);
  if(d!=atomic_load(&gDiag)||t!=atomic_load(&gDiagTone))
    sr_hook_log("audio","DIAG mode %s tone-inject %s (%s)",d?"ON zero/inject OFF, dump on, no IO callback":"OFF",t?"ON 880Hz":"OFF",sr_proc_name());
  atomic_store(&gDiag,d); atomic_store(&gDiagTone,t);
  return d;
}
static void sr_diag_dump(const char *hook,AudioUnit unit,UInt32 bus,UInt32 frames,AudioBufferList *io,const AudioStreamBasicDescription *f,float monoPeak){
  if(!sr_diag()) return;
  static _Atomic long counter=0; if(atomic_fetch_add(&counter,1)%50) return;
  uint32_t styp=unit_subtype(unit);
  char fcc[5]; sr_fourcc(styp, fcc);
  float rawF=0; int rawI=0;
  if(io->mNumberBuffers && io->mBuffers[0].mData){
    float *fp=(float*)io->mBuffers[0].mData; int16_t *ip=(int16_t*)io->mBuffers[0].mData;
    uint32_t nf=io->mBuffers[0].mDataByteSize/4; if(nf>512)nf=512;
    for(uint32_t i=0;i<nf;i++){float a=fabsf(fp[i]); if(a>rawF&&a<10)rawF=a;}
    uint32_t ni=io->mBuffers[0].mDataByteSize/2; if(ni>512)ni=512;
    for(uint32_t i=0;i<ni;i++){int a=abs(ip[i]); if(a>rawI)rawI=a;}
  }
  sr_hook_log("diag","%s unit=%p subtype=%s bus=%u frames=%u bufs=%u bytes0=%u stride=%u rate=%d ch=%u bits=%u flags=0x%x monoPeak=%d/1000 rawFloatPeak=%d/1000 rawInt16Peak=%d selected=%d proc=%s",
    hook,unit,fcc,bus,frames,
    io->mNumberBuffers,io->mNumberBuffers?io->mBuffers[0].mDataByteSize:0,
    (frames&&io->mNumberBuffers)?io->mBuffers[0].mDataByteSize/frames:0,
    (int)f->mSampleRate,f->mChannelsPerFrame,f->mBitsPerChannel,(unsigned)f->mFormatFlags,
    (int)(monoPeak*1000),(int)(rawF*1000),rawI,
    (gSelectedUnit==(void*)unit&&gSelectedBus==bus)?1:0,sr_proc_name());
}
static void sr_down_write(const int16_t *pcm,uint32_t n){ pthread_mutex_lock(&gDownLock); sr_ring_write(&gDownRing,pcm,n); pthread_mutex_unlock(&gDownLock); }
static void sr_up_write(const int16_t *pcm,uint32_t n){ pthread_mutex_lock(&gUpLock); sr_ring_write(&gUpRing,pcm,n); pthread_mutex_unlock(&gUpLock); }
static _Atomic int gFeederFd = -1;    // primary: connected feeder process
static int gIsPrimary = 0;
static uint32_t unit_subtype(AudioUnit u){
  AudioComponent comp = AudioComponentInstanceGetComponent(u);
  if(!comp) return 0; AudioComponentDescription d; memset(&d,0,sizeof(d));
  if(AudioComponentGetDescription(comp,&d)!=noErr) return 0; return d.componentSubType;
}
static SRUnitStat* unit_stat(AudioUnit u, UInt32 bus, int rate, int ch, int bits, float peak){
  long now=(long)time(NULL); SRUnitStat *st=NULL,*empty=NULL,*oldest=NULL;
  pthread_mutex_lock(&gUnitLock);
  for(int i=0;i<48;i++){ SRUnitStat *c=&gUnits[i];
    if(c->unit==(void*)u && c->bus==bus){st=c;break;}
    if(!c->unit && !empty) empty=c;
    if(c->unit && (!oldest || c->lastSeen<oldest->lastSeen)) oldest=c; }
  if(!st){ st=empty?empty:oldest; memset(st,0,sizeof(*st)); st->unit=(void*)u; st->bus=bus; st->subtype=unit_subtype(u); }
  st->rate=rate; st->ch=ch; st->bits=bits; st->renders++; st->lastSeen=now;
  int pm=(int)(peak*1000); if(pm>st->peakMilli)st->peakMilli=pm;
  st->recentPeakMilli = pm>st->recentPeakMilli ? pm : (st->recentPeakMilli*15)/16;
  if(pm>10) st->lastLoud=now;
  pthread_mutex_unlock(&gUnitLock); return st;
}

static void sr_reset_call_state(void){
  atomic_store(&gDownFrames,0); atomic_store(&gUpFrames,0);
  atomic_store(&gDownPeakMilli,0); atomic_store(&gUpPeakMilli,0);
  atomic_store(&gSpeakerZeroed,0); atomic_store(&gInjectFrames,0);
  atomic_store(&gUpUnderruns,0); atomic_store(&gUpPriming,1);
  atomic_store(&gLastLoudMs,0); atomic_store(&gLastAudibleMs,0);
  atomic_store(&gSrc,0); atomic_store(&gSrcLoudMs,0); atomic_store(&gLocalWriteMs,0);
  pthread_mutex_lock(&gUnitLock);
  memset(gUnits,0,sizeof(gUnits)); gSelectedUnit=NULL; gSelectedBus=0; gSelectedSince=0;
  pthread_mutex_unlock(&gUnitLock);
  gInjectUnit=NULL; gInjectPriority=-1; gInjectSubtype=0;
}

// ---------------------------------------------------------------------------
// DEBUG TAP + PIN
// touch /var/jb/tmp/simrelay_tap  -> during a relay call, record 6s of every
//   unit/bus (before any zero/inject) to /var/jb/tmp/sr_tap_*.wav. Listen and
//   find which file holds the CALLER. Remove the flag to flush and re-arm.
// echo "bem2 0 16000" > /var/jb/tmp/simrelay_pin  -> force that downlink source
// echo "vpio" > /var/jb/tmp/simrelay_inject_pin   -> only that subtype gets XS mic
// ---------------------------------------------------------------------------
#define TAP_SLOTS 24
#define TAP_SECONDS 6
typedef struct { void *unit; UInt32 bus; uint32_t subtype; int rate; uint32_t n, cap; int written; int16_t *pcm; } SRTap;
static SRTap gTaps[TAP_SLOTS];
static pthread_mutex_t gTapLock = PTHREAD_MUTEX_INITIALIZER;
static _Atomic int gTapOn = 0;
static _Atomic uint32_t gPinSub = 0, gInjPinSub = 0;
static _Atomic int gPinBus = 0, gPinRate = 0;

static void sr_tap(AudioUnit unit,UInt32 bus,int rate,const float *src,uint32_t count){
  if(!atomic_load(&gTapOn) || rate<8000 || rate>48000) return;
  if(pthread_mutex_trylock(&gTapLock)) return; // never block the audio thread
  SRTap *t=NULL;
  for(int i=0;i<TAP_SLOTS;i++){ SRTap *c=&gTaps[i];
    if(c->unit==(void*)unit && c->bus==bus && c->rate==rate){t=c;break;}
    if(!c->unit && c->pcm){ c->unit=(void*)unit; c->bus=bus; c->rate=rate; c->subtype=unit_subtype(unit); c->cap=(uint32_t)rate*TAP_SECONDS; t=c; break; } }
  if(t) for(uint32_t i=0;i<count && t->n<t->cap;i++){ float v=src[i]; if(v>1)v=1; if(v<-1)v=-1; t->pcm[t->n++]=(int16_t)lrintf(v*32767.0f); }
  pthread_mutex_unlock(&gTapLock);
}
static void sr_wav_write(const SRTap *t){
  char fcc[5]; sr_fourcc(t->subtype,fcc); char path[256];
  snprintf(path,sizeof(path),"/var/jb/tmp/sr_tap_%s_%s_b%u_%d_%p.wav",sr_proc_name(),fcc,(unsigned)t->bus,t->rate,t->unit);
  FILE *f=fopen(path,"wb"); if(!f){ sr_hook_log("tap","cannot write %s errno=%d",path,errno); return; }
  uint32_t data=t->n*2, riff=36+data, fl=16, sr=(uint32_t)t->rate, br=sr*2; uint16_t pcmf=1, ch=1, al=2, bits=16;
  fwrite("RIFF",1,4,f); fwrite(&riff,4,1,f); fwrite("WAVEfmt ",1,8,f); fwrite(&fl,4,1,f);
  fwrite(&pcmf,2,1,f); fwrite(&ch,2,1,f); fwrite(&sr,4,1,f); fwrite(&br,4,1,f); fwrite(&al,2,1,f); fwrite(&bits,2,1,f);
  fwrite("data",1,4,f); fwrite(&data,4,1,f); fwrite(t->pcm,2,t->n,f); fclose(f); chmod(path,0644);
  int peak=0; for(uint32_t i=0;i<t->n;i++){int a=abs(t->pcm[i]); if(a>peak)peak=a;}
  sr_hook_log("tap","wrote %s samples=%u peak=%d/32767",path,t->n,peak);
}
static void sr_read_pin(void){
  char a[8]={0}; int bus=0, rate=0; uint32_t sub=0, inj=0;
  FILE *f=fopen("/var/jb/tmp/simrelay_pin","r");
  if(f){ if(fscanf(f,"%4s %d %d",a,&bus,&rate)==3 && strlen(a)==4) sub=((uint32_t)a[0]<<24)|((uint32_t)a[1]<<16)|((uint32_t)a[2]<<8)|(uint32_t)a[3]; fclose(f); }
  atomic_store(&gPinBus,bus); atomic_store(&gPinRate,rate); atomic_store(&gPinSub,sub);
  memset(a,0,sizeof(a)); f=fopen("/var/jb/tmp/simrelay_inject_pin","r");
  if(f){ if(fscanf(f,"%4s",a)==1 && strlen(a)==4) inj=((uint32_t)a[0]<<24)|((uint32_t)a[1]<<16)|((uint32_t)a[2]<<8)|(uint32_t)a[3]; fclose(f); }
  atomic_store(&gInjPinSub,inj);
}
static void sr_tap_poll(void){
  struct stat st; int on=(stat("/var/jb/tmp/simrelay_tap",&st)==0);
  pthread_mutex_lock(&gTapLock);
  if(on && !atomic_load(&gTapOn)){
    for(int i=0;i<TAP_SLOTS;i++){ memset(&gTaps[i],0,sizeof(SRTap)); gTaps[i].pcm=(int16_t*)malloc(48000*TAP_SECONDS*2); }
    atomic_store(&gTapOn,1); }
  int flush=!on && atomic_load(&gTapOn);
  if(flush) atomic_store(&gTapOn,0);
  pthread_mutex_unlock(&gTapLock);
  // A full (or flushed) slot is no longer appended to, so write unlocked.
  for(int i=0;i<TAP_SLOTS;i++){ SRTap *t=&gTaps[i];
    pthread_mutex_lock(&gTapLock); int due=t->pcm && t->unit && !t->written && t->n && (flush || t->n>=t->cap); pthread_mutex_unlock(&gTapLock);
    if(due){ sr_wav_write(t); t->written=1; }
    if(flush){ pthread_mutex_lock(&gTapLock); free(t->pcm); memset(t,0,sizeof(*t)); pthread_mutex_unlock(&gTapLock); } }
}
static void *sr_debug_loop(void *arg){ (void)arg; for(;;){ sr_read_pin(); sr_tap_poll(); usleep(500*1000); } return NULL; }

// ---------------------------------------------------------------------------
// Socket side: server for the bridge
// ---------------------------------------------------------------------------

static int send_all(int fd, const uint8_t *p, size_t left) {
    while (left > 0) {
        ssize_t n = write(fd, p, left);
        if (n <= 0) {
            if (n < 0 && errno == EINTR) continue;
            return -1;
        }
        p += n;
        left -= (size_t)n;
    }
    return 0;
}

static void *sender_loop(void *arg) {
    (void)arg;
    int16_t frame[FRAME_SAMPLES];
    uint32_t filled = 0;
    for (;;) {
        pthread_mutex_lock(&gDownLock);
        uint32_t avail = sr_ring_avail(&gDownRing);
        if (filled == 0 && avail > 9600) { // >600ms stale: drop to ~120ms
            int16_t drop[1024]; uint32_t left = avail - 1920;
            while (left) { uint32_t d = left>1024?1024:left; sr_ring_read(&gDownRing, drop, d); left -= d; }
        }
        uint32_t got = sr_ring_read(&gDownRing, frame + filled, FRAME_SAMPLES - filled);
        pthread_mutex_unlock(&gDownLock);
        filled += got;
        if (filled < FRAME_SAMPLES) {
            usleep(2 * 1000);
            continue;
        }
        filled = 0;
        long df = atomic_fetch_add(&gDownFrames,1)+1;
        if (df % 250 == 0) sr_hook_log("audio","downlink frames=%ld uplink frames=%ld peak=%d/1000 gain=%d/1000 fmt rate=%d ch=%d bits=%d flags=0x%x",df,atomic_load(&gUpFrames),atomic_load(&gDownPeakMilli),atomic_load(&gGainMilli),atomic_load(&gFmtRate),atomic_load(&gFmtChannels),atomic_load(&gFmtBits),atomic_load(&gFmtFlags));
        pthread_mutex_lock(&gSockLock);
        int fd = atomic_load(&gSendFd); if(fd<0) fd = gClientFd;
        int wfd = fd >= 0 ? dup(fd) : -1;
        pthread_mutex_unlock(&gSockLock);
        if (wfd >= 0) {
            if (send_all(wfd, (const uint8_t *)frame, FRAME_BYTES) != 0) shutdown(wfd, SHUT_RDWR); // reader thread cleans up
            close(wfd);
        }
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
        sr_up_write(pcm, FRAME_SAMPLES);
        pthread_mutex_lock(&gFeederLock);
        int ffd=atomic_load(&gFeederActiveFd); if(ffd<0) ffd=atomic_load(&gFeederFd);
        if(ffd>=0) (void)send_all(ffd, buf, FRAME_BYTES);
        pthread_mutex_unlock(&gFeederLock);
        long uf = atomic_fetch_add(&gUpFrames,1)+1;
        if (uf % 250 == 0) sr_hook_log("audio","uplink frames=%ld downlink frames=%ld",uf,atomic_load(&gDownFrames));
        atomic_store(&gUplinkSeen, 1); atomic_store(&gLastUplinkMs, sr_now_ms());
    }
    pthread_mutex_lock(&gSockLock);
    if (gClientFd == fd) {
        gClientFd = -1;
        atomic_store(&gUplinkSeen, 0);
        atomic_fetch_add(&gBridgeDisconnects, 1);
        sr_hook_log("audio","bridge audio client disconnected");
    }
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
        int one=1; setsockopt(fd,IPPROTO_TCP,TCP_NODELAY,&one,sizeof(one));
#ifdef SO_NOSIGPIPE
        setsockopt(fd,SOL_SOCKET,SO_NOSIGPIPE,&one,sizeof(one));
#endif
        // Guard against legacy bare TCP health probes kicking the live bridge:
        // if a client is already connected, wait up to 250ms; if the new socket
        // closes right away (POLLHUP/EOF), ignore it and keep the live bridge!
        pthread_mutex_lock(&gSockLock);
        int existing = gClientFd;
        pthread_mutex_unlock(&gSockLock);
        if (existing >= 0) {
            struct pollfd pfd = {fd, POLLIN, 0};
            int pr = poll(&pfd, 1, 250);
            if (pr > 0) {
                char peek;
                ssize_t pn = recv(fd, &peek, 1, MSG_PEEK | MSG_DONTWAIT);
                if (pn == 0 || (pn < 0 && errno != EAGAIN && errno != EWOULDBLOCK)) {
                    close(fd);
                    continue; // bare probe closed immediately — keep live bridge!
                }
            }
        }
        pthread_mutex_lock(&gSockLock);
        if (gClientFd >= 0) { close(gClientFd); atomic_fetch_add(&gBridgeDisconnects, 1); }
        gClientFd = fd;
        pthread_mutex_unlock(&gSockLock);
        sr_hook_log("audio","bridge audio client connected fd=%d", fd);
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
 chmod(path,0666); if(listen(fd,4)!=0){close(fd);return -1;} sr_hook_log("audio","listening on %s",path); return fd;}
static int bind_tcp_err(int port, int *errOut){
 int fd=socket(AF_INET,SOCK_STREAM,0); if(fd<0){if(errOut)*errOut=errno;return -1;}
 int one=1; setsockopt(fd,SOL_SOCKET,SO_REUSEADDR,&one,sizeof(one));
 struct sockaddr_in a;memset(&a,0,sizeof(a));a.sin_family=AF_INET;a.sin_port=htons(port);a.sin_addr.s_addr=htonl(INADDR_LOOPBACK);
 if(bind(fd,(struct sockaddr*)&a,sizeof(a))!=0){if(errOut)*errOut=errno;close(fd);return -1;}
 if(listen(fd,8)!=0){if(errOut)*errOut=errno;close(fd);return -1;} if(errOut)*errOut=0; return fd;}

static NSString *sr_audio_diag_json(void) {
    long nowMs = sr_now_ms();
    long lastLoud = atomic_load(&gLastLoudMs);
    long lastUp = atomic_load(&gLastUplinkMs);
    // Refresh gate snapshot on demand.
    int relayActive = sr_relay_active();
    NSMutableArray *units = [NSMutableArray array];
    long nowSec = (long)time(NULL);
    char selFcc[5] = "none";
    pthread_mutex_lock(&gUnitLock);
    for (int i = 0; i < 48; i++) {
        SRUnitStat *c = &gUnits[i];
        if (!c->unit) continue;
        if (gSelectedUnit && c->unit == gSelectedUnit && c->bus == gSelectedBus) {
            sr_fourcc(c->subtype, selFcc);
        }
        if (nowSec - c->lastSeen > 30) continue;
        char fcc[5]; sr_fourcc(c->subtype, fcc);
        [units addObject:@{
            @"unit": [NSString stringWithFormat:@"%p", c->unit],
            @"bus": @(c->bus),
            @"subtype": [NSString stringWithUTF8String:fcc],
            @"rate": @(c->rate),
            @"ch": @(c->ch),
            @"bits": @(c->bits),
            @"renders": @(c->renders),
            @"peak": @(c->peakMilli),
            @"recent": @(c->recentPeakMilli),
            @"selected": @(gSelectedUnit == c->unit && gSelectedBus == c->bus),
            @"loudAgoSec": @(c->lastLoud > 0 ? nowSec - c->lastLoud : -1),
        }];
    }
    pthread_mutex_unlock(&gUnitLock);
    char injFcc[5]; sr_fourcc(gInjectSubtype, injFcc);
    pthread_mutex_lock(&gSockLock);
    BOOL bridgeConn = (gClientFd >= 0);
    pthread_mutex_unlock(&gSockLock);
    NSDictionary *o = @{
        @"ok": @YES,
        @"proc": [NSString stringWithUTF8String:sr_proc_name()],
        @"pid": @((int)getpid()),
        @"bind18766": @(atomic_load(&gBind18766Ok) == 1),
        @"bind18768": @(atomic_load(&gBind18768Ok) == 1),
        @"bind18769": @(atomic_load(&gBind18769Ok) == 1),
        @"bindErr18766": @(atomic_load(&gBindErr18766)),
        @"bindErr18768": @(atomic_load(&gBindErr18768)),
        @"bindErr18769": @(atomic_load(&gBindErr18769)),
        @"hookAttempts": @(atomic_load(&gHookAttempts)),
        @"hookMask": @(atomic_load(&gHookMask)),
        @"renderCalls": @(atomic_load(&gRenderCalls)),
        @"relayActive": @(relayActive == 1),
        @"bypassFile": @(atomic_load(&gBypassFileExists) == 1),
        @"flagFile": @(atomic_load(&gFlagFileExists) == 1),
        @"flagAgeSec": @(atomic_load(&gFlagAgeSec)),
        @"statBypassErrno": @(atomic_load(&gStatBypassErrno)),
        @"statFlagErrno": @(atomic_load(&gStatFlagErrno)),
        @"diag": @(sr_diag() == 1),
        @"diagTone": @(atomic_load(&gDiagTone) == 1),
        @"bridgeConnected": @(bridgeConn),
        @"bridgeDisconnects": @(atomic_load(&gBridgeDisconnects)),
        @"feederCount": @(atomic_load(&gFeederCount)),
        @"feederActive": @(atomic_load(&gFeederActiveFd) >= 0),
        @"downFrames": @(atomic_load(&gDownFrames)),
        @"upFrames": @(atomic_load(&gUpFrames)),
        @"downPeak": @(atomic_load(&gDownPeakMilli)),
        @"upPeak": @(atomic_load(&gUpPeakMilli)),
        @"fmtRate": @(atomic_load(&gFmtRate)),
        @"fmtCh": @(atomic_load(&gFmtChannels)),
        @"fmtBits": @(atomic_load(&gFmtBits)),
        @"selectedUnit": gSelectedUnit ? [NSString stringWithFormat:@"%p", gSelectedUnit] : @"none",
        @"selectedBus": @(gSelectedBus),
        @"selectedSubtype": [NSString stringWithUTF8String:selFcc],
        @"lastLoudAgoMs": @(lastLoud > 0 ? nowMs - lastLoud : -1),
        @"lastAudibleAgoMs": @(atomic_load(&gLastAudibleMs) > 0 ? nowMs - atomic_load(&gLastAudibleMs) : -1),
        @"speakerZeroed": @(atomic_load(&gSpeakerZeroed)),
        @"injectFrames": @(atomic_load(&gInjectFrames)),
        @"upUnderruns": @(atomic_load(&gUpUnderruns)),
        @"downSource": @(atomic_load(&gSrc)),
        @"tap": @(atomic_load(&gTapOn) == 1),
        @"pinned": @(atomic_load(&gPinSub) != 0),
        @"injectSubtype": [NSString stringWithUTF8String:injFcc],
        @"lastUplinkAgoMs": @(lastUp > 0 ? nowMs - lastUp : -1),
        @"units": units,
    };
    NSData *j = [NSJSONSerialization dataWithJSONObject:o options:0 error:nil];
    return j ? [[NSString alloc] initWithData:j encoding:NSUTF8StringEncoding] : @"{}";
}

static void *feeder_accept_loop(void *arg); // defined below (feeder section)

static void *diag_accept_loop(void *arg) {
    int lfd = *(int *)arg; free(arg);
    for (;;) {
        int fd = accept(lfd, NULL, NULL);
        if (fd < 0) { if (errno != EINTR) usleep(200 * 1000); continue; }
#ifdef SO_NOSIGPIPE
        int one = 1; setsockopt(fd, SOL_SOCKET, SO_NOSIGPIPE, &one, sizeof(one));
#endif
        NSString *line = nil;
        @try { line = [sr_audio_diag_json() stringByAppendingString:@"\n"]; }
        @catch (NSException *e) { line = nil; }
        if (!line || line.length < 3)
            line = [NSString stringWithFormat:@"{\"ok\":true,\"pid\":%d,\"hookMask\":%d,\"diagFallback\":true}\n", (int)getpid(), atomic_load(&gHookMask)];
        const uint8_t *b = (const uint8_t *)line.UTF8String;
        if (b) (void)send_all(fd, b, strlen((const char *)b));
        close(fd);
    }
    return NULL;
}

static void *audio_bind_retry_thread(void *arg) {
    int port = *(int *)arg; free(arg);
    // Retry FOREVER (v0.5.16): after userspace reboot an old mediaserverd
    // can hold 18766/18768 while the new instance binds only 18769; the
    // old 60s give-up left Doctor culprits hookMask/bind/bridge forever
    // until another reboot. When the old holder dies we take over alone.
    for (int i = 0;; i++) {
        int err = 0;
        int fd = bind_tcp_err(port, &err);
        if (port == 18766) atomic_store(&gBindErr18766, err);
        else if (port == 18768) atomic_store(&gBindErr18768, err);
        else if (port == 18769) atomic_store(&gBindErr18769, err);
        if (fd >= 0) {
            if (port == 18766) {
                atomic_store(&gBind18766Ok, 1);
                gListenFd = fd;
                int *pa = (int *)malloc(sizeof(int)); *pa = fd;
                pthread_t th; if (pthread_create(&th, NULL, accept_loop, pa) == 0) pthread_detach(th);
            } else if (port == 18768) {
                atomic_store(&gBind18768Ok, 1);
                int *pa = (int *)malloc(sizeof(int)); *pa = fd;
                pthread_t th; if (pthread_create(&th, NULL, feeder_accept_loop, pa) == 0) pthread_detach(th);
            } else if (port == 18769) {
                atomic_store(&gBind18769Ok, 1);
                int *pa = (int *)malloc(sizeof(int)); *pa = fd;
                pthread_t th; if (pthread_create(&th, NULL, diag_accept_loop, pa) == 0) pthread_detach(th);
            }
            sr_hook_log("audio", "tcp %d listening after %d retr%s (bind-retry-forever)", port, i, i == 1 ? "y" : "ies");
            return NULL;
        }
        if (i == 0 || i % 30 == 29)
            sr_hook_log("audio", "tcp %d bind failed errno=%d %s attempt=%d - retrying forever", port, err, strerror(err), i + 1);
        sleep(i < 10 ? 1 : 5);
    }
}
static void start_bind_retry(int port) {
    int *p = (int *)malloc(sizeof(int)); *p = port;
    pthread_t th; if (pthread_create(&th, NULL, audio_bind_retry_thread, p) == 0) pthread_detach(th);
}
static void start_audio_server(void) {
    start_bind_retry(18766); // bridge PCM socket (protected against probes)
    start_bind_retry(18768); // feeder IPC socket
    start_bind_retry(18769); // read-only health/diag JSON (never touches bridge!)
    mkdir("/var/jb/tmp",0777);
    const char *paths[]={AUDIO_SOCK,AUDIO_SOCK_ALT};
    for(int i=0;i<2;i++){int fd=bind_one(paths[i]); if(fd<0)continue; int *arg=(int*)malloc(sizeof(int));*arg=fd; pthread_t th; if(pthread_create(&th,NULL,accept_loop,arg)==0)pthread_detach(th);}
    pthread_t th; if(pthread_create(&th,NULL,sender_loop,NULL)==0)pthread_detach(th);
}

// Feeder process (callservicesd only; never CommCenter): if call audio lives there instead of mediaserverd
// (device proof: only defr bus0 renders in mediaserverd, peak=0), the
// feeder forwards captured downlink PCM to mediaserverd on 18768 and
// receives uplink PCM back. Primary merges feeder downlink into bridge.
static void *feeder_reader_primary(void *arg){ int fd=(int)(intptr_t)arg; uint8_t buf[FRAME_BYTES]; size_t filled=0;
  int one=1; setsockopt(fd,IPPROTO_TCP,TCP_NODELAY,&one,sizeof(one));
  for(;;){ ssize_t n=read(fd,buf+filled,FRAME_BYTES-filled); if(n<=0)break; filled+=n; if(filled<FRAME_BYTES)continue; filled=0;
    int16_t *pcm=(int16_t*)buf; int peak=0; for(int i=0;i<FRAME_SAMPLES;i++){int a=abs(pcm[i]); if(a>peak)peak=a;}
    long now=sr_now_ms(); int active=atomic_load(&gFeederActiveFd);
    if(peak>50){ // loud: claim unless another feeder was loud <5s ago
      if(sr_diag() && active>=0 && active!=fd) continue; // diag: ONE feeder, sticky
      if(active>=0 && active!=fd && now-atomic_load(&gFeederLoudMs)<5000) continue;
      if(active!=fd){ atomic_store(&gFeederActiveFd,fd); sr_hook_log("audio","feeder active fd=%d peak=%d",fd,peak); }
      atomic_store(&gFeederLoudMs,now); atomic_store(&gLastLoudMs,now); atomic_store(&gLastAudibleMs,now);
    } else if(active>=0 && active!=fd) continue; // duplicate silence inserts gaps
    else if(active<0){
      // Quiet ringback/silence must still flow or XS down stays 0:
      // first feeder delivering 25 continuous frames (500ms) claims.
      if(atomic_load(&gFeederSilentFd)!=fd){atomic_store(&gFeederSilentFd,fd);atomic_store(&gFeederSilentFrames,0);}
      if(atomic_fetch_add(&gFeederSilentFrames,1)+1<25) continue;
      atomic_store(&gFeederActiveFd,fd); atomic_store(&gFeederLoudMs,now);
      sr_hook_log("audio","feeder active fd=%d (quiet claim)",fd);
    }
    if(sr_src_claim(2,peak>328)) sr_down_write(pcm,FRAME_SAMPLES); }
  pthread_mutex_lock(&gFeederLock);
  if(atomic_load(&gFeederFd)==fd)atomic_store(&gFeederFd,-1);
  if(atomic_load(&gFeederActiveFd)==fd)atomic_store(&gFeederActiveFd,-1);
  atomic_fetch_sub(&gFeederCount, 1);
  close(fd);
  pthread_mutex_unlock(&gFeederLock);
  return NULL; }
static void *feeder_accept_loop(void *arg){ int lfd=*(int*)arg; free(arg);
  for(;;){ int fd=accept(lfd,NULL,NULL); if(fd<0){usleep(200000);continue;}
#ifdef SO_NOSIGPIPE
    int one=1; setsockopt(fd,SOL_SOCKET,SO_NOSIGPIPE,&one,sizeof(one));
#endif
    // Do not close the previous feeder: several comms processes connect
    // and closing the old one caused a reconnect loop every 1-2s
    // (device log 2026-12-23), starving downlink. Arbitration by
    // gFeederActiveFd forwards exactly one.
    pthread_mutex_lock(&gFeederLock);
    atomic_store(&gFeederFd,fd);
    atomic_fetch_add(&gFeederCount, 1);
    pthread_mutex_unlock(&gFeederLock);
    sr_hook_log("audio","feeder process connected fd=%d", fd);
    pthread_t th; if(pthread_create(&th,NULL,feeder_reader_primary,(void*)(intptr_t)fd)==0)pthread_detach(th); } return NULL; }
static void *feeder_client_loop(void *arg){ (void)arg;
  for(;;){ int fd=socket(AF_INET,SOCK_STREAM,0); if(fd<0){sleep(2);continue;}
    struct sockaddr_in a;memset(&a,0,sizeof(a));a.sin_family=AF_INET;a.sin_port=htons(18768);a.sin_addr.s_addr=htonl(INADDR_LOOPBACK);
    if(connect(fd,(struct sockaddr*)&a,sizeof(a))!=0){close(fd);sleep(2);continue;}
    int one=1; setsockopt(fd,IPPROTO_TCP,TCP_NODELAY,&one,sizeof(one));
    atomic_store(&gSendFd,fd); // NOT uplinkSeen: connecting alone broke normal calls
    sr_hook_log("audio","feeder connected to mediaserverd 18768");
    uint8_t buf[FRAME_BYTES]; size_t filled=0;
    for(;;){ ssize_t n=read(fd,buf+filled,FRAME_BYTES-filled); if(n<=0)break; filled+=n; if(filled<FRAME_BYTES)continue; filled=0;
      sr_up_write((int16_t*)buf,FRAME_SAMPLES);
      atomic_store(&gUplinkSeen,1); atomic_store(&gLastUplinkMs,sr_now_ms()); }
    atomic_store(&gSendFd,-1); atomic_store(&gUplinkSeen,0); close(fd); sleep(1); } return NULL; }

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
    // Exact-format guard (bzumm fix): ASBD queried on the wrong scope can
    // disagree with the actual buffer. Trust mDataByteSize/frames stride:
    // a single interleaved buffer whose stride is 2*bytes is stereo even
    // if ASBD says mono (reading it as mono = L/R buzz), and vice versa.
    if(frames && io->mNumberBuffers==1 && io->mBuffers[0].mDataByteSize>=frames*bytes){
      uint32_t stride=io->mBuffers[0].mDataByteSize/frames;
      if(stride==bytes) ch=1;
      else if(stride==bytes*2) ch=2;
      else if(stride==bytes*4) ch=4;
    }
    if(io->mNumberBuffers>1 && ch>io->mNumberBuffers && !(f->mFormatFlags & kAudioFormatFlagIsNonInterleaved)) ch=io->mNumberBuffers;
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
    if(frames && io->mNumberBuffers==1 && io->mBuffers[0].mDataByteSize>=frames*bytes){
      uint32_t stride=io->mBuffers[0].mDataByteSize/frames;
      if(stride==bytes) ch=1; else if(stride==bytes*2) ch=2; else if(stride==bytes*4) ch=4;
    }
    int nonInter=(f->mFormatFlags & kAudioFormatFlagIsNonInterleaved)!=0 || io->mNumberBuffers>=ch;
    for(uint32_t i=0;i<frames;i++){ float v=i<inCount?in[i]:0;
      for(uint32_t c=0;c<ch;c++){ uint8_t *base=NULL; uint32_t off=0;
        if(nonInter && c<io->mNumberBuffers){base=(uint8_t*)io->mBuffers[c].mData; off=i*bytes; if(off+bytes>io->mBuffers[c].mDataByteSize)continue;}
        else {base=(uint8_t*)io->mBuffers[0].mData; off=(i*ch+c)*bytes; if(off+bytes>io->mBuffers[0].mDataByteSize)continue;}
        if(base)write_sample(base+off,f,v); } }
}

// Sticky single-source selection: switching between duplicate paths
// (render/process/callback/feeder copies of the same voice, offset in
// time) interleaved them into broken audio. Lock while selected is
// loud; only re-select after 5s of selected silence.
static int sr_is_mic_chain(uint32_t subtype){
  // agc2/sfcl = mic AGC chain (device 2026-12-24: identical peak=378
  // across agc2/sfcl/sila while XS heard nothing, far heard XS mic).
  // sila is ambiguous (silence/mic-side copies) - deprioritised below.
  return subtype=='agc2' || subtype=='sfcl';
}
static int sr_select_source(AudioUnit unit, UInt32 bus, int rate, float peak, uint32_t subtype){
  int callRate=(rate==8000||rate==16000||rate==24000||rate==32000||rate==44100||rate==48000);
  uint32_t pin=atomic_load(&gPinSub);
  if(pin){
    if(subtype!=pin || (int)bus!=atomic_load(&gPinBus) || rate!=atomic_load(&gPinRate)) return 0;
    long t=(long)time(NULL); int alive=0; // several units may match: stick to one
    pthread_mutex_lock(&gUnitLock);
    for(int i=0;i<48;i++) if(gUnits[i].unit==gSelectedUnit && gUnits[i].bus==gSelectedBus)
      alive=gUnits[i].subtype==pin && gUnits[i].rate==rate && (int)gSelectedBus==(int)bus && t-gUnits[i].lastSeen<=1;
    pthread_mutex_unlock(&gUnitLock);
    if(!alive){ gSelectedUnit=(void*)unit; gSelectedBus=bus; gSelectedSince=t; }
    return gSelectedUnit==(void*)unit && gSelectedBus==bus;
  }
  if(sr_is_mic_chain(subtype)) return 0; // never capture mic chain as downlink
  if(!callRate || peak<=0.002f) return (gSelectedUnit==(void*)unit && gSelectedBus==bus);
  long now=(long)time(NULL);
  if(gSelectedUnit==(void*)unit && gSelectedBus==bus) return 1;
  int selRecent=0; long selLoud=0; long selSeen=0;
  pthread_mutex_lock(&gUnitLock);
  for(int i=0;i<48;i++) if(gUnits[i].unit==gSelectedUnit && gUnits[i].bus==gSelectedBus){selRecent=gUnits[i].recentPeakMilli;selLoud=gUnits[i].lastLoud;selSeen=gUnits[i].lastSeen;break;}
  pthread_mutex_unlock(&gUnitLock);
  int take=0;
  if(!gSelectedUnit) take=1;
  // Stale selected pointer from a previous call's audio graph (units are
  // recreated per call): if it has not rendered for 2s, or not been loud
  // for 3s, a loud candidate wins immediately instead of down=0.
  else if(selSeen && now-selSeen>2) take=1;
  else if(selLoud && now-selLoud>3) take=1;
  else if(!selLoud && now-gSelectedSince>3 && peak>0.01f) take=1;
  else if(now-gSelectedSince<3 && (int)(peak*1000)>selRecent*2 && selRecent>0) take=1; // early correction only
  // Wrong-unit escape (2026-12-24): selected sila recent=98 downPeak=18
  // XS silent while other units loud. A non-sila candidate >2x selected
  // recent (and >50/1000) takes over even mid-call; sila candidate only
  // takes over a silent/stale selection (handled above).
  { uint32_t selSub=0; pthread_mutex_lock(&gUnitLock);
    for(int i=0;i<48;i++) if(gUnits[i].unit==gSelectedUnit && gUnits[i].bus==gSelectedBus){selSub=gUnits[i].subtype;break;}
    pthread_mutex_unlock(&gUnitLock);
    if(subtype!='sila' && selSub=='sila' && (int)(peak*1000)>50 && (int)(peak*1000)>selRecent*2) take=1;
    if(subtype=='sila' && selSub && selSub!='sila' && selRecent>20) take=0; }
  // Mixed graph (device diag: 48k sila/spp3 + 16k nbeq/bem2/sila): a native
  // 16k call unit always beats a 48k graph unit - no decimation, no aliasing.
  { int selRate=0; pthread_mutex_lock(&gUnitLock);
    for(int i=0;i<48;i++) if(gUnits[i].unit==gSelectedUnit && gUnits[i].bus==gSelectedBus){selRate=gUnits[i].rate;break;}
    pthread_mutex_unlock(&gUnitLock);
    if(rate==16000 && selRate>16000) take=1;
    if(rate>16000 && selRate==16000) take=0; }
  if(take){
    gSelectedUnit=(void*)unit; gSelectedBus=bus; gSelectedSince=now;
    char selFcc[5]; sr_fourcc(subtype, selFcc);
    sr_hook_log("audio","selected downlink unit %p bus=%u subtype=%s rate=%d peak=%d/1000",unit,bus,
      selFcc,rate,(int)(peak*1000));
    return 1;
  }
  return 0;
}
// Stateful resampler: stateless per-chunk resampling reset phase every
// chunk (clicks/broken voice at 8/24/32/48kHz). Carry phase + last sample.
static double gRsPhase=0; static float gRsLast=0; static int gRsRate=0;
static void *gRsUnit=NULL; static UInt32 gRsBus=0;
static uint32_t sr_resample_stateful(const float *src,uint32_t count,int rate,AudioUnit unit,UInt32 bus,float *out,uint32_t cap){
  if(rate==16000){ uint32_t n=count<cap?count:cap; memcpy(out,src,n*sizeof(float)); return n; }
  if(gRsRate!=rate || gRsUnit!=(void*)unit || gRsBus!=bus){ gRsRate=rate; gRsUnit=(void*)unit; gRsBus=bus; gRsPhase=-1.0; gRsLast=count?src[0]:0; }
  double step=(double)rate/16000.0; double pos=gRsPhase; uint32_t o=0;
  // Anti-alias: linear interpolation decimating 48k->16k folds >8kHz energy
  // back as buzz (bzumm). Use a Hann-windowed sinc FIR, cutoff at output
  // Nyquist, width scaled by step. Upsampling keeps linear interp.
  int half = step>1.0 ? (int)(step*4.0) : 0;
  while(pos < (double)count-1.0 && o<cap){
    if(half>0){
      double acc=0, wsum=0;
      for(int k=-half;k<=half;k++){
        long idx=(long)floor(pos)+k; double x=(pos-(double)idx)/step;
        double sinc = (fabs(x)<1e-9)?1.0:sin(M_PI*x)/(M_PI*x);
        double win = 0.5+0.5*cos(M_PI*(double)k/(double)(half+1));
        double w=sinc*win; float v=(idx<0)?gRsLast:(idx<(long)count?src[idx]:src[count-1]);
        acc+=w*v; wsum+=w;
      }
      out[o++]=(float)(wsum!=0?acc/wsum:0);
    } else {
      long i0=(long)floor(pos); float frac=(float)(pos-(double)i0);
      float a=(i0<0)?gRsLast:src[i0]; float b=src[i0+1];
      out[o++]=a*(1.0f-frac)+b*frac;
    }
    pos+=step;
  }
  gRsPhase=pos-(double)count; if(count)gRsLast=src[count-1];
  return o;
}
static void sr_zero_buffers(AudioBufferList *io){
  for(uint32_t i=0;i<io->mNumberBuffers;i++)
    if(io->mBuffers[i].mData)memset(io->mBuffers[i].mData,0,io->mBuffers[i].mDataByteSize);
}
// Capture selected source -> down ring with gentle AGC (was 12x here +
// 3x on XS = clipping). Zero local buffer after capture so iPhone 7
// stays silent. Returns 1 if forwarded.
static int sr_capture_forward(AudioUnit unit,UInt32 bus,float *src,uint32_t count,int rate,float peak,AudioBufferList *io){
  if(!count || !sr_relay_active()) return 0; // bypass: never touch normal-call audio
  long nowMs=sr_now_ms();
  if(peak>0.01f) atomic_store(&gLastLoudMs,nowMs);
  if(peak>0.0008f) atomic_store(&gLastAudibleMs,nowMs);
  int mine = !gIsPrimary || sr_src_claim(1,peak>0.01f);
  if(mine){
    { int pm=(int)(peak*1000); int cur=atomic_load(&gDownPeakMilli);
      atomic_store(&gDownPeakMilli, pm>cur?pm:(cur*99)/100); } // decaying max, not last-chunk
    // Slow AGC (2026-12-24 downPeak=18 XS silent): gain moves 0.2%/chunk
    // toward peak 0.5FS, cap 4x - no per-chunk pumping/bzumm.
    static float srGain=1.0f; static float srRecentPeak=0;
    srRecentPeak = peak>srRecentPeak ? peak : srRecentPeak*0.995f;
    float target = srRecentPeak>0.02f ? 0.5f/srRecentPeak : 1.0f;
    if(target>4.0f)target=4.0f; if(target<1.0f)target=1.0f;
    srGain += (target-srGain)*0.002f;
    atomic_store(&gGainMilli,(int)(srGain*1000));
    float tmp[4096];
    uint32_t got=sr_resample_stateful(src,count,rate,unit,bus,tmp,4096);
    int16_t pcm[4096];
    for(uint32_t i=0;i<got;i++){ float v=tmp[i]; if(v>1)v=1; if(v<-1)v=-1; v*=srGain; if(v>1)v=1; if(v<-1)v=-1; pcm[i]=(int16_t)lrintf(v*32767.0f); }
    if(got) sr_down_write(pcm,got);
  }
  // Privacy mute (relay owner only; bypass never reaches here):
  // zero local output whenever capture is loud/recent, regardless
  // of XS mic freshness — gateway speaker must stay silent even
  // while XS user is not speaking.
  // Zero ONLY when this capture is audible/recent: zeroing a silent
  // selected inner unit starved every downstream copy (7 broken +
  // XS silent, 2026-12-26) while Doctor still saw frames flowing.
  if(io && !sr_diag() && (peak>0.0008f || nowMs-atomic_load(&gLastAudibleMs)<2000 ||
     nowMs-atomic_load(&gFeederLoudMs)<2000)){ sr_zero_buffers(io); atomic_fetch_add(&gSpeakerZeroed,1); }
  return mine;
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
    if (st != noErr || ioData == NULL || frames == 0 || ioData->mNumberBuffers < 1 || !ioData->mBuffers[0].mData) return st;
    atomic_fetch_add(&gRenderCalls, 1);
    if (!sr_relay_active()) return st; // BYPASS: normal iPhone 7 call, untouched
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
    if(sr_diag()){ float dpk=0; float dtmp[256]; buffer_to_mono(ioData,frames<256?frames:256,&fmt,dtmp,256,&dpk);
      sr_diag_dump("render",unit,bus,frames,ioData,&fmt,dpk); }
    if (bus != 1) {
        float src[4096], peak=0;
        uint32_t count=buffer_to_mono(ioData,frames,&fmt,src,4096,&peak);
        if(count==0)return st;
        sr_tap(unit,bus,rate,src,count);
        SRUnitStat *ust=unit_stat(unit,bus,rate,fmt.mChannelsPerFrame,fmt.mBitsPerChannel,peak);
        if(ust->renders%250==0) { char ufcc[5]; sr_fourcc(ust->subtype, ufcc); sr_hook_log("audio","unit %p bus=%u subtype=%s rate=%d ch=%d bits=%d renders=%ld peak=%d/1000 recent=%d/1000 selected=%d",
          unit,bus,ufcc,
          rate,fmt.mChannelsPerFrame,fmt.mBitsPerChannel,ust->renders,ust->peakMilli,ust->recentPeakMilli,
          (gSelectedUnit==(void*)unit && gSelectedBus==bus)?1:0); }
        uint32_t subtype=ust->subtype;
        int isFinal=(subtype=='defr'||subtype=='genr'||subtype=='ahal'); // true hardware-out
        int isSpeakerPath=(subtype=='vpio'||subtype=='rioc'||subtype=='auou');
        int selected=sr_select_source(unit,bus,rate,peak,subtype);
        if(!selected){
          // Final output unit: zero post-render once capture elsewhere
          // is proven loud -> voice only on XS, silent on iPhone 7.
          // (Never zero inner units: that caused peak=0 before.)
          if(bus==0 && !sr_diag() && (isFinal || (isSpeakerPath &&
             (sr_now_ms()-atomic_load(&gLastAudibleMs)<5000 ||
              sr_now_ms()-atomic_load(&gFeederLoudMs)<5000)))){
            sr_zero_buffers(ioData); atomic_fetch_add(&gSpeakerZeroed,1); }
          return st;
        }
        sr_capture_forward(unit,bus,src,count,rate,peak,ioData);
    } else if (bus == 1) {
        if(atomic_load(&gTapOn)){ float m[4096],mp=0; uint32_t mc=buffer_to_mono(ioData,frames,&fmt,m,4096,&mp); sr_tap(unit,101,rate,m,mc); }
        if(sr_diag() && atomic_load(&gDiagTone)){
          // Tone injection test: clean 880Hz at the unit's own rate.
          static double phase=0; float tone[4096]; uint32_t tn=frames<4096?frames:4096;
          for(uint32_t i=0;i<tn;i++){ tone[i]=0.3f*sinf((float)phase); phase+=2*M_PI*880.0/rate; if(phase>2*M_PI)phase-=2*M_PI; }
          mono_to_buffer(ioData,frames,&fmt,tone,tn);
          return st;
        }
        if(sr_diag()) return st; // diag: no inject, local mic untouched
        // Relay owner only (bypass returned above): local mic NEVER
        // leaks. No fresh XS mic = silence, not gateway mic.
        // Inject only into selected call unit (same vpio/rioc), never all bus-1.
        // SINGLE inject unit (mic fix 2026-12-25): selected+vpio+rioc all
        // read the same uplink ring, splitting XS mic 2-3 ways -> far side
        // heard fragmented/low voice. One sticky unit wins (vpio/rioc >
        // selected > other); every other bus-1 is zeroed, never local mic.
        uint32_t styp=unit_subtype(unit);
        uint32_t injPin=atomic_load(&gInjPinSub);
        if(injPin && styp!=injPin){ sr_zero_buffers(ioData); return st; }
        int prio=(styp=='vpio'||styp=='rioc')?3:(gSelectedUnit==(void*)unit?2:1);
        long nowMs2=sr_now_ms();
        if(gInjectUnit!=(void*)unit){
          int take=!gInjectUnit || nowMs2-gInjectSeenMs>1000 || prio>gInjectPriority;
          if(!take){ sr_zero_buffers(ioData); return st; }
          gInjectUnit=(void*)unit; gInjectPriority=prio; gInjectSubtype=styp;
          char ifcc[5]; sr_fourcc(styp,ifcc);
          sr_hook_log("audio","inject unit %p subtype=%s prio=%d (single XS mic path)",unit,ifcc,prio);
        }
        gInjectSeenMs=nowMs2;
        // mediaserverd always injects on its own mic unit. It used to mute
        // whenever a feeder captured DOWNLINK, though the feeder may have
        // no mic unit at all (XS mic lost).
        // Jitter buffer: prime 60ms, cap 200ms, consume exactly what this
        // render needs (old "+4" over-read dropped samples every callback).
        static uint32_t rem=0; static float upLast=0, upGain=1.0f, upRecent=0;
        uint64_t acc=(uint64_t)frames*16000+rem;
        uint32_t need=(uint32_t)(acc/rate);
        if(need==0 || need>4096 || frames>4096){ sr_zero_buffers(ioData); return st; }
        int16_t pcm[4096]; uint32_t have=0;
        pthread_mutex_lock(&gUpLock);
        uint32_t avail=sr_ring_avail(&gUpRing);
        if(avail>3200 && avail>need+960){ uint32_t left=avail-(need+960); while(left){ uint32_t d=left>4096?4096:left; sr_ring_read(&gUpRing,pcm,d); left-=d; } avail=need+960; }
        if(atomic_load(&gUpPriming) && avail>=need+960) atomic_store(&gUpPriming,0);
        if(!atomic_load(&gUpPriming)){
          if(avail>=need) have=sr_ring_read(&gUpRing,pcm,need);
          else { atomic_store(&gUpPriming,1); atomic_fetch_add(&gUpUnderruns,1); }
        }
        pthread_mutex_unlock(&gUpLock);
        if(!have){ upLast=0; sr_zero_buffers(ioData); return st; } // XS mic silent/absent = silence
        rem=(uint32_t)(acc%rate);
        float src[4096],dst[4096],peak=0;
        for(uint32_t i=0;i<have;i++){src[i]=pcm[i]/32768.0f; float a=fabsf(src[i]); if(a>peak)peak=a;}
        atomic_store(&gUpPeakMilli,(int)(peak*1000));
        atomic_fetch_add(&gInjectFrames,1);
        // Uplink AGC: fast enough to matter (old took ~10s), cap 6x.
        upRecent=peak>upRecent?peak:upRecent*0.995f;
        float upTarget=upRecent>0.008f?0.5f/upRecent:1.0f;
        if(upTarget>6.0f)upTarget=6.0f;
        if(upTarget<1.0f)upTarget=1.0f;
        upGain+=(upTarget-upGain)*(upTarget<upGain?0.2f:0.02f);
        for(uint32_t i=0;i<have;i++){src[i]*=upGain; if(src[i]>1)src[i]=1; if(src[i]<-1)src[i]=-1;}
        // Continuous resample: exactly `frames` outputs, carries last sample.
        for(uint32_t i=0;i<frames;i++){
          double pos=(double)(i+1)*have/frames-1.0; long i0=(long)floor(pos); float fr=(float)(pos-i0);
          float x=i0<0?upLast:src[i0]; float y=i0+1<(long)have?src[i0+1]:src[have-1];
          dst[i]=x+(y-x)*fr;
        }
        upLast=src[have-1];
        uint32_t got=frames;
        mono_to_buffer(ioData,frames,&fmt,dst,got);
    }
    return st;
}


// Alternative capture paths (defr-only peak=0 in mediaserverd):
// 1) AudioUnitProcess - classic mediaserverd call-recorder hook.
// 2) Render/input callbacks - buffer as filled by the source, before
//    the output unit mixes/zeroes it.
// Both reuse hook_AudioUnitRender's capture via a synthetic bus:
// Process=90, callback=50+element. Selection forwards only the loudest.
static OSStatus (*orig_AudioUnitProcess)(AudioUnit, AudioUnitRenderActionFlags *, const AudioTimeStamp *, UInt32, AudioBufferList *);
static OSStatus hook_AudioUnitProcess(AudioUnit unit, AudioUnitRenderActionFlags *flags, const AudioTimeStamp *ts, UInt32 frames, AudioBufferList *ioData){
    OSStatus st = orig_AudioUnitProcess(unit, flags, ts, frames, ioData);
    if(st==noErr && ioData && frames && sr_relay_active()){
        // capture copy without re-rendering: temporarily treat as bus 90
        // by calling capture path through a shallow re-entry guard:
        AudioStreamBasicDescription fmt;
        if(query_format(unit,0,&fmt) && fmt.mSampleRate>0){
            float src[4096],peak=0; uint32_t count=buffer_to_mono(ioData,frames,&fmt,src,4096,&peak);
            sr_diag_dump("process",unit,90,frames,ioData,&fmt,peak);
            sr_tap(unit,90,(int)fmt.mSampleRate,src,count);
            SRUnitStat *ust=unit_stat(unit,90,(int)fmt.mSampleRate,fmt.mChannelsPerFrame,fmt.mBitsPerChannel,peak);
            if(ust->renders%250==0) { char ufcc[5]; sr_fourcc(ust->subtype, ufcc); sr_hook_log("audio","process unit %p subtype=%s rate=%d renders=%ld peak=%d/1000",
              unit,ufcc,(int)fmt.mSampleRate,ust->renders,ust->peakMilli); }
            if(sr_select_source(unit,90,(int)fmt.mSampleRate,peak,ust->subtype))
                sr_capture_forward(unit,90,src,count,(int)fmt.mSampleRate,peak,ioData);
            else if(!sr_diag() && (ust->subtype=='defr'||ust->subtype=='genr'||ust->subtype=='ahal'||
                    ((ust->subtype=='vpio'||ust->subtype=='rioc'||ust->subtype=='auou') &&
                     (sr_now_ms()-atomic_load(&gLastAudibleMs)<5000 ||
                      sr_now_ms()-atomic_load(&gFeederLoudMs)<5000)))){
                sr_zero_buffers(ioData); atomic_fetch_add(&gSpeakerZeroed,1); } // speaker-out process copy: silent
        }
    }
    return st;
}
typedef struct { AudioUnit unit; UInt32 element; AURenderCallback proc; void *refCon; int used; AudioUnitPropertyID pid; } SRCbEntry;
static SRCbEntry gCbs[128]; static pthread_mutex_t gCbLock = PTHREAD_MUTEX_INITIALIZER;
static OSStatus sr_cb_wrapper(void *refCon, AudioUnitRenderActionFlags *flags, const AudioTimeStamp *ts, UInt32 bus, UInt32 frames, AudioBufferList *ioData){
    SRCbEntry *e=(SRCbEntry*)refCon;
    OSStatus st = e->proc ? e->proc(e->refCon, flags, ts, bus, frames, ioData) : noErr;
    if(st==noErr && ioData && frames && ioData->mNumberBuffers > 0 && ioData->mBuffers[0].mData && e->unit && sr_relay_active() && !sr_diag()){ // diag: no IO callback capture
        AudioStreamBasicDescription fmt;
        if(query_format(e->unit,e->element,&fmt) && fmt.mSampleRate>0){
            float src[4096],peak=0; uint32_t count=buffer_to_mono(ioData,frames,&fmt,src,4096,&peak);
            UInt32 cbus=50+e->element;
            sr_tap(e->unit,cbus,(int)fmt.mSampleRate,src,count);
            SRUnitStat *ust=unit_stat(e->unit,cbus,(int)fmt.mSampleRate,fmt.mChannelsPerFrame,fmt.mBitsPerChannel,peak);
            if(ust->renders%250==0) { char ufcc[5]; sr_fourcc(ust->subtype, ufcc); sr_hook_log("audio","callback unit %p elem=%u subtype=%s rate=%d renders=%ld peak=%d/1000",
              e->unit,e->element,ufcc,(int)fmt.mSampleRate,ust->renders,ust->peakMilli); }
            if(e->element==1)
                sr_zero_buffers(ioData); // mic callback during relay: XS uplink or silence, never local mic
            else if(sr_select_source(e->unit,cbus,(int)fmt.mSampleRate,peak,ust->subtype))
                sr_capture_forward(e->unit,cbus,src,count,(int)fmt.mSampleRate,peak,ioData);
            else if((ust->subtype=='defr'||ust->subtype=='genr'||ust->subtype=='ahal'||
                    ((ust->subtype=='vpio'||ust->subtype=='rioc'||ust->subtype=='auou') &&
                     (sr_now_ms()-atomic_load(&gLastAudibleMs)<5000 ||
                      sr_now_ms()-atomic_load(&gFeederLoudMs)<5000)))){
                sr_zero_buffers(ioData); atomic_fetch_add(&gSpeakerZeroed,1); } // speaker callback copy: silent
        }
    }
    return st;
}
static OSStatus (*orig_AudioUnitInitialize)(AudioUnit);
static OSStatus hook_AudioUnitInitialize(AudioUnit unit){
    if (sr_diag()) { char ufcc[5]; sr_fourcc(unit_subtype(unit), ufcc);
    sr_hook_log("audio","AudioUnitInitialize unit %p subtype=%s",unit,ufcc); }
    return orig_AudioUnitInitialize(unit);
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
        if (sr_diag()) { char ufcc[5]; sr_fourcc(unit_subtype(unit), ufcc);
        sr_hook_log("audio","SetFormat unit %p subtype=%s scope=%u elem=%u rate=%d ch=%u bits=%u flags=0x%x",
          unit,ufcc,scope,element,(int)asbd->mSampleRate,asbd->mChannelsPerFrame,asbd->mBitsPerChannel,(unsigned)asbd->mFormatFlags); }
    }
    if ((id == kAudioUnitProperty_SetRenderCallback || id == kAudioOutputUnitProperty_SetInputCallback)
        && data && size >= sizeof(AURenderCallbackStruct)) {
        const AURenderCallbackStruct *cb=(const AURenderCallbackStruct*)data;
        if (sr_diag()) { char ufcc[5]; sr_fourcc(unit_subtype(unit), ufcc);
        sr_hook_log("audio","SetCallback id=%u unit %p subtype=%s scope=%u elem=%u proc=%p",
          id,unit,ufcc,scope,element,(void*)cb->inputProc); }
        if (!cb->inputProc) {
            pthread_mutex_lock(&gCbLock);
            for(int i=0;i<128;i++) if(gCbs[i].used && gCbs[i].unit==unit && gCbs[i].element==element && gCbs[i].pid==id){ gCbs[i].used=0; gCbs[i].proc=NULL; gCbs[i].refCon=NULL; }
            pthread_mutex_unlock(&gCbLock);
        } else if(!sr_diag() && (void*)cb->inputProc != (void*)sr_cb_wrapper){
            pthread_mutex_lock(&gCbLock); SRCbEntry *e=NULL;
            for(int i=0;i<128;i++) if(gCbs[i].used && gCbs[i].unit==unit && gCbs[i].element==element && gCbs[i].pid==id){e=&gCbs[i];break;}
            if(!e) for(int i=0;i<128;i++) if(!gCbs[i].used){e=&gCbs[i];break;}
            if(e){ e->used=1; e->pid=id; e->unit=unit; e->element=element; e->proc=cb->inputProc; e->refCon=cb->inputProcRefCon; }
            pthread_mutex_unlock(&gCbLock);
            if(e){ AURenderCallbackStruct wrap; wrap.inputProc=(AURenderCallback)sr_cb_wrapper; wrap.inputProcRefCon=e;
              return orig_AudioUnitSetProperty(unit,id,scope,element,&wrap,sizeof(wrap)); }
        }
    }
    return orig_AudioUnitSetProperty(unit, id, scope, element, data, size);
}


// Defined after hook functions; constructor spawns it (see above).
static int sr_try_install_hooks(void) {
    void *at = dlopen("/System/Library/Frameworks/AudioToolbox.framework/AudioToolbox", RTLD_NOW);
    if (!at) at = dlopen("AudioToolbox", RTLD_NOW);
    struct { const char *name; void *hook; void **orig; int bit; void *fallback; } jobs[] = {
        {"AudioUnitRender", (void *)hook_AudioUnitRender, (void **)&orig_AudioUnitRender, 1, (void *)AudioUnitRender},
        {"AudioUnitSetProperty", (void *)hook_AudioUnitSetProperty, (void **)&orig_AudioUnitSetProperty, 2, (void *)AudioUnitSetProperty},
        {"AudioUnitGetProperty", (void *)hook_AudioUnitGetProperty, (void **)&orig_AudioUnitGetProperty, 4, (void *)AudioUnitGetProperty},
        {"AudioUnitProcess", (void *)hook_AudioUnitProcess, (void **)&orig_AudioUnitProcess, 8, (void *)AudioUnitProcess},
        {"AudioUnitInitialize", (void *)hook_AudioUnitInitialize, (void **)&orig_AudioUnitInitialize, 16, (void *)AudioUnitInitialize},
    };
    int mask = 0;
    for (int i = 0; i < 5; i++) {
        if (*jobs[i].orig) { mask |= jobs[i].bit; continue; }
        void *target = at ? dlsym(at, jobs[i].name) : NULL;
        if (!target) target = dlsym(RTLD_DEFAULT, jobs[i].name);
        if (!target) target = jobs[i].fallback;
        if (target && target != jobs[i].hook)
            MSHookFunction(target, jobs[i].hook, jobs[i].orig);
        if (*jobs[i].orig && *jobs[i].orig != jobs[i].hook) mask |= jobs[i].bit;
        else *jobs[i].orig = NULL;
    }
    atomic_store(&gHookMask, mask);
    return mask;
}
void *sr_hook_install_thread(void *arg) {
    (void)arg;
    for (int i = 1;; i++) {
        atomic_store(&gHookAttempts, i);
        int mask = sr_try_install_hooks();
        sr_hook_log("audio", "hooks installed mask=0x%x attempt=%d render=%p setprop=%p (dlopen-dlsym-hooks)",
                    mask, i, (void *)orig_AudioUnitRender, (void *)orig_AudioUnitSetProperty);
        if (mask == 0x1f) return NULL;
        sleep(i < 10 ? 1 : 5);
    }
}

__attribute__((constructor))
static void sr_audio_init(void) {
    gIsPrimary = sr_proc_is("mediaserverd");
    // NEVER inject into CommCenter/audiomxd/InCallService/MobilePhone:
    // CommCenter is the cellular daemon; hook threads/crashes there
    // present as Searching/No Service (device 2026-12-26). Feeder is
    // callservicesd only; primary capture/inject is mediaserverd.
    int isFeeder = sr_proc_is("callservicesd");
    if (!gIsPrimary && !isFeeder) {
        sr_hook_log("ctor", "not mediaserverd/comms, audio hook idle in this process");
        return;
    }
    sr_ring_init(&gUpRing, 16000);
    sr_ring_init(&gDownRing, 32000);
    { pthread_t th; if(pthread_create(&th,NULL,sr_debug_loop,NULL)==0)pthread_detach(th); }
    if (gIsPrimary) {
        start_audio_server();
    } else {
        sr_hook_log("audio","feeder mode in %s",sr_proc_name());
        pthread_t th; if(pthread_create(&th,NULL,sender_loop,NULL)==0)pthread_detach(th);
        pthread_t th2; if(pthread_create(&th2,NULL,feeder_client_loop,NULL)==0)pthread_detach(th2);
    }
    // Hook install (v0.5.16 hookMask=0 fix): at mediaserverd constructor
    // time after userspace reboot AudioToolbox may not be loaded yet, so
    // (void*)AudioUnitRender is a lazy stub in OUR image and ElleKit
    // MSHookFunction fails leaving orig NULL / mask=0 (device 2026-12-24
    // v0.5.16: Doctor culprits hookMask=0 + 18766/18768 bind + bridge).
    // dlopen the framework and hook the real dlsym addresses; retry in a
    // thread until mask is full. Only NULL origs are (re)hooked, so a
    // retry can never chain our hook into itself.
    {
        pthread_t th;
        extern void *sr_hook_install_thread(void *);
        if (pthread_create(&th, NULL, sr_hook_install_thread, NULL) == 0) pthread_detach(th);
        else sr_hook_log("audio", "hook install thread create failed");
    }
    (void)gActive;
}
