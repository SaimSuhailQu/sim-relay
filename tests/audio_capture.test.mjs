// Capture-supervisor invariants (v1.6.4): the v1.6.3 device log
// showed captured=0 for a whole call because blocking read() parked
// forever and rotation never ran. These stop that regressing.
import { readFileSync } from 'node:fs';
const read = (p) => readFileSync(new URL('../' + p, import.meta.url), 'utf8');
const bridge = read('android-gateway/app/src/main/java/com/simrelay/gateway/AudioBridge.kt');
const gw = read('android-gateway/app/src/main/java/com/simrelay/gateway/GatewayService.kt');
let fails = 0;
const check = (name, ok) => { console.log((ok ? 'ok' : 'FAIL') + ' ' + name); if (!ok) fails++; };

check('non-blocking capture reads', bridge.includes('AudioRecord.READ_NON_BLOCKING'));
check('no blocking 3-arg read left', !/\.read\(buf, 0, buf\.size\)/.test(bridge));
check('no-frame timeout rotates while ACTIVE', bridge.includes('if (callActive) 900L else 2500L'));
check('single supervisor owns recorder', bridge.includes('simrelay-capture') && bridge.includes('supervisorAlive'));
check('release before new recorder', bridge.includes('releaseRecord("before ${nameOf(src)}")'));
check('MODE_IN_CALL both modes', bridge.includes('am.mode = AudioManager.MODE_IN_CALL'));
check('VOICE_COMMUNICATION candidate', bridge.includes('VOICE_COMMUNICATION'));
check('recordingState verified', bridge.includes('RECORDSTATE_RECORDING'));
check('8kHz fallback upsampled', bridge.includes('8000Hz fallback'));
check('per-attempt summary diag', bridge.includes('Audio capture attempt end:') && bridge.includes('zeroReads='));
check('diag log cap raised', gw.includes('diagLog.size > 400'));
check('export includes recent diag lines', gw.includes('diagLog.take(300)') && gw.includes('Diagnostics (newest first'));
if (fails) { console.error(fails + ' audio capture checks failed'); process.exit(1); }
console.log('all audio capture checks passed');
