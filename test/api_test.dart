import 'dart:convert';
import 'dart:io';

import 'package:bacheca_lavoro_backend/api.dart';
import 'package:bacheca_lavoro_backend/database.dart';
import 'package:http/http.dart' as http;
import 'package:path/path.dart' as p;
import 'package:shelf/shelf_io.dart' as io;
import 'package:test/test.dart';

/// Test di integrazione che percorre gli scenari S1, S2 e S3 tramite le API.
void main() {
  late HttpServer server;
  late Directory tmp;
  late AppDatabase db;
  late String base;

  setUpAll(() async {
    tmp = await Directory.systemTemp.createTemp('bacheca_test');
    final uploads = Directory(p.join(tmp.path, 'uploads'))..createSync();
    db = AppDatabase.open(p.join(tmp.path, 'test.db'));
    server = await io.serve(Api(db, uploads.path).handler, 'localhost', 0);
    base = 'http://localhost:${server.port}';
  });

  tearDownAll(() async {
    await server.close(force: true);
    db.close();
    await tmp.delete(recursive: true);
  });

  Map<String, String> jsonHeaders([String? token]) => {
        'content-type': 'application/json',
        if (token != null) 'authorization': 'Bearer $token',
      };

  test('scenari S1 → S2 → S3', () async {
    // S1 – registrazione, login, pubblicazione
    var res = await http.post(Uri.parse('$base/api/auth/register'),
        headers: jsonHeaders(),
        body: jsonEncode({'name': 'Acme Srl', 'email': 'hr@acme.it', 'password': 'segreta1'}));
    expect(res.statusCode, 201);

    res = await http.post(Uri.parse('$base/api/auth/register'),
        headers: jsonHeaders(),
        body: jsonEncode({'name': 'Acme', 'email': 'HR@acme.it', 'password': 'segreta1'}));
    expect(res.statusCode, 409, reason: 'email duplicata');

    res = await http.post(Uri.parse('$base/api/auth/login'),
        headers: jsonHeaders(), body: jsonEncode({'email': 'hr@acme.it', 'password': 'sbagliata'}));
    expect(res.statusCode, 401);

    res = await http.post(Uri.parse('$base/api/auth/login'),
        headers: jsonHeaders(), body: jsonEncode({'email': 'hr@acme.it', 'password': 'segreta1'}));
    expect(res.statusCode, 200);
    final token = jsonDecode(res.body)['token'] as String;

    res = await http.post(Uri.parse('$base/api/jobs'),
        headers: jsonHeaders(), body: jsonEncode({'title': 'X', 'description': 'Y'}));
    expect(res.statusCode, 401, reason: 'serve il login per pubblicare');

    res = await http.post(Uri.parse('$base/api/jobs'),
        headers: jsonHeaders(token),
        body: jsonEncode({
          'title': 'Sviluppatore Flutter',
          'description': 'Cerchiamo uno sviluppatore mobile.',
          'location': 'Salerno',
        }));
    expect(res.statusCode, 201);
    final jobId = jsonDecode(res.body)['job']['id'] as int;

    // S2 – bacheca pubblica e candidatura
    res = await http.get(Uri.parse('$base/api/jobs'));
    expect((jsonDecode(res.body)['jobs'] as List).single['title'], 'Sviluppatore Flutter');

    res = await http.get(Uri.parse('$base/api/jobs/$jobId'));
    expect(jsonDecode(res.body)['job']['companyName'], 'Acme Srl');

    final pdfBytes = utf8.encode('%PDF-1.4\n% finto curriculum\n%%EOF');
    final apply = http.MultipartRequest('POST', Uri.parse('$base/api/jobs/$jobId/applications'))
      ..fields.addAll({'firstName': 'Mario', 'lastName': 'Rossi', 'email': 'mario@rossi.it'})
      ..files.add(http.MultipartFile.fromBytes('cv', pdfBytes, filename: 'cv mario.pdf'));
    res = await http.Response.fromStream(await apply.send());
    expect(res.statusCode, 201, reason: res.body);
    final appId = jsonDecode(res.body)['application']['id'] as int;

    final noCv = http.MultipartRequest('POST', Uri.parse('$base/api/jobs/$jobId/applications'))
      ..fields.addAll({'firstName': 'A', 'lastName': 'B', 'email': 'a@b.it'});
    res = await http.Response.fromStream(await noCv.send());
    expect(res.statusCode, 400, reason: 'il CV è obbligatorio');

    // S3 – consultazione candidature e logout
    res = await http.get(Uri.parse('$base/api/my/jobs'), headers: jsonHeaders(token));
    expect((jsonDecode(res.body)['jobs'] as List).single['applicationsCount'], 1);

    res = await http.get(Uri.parse('$base/api/my/jobs/$jobId/applications'), headers: jsonHeaders(token));
    expect((jsonDecode(res.body)['applications'] as List).single['lastName'], 'Rossi');

    res = await http.get(Uri.parse('$base/api/my/applications/$appId'), headers: jsonHeaders(token));
    expect(jsonDecode(res.body)['application']['cvFilename'], 'cv mario.pdf');

    res = await http.get(Uri.parse('$base/api/my/applications/$appId/cv'), headers: jsonHeaders(token));
    expect(res.statusCode, 200);
    expect(res.headers['content-type'], 'application/pdf');
    expect(res.bodyBytes, pdfBytes);

    // un'altra azienda non vede le candidature di Acme
    await http.post(Uri.parse('$base/api/auth/register'),
        headers: jsonHeaders(),
        body: jsonEncode({'name': 'Altra', 'email': 'altra@x.it', 'password': 'segreta2'}));
    res = await http.post(Uri.parse('$base/api/auth/login'),
        headers: jsonHeaders(), body: jsonEncode({'email': 'altra@x.it', 'password': 'segreta2'}));
    final otherToken = jsonDecode(res.body)['token'] as String;
    res = await http.get(Uri.parse('$base/api/my/applications/$appId/cv'), headers: jsonHeaders(otherToken));
    expect(res.statusCode, 404);

    res = await http.post(Uri.parse('$base/api/auth/logout'), headers: jsonHeaders(token));
    expect(res.statusCode, 204);
    res = await http.get(Uri.parse('$base/api/my/jobs'), headers: jsonHeaders(token));
    expect(res.statusCode, 401, reason: 'dopo il logout il token non vale più');
  });
}
