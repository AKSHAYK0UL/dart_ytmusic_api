import 'dart:async';
import 'dart:convert';
import 'dart:math';

import 'package:cookie_jar/cookie_jar.dart';
import 'package:crypto/crypto.dart';
import 'package:dart_ytmusic_api/enums.dart';
import 'package:dart_ytmusic_api/parsers/album_parser.dart';
import 'package:dart_ytmusic_api/parsers/artist_parser.dart';
import 'package:dart_ytmusic_api/parsers/parser.dart';
import 'package:dart_ytmusic_api/parsers/playlist_parser.dart';
import 'package:dart_ytmusic_api/parsers/search_parser.dart';
import 'package:dart_ytmusic_api/parsers/song_parser.dart';
import 'package:dart_ytmusic_api/parsers/video_parser.dart';
import 'package:dart_ytmusic_api/types.dart';
import 'package:dart_ytmusic_api/utils/item_metadata.dart';
import 'package:dart_ytmusic_api/utils/traverse.dart';
import 'package:http/http.dart' as http;

class _PlaybackSession {
  final String cpn;
  final String? playbackUrl;
  final String? watchtimeUrl;
  final String? atrUrl;
  final DateTime createdAt;

  _PlaybackSession({
    required this.cpn,
    this.playbackUrl,
    this.watchtimeUrl,
    this.atrUrl,
    required this.createdAt,
  });
}

class YTMusic {
  // Creates a new YTMusic client.
  // [apiKey] is your YouTube Data API v3 key (from Google Cloud Console).
  // It is used as a fallback by [getPlaylistVideos] when the fast internal
  // browse endpoint rejects a non-music YouTube playlist.
  // You can also supply or override it later via [initialize].
  YTMusic({String? apiKey, String? userAgent}) {
    cookieJar = CookieJar();
    config = {
      'INNERTUBE_API_KEY': 'AIzaSyAO_FJ2SlqU8Q4STEHLGCilw_Y9_11qcW8',
      'INNERTUBE_API_VERSION': 'v1',
      'INNERTUBE_CLIENT_NAME': 'WEB_REMIX',
      'INNERTUBE_CLIENT_VERSION': '1.20241104.01.00',
      'INNERTUBE_CONTEXT_CLIENT_NAME': '67',
      'GL': 'US',
      'HL': 'en',
      if (apiKey != null && apiKey.isNotEmpty) 'DATA_API_KEY': apiKey,
    };
    if (apiKey != null && apiKey.isNotEmpty) {
      config['INNERTUBE_API_KEY'] = apiKey;
    }
    _client = http.Client();
    _baseHeaders = {
      "User-Agent": userAgent ??
          "Mozilla/5.0 (Windows NT 10.0; Win64; x64) AppleWebKit/537.36 (KHTML, like Gecko) Chrome/126.0.0.0 Safari/537.36",
      "Accept": "*/*",
      "Accept-Language": "en-US,en;q=0.9",
    };
  }

  void setUserAgent(String userAgent) {
    if (userAgent.isNotEmpty) {
      _baseHeaders['User-Agent'] = userAgent;
    }
  }

  late CookieJar cookieJar;
  late Map<String, String> config;
  late http.Client _client;
  late Map<String, String> _baseHeaders;
  bool hasInitialized = false;
  bool _isAuthenticated = false;
  String? ytMusicHomeRawHtml;
  String? _cookieString;
  final Map<String, String> _cookieMap = {};
  final Map<String, Future<({int? duration, String? date, int? views})?>>
      _playerMetadataCache = {};
  final Map<String, ({int? duration, String? date, int? views})>
      _resolvedMetadataCache = {};
  final Map<String, String> _playlistDateCache = {};

  // Returns true if auth cookies have been loaded into the session.
  // When true, [getHome] returns a personalised feed and [reportPlayback]
  // will update the account's watch history on Google's servers.
  bool get isAuthenticated => _isAuthenticated;

  // Returns the loaded raw cookie string.
  String? get cookieString => _cookieString;

  // Returns the current SAPISID / 3PAPISID value from loaded cookies, if present.
  String? get sapisid {
    final direct = _cookieMap['__Secure-3PAPISID'] ??
        _cookieMap['SAPISID'] ??
        _cookieMap['__Secure-1PAPISID'];
    if (direct != null && direct.isNotEmpty) return direct;

    for (final entry in _cookieMap.entries) {
      final k = entry.key.toLowerCase();
      if ((k == '__secure-3papisid' ||
              k == 'sapisid' ||
              k == '__secure-1papisid') &&
          entry.value.isNotEmpty) {
        return entry.value;
      }
    }
    return null;
  }

  // Computes the SAPISIDHASH authorization header required by Google InnerTube.
  String? _generateSapisidHash(String origin) {
    final sid = sapisid;
    if (sid == null || sid.isEmpty) return null;
    final timestamp =
        (DateTime.now().millisecondsSinceEpoch ~/ 1000).toString();
    final hashInput = '$timestamp $sid $origin';
    final sha1Digest = sha1.convert(utf8.encode(hashInput)).toString();
    return 'SAPISIDHASH ${timestamp}_$sha1Digest';
  }

  // Loads YouTube Music auth cookies into the session and marks it as authenticated.
  void setCookies(String cookies) {
    _cookieString = cookies;
    _cookieMap.clear();
    for (final cookieString in cookies.split(';')) {
      final trimmed = cookieString.trim();
      if (trimmed.isEmpty) continue;
      final eqIdx = trimmed.indexOf('=');
      if (eqIdx != -1) {
        final key = trimmed.substring(0, eqIdx).trim();
        var val = trimmed.substring(eqIdx + 1).trim();
        if (val.startsWith('"') && val.endsWith('"') && val.length >= 2) {
          val = val.substring(1, val.length - 1);
        }
        _cookieMap[key] = val;
        try {
          final cookie = Cookie.fromSetCookieValue('$key=$val');
          cookie.domain = '.youtube.com';
          cookieJar.saveFromResponse(
            Uri.parse('https://www.youtube.com/'),
            [cookie],
          );
          cookieJar.saveFromResponse(
            Uri.parse('https://music.youtube.com/'),
            [cookie],
          );
        } catch (_) {}
      }
    }
    _isAuthenticated = sapisid != null && sapisid!.isNotEmpty;
  }

  // Clears stored auth cookies from the session.
  void clearCookies() {
    _cookieString = null;
    _cookieMap.clear();
    cookieJar = CookieJar();
    _isAuthenticated = false;
  }

  /// Initializes the YTMusic instance with provided cookies, geolocation, and language.
  ///
  /// [dataApiKey] is a YouTube Data API v3 key (from Google Cloud Console).
  /// It is used as a fallback by [getPlaylistVideos] if the fast internal browse
  /// endpoint rejects a non-music YouTube playlist.
  // Supplying it here overrides the key passed to the [YTMusic] constructor.
  Future<YTMusic> initialize({
    String? cookies,
    String? gl,
    String? hl,
    String? ytMusicHomeRawHtml,
    String? dataApiKey,
    String? userAgent,
  }) async {
    if (userAgent != null && userAgent.isNotEmpty) {
      setUserAgent(userAgent);
    }

    if (cookies != null && cookies.isNotEmpty) {
      setCookies(cookies);
    }

    if (hasInitialized) {
      return this;
    }

    this.ytMusicHomeRawHtml = ytMusicHomeRawHtml;

    if (gl != null) config['GL'] = gl;
    if (hl != null) config['HL'] = hl;

    // initialize(dataApiKey:) overrides the constructor key when provided.
    if (dataApiKey != null && dataApiKey.isNotEmpty) {
      config['DATA_API_KEY'] = dataApiKey;
    }

    hasInitialized = true;

    // Fetch live configuration asynchronously without blocking initial user operations
    if (ytMusicHomeRawHtml != null) {
      await fetchConfig();
    } else {
      unawaited(fetchConfig().catchError((_) {}));
    }

    return this;
  }

  /// Fetches the configuration data required for API requests.
  Future<void> fetchConfig() async {
    late final String html;
    final uri = Uri.parse("https://music.youtube.com/");
    if (ytMusicHomeRawHtml != null) {
      html = ytMusicHomeRawHtml!;
    } else {
      final cookies = await cookieJar.loadForRequest(uri);
      final jarCookieString =
          cookies.map((cookie) => '${cookie.name}=${cookie.value}').join('; ');
      final effectiveCookies =
          (_cookieString != null && _cookieString!.isNotEmpty)
              ? _cookieString!
              : jarCookieString;
      final headers = {..._baseHeaders};
      if (effectiveCookies.isNotEmpty) {
        headers['Cookie'] = effectiveCookies;
        headers['cookie'] = effectiveCookies;
      }
      final response = await _client.get(uri, headers: headers);

      _saveCookiesFromHeaders(uri, response.headers);
      html = response.body;
    }

    if (html.contains('not optimized for your browser')) {
      print('Browser compatibility error in HTML response');
      throw Exception('Browser compatibility error detected');
    }
    void updateIfNotEmpty(String key, String regex) {
      final val = _extractValue(html, regex);
      if (val.isNotEmpty) {
        config[key] = val;
      }
    }

    updateIfNotEmpty('VISITOR_DATA', r'"VISITOR_DATA":"(.*?)"');
    updateIfNotEmpty('INNERTUBE_CONTEXT_CLIENT_NAME',
        r'"INNERTUBE_CONTEXT_CLIENT_NAME":\s*(-?\d+|\"(.*?)\")');
    updateIfNotEmpty(
        'INNERTUBE_CLIENT_VERSION', r'"INNERTUBE_CLIENT_VERSION":"(.*?)"');
    updateIfNotEmpty('DEVICE', r'"DEVICE":"(.*?)"');
    updateIfNotEmpty('PAGE_CL', r'"PAGE_CL":\s*(-?\d+|\"(.*?)\")');
    updateIfNotEmpty('PAGE_BUILD_LABEL', r'"PAGE_BUILD_LABEL":"(.*?)"');
    updateIfNotEmpty('INNERTUBE_API_KEY', r'"INNERTUBE_API_KEY":"(.*?)"');
    updateIfNotEmpty(
        'INNERTUBE_API_VERSION', r'"INNERTUBE_API_VERSION":"(.*?)"');
    updateIfNotEmpty(
        'INNERTUBE_CLIENT_NAME', r'"INNERTUBE_CLIENT_NAME":"(.*?)"');
    updateIfNotEmpty('GL', r'"GL":"(.*?)"');
    updateIfNotEmpty('HL', r'"HL":"(.*?)"');
  }

  /// Extracts a value from HTML using a regular expression.
  String _extractValue(String html, String regex) {
    final match = RegExp(regex).firstMatch(html);
    return match != null ? match.group(1)! : '';
  }

