/// Legado's java.toNumChapter returns only the first matching chapter number.
/// Its shorthand and invalid-number rules differ from reader title matching.
abstract final class LegadoChapterNumber {
  static final _chapter = RegExp(r'第([^\r\n\u0085\u2028\u2029]+?)章');
  static final _spaces = RegExp(r'[ \t\x0b\f\r\n\u3000]+');
  static final _fullWidth = RegExp(r'[！-～]');
  static final _decimal = RegExp(r'^[+-]?[0-9]+$');
  static final _values = <String, int>{
    for (var i = 0; i <= 10; i++) '零一二三四五六七八九十'[i]: i,
    for (var i = 0; i <= 10; i++) '〇壹贰叁肆伍陆柒捌玖拾'[i]: i,
    '两': 2,
    '百': 100,
    '佰': 100,
    '千': 1000,
    '仟': 1000,
    '万': 10000,
    '亿': 100000000,
  };

  static String convert(String title) {
    final match = _chapter.firstMatch(title);
    if (match == null) return title;
    final number = match[1]!
        .replaceAll(_spaces, '')
        .replaceAllMapped(
          _fullWidth,
          (m) => String.fromCharCode(m[0]!.codeUnitAt(0) - 0xfee0),
        );
    if (_decimal.hasMatch(number)) {
      final value = int.tryParse(number, radix: 10) ?? -1;
      return '第${value == value.toSigned(32) ? value : -1}章';
    }
    return '第${_chinese(number)}章';
  }

  // Follow StringUtils.chineseNumToInt, including Java Int overflow.
  static int _chinese(String number) {
    var high = 0;
    var total = 0;
    var pending = 0;
    var previous = 0;
    for (var i = 0; i < number.length; i++) {
      final value = _values[number[i]];
      if (value == null) return -1;
      if (value == 100000000) {
        high = ((high + total + pending) * value).toSigned(32);
        total = 0;
        pending = 0;
      } else if (value == 10000) {
        total = ((total + pending) * value).toSigned(32);
        pending = 0;
      } else if (value >= 10) {
        total = (total + (pending == 0 ? 1 : pending) * value).toSigned(32);
        pending = 0;
      } else if (i >= 2 && i == number.length - 1 && previous > 10) {
        // 一百二 means 120, while 一百零二 means 102.
        pending = value * previous ~/ 10;
      } else {
        pending = (pending * 10 + value).toSigned(32);
      }
      previous = value;
    }
    return (high + total + pending).toSigned(32);
  }
}
