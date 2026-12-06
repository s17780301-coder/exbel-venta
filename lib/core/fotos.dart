import 'dart:async';
import 'dart:collection';
import 'dart:convert';
import 'dart:io';
import 'dart:typed_data';
import 'dart:ui' as ui;

import 'package:flutter/foundation.dart';
import 'package:flutter/painting.dart';
import 'package:path/path.dart' as p;

import 'db.dart';
import 'licencia.dart';
import 'nube.dart';
import 'texto.dart';

/// Fotos de productos, por código.
///
/// - Se guardan en la carpeta "fotos" de esta computadora: una vez bajada, la
///   foto se ve aunque no haya internet.
/// - Los códigos de barras (8 a 14 dígitos) se piden al catálogo de exBel, que
///   las comparte entre todas las tiendas y, si no la tiene, la busca en Open
///   Food Facts y bases hermanas (fotos con licencia CC BY-SA).
/// - Una foto que pone la tienda se queda aquí y, si es código de barras, se
///   aporta al catálogo (solo si el catálogo aún no tiene).
class Fotos {
  Fotos._();
  static final instancia = Fotos._();

  /// Cambia cada vez que llega o se quita una foto: las pantallas se redibujan.
  final cambios = ValueNotifier<int>(0);

  Directory? _dir;
  final _hay = <String, File>{};
  final _sin = <String>{};
  final _cola = Queue<String>();
  final _enCola = <String>{};
  bool _trabajando = false;
  DateTime? _sinRedHasta;

  /// Días antes de volver a preguntar por un código que no tenía foto.
  static const diasReintento = 15;
  static const _quitada = 'quitada';

  static bool esCodigoDeBarras(String k) => RegExp(r'^\d{8,14}$').hasMatch(k);

  /// Nombre de archivo seguro para el código; vacío si no sirve.
  static String clave(String codigo) {
    final c = limpiarCodigo(codigo);
    return RegExp(r'^[0-9A-Za-z_-]{1,40}$').hasMatch(c) ? c : '';
  }

  Future<Directory> _carpeta() async {
    final d = _dir;
    if (d != null) return d;
    final nueva = Directory(p.join((await AppDb.carpeta()).path, 'fotos'));
    await nueva.create(recursive: true);
    return _dir = nueva;
  }

  /// Lee lo que ya está en la computadora. Se llama una vez al abrir.
  Future<void> iniciar() async {
    final dir = await _carpeta();
    final limite = DateTime.now().subtract(const Duration(days: diasReintento));
    await for (final f in dir.list()) {
      if (f is! File) continue;
      final nombre = p.basename(f.path);
      if (nombre.endsWith('.foto')) {
        _hay[nombre.substring(0, nombre.length - 5)] = f;
      } else if (nombre.endsWith('.sin')) {
        final k = nombre.substring(0, nombre.length - 4);
        try {
          final quitada = (await f.readAsString()) == _quitada;
          if (quitada || (await f.lastModified()).isAfter(limite)) {
            _sin.add(k);
          } else {
            await f.delete();
          }
        } catch (_) {}
      } else if (nombre.endsWith('.tmp')) {
        try {
          await f.delete();
        } catch (_) {}
      }
    }
    cambios.value++;
  }

  /// La foto guardada del producto, o null.
  File? archivo(String codigo) {
    final k = clave(codigo);
    return k.isEmpty ? null : _hay[k];
  }

  bool tieneFoto(String codigo) => archivo(codigo) != null;

  /// Cuántas fotos hay guardadas en esta computadora.
  int get cantidad => _hay.length;

  /// Pide la foto al catálogo si aún no está. [urgente]: se pide antes que
  /// las de la precarga (p. ej. el producto que se acaba de escanear).
  void pedir(String codigo, {bool urgente = false}) {
    final k = clave(codigo);
    if (k.isEmpty || !esCodigoDeBarras(k) || _hay.containsKey(k) || _sin.contains(k)) return;
    final pausa = _sinRedHasta;
    if (!urgente && pausa != null && DateTime.now().isBefore(pausa)) return;
    if (_enCola.contains(k)) {
      if (urgente) {
        _cola.remove(k);
        _cola.addFirst(k);
      }
      return;
    }
    _enCola.add(k);
    urgente ? _cola.addFirst(k) : _cola.addLast(k);
    unawaited(_trabajar());
  }

  /// Precarga en segundo plano las fotos de todo el catálogo de la tienda.
  void precargar(Iterable<String> codigos) {
    for (final c in codigos) {
      pedir(c);
    }
  }

  Future<void> _trabajar() async {
    if (_trabajando) return;
    _trabajando = true;
    try {
      while (_cola.isNotEmpty) {
        final k = _cola.removeFirst();
        final r = await _descargar(k);
        _enCola.remove(k);
        if (r == null) {
          // Sin internet o la nube falló: se deja de intentar un rato.
          _sinRedHasta = DateTime.now().add(const Duration(minutes: 3));
          for (final x in _cola) {
            _enCola.remove(x);
          }
          _cola.clear();
          break;
        }
        // Sin prisa: no se satura la red de la tienda.
        await Future<void>.delayed(const Duration(milliseconds: 350));
      }
    } finally {
      _trabajando = false;
    }
  }