  /// Constructs and performs an API request to the specified endpoint with optional body and query parameters.
  Future<dynamic> constructRequest(
    String endpoint, {
    Map<String, dynamic> body = const {},
    Map<String, String> query = const {},
    ClientRequestOptions? options,
  }) async {
    const origin = "https://music.youtube.com";
    final cleanedQuery = <String, String>{};
    for (final entry in query.entries) {
      final v = entry.value;
      if (v.isNotEmpty && v != 'null') {
        cleanedQuery[entry.key] = v;
      }
    }
    final apiKey = config['INNERTUBE_API_KEY'] ?? config['DATA_API_KEY'];
    final fullQuery = {
      ...cleanedQuery,
      "alt": "json",
      if (apiKey != null && apiKey.isNotEmpty) "key": apiKey,
    };

    final uri = Uri.parse(origin).replace(
      path: "youtubei/${config['INNERTUBE_API_VERSION'] ?? 'v1'}/$endpoint",
      queryParameters: fullQuery,
    );

    final cookies = await cookieJar.loadForRequest(uri);
    final jarCookieString =
        cookies.map((cookie) => '${cookie.name}=${cookie.value}').join('; ');
    final effectiveCookies =
        (_cookieString != null && _cookieString!.isNotEmpty)
            ? _cookieString!
            : jarCookieString;

    final authHeader = _generateSapisidHash(origin);

    final headers = <String, String>{
      ..._baseHeaders,
      "origin": origin,
      "x-origin": origin,
      if (authHeader != null) "Authorization": authHeader,
      if (authHeader != null) "X-Goog-AuthUser": "0",
      if (authHeader == null && config['VISITOR_DATA']?.isNotEmpty == true)
        "X-Goog-Visitor-Id": config['VISITOR_DATA']!,
      "X-YouTube-Client-Name": config['INNERTUBE_CONTEXT_CLIENT_NAME'] ?? '67',
      "X-YouTube-Client-Version":
          config['INNERTUBE_CLIENT_VERSION'] ?? '1.20241104.01.00',
      "X-YouTube-Device": config['DEVICE'] ?? '',
      "X-YouTube-Page-CL": config['PAGE_CL'] ?? '',
      "X-YouTube-Page-Label": config['PAGE_BUILD_LABEL'] ?? '',
      "X-YouTube-Utc-Offset":
          (-DateTime.now().timeZoneOffset.inMinutes).toString(),
      "Content-Type": "application/json",
    };

    if (effectiveCookies.isNotEmpty) {
      headers['Cookie'] = effectiveCookies;
      headers['cookie'] = effectiveCookies;
    }

    final requestBody = {
      "context": {
        "capabilities": {},
        "client": {
          "clientName": options?.clientName ?? config['INNERTUBE_CLIENT_NAME'],
          "clientVersion":
              options?.clientVersion ?? config['INNERTUBE_CLIENT_VERSION'],
          "experimentIds": [],
          "experimentsToken": "",
          "gl": config['GL'],
          "hl": config['HL'],
          "locationInfo": {
            "locationPermissionAuthorizationStatus":
                "LOCATION_PERMISSION_AUTHORIZATION_STATUS_UNSUPPORTED",
          },
          "musicAppInfo": {
            "musicActivityMasterSwitch":
                "MUSIC_ACTIVITY_MASTER_SWITCH_INDETERMINATE",
            "musicLocationMasterSwitch":
                "MUSIC_LOCATION_MASTER_SWITCH_INDETERMINATE",
            "pwaInstallabilityStatus": "PWA_INSTALLABILITY_STATUS_UNKNOWN",
          },
          "utcOffsetMinutes": -DateTime.now().timeZoneOffset.inMinutes,
        },
        "request": {
          "internalExperimentFlags": [
            {
              "key": "force_music_enable_outertube_tastebuilder_browse",
              "value": "true",
            },
            {
              "key": "force_music_enable_outertube_playlist_detail_browse",
              "value": "true",
            },
            {
              "key": "force_music_enable_outertube_search_suggestions",
              "value": "true",
            },
          ],
          "sessionIndex": {},
        },
        "user": {
          "enableSafetyMode": false,
        },
      },
      if (query.containsKey('continuation'))
        "continuation": query['continuation'],
      ...body,
    };

    try {
      final response = await _client.post(
        uri,
        headers: headers,
        body: json.encode(requestBody),
      );

      _saveCookiesFromHeaders(uri, response.headers);

      if (response.statusCode >= 200 && response.statusCode < 300) {
        final jsonData = json.decode(response.body);
        return jsonData;
      } else {
        throw Exception(
            'Failed to make request to $uri - ${response.statusCode} - [${response.body}]');
      }
    } on http.ClientException catch (e) {
      print('HTTP Client Exception during request to $uri: $e');
      rethrow;
    } catch (e) {
      print('Error during request to $uri: $e');
      rethrow;
    }
  }

  void _saveCookiesFromHeaders(Uri uri, Map<String, String> headers) {
    final setCookieHeader = headers['set-cookie'];
    if (setCookieHeader == null) return;
    try {
      final cookie = Cookie.fromSetCookieValue(setCookieHeader);
      cookieJar.saveFromResponse(uri, [cookie]);
    } catch (e) {
      //
    }
  }

  final Map<String, _PlaybackSession> _playbackSessions = {};

  String _generateCpn() {
    const chars =
        'ABCDEFGHIJKLMNOPQRSTUVWXYZabcdefghijklmnopqrstuvwxyz0123456789-_';
    final random = Random.secure();
    return List.generate(16, (_) => chars[random.nextInt(chars.length)]).join();
  }

  /// Fetches player metadata and playback tracking from YouTube Music's player API
  /// authenticated with the user's cookies and web SAPISIDHASH.
  /// Including signatureTimestamp ensures the player status is OK and authentic
  /// WEB_REMIX tracking URLs (plid, vm tokens) tied to the user's account are returned.
  Future<Map<String, dynamic>?> _fetchPlayer(String videoId) async {
    try {
      final days =
          DateTime.now().toUtc().difference(DateTime.utc(1970, 1, 1)).inDays;
      final data = await constructRequest(
        'player',
        body: {
          'videoId': videoId,
          'playbackContext': {
            'contentPlaybackContext': {
              'signatureTimestamp': days - 1,
            },
          },
        },
      );
      if (data is Map<String, dynamic>) {
        return data;
      }
    } catch (e) {
      print('[YTTracking] ⚠️ Error in _fetchPlayer for $videoId: $e');
    }
    return null;
  }

  void _cacheResolvedMetadata(
    String videoId, {
    int? duration,
    String? date,
    int? views,
  }) {
    final existing = _resolvedMetadataCache[videoId];
    final merged = (
      duration: duration ?? existing?.duration,
      date: (date != null && date.isNotEmpty) ? date : existing?.date,
      views: views ?? existing?.views,
    );
    if (merged.duration == null && merged.date == null && merged.views == null) {
      return;
    }
    if (_resolvedMetadataCache.length >= 512 &&
        !_resolvedMetadataCache.containsKey(videoId)) {
      _resolvedMetadataCache.remove(_resolvedMetadataCache.keys.first);
    }
    _resolvedMetadataCache[videoId] = merged;
  }

  Future<({int? duration, String? date, int? views})?> _getPlayerMetadata(
      String videoId) {
    final resolvedCached = _resolvedMetadataCache[videoId];
    if (resolvedCached != null && resolvedCached.duration != null) {
      return Future.value(resolvedCached);
    }
    final cached = _playerMetadataCache[videoId];
    if (cached != null) return cached;
    if (_playerMetadataCache.length >= 256) {
      _playerMetadataCache.remove(_playerMetadataCache.keys.first);
    }
    late final Future<({int? duration, String? date, int? views})?> request;
    request = (() async {
      final data =
          await _fetchPlayer(videoId).timeout(const Duration(seconds: 4));
      final duration = int.tryParse(
          traverseString(data, ['videoDetails', 'lengthSeconds']) ?? '');
      final views = int.tryParse(
          traverseString(data, ['videoDetails', 'viewCount']) ?? '');
      final date = traverseString(data, [
            'microformat',
            'playerMicroformatRenderer',
            'publishDate',
          ]) ??
          traverseString(data, [
            'microformat',
            'playerMicroformatRenderer',
            'uploadDate',
          ]);
      final resolvedDuration =
          duration != null && duration > 0 ? duration : null;
      final resolved = (
        duration: resolvedDuration,
        date: (date != null && date.isNotEmpty) ? date : null,
        views: views,
      );
      if (resolved.duration != null ||
          resolved.date != null ||
          resolved.views != null) {
        _cacheResolvedMetadata(
          videoId,
          duration: resolved.duration,
          date: resolved.date,
          views: resolved.views,
        );
        return resolved;
      }
      if (identical(_playerMetadataCache[videoId], request)) {
        _playerMetadataCache.remove(videoId);
      }
      return null;
    })().catchError((_) {
      if (identical(_playerMetadataCache[videoId], request)) {
        _playerMetadataCache.remove(videoId);
      }
      return null;
    });
    _playerMetadataCache[videoId] = request;
    return request;
  }

  Future<Map<String, ({int? duration, String? date, int? views})>>
      _getMetadataViaDataApi(List<String> videoIds) async {
    final apiKey = config['DATA_API_KEY'];
    if (apiKey == null || apiKey.isEmpty || videoIds.isEmpty) {
      return const {};
    }

    const videosUrl = 'https://www.googleapis.com/youtube/v3/videos';
    const batchSize = 50;
    final batchUris = <Uri>[];
    for (var i = 0; i < videoIds.length; i += batchSize) {
      final end =
          (i + batchSize) > videoIds.length ? videoIds.length : (i + batchSize);
      final batch = videoIds.sublist(i, end);
      batchUris.add(
        Uri.parse(videosUrl).replace(queryParameters: <String, String>{
          'part': 'contentDetails,snippet,statistics',
          'id': batch.join(','),
          'key': apiKey,
        }),
      );
    }

    final metadata = <String, ({int? duration, String? date, int? views})>{};
    try {
      final responses = await Future.wait(
        batchUris.map(
          (uri) => _client.get(uri).timeout(const Duration(seconds: 4)),
        ),
      );
      for (final response in responses) {
        if (response.statusCode == 200) {
          final body = json.decode(response.body) as Map<String, dynamic>;
          final items = body['items'] as List<dynamic>? ?? const [];
          for (final item in items) {
            if (item is! Map) continue;
            final id = item['id']?.toString() ?? '';
            if (id.isEmpty) continue;
            final cd = item['contentDetails'];
            final sn = item['snippet'];
            final st = item['statistics'];
            final rawDur = cd is Map ? (cd['duration']?.toString() ?? '') : '';
            final parsedDur = _parseIso8601Duration(rawDur);
            final duration = parsedDur > 0 ? parsedDur : null;
            final rawDate =
                sn is Map ? (sn['publishedAt']?.toString().trim()) : null;
            final date =
                (rawDate != null && rawDate.isNotEmpty) ? rawDate : null;
            final views = st is Map
                ? int.tryParse(st['viewCount']?.toString() ?? '')
                : null;
            metadata[id] = (duration: duration, date: date, views: views);
            _cacheResolvedMetadata(
              id,
              duration: duration,
              date: date,
              views: views,
            );
          }
        }
      }
    } catch (_) {}
    return metadata;
  }

  Future<Map<String, ({int? duration, String? date, int? views})>>
      _getVideoMetadataBatch(
    List<String> videoIds, {
    Set<String> needDurationIds = const {},
  }) async {
    if (videoIds.isEmpty) return const {};

    final metadata = <String, ({int? duration, String? date, int? views})>{};
    final uncachedIds = <String>[];
    for (final videoId in videoIds) {
      final cached = _resolvedMetadataCache[videoId];
      if (cached != null &&
          cached.duration != null &&
          cached.date != null &&
          cached.views != null) {
        metadata[videoId] = cached;
      } else {
        if (cached != null) metadata[videoId] = cached;
        uncachedIds.add(videoId);
      }
    }

    if (uncachedIds.isEmpty) return metadata;

    // Fast path: fetch duration, publishedAt date, and viewCount in 1 call per 50 IDs.
    final batchMetadata = await _getMetadataViaDataApi(uncachedIds);
    metadata.addAll(batchMetadata);

    // Only fall back to individual /player calls for items still missing duration.
    final remainingDurationIds = uncachedIds.where((id) {
      if (!needDurationIds.contains(id)) return false;
      final meta = metadata[id];
      return meta == null || meta.duration == null;
    }).toList();
    if (remainingDurationIds.isEmpty) return metadata;

    var nextIndex = 0;
    Future<void> worker() async {
      while (nextIndex < remainingDurationIds.length) {
        final videoId = remainingDurationIds[nextIndex++];
        final meta = await _getPlayerMetadata(videoId);
        if (meta != null) metadata[videoId] = meta;
      }
    }

    final workerCount =
        remainingDurationIds.length < 12 ? remainingDurationIds.length : 12;
    await Future.wait(List.generate(workerCount, (_) => worker()));
    return metadata;
  }

