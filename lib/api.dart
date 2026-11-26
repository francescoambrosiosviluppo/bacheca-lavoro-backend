import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:http_parser/http_parser.dart';
import 'package:mime/mime.dart';
import 'package:path/path.dart' as p;
import 'package:shelf/shelf.dart';
import 'package:shelf_router/shelf_router.dart';

import 'database.dart';
import 'security.dart';

const maxCvBytes = 10 * 1024 * 1024; // 10 MB
const allowedCvExtensions = {'.pdf', '.doc', '.docx'};

final _emailRegex = RegExp(r'^[^@\s]+@[^@\s]+\.[^@\s]+$');

/// Definisce tutte le rotte REST dell'applicazione.
class Api {
  Api(this.db, this.uploadsDir);

  final AppDatabase db;
  final String uploadsDir;

  Handler get handler {
    final router = Router()
      ..get('/api/health', (Request _) => _json({'status': 'ok'}))
      // R1, R2, R3 – autenticazione azienda
      ..post('/api/auth/register', _register)
      ..post('/api/auth/login', _login)
      ..post('/api/auth/logout', _logout)
      ..get('/api/auth/me', _me)
      // R5 – bacheca pubblica
      ..get('/api/jobs', _listJobs)
      ..get('/api/jobs/<id|[0-9]+>', _getJob)
      // R4 – pubblicazione annuncio
      ..post('/api/jobs', _createJob)
      // R6 – candidatura (multipart con il CV)
      ..post('/api/jobs/<id|[0-9]+>/applications', _apply)
      // R7 – area riservata: annunci e candidature dell'azienda
      ..get('/api/my/jobs', _myJobs)
      ..get('/api/my/jobs/<id|[0-9]+>/applications', _jobApplications)
      ..get('/api/my/applications/<id|[0-9]+>', _getApplication)
      ..get('/api/my/applications/<id|[0-9]+>/cv', _downloadCv);

    return const Pipeline()
        .addMiddleware(logRequests())
        .addMiddleware(_cors())
        .addMiddleware(_errorHandler())
        .addHandler(router.call);
  }

  // ================================================================ auth

  Future<Response> _register(Request req) async {
    final body = await _readJson(req);
    final name = _str(body['name']);
    final email = _str(body['email'])?.toLowerCase();
    final password = body['password'] is String ? body['password'] as String : null;

    if (name == null || email == null || password == null) {
      return _error(400, 'Nome azienda, email e password sono obbligatori.');
    }
    if (!_emailRegex.hasMatch(email)) return _error(400, 'Email non valida.');
    if (password.length < 6) {
      return _error(400, 'La password deve avere almeno 6 caratteri.');
    }
    if (db.findCompanyByEmail(email) != null) {
      return _error(409, 'Esiste già un account con questa email.');
    }

    final company = db.createCompany(
      name: name,
      email: email,
      passwordHash: hashPassword(password),
    );
    return _json({'company': _companyJson(company)}, status: 201);
  }

  Future<Response> _login(Request req) async {
    final body = await _readJson(req);
    final email = _str(body['email'])?.toLowerCase();
    final password = body['password'] is String ? body['password'] as String : null;
    if (email == null || password == null) {
      return _error(400, 'Email e password sono obbligatorie.');
    }

    final row = db.findCompanyByEmail(email);
    if (row == null || !verifyPassword(password, row['password_hash'] as String)) {
      return _error(401, 'Credenziali non valide.');
    }

    final token = generateToken();
    db.createSession(token, row['id'] as int);
    return _json({'token': token, 'company': _companyJson(row)});
  }

  Response _logout(Request req) {
    final token = _bearer(req);
    if (token != null) db.deleteSession(token);
    return Response(204);
  }

  Response _me(Request req) {
    final companyId = _auth(req);
    if (companyId == null) return _unauthorized();
    return _json({'company': _companyJson(db.companyById(companyId)!)});
  }

  // ================================================================ annunci

  Response _listJobs(Request req) =>
      _json({'jobs': db.listJobs().map(_jobJson).toList()});

  Response _getJob(Request req, String id) {
    final job = db.jobById(int.parse(id));
    if (job == null) return _error(404, 'Annuncio non trovato.');
    return _json({'job': _jobJson(job)});
  }

