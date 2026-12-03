// Extracts date and view metadata from the different renderer shapes used by
// YouTube and YouTube Music.
class ItemMetadata {
  static String? date(dynamic data) {
    const dateKeys = [
      'publishdate',
      'publisheddate',
      'publishedat',
      'publishedtime',
      'publicationdate',
      'publishtime',
      'uploaddate',
      'uploadtime',
      'releasedate',
      'datetext',
      'relativedatetext',
      'date',
      'year',
    ];
    for (final key in dateKeys) {
      final keyedDate = _textValue(_findKeyedValue(data, {key}));
      if (keyedDate != null) return keyedDate;
    }

    // Search-result subtitles often expose date text without a semantic key.
    return _findDateText(data);
  }

  static int? views(dynamic data) {
    final keyed = _findKeyedEntry(data, {
      'viewcount',
      'viewcounttext',
      'viewcountshort',
      'viewcountshorttext',
    });
    if (keyed != null) {
      final parsed = _parseViewCount(keyed.value, assumeCount: true);
      if (parsed != null) return parsed;
    }
    return _findViewText(data);
  }

  static dynamic _findKeyedValue(dynamic value, Set<String> keys) =>
      _findKeyedEntry(value, keys)?.value;

  static MapEntry<dynamic, dynamic>? _findKeyedEntry(
      dynamic value, Set<String> keys) {
    if (value is Map) {
      for (final entry in value.entries) {
        final key = entry.key.toString().toLowerCase();
        if (keys.contains(key)) return entry;
      }
      for (final child in value.values) {
        final found = _findKeyedEntry(child, keys);
        if (found != null) return found;
      }
    } else if (value is List) {
      for (final child in value) {
        final found = _findKeyedEntry(child, keys);
        if (found != null) return found;
      }
    }
    return null;
  }

  static String? _textValue(dynamic value) {
    if (value == null) return null;
    if (value is String || value is num) {
      final text = value.toString().trim();
      return text.isEmpty ? null : text;
    }
    if (value is Map) {
      final simpleText = value['simpleText'];
      if (simpleText != null) return simpleText.toString().trim();
      final runs = value['runs'];
      if (runs is List) {
        final text = runs
            .whereType<Map>()
            .map((run) => run['text']?.toString() ?? '')
            .join()
            .trim();
        return text.isEmpty ? null : text;
      }
      for (final child in value.values) {
        final text = _textValue(child);
        if (text != null) return text;
      }
    }
    return null;
  }

  static String? _findDateText(dynamic value) {
    if (value is Map) {
      for (final entry in value.entries) {
        if (entry.key.toString().toLowerCase() == 'text') {
          final text = entry.value?.toString().trim();
          if (_looksLikeDate(text)) return text;
        }
      }
      for (final child in value.values) {
        final found = _findDateText(child);
        if (found != null) return found;
      }
    } else if (value is List) {
      for (final child in value) {
        final found = _findDateText(child);
        if (found != null) return found;
      }
    }
    return null;
  }

  static bool _looksLikeDate(String? text) {
    if (text == null || text.isEmpty) return false;
    return RegExp(r'^\d{4}$').hasMatch(text) ||
        RegExp(r'\b(?:ago|premiered|published|released)\b',
                caseSensitive: false)
            .hasMatch(text) ||
        RegExp(r'\b(?:Jan|Feb|Mar|Apr|May|Jun|Jul|Aug|Sep|Oct|Nov|Dec)[a-z]*\b',
                caseSensitive: false)
            .hasMatch(text);
  }

  static int? _findViewText(dynamic value) {
    if (value is String) return _parseViewCount(value);
    if (value is Map) {
      for (final child in value.values) {
        final found = _findViewText(child);
        if (found != null) return found;
      }
    } else if (value is List) {
      for (final child in value) {
        final found = _findViewText(child);
        if (found != null) return found;
      }
    }
    return null;
  }

  static int? _parseViewCount(dynamic value, {bool assumeCount = false}) {
    if (value is num) return value.toInt();
    final text = _textValue(value);
    if (text == null) {
      return null;
    }
    final containsViewLabel =
        RegExp(r'\b(?:views?|plays?)\b', caseSensitive: false).hasMatch(text);
    if (!containsViewLabel && !assumeCount) return null;
    final pattern = assumeCount && !containsViewLabel
        ? RegExp(r'^\s*([\d,.]+)\s*([KMBT]?)\s*$', caseSensitive: false)
        : RegExp(r'([\d,.]+)\s*([KMBT]?)', caseSensitive: false);
    final match = pattern.firstMatch(text);
    if (match == null) return null;
    final amount = double.tryParse(match.group(1)!.replaceAll(',', ''));
    if (amount == null) return null;
    final multiplier = switch (match.group(2)!.toUpperCase()) {
      'K' => 1000,
      'M' => 1000000,
      'B' => 1000000000,
      'T' => 1000000000000,
      _ => 1,
    };
    return (amount * multiplier).round();
  }
}
