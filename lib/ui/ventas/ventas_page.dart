import 'dart:async';
import 'dart:convert';

import 'package:flutter/material.dart';
import 'package:flutter/services.dart';

import '../../core/bascula.dart';
import '../../core/cajon.dart';
import '../../core/errores.dart';
import '../../core/formato.dart';
import '../../core/fotos.dart';
import '../../core/tickets.dart';
import '../../data/ajustes_repo.dart';
import '../../data/repos.dart';
import '../../models/modelos.dart';
import '../comun/dialogos.dart';
import '../comun/ex_ui.dart';
import '../comun/foto_producto.dart';
import '../config/config_page.dart' show versionExBel;
import '../comun/impresion.dart';
import '../comun/actualizacion_ui.dart' show ventaEnCurso;
import '../principal.dart';
import '../sesion.dart';
import '../tema/tema.dart';
import '../comun/buscador_universal.dart';
import 'buscar_producto.dart';
import 'cobro_dialogo.dart';
import 'dialogos_venta.dart';
import 'ventas_dia.dart';

/// Máximo de tickets abiertos a la vez (Ticket 1 a Ticket 5).
const maxTickets = 5;

/// Un ticket en curso. Se pueden tener varios (pendientes).
class Ticket {
  Ticket(this.nombre);
  String nombre;
  final renglones = <Renglon>[];
  Cliente? cliente;
  int seleccion = -1;

  int get totalCentavos => renglones.fold(0, (s, r) => s + r.importeCentavos);
  /// Artículos del ticket: lo pesado en báscula cuenta como 1.
  double get piezas => renglones.fold(0.0, (s, r) => s + ((r.producto?.esGranel ?? false) ? 1 : r.cantidad));
  int get ahorroCentavos => renglones.fold(0, (s, r) => s + r.descuentoCentavos);
}

class VentasPage extends StatefulWidget {
  const VentasPage({super.key});

  @override
  State<VentasPage> createState() => _VentasPageState();
}

class _VentasPageState extends State<VentasPage> {
  /// Siempre hay 5 tickets: al cobrar, el lugar queda vacío para el
  /// siguiente cliente.
  final _tickets = <Ticket>[for (var n = 1; n <= maxTickets; n++) Ticket('Ticket $n')];
  int _actual = 0;
  final _codigo = TextEditingController();
  late final _focoCodigo = FocusNode(onKeyEvent: _flechasCodigo);

  /// ↑ / ↓ en el campo de código: suben y bajan por los renglones del ticket
  /// (sostenidas siguen avanzando).
  KeyEventResult _flechasCodigo(FocusNode _, KeyEvent e) {
    if (e is! KeyDownEvent && e is! KeyRepeatEvent) return KeyEventResult.ignored;
    final k = e.logicalKey;
    if (k != LogicalKeyboardKey.arrowUp && k != LogicalKeyboardKey.arrowDown) return KeyEventResult.ignored;
    if (_ocupado || _t.renglones.isEmpty) return KeyEventResult.handled;
    _mover(k == LogicalKeyboardKey.arrowDown ? 1 : -1);
    return KeyEventResult.handled;
  }
  final _scroll = ScrollController();
  List<Producto> _favoritos = [];
  Venta? _ultima;

  /// Renglón a granel que sigue a la báscula: si se echa más producto, el
  /// peso y el importe suben solos. Se fija al agregar otro producto, cobrar,
  /// cambiar la cantidad a mano o vaciar la báscula.
  Renglon? _vivo;

  /// Alto de cada renglón del ticket.
  static const _altoRenglon = 68.0;
  double _vivoPeso = 0;
  Timer? _vivoEspera;
  bool _ocupado = false;

  Ticket get _t => _tickets[_actual];
  Timer? _guardado;

  static const _claveTickets = 'tickets_pendientes';

  @override
  void initState() {
    super.initState();
    teclasVentas.addListener(_alTeclear);
    cambiosDatos.addListener(_cargarFavoritos);
    codigoVentasVacio = () => _codigo.text.isEmpty;
    limpiarCapturaVentas = () {
      if (mounted) _codigo.clear();
    };
    enfocarVentas = _enfocar;
    // La báscula queda conectada mientras Ventas está abierta: así el peso
    // ya está listo al vender a granel (conectarla tarda un par de segundos).
    final bascula = configBascula(repos.ajustes);
    if (bascula != null) {
      _basculaLista = true;
      LectorBascula.instancia.usar(bascula);
    }
    ventaEnCurso = () => _tickets.any((t) => t.renglones.isNotEmpty);
    FocusManager.instance.addListener(_vigilarFoco);
    encabezadoVentas.value = (_) => _ticketsSegmentados();
    _cargarFavoritos();
    _restaurarTickets();
    _cargarUltimoCobro();
  }

  /// Al abrir: el último cobro de este turno, para que siempre se vea.
  Future<void> _cargarUltimoCobro() async {
    try {
      final t = sesion.turno;
      if (t == null) return;
      final v = (await repos.ventas.listar(turnoId: t.id, limite: 1)).firstOrNull;
      if (v != null && mounted && _ultima == null) setState(() => _ultima = v);
    } catch (_) {}
  }

  /// Cada cambio guarda los tickets abiertos: si se cierra el programa o se
  /// va la luz, al volver siguen ahí.
  @override
  void setState(VoidCallback fn) {
    super.setState(fn);
    refrescoEncabezado.value++;
    _guardado?.cancel();
    _guardado = Timer(const Duration(milliseconds: 400), _guardarTickets);
  }

  Future<void> _guardarTickets() async {
    final datos = {
      'actual': _actual,
      'tickets': [
        for (final t in _tickets)
          {
            'nombre': t.nombre,
            'cliente': t.cliente?.id,
            'renglones': [
              for (final r in t.renglones)
                {
                  'p': r.producto?.id,
                  'cod': r.codigo,
                  'd': r.descripcion,
                  'c': r.cantidad,
                  'pr': r.precioNormalCentavos,
                  'pm': r.precioManualCentavos,
                  'm': r.mayoreoManual,
                },
            ],
          },
      ],
    };
    try {
      await repos.ajustes.guardar(_claveTickets, jsonEncode(datos));
    } catch (_) {}
  }

  Future<void> _restaurarTickets() async {
    final texto = repos.ajustes.texto(_claveTickets);
    if (texto.isEmpty) return;
    try {
      final d = jsonDecode(texto) as Map<String, dynamic>;
      final lista = <Ticket>[];
      for (final tm in (d['tickets'] as List).take(maxTickets)) {
        final tk = Ticket(tm['nombre'] as String);
        final cid = tm['cliente'] as String?;
        if (cid != null) tk.cliente = await repos.clientes.porId(cid);
        for (final rm in tm['renglones'] as List) {
          final pid = rm['p'] as String?;
          final p = pid == null ? null : await repos.productos.porId(pid);
          final cant = (rm['c'] as num).toDouble();
          final r = p != null && p.activo
              ? Renglon.deProducto(p, cantidad: cant, promocion: await repos.productos.promocionDe(p.id))
              : Renglon(
                  descripcion: rm['d'] as String,
                  codigo: (rm['cod'] as String?) ?? '',
                  cantidad: cant,
                  precioNormalCentavos: rm['pr'] as int,
                );
          r.precioManualCentavos = rm['pm'] as int?;
          r.mayoreoManual = rm['m'] == true;
          tk.renglones.add(r);
        }
        lista.add(tk);
      }
      if (lista.isEmpty || !mounted) return;
      while (lista.length < maxTickets) {
        lista.add(Ticket(''));
      }
      setState(() {
        for (var n = 0; n < lista.length; n++) {
          lista[n].nombre = 'Ticket ${n + 1}';
        }
        _tickets
          ..clear()
          ..addAll(lista);
        _actual = ((d['actual'] as int?) ?? 0).clamp(0, lista.length - 1);
      });
    } catch (_) {}
  }