  // Fill missing song duration, date, and views through batched Data API / cached player requests.
  Future<List<SongDetailed>> _hydrateSongDurations(
    List<SongDetailed> songs, {
    Map<String, ({int? duration, String? date, int? views})>? preloadedMetadata,
  }) async {
    final results = List<SongDetailed>.of(songs);
    final validIdRegex = RegExp(r'^[a-zA-Z0-9_-]{11}$');
    final missingIds = <String>{};
    final needDurationIds = <String>{};

    for (final song in results) {
      if (!validIdRegex.hasMatch(song.videoId)) continue;
      final needsDuration = song.duration == null;
      final needsDateOrViews =
          song.date == null || song.date!.isEmpty || song.views == null;
      if ((needsDuration || needsDateOrViews) &&
          (preloadedMetadata == null ||
              !preloadedMetadata.containsKey(song.videoId))) {
        missingIds.add(song.videoId);
      }
      if (needsDuration) {
        needDurationIds.add(song.videoId);
      }
    }

    final metadata = <String, ({int? duration, String? date, int? views})>{
      if (preloadedMetadata != null) ...preloadedMetadata,
      if (missingIds.isNotEmpty)
        ...(await _getVideoMetadataBatch(
          missingIds.toList(),
          needDurationIds: needDurationIds,
        )),
    };

    for (var i = 0; i < results.length; i++) {
      final song = results[i];
      final meta = metadata[song.videoId];
      if (meta == null) continue;
      final newDuration = song.duration ?? meta.duration;
      final newDate =
          (song.date != null && song.date!.isNotEmpty) ? song.date : meta.date;
      final newViews = song.views ?? meta.views;
      if (newDuration == song.duration &&
          newDate == song.date &&
          newViews == song.views) {
        continue;
      }
      results[i] = SongDetailed(
        type: song.type,
        videoId: song.videoId,
        name: song.name,
        artist: song.artist,
        album: song.album,
        duration: newDuration,
        date: newDate,
        views: newViews,
        thumbnails: song.thumbnails,
      );
    }
    return results;
  }

  Future<List<VideoDetailed>> _hydrateVideoDurations(
    List<VideoDetailed> videos, {
    Map<String, ({int? duration, String? date, int? views})>? preloadedMetadata,
  }) async {
    final results = List<VideoDetailed>.of(videos);
    final validIdRegex = RegExp(r'^[a-zA-Z0-9_-]{11}$');
    final missingIds = <String>{};
    final needDurationIds = <String>{};

    for (final video in results) {
      if (!validIdRegex.hasMatch(video.videoId)) continue;
      final needsDuration = video.duration == null;
      final needsDateOrViews =
          video.date == null || video.date!.isEmpty || video.views == null;
      if ((needsDuration || needsDateOrViews) &&
          (preloadedMetadata == null ||
              !preloadedMetadata.containsKey(video.videoId))) {
        missingIds.add(video.videoId);
      }
      if (needsDuration) {
        needDurationIds.add(video.videoId);
      }
    }

    final metadata = <String, ({int? duration, String? date, int? views})>{
      if (preloadedMetadata != null) ...preloadedMetadata,
      if (missingIds.isNotEmpty)
        ...(await _getVideoMetadataBatch(
          missingIds.toList(),
          needDurationIds: needDurationIds,
        )),
    };

    for (var i = 0; i < results.length; i++) {
      final video = results[i];
      final meta = metadata[video.videoId];
      if (meta == null) continue;
      final newDuration = video.duration ?? meta.duration;
      final newDate = (video.date != null && video.date!.isNotEmpty)
          ? video.date
          : meta.date;
      final newViews = video.views ?? meta.views;
      if (newDuration == video.duration &&
          newDate == video.date &&
          newViews == video.views) {
        continue;
      }
      results[i] = VideoDetailed(
        type: video.type,
        videoId: video.videoId,
        name: video.name,
        artist: video.artist,
        duration: newDuration,
        date: newDate,
        views: newViews,
        thumbnails: video.thumbnails,
      );
    }
    return results;
  }

  Future<List<PlaylistDetailed>> _hydratePlaylistDates(
      List<PlaylistDetailed> playlists) async {
    final apiKey = config['DATA_API_KEY'];
    if (apiKey == null || apiKey.isEmpty || playlists.isEmpty) {
      return playlists;
    }

    final results = List<PlaylistDetailed>.of(playlists);
    final missingIds = <String>{};
    for (final p in results) {
      if (p.date != null && p.date!.isNotEmpty) continue;
      final normalized =
          p.playlistId.startsWith('VL') ? p.playlistId.substring(2) : p.playlistId;
      if (normalized.isNotEmpty && !_playlistDateCache.containsKey(normalized)) {
        missingIds.add(normalized);
      }
    }

    if (missingIds.isNotEmpty) {
      const playlistsUrl = 'https://www.googleapis.com/youtube/v3/playlists';
      const batchSize = 50;
      final idList = missingIds.toList();
      final batchUris = <Uri>[];
      for (var i = 0; i < idList.length; i += batchSize) {
        final end =
            (i + batchSize) > idList.length ? idList.length : (i + batchSize);
        batchUris.add(
          Uri.parse(playlistsUrl).replace(queryParameters: <String, String>{
            'part': 'snippet',
            'id': idList.sublist(i, end).join(','),
            'key': apiKey,
          }),
        );
      }
      try {
        final responses = await Future.wait(
          batchUris.map(
            (uri) => _client.get(uri).timeout(const Duration(seconds: 4)),
          ),
        );
        for (final response in responses) {
          if (response.statusCode == 200) {
            final body = json.decode(response.body) as Map<String, dynamic>;
            final items = body['items'] as List<dynamic>? ?? const [];
            for (final item in items) {
              if (item is! Map) continue;
              final id = item['id']?.toString() ?? '';
              final publishedAt =
                  item['snippet']?['publishedAt']?.toString().trim();
              if (id.isNotEmpty &&
                  publishedAt != null &&
                  publishedAt.isNotEmpty) {
                if (_playlistDateCache.length >= 256) {
                  _playlistDateCache.remove(_playlistDateCache.keys.first);
                }
                _playlistDateCache[id] = publishedAt;
              }
            }
          }
        }
      } catch (_) {}
    }

    for (var i = 0; i < results.length; i++) {
      final p = results[i];
      if (p.date != null && p.date!.isNotEmpty) continue;
      final normalized =
          p.playlistId.startsWith('VL') ? p.playlistId.substring(2) : p.playlistId;
      final cachedDate = _playlistDateCache[normalized];
      if (cachedDate == null) continue;
      results[i] = PlaylistDetailed(
        type: p.type,
        playlistId: p.playlistId,
        name: p.name,
        artist: p.artist,
        date: cachedDate,
        views: p.views,
        thumbnails: p.thumbnails,
      );
    }
    return results;
  }

  Future<void> _hydrateHomeSectionDurations(List<HomeSection> sections) async {
    final songs = <SongDetailed>[];
    final videos = <VideoDetailed>[];
    final missingIds = <String>{};
    final needDurationIds = <String>{};
    final validIdRegex = RegExp(r'^[a-zA-Z0-9_-]{11}$');

    for (final section in sections) {
      for (final item in section.contents) {
        if (item is SongDetailed) {
          songs.add(item);
          if (validIdRegex.hasMatch(item.videoId)) {
            if (item.duration == null ||
                item.date == null ||
                item.date!.isEmpty ||
                item.views == null) {
              missingIds.add(item.videoId);
            }
            if (item.duration == null) {
              needDurationIds.add(item.videoId);
            }
          }
        } else if (item is VideoDetailed) {
          videos.add(item);
          if (validIdRegex.hasMatch(item.videoId)) {
            if (item.duration == null ||
                item.date == null ||
                item.date!.isEmpty ||
                item.views == null) {
              missingIds.add(item.videoId);
            }
            if (item.duration == null) {
              needDurationIds.add(item.videoId);
            }
          }
        }
      }
    }

    if (missingIds.isEmpty) return;

    final preloaded = await _getVideoMetadataBatch(
      missingIds.toList(),
      needDurationIds: needDurationIds,
    );
    final hydratedSongs =
        await _hydrateSongDurations(songs, preloadedMetadata: preloaded);
    final hydratedVideos =
        await _hydrateVideoDurations(videos, preloadedMetadata: preloaded);
    var songIndex = 0;
    var videoIndex = 0;
    for (final section in sections) {
      for (var i = 0; i < section.contents.length; i++) {
        if (section.contents[i] is SongDetailed) {
          section.contents[i] = hydratedSongs[songIndex++];
        } else if (section.contents[i] is VideoDetailed) {
          section.contents[i] = hydratedVideos[videoIndex++];
        }
      }
    }
  }

  Future<bool> _sendTrackingPing({
    String? baseUrl,
    Map<String, String>? queryParams,
    Uri? uri,
  }) async {
    try {
      Uri targetUri;
      if (uri != null) {
        targetUri = uri;
      } else if (baseUrl != null) {
        var urlStr = baseUrl;
        final cpnVal = queryParams?['cpn'] ?? '';
        final cmtVal = queryParams?['cmt'] ?? '0';
        final stateVal = queryParams?['state'] ?? 'playing';
        final rtVal = queryParams?['rt'] ?? cmtVal;

        // Cleanly substitute YouTube VSS telemetry macro placeholders
        urlStr = urlStr
            .replaceAll('%5BVSS_LACT%5D', '1000')
            .replaceAll('[VSS_LACT]', '1000')
            .replaceAll('%5BVSS_RT%5D', rtVal)
            .replaceAll('[VSS_RT]', rtVal)
            .replaceAll('%5BVSS_STATE%5D', stateVal)
            .replaceAll('[VSS_STATE]', stateVal)
            .replaceAll('%5BVSS_VIS%5D', '0')
            .replaceAll('[VSS_VIS]', '0')
            .replaceAll('%5BVSS_CPN%5D', cpnVal)
            .replaceAll('[VSS_CPN]', cpnVal)
            .replaceAll('%5BVSS_CMT%5D', cmtVal)
            .replaceAll('[VSS_CMT]', cmtVal)
            .replaceAll('%5BVSS_CONN%5D', '3')
            .replaceAll('[VSS_CONN]', '3');

        // Parse and merge query parameters cleanly without duplicate keys
        final existingUri = Uri.parse(urlStr);
        final mergedQuery =
            Map<String, String>.from(existingUri.queryParameters);
        if (queryParams != null) {
          mergedQuery.addAll(queryParams);
        }

        // Ensure essential client telemetry fields are present matching WEB_REMIX
        mergedQuery.putIfAbsent(
            'c', () => config['INNERTUBE_CLIENT_NAME'] ?? 'WEB_REMIX');
        mergedQuery.putIfAbsent('cver',
            () => config['INNERTUBE_CLIENT_VERSION'] ?? '1.20241104.01.00');
        mergedQuery.putIfAbsent('ver', () => '2');

        targetUri = existingUri.replace(queryParameters: mergedQuery);
      } else {
        return false;
      }

      final cookies = await cookieJar.loadForRequest(targetUri);
      final cookieString =
          cookies.map((c) => '${c.name}=${c.value}').join('; ');
      final effectiveCookies =
          (_cookieString != null && _cookieString!.isNotEmpty)
              ? _cookieString!
              : cookieString;

      const origin = 'https://music.youtube.com';
      final authHeader = _generateSapisidHash(origin);

      // Web VSS telemetry headers:
      // Uses browser User-Agent, music.youtube.com origin/referer, and SAPISIDHASH
      final headers = <String, String>{
        ..._baseHeaders,
        'Origin': origin,
        'Referer': '$origin/',
        if (effectiveCookies.isNotEmpty) 'Cookie': effectiveCookies,
        if (authHeader != null) 'Authorization': authHeader,
        if (authHeader != null) 'X-Goog-AuthUser': '0',
      };

      final res = await _client.get(targetUri, headers: headers);
      final isSuccess = res.statusCode >= 200 && res.statusCode < 400;
      print(
          '[YTTracking] 🌐 Ping -> ${targetUri.path} | HTTP ${res.statusCode} | Success: $isSuccess');
      return isSuccess;
    } catch (e) {
      print('[YTTracking] ⚠️ Ping failed: $e');
      return false;
    }
  }

