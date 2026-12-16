import 'dart:math' as math;

/// 文件内已确认数据的闭区间集合（start、end 均包含）。
///
/// 区间始终按起点排序并合并相邻/重叠部分。下载器可以用它回答两个问题：
/// 1. 某个分片已经有多少可信字节；
/// 2. 这个分片还缺哪些连续区间。
///
/// 这里只记录已经成功写入文件的数据，不记录“网络已收到但尚未落盘”的字节。
class ByteRangeSet {
  final List<(int, int)> _ranges = [];

  /// 不可修改的有序区间视图。
  List<(int, int)> get ranges => List.unmodifiable(_ranges);

  bool get isEmpty => _ranges.isEmpty;
  bool get isNotEmpty => _ranges.isNotEmpty;

  /// 清空全部区间。
  void clear() => _ranges.clear();

  /// 返回内容相同的独立副本。
  ByteRangeSet clone() {
    final copy = ByteRangeSet();
    for (final range in _ranges) {
      copy.add(range.$1, range.$2);
    }
    return copy;
  }

  /// 所有区间覆盖的字节总数。
  int get length => _ranges.fold(0, (sum, r) => sum + r.$2 - r.$1 + 1);

  /// 加入闭区间。非法或空区间直接忽略。
  void add(int start, int end) {
    if (start < 0 || end < start) return;
    final result = <(int, int)>[];
    var inserted = false;
    var newStart = start;
    var newEnd = end;

    for (final range in _ranges) {
      final currentStart = range.$1;
      final currentEnd = range.$2;
      if (currentEnd + 1 < newStart) {
        result.add(range);
        continue;
      }
      if (newEnd + 1 < currentStart) {
        if (!inserted) {
          result.add((newStart, newEnd));
          inserted = true;
        }
        result.add(range);
        continue;
      }
      newStart = math.min(newStart, currentStart);
      newEnd = math.max(newEnd, currentEnd);
    }
    if (!inserted) result.add((newStart, newEnd));

    _ranges
      ..clear()
      ..addAll(result);
  }

  /// 只保留与 [start, end] 相交的部分，并裁剪到该范围。
  ByteRangeSet intersect(int start, int end) {
    final clipped = ByteRangeSet();
    if (end < start) return clipped;
    for (final range in _ranges) {
      final left = math.max(start, range.$1);
      final right = math.min(end, range.$2);
      if (left <= right) clipped.add(left, right);
    }
    return clipped;
  }

  /// 返回 [start, end] 内尚未覆盖的闭区间。
  List<(int, int)> missing(int start, int end) {
    final missing = <(int, int)>[];
    var cursor = start;
    for (final range in _ranges) {
      if (range.$2 < cursor) continue;
      if (range.$1 > end) break;
      if (range.$1 > cursor) {
        missing.add((cursor, math.min(end, range.$1 - 1)));
      }
      if (range.$2 >= end) {
        cursor = end + 1;
        break;
      }
      cursor = math.max(cursor, range.$2 + 1);
    }
    if (cursor <= end) missing.add((cursor, end));
    return missing;
  }

  /// 序列化为 `[[start, end], ...]`，使用绝对文件偏移。
  List<List<int>> toJson() => [
    for (final r in _ranges) [r.$1, r.$2],
  ];

  /// 从不可信 JSON 读取并裁剪到 `[0, total)`。
  ///
  /// 格式错误的条目会被跳过；完全不可信的输入返回空集合，调用方据此
  /// 保守重下，而不是让异常中断整个恢复流程。
  static ByteRangeSet fromJson(Object? raw, {required int total}) {
    final result = ByteRangeSet();
    if (raw is! List || total <= 0) return result;
    for (final item in raw) {
      if (item is! List || item.length < 2) continue;
      final start = item[0];
      final end = item[1];
      if (start is! num || end is! num) continue;
      final startInt = start.toInt();
      final endInt = end.toInt();
      if (startInt < 0 || endInt < startInt || startInt >= total) continue;
      result.add(startInt, math.min(endInt, total - 1));
    }
    return result;
  }
}