  @override
  void dispose() {
    FocusManager.instance.removeListener(_vigilarFoco);
    if (_basculaLista) LectorBascula.instancia.soltar();
    _fijarVivo();
    teclasVentas.removeListener(_alTeclear);
    encabezadoVentas.value = null;
    _guardado?.cancel();
    _guardarTickets();
    cambiosDatos.removeListener(_cargarFavoritos);
    _codigo.dispose();
    _focoCodigo.dispose();
    _scroll.dispose();
    super.dispose();
  }

  Future<void> _cargarFavoritos() async {
    final f = await repos.productos.buscar('', soloFavoritos: true, limite: 24);
    if (mounted) setState(() => _favoritos = f);
  }

  void _enfocar() => WidgetsBinding.instance.addPostFrameCallback((_) {
        if (mounted && ventasVisible && (ModalRoute.of(context)?.isCurrent ?? true)) _focoCodigo.requestFocus();
      });

  /// Red de seguridad: si en Ventas nada tiene el cursor (por ejemplo, al
  /// cerrar una ventana), regresa al campo de código.
  void _vigilarFoco() {
    if (!mounted || !ventasVisible) return;
    final f = FocusManager.instance.primaryFocus;
    if (f == null || f is FocusScopeNode) _enfocar();
  }

  // ---------------- Teclado ----------------

  void _alTeclear() {
    final e = teclasVentas.value;
    if (e == null || _ocupado) return;
    // Punto del teclado numérico con Bloq Num apagado: escribe "." (no borra).
    if (e.physicalKey == PhysicalKeyboardKey.numpadDecimal && e.logicalKey == LogicalKeyboardKey.delete) {
      final t = _codigo.text;
      _codigo.value = TextEditingValue(text: '$t.', selection: TextSelection.collapsed(offset: t.length + 1));
      _focoCodigo.requestFocus();
      return;
    }
    final k = e.logicalKey;
    final ctrl = HardwareKeyboard.instance.isControlPressed;
    if (k == LogicalKeyboardKey.f12) {
      _cobrar();
    } else if (k == LogicalKeyboardKey.f10 || (ctrl && k == LogicalKeyboardKey.keyF)) {
      _buscar();
    } else if (k == LogicalKeyboardKey.f11) {
      _mayoreoRenglon();
    } else if (ctrl && k == LogicalKeyboardKey.keyM) {
      _mayoreo();
    } else if (k == LogicalKeyboardKey.f9) {
      _verificador();
    } else if (k == LogicalKeyboardKey.f7) {
      _movimientoCaja('entrada');
    } else if (k == LogicalKeyboardKey.f8) {
      _movimientoCaja('salida');
    } else if (k == LogicalKeyboardKey.f6) {
      _nuevoTicket();
    } else if (k == LogicalKeyboardKey.f5) {
      _siguienteTicket();
    } else if (k == LogicalKeyboardKey.insert) {
      _varios();
    } else if (k == LogicalKeyboardKey.delete) {
      if (_codigo.text.isEmpty) _borrarSeleccion();
    } else if (esMasOMenos(e) != 0) {
      if (_codigo.text.isEmpty) _sumar(esMasOMenos(e), sostenida: e is KeyRepeatEvent);
    } else if (ctrl && k == LogicalKeyboardKey.keyP) {
      _comun();
    } else if (ctrl && k == LogicalKeyboardKey.keyD) {
      _descuento();
    } else if (ctrl && k == LogicalKeyboardKey.keyB) {
      _ventasDelDia();
    } else if (ctrl && k == LogicalKeyboardKey.keyR) {
      _reimprimir();
    }
  }

  void _mover(int d) {
    if (_t.renglones.isEmpty) return;
    final n = _t.renglones.length;
    final actual = _t.seleccion;
    setState(() => _t.seleccion = actual < 0 || actual >= n ? (d > 0 ? 0 : n - 1) : (actual + d).clamp(0, n - 1));
    _verSeleccion();
  }

  /// Desplaza la lista para que el renglón seleccionado quede a la vista.
  void _verSeleccion() => WidgetsBinding.instance.addPostFrameCallback((_) {
        if (!_scroll.hasClients) return;
        final pos = _scroll.position;
        final arriba = _altoRenglon * _t.seleccion;
        final abajo = arriba + _altoRenglon;
        if (arriba < pos.pixels) {
          _scroll.jumpTo(arriba.clamp(0.0, pos.maxScrollExtent));
        } else if (abajo > pos.pixels + pos.viewportDimension) {
          _scroll.jumpTo((abajo - pos.viewportDimension).clamp(0.0, pos.maxScrollExtent));
        }
      });

  void _sumar(int d, {bool sostenida = false}) {
    if ((_t.seleccion < 0 || _t.seleccion >= _t.renglones.length) && _t.renglones.isNotEmpty) {
      _t.seleccion = _t.renglones.length - 1;
    }
    final i = _t.seleccion;
    if (i < 0 || i >= _t.renglones.length) return;
    final r = _t.renglones[i];
    final nueva = r.cantidad + d;
    // Con "−" no se borra el producto: se queda en lo mínimo. Para quitarlo
    // está SUPR / "Borrar art.".
    if (nueva < 1 && d < 0) {
      if (sostenida) return;
      aviso(context, 'Ya está en lo mínimo. Para quitar el producto usa SUPR o "Borrar art.".');
      return;
    }
    // Con "+" nunca se pasa de la existencia (aunque esté permitido vender
    // sin existencia: eso es para escanear, no para subir con la tecla).
    final p = r.producto;
    if (d > 0 && p != null && p.usaInventario && !p.esKit) {
      final enOtros = _t.renglones.where((x) => x != r && x.producto?.id == p.id).fold<double>(0, (s, x) => s + x.cantidad);
      if (nueva + enOtros > p.existencia + 1e-9) {
        if (!sostenida) aviso(context, 'Solo hay ${formatoCantidad(p.existencia)} de "${p.descripcion}" en existencia.');
        if (!_avisoTope && sostenida) {
          _avisoTope = true;
          aviso(context, 'Solo hay ${formatoCantidad(p.existencia)} de "${p.descripcion}" en existencia.');
        }
        return;
      }
    }
    if (!sostenida) _avisoTope = false;
    if (!_hayExistencia(r, nueva)) return;
    setState(() => r.cantidad = nueva);
  }

  bool _avisoTope = false;

  // ---------------- Agregar productos ----------------

  /// Interpreta lo que se escribió: "3*7501…", código de báscula o código.
  // Enter mientras se procesa lo anterior (por ejemplo "jit" + Enter + Enter
  // rápido): el segundo Enter no se pierde, elige el primer resultado.
  bool _capturando = false, _enterPendiente = false;
  bool _basculaLista = false;

  Future<void> _capturar(String texto) async {
    texto = texto.trim();
    _codigo.clear();
    if (texto.isEmpty) {
      if (_capturando) {
        _enterPendiente = true;
        return;
      }
      _enfocar();
      return;
    }
    _capturando = true;
    _enterPendiente = false;
    try {
      await _capturarTexto(texto);
    } finally {
      _capturando = false;
      _enterPendiente = false;
    }
  }

