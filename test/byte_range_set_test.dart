import 'package:inkfetch/core/byte_range_set.dart';
import 'package:flutter_test/flutter_test.dart';

void main() {
  group('ByteRangeSet', () {
    test('合并重叠与相邻区间并统计唯一字节', () {
      final ranges = ByteRangeSet()
        ..add(10, 19)
        ..add(0, 4)
        ..add(15, 25)
        ..add(5, 9);
      expect(ranges.ranges, [(0, 25)]);
      expect(ranges.length, 26);
    });

    test('计算分片内多个缺失段', () {
      final ranges = ByteRangeSet()
        ..add(100, 149)
        ..add(180, 199);
      expect(ranges.missing(100, 199), [(150, 179)]);
      expect(ranges.missing(0, 99), [(0, 99)]);
      expect(ranges.missing(120, 190), [(150, 179)]);
      expect(ranges.intersect(120, 190).ranges, [(120, 149), (180, 190)]);
    });

    test('拒绝非法和越界 JSON，避免恢复时跳到错误位置', () {
      final ranges = ByteRangeSet.fromJson([
        [0, 99],
        [50, 149],
        [-5, 20],
        [300, 400],
        [200, 150],
        ['x', 10],
        [180],
        42,
      ], total: 200);
      expect(ranges.ranges, [(0, 149)]);
    });

    test('JSON 往返保持独立副本', () {
      final original = ByteRangeSet()
        ..add(0, 9)
        ..add(20, 29);
      final restored = ByteRangeSet.fromJson(original.toJson(), total: 100);
      final copy = restored.clone()..add(40, 49);
      expect(restored.ranges, [(0, 9), (20, 29)]);
      expect(copy.length, 30);
    });
  });
}