  // Reports a song playback to YouTube Music's servers, which updates the
  // account's watch history and drives personalised recommendations in [getHome].
  //
  // Call this when a song begins playing (e.g. after ~5 seconds of playback)
  // and again when the song finishes or is skipped.
  //
  // [videoId]         — the song's YouTube videoId (e.g. "dQw4w9WgXcQ")
  // [songDuration]    — total duration of the song in seconds
  // [listenedSeconds] — how many seconds the user actually listened to.
  //                     Defaults to [songDuration] (full listen).
  //                     Pass a lower value if the user skipped early.
  // [cpn]             — optional client playback nonce; auto-generated if omitted.
  //
  // Does nothing if the instance is not authenticated (no cookies loaded).
  // Errors are silently caught so reporting never disrupts playback.
  Future<bool> reportPlayback({
    required String videoId,
    required int songDuration,
    int? listenedSeconds,
    String? cpn,
  }) async {
    if (!_isAuthenticated) {
      print(
          '[YTTracking] ⚠️ reportPlayback skipped: YTMusic is not authenticated (no cookies loaded).');
      return false;
    }
    if (videoId.isEmpty) return false;

    final effectiveDuration = songDuration > 0 ? songDuration : 180;
    final actualListened =
        (listenedSeconds ?? effectiveDuration).clamp(1, effectiveDuration);

    print(
        '[YTTracking] 📡 reportPlayback: videoId=$videoId (listened: ${actualListened}s / ${effectiveDuration}s)');

    // Prune stale sessions older than 2 hours
    final now = DateTime.now();
    _playbackSessions.removeWhere(
      (_, s) => now.difference(s.createdAt).inHours >= 2,
    );

    // Retrieve or create playback session
    _PlaybackSession? session = _playbackSessions[videoId];

    if (session == null) {
      final sessionCpn = cpn ?? _generateCpn();
      String? playbackUrl;
      String? watchtimeUrl;
      String? atrUrl;

      final playerData = await _fetchPlayer(videoId);

      if (playerData != null) {
        final tracking = playerData['playbackTracking'];
        if (tracking is Map) {
          playbackUrl =
              tracking['videostatsPlaybackUrl']?['baseUrl']?.toString();
          watchtimeUrl =
              tracking['videostatsWatchtimeUrl']?['baseUrl']?.toString();
          atrUrl = tracking['atrUrl']?['baseUrl']?.toString();
        }
      }

      session = _PlaybackSession(
        cpn: sessionCpn,
        playbackUrl: playbackUrl,
        watchtimeUrl: watchtimeUrl,
        atrUrl: atrUrl,
        createdAt: now,
      );
      _playbackSessions[videoId] = session;

      final clientName = config['INNERTUBE_CLIENT_NAME'] ?? 'WEB_REMIX';
      final clientVer =
          config['INNERTUBE_CLIENT_VERSION'] ?? '1.20241104.01.00';

      print(
          '[YTTracking] 🔑 Created playback session for $videoId (cpn: $sessionCpn, hasPlaybackUrl: ${playbackUrl != null}, hasAtrUrl: ${atrUrl != null}, hasWatchtimeUrl: ${watchtimeUrl != null})');

      // 1. Initial playback start ping (registers play session on YouTube)
      if (playbackUrl != null && playbackUrl.isNotEmpty) {
        print(
            '[YTTracking] ▶️ Sending initial playback start ping (playbackUrl)...');
        await _sendTrackingPing(
          baseUrl: playbackUrl,
          queryParams: {
            'cpn': session.cpn,
            'c': clientName,
            'cver': clientVer,
            'ver': '2',
          },
        );
      }
      // 2. Active playback attribution ping (ATR)
      if (atrUrl != null && atrUrl.isNotEmpty) {
        print(
            '[YTTracking] 🏷️ Sending active tracking record ping (atrUrl)...');
        await _sendTrackingPing(
          baseUrl: atrUrl,
          queryParams: {
            'cpn': session.cpn,
            'c': clientName,
            'cver': clientVer,
            'ver': '2',
          },
        );
      }
    }

    // 3. Watchtime ping (registers watched seconds & marks song in Watch History)
    var success = false;
    final isComplete = actualListened >= effectiveDuration - 5;
    final clientName = config['INNERTUBE_CLIENT_NAME'] ?? 'WEB_REMIX';
    final clientVer = config['INNERTUBE_CLIENT_VERSION'] ?? '1.20241104.01.00';

    if (session.watchtimeUrl != null && session.watchtimeUrl!.isNotEmpty) {
      final wtSuccess = await _sendTrackingPing(
        baseUrl: session.watchtimeUrl!,
        queryParams: {
          'cpn': session.cpn,
          'cmt': actualListened.toDouble().toStringAsFixed(3),
          'len': effectiveDuration.toDouble().toStringAsFixed(3),
          'st': '0.000',
          'et': actualListened.toDouble().toStringAsFixed(3),
          'state': 'playing',
          'lact': '1000',
          'rt': actualListened.toString(),
          'vis': '0',
          'c': clientName,
          'cver': clientVer,
          'ver': '2',
          if (isComplete) 'final': '1',
        },
      );
      if (wtSuccess) success = true;
    }

    // 4. Fallback direct watchtime ping if playbackTracking URLs weren't available
    if (!success &&
        session.playbackUrl == null &&
        session.watchtimeUrl == null) {
      final fallbackPlaybackUri =
          Uri.parse('https://s.youtube.com/api/stats/playback').replace(
        queryParameters: {
          'ns': 'yt',
          'el': 'detailpage',
          'cpn': session.cpn,
          'docid': videoId,
          'ver': '2',
          'c': clientName,
          'cver': clientVer,
        },
      );
      await _sendTrackingPing(uri: fallbackPlaybackUri);

      final fallbackUri =
          Uri.parse('https://s.youtube.com/api/stats/watchtime').replace(
        queryParameters: {
          'ns': 'yt',
          'el': 'detailpage',
          'cpn': session.cpn,
          'docid': videoId,
          'ver': '2',
          'cmt': actualListened.toDouble().toStringAsFixed(3),
          'len': effectiveDuration.toDouble().toStringAsFixed(3),
          'st': '0.000',
          'et': actualListened.toDouble().toStringAsFixed(3),
          'state': 'playing',
          'lact': '1000',
          'rt': actualListened.toString(),
          'vis': '0',
          'c': clientName,
          'cver': clientVer,
          if (isComplete) 'final': '1',
        },
      );
      success = await _sendTrackingPing(uri: fallbackUri);
    }

    // If song played to near completion (or user skipped after listening), remove session
    if (isComplete) {
      _playbackSessions.remove(videoId);

      // Verify whether the song was registered in the user's authentic history
      unawaited(
        getHistory().then((history) {
          final found = history.any((s) => s.videoId == videoId);
          if (found) {
            print(
                '[YTTracking] 🎉 Verified: "$videoId" is recorded in YouTube Music Watch History!');
          } else {
            print(
                '[YTTracking] ℹ️ History sync check: "$videoId" was sent with final=1; YouTube history typically indexes within 1-2 minutes.');
          }
        }).catchError((_) {}),
      );
    }

    print(
        '[YTTracking] ⏱️ Watchtime report for $videoId result: success=$success');
    return success;
  }

  // Convenience helper to add a song to the user's YouTube Music listening history.
  // Mirrors `add_history_item` from ytmusicapi.
  Future<bool> addHistoryItem(String videoId, {int duration = 180}) async {
    return reportPlayback(
      videoId: videoId,
      songDuration: duration,
      listenedSeconds: duration,
    );
  }

  /// Retrieves the user's authentic playback history from YouTube Music (`FEmusic_history`).
  Future<List<SongDetailed>> getHistory() async {
    if (!_isAuthenticated) return [];
    try {
      final data = await constructRequest("browse",
          body: {"browseId": "FEmusic_history"});
      if (data == null) return [];

      final results = traverseList(data, ["musicResponsiveListItemRenderer"]);
      return results
          .map(SongParser.parseSearchResult)
          .where((s) => s.videoId.isNotEmpty)
          .toList();
    } catch (_) {
      return [];
    }
  }

  /// Retrieves search suggestions for a given query.
  Future<List<String>> getSearchSuggestions(String query) async {
    final response = await constructRequest("music/get_search_suggestions",
        body: {"input": query});

    return traverseList(response, ["query"]).whereType<String>().toList();
  }

  /// Performs a search for music with the given query and returns a list of search results.
  Future<List<SearchResult>> search(String query) async {
    final searchData = await constructRequest(
      "search",
      body: {"query": query, "params": null},
    );

    final results = traverseList(searchData, ["musicResponsiveListItemRenderer"])
        .map(SearchParser.parse)
        .where((e) => e != null)
        .cast<SearchResult>()
        .toList();
    final songs = results
        .whereType<SongDetailedSearchResult>()
        .map((result) => result.songDetailed)
        .toList();
    final videos = results
        .whereType<VideoDetailedSearchResult>()
        .map((result) => result.videoDetailed)
        .toList();
    final hydratedSongs = await _hydrateSongDurations(songs);
    final hydratedVideos = await _hydrateVideoDurations(videos);
    var songIndex = 0;
    var videoIndex = 0;
    return results.map((result) {
      if (result is SongDetailedSearchResult) {
        return SongDetailedSearchResult(songDetailed: hydratedSongs[songIndex++]);
      }
      if (result is VideoDetailedSearchResult) {
        return VideoDetailedSearchResult(videoDetailed: hydratedVideos[videoIndex++]);
      }
      return result;
    }).toList();
  }

  Future<SearchPage<T>> _searchShelfPaginated<T>(
    String query, {
    required String params,
    required T Function(dynamic item) parser,
    required String Function(T item) idOf,
    String? continuationToken,
    int minResults = 50,
    int maxPages = 4,
  }) async {
    final items = <T>[];
    final seenIds = <String>{};
    final seenTokens = <String>{};

    void addRawResponse(dynamic response) {
      final rawList =
          traverseList(response, ["musicResponsiveListItemRenderer"]);
      for (final raw in rawList) {
        final parsed = parser(raw);
        final id = idOf(parsed);
        if (id.isNotEmpty && !seenIds.add(id)) continue;
        items.add(parsed);
      }
    }

    String? nextToken = continuationToken;
    var pagesFetched = 0;

    if (nextToken == null) {
      final firstPage = await constructRequest(
        "search",
        body: {"query": query, "params": params},
      );
      addRawResponse(firstPage);
      nextToken = _extractContinuationToken(firstPage);
      pagesFetched = 1;
    }

    while (nextToken != null &&
        nextToken.isNotEmpty &&
        nextToken != 'null' &&
        (continuationToken != null
            ? pagesFetched == 0
            : items.length < minResults) &&
        pagesFetched < maxPages) {
      if (!seenTokens.add(nextToken)) break;
      pagesFetched++;
      try {
        final contData = await constructRequest(
          "search",
          query: {"continuation": nextToken, "ctoken": nextToken},
        );
        addRawResponse(contData);
        nextToken = _extractContinuationToken(contData);
      } catch (_) {
        break;
      }
    }

    final remainingToken = (nextToken != null &&
            nextToken.isNotEmpty &&
            nextToken != 'null' &&
            !seenTokens.contains(nextToken))
        ? nextToken
        : null;

    return SearchPage<T>(
      items: items,
      continuationToken: remainingToken,
    );
  }

