import 'dart:convert';
import 'dart:math';
import 'dart:typed_data';

import 'package:crypto/crypto.dart';

final _random = Random.secure();

Uint8List _randomBytes(int length) =>
    Uint8List.fromList(List.generate(length, (_) => _random.nextInt(256)));

/// Token di sessione casuale (256 bit, codifica base64url).
String generateToken() => base64Url.encode(_randomBytes(32)).replaceAll('=', '');

const _iterations = 100000;
const _keyLength = 32;

/// PBKDF2-HMAC-SHA256: la password non viene mai salvata in chiaro.
Uint8List _pbkdf2(List<int> password, List<int> salt, int iterations, int keyLength) {
  final hmac = Hmac(sha256, password);
  final out = BytesBuilder();
  var block = 1;
  while (out.length < keyLength) {
    final blockIndex = [block >> 24 & 0xff, block >> 16 & 0xff, block >> 8 & 0xff, block & 0xff];
    var u = hmac.convert([...salt, ...blockIndex]).bytes;
    final t = List<int>.of(u);
    for (var i = 1; i < iterations; i++) {
      u = hmac.convert(u).bytes;
      for (var j = 0; j < t.length; j++) {
        t[j] ^= u[j];
      }
    }
    out.add(t);
    block++;
  }
  return Uint8List.fromList(out.toBytes().sublist(0, keyLength));
}

/// Restituisce una stringa `pbkdf2$iterazioni$salt$hash` da salvare nel DB.
String hashPassword(String password) {
  final salt = _randomBytes(16);
  final hash = _pbkdf2(utf8.encode(password), salt, _iterations, _keyLength);
  return 'pbkdf2\$$_iterations\$${base64.encode(salt)}\$${base64.encode(hash)}';
}

bool verifyPassword(String password, String stored) {
  final parts = stored.split(r'$');
  if (parts.length != 4 || parts[0] != 'pbkdf2') return false;
  final iterations = int.parse(parts[1]);
  final salt = base64.decode(parts[2]);
  final expected = base64.decode(parts[3]);
  final actual = _pbkdf2(utf8.encode(password), salt, iterations, expected.length);
  // Confronto a tempo costante.
  var diff = 0;
  for (var i = 0; i < expected.length; i++) {
    diff |= expected[i] ^ actual[i];
  }
  return diff == 0;
}
