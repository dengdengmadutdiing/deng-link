import 'package:flutter_test/flutter_test.dart';
import 'package:mobile_app/utils/date_format.dart';

void main() {
  test('formats dates as zero-padded DD/MM/YYYY', () {
    expect(formatDateDmy(DateTime(2001, 2, 3)), '03/02/2001');
    expect(formatDateDmyValue('2001-02-03'), '03/02/2001');
    expect(formatDateDmyValue(null), isNull);
  });
}
