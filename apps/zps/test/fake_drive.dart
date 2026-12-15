import 'dart:async';
import 'dart:convert';

import 'package:flutter_test/flutter_test.dart';
import 'package:http/http.dart' as http;
import 'package:http/testing.dart';

const _json = {'content-type': 'application/json; charset=UTF-8'};
// as real Drive sends content of a file
const _fileContent = {'content-type': 'application/json'};

// files in the app folder of Google Drive, answers requests the same way as Drive API v3
class FakeDrive {
  final files = <String, ({Map<String, dynamic> appProperties, String content})>{};
  final requests = <String>[];
  var validToken = 'token';
  var isFailing = false;
  // listings answer once it completes, with files as they were when they were requested
  Completer<void>? listingGate;
  var listingCount = 0;
  var _nextId = 0;

  late final client = MockClient(_handle);

  Map<String, dynamic> content(String syncId) =>
      jsonDecode(files.values.firstWhere((file) => file.appProperties['syncId'] == syncId).content);

  Future<http.Response> _handle(http.Request request) async {
    final path = request.url.path;

    requests.add('${request.method} $path${request.url.queryParameters['alt'] == 'media' ? ' media' : ''}');

    if (request.headers['Authorization'] != 'Bearer $validToken') return http.Response('', 401);
    if (isFailing) return http.Response('', 503);

    if (request.method == 'GET' && path == '/drive/v3/files') {
      expect(request.url.queryParameters['spaces'], 'appDataFolder');

      // two files per page, so paging is used
      final ids = files.keys.toList();
      final start = int.parse(request.url.queryParameters['pageToken'] ?? '0');
      final end = start + 2;

      final body = utf8.encode(
        jsonEncode({
          'files': [
            for (final id in ids.skip(start).take(2)) {'id': id, 'appProperties': files[id]!.appProperties},
          ],
          if (end < ids.length) 'nextPageToken': '$end',
        }),
      );

      listingCount++;
      await listingGate?.future;

      return http.Response.bytes(body, 200, headers: _json);
    }

    final id = path.split('/').last;

    switch (request.method) {
      case 'GET':
        return http.Response.bytes(utf8.encode(files[id]!.content), 200, headers: _fileContent);
      case 'DELETE':
        files.remove(id);
        return http.Response('', 204);
      case 'POST' || 'PATCH':
        expect(request.headers['Content-Type'], startsWith('multipart/related; boundary='));

        final boundary = request.headers['Content-Type']!.split('boundary=').last;
        final parts = [
          for (final part in request.body.split('--$boundary'))
            if (part.contains('\r\n\r\n')) part.substring(part.indexOf('\r\n\r\n') + 4).trim(),
        ];
        final metadata = jsonDecode(parts[0]) as Map<String, dynamic>;
        final fileId = request.method == 'POST' ? 'file${_nextId++}' : id;

        if (request.method == 'POST') expect(metadata['parents'], ['appDataFolder']);

        files[fileId] = (appProperties: metadata['appProperties'], content: parts[1]);

        return http.Response.bytes(utf8.encode(jsonEncode({'id': fileId})), 200, headers: _json);
    }

    return http.Response('', 404);
  }
}
