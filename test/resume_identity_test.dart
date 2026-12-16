import 'package:flutter_test/flutter_test.dart';
import 'package:inkfetch/core/resume_identity.dart';

void main() {
  group('ResumeIdentity', () {
    test('强 ETag 相同则可复用，变化则作废', () {
      final saved = {'etag': '"abc123"'};
      final same = ResumeIdentity.compare(
        saved: saved,
        currentEtag: '"abc123"',
      );
      final changed = ResumeIdentity.compare(
        saved: saved,
        currentEtag: '"def456"',
      );
      expect(same.decision, ResumeIdentityDecision.reusable);
      expect(changed.decision, ResumeIdentityDecision.changed);
    });

    test('弱 ETag 不单独证明内容变化', () {
      final result = ResumeIdentity.compare(
        saved: {'etag': 'W/"abc"'},
        currentEtag: 'W/"def"',
      );
      expect(result.decision, ResumeIdentityDecision.unverifiable);
    });

    test('官方摘要和 Release 身份优先识别内容变化', () {
      final shaChanged = ResumeIdentity.compare(
        saved: {'expectedSha256': 'aaaa'},
        currentExpectedSha256: 'bbbb',
      );
      final releaseChanged = ResumeIdentity.compare(
        saved: {'releaseIdentity': 'asset-1'},
        currentReleaseIdentity: 'asset-2',
      );
      expect(shaChanged.changed, isTrue);
      expect(releaseChanged.changed, isTrue);
    });

    test('同一 tag 下资产 ID 或更新时间变化也会拒绝旧断点', () {
      const oldIdentity = 'v1.0.0|id:101|updated:2026-12-01T00:00:00.000Z';
      const newIdentity = 'v1.0.0|id:202|updated:2026-12-10T00:00:00.000Z';
      final result = ResumeIdentity.compare(
        saved: {'releaseIdentity': oldIdentity},
        currentReleaseIdentity: newIdentity,
      );
      expect(result.changed, isTrue);
      expect(result.reason, contains('Release'));
    });

    test('缺少双方校验信息时保留为不可确认而非误判变化', () {
      final result = ResumeIdentity.compare(
        saved: {'etag': null},
        currentEtag: '"new"',
      );
      expect(result.decision, ResumeIdentityDecision.unverifiable);
    });

    test('Last-Modified 变化会拒绝复用', () {
      final result = ResumeIdentity.compare(
        saved: {'lastModified': 'Wed, 10 Dec 2026 01:00:00 GMT'},
        currentLastModified: 'Wed, 10 Dec 2026 02:00:00 GMT',
      );
      expect(result.changed, isTrue);
    });
  });
}