  // Performs a paginated search for songs with metadata hydration.
  Future<SearchPage<SongDetailed>> searchSongsPaginated(
    String query, {
    String? continuationToken,
    int minResults = 50,
  }) async {
    final page = await _searchShelfPaginated<SongDetailed>(
      query,
      params: "Eg-KAQwIARAAGAAgACgAMABqChAEEAMQCRAFEAo%3D",
      parser: SongParser.parseSearchResult,
      idOf: (s) => s.videoId,
      continuationToken: continuationToken,
      minResults: minResults,
    );
    final hydrated = await _hydrateSongDurations(page.items);
    return SearchPage<SongDetailed>(
      items: hydrated,
      continuationToken: page.continuationToken,
    );
  }

  // Performs a search specifically for songs with the given query and returns at least [minResults] items where available.
  Future<List<SongDetailed>> searchSongs(
    String query, {
    int minResults = 50,
  }) async {
    final page = await searchSongsPaginated(query, minResults: minResults);
    return page.items;
  }

  // Performs a paginated search for videos with metadata hydration.
  Future<SearchPage<VideoDetailed>> searchVideosPaginated(
    String query, {
    String? continuationToken,
    int minResults = 50,
  }) async {
    final page = await _searchShelfPaginated<VideoDetailed>(
      query,
      params: "Eg-KAQwIABABGAAgACgAMABqChAEEAMQCRAFEAo%3D",
      parser: VideoParser.parseSearchResult,
      idOf: (v) => v.videoId,
      continuationToken: continuationToken,
      minResults: minResults,
    );
    final hydrated = await _hydrateVideoDurations(page.items);
    return SearchPage<VideoDetailed>(
      items: hydrated,
      continuationToken: page.continuationToken,
    );
  }

  // Performs a search specifically for videos with the given query and returns at least [minResults] items where available.
  Future<List<VideoDetailed>> searchVideos(
    String query, {
    int minResults = 50,
  }) async {
    final page = await searchVideosPaginated(query, minResults: minResults);
    return page.items;
  }

  /// Performs a search specifically for artists with the given query and returns a list of artist details.
  Future<List<ArtistDetailed>> searchArtists(String query) async {
    final searchData = await constructRequest(
      "search",
      body: {
        "query": query,
        "params": "Eg-KAQwIABAAGAAgASgAMABqChAEEAMQCRAFEAo%3D"
      },
    );

    return traverseList(searchData, ["musicResponsiveListItemRenderer"])
        .map(ArtistParser.parseSearchResult)
        .toList();
  }

  /// Performs a search specifically for albums with the given query and returns a list of album details.
  Future<List<AlbumDetailed>> searchAlbums(String query) async {
    final searchData = await constructRequest(
      "search",
      body: {
        "query": query,
        "params": "Eg-KAQwIABAAGAEgACgAMABqChAEEAMQCRAFEAo%3D"
      },
    );

    return traverseList(searchData, ["musicResponsiveListItemRenderer"])
        .map(AlbumParser.parseSearchResult)
        .toList();
  }

  /// Performs a search specifically for playlists with the given query and returns a list of playlist details.
  Future<List<PlaylistDetailed>> searchPlaylists(String query) async {
    final searchData = await constructRequest(
      "search",
      body: {
        "query": query,
        "params": "Eg-KAQwIABAAGAAgACgBMABqChAEEAMQCRAFEAo%3D"
      },
    );

    final playlists = traverseList(
            searchData, ["musicResponsiveListItemRenderer"])
        .map(PlaylistParser.parseSearchResult)
        .toList();
    return _hydratePlaylistDates(playlists);
  }

  /// Retrieves detailed information about a song given its video ID.
  Future<SongFull> getSong(String videoId) async {
    if (!RegExp(r"^[a-zA-Z0-9-_]{11}$").hasMatch(videoId)) {
      throw Exception("Invalid videoId");
    }

    final data = await _fetchPlayer(videoId);
    if (data == null) {
      throw Exception("Failed to fetch player data for videoId $videoId");
    }

    final song = SongParser.parse(data);
    if (song.videoId != videoId) {
      throw Exception("Invalid videoId");
    }
    return song;
  }

  /// Retrieves a list of up next songs for a given video ID.
  Future<List<UpNextsDetails>> getUpNexts(String videoId) async {
    if (!RegExp(r"^[a-zA-Z0-9-_]{11}$").hasMatch(videoId)) {
      throw Exception("Invalid videoId");
    }

    final data = await constructRequest("next", body: {
      "videoId": videoId,
      "playlistId": "RDAMVM$videoId",
      "isAudioOnly": true,
    });

    final tabs = data?['contents']?['singleColumnMusicWatchNextResultsRenderer']
                ?['tabbedRenderer']?['watchNextTabbedResultsRenderer']?['tabs']
            ?[0]?['tabRenderer']?['content']?['musicQueueRenderer']?['content']
        ?['playlistPanelRenderer']?['contents'];

    if (tabs == null) {
      throw Exception("Invalid response structure");
    }

    final List<dynamic> tabsList = tabs is List ? tabs : [];

    return tabsList.skip(1).map((item) {
      final renderer = item['playlistPanelVideoRenderer'];
      final videoId = renderer['videoId'] ?? '';
      final title = renderer['title']?['runs']?[0]?['text'] ?? '';

      // Parse artist information from longBylineText
      final longBylineRuns = renderer['longBylineText']?['runs'];
      final artistName = longBylineRuns?[0]?['text'] ?? '';
      final artistId = longBylineRuns?[0]?['navigationEndpoint']
          ?['browseEndpoint']?['browseId'];

      // Parse album information (usually at index 2 in longBylineText.runs)
      AlbumBasic? album;
      if (longBylineRuns != null && longBylineRuns.length > 2) {
        final albumName = longBylineRuns[2]?['text'];
        final albumId = longBylineRuns[2]?['navigationEndpoint']
            ?['browseEndpoint']?['browseId'];
        if (albumName != null && albumId != null) {
          album = AlbumBasic(
            name: albumName,
            albumId: albumId,
          );
        }
      }

      // Parse duration
      final durationText = renderer['lengthText']?['runs']?[0]?['text'];
      final duration = Parser.parseDuration(durationText) ?? 0;

      // Parse thumbnails
      final thumbnailsList = renderer['thumbnail']?['thumbnails'];
      final thumbnails = thumbnailsList is List
          ? thumbnailsList.map((item) => ThumbnailFull.fromMap(item)).toList()
          : <ThumbnailFull>[];

      return UpNextsDetails(
        type: "SONG",
        videoId: videoId,
        title: title,
        artists: ArtistBasic(
          name: artistName,
          artistId: artistId,
        ),
        album: album,
        duration: duration,
        thumbnails: thumbnails,
      );
    }).toList();
  }

  /// Retrieves detailed information about a video given its video ID.
  Future<VideoFull> getVideo(String videoId) async {
    if (!RegExp(r"^[a-zA-Z0-9-_]{11}$").hasMatch(videoId)) {
      throw Exception("Invalid videoId");
    }

    final data = await _fetchPlayer(videoId);
    if (data == null) {
      throw Exception("Failed to fetch player data for videoId $videoId");
    }

    final video = VideoParser.parse(data);
    if (video.videoId != videoId) {
      throw Exception("Invalid videoId");
    }
    return video;
  }

  /// Retrieves the lyrics of a song given its video ID.
  Future<String?> getLyrics(String videoId) async {
    if (!RegExp(r"^[a-zA-Z0-9-_]{11}$").hasMatch(videoId)) {
      throw Exception("Invalid videoId");
    }

    final data = await constructRequest("next", body: {"videoId": videoId});
    final browseId =
        traverse(traverseList(data, ["tabs", "tabRenderer"])[1], ["browseId"]);

    final lyricsData =
        await constructRequest("browse", body: {"browseId": browseId});
    final lyrics =
        traverseString(lyricsData, ["description", "runs", "text"])?.trim();

    return lyrics
        ?.replaceAll("\r", "")
        .split("\n")
        .where((element) => element.isNotEmpty)
        .join("\n");
  }

  Future<TimedLyricsRes?> getTimedLyrics(String videoId) async {
    if (!RegExp(r"^[a-zA-Z0-9-_]{11}$").hasMatch(videoId)) {
      throw Exception("Invalid videoId");
    }

    final data = await constructRequest("next", body: {"videoId": videoId});
    final browseId =
        traverse(traverseList(data, ["tabs", "tabRenderer"])[1], ["browseId"]);

    final lyricsData = await constructRequest(
      "browse",
      body: {"browseId": browseId},
      options: ClientRequestOptions(
          clientName: androidClientName, clientVersion: androidClientVersion),
    );

    final timedLyrics =
        traverse(lyricsData, ['contents', 'type', 'lyricsData']);

    if (timedLyrics == null) {
      return null;
    }

    if (timedLyrics is List) {
      return null;
    }

    return TimedLyricsRes.fromMap(timedLyrics);
  }

  /// Retrieves detailed information about an artist given its artist ID.
  Future<ArtistFull> getArtist(String artistId) async {
    final data = await constructRequest("browse", body: {"browseId": artistId});

    final artist = ArtistParser.parse(data, artistId);
    final hydrated = await Future.wait([
      _hydrateSongDurations(artist.topSongs),
      _hydrateVideoDurations(artist.topVideos),
    ]);
    artist.topSongs.setAll(0, hydrated[0] as List<SongDetailed>);
    artist.topVideos.setAll(0, hydrated[1] as List<VideoDetailed>);
    return artist;
  }

  /// Retrieves a list of songs by a specific artist given the artist's ID.
  Future<List<SongDetailed>> getArtistSongs(String artistId) async {
    final artistData =
        await constructRequest("browse", body: {"browseId": artistId});
    final browseToken =
        traverse(artistData, ["musicShelfRenderer", "title", "browseId"]);

    if (browseToken is List) {
      return [];
    }

    final songsData =
        await constructRequest("browse", body: {"browseId": browseToken});
    final continueToken = traverse(songsData, ["continuation"]);
    late final Map moreSongsData;

    if (continueToken is String &&
        continueToken.isNotEmpty &&
        continueToken != 'null') {
      moreSongsData = await constructRequest(
        "browse",
        query: {"continuation": continueToken},
      );
    } else {
      moreSongsData = {};
    }

    final songs = [
      ...traverseList(songsData, ["musicResponsiveListItemRenderer"]),
      ...traverseList(moreSongsData, ["musicResponsiveListItemRenderer"]),
    ]
        .map((s) => SongParser.parseArtistSong(
              s,
              ArtistBasic(
                artistId: artistId,
                name: traverseString(artistData, ["header", "title", "text"]) ??
                    '',
              ),
            ))
        .toList();
    return _hydrateSongDurations(songs);
  }

