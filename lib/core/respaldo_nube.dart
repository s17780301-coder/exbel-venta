import 'dart:async';
import 'dart:convert';
import 'dart:io';
import 'dart:isolate';
import 'dart:typed_data';

import 'package:flutter/foundation.dart';
import 'package:path/path.dart' as p;
import 'package:sqflite_common_ffi/sqflite_ffi.dart';

import 'db.dart';
import 'emergencia.dart';
import 'licencia.dart';
import 'nube.dart';
import 'red/db_remota.dart';

/// Respaldo en la nube de exBel (espacio privado de la tienda).
///
/// Se sube una copia comprimida de toda la base al cerrar cada turno y, si
/// pasan más de 20 horas sin respaldo, una vez al día cuando la caja está
/// libre. La nube guarda los 7 más nuevos y uno por semana de las últimas 5.
class RespaldoNube {
  RespaldoNube._();
  static final instancia = RespaldoNube._();

  /// Fecha del último respaldo que llegó completo a la nube (o null).
  final ultimo = ValueNotifier<DateTime?>(null);

  /// Mensaje del último intento que falló (o null).
  final error = ValueNotifier<String?>(null);

  bool _subiendo = false;
  bool get subiendo => _subiendo;
  Timer? _reloj;
  static const _cada = Duration(hours: 20);

  Future<File> _marca() async => File(p.join((await AppDb.carpeta()).path, 'respaldo-nube.txt'));

  /// Lee la fecha del último respaldo y revisa cada hora si toca uno.
  /// [libre]: true cuando la caja no está a la mitad de una venta.
  Future<void> iniciar(Database Function() db, bool Function() libre) async {
    try {
      final f = await _marca();
      if (await f.exists()) ultimo.value = DateTime.tryParse((await f.readAsString()).trim());
    } catch (_) {}
    _reloj?.cancel();
    _reloj = Timer.periodic(const Duration(hours: 1), (_) {
      if (libre()) unawaited(subir(db()));
    });
    // Primer intento 10 minutos después de abrir.
    Timer(const Duration(minutes: 10), () {
      if (libre()) unawaited(subir(db()));
    });
  }

  /// Sube un respaldo. Sin [forzar], solo si el último tiene más de 20 horas.
  /// Regresa null si salió bien (o no tocaba), o el motivo del error.
  Future<String?> subir(Database db, {bool forzar = false}) async {
    if (db is DatabaseRemota) return null; // las cajas conectadas no respaldan
    if (_subiendo) return null;
    final u = ultimo.value;
    if (!forzar && u != null && DateTime.now().difference(u) < _cada) return null;
    final equipo = Licencia.instancia.equipo;
    if (equipo.isEmpty) return 'Esta caja aún no está registrada.';
    _subiendo = true;
    String? carpeta;
    try {
      // 1. Copia consistente de la base y comprimida (fuera de la pantalla).
      carpeta = (await Directory.systemTemp.createTemp('exbel-respaldo-')).path;
      final ruta = await respaldarBase(db, carpeta);
      final original = await File(ruta).length();
      final gz = await Isolate.run(() => Uint8List.fromList(gzip.encode(File(ruta).readAsBytesSync())));

      // 2. Pedir dónde subirlo.
      final tienda = await tiendaId();
      final pedido = await _post({'accion': 'pedir', 'tienda_id': tienda, 'equipo': equipo, 'bytes': gz.length, 'bytes_original': original});
      final url = pedido['url'] as String?;
      final destino = pedido['ruta'] as String?;
      if (url == null || destino == null) throw Exception(pedido['error'] ?? 'la nube no respondió');

      // 3. Subir el archivo.
      final cliente = HttpClient()..connectionTimeout = const Duration(seconds: 15);
      try {
        final req = await cliente.putUrl(Uri.parse(url)).timeout(const Duration(seconds: 15));
        req.headers
          ..set('apikey', nubeClave)
          ..set(HttpHeaders.contentTypeHeader, 'application/gzip')
          ..contentLength = gz.length;
        req.add(gz);
        final res = await req.close().timeout(const Duration(minutes: 10));
        final cuerpo = await utf8.decodeStream(res);
        if (res.statusCode != 200) throw Exception('al subir: ${res.statusCode} $cuerpo');
      } finally {
        cliente.close(force: true);
      }

      // 4. Avisar que llegó (la nube borra los que sobran).
      final listo = await _post({'accion': 'listo', 'tienda_id': tienda, 'equipo': equipo, 'ruta': destino});
      if (listo['guardado'] != true) throw Exception(listo['error'] ?? 'no se confirmó');

      final ahora = DateTime.now();
      ultimo.value = ahora;
      error.value = null;
      try {
        await (await _marca()).writeAsString(ahora.toIso8601String(), flush: true);
      } catch (_) {}
      return null;
    } catch (e) {
      final m = e is SocketException || e is TimeoutException ? 'Sin conexión a internet.' : '$e'.replaceFirst('Exception: ', '');
      error.value = m;
      return m;
    } finally {
      _subiendo = false;
      if (carpeta != null) {
        try {
          await Directory(carpeta).delete(recursive: true);
        } catch (_) {}
      }
    }
  }

  Future<Map<String, Object?>> _post(Map<String, Object?> datos) async {
    final cliente = HttpClient()..connectionTimeout = const Duration(seconds: 15);
    try {
      final req = await cliente.postUrl(Uri.parse('$nubeUrl/functions/v1/exbel-respaldo')).timeout(const Duration(seconds: 15));
      req.headers
        ..set('apikey', nubeClave)
        ..contentType = ContentType.json;
      req.add(utf8.encode(jsonEncode(datos)));
      final res = await req.close().timeout(const Duration(seconds: 30));
      final cuerpo = await utf8.decodeStream(res);
      final j = jsonDecode(cuerpo);
      return j is Map<String, Object?> ? j : {'error': cuerpo};
    } finally {
      cliente.close(force: true);
    }
  }
}
