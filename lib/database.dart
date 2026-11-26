import 'dart:io';

import 'package:path/path.dart' as p;
import 'package:sqlite3/sqlite3.dart';

/// Accesso al database SQLite: crea lo schema e offre le query usate dalle API.
class AppDatabase {
  AppDatabase._(this._db);

  final Database _db;

  /// Apre (o crea) il database nel file [path].
  factory AppDatabase.open(String path) {
    Directory(p.dirname(path)).createSync(recursive: true);
    final db = sqlite3.open(path);
    db.execute('PRAGMA foreign_keys = ON;');
    db.execute('''
      CREATE TABLE IF NOT EXISTS companies (
        id            INTEGER PRIMARY KEY AUTOINCREMENT,
        name          TEXT NOT NULL,
        email         TEXT NOT NULL UNIQUE COLLATE NOCASE,
        password_hash TEXT NOT NULL,
        created_at    TEXT NOT NULL
      );
      CREATE TABLE IF NOT EXISTS sessions (
        token       TEXT PRIMARY KEY,
        company_id  INTEGER NOT NULL REFERENCES companies(id) ON DELETE CASCADE,
        created_at  TEXT NOT NULL
      );
      CREATE TABLE IF NOT EXISTS jobs (
        id            INTEGER PRIMARY KEY AUTOINCREMENT,
        company_id    INTEGER NOT NULL REFERENCES companies(id) ON DELETE CASCADE,
        title         TEXT NOT NULL,
        description   TEXT NOT NULL,
        location      TEXT,
        contract_type TEXT,
        created_at    TEXT NOT NULL
      );
      CREATE TABLE IF NOT EXISTS applications (
        id           INTEGER PRIMARY KEY AUTOINCREMENT,
        job_id       INTEGER NOT NULL REFERENCES jobs(id) ON DELETE CASCADE,
        first_name   TEXT NOT NULL,
        last_name    TEXT NOT NULL,
        email        TEXT NOT NULL,
        phone        TEXT,
        message      TEXT,
        cv_filename  TEXT NOT NULL,
        cv_path      TEXT NOT NULL,
        cv_mime      TEXT NOT NULL,
        created_at   TEXT NOT NULL
      );
    ''');
    return AppDatabase._(db);
  }

  static String _now() => DateTime.now().toUtc().toIso8601String();

  // ---------------------------------------------------------------- aziende

  Map<String, Object?>? findCompanyByEmail(String email) {
    final rows = _db.select('SELECT * FROM companies WHERE email = ?', [email]);
    return rows.isEmpty ? null : Map.of(rows.first);
  }

  Map<String, Object?> createCompany({
    required String name,
    required String email,
    required String passwordHash,
  }) {
    _db.execute(
      'INSERT INTO companies (name, email, password_hash, created_at) VALUES (?, ?, ?, ?)',
      [name, email, passwordHash, _now()],
    );
    return companyById(_db.lastInsertRowId)!;
  }

  Map<String, Object?>? companyById(int id) {
    final rows = _db.select(
      'SELECT id, name, email, created_at FROM companies WHERE id = ?',
      [id],
    );
    return rows.isEmpty ? null : Map.of(rows.first);
  }

  // ---------------------------------------------------------------- sessioni

  void createSession(String token, int companyId) {
    _db.execute(
      'INSERT INTO sessions (token, company_id, created_at) VALUES (?, ?, ?)',
      [token, companyId, _now()],
    );
  }

  int? companyIdForToken(String token) {
    final rows = _db.select(
      'SELECT company_id FROM sessions WHERE token = ?',
      [token],
    );
    return rows.isEmpty ? null : rows.first['company_id'] as int;
  }

  void deleteSession(String token) {
    _db.execute('DELETE FROM sessions WHERE token = ?', [token]);
  }

  // ---------------------------------------------------------------- annunci

  static const _jobSelect = '''
    SELECT j.id, j.company_id, c.name AS company_name, j.title, j.description,
           j.location, j.contract_type, j.created_at,
           (SELECT COUNT(*) FROM applications a WHERE a.job_id = j.id) AS applications_count
    FROM jobs j JOIN companies c ON c.id = j.company_id
  ''';

  List<Map<String, Object?>> listJobs({int? companyId}) {
    final rows = companyId == null
        ? _db.select('$_jobSelect ORDER BY j.created_at DESC, j.id DESC')
        : _db.select(
            '$_jobSelect WHERE j.company_id = ? ORDER BY j.created_at DESC, j.id DESC',
            [companyId],
          );
    return rows.map(Map.of).toList();
  }

  Map<String, Object?>? jobById(int id) {
    final rows = _db.select('$_jobSelect WHERE j.id = ?', [id]);
    return rows.isEmpty ? null : Map.of(rows.first);
  }

  Map<String, Object?> createJob({
    required int companyId,
    required String title,
    required String description,
    String? location,
    String? contractType,
  }) {
    _db.execute(
      'INSERT INTO jobs (company_id, title, description, location, contract_type, created_at) '
      'VALUES (?, ?, ?, ?, ?, ?)',
      [companyId, title, description, location, contractType, _now()],
    );
    return jobById(_db.lastInsertRowId)!;
  }

  // ---------------------------------------------------------------- candidature

  static const _applicationSelect = '''
    SELECT a.id, a.job_id, j.title AS job_title, j.company_id, a.first_name, a.last_name,
           a.email, a.phone, a.message, a.cv_filename, a.cv_path, a.cv_mime, a.created_at
    FROM applications a JOIN jobs j ON j.id = a.job_id
  ''';

  Map<String, Object?> createApplication({
    required int jobId,
    required String firstName,
    required String lastName,
    required String email,
    String? phone,
    String? message,
    required String cvFilename,
    required String cvPath,
    required String cvMime,
  }) {
    _db.execute(
      'INSERT INTO applications (job_id, first_name, last_name, email, phone, message, '
      'cv_filename, cv_path, cv_mime, created_at) VALUES (?, ?, ?, ?, ?, ?, ?, ?, ?, ?)',
      [jobId, firstName, lastName, email, phone, message, cvFilename, cvPath, cvMime, _now()],
    );
    return applicationById(_db.lastInsertRowId)!;
  }

  List<Map<String, Object?>> applicationsForJob(int jobId) {
    return _db
        .select('$_applicationSelect WHERE a.job_id = ? ORDER BY a.created_at DESC, a.id DESC', [jobId])
        .map(Map.of)
        .toList();
  }

  Map<String, Object?>? applicationById(int id) {
    final rows = _db.select('$_applicationSelect WHERE a.id = ?', [id]);
    return rows.isEmpty ? null : Map.of(rows.first);
  }

  void close() => _db.close();
}