  /// true = llegó la foto, false = el catálogo no la tiene, null = error de red.
  Future<bool?> _descargar(String k) async {
    final cliente = HttpClient()..connectionTimeout = const Duration(seconds: 8);
    try {
      final req = await cliente
          .getUrl(Uri.parse('$nubeUrl/functions/v1/exbel-foto?c=${Uri.encodeQueryComponent(k)}'))
          .timeout(const Duration(seconds: 8));
      req.headers.set('apikey', nubeClave);
      final res = await req.close().timeout(const Duration(seconds: 40));
      if (res.statusCode == 404) {
        await res.drain<void>();
        await _marcarSin(k);
        return false;
      }
      if (res.statusCode != 200) {
        await res.drain<void>();
        return null;
      }
      final bytes = await consolidateHttpClientResponseBytes(res).timeout(const Duration(seconds: 30));
      if (bytes.length < 100) return null;
      await _guardar(k, bytes);
      return true;
    } catch (_) {
      return null;
    } finally {
      cliente.close(force: true);
    }
  }

  Future<void> _guardar(String k, Uint8List bytes) async {
    final dir = await _carpeta();
    final tmp = File(p.join(dir.path, '$k.tmp'));
    await tmp.writeAsBytes(bytes, flush: true);
    final destino = File(p.join(dir.path, '$k.foto'));
    if (await destino.exists()) await destino.delete();
    await tmp.rename(destino.path);
    final sin = File(p.join(dir.path, '$k.sin'));
    if (await sin.exists()) await sin.delete();
    _sin.remove(k);
    imageCache.evict(FileImage(destino));
    _hay[k] = destino;
    cambios.value++;
  }

  Future<void> _marcarSin(String k, {bool quitada = false}) async {
    final dir = await _carpeta();
    await File(p.join(dir.path, '$k.sin')).writeAsString(quitada ? _quitada : '', flush: true);
    _sin.add(k);
  }

  /// Busca la foto en el catálogo ahora mismo (botón "Buscar en internet").
  /// true = la encontró; false = no hay; null = sin internet.
  Future<bool?> buscarAhora(String codigo) async {
    final k = clave(codigo);
    if (k.isEmpty || !esCodigoDeBarras(k)) return false;
    _sin.remove(k);
    final dir = await _carpeta();
    final sin = File(p.join(dir.path, '$k.sin'));
    if (await sin.exists()) await sin.delete();
    return _descargar(k);
  }

  /// Pone una foto elegida por la tienda (archivo de imagen de la computadora).
  /// La deja de máximo 400 px. Regresa un mensaje de error o null si salió bien.
  Future<String?> ponerPropia(String codigo, String ruta) async {
    final k = clave(codigo);
    if (k.isEmpty) return 'Primero pon el código del producto (letras, números o guiones).';
    try {
      final original = await File(ruta).readAsBytes();
      final png = await _achicar(original);
      if (png == null) return 'No se pudo leer esa imagen.';
      await _guardar(k, png);
      if (esCodigoDeBarras(k)) unawaited(_aportar(k, png));
      return null;
    } catch (e) {
      return 'No se pudo usar esa imagen: $e';
    }
  }

  /// Quita la foto de esta computadora y no la vuelve a bajar sola.
  Future<void> quitar(String codigo) async {
    final k = clave(codigo);
    if (k.isEmpty) return;
    final f = _hay.remove(k);
    if (f != null) {
      imageCache.evict(FileImage(f));
      try {
        await f.delete();
      } catch (_) {}
    }
    await _marcarSin(k, quitada: true);
    cambios.value++;
  }

  /// Cuando cambia el código de un producto, la foto se va con él.
  Future<void> cambiarCodigo(String anterior, String nuevo) async {
    final a = clave(anterior), n = clave(nuevo);
    if (a.isEmpty || n.isEmpty || a == n) return;
    final f = _hay[a];
    if (f == null || _hay.containsKey(n)) return;
    try {
      await _guardar(n, await f.readAsBytes());
    } catch (_) {}
  }

  static Future<Uint8List?> _achicar(Uint8List bytes) async {
    final buffer = await ui.ImmutableBuffer.fromUint8List(bytes);
    final ui.ImageDescriptor desc;
    try {
      desc = await ui.ImageDescriptor.encoded(buffer);
    } finally {
      buffer.dispose();
    }
    const max = 400;
    final ancho = desc.width >= desc.height;
    final grande = desc.width > max || desc.height > max;
    final codec = await desc.instantiateCodec(
      targetWidth: grande && ancho ? max : null,
      targetHeight: grande && !ancho ? max : null,
    );
    final cuadro = await codec.getNextFrame();
    final datos = await cuadro.image.toByteData(format: ui.ImageByteFormat.png);
    cuadro.image.dispose();
    codec.dispose();
    desc.dispose();
    return datos?.buffer.asUint8List();
  }

  Future<void> _aportar(String k, Uint8List png) async {
    final equipo = Licencia.instancia.equipo;
    if (equipo.isEmpty) return;
    final cliente = HttpClient()..connectionTimeout = const Duration(seconds: 8);
    try {
      final req = await cliente.postUrl(Uri.parse('$nubeUrl/functions/v1/exbel-foto')).timeout(const Duration(seconds: 8));
      req.headers
        ..set('apikey', nubeClave)
        ..contentType = ContentType.json;
      req.add(utf8.encode(jsonEncode({'codigo': k, 'equipo': equipo, 'imagen': base64Encode(png)})));
      final res = await req.close().timeout(const Duration(seconds: 30));
      await res.drain<void>();
    } catch (_) {
    } finally {
      cliente.close(force: true);
    }
  }
}
