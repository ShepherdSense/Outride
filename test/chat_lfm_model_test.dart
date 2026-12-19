import 'dart:io';
import 'package:flutter_test/flutter_test.dart';
import 'package:outride/services/chat_qwen_model.dart';
import 'package:outride/services/chat_harness.dart';

void main() {
  test('LFM heretic spec verified values', () {
    expect(lfmModelSpec.experimental, isTrue);
    expect(lfmModelSpec.sizeBytes, 730898400);
    expect(lfmModelSpec.sha256, '634917e5d9431332e4a44ef84131fc98bcc22147763255b8f0ec4c47abd23348');
    expect(lfmModelSpec.downloadUrl, 'https://huggingface.co/saidutta69/LFM2.5-1.2B-Instruct-heretic/resolve/main/LFM2.5-1.2B-Instruct-heretic-Q4_K_M.gguf');
    expect(chatModelSpecs.first.id, 'qwen'); // Qwen stays default
  });
  test('manager with LFM spec uses LFM file/url/size', () {
    final m = QwenModelManager(modelDir: Directory('/tmp/x'), spec: lfmModelSpec);
    expect(m.modelFilePath, endsWith(lfmModelFile));
    expect(m.expectedSizeBytes, lfmModelSizeBytes);
    expect(m.expectedSha256, lfmModelSha256);
    expect(qwenModelStateLabel(QwenModelState.ready, m.spec.label), contains('LFM'));
  });
  test('sensitivity gate: unrelated speech cannot mutate', () {
    final act = JevAction.tryCreate(
        JevActions.sensitivityStep, {'direction': 'down', 'steps': 1})!;
    for (final t in ['how are you doing today', 'what is that noise',
        'tell me about the weather', 'turn the volume down',
        'that dog is sensitive']) {
      expect(jevSettingActionHasExplicitIntent(act, t), isFalse, reason: t);
    }
    expect(jevSettingActionHasExplicitIntent(
        act, 'turn the sensitivity down'), isTrue);
    expect(jevSettingActionHasExplicitIntent(
        act, 'quiet it down a little'), isTrue);
  });
  test('threshold/setting gate requires naming the setting', () {
    final th = JevAction.tryCreate(
        JevActions.setThreshold, {'dip_db': 6})!;
    expect(jevSettingActionHasExplicitIntent(th, 'hello there'), isFalse);
    expect(jevSettingActionHasExplicitIntent(
        th, 'set the threshold to 6'), isTrue);
  });
  test('default manager is Qwen', () {
    final m = QwenModelManager(modelDir: Directory('/tmp/x'));
    expect(m.spec.id, 'qwen');
    expect(m.modelFilePath, endsWith(qwenModelFile));
  });
}