  Future<void> _capturarTexto(String texto) async {
    double? cantidad;
    final estrella = texto.indexOf('*');
    if (estrella == 0) texto = texto.substring(1).trim();
    if (estrella > 0) {
      var izq = texto.substring(0, estrella).trim(), der = texto.substring(estrella + 1).trim();
      // También "código*cantidad" (ej. AGUA500*20).
      if (leerCantidad(izq) == null && leerCantidad(der) != null) (izq, der) = (der, izq);
      cantidad = leerCantidad(izq);
      texto = der;
      if (cantidad == null || cantidad <= 0) {
        aviso(context, 'La cantidad antes del * no es válida.');
        return _enfocar();
      }
    }
    var p = await repos.productos.porCodigo(texto);
    // Solo un número (".5", "0.250", "1,5", "3"): es una cantidad, no un código.
    if (p == null && cantidad == null && RegExp(r'^(\d{0,3}[.,]\d{1,3}|\d{1,3})$').hasMatch(texto)) {
      final c = leerCantidad(texto) ?? 0;
      if (c <= 0) return _enfocar();
      if (_t.renglones.isNotEmpty) {
        // Cambia la cantidad del producto seleccionado (o del último agregado).
        final i = _t.seleccion >= 0 && _t.seleccion < _t.renglones.length ? _t.seleccion : _t.renglones.length - 1;
        final rg = _t.renglones[i];
        if (!await _cantidadValida(rg.producto, c)) return _enfocar();
        if (!_hayExistencia(rg, c)) return _enfocar();
        setState(() {
          rg.cantidad = c;
          _t.seleccion = i;
        });
      }
      return _enfocar();
    }
    if (p == null) {
      final b = await _deBascula(texto);
      if (b != null) {
        p = b.$1;
        cantidad = b.$2;
      }
    }
    if (!mounted) return;
    if (p == null) {
      // No es un código: se busca por descripción.
      final elegido = await buscarProducto(context, texto: texto, enterPendiente: () => _enterPendiente);
      if (elegido == null) return _enfocar();
      p = elegido;
    }
    await _agregar(p, cantidad: cantidad);
  }

  /// Etiquetas de báscula: prefijo (2 dígitos) + código (5) + peso en gramos
  /// o precio en centavos (5) + verificador.
  Future<(Producto, double)?> _deBascula(String codigo) async {
    final prefijo = repos.ajustes.texto(Ajuste.basculaPrefijo);
    if (prefijo.isEmpty || codigo.length != 13 || !codigo.startsWith(prefijo)) return null;
    final clave = codigo.substring(2, 7);
    final valor = int.tryParse(codigo.substring(7, 12));
    if (valor == null) return null;
    final p = await repos.productos.porCodigo(clave) ??
        await repos.productos.porCodigo(int.tryParse(clave)?.toString() ?? clave);
    if (p == null) return null;
    final porPrecio = repos.ajustes.texto(Ajuste.basculaModo) == 'precio';
    final cantidad = porPrecio
        ? (p.precioCentavos <= 0 ? 0.0 : (valor / p.precioCentavos * 1000).round() / 1000)
        : valor / 1000;
    return (p, cantidad);
  }

  bool _hayExistencia(Renglon r, double cantidad) {
    if (repos.ajustes.si(Ajuste.venderSinExistencia)) return true;
    final p = r.producto;
    if (p == null || !p.usaInventario || p.esKit) return true;
    final enOtros = _t.renglones.where((x) => x != r && x.producto?.id == p.id).fold<double>(0, (s, x) => s + x.cantidad);
    if (cantidad + enOtros > p.existencia + 1e-9) {
      aviso(context, 'No hay suficiente "${p.descripcion}". Existencia: ${formatoCantidad(p.existencia)}.');
      return false;
    }
    return true;
  }

  /// Los productos por pieza solo aceptan cantidades enteras (como en el
  /// sistema anterior). Si traen decimales, se ofrece marcarlos a granel.
  Future<bool> _cantidadValida(Producto? p, double c) async {
    if (p == null || p.esGranel || c == c.roundToDouble()) return true;
    final marcar = await confirmar(
      context,
      'Este producto se vende por pieza',
      '"${p.descripcion}" está dado de alta por pieza, así que solo acepta cantidades enteras.\n\n'
          '¿Se vende por kilo? Márcalo como "a granel" y podrás cobrar ${formatoCantidad(c)}.',
      si: 'Marcar a granel',
    );
    if (!marcar || !mounted || !await autorizar(context, Permiso.productos)) return false;
    await repos.productos.cambiarTipo([p.id], 'granel');
    avisarCambio();
    return true;
  }

  /// Menos de esto en la báscula cuenta como vacía (kg).
  static const vacioBascula = 0.010;

  void _fijarVivo() {
    _vivoEspera?.cancel();
    if (_vivo == null) return;
    _vivo = null;
    LectorBascula.instancia.peso.removeListener(_pesoVivo);
    LectorBascula.instancia.soltar();
  }

  void _seguirPeso(Renglon r) {
    final b = configBascula(repos.ajustes);
    if (b == null) return;
    _fijarVivo();
    _vivo = r;
    _vivoPeso = r.cantidad;
    LectorBascula.instancia.peso.addListener(_pesoVivo);
    LectorBascula.instancia.usar(b);
  }

  void _pesoVivo() {
    final r = _vivo;
    final v = LectorBascula.instancia.peso.value;
    if (r == null || v == null || !mounted) return;
    // Ya no está en el ticket, o el cajero cambió la cantidad a mano: se fija.
    if (!_t.renglones.contains(r) || (r.cantidad - _vivoPeso).abs() > 0.0005) return _fijarVivo();
    // Báscula vacía (o casi: menos de 10 g, lo que queda al levantar el
    // producto o el temblor de la báscula): se queda con el último peso.
    if (v < vacioBascula) return _fijarVivo();
    // Sigue a la báscula (sube y baja) pero solo cuando el peso ya está
    // quieto. Al levantar el producto la báscula pasa por pesos intermedios
    // hasta llegar a cero: para bajar se pide más tiempo quieto (1.5 s) y así
    // esos pesos de paso no se toman.
    if ((v - r.cantidad).abs() < 0.0005) return;
    _vivoEspera?.cancel();
    final espera = Duration(milliseconds: v > r.cantidad ? 700 : 1500);
    _vivoEspera = Timer(espera, () {
      final ahora = LectorBascula.instancia.peso.value;
      if (!mounted || _vivo != r || ahora == null || (ahora - v).abs() > 0.002 || ahora < vacioBascula) return;
      if (!_t.renglones.contains(r) || (r.cantidad - _vivoPeso).abs() > 0.0005) return _fijarVivo();
      setState(() {
        r.cantidad = ahora;
        _vivoPeso = ahora;
      });
    });
  }

