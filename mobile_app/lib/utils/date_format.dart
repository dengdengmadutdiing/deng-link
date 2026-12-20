String formatDateDmy(DateTime date) =>
    '${date.day.toString().padLeft(2, '0')}/'
    '${date.month.toString().padLeft(2, '0')}/'
    '${date.year.toString().padLeft(4, '0')}';

String? formatDateDmyValue(Object? value) {
  if (value == null) return null;
  final date = DateTime.tryParse('$value');
  return date == null ? '$value' : formatDateDmy(date);
}