  /// Retrieves a list of albums by a specific artist given the artist's ID.
  Future<List<AlbumDetailed>> getArtistAlbums(String artistId) async {
    final artistData =
        await constructRequest("browse", body: {"browseId": artistId});
    final artistAlbumsData =
        traverseList(artistData, ["musicCarouselShelfRenderer"])[0];
    final browseBody =
        traverse(artistAlbumsData, ["moreContentButton", "browseEndpoint"]);
    if (browseBody is List) {
      return [];
    }
    final albumsData = await constructRequest(
      "browse",
      body: browseBody is List ? {} : browseBody,
    );

    return [
      ...traverseList(albumsData, ["musicTwoRowItemRenderer"])
          .map(
            (item) => AlbumParser.parseArtistAlbum(
              item,
              ArtistBasic(
                artistId: artistId,
                name: traverseString(albumsData, ["header", "runs", "text"]) ??
                    '',
              ),
            ),
          )
          .where(
            (album) => album.artist.artistId == artistId,
          ),
    ];
  }

  Future<List<AlbumDetailed>> getArtistSingles(String artistId) async {
    final artistData =
        await constructRequest("browse", body: {"browseId": artistId});

    final artistSinglesData =
        traverseList(artistData, ["musicCarouselShelfRenderer"]).length < 2
            ? []
            : traverseList(artistData, ["musicCarouselShelfRenderer"])
                .elementAt(1);

    final browseBody =
        traverse(artistSinglesData, ["moreContentButton", "browseEndpoint"]);
    if (browseBody is List) {
      return [];
    }

    final singlesData = await constructRequest(
      "browse",
      body: browseBody is List ? {} : browseBody,
    );

    return [
      ...traverseList(singlesData, ["musicTwoRowItemRenderer"])
          .map(
            (item) => AlbumParser.parseArtistAlbum(
              item,
              ArtistBasic(
                artistId: artistId,
                name: traverseString(singlesData, ["header", "runs", "text"]) ??
                    '',
              ),
            ),
          )
          .where(
            (album) => album.artist.artistId == artistId,
          ),
    ];
  }

  /// Retrieves detailed information about an album given its album ID.
  ///
  /// Songs (including videoIds, durations, thumbnails) are fully parsed from
  /// the single browse response — no secondary artist-songs fetch needed.
  Future<AlbumFull> getAlbum(String albumId) async {
    final browseId = (albumId.startsWith("OLAK") && !albumId.startsWith("VL"))
        ? "VL$albumId"
        : albumId;
    final data = await constructRequest("browse", body: {"browseId": browseId});
    return AlbumParser.parse(data, albumId);
  }

  /// Retrieves detailed information about a playlist given its playlist ID.
  Future<PlaylistFull> getPlaylist(String playlistId) async {
    if (!playlistId.startsWith("VL") && !playlistId.startsWith("MPREb_")) {
      playlistId = "VL$playlistId";
    }

    final data =
        await constructRequest("browse", body: {"browseId": playlistId});

    return PlaylistParser.parse(data, playlistId);
  }

  /// Retrieves a list of videos from a playlist given its playlist ID.
  ///
  /// Uses the fast internal YT Music browse endpoint first (1 single HTTP request
  /// returning up to 100 songs with duration and thumbnails in ~500ms).
  /// Falls back to the YouTube Data API v3 if the playlist is not a YT Music playlist.
  Future<List<VideoDetailed>> getPlaylistVideos(String playlistId) async {
    // 1. Fast Path: YT Music InnerTube browse
    try {
      final videos = await _getPlaylistVideosViaBrowse(playlistId);
      if (videos.isNotEmpty) {
        return videos;
      }
    } catch (_) {}

    // 2. Fallback Path: YouTube Data API v3
    final dataApiKey = config['DATA_API_KEY'];
    if (dataApiKey != null && dataApiKey.isNotEmpty) {
      try {
        return await _getPlaylistVideosViaDataApi(playlistId, dataApiKey);
      } catch (_) {}
    }

    return const [];
  }

  /// Fast path: uses the internal YT Music browse endpoint with full continuation support.
  Future<List<VideoDetailed>> _getPlaylistVideosViaBrowse(
      String playlistId) async {
    if (!playlistId.startsWith("VL") && !playlistId.startsWith("MPREb_")) {
      playlistId = "VL$playlistId";
    }

    final playlistData =
        await constructRequest("browse", body: {"browseId": playlistId});

    // 1. Direct shelf and continuation token extraction
    List? rawItems;
    String? continuationToken;
    try {
      final tabs = playlistData['contents']
          ?['singleColumnBrowseResultsRenderer']?['tabs'] as List?;
      if (tabs != null && tabs.isNotEmpty) {
        final sectionContents = tabs[0]?['tabRenderer']?['content']
            ?['sectionListRenderer']?['contents'] as List?;
        if (sectionContents != null && sectionContents.isNotEmpty) {
          for (final section in sectionContents) {
            if (section is Map) {
              final shelf = section['musicPlaylistShelfRenderer'] ??
                  section['musicShelfRenderer'];
              if (shelf is Map) {
                rawItems = shelf['contents'] as List?;
                continuationToken = _extractContinuationTokenFromShelf(shelf);
                if (rawItems != null) break;
              }
            }
          }
        }
      }
    } catch (_) {}

    // Fallback if direct tabs extraction missed it
    rawItems ??= traverseList(
      playlistData,
      ["musicPlaylistShelfRenderer", "musicResponsiveListItemRenderer"],
    );

    // Fallback for continuation token if not found in shelf
    continuationToken ??= _extractContinuationToken(playlistData);

    // Keep only song items, excluding continuationItemRenderer
    final songs = <dynamic>[];
    if (rawItems.isNotEmpty) {
      for (final item in rawItems) {
        if (item is Map && item.containsKey('continuationItemRenderer'))
          continue;
        songs.add(item);
      }
    }

    // 2. Fetch continuation pages if the playlist has more songs (>100 songs)
    var pageCount = 0;
    const maxPages = 20; // Support up to 2,100 songs
    final seenContinuations = <String>{};

    while (continuationToken != null &&
        continuationToken.isNotEmpty &&
        continuationToken != 'null' &&
        pageCount < maxPages) {
      if (!seenContinuations.add(continuationToken)) break;
      pageCount++;

      try {
        final songsData = await constructRequest(
          "browse",
          query: {"continuation": continuationToken},
        );

        // Reset token before extracting from the new response
        continuationToken = null;

        List? contItems;
        final shelfCont = songsData['continuationContents']
                ?['musicPlaylistShelfContinuation'] ??
            songsData['continuationContents']?['musicShelfContinuation'] ??
            songsData['sectionListContinuation'];

        if (shelfCont is Map) {
          final contents = shelfCont['contents'] as List?;
          if (contents != null && contents.isNotEmpty) {
            contItems = contents;
          }
          continuationToken = _extractContinuationTokenFromShelf(shelfCont);
        }

        // Fallback token extraction from entire continuation response
        continuationToken ??= _extractContinuationToken(songsData);

        if (contItems != null && contItems.isNotEmpty) {
          for (final item in contItems) {
            if (item is Map && item.containsKey('continuationItemRenderer'))
              continue;
            songs.add(item);
          }
        } else {
          final fallbackItems =
              traverseList(songsData, ["musicResponsiveListItemRenderer"]);
          if (fallbackItems.isNotEmpty) {
            songs.addAll(fallbackItems);
          } else {
            break;
          }
        }
      } catch (_) {
        break;
      }
    }

    return songs
        .map(VideoParser.parsePlaylistVideo)
        .whereType<VideoDetailed>()
        .toList();
  }

  /// Extracts continuation token directly from a shelf or continuation shelf map.
  static String? _extractContinuationTokenFromShelf(Map shelf) {
    // 1. Check inside shelf['contents'] for continuationItemRenderer
    final contents = shelf['contents'] as List?;
    if (contents != null && contents.isNotEmpty) {
      for (int i = contents.length - 1;
          i >= 0 && i >= contents.length - 5;
          i--) {
        final item = contents[i];
        if (item is Map && item.containsKey('continuationItemRenderer')) {
          final token = _tokenFromContinuationEndpoint(
              item['continuationItemRenderer']?['continuationEndpoint']);
          if (token != null) return token;
        }
      }
    }

    // 2. Check shelf['continuations']
    final continuations = shelf['continuations'] as List?;
    if (continuations != null && continuations.isNotEmpty) {
      for (final c in continuations) {
        if (c is Map) {
          final token = c['nextContinuationData']?['continuation'] ??
              c['reloadContinuationData']?['continuation'] ??
              c['nextRadioContinuationData']?['continuation'];
          if (token != null &&
              token.toString().isNotEmpty &&
              token.toString() != 'null') {
            return token.toString();
          }
        }
      }
    }

    return null;
  }

  /// Extracts token from a continuation endpoint map.
  static String? _tokenFromContinuationEndpoint(dynamic endpoint) {
    if (endpoint is! Map) return null;
    final command = endpoint['continuationCommand'];
    if (command is Map) {
      final token = command['token'] ?? command['continuation'];
      if (token != null &&
          token.toString().isNotEmpty &&
          token.toString() != 'null') {
        return token.toString();
      }
    }
    final token = endpoint['continuation'] ?? endpoint['token'];
    if (token != null &&
        token.toString().isNotEmpty &&
        token.toString() != 'null') {
      return token.toString();
    }
    return null;
  }

  /// Deep recursive search for a continuation token in any InnerTube JSON response.
  static String? _extractContinuationToken(dynamic node) {
    if (node == null) return null;

    if (node is Map) {
      // Check continuationCommand -> token
      if (node.containsKey('continuationCommand') &&
          node['continuationCommand'] is Map) {
        final token = node['continuationCommand']['token'] ??
            node['continuationCommand']['continuation'];
        if (token != null &&
            token.toString().isNotEmpty &&
            token.toString() != 'null') {
          return token.toString();
        }
      }

      // Check nextContinuationData -> continuation
      if (node.containsKey('nextContinuationData') &&
          node['nextContinuationData'] is Map) {
        final token = node['nextContinuationData']['continuation'];
        if (token != null &&
            token.toString().isNotEmpty &&
            token.toString() != 'null') {
          return token.toString();
        }
      }

      // Check continuationItemRenderer
      if (node.containsKey('continuationItemRenderer') &&
          node['continuationItemRenderer'] is Map) {
        final token = _tokenFromContinuationEndpoint(
            node['continuationItemRenderer']['continuationEndpoint']);
        if (token != null) return token;
      }

      for (final v in node.values) {
        if (v is Map || v is List) {
          final token = _extractContinuationToken(v);
          if (token != null) return token;
        }
      }
    } else if (node is List) {
      for (int i = node.length - 1; i >= 0; i--) {
        final item = node[i];
        if (item is Map || item is List) {
          final token = _extractContinuationToken(item);
          if (token != null) return token;
        }
      }
    }

    return null;
  }

  /// Extracts continuation token specifically for a section list (home/feed browse).
  /// This prevents recursing into individual carousel items (which could hijack the feed pagination).
  static String? _extractSectionListContinuationToken(dynamic data) {
    if (data == null) return null;

    if (data is Map) {
      // 1. Direct sectionListContinuation from a continuation response
      final contContents = data['continuationContents'];
      if (contContents is Map) {
        final slc = contContents['sectionListContinuation'];
        if (slc is Map) {
          final token = _tokenFromSectionList(slc);
          if (token != null) return token;
        }
      }

      if (data.containsKey('sectionListContinuation') &&
          data['sectionListContinuation'] is Map) {
        final token = _tokenFromSectionList(data['sectionListContinuation']);
        if (token != null) return token;
      }

      // 2. sectionListRenderer inside browse response tabs
      final tabs = traverseList(data, [
        "contents",
        "singleColumnBrowseResultsRenderer",
        "tabs",
      ]);
      for (final tab in tabs) {
        if (tab is Map) {
          final slr =
              traverse(tab, ["tabRenderer", "content", "sectionListRenderer"]);
          if (slr is Map) {
            final token = _tokenFromSectionList(slr);
            if (token != null) return token;
          }
        }
      }

      final directSlr = traverse(data, ["sectionListRenderer"]);
      if (directSlr is Map) {
        final token = _tokenFromSectionList(directSlr);
        if (token != null) return token;
      }
    }

    // Fallback to recursive search if not found directly
    return _extractContinuationToken(data);
  }