  Future<void> _agregar(Producto p, {double? cantidad}) async {
    _fijarVivo();
    Fotos.instancia.pedir(p.codigo, urgente: true);
    granelDesdeBascula = false;
    if (cantidad != null && !await _cantidadValida(p, cantidad)) return _enfocar();
    // Granel sin cantidad: se pregunta por peso o por importe.
    if (cantidad == null && p.esGranel) {
      cantidad = await pedirGranel(context, p);
      if (cantidad == null || cantidad <= 0) return _enfocar();
    }
    cantidad ??= 1;
    final existente = _t.renglones.where((r) => r.producto?.id == p.id && r.precioManualCentavos == null).firstOrNull;
    // El mismo producto se junta en su renglón; en granel se suma el peso
    // (ese renglón ya no sigue a la báscula: queda la suma).
    if (existente != null) {
      final suma = p.esGranel
          ? ((existente.cantidad + cantidad) * 1000).roundToDouble() / 1000
          : existente.cantidad + cantidad;
      if (!_hayExistencia(existente, suma)) return _enfocar();
      setState(() {
        existente.cantidad = suma;
        _t.seleccion = _t.renglones.indexOf(existente);
      });
    } else {
      final promo = await repos.productos.promocionDe(p.id);
      final r = Renglon.deProducto(p, cantidad: cantidad, promocion: promo);
      if (!_hayExistencia(r, cantidad)) return _enfocar();
      setState(() {
        _t.renglones.add(r);
        _t.seleccion = _t.renglones.length - 1;
      });
      if (p.esGranel && granelDesdeBascula) _seguirPeso(r);
    }
    _alFinal();
    _enfocar();
  }

  void _alFinal() => WidgetsBinding.instance.addPostFrameCallback((_) {
        if (_scroll.hasClients) {
          final alto = _altoRenglon * _t.seleccion;
          _scroll.animateTo(alto.clamp(0.0, _scroll.position.maxScrollExtent),
              duration: const Duration(milliseconds: 120), curve: Curves.easeOut);
        }
      });

  /// F10: buscador universal. Producto → se agrega; cliente → se asigna al
  /// ticket; folio → se abre la venta.
  Future<void> _buscar() async {
    final h = await buscarUniversal(context, titulo: 'Búsqueda');
    if (!mounted) return;
    final p = h?.producto, c = h?.cliente, v = h?.venta;
    if (p != null) {
      await _agregar(p);
    } else if (c != null) {
      setState(() => _t.cliente = c);
      aviso(context, 'Cliente asignado al ticket: ${c.nombre}');
    } else if (v != null) {
      await mostrarVentasDelDia(context, venta: v);
    }
    _enfocar();
  }

  Future<void> _comun() async {
    if (!repos.ajustes.si(Ajuste.permitirComun)) {
      aviso(context, 'El artículo común está desactivado en Configuración.');
      return;
    }
    final r = await pedirArticuloComun(context);
    if (r != null) {
      setState(() {
        _t.renglones.add(r);
        _t.seleccion = _t.renglones.length - 1;
      });
      _alFinal();
    }
    _enfocar();
  }

  Future<void> _varios() async {
    final precio = await pedirMonto(context, 'Varios', etiqueta: 'Importe (\$)', ayuda: 'Artículo sin código');
    if (precio != null && precio > 0) {
      setState(() {
        _t.renglones.add(Renglon(descripcion: 'Varios', cantidad: 1, precioNormalCentavos: precio));
        _t.seleccion = _t.renglones.length - 1;
      });
      _alFinal();
    }
    _enfocar();
  }

  void _borrarSeleccion() {
    if (_t.renglones.isEmpty) return _enfocar();
    final i = _t.seleccion;
    if (i < 0 || i >= _t.renglones.length) {
      aviso(context, 'Haz clic en el artículo que quieres borrar.');
      return _enfocar();
    }
    setState(() {
      _t.renglones.removeAt(i);
      _t.seleccion = _t.renglones.isEmpty ? -1 : (i >= _t.renglones.length ? _t.renglones.length - 1 : i);
    });
    _enfocar();
  }

  /// F11: precio de mayoreo solo al renglón seleccionado (otra vez F11 lo
  /// regresa al precio normal).
  void _mayoreoRenglon() {
    if (_t.renglones.isEmpty) return;
    final i = _t.seleccion >= 0 && _t.seleccion < _t.renglones.length ? _t.seleccion : _t.renglones.length - 1;
    final r = _t.renglones[i];
    if (r.mayoreoCentavos <= 0) {
      aviso(context, '"${r.descripcion}" no tiene precio de mayoreo.');
      return _enfocar();
    }
    setState(() => r.mayoreoManual = !r.mayoreoManual);
    aviso(context, r.mayoreoManual
        ? 'Mayoreo a "${r.descripcion}": ${formatoPesos(r.mayoreoCentavos)}'
        : '"${r.descripcion}" regresó al precio normal.');
    _enfocar();
  }

  /// Ctrl+M: precio de mayoreo a toda la venta (otra vez Ctrl+M lo quita).
  void _mayoreo() {
    if (_t.renglones.isEmpty) return;
    final activar = !_t.renglones.any((r) => r.mayoreoManual);
    final conPrecio = _t.renglones.where((r) => r.mayoreoCentavos > 0).length;
    setState(() {
      for (final r in _t.renglones) {
        r.mayoreoManual = activar;
      }
    });
    aviso(context, activar
        ? (conPrecio == 0 ? 'Ningún artículo tiene precio de mayoreo.' : 'Precio de mayoreo aplicado ($conPrecio artículos).')
        : 'Se regresó al precio normal.');
  }

  Future<void> _descuento() async {
    if (_t.renglones.isEmpty) return;
    if (!await autorizar(context, Permiso.descuentos) || !mounted) return _enfocar();
    final sel = _t.seleccion >= 0 && _t.seleccion < _t.renglones.length ? _t.renglones[_t.seleccion] : null;
    final cambio = await pedirDescuento(context, sel, _t.totalCentavos);
    if (cambio == null) return _enfocar();
    setState(() {
      if (cambio.todaLaVenta) {
        for (final r in _t.renglones) {
          r.precioManualCentavos = (r.precioUnitarioCentavos * (1 - cambio.porcentaje / 100)).round();
        }
      } else if (sel != null) {
        sel.precioManualCentavos = cambio.nuevoPrecio ?? (sel.precioUnitarioCentavos * (1 - cambio.porcentaje / 100)).round();
      }
    });
    _enfocar();
  }

  Future<void> _editarRenglon(int i) async {
    final r = _t.renglones[i];
    final c = await pedirCantidad(context, r.descripcion,
        etiqueta: r.producto?.esGranel ?? false ? 'Cantidad (kg / litros)' : 'Cantidad', inicial: r.cantidad);
    if (c == null) return _enfocar();
    if (c <= 0) {
      setState(() => _t.seleccion = i);
      return _borrarSeleccion();
    }
    if (!await _cantidadValida(r.producto, c)) return _enfocar();
    if (!_hayExistencia(r, c)) return _enfocar();
    setState(() => r.cantidad = c);
    _enfocar();
  }

  // ---------------- Tickets ----------------

  /// F6: deja el ticket actual pendiente y pasa al siguiente ticket libre.
  void _nuevoTicket() {
    if (_t.renglones.isEmpty) {
      aviso(context, '${_t.nombre} está libre; úsalo para la siguiente persona.');
      return _enfocar();
    }
    for (var k = 1; k < _tickets.length; k++) {
      final i = (_actual + k) % _tickets.length;
      if (_tickets[i].renglones.isEmpty) {
        setState(() => _actual = i);
        aviso(context, 'Pendiente guardado. Ahora en ${_tickets[i].nombre}.');
        return _enfocar();
      }
    }
    aviso(context, 'Los $maxTickets tickets tienen productos. Cobra o vacía uno.');
    _enfocar();
  }

  /// F5: pasa al siguiente ticket.
  void _siguienteTicket() {
    setState(() => _actual = (_actual + 1) % _tickets.length);
    _enfocar();
  }

  void _vaciar(Ticket t) {
    t.renglones.clear();
    t.cliente = null;
    t.seleccion = -1;
  }

