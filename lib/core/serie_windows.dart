import 'dart:async';
import 'dart:ffi';
import 'dart:isolate';

import 'package:ffi/ffi.dart';

/// Puerto COM abierto directamente con las funciones de Windows (kernel32),
/// igual que cualquier programa clásico de Windows: sin abrir PowerShell ni
/// ninguna ventana, así nunca se le roba el foco (ni el teclado) a exBel.
class PuertoSerie {
  PuertoSerie._(this._h);
  final int _h;
  bool _cerrado = false;

  static final _k = DynamicLibrary.open('kernel32.dll');
  static final _createFile = _k.lookupFunction<
      IntPtr Function(Pointer<Utf16>, Uint32, Uint32, Pointer<Void>, Uint32, Uint32, IntPtr),
      int Function(Pointer<Utf16>, int, int, Pointer<Void>, int, int, int)>('CreateFileW', isLeaf: true);
  static final _lastError = _k.lookupFunction<Uint32 Function(), int Function()>('GetLastError', isLeaf: true);
  static final _getState =
      _k.lookupFunction<Int32 Function(IntPtr, Pointer<Uint8>), int Function(int, Pointer<Uint8>)>('GetCommState');
  static final _setState =
      _k.lookupFunction<Int32 Function(IntPtr, Pointer<Uint8>), int Function(int, Pointer<Uint8>)>('SetCommState', isLeaf: true);
  static final _setTimeouts =
      _k.lookupFunction<Int32 Function(IntPtr, Pointer<Uint32>), int Function(int, Pointer<Uint32>)>('SetCommTimeouts');
  static final _setupComm =
      _k.lookupFunction<Int32 Function(IntPtr, Uint32, Uint32), int Function(int, int, int)>('SetupComm');
  static final _purge = _k.lookupFunction<Int32 Function(IntPtr, Uint32), int Function(int, int)>('PurgeComm');
  static final _write = _k.lookupFunction<Int32 Function(IntPtr, Pointer<Uint8>, Uint32, Pointer<Uint32>, Pointer<Void>),
      int Function(int, Pointer<Uint8>, int, Pointer<Uint32>, Pointer<Void>)>('WriteFile');
  static final _read = _k.lookupFunction<Int32 Function(IntPtr, Pointer<Uint8>, Uint32, Pointer<Uint32>, Pointer<Void>),
      int Function(int, Pointer<Uint8>, int, Pointer<Uint32>, Pointer<Void>)>('ReadFile');
  static final _close = _k.lookupFunction<Int32 Function(IntPtr), int Function(int)>('CloseHandle');

  /// Abre el puerto (COM1…COM256) con la misma configuración que usaba la
  /// lectura con PowerShell: [formato] '8N1' o '7E1', DTR y RTS encendidos,
  /// sin control de flujo.
  static PuertoSerie abrir(String puerto, int baudios, String formato) {
    final nombre = '\\\\.\\${puerto.trim().toUpperCase()}'.toNativeUtf16();
    final int h;
    final int err;
    try {
      h = _createFile(nombre, 0xC0000000 /* leer y escribir */, 0, nullptr, 3 /* OPEN_EXISTING */, 0, 0);
      err = _lastError();
    } finally {
      calloc.free(nombre);
    }
    if (h == -1 || h == 0) {
      throw ErrorSerie(
          err == 5
              ? 'Access denied (denegado): el puerto está ocupado'
              : err == 2
                  ? 'No existe el puerto $puerto'
                  : 'No se pudo abrir $puerto (error $err)',
          codigo: err);
    }
    final sp = PuertoSerie._(h);
    try {
      sp._configurar(baudios, formato);
    } catch (_) {
      sp.cerrar();
      rethrow;
    }
    return sp;
  }

  void _configurar(int baudios, String formato) {
    _setupComm(_h, 4096, 4096);
    final dcb = calloc<Uint8>(28);
    try {
      final d = dcb.cast<Uint32>();
      d[0] = 28;
      final tenia = _getState(_h, dcb) != 0;
      d[0] = 28;
      final siete = formato.toUpperCase() == '7E1';
      d[1] = baudios;
      // fBinary=1, fParity, fDtrControl=ENABLE (bits 4-5), fRtsControl=ENABLE (bits 12-13).
      // Sin control de flujo y sin fAbortOnError.
      d[2] = 0x1 | (siete ? 0x2 : 0) | (1 << 4) | (1 << 12);
      final b = dcb;
      if (!tenia) {
        b.cast<Uint16>()[7] = 2048; // XonLim
        b.cast<Uint16>()[8] = 512; // XoffLim
        b[21] = 0x11; // XonChar
        b[22] = 0x13; // XoffChar
      }
      b[18] = siete ? 7 : 8; // ByteSize
      b[19] = siete ? 2 : 0; // Parity: EVEN / NONE
      b[20] = 0; // ONESTOPBIT
      if (_setState(_h, dcb) == 0) {
        throw ErrorSerie('El puerto no aceptó la configuración $baudios $formato (error ${_lastError()})');
      }
    } finally {
      calloc.free(dcb);
    }
    // Lectura que regresa al instante con lo que haya (como ReadExisting).
    final t = calloc<Uint32>(5);
    try {
      t[0] = 0xFFFFFFFF;
      t[1] = 0;
      t[2] = 0;
      t[3] = 0;
      t[4] = 400;
      _setTimeouts(_h, t);
    } finally {
      calloc.free(t);
    }
  }