  static String? _tokenFromSectionList(Map sl) {
    // Check sl['continuations']
    final continuations = sl['continuations'];
    if (continuations is List && continuations.isNotEmpty) {
      for (final c in continuations) {
        if (c is Map) {
          final token = c['nextContinuationData']?['continuation'] ??
              c['reloadContinuationData']?['continuation'];
          if (token != null && token.toString().isNotEmpty) {
            return token.toString();
          }
        }
      }
    }

    // Check last items in sl['contents'] for continuationItemRenderer
    final contents = sl['contents'];
    if (contents is List && contents.isNotEmpty) {
      for (int i = contents.length - 1; i >= 0; i--) {
        final item = contents[i];
        if (item is Map && item.containsKey('continuationItemRenderer')) {
          final endpoint =
              item['continuationItemRenderer']?['continuationEndpoint'];
          final token = _tokenFromContinuationEndpoint(endpoint);
          if (token != null && token.isNotEmpty) return token;
        }
      }
    }
    return null;
  }

  /// Optimized Data API v3 fallback:
  /// Requests 'part=snippet,contentDetails' on playlistItems so metadata is retrieved immediately,
  /// then fetches only 'part=contentDetails' (duration) in parallel batches from videos.list.
  Future<List<VideoDetailed>> _getPlaylistVideosViaDataApi(
      String playlistId, String apiKey) async {
    const itemsUrl = 'https://www.googleapis.com/youtube/v3/playlistItems';
    const videosUrl = 'https://www.googleapis.com/youtube/v3/videos';

    final cleanPlaylistId =
        playlistId.startsWith("VL") ? playlistId.substring(2) : playlistId;

    Uri buildItemsUri(String? pageToken) =>
        Uri.parse(itemsUrl).replace(queryParameters: <String, String>{
          'part': 'snippet,contentDetails',
          'playlistId': cleanPlaylistId,
          'maxResults': '50',
          'key': apiKey,
          if (pageToken != null) 'pageToken': pageToken,
        });

    final firstResponse = await _client.get(buildItemsUri(null));
    if (firstResponse.statusCode != 200) {
      throw Exception(
          'getPlaylistVideos [playlistItems]: HTTP ${firstResponse.statusCode} — ${firstResponse.body}');
    }
    final firstBody = json.decode(firstResponse.body) as Map<String, dynamic>;

    final allPageBodies = <Map<String, dynamic>>[firstBody];

    // Fetch up to 10 additional pages (550 songs total)
    var currentPageToken = firstBody['nextPageToken'] as String?;
    final seenTokens = <String>{};
    var pageCount = 0;
    while (currentPageToken != null &&
        currentPageToken.isNotEmpty &&
        pageCount < 10) {
      if (!seenTokens.add(currentPageToken)) break;
      pageCount++;
      try {
        final resp = await _client.get(buildItemsUri(currentPageToken));
        if (resp.statusCode != 200) break;
        final body = json.decode(resp.body) as Map<String, dynamic>;
        allPageBodies.add(body);
        currentPageToken = body['nextPageToken'] as String?;
      } catch (_) {
        break;
      }
    }

    // Extract video items and IDs
    final videoItems = <Map<String, dynamic>>[];
    final videoIds = <String>[];
    final seenIds = <String>{};

    for (final body in allPageBodies) {
      final items = body['items'] as List<dynamic>? ?? [];
      for (final item in items) {
        if (item is Map<String, dynamic>) {
          final cd = item['contentDetails'] as Map<String, dynamic>?;
          final sn = item['snippet'] as Map<String, dynamic>?;
          final id = cd?['videoId']?.toString() ??
              sn?['resourceId']?['videoId']?.toString();
          if (id != null && id.isNotEmpty && seenIds.add(id)) {
            videoIds.add(id);
            videoItems.add(item);
          }
        }
      }
    }

    if (videoIds.isEmpty) return const [];

    // Fetch ONLY durations from videos.list in parallel batches
    const batchSize = 50;
    final batchUris = <Uri>[];
    for (var i = 0; i < videoIds.length; i += batchSize) {
      final batch =
          videoIds.sublist(i, (i + batchSize).clamp(0, videoIds.length));
      batchUris
          .add(Uri.parse(videosUrl).replace(queryParameters: <String, String>{
        'part': 'contentDetails',
        'id': batch.join(','),
        'key': apiKey,
      }));
    }

    final durationMap = <String, int>{};
    try {
      final responses =
          await Future.wait(batchUris.map((uri) => _client.get(uri)));
      for (final response in responses) {
        if (response.statusCode == 200) {
          final body = json.decode(response.body) as Map<String, dynamic>;
          final items = body['items'] as List<dynamic>? ?? [];
          for (final item in items) {
            final id = item['id'] as String? ?? '';
            final cd = item['contentDetails'] as Map<String, dynamic>? ?? {};
            final dur = _parseIso8601Duration(cd['duration'] as String? ?? '');
            if (id.isNotEmpty) durationMap[id] = dur;
          }
        }
      }
    } catch (_) {}

    // Map directly from videoItems
    final results = <VideoDetailed>[];
    const thumbOrder = ['maxres', 'standard', 'high', 'medium', 'default'];

    for (final item in videoItems) {
      final cd = item['contentDetails'] as Map<String, dynamic>? ?? {};
      final snippet = item['snippet'] as Map<String, dynamic>? ?? {};
      final id = cd['videoId']?.toString() ??
          snippet['resourceId']?['videoId']?.toString() ??
          '';

      final title = snippet['title'] as String? ?? '';
      final channelTitle = snippet['videoOwnerChannelTitle'] as String? ??
          snippet['channelTitle'] as String? ??
          '';
      final channelId = snippet['videoOwnerChannelId'] as String? ??
          snippet['channelId'] as String?;

      final rawThumbs = snippet['thumbnails'] as Map<String, dynamic>? ?? {};
      final thumbnails =
          thumbOrder.where((k) => rawThumbs.containsKey(k)).map((k) {
        final t = rawThumbs[k] as Map<String, dynamic>;
        return ThumbnailFull(
          url: t['url'] as String? ?? '',
          width: t['width'] as int? ?? 0,
          height: t['height'] as int? ?? 0,
        );
      }).toList();

      final dur = durationMap[id] ?? 0;

      results.add(VideoDetailed(
        type: 'VIDEO',
        videoId: id,
        name: title,
        artist: ArtistBasic(
          name: channelTitle,
          artistId: channelId,
        ),
        duration: dur > 0 ? dur : null,
        date: ItemMetadata.date(item) ?? snippet['publishedAt']?.toString(),
        views: ItemMetadata.views(item),
        thumbnails: thumbnails,
      ));
    }

    return results;
  }

  /// Parses an ISO 8601 duration string (e.g. `PT3H4M12S`) into seconds.
  static int _parseIso8601Duration(String raw) {
    final match = RegExp(
      r'P(?:(\d+)W)?(?:(\d+)D)?(?:T(?:(\d+)H)?(?:(\d+)M)?(?:(\d+)S)?)?',
    ).firstMatch(raw);
    if (match == null) return 0;
    final weeks = int.tryParse(match.group(1) ?? '') ?? 0;
    final days = int.tryParse(match.group(2) ?? '') ?? 0;
    final hours = int.tryParse(match.group(3) ?? '') ?? 0;
    final minutes = int.tryParse(match.group(4) ?? '') ?? 0;
    final seconds = int.tryParse(match.group(5) ?? '') ?? 0;
    return (weeks * 7 + days) * 86400 + hours * 3600 + minutes * 60 + seconds;
  }

  /// Retrieves the home sections of the music platform.
  Future<List<HomeSection>> getHomeSections() async {
    final homeFuture =
        constructRequest("browse", body: {"browseId": feMusicHome});
    final newReleasesFuture =
        constructRequest("browse", body: {"browseId": feMusicNewReleases})
            .catchError((_) => null);

    final results = await Future.wait([homeFuture, newReleasesFuture]);
    final homeData = results[0];
    final newReleasesData = results[1];

    final sections = <dynamic>[];
    if (homeData != null) {
      sections
          .addAll(traverseList(homeData, ["sectionListRenderer", "contents"]));
    }
    if (newReleasesData != null) {
      sections.addAll(
          traverseList(newReleasesData, ["sectionListRenderer", "contents"]));
    }

    dynamic continuation = _extractContinuationToken(homeData);
    final seen = <String>{};
    var pageCount = 0;
    while (continuation != null &&
        continuation.toString().isNotEmpty &&
        continuation != 'null' &&
        pageCount < 3) {
      if (!seen.add(continuation.toString())) break;
      pageCount++;
      try {
        final contData = await constructRequest("browse",
            query: {"continuation": continuation.toString()});

        List<dynamic> newContents = [];
        final contContents = contData?['continuationContents'];
        if (contContents is Map) {
          final slc = contContents['sectionListContinuation'];
          if (slc is Map) {
            final c = slc['contents'];
            if (c is List) newContents = c;
          }
        }
        if (newContents.isEmpty) {
          newContents =
              traverseList(contData, ["sectionListContinuation", "contents"]);
        }
        sections.addAll(newContents.where(
            (i) => i is! Map || !i.containsKey('continuationItemRenderer')));
        continuation = _extractContinuationToken(contData);
      } catch (_) {
        break;
      }
    }

    final parsedSections = sections
        .map((item) {
          try {
            return Parser.parseHomeSection(item);
          } catch (_) {
            return null;
          }
        })
        .whereType<HomeSection>()
        .where((section) => section.contents.isNotEmpty)
        .toList();
    await _hydrateHomeSectionDurations(parsedSections);
    return parsedSections;
  }

  //  Returns the YT Music home page as a list of [HomeSection] objects,
  //  mirroring exactly what the app shows: Top picks, Trending, New releases,
  //  Top albums, Moods & genres, etc.

  //  [country] is an ISO 3166-1 alpha-2 country code (e.g. `"US"`, `"IN"`,
  //  `"GB"`, `"JP"`).  Pass `null` or omit it to use the global / default
  //  locale that was set during [initialize].  Pass `"global"` to explicitly
  //  request the worldwide feed (`GL = "US"` is used as the neutral default
  //  when YT Music has no per-country feed).

  //  Each [HomeSection] has:
  //  - [HomeSection.title]       — localised display title (e.g. "Top picks")
  //  - [HomeSection.stableTitle] — locale-independent slug for reliable
  //    programmatic matching (e.g. `"quick_picks"`, `"top_picks"`, `"trending"`, `"top_albums"`)
  //  - [HomeSection.contents]    — list of [AlbumDetailed], [PlaylistDetailed],
  //    or [SongDetailed] items
  Future<List<SongDetailed>> getQuickPicks({String? country}) async {
    final sections = await getHome(country: country);

    // 1. YouTube Music authentic "Quick picks" shelf
    for (final s in sections) {
      final isMatch = s.stableTitle == 'quick_picks' ||
          s.title.toLowerCase().contains('quick pick') ||
          s.title.toLowerCase().contains('start radio');
      if (isMatch) {
        final songs = s.contents.whereType<SongDetailed>().toList();
        if (songs.length >= 4) return songs;
      }
    }

    // 2. Large authentic song carousel (Quick picks typically has 16-20 songs)
    for (final s in sections) {
      final songs = s.contents.whereType<SongDetailed>().toList();
      if (songs.length >= 8) return songs;
    }

    // 3. Any quick_picks match with songs
    for (final s in sections) {
      final isMatch = s.stableTitle == 'quick_picks' ||
          s.title.toLowerCase().contains('quick pick') ||
          s.title.toLowerCase().contains('start radio');
      if (isMatch) {
        final songs = s.contents.whereType<SongDetailed>().toList();
        if (songs.isNotEmpty) return songs;
      }
    }

    // 4. top_picks / recommended
    for (final s in sections) {
      final isMatch = s.stableTitle == 'top_picks' ||
          s.stableTitle == 'recommended' ||
          s.title.toLowerCase().contains('top pick');
      if (isMatch) {
        final songs = s.contents.whereType<SongDetailed>().toList();
        if (songs.isNotEmpty) return songs;
      }
    }

    // 5. Any shelf with songs
    for (final s in sections) {
      final songs = s.contents.whereType<SongDetailed>().toList();
      if (songs.isNotEmpty) return songs;
    }

    return const [];
  }

