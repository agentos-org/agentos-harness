import 'package:agentos_harness/agentos_harness_core.dart';
import 'package:test/test.dart';

void main() {
  test(
    'total duration defaults to unlimited across construction and decoding',
    () {
      expect(const RunLimits().maxTotalDuration, Duration.zero);
      expect(const RunLimits().validate(), isEmpty);
      expect(RunLimits.fromJson({}).maxTotalDuration, Duration.zero);
      expect(
        RunLimits.fromJson(const RunLimits().toJson()).maxTotalDuration,
        Duration.zero,
      );
    },
  );
  test('explicit limits survive serialization and can be cleared', () {
    const cap = RunLimits(maxTotalDuration: Duration(hours: 2));
    expect(
      RunLimits.fromJson(cap.toJson()).maxTotalDuration,
      const Duration(hours: 2),
    );
    expect(
      cap.copyWith(maxTotalDuration: Duration.zero).maxTotalDuration,
      Duration.zero,
    );
    expect(
      const RunLimits(maxTotalDuration: Duration(milliseconds: -1)).validate(),
      contains('maxTotalDuration must not be negative'),
    );
    expect(const RunLimits().modelTimeout, greaterThan(Duration.zero));
    expect(const RunLimits().toolTimeout, greaterThan(Duration.zero));
    expect(const RunLimits().maxDuration, greaterThan(Duration.zero));
  });
}