  Future<Response> _createJob(Request req) async {
    final companyId = _auth(req);
    if (companyId == null) return _unauthorized();

    final body = await _readJson(req);
    final title = _str(body['title']);
    final description = _str(body['description']);
    if (title == null || description == null) {
      return _error(400, 'Titolo e descrizione sono obbligatori.');
    }

    final job = db.createJob(
      companyId: companyId,
      title: title,
      description: description,
      location: _str(body['location']),
      contractType: _str(body['contractType']),
    );
    return _json({'job': _jobJson(job)}, status: 201);
  }

  Response _myJobs(Request req) {
    final companyId = _auth(req);
    if (companyId == null) return _unauthorized();
    return _json({'jobs': db.listJobs(companyId: companyId).map(_jobJson).toList()});
  }

  // ================================================================ candidature

  Future<Response> _apply(Request req, String id) async {
    final job = db.jobById(int.parse(id));
    if (job == null) return _error(404, 'Annuncio non trovato.');

    final contentType = req.headers['content-type'];
    final mediaType = contentType == null ? null : MediaType.parse(contentType);
    final boundary = mediaType?.parameters['boundary'];
    if (mediaType?.mimeType != 'multipart/form-data' || boundary == null) {
      return _error(400, 'La richiesta deve essere multipart/form-data.');
    }

    final fields = <String, String>{};
    String? cvOriginalName;
    String? cvStoredPath;
    String? cvMime;

    try {
      final parts = MimeMultipartTransformer(boundary).bind(req.read());
      await for (final part in parts) {
        final disposition = HeaderValue.parse(
          part.headers['content-disposition'] ?? '',
          preserveBackslash: true,
        );
        final name = disposition.parameters['name'];
        final filename = disposition.parameters['filename'];
        if (name == null) continue;

        if (filename == null) {
          fields[name] = await utf8.decodeStream(part);
          continue;
        }
        if (name != 'cv' || cvStoredPath != null) {
          await part.drain<void>();
          continue;
        }

        final ext = p.extension(filename).toLowerCase();
        if (!allowedCvExtensions.contains(ext)) {
          await part.drain<void>();
          return _error(400, 'Formato del curriculum non supportato (usa PDF, DOC o DOCX).');
        }

        final storedName = '${DateTime.now().millisecondsSinceEpoch}_${generateToken().substring(0, 8)}$ext';
        final path = p.join(uploadsDir, storedName);
        final sink = File(path).openWrite();
        var size = 0;
        var tooBig = false;
        await for (final chunk in part) {
          size += chunk.length;
          if (size > maxCvBytes) {
            tooBig = true;
            break;
          }
          sink.add(chunk);
        }
        await sink.close();
        if (tooBig) {
          await File(path).delete();
          return _error(413, 'Il curriculum supera la dimensione massima di 10 MB.');
        }
        if (size == 0) {
          await File(path).delete();
          return _error(400, 'Il file del curriculum è vuoto.');
        }

        cvOriginalName = p.basename(filename);
        cvStoredPath = storedName;
        cvMime = lookupMimeType(filename) ?? 'application/octet-stream';
      }
    } on MimeMultipartException {
      return _error(400, 'Richiesta multipart non valida.');
    }

    Future<Response> fail(String message) async {
      if (cvStoredPath != null) await File(p.join(uploadsDir, cvStoredPath)).delete();
      return _error(400, message);
    }

    final firstName = _str(fields['firstName']);
    final lastName = _str(fields['lastName']);
    final email = _str(fields['email']);
    if (firstName == null || lastName == null || email == null) {
      return fail('Nome, cognome ed email sono obbligatori.');
    }
    if (!_emailRegex.hasMatch(email)) return fail('Email non valida.');
    if (cvStoredPath == null) return fail('Il curriculum è obbligatorio.');

    final application = db.createApplication(
      jobId: job['id'] as int,
      firstName: firstName,
      lastName: lastName,
      email: email,
      phone: _str(fields['phone']),
      message: _str(fields['message']),
      cvFilename: cvOriginalName!,
      cvPath: cvStoredPath,
      cvMime: cvMime!,
    );
    return _json({'application': _applicationJson(application)}, status: 201);
  }