  Future<List<HomeSection>> getHome({String? country}) async {
    final String? previousGl = config['GL'];
    final String? previousHl = config['HL'];

    config['HL'] = 'en';
    if (country != null) {
      final resolved =
          country.toLowerCase() == 'global' ? 'US' : country.toUpperCase();
      config['GL'] = resolved;
    }

    try {
      final sections = <dynamic>[];

      if (_isAuthenticated) {
        // Authenticated Session:
        // Fetch Explore in parallel with feMusicHome + continuations.
        final exploreFuture = constructRequest("browse",
                body: {"browseId": feMusicExplore})
            .then<dynamic>((value) => value)
            .catchError((_) => null);

        // feMusicHome contains the user's authentic personalized sections:
        // Listen again, Quick picks, Mixed for you, Similar to <Artist>, Forgotten favorites, etc.
        final homeResponse =
            await constructRequest("browse", body: {"browseId": feMusicHome});

        if (homeResponse != null) {
          final extracted =
              traverseList(homeResponse, ["sectionListRenderer", "contents"]);
          sections.addAll(extracted);
          if (extracted.isEmpty) {
            final direct = traverse(homeResponse,
                ["tabRenderer", "sectionListRenderer", "contents"]);
            if (direct is List) {
              sections.addAll(direct);
            }
          }
        }

        // Follow continuation pages of feMusicHome to load personalized shelves
        dynamic continuation =
            _extractSectionListContinuationToken(homeResponse);
        final seen = <String>{};
        var pageCount = 0;

        while (continuation != null &&
            continuation.toString().isNotEmpty &&
            continuation.toString() != 'null' &&
            pageCount < 3) {
          if (!seen.add(continuation.toString())) break;
          pageCount++;
          try {
            final contData = await constructRequest(
              "browse",
              query: {
                "continuation": continuation.toString(),
                "ctoken": continuation.toString(),
                "type": "next",
              },
              body: {"continuation": continuation.toString()},
            );

            List<dynamic> newContents = [];
            final contContents = contData?['continuationContents'];
            if (contContents is Map) {
              final slc = contContents['sectionListContinuation'];
              if (slc is Map) {
                final c = slc['contents'];
                if (c is List) newContents = c;
              }
            }

            if (newContents.isEmpty) {
              final contents = contData?['contents'];
              if (contents is Map &&
                  contents.containsKey('sectionListContinuation')) {
                final c = contents['sectionListContinuation']?['contents'];
                if (c is List) newContents = c;
              }
            }

            if (newContents.isEmpty) {
              newContents = traverseList(
                  contData, ["sectionListContinuation", "contents"]);
            }
            if (newContents.isEmpty) {
              newContents =
                  traverseList(contData, ["sectionListRenderer", "contents"]);
            }

            for (final item in newContents) {
              if (item is Map &&
                  !item.containsKey('continuationItemRenderer')) {
                sections.add(item);
              }
            }

            continuation = _extractSectionListContinuationToken(contData);
          } catch (_) {
            break;
          }
        }

        // Append Explore (New releases / Trending) fetched in parallel
        final exploreResp = await exploreFuture;
        if (exploreResp != null) {
          sections.addAll(
              traverseList(exploreResp, ["sectionListRenderer", "contents"]));
        }
      } else {
        // Unauthenticated Guest Session:
        // Aggregate across feMusicHome, Explore, Charts, Global Charts, Pop, and Feel Good
        final responses = await Future.wait([
          constructRequest("browse", body: {"browseId": feMusicHome}),
          constructRequest("browse", body: {"browseId": feMusicExplore})
              .catchError((_) => null),
          constructRequest("browse", body: {"browseId": feMusicCharts})
              .catchError((_) => null),
          // Global Charts
          constructRequest("browse", body: {
            "browseId": feMusicCharts,
            "formData": {
              "selectedValues": [
                "EidleHBsb3JlX2NoYXJ0c19jb3VudHJ5X21lbnVfMzE2NzY2NTY3WlogkQEoAQ%3D%3D"
              ]
            }
          }).catchError((_) => null),
          // Pop / Today's biggest pop hits
          constructRequest("browse", body: {
            "browseId": "FEmusic_moods_and_genres_category",
            "params": "ggMPOg1uX1lLQkxHbHhWQUUy",
          }).catchError((_) => null),
          // Feel Good / Feeling happy
          constructRequest("browse", body: {
            "browseId": "FEmusic_moods_and_genres_category",
            "params": "ggMPOg1uXzZQbDB5eThLRTQ3",
          }).catchError((_) => null),
        ]);

        for (final resp in responses.sublist(0, 3)) {
          if (resp != null) {
            sections.addAll(
                traverseList(resp, ["sectionListRenderer", "contents"]));
          }
        }

        // Helper to extract shelf title from a musicCarouselShelfBasicHeaderRenderer map
        String shelfTitle(Map bhr) {
          final runs = bhr['title']?['runs'];
          if (runs is List && runs.isNotEmpty && runs[0] is Map) {
            return (runs[0] as Map)['text']?.toString() ?? '';
          }
          return '';
        }

        // Feed 3: Global Charts
        if (responses[3] != null) {
          final globalShelves =
              traverseList(responses[3], ["sectionListRenderer", "contents"]);
          for (final s in globalShelves) {
            if (s is Map && s.containsKey('musicCarouselShelfRenderer')) {
              final shelf = s['musicCarouselShelfRenderer'];
              if (shelf is Map) {
                final header = shelf['header'];
                if (header is Map) {
                  final bhr = header['musicCarouselShelfBasicHeaderRenderer'];
                  if (bhr is Map) {
                    final title = shelfTitle(bhr);
                    if (title.toLowerCase().contains('video chart') ||
                        title.toLowerCase().contains('chart')) {
                      bhr['title'] = {
                        'runs': [
                          {'text': 'Top Global Hits'}
                        ]
                      };
                      sections.add(s);
                    }
                  }
                }
              }
            }
          }
        }

        // Feed 4: Pop
        if (responses[4] != null) {
          final popShelves =
              traverseList(responses[4], ["sectionListRenderer", "contents"]);
          for (final s in popShelves) {
            if (s is Map && s.containsKey('musicCarouselShelfRenderer')) {
              final shelf = s['musicCarouselShelfRenderer'];
              if (shelf is Map) {
                final header = shelf['header'];
                if (header is Map) {
                  final bhr = header['musicCarouselShelfBasicHeaderRenderer'];
                  if (bhr is Map) {
                    final title = shelfTitle(bhr);
                    if (title.toLowerCase().contains('featured')) {
                      bhr['title'] = {
                        'runs': [
                          {'text': "Today's Pop Hits"}
                        ]
                      };
                      sections.add(s);
                      break;
                    }
                  }
                }
              }
            }
          }
        }

        // Feed 5: Feel Good
        if (responses[5] != null) {
          final fgShelves =
              traverseList(responses[5], ["sectionListRenderer", "contents"]);
          for (final s in fgShelves) {
            if (s is Map && s.containsKey('musicCarouselShelfRenderer')) {
              final shelf = s['musicCarouselShelfRenderer'];
              if (shelf is Map) {
                final header = shelf['header'];
                if (header is Map) {
                  final bhr = header['musicCarouselShelfBasicHeaderRenderer'];
                  if (bhr is Map) {
                    final title = shelfTitle(bhr);
                    if (title.toLowerCase().contains('feeling happy') ||
                        title.toLowerCase().contains('feel-good')) {
                      sections.add(s);
                      break;
                    }
                  }
                }
              }
            }
          }
        }

        // Continuation for guest feed
        dynamic continuation =
            _extractSectionListContinuationToken(responses[0]);
        final seen = <String>{};
        var pageCount = 0;

        while (continuation != null &&
            continuation.toString().isNotEmpty &&
            continuation.toString() != 'null' &&
            pageCount < 3) {
          if (!seen.add(continuation.toString())) break;
          pageCount++;
          try {
            final contData = await constructRequest(
              "browse",
              query: {
                "continuation": continuation.toString(),
                "ctoken": continuation.toString(),
                "type": "next",
              },
              body: {"continuation": continuation.toString()},
            );

            List<dynamic> newContents = [];
            final contContents = contData?['continuationContents'];
            if (contContents is Map) {
              final slc = contContents['sectionListContinuation'];
              if (slc is Map) {
                final c = slc['contents'];
                if (c is List) newContents = c;
              }
            }

            if (newContents.isEmpty) {
              final contents = contData?['contents'];
              if (contents is Map &&
                  contents.containsKey('sectionListContinuation')) {
                final c = contents['sectionListContinuation']?['contents'];
                if (c is List) newContents = c;
              }
            }

            if (newContents.isEmpty) {
              newContents = traverseList(
                  contData, ["sectionListContinuation", "contents"]);
            }
            if (newContents.isEmpty) {
              newContents =
                  traverseList(contData, ["sectionListRenderer", "contents"]);
            }

            for (final item in newContents) {
              if (item is Map &&
                  !item.containsKey('continuationItemRenderer')) {
                sections.add(item);
              }
            }

            continuation = _extractSectionListContinuationToken(contData);
          } catch (_) {
            break;
          }
        }
      }

      // 4. Parse sections using the accurate parser
      final seenTitles = <String>{};
      final result = <HomeSection>[];

      for (final item in sections) {
        try {
          final section = Parser.parseHomeSection(item);
          if (section == null) continue;
          if (section.contents.isEmpty) continue;
          final cleanTitle = section.title.toLowerCase().trim().isNotEmpty
              ? section.title.toLowerCase().trim()
              : section.stableTitle;
          if (cleanTitle.isEmpty) continue;

          final existingIdx = result.indexWhere((e) {
            final eTitle = e.title.toLowerCase().trim().isNotEmpty
                ? e.title.toLowerCase().trim()
                : e.stableTitle;
            final isSingleInstanceShelf =
                section.stableTitle == 'quick_picks' ||
                    section.stableTitle == 'listen_again' ||
                    section.stableTitle == 'trending' ||
                    section.stableTitle == 'new_releases';
            return eTitle == cleanTitle ||
                (isSingleInstanceShelf &&
                    e.stableTitle.isNotEmpty &&
                    e.stableTitle == section.stableTitle);
          });

          if (existingIdx == -1) {
            seenTitles.add(cleanTitle);
            result.add(section);
          } else if (section.contents.length >
              result[existingIdx].contents.length) {
            // Replace with fuller section if continuation returned more items
            result[existingIdx] = section;
          }
        } catch (_) {
          continue;
        }
      }

      print(
          '[YTMusic Home] 🏠 Returned ${result.length} shelves (auth: $_isAuthenticated): ${result.map((s) => s.title).take(8).toList()}');
      await _hydrateHomeSectionDurations(result);
      return result;
    } finally {
      if (country != null) {
        if (previousGl != null) {
          config['GL'] = previousGl;
        } else {
          config.remove('GL');
        }
      }
      if (previousHl != null) {
        config['HL'] = previousHl;
      } else {
        config.remove('HL');
      }
    }
  }
}
