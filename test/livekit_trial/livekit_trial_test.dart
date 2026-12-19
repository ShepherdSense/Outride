import 'package:flutter_test/flutter_test.dart';
import 'package:outride/experimental/livekit/livekit_trial_tile.dart';

void main() {
  test('LAN urls accepted, cloud refused', () {
    expect(LiveKitTrialConfig.isLanUrl('ws://192.168.1.50:7880'), isTrue);
    expect(LiveKitTrialConfig.isLanUrl('ws://127.0.0.1:7880'), isTrue);
    expect(LiveKitTrialConfig.isLanUrl('wss://x.livekit.cloud'), isFalse);
    expect(LiveKitTrialConfig.isLanUrl('ws://8.8.8.8:7880'), isFalse);
    expect(LiveKitTrialConfig.isLanUrl('ws://192.168.evil.com:7880'), isFalse);
    expect(LiveKitTrialConfig.isLanUrl('ws://localhost.evil.com:7880'), isFalse);
    expect(LiveKitTrialConfig.validE2eeKey('change-me-shared-room-key'), isFalse);
  });
}
// regression: lookalike hostnames must not pass (review blocker 2)