  /// La X del ticket: lo vacía (el lugar se queda).
  Future<void> _cerrarTicket(int i) async {
    final t = _tickets[i];
    if (t.renglones.isEmpty) return _enfocar();
    if (!await confirmar(context, 'Vaciar ticket', '¿Borrar los ${t.renglones.length} artículos de "${t.nombre}"?',
        si: 'Vaciar', peligro: true)) {
      return _enfocar();
    }
    setState(() => _vaciar(t));
    _enfocar();
  }

  Future<void> _elegirCliente() async {
    final c = await elegirCliente(context);
    if (c != null) setState(() => _t.cliente = c.id.isEmpty ? null : c);
    _enfocar();
  }

  // ---------------- Cobro ----------------

  /// Lo que se cobra: el total redondeado a 50 centavos (si está activado).
  int get _totalCobro =>
      repos.ajustes.si(Ajuste.redondeo50) ? redondear50(_t.totalCentavos) : _t.totalCentavos;

  Future<void> _cobrar() async {
    if (_t.renglones.isEmpty || _ocupado) return;
    _fijarVivo();
    final turno = sesion.turno;
    final cajero = sesion.cajero;
    if (turno == null || cajero == null) return;
    _ocupado = true;
    try {
      // Redondeo a 50 centavos: queda como un renglón "Redondeo" en la venta
      // y en el ticket, así el corte y los reportes cuadran.
      final total = _t.totalCentavos;
      final cobro = _totalCobro;
      final renglones = [
        ..._t.renglones,
        if (cobro != total) Renglon(descripcion: 'Redondeo', cantidad: 1, precioNormalCentavos: cobro - total),
      ];
      final r = await cobrar(context, cobro, cliente: _t.cliente, articulos: _t.piezas);
      if (r == null || !mounted) return;
      final venta = await repos.ventas.registrar(
        renglones: renglones,
        pago: r.pago,
        turnoId: turno.id,
        cajeroId: cajero.id,
        cliente: r.cliente,
        notas: r.notas,
      );
      final cobrado = _t;
      setState(() {
        _ultima = venta;
        // El ticket queda vacío, listo para el siguiente cliente.
        _vaciar(cobrado);
      });
      avisarCambio();
      abrirCajonAlCobrar(
          conEfectivo: r.pago.efectivoCentavos != 0 || r.pago.recibidoCentavos > 0 || r.pago.dolaresCentavos > 0);
      if (r.imprimir && mounted) {
        final pdf = await ticketVenta(venta, await repos.ventas.detalle(venta.id));
        if (!mounted) return;
        if (repos.ajustes.texto(Ajuste.impresion) == 'siempre') {
          await imprimir(context, pdf, nombre: 'Ticket ${venta.folio}');
        } else {
          await vistaPrevia(context, pdf, titulo: 'Ticket folio ${venta.folio}');
        }
      }
    } on ErrorNegocio catch (e) {
      if (mounted) aviso(context, e.mensaje);
    } catch (e) {
      if (mounted) avisoError(context, e);
    } finally {
      _ocupado = false;
      _enfocar();
    }
  }

  Future<void> _reimprimir() async {
    final v = _ultima ?? (await repos.ventas.listar(limite: 1)).firstOrNull;
    if (v == null || !mounted) {
      if (mounted) aviso(context, 'Todavía no hay ventas.');
      return;
    }
    final pdf = await ticketVenta(v, await repos.ventas.detalle(v.id), copia: true);
    if (mounted) await vistaPrevia(context, pdf, titulo: 'Ticket folio ${v.folio}');
    _enfocar();
  }

  Future<void> _ventasDelDia() async {
    await mostrarVentasDelDia(context);
    _enfocar();
  }

  Future<void> _verificador() async {
    await verificadorDePrecios(context);
    _enfocar();
  }

  Future<void> _abrirCajon() async {
    if (!await autorizar(context, Permiso.entradasSalidas) || !mounted) return _enfocar();
    final error = await abrirCajon();
    if (error != null && mounted) aviso(context, error);
    _enfocar();
  }

  Future<void> _movimientoCaja(String tipo) async {
    final turno = sesion.turno;
    if (turno == null) return;
    if (!await autorizar(context, Permiso.entradasSalidas) || !mounted) return _enfocar();
    final r = await pedirMovimientoCaja(context, tipo);
    if (r == null) return _enfocar();
    if (!mounted) return;
    final ok = await intentar(context, () => repos.caja.registrarMovimiento(turno.id, tipo, r.$1, r.$2));
    if (ok) {
      // Entrada o salida de efectivo: se abre el cajón para meter o sacar el dinero.
      unawaited(abrirCajonAlCobrar(conEfectivo: true).catchError((_) {}));
    }
    if (ok && mounted) {
      aviso(context, '${tipo == 'entrada' ? 'Entrada' : 'Salida'} de ${formatoPesos(r.$1)} registrada.');
      avisarCambio();
    }
    _enfocar();
  }

  // ---------------- Pantalla ----------------

  @override
  Widget build(BuildContext context) {
    return Row(crossAxisAlignment: CrossAxisAlignment.stretch, children: [
      Expanded(
        child: Padding(
          padding: const EdgeInsets.fromLTRB(22, 6, 18, 10),
          child: Column(crossAxisAlignment: CrossAxisAlignment.stretch, children: [
            _captura(),
            const SizedBox(height: 14),
            Expanded(child: _tabla()),
            const SizedBox(height: 8),
            _atajos(),
          ]),
        ),
      ),
      _panelCobro(),
    ]);
  }

  /// En el encabezado: los tickets abiertos como pestañas.
  Widget _ticketsSegmentados() {
    Widget chip(int i) {
      final t = _tickets[i];
      final activa = i == _actual;
      return Padding(
        padding: const EdgeInsets.only(right: 2),
        child: Material(
          color: activa ? ExEstilo.tarjeta : Colors.transparent,
          elevation: 0,
          borderRadius: BorderRadius.circular(9),
          child: InkWell(
            borderRadius: BorderRadius.circular(9),
            onTap: () {
              setState(() => _actual = i);
              _enfocar();
            },
            child: Container(
              decoration: activa
                  ? BoxDecoration(borderRadius: BorderRadius.circular(9), boxShadow: ExEstilo.sombra)
                  : null,
              padding: EdgeInsets.only(left: 13, right: activa && t.renglones.isNotEmpty ? 4 : 13, top: 7, bottom: 7),
              child: Row(mainAxisSize: MainAxisSize.min, children: [
                Text(t.nombre,
                    style: TextStyle(fontSize: 13, fontWeight: activa ? FontWeight.w700 : FontWeight.w500, color: activa ? ExColor.tinta : ExEstilo.texto2)),
                if (t.renglones.isNotEmpty)
                  Text(' · ${formatoPesos(t.totalCentavos)}',
                      style: TextStyle(fontSize: 13, color: activa ? ExColor.tinta : ExEstilo.texto2)),
                if (activa && t.renglones.isNotEmpty) ...[
                  const SizedBox(width: 4),
                  InkWell(
                    borderRadius: BorderRadius.circular(6),
                    onTap: () => _cerrarTicket(i),
                    child: const Tooltip(
                      message: 'Vaciar ticket',
                      child: Padding(padding: EdgeInsets.all(3), child: Icon(Icons.close_rounded, size: 15, color: ExEstilo.texto2)),
                    ),
                  ),
                ],
              ]),
            ),
          ),
        ),
      );
    }

    return Container(
      padding: const EdgeInsets.all(4),
      decoration: BoxDecoration(color: ExEstilo.suave, borderRadius: BorderRadius.circular(12)),
      child: SingleChildScrollView(
        scrollDirection: Axis.horizontal,
        child: Row(mainAxisSize: MainAxisSize.min, children: [
          for (var i = 0; i < _tickets.length; i++) chip(i),
        ]),
      ),
    );
  }

