import 'dart:io';

import 'package:bacheca_lavoro_backend/api.dart';
import 'package:bacheca_lavoro_backend/database.dart';
import 'package:path/path.dart' as p;
import 'package:shelf/shelf_io.dart' as io;

Future<void> main(List<String> args) async {
  final port = int.parse(Platform.environment['PORT'] ?? '8090');
  final dataDir = Platform.environment['DATA_DIR'] ?? 'data';
  final uploadsDir = p.join(dataDir, 'uploads');
  Directory(uploadsDir).createSync(recursive: true);

  final db = AppDatabase.open(p.join(dataDir, 'bacheca.db'));
  final api = Api(db, uploadsDir);

  // 0.0.0.0: il server è raggiungibile anche dallo smartphone sulla stessa rete Wi-Fi.
  final server = await io.serve(api.handler, InternetAddress.anyIPv4, port);
  server.autoCompress = true;

  stdout.writeln('Server in ascolto sulla porta ${server.port}');
  for (final iface in await NetworkInterface.list(type: InternetAddressType.IPv4)) {
    for (final addr in iface.addresses) {
      stdout.writeln('  -> http://${addr.address}:${server.port}  (${iface.name})');
    }
  }
  stdout.writeln('Dati salvati in: ${p.absolute(dataDir)}');

  ProcessSignal.sigint.watch().listen((_) async {
    await server.close(force: true);
    db.close();
    exit(0);
  });
}