  /// Tira lo que la báscula haya mandado antes.
  void limpiar() => _purge(_h, 0x0002 | 0x0008); // RXABORT | RXCLEAR

  void escribir(List<int> datos) {
    if (datos.isEmpty) return;
    final buf = calloc<Uint8>(datos.length);
    final n = calloc<Uint32>();
    try {
      buf.asTypedList(datos.length).setAll(0, datos);
      if (_write(_h, buf, datos.length, n, nullptr) == 0) throw ErrorSerie('No se pudo escribir en el puerto');
    } finally {
      calloc.free(buf);
      calloc.free(n);
    }
  }

  /// Lo que haya llegado, sin esperar.
  List<int> leerDisponible() {
    final r = <int>[];
    final buf = calloc<Uint8>(1024);
    final n = calloc<Uint32>();
    try {
      for (var i = 0; i < 16; i++) {
        if (_read(_h, buf, 1024, n, nullptr) == 0) throw ErrorSerie('Se perdió la conexión con el puerto');
        if (n.value == 0) break;
        r.addAll(buf.asTypedList(n.value));
      }
    } finally {
      calloc.free(buf);
      calloc.free(n);
    }
    return r;
  }

  void cerrar() {
    if (_cerrado) return;
    _cerrado = true;
    _close(_h);
  }
}

class ErrorSerie implements Exception {
  ErrorSerie(this.mensaje, {this.codigo = 0});
  final String mensaje;
  final int codigo;
  @override
  String toString() => mensaje;
}

/// Lo que manda la báscula, como texto de una línea (sin caracteres de control).
String textoBascula(List<int> bytes) =>
    String.fromCharCodes(bytes.map((b) => b < 32 ? 32 : (b > 126 ? 63 : b)));

List<int> bytesPedido(String pedido) => pedido == 'ENQ' ? [5] : pedido.codeUnits;

Future<String> pedirPeso(PuertoSerie sp, String pedido) async {
  sp.limpiar();
  sp.escribir(bytesPedido(pedido));
  await Future<void>.delayed(const Duration(milliseconds: 300));
  return textoBascula(sp.leerDisponible());
}

/// Trabajo que corre en un isolate aparte (para que una báscula lenta nunca
/// trabe la pantalla). Manda líneas con el mismo formato que el script de
/// PowerShell: T:, E:, OK:, L:, FIN.
class TareaSerie {
  TareaSerie._(this._isolate, this.lineas, this._control);
  final Isolate _isolate;
  final Stream<String> lineas;
  final Future<SendPort> _control;

  static Future<TareaSerie> iniciar(List<String> args) async {
    final rp = ReceivePort();
    final control = Completer<SendPort>();
    final salida = StreamController<String>();
    rp.listen((m) {
      if (m is SendPort) {
        control.complete(m);
      } else if (m is String && !salida.isClosed) {
        salida.add(m);
        if (m == 'FIN') {
          rp.close();
          unawaited(salida.close());
        }
      }
    });
    final iso = await Isolate.spawn(_principal, [rp.sendPort, ...args], errorsAreFatal: true);
    iso.addOnExitListener(rp.sendPort, response: 'FIN');
    return TareaSerie._(iso, salida.stream, control.future);
  }

  /// Pide que termine (cerrando bien el puerto); si no contesta, se mata.
  Future<void> detener() async {
    try {
      (await _control.timeout(const Duration(seconds: 2))).send('parar');
    } catch (_) {}
    Timer(const Duration(seconds: 3), () => _isolate.kill(priority: Isolate.immediate));
  }
}

Future<void> _principal(List<Object> a) async {
  final salida = a[0] as SendPort;
  final args = a.sublist(1).cast<String>();
  final control = ReceivePort();
  salida.send(control.sendPort);
  var parar = false;
  control.listen((_) => parar = true);
  void decir(String s) => salida.send(s);
  try {
    if (args[0] == 'buscar') {
      // args: buscar, puertos (a;b), configs (baud,fmt,pedido;...)
      final configs = args[2].split(';');
      for (final pt in args[1].split(';')) {
        for (final cf in configs) {
          if (parar) return;
          final x = cf.split(',');
          decir('T:$pt|$cf');
          PuertoSerie? sp;
          try {
            sp = PuertoSerie.abrir(pt, int.parse(x[0]), x[1]);
            var s = '';
            for (var i = 0; i < 3 && s.trim().isEmpty; i++) {
              s = await pedirPeso(sp, x.length > 2 ? x[2] : '');
            }
            if (RegExp(r'\d').hasMatch(s)) {
              decir('OK:$pt|$cf|$s');
              return;
            }
          } catch (e) {
            decir('E:$pt|$e');
            break; // este puerto no abre: al siguiente
          } finally {
            sp?.cerrar();
          }
        }
      }
      return;
    }
    // leer: puerto, baudios, formato, pedido
    while (!parar) {
      PuertoSerie? sp;
      try {
        sp = PuertoSerie.abrir(args[1], int.parse(args[2]), args[3]);
        while (!parar) {
          decir('L:${await pedirPeso(sp, args[4])}');
          await Future<void>.delayed(const Duration(milliseconds: 120));
        }
      } catch (e) {
        decir('E:$e');
      } finally {
        sp?.cerrar();
      }
      for (var i = 0; i < 15 && !parar; i++) {
        await Future<void>.delayed(const Duration(milliseconds: 100));
      }
    }
  } finally {
    control.close();
    decir('FIN');
  }
}