  Widget _captura() {
    return Container(
      height: 58,
      decoration: BoxDecoration(
        color: ExEstilo.tarjeta,
        borderRadius: BorderRadius.circular(14),
        border: Border.all(color: const Color(0xFFCFCBEA), width: 1.5),
        boxShadow: const [BoxShadow(color: ExEstilo.suave, spreadRadius: 4)],
      ),
      padding: const EdgeInsets.only(left: 16, right: 7),
      child: Row(children: [
        const Icon(Icons.qr_code_scanner_rounded, color: ExEstilo.primario, size: 24),
        const SizedBox(width: 12),

        Expanded(
          child: TextField(
            controller: _codigo,
            focusNode: _focoCodigo,
            autofocus: true,
            style: const TextStyle(fontSize: 19, fontWeight: FontWeight.w500, color: ExColor.tinta),
            decoration: const InputDecoration(
              hintText: 'Escanea o escribe el código del producto…',
              hintStyle: TextStyle(fontSize: 17, color: ExEstilo.texto2, fontWeight: FontWeight.w400),
              border: InputBorder.none,
              enabledBorder: InputBorder.none,
              focusedBorder: InputBorder.none,
              filled: false,
              isDense: true,
            ),
            onSubmitted: _capturar,
          ),
        ),
        InkWell(
          onTap: _buscar,
          borderRadius: BorderRadius.circular(8),
          child: const Padding(
            padding: EdgeInsets.symmetric(horizontal: 10, vertical: 8),
            child: Row(mainAxisSize: MainAxisSize.min, children: [
              Tecla('F10'),
              SizedBox(width: 6),
              Text('buscar por nombre', style: TextStyle(fontSize: 12.5, color: ExEstilo.texto2)),
            ]),
          ),
        ),
        const SizedBox(width: 6),
        SizedBox(
          height: 42,
          child: FilledButton.icon(
            style: FilledButton.styleFrom(
              backgroundColor: ExEstilo.suave,
              foregroundColor: ExEstilo.primarioOscuro,
              side: BorderSide.none,
              padding: const EdgeInsets.symmetric(horizontal: 16),
              shape: RoundedRectangleBorder(borderRadius: BorderRadius.circular(10)),
            ),
            onPressed: () => _capturar(_codigo.text),
            icon: const Icon(Icons.keyboard_return_rounded, size: 18),
            label: const Text('Agregar', style: TextStyle(fontSize: 14, fontWeight: FontWeight.w600)),
          ),
        ),
      ]),
    );
  }

  Widget _tabla() {
    const flex = [2, 8, 3, 2, 3, 2];
    Widget enc(String t, int f, {bool der = false}) => Expanded(
          flex: f,
          child: Text(t,
              textAlign: der ? TextAlign.right : TextAlign.left,
              style: const TextStyle(fontSize: 12, fontWeight: FontWeight.w600, color: ExEstilo.texto2, letterSpacing: 0.4)),
        );
    const num = TextStyle(fontSize: 18, fontFeatures: [FontFeature.tabularFigures()], color: ExColor.tinta);
    return Tarjeta(
      child: Column(children: [
        Container(
          padding: const EdgeInsets.symmetric(horizontal: 20, vertical: 12),
          decoration: const BoxDecoration(border: Border(bottom: BorderSide(color: ExEstilo.linea))),
          child: Row(children: [
            enc('CÓDIGO', flex[0]),
            enc('PRODUCTO', flex[1]),
            enc('PRECIO', flex[2], der: true),
            enc('CANT.', flex[3], der: true),
            enc('IMPORTE', flex[4], der: true),
            enc('EXIST.', flex[5], der: true),
          ]),
        ),
        Expanded(
          child: _t.renglones.isEmpty
              ? Center(
                  child: Column(mainAxisSize: MainAxisSize.min, children: [
                    const Mosaico(Icons.shopping_basket_rounded, tono: Tono.lavanda, tamano: 64),
                    const SizedBox(height: 14),
                    Text('Escanea un producto para empezar', style: ExTexto.titulo(18, color: ExColor.tinta)),
                    const SizedBox(height: 6),
                    const Row(mainAxisSize: MainAxisSize.min, children: [
                      Tecla('F10'),
                      Text('  para buscar por nombre   ·   ', style: TextStyle(color: ExEstilo.texto2)),
                      Tecla('F12'),
                      Text('  para cobrar', style: TextStyle(color: ExEstilo.texto2)),
                    ]),
                  ]),
                )
              : ListView.builder(
                  controller: _scroll,
                  itemCount: _t.renglones.length,
                  itemExtent: _altoRenglon,
                  itemBuilder: (_, i) {
                    final r = _t.renglones[i];
                    final sel = i == _t.seleccion;
                    final dep = r.producto?.departamentoNombre ?? (r.esComun ? 'Artículo común' : 'Sin departamento');
                    final etiquetas = [
                      if (r.conMayoreo) 'mayoreo',
                      if (r.conPromocion) r.promocion!.nombre,
                      if (r.precioManualCentavos != null) 'precio especial',
                    ];
                    return FilaTabla(
                      [
                        (Text(r.codigo, style: num.copyWith(color: ExEstilo.texto2)), flex[0], false),
                        (
                          Row(children: [
                            FotoProducto(r.codigo, tamano: 50, sustituto: AvatarColor(dep, tamano: 42, redondo: false)),
                            const SizedBox(width: 12),
                            Flexible(
                              child: Column(mainAxisAlignment: MainAxisAlignment.center, crossAxisAlignment: CrossAxisAlignment.start, children: [
                                Row(children: [
                                  Flexible(
                                    child: Text(r.descripcion,
                                        overflow: TextOverflow.ellipsis,
                                        style: const TextStyle(fontSize: 18, fontWeight: FontWeight.w600, color: ExColor.tinta)),
                                  ),
                                  for (final e in etiquetas)
                                    Container(
                                      margin: const EdgeInsets.only(left: 6),
                                      padding: const EdgeInsets.symmetric(horizontal: 6, vertical: 1),
                                      decoration: BoxDecoration(color: Tono.verde.fondo, borderRadius: BorderRadius.circular(5)),
                                      child: Text(e, style: TextStyle(fontSize: 11, fontWeight: FontWeight.w600, color: Tono.verde.color)),
                                    ),
                                ]),
                                Text(dep, overflow: TextOverflow.ellipsis, style: const TextStyle(fontSize: 13, color: ExEstilo.texto2)),
                              ]),
                            ),
                          ]),
                          flex[1],
                          false
                        ),
                        (Text(formatoPesos(r.precioUnitarioCentavos), style: num), flex[2], true),
                        (Text((r.producto?.esGranel ?? false) ? r.cantidad.toStringAsFixed(3) : formatoCantidad(r.cantidad), style: num.copyWith(fontWeight: FontWeight.w700)), flex[3], true),
                        (Text(formatoPesos(r.importeCentavos), style: num.copyWith(fontWeight: FontWeight.w700)), flex[4], true),
                        (
                          Text(r.existencia == null ? '—' : formatoCantidad(r.existencia! - r.cantidad),
                              style: num.copyWith(color: r.faltaExistencia ? ExColor.rojo : ExEstilo.texto2)),
                          flex[5],
                          true
                        ),
                      ],
                      seleccionada: sel,
                      color: ExEstilo.tarjeta,
                      onTap: () {
                        setState(() => _t.seleccion = i);
                        _enfocar();
                      },
                      onDoubleTap: () => _editarRenglon(i),
                    );
                  },
                ),
        ),
      ]),
    );
  }

