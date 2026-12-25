// Call-privacy invariants (v1.6.3): only the owning handset gets
// audio, S8 speaker stays off in Normal mode, Speaker pickup is
// labelled NOT private. Static source checks — device test decides
// audibility, these stop the gates being removed by accident.
import { readFileSync } from 'node:fs';
const read = (p) => readFileSync(new URL('../' + p, import.meta.url), 'utf8');
const gw = read('android-gateway/app/src/main/java/com/simrelay/gateway/GatewayService.kt');
const bridge = read('android-gateway/app/src/main/java/com/simrelay/gateway/AudioBridge.kt');
const call = read('android-gateway/app/src/main/java/com/simrelay/gateway/CallService.kt');
const ios = read('ios-client/lib/main.dart');
const main = read('android-gateway/app/src/main/java/com/simrelay/gateway/MainActivity.kt');
let fails = 0;
const check = (name, ok) => { console.log((ok ? 'ok' : 'FAIL') + ' ' + name); if (!ok) fails++; };

check('downlink: no owner = sent to nobody', gw.includes('if (owner == null)') && gw.includes('sent to nobody'));
check('downlink: owner sessions only, ONE session (local preferred)',
  gw.includes('filter { it.authed && it.deviceId == owner }') &&
  gw.includes('firstOrNull { it.transport == "local" }'));
const appDelegate = read('ios-client/ios-overlay/AppDelegate.swift');
check('XS playback: play-on-arrival, no prime/stop mute (v1.6.25 regression)',
  appDelegate.includes('if !player.isPlaying { player.play() }') &&
  !appDelegate.includes('scheduledFrames >= 3840') &&
  !appDelegate.includes('player.stop() // re-prime'));
check('uplink: owner only (both transports)',
  (gw.match(/callOwnerId != null && sess\.deviceId == callOwnerId/g) || []).length >= 2);
check('uplink: no owner==null broadcast gate left', !gw.includes('callOwnerId == null || sess.deviceId == callOwnerId'));
check('privacy applied at ACTIVE', gw.includes('applyCallPrivacy("ACTIVE")'));
check('privacy re-applied on route change', gw.includes('onCallAudioRouteChanged') && call.includes('onCallAudioStateChanged'));
check('earpiece route forced', call.includes('setAudioRoute(CallAudioState.ROUTE_EARPIECE)'));
check('speakerphone off in Normal mode', bridge.includes('if (am.isSpeakerphoneOn) am.isSpeakerphoneOn = false'));
check('MIC fallback never speakers in Normal mode', bridge.includes('S8 speaker stays OFF'));
check('iOS: owner must be this device', ios.includes('callOwnerId.isNotEmpty && callOwnerId == deviceId'));
check('iOS label: Speaker pickup NOT private', ios.includes('Speaker pickup — NOT private'));
check('gateway label: Speaker pickup NOT private', main.includes('Speaker pickup — NOT private, people near S8 can hear'));
check('default pickup is voicecall/private', read('android-gateway/app/src/main/java/com/simrelay/gateway/Protocol.kt').includes('getString("audioMode", "voicecall")'));
if (fails) { console.error(fails + ' privacy checks failed'); process.exit(1); }
console.log('all privacy checks passed');