  Response _jobApplications(Request req, String id) {
    final companyId = _auth(req);
    if (companyId == null) return _unauthorized();
    final job = db.jobById(int.parse(id));
    if (job == null || job['company_id'] != companyId) {
      return _error(404, 'Annuncio non trovato.');
    }
    return _json({
      'job': _jobJson(job),
      'applications': db.applicationsForJob(job['id'] as int).map(_applicationJson).toList(),
    });
  }

  Response _getApplication(Request req, String id) {
    final companyId = _auth(req);
    if (companyId == null) return _unauthorized();
    final app = db.applicationById(int.parse(id));
    if (app == null || app['company_id'] != companyId) {
      return _error(404, 'Candidatura non trovata.');
    }
    return _json({'application': _applicationJson(app)});
  }

  Response _downloadCv(Request req, String id) {
    final companyId = _auth(req);
    if (companyId == null) return _unauthorized();
    final app = db.applicationById(int.parse(id));
    if (app == null || app['company_id'] != companyId) {
      return _error(404, 'Candidatura non trovata.');
    }
    final file = File(p.join(uploadsDir, app['cv_path'] as String));
    if (!file.existsSync()) return _error(404, 'File del curriculum non trovato.');

    final filename = (app['cv_filename'] as String).replaceAll('"', '');
    return Response.ok(
      file.openRead(),
      headers: {
        'content-type': app['cv_mime'] as String,
        'content-length': file.lengthSync().toString(),
        'content-disposition': 'inline; filename="$filename"',
      },
    );
  }

  // ================================================================ helper

  String? _bearer(Request req) {
    final header = req.headers['authorization'];
    if (header == null || !header.startsWith('Bearer ')) return null;
    return header.substring(7).trim();
  }

  /// Restituisce l'id dell'azienda autenticata, oppure null.
  int? _auth(Request req) {
    final token = _bearer(req);
    return token == null ? null : db.companyIdForToken(token);
  }

  static String? _str(Object? value) {
    if (value is! String) return null;
    final trimmed = value.trim();
    return trimmed.isEmpty ? null : trimmed;
  }

  static Future<Map<String, dynamic>> _readJson(Request req) async {
    final text = await req.readAsString();
    if (text.isEmpty) return {};
    final decoded = jsonDecode(text);
    if (decoded is! Map<String, dynamic>) throw const FormatException('JSON atteso');
    return decoded;
  }

  static Response _json(Object body, {int status = 200}) => Response(
        status,
        body: jsonEncode(body),
        headers: {'content-type': 'application/json; charset=utf-8'},
      );

  static Response _error(int status, String message) => _json({'error': message}, status: status);

  static Response _unauthorized() => _error(401, 'Autenticazione richiesta.');

  static Map<String, Object?> _companyJson(Map<String, Object?> c) => {
        'id': c['id'],
        'name': c['name'],
        'email': c['email'],
      };

  static Map<String, Object?> _jobJson(Map<String, Object?> j) => {
        'id': j['id'],
        'companyId': j['company_id'],
        'companyName': j['company_name'],
        'title': j['title'],
        'description': j['description'],
        'location': j['location'],
        'contractType': j['contract_type'],
        'createdAt': j['created_at'],
        'applicationsCount': j['applications_count'],
      };

  static Map<String, Object?> _applicationJson(Map<String, Object?> a) => {
        'id': a['id'],
        'jobId': a['job_id'],
        'jobTitle': a['job_title'],
        'firstName': a['first_name'],
        'lastName': a['last_name'],
        'email': a['email'],
        'phone': a['phone'],
        'message': a['message'],
        'cvFilename': a['cv_filename'],
        'createdAt': a['created_at'],
      };

  static Middleware _cors() {
    const headers = {
      'access-control-allow-origin': '*',
      'access-control-allow-methods': 'GET, POST, OPTIONS',
      'access-control-allow-headers': 'authorization, content-type',
    };
    return (inner) => (req) async {
          if (req.method == 'OPTIONS') return Response.ok(null, headers: headers);
          final res = await inner(req);
          return res.change(headers: headers);
        };
  }

  static Middleware _errorHandler() => (inner) => (req) async {
        try {
          return await inner(req);
        } on FormatException {
          return _error(400, 'Corpo della richiesta non valido.');
        } catch (e, st) {
          stderr.writeln('Errore: $e\n$st');
          return _error(500, 'Errore interno del server.');
        }
      };
}