  Widget _atajos() {
    void y(VoidCallback f) {
      f();
      _enfocar();
    }

    return Row(children: [
      Expanded(
        child: Wrap(spacing: 2, runSpacing: 2, children: [
          Atajo('+ / −', 'Cantidad', () => y(() => _sumar(1))),
          Atajo('Supr', 'Quitar', () => y(_borrarSeleccion)),
          Atajo('INS', 'Varios', () => y(_varios)),
          Atajo('Ctrl+P', 'Art. común', () => y(_comun)),
          Atajo('F11', 'Mayoreo renglón', () => y(_mayoreoRenglon)),
          Atajo('Ctrl+M', 'Mayoreo todo', () => y(_mayoreo)),
          Atajo('F7', 'Entrada', () => y(() => _movimientoCaja('entrada'))),
          Atajo('F8', 'Salida', () => y(() => _movimientoCaja('salida'))),
          Atajo('F9', 'Verificador', () => y(_verificador)),
          Atajo('F5', 'Cambiar ticket', () => y(_siguienteTicket)),
          if (repos.ajustes.si(Ajuste.cajonAbrir)) Atajo('Cajón', 'Abrir', () => y(_abrirCajon)),
        ]),
      ),
      const _Reloj(),
    ]);
  }

  /// Foto grande del renglón seleccionado (si tiene). Si no cabe, no se muestra.
  Widget _fotoSeleccion() {
    final i = _t.seleccion;
    final r = i >= 0 && i < _t.renglones.length ? _t.renglones[i] : null;
    if (r == null || r.codigo.isEmpty) return const SizedBox();
    return ValueListenableBuilder<int>(
      valueListenable: Fotos.instancia.cambios,
      builder: (context, _, __) {
        final f = Fotos.instancia.archivo(r.codigo);
        if (f == null) return const SizedBox();
        return LayoutBuilder(builder: (context, c) {
          if (c.maxHeight < 110) return const SizedBox();
          return Padding(
            padding: const EdgeInsets.symmetric(vertical: 12),
            child: Container(
              padding: const EdgeInsets.all(10),
              decoration: BoxDecoration(
                color: Colors.white,
                borderRadius: BorderRadius.circular(14),
                border: Border.all(color: ExEstilo.linea),
              ),
              child: Column(children: [
                Expanded(
                  child: Image.file(f, fit: BoxFit.contain, gaplessPlayback: true, errorBuilder: (_, __, ___) => const SizedBox()),
                ),
                const SizedBox(height: 6),
                Text(r.descripcion,
                    maxLines: 2,
                    textAlign: TextAlign.center,
                    overflow: TextOverflow.ellipsis,
                    style: const TextStyle(fontSize: 13, fontWeight: FontWeight.w600, color: ExColor.tinta)),
              ]),
            ),
          );
        });
      },
    );
  }

  Widget _panelCobro() {
    final pago = _ultima?.pago;
    final pagoCon = pago == null ? 0 : (pago.recibidoCentavos > 0 ? pago.recibidoCentavos : pago.totalCentavos);
    final cambio = pago == null
        ? 0
        : (pago.recibidoCentavos > pago.efectivoCentavos ? pago.recibidoCentavos - pago.efectivoCentavos : (pago.efectivoCentavos < 0 ? -pago.efectivoCentavos : 0));
    final cliente = _t.cliente;
    const num = [FontFeature.tabularFigures()];
    Widget renglon(String a, String b, {Color? color, bool fuerte = false}) => Padding(
          padding: const EdgeInsets.symmetric(vertical: 2),
          child: Row(children: [
            Expanded(child: Text(a, style: const TextStyle(fontSize: 14, color: ExEstilo.texto2))),
            Text(b, style: TextStyle(fontSize: 15, fontWeight: fuerte ? FontWeight.w700 : FontWeight.w600, color: color ?? ExColor.tinta, fontFeatures: num)),
          ]),
        );
    void y(VoidCallback f) {
      f();
      _enfocar();
    }

    return Container(
      width: 340,
      decoration: const BoxDecoration(color: ExEstilo.superficie, border: Border(left: BorderSide(color: ExEstilo.linea))),
      padding: const EdgeInsets.fromLTRB(18, 14, 18, 14),
      child: Column(crossAxisAlignment: CrossAxisAlignment.stretch, children: [
        // Cliente
        Material(
          color: ExEstilo.tarjeta,
          borderRadius: BorderRadius.circular(14),
          child: InkWell(
            borderRadius: BorderRadius.circular(14),
            onTap: () => y(_elegirCliente),
            child: Container(
              padding: const EdgeInsets.all(10),
              decoration: BoxDecoration(borderRadius: BorderRadius.circular(14), border: Border.all(color: ExEstilo.linea)),
              child: Row(children: [
                cliente == null
                    ? const Mosaico(Icons.person_rounded, tono: Tono.coral, tamano: 36)
                    : AvatarColor(cliente.nombre, tamano: 36),
                const SizedBox(width: 12),
                Expanded(
                  child: Column(crossAxisAlignment: CrossAxisAlignment.start, children: [
                    Text(cliente?.nombre ?? 'Público en general',
                        overflow: TextOverflow.ellipsis, style: const TextStyle(fontWeight: FontWeight.w600, fontSize: 14, color: ExColor.tinta)),
                    Text(
                        cliente == null
                            ? 'Asignar cliente para crédito'
                            : 'Debe ${formatoPesos(cliente.saldoCentavos)}${cliente.tieneLimite ? ' · tope ${formatoPesos(cliente.limiteCentavos)}' : ''}',
                        overflow: TextOverflow.ellipsis,
                        style: const TextStyle(fontSize: 12, color: ExEstilo.texto2)),
                  ]),
                ),
                const Icon(Icons.chevron_right_rounded, color: ExEstilo.texto2),
              ]),
            ),
          ),
        ),
        const SizedBox(height: 12),
        // Total
        Container(
          clipBehavior: Clip.antiAlias,
          decoration: BoxDecoration(
            color: ExEstilo.suave,
            borderRadius: BorderRadius.circular(18),
            border: Border.all(color: const Color(0xFFDCD8EF)),
          ),
          child: Stack(children: [
            const Positioned(right: -40, top: -40, child: _Adorno()),
            Padding(
              padding: const EdgeInsets.fromLTRB(20, 16, 20, 16),
              child: Column(crossAxisAlignment: CrossAxisAlignment.stretch, children: [
                renglon('Artículos', formatoCantidad(_t.piezas)),
                if (_t.ahorroCentavos > 0) renglon('Ahorro del cliente', formatoPesos(_t.ahorroCentavos), color: Tono.verde.color),
                Container(height: 1, color: const Color(0xFFD8D4EE), margin: const EdgeInsets.symmetric(vertical: 8)),
                const Text('TOTAL', style: TextStyle(fontSize: 12, fontWeight: FontWeight.w700, letterSpacing: 2, color: ExEstilo.texto2)),
                const SizedBox(height: 4),
                FittedBox(
                  fit: BoxFit.scaleDown,
                  alignment: Alignment.centerLeft,
                  child: Text(formatoPesos(_totalCobro),
                      style: ExTexto.titulo(52, color: ExEstilo.primarioOscuro, peso: FontWeight.w600).copyWith(fontFeatures: num, letterSpacing: -1.2)),
                ),
              ]),
            ),
          ]),
        ),
        const SizedBox(height: 12),
        // Cobrar
        SizedBox(
          height: 64,
          child: FilledButton(
            style: FilledButton.styleFrom(
              backgroundColor: ExEstilo.primario,
              foregroundColor: Colors.white,
              disabledBackgroundColor: const Color(0xFFB9B6D6),
              disabledForegroundColor: Colors.white,
              side: BorderSide.none,
              elevation: 3,
              shadowColor: ExEstilo.primario.withOpacity(0.35),
              shape: RoundedRectangleBorder(borderRadius: BorderRadius.circular(16)),
            ),
            onPressed: _t.renglones.isEmpty ? null : _cobrar,
            child: Row(mainAxisAlignment: MainAxisAlignment.center, children: [
              const Icon(Icons.payments_rounded, size: 26),
              const SizedBox(width: 12),
              const Text('Cobrar', style: TextStyle(fontSize: 20, fontWeight: FontWeight.w700)),
              const SizedBox(width: 12),
              Container(
                padding: const EdgeInsets.symmetric(horizontal: 8, vertical: 3),
                decoration: BoxDecoration(color: Colors.white.withOpacity(0.18), borderRadius: BorderRadius.circular(6)),
                child: const Text('F12', style: TextStyle(fontSize: 13, fontWeight: FontWeight.w700)),
              ),
            ]),
          ),
        ),
        const SizedBox(height: 12),
        // Último cobro: grande y siempre a la vista, como en el sistema anterior.
        Container(
          padding: const EdgeInsets.fromLTRB(16, 12, 16, 12),
          decoration: BoxDecoration(
            color: _ultima == null ? ExEstilo.tarjeta : const Color(0xFFEAF4EE),
            borderRadius: BorderRadius.circular(14),
            border: Border.all(color: _ultima == null ? ExEstilo.linea : const Color(0xFFB9D9C5)),
          ),
          child: Column(crossAxisAlignment: CrossAxisAlignment.stretch, children: [
            Row(children: [
              Text(_ultima == null ? 'ÚLTIMO COBRO' : 'ÚLTIMO COBRO · FOLIO ${_ultima!.folio}',
                  style: const TextStyle(fontSize: 12, fontWeight: FontWeight.w800, letterSpacing: 0.5, color: ExEstilo.texto2)),
              const Spacer(),
              if (_ultima != null)
                Text(pago!.descripcion, style: const TextStyle(fontSize: 12, fontWeight: FontWeight.w600, color: ExEstilo.texto2)),
            ]),
            const SizedBox(height: 8),
            Row(children: [
              const Expanded(child: Text('Total', style: TextStyle(fontSize: 16, color: ExEstilo.texto2))),
              Text(formatoPesos(_ultima?.totalCentavos ?? 0),
                  style: const TextStyle(fontSize: 20, fontWeight: FontWeight.w700, color: ExColor.tinta, fontFeatures: num)),
            ]),
            const SizedBox(height: 2),
            Row(children: [
              const Expanded(child: Text('Pagó con', style: TextStyle(fontSize: 16, color: ExEstilo.texto2))),
              Text(formatoPesos(pagoCon),
                  style: const TextStyle(fontSize: 20, fontWeight: FontWeight.w700, color: ExColor.tinta, fontFeatures: num)),
            ]),
            const Divider(height: 14),
            Row(crossAxisAlignment: CrossAxisAlignment.end, children: [
              const Expanded(child: Text('Su cambio', style: TextStyle(fontSize: 18, fontWeight: FontWeight.w700, color: ExColor.tinta))),
              Text(formatoPesos(cambio),
                  style: TextStyle(
                      fontSize: 34, fontWeight: FontWeight.w800, height: 1.05,
                      color: cambio > 0 ? const Color(0xFF2F6B47) : ExColor.tinta, fontFeatures: num)),
            ]),
          ]),
        ),
        // Foto del producto seleccionado, en el espacio libre.
        Expanded(child: _fotoSeleccion()),
        // Acciones
        Row(children: [
          Expanded(child: BotonAccion(icono: Icons.print_rounded, texto: 'Reimprimir último ticket', tecla: 'Ctrl+R', tono: Tono.azul, onTap: () => y(_reimprimir))),
          const SizedBox(width: 8),
          Expanded(
              child: BotonAccion(
                  icono: Icons.receipt_long_rounded, texto: 'Ventas del día y devoluciones', tecla: 'Ctrl+B', tono: Tono.rosa, onTap: () => y(_ventasDelDia))),
        ]),
        const SizedBox(height: 8),
        Row(children: [
          Expanded(child: BotonAccion(icono: Icons.schedule_rounded, texto: 'Dejar pendiente', tecla: 'F6', tono: Tono.ambar, onTap: () => y(_nuevoTicket))),
          const SizedBox(width: 8),
          Expanded(child: BotonAccion(icono: Icons.percent_rounded, texto: 'Descuento', tecla: 'Ctrl+D', tono: Tono.verde, onTap: () => y(_descuento))),
        ]),
      ]),
    );
  }
}

/// Detalle de la tarjeta del total: círculos y el punto coral de la marca.
class _Adorno extends StatelessWidget {
  const _Adorno();

  @override
  Widget build(BuildContext context) => SizedBox(
        width: 150,
        height: 150,
        child: Stack(children: [
          Container(decoration: BoxDecoration(shape: BoxShape.circle, border: Border.all(color: const Color(0xFFDCD8EF), width: 1.5))),
          Center(
            child: Container(
              width: 100,
              height: 100,
              decoration: BoxDecoration(shape: BoxShape.circle, border: Border.all(color: const Color(0xFFDCD8EF), width: 1.5)),
            ),
          ),
          Positioned(
            right: 25,
            bottom: 25,
            child: Container(width: 14, height: 14, decoration: BoxDecoration(shape: BoxShape.circle, color: ExColor.acento.withOpacity(0.6))),
          ),
        ]),
      );
}

/// Abajo a la derecha: versión, fecha y hora.
class _Reloj extends StatefulWidget {
  const _Reloj();

  @override
  State<_Reloj> createState() => _RelojState();
}

class _RelojState extends State<_Reloj> {
  Timer? _t;

  @override
  void initState() {
    super.initState();
    _t = Timer.periodic(const Duration(seconds: 20), (_) {
      if (mounted) setState(() {});
    });
  }

  @override
  void dispose() {
    _t?.cancel();
    super.dispose();
  }

  static const _meses = ['Ene', 'Feb', 'Mar', 'Abr', 'May', 'Jun', 'Jul', 'Ago', 'Sep', 'Oct', 'Nov', 'Dic'];

  @override
  Widget build(BuildContext context) {
    final a = DateTime.now();
    final h = a.hour % 12 == 0 ? 12 : a.hour % 12;
    final hora = '$h:${a.minute.toString().padLeft(2, '0')} ${a.hour < 12 ? 'am' : 'pm'}';
    return Row(mainAxisSize: MainAxisSize.min, children: [
      Text('exBel venta $versionExBel', style: const TextStyle(color: ExColor.texto2, fontSize: 12)),
      const SizedBox(width: 18),
      Text('${a.day} - ${_meses[a.month - 1]}   $hora', style: ExTexto.titulo(18, color: ExColor.texto2, peso: FontWeight.w500)),
    ]);
  }
}
