import 'package:flutter/foundation.dart';
import 'package:flutter/material.dart';

import '../../core/bascula.dart';
import '../../core/formato.dart';
import '../../data/ajustes_repo.dart';
import '../../data/repos.dart';
import '../../models/modelos.dart';
import '../comun/dialogos.dart';
import '../comun/ex_ui.dart';
import '../comun/ex_widgets.dart';
import '../sesion.dart';
import '../zoom.dart';
import '../tema/tema.dart';

/// true si la última cantidad de [pedirGranel] vino de la báscula (sin teclear).
bool granelDesdeBascula = false;

/// Granel: cantidad (0.250 = 250 g) o importe ($20 de jamón).
Future<double?> pedirGranel(BuildContext context, Producto p) {
  return showDialog<double>(context: context, builder: (_) => _Granel(p));
}

class _Granel extends StatefulWidget {
  const _Granel(this.p);
  final Producto p;

  @override
  State<_Granel> createState() => _GranelState();
}

class _GranelState extends State<_Granel> {
  final _cant = TextEditingController();
  final _imp = TextEditingController();
  final _bascula = configBascula(repos.ajustes);
  final _lector = LectorBascula.instancia;

  /// Mientras el cajero no escriba, la cantidad sigue a la báscula.
  bool _siguePeso = true;

  @override
  void initState() {
    super.initState();
    _cant.addListener(() {
      if (mounted) setState(() {});
    });
    final b = _bascula;
    if (b != null) {
      _lector.peso.addListener(_nuevoPeso);
      _lector.usar(b);
      _nuevoPeso();
    }
  }

  /// Peso de la báscula cuando se escribió a mano.
  double? _pesoAlEscribir;

  void _aMano() {
    if (!_siguePeso) return;
    setState(() {
      _siguePeso = false;
      _pesoAlEscribir = _lector.peso.value;
    });
  }

  void _nuevoPeso() {
    final v = _lector.peso.value;
    if (v == null || !mounted) return;
    // Se escribió a mano, pero se puso o se quitó producto de la báscula
    // (cambió más de 5 g): vuelve a seguir a la báscula.
    if (!_siguePeso) {
      final antes = _pesoAlEscribir ?? 0;
      if ((v - antes).abs() <= 0.005 || v < 0.010) return;
      setState(() => _siguePeso = true);
    }
    // Siempre con 3 decimales, igual que la báscula (0.210, no 0.21).
    _cant.text = v <= 0 ? '' : v.toStringAsFixed(3);
    _cant.selection = TextSelection.collapsed(offset: _cant.text.length);
    _desdeCantidad(_cant.text);
  }

  @override
  void dispose() {
    if (_bascula != null) {
      _lector.peso.removeListener(_nuevoPeso);
      _lector.soltar();
    }
    _cant.dispose();
    _imp.dispose();
    super.dispose();
  }

  void _desdeCantidad(String v) {
    final c = leerCantidad(v);
    _imp.text = c == null ? '' : (calcularImporte(c, widget.p.precioCentavos) / 100).toStringAsFixed(2);
  }

  void _desdeImporte(String v) {
    final i = leerPesos(v);
    if (i == null || widget.p.precioCentavos <= 0) {
      _cant.text = '';
      return;
    }
    _cant.text = ((i / widget.p.precioCentavos * 1000).round() / 1000).toStringAsFixed(3);
  }

  bool _cerrado = false;

  /// Enter / Agregar. Si la báscula todavía no manda el peso (se está
  /// conectando o el producto apenas se puso), espera hasta 3 segundos en
  /// lugar de cerrar sin agregar nada.
  Future<void> _aceptar() async {
    if (_cerrado) return;
    var c = leerCantidad(_cant.text);
    // Cantidad tocada a mano por accidente (difiere menos de 10 g de lo que
    // marca la báscula, p. ej. se borró un dígito): se usa la báscula.
    final enBascula = _lector.peso.value;
    if (_bascula != null && !_siguePeso && c != null && enBascula != null && enBascula >= 0.010 &&
        (c - enBascula).abs() > 0.0005 && (c - enBascula).abs() < 0.010) {
      c = enBascula;
      _siguePeso = true;
    }
    if ((c == null || c <= 0) && _bascula != null && _siguePeso) {
      _cerrado = true;
      for (var i = 0; i < 30 && mounted; i++) {
        final v = _lector.peso.value;
        if (v != null && v >= 0.010) {
          c = v;
          break;
        }
        await Future<void>.delayed(const Duration(milliseconds: 100));
      }
      _cerrado = false;
      if (!mounted) return;
    }
    if (c == null || c <= 0) {
      aviso(context, _bascula != null ? 'La báscula no marca peso. Pon el producto o escribe la cantidad.' : 'Escribe la cantidad o el importe.');
      return;
    }
    _cerrado = true;
    granelDesdeBascula = _bascula != null && _siguePeso;
    Navigator.pop(context, c);
  }

  @override
  Widget build(BuildContext context) {
    return AlertDialog(
      title: Text(widget.p.descripcion),
      content: SizedBox(
        width: 440,
        child: Column(mainAxisSize: MainAxisSize.min, crossAxisAlignment: CrossAxisAlignment.stretch, children: [
          Text('Precio: ${formatoPesos(widget.p.precioCentavos)} por kilo / litro',
              style: const TextStyle(color: ExColor.texto2)),
          const SizedBox(height: 16),
          if (_bascula != null) ...[
            _PesoEnVivo(lector: _lector, siguiendo: _siguePeso, manual: leerCantidad(_cant.text), onVolver: () {
              setState(() => _siguePeso = true);
              _nuevoPeso();
            }),
            const SizedBox(height: 14),
          ],
          CampoNumero(
              controller: _cant,
              etiqueta: 'Cantidad (kg)',
              ayuda: _bascula != null ? 'Se llena con la báscula. Enter para agregar.' : 'Ej. 0.250 = 250 gramos',
              autofocus: true,
              onChanged: (v) {
                _aMano();
                _desdeCantidad(v);
              },
              onSubmitted: (_) => _aceptar()),
          const SizedBox(height: 14),
          CampoNumero(
              controller: _imp,
              etiqueta: 'O importe (\$)',
              ayuda: 'Ej. 20 = veinte pesos',
              onChanged: (v) {
                _aMano();
                _desdeImporte(v);
              },
              onSubmitted: (_) => _aceptar()),
        ]),
      ),
      actions: [
        TextButton(onPressed: () => Navigator.pop(context), child: const Text('Cancelar')),
        FilledButton(onPressed: _aceptar, child: const Text('Agregar')),
      ],
    );
  }
}

/// Peso que marca la báscula en este momento.
class _PesoEnVivo extends StatelessWidget {
  const _PesoEnVivo({required this.lector, required this.siguiendo, required this.onVolver, this.manual});
  final LectorBascula lector;
  final bool siguiendo;

  /// Cantidad escrita a mano (para avisar si no coincide con la báscula).
  final double? manual;
  final VoidCallback onVolver;

  @override
  Widget build(BuildContext context) {
    return Container(
      padding: const EdgeInsets.symmetric(horizontal: 16, vertical: 10),
      decoration: BoxDecoration(
        color: ExColor.concreto,
        borderRadius: BorderRadius.circular(10),
        border: Border.all(color: ExColor.borde, width: 1.2),
      ),
      child: Row(children: [
        const Icon(Icons.scale_outlined, color: ExColor.indigo, size: 30),
        const SizedBox(width: 12),
        Expanded(
          child: ValueListenableBuilder2(
            a: lector.peso,
            b: lector.estado,
            builder: (peso, estado) => Column(crossAxisAlignment: CrossAxisAlignment.start, children: [
              Text(peso == null ? '— kg' : '${peso.toStringAsFixed(3)} kg', style: ExTexto.mono(30, color: ExColor.tinta)),
              Builder(builder: (_) {
                final distinta = !siguiendo && peso != null && peso >= 0.010 && (manual == null || (manual! - peso).abs() > 0.0005);
                final texto = estado.isNotEmpty
                    ? estado
                    : siguiendo
                        ? 'Báscula'
                        : distinta
                            ? 'Escrita a mano: NO coincide con la báscula'
                            : 'Cantidad escrita a mano';
                final rojo = estado.isNotEmpty || distinta;
                return Text(texto,
                    style: TextStyle(color: rojo ? ExColor.rojo : ExColor.texto2, fontSize: rojo ? 14 : 13, fontWeight: rojo ? FontWeight.w700 : null));
              }),
            ]),
          ),
        ),
        if (!siguiendo) FilledButton.tonal(onPressed: onVolver, child: const Text('Usar báscula')),
      ]),
    );
  }
}

class ValueListenableBuilder2<A, B> extends StatelessWidget {
  const ValueListenableBuilder2({super.key, required this.a, required this.b, required this.builder});
  final ValueListenable<A> a;
  final ValueListenable<B> b;
  final Widget Function(A a, B b) builder;

  @override
  Widget build(BuildContext context) => ValueListenableBuilder<A>(
        valueListenable: a,
        builder: (_, va, __) => ValueListenableBuilder<B>(valueListenable: b, builder: (_, vb, __) => builder(va, vb)),
      );
}

/// Ctrl+P: artículo que no está en el catálogo.
Future<Renglon?> pedirArticuloComun(BuildContext context) {
  return showDialog<Renglon>(context: context, builder: (_) => const _Comun());
}

class _Comun extends StatefulWidget {
  const _Comun();

  @override
  State<_Comun> createState() => _ComunState();
}

class _ComunState extends State<_Comun> {
  final _desc = TextEditingController();
  final _precio = TextEditingController();
  final _cant = TextEditingController(text: '1');

  @override
  void dispose() {
    _desc.dispose();
    _precio.dispose();
    _cant.dispose();
    super.dispose();
  }

  void _aceptar() {
    final precio = leerPesos(_precio.text);
    final cant = leerCantidad(_cant.text);
    if (_desc.text.trim().isEmpty || precio == null || precio <= 0 || cant == null || cant <= 0) {
      aviso(context, 'Escribe la descripción, el precio y la cantidad.');
      return;
    }
    Navigator.pop(context, Renglon(descripcion: _desc.text.trim(), cantidad: cant, precioNormalCentavos: precio));
  }

  @override
  Widget build(BuildContext context) {
    return AlertDialog(
      title: const Text('Artículo común'),
      content: SizedBox(
        width: 460,
        child: Column(mainAxisSize: MainAxisSize.min, children: [
          TextField(
              controller: _desc,
              autofocus: true,
              textCapitalization: TextCapitalization.sentences,
              decoration: const InputDecoration(labelText: 'Descripción')),
          const SizedBox(height: 14),
          Row(children: [
            // Enter en Cantidad pasa a Precio; Enter en Precio agrega.
            Expanded(child: CampoNumero(controller: _cant, etiqueta: 'Cantidad')),
            const SizedBox(width: 12),
            Expanded(child: CampoNumero(controller: _precio, etiqueta: 'Precio (\$)', onSubmitted: (_) => _aceptar())),
          ]),
        ]),
      ),
      actions: [
        TextButton(onPressed: () => Navigator.pop(context), child: const Text('Cancelar')),
        FilledButton(onPressed: _aceptar, child: const Text('Agregar')),
      ],
    );
  }
}

class CambioPrecio {
  CambioPrecio({this.porcentaje = 0, this.nuevoPrecio, this.todaLaVenta = false});
  final double porcentaje;
  final int? nuevoPrecio;
  final bool todaLaVenta;
}

/// Ctrl+D: descuento al artículo seleccionado (por % o precio nuevo) o a
/// toda la venta.
Future<CambioPrecio?> pedirDescuento(BuildContext context, Renglon? r, int totalCentavos) {
  return showDialog<CambioPrecio>(context: context, builder: (_) => _Descuento(r, totalCentavos));
}

class _Descuento extends StatefulWidget {
  const _Descuento(this.r, this.total);
  final Renglon? r;
  final int total;

  @override
  State<_Descuento> createState() => _DescuentoState();
}

class _DescuentoState extends State<_Descuento> {
  late bool _toda = widget.r == null;
  bool _porPrecio = false;
  final _valor = TextEditingController();

  @override
  void dispose() {
    _valor.dispose();
    super.dispose();
  }

  void _aceptar() {
    if (_porPrecio && !_toda) {
      final p = leerPesos(_valor.text);
      if (p == null || p < 0) return aviso(context, 'Escribe el precio nuevo.');
      Navigator.pop(context, CambioPrecio(nuevoPrecio: p));
    } else {
      final pc = leerCantidad(_valor.text);
      if (pc == null || pc <= 0 || pc > 100) return aviso(context, 'Escribe un porcentaje entre 1 y 100.');
      Navigator.pop(context, CambioPrecio(porcentaje: pc, todaLaVenta: _toda));
    }
  }

  @override
  Widget build(BuildContext context) {
    final r = widget.r;
    return AlertDialog(
      title: const Text('Descuento'),
      content: SizedBox(
        width: 460,
        child: Column(mainAxisSize: MainAxisSize.min, crossAxisAlignment: CrossAxisAlignment.stretch, children: [
          SegmentedButton<bool>(
            segments: [
              ButtonSegment(value: false, label: Text(r == null ? 'Artículo' : 'Solo "${r.descripcion}"'), enabled: r != null),
              const ButtonSegment(value: true, label: Text('Toda la venta')),
            ],
            selected: {_toda},
            onSelectionChanged: (s) => setState(() => _toda = s.first),
          ),
          const SizedBox(height: 14),
          if (!_toda)
            SegmentedButton<bool>(
              segments: const [
                ButtonSegment(value: false, label: Text('Porcentaje')),
                ButtonSegment(value: true, label: Text('Precio nuevo')),
              ],
              selected: {_porPrecio},
              onSelectionChanged: (s) => setState(() => _porPrecio = s.first),
            ),
          const SizedBox(height: 14),
          CampoNumero(
            controller: _valor,
            autofocus: true,
            etiqueta: _porPrecio && !_toda ? 'Precio nuevo por unidad (\$)' : 'Descuento (%)',
            ayuda: _toda
                ? 'Total actual: ${formatoPesos(widget.total)}'
                : (r == null ? null : 'Precio actual: ${formatoPesos(r.precioUnitarioCentavos)}'),
            onSubmitted: (_) => _aceptar(),
          ),
        ]),
      ),
      actions: [
        TextButton(onPressed: () => Navigator.pop(context), child: const Text('Cancelar')),
        FilledButton(onPressed: _aceptar, child: const Text('Aplicar')),
      ],
    );
  }
}

/// F9: verificador de precios.
Future<void> verificadorDePrecios(BuildContext context) {
  return showDialog<void>(context: context, builder: (_) => const _Verificador());
}

class _Verificador extends StatefulWidget {
  const _Verificador();

  @override
  State<_Verificador> createState() => _VerificadorState();
}

class _VerificadorState extends State<_Verificador> {
  final _c = TextEditingController();
  final _foco = FocusNode();
  Producto? _p;
  Promocion? _promo;
  bool _noEncontrado = false;

  @override
  void dispose() {
    _c.dispose();
    _foco.dispose();
    super.dispose();
  }

  Future<void> _ver(String codigo) async {
    var p = await repos.productos.porCodigo(codigo);
    if (p == null && codigo.trim().isNotEmpty) {
      final l = await repos.productos.buscar(codigo, limite: 1);
      p = l.firstOrNull;
    }
    final promo = p == null ? null : await repos.productos.promocionDe(p.id);
    if (!mounted) return;
    setState(() {
      _p = p;
      _promo = promo;
      _noEncontrado = p == null;
    });
    _c.clear();
    _foco.requestFocus();
  }

  @override
  Widget build(BuildContext context) {
    final p = _p;
    return Dialog(
      child: SizedBox(
        width: 620,
        child: Padding(
          padding: const EdgeInsets.all(28),
          child: Column(mainAxisSize: MainAxisSize.min, crossAxisAlignment: CrossAxisAlignment.stretch, children: [
            Text('Verificador de precios', style: ExTexto.titulo(22)),
            const SizedBox(height: 16),
            ExBuscador(controller: _c, focusNode: _foco, autofocus: true, hint: 'Escanea el producto', onSubmitted: _ver),
            const SizedBox(height: 24),
            if (_noEncontrado) const Text('Producto no encontrado', style: TextStyle(color: ExColor.rojo, fontSize: 18)),
            if (p != null) ...[
              Text(p.descripcion, style: ExTexto.titulo(26)),
              const SizedBox(height: 8),
              Text(formatoPesos(p.precioCentavos), style: ExTexto.titulo(64, color: ExColor.indigo)),
              if (p.esGranel) const Text('por kilo / litro', style: TextStyle(color: ExColor.texto2)),
              if (p.tieneMayoreo)
                Text('Mayoreo: ${formatoPesos(p.mayoreoCentavos)}'
                    '${p.mayoreoDesde > 0 ? ' desde ${formatoCantidad(p.mayoreoDesde)} piezas' : ''}',
                    style: const TextStyle(fontSize: 16)),
              if (_promo != null)
                Text('Promoción: ${_promo!.nombre}', style: const TextStyle(fontSize: 16, color: ExColor.verde)),
              if (p.usaInventario)
                Text('Existencia: ${formatoCantidad(p.existencia)}', style: const TextStyle(color: ExColor.texto2)),
            ],
            const SizedBox(height: 16),
            Align(
                alignment: Alignment.centerRight,
                child: TextButton(onPressed: () => Navigator.pop(context), child: const Text('Cerrar (Esc)'))),
          ]),
        ),
      ),
    );
  }
}

/// F7 / F8: entrada o salida de efectivo. Regresa (monto, concepto).
Future<(int, String)?> pedirMovimientoCaja(BuildContext context, String tipo) {
  return showDialog<(int, String)>(context: context, builder: (_) => _MovCaja(tipo));
}

class _MovCaja extends StatefulWidget {
  const _MovCaja(this.tipo);
  final String tipo;

  @override
  State<_MovCaja> createState() => _MovCajaState();
}

class _MovCajaState extends State<_MovCaja> {
  final _monto = TextEditingController();
  final _concepto = TextEditingController();

  /// Efectivo que hay en la caja ahora (lo que se espera en el corte).
  int? _enCaja;
  List<MovimientoCaja> _movs = [];

  @override
  void initState() {
    super.initState();
    _monto.addListener(() => setState(() {}));
    _cargar();
  }

  Future<void> _cargar() async {
    final t = sesion.turno;
    if (t == null) return;
    try {
      final c = await repos.caja.corteTurno(t.id);
      final m = await repos.caja.movimientosCaja([t.id]);
      if (mounted) {
        setState(() {
          _enCaja = c.esperadoCentavos;
          _movs = m;
        });
      }
    } catch (_) {}
  }

  /// Cancela una entrada o salida ya guardada (pide confirmación).
  Future<void> _cancelar(MovimientoCaja m) async {
    final entrada = m.tipo == 'entrada';
    if (!await confirmar(context, entrada ? 'Cancelar entrada' : 'Cancelar salida',
        '¿Cancelar ${entrada ? 'la entrada' : 'la salida'} de ${formatoPesos(m.montoCentavos)}'
        '${m.concepto.isEmpty ? '' : ' (${m.concepto})'}? Ya no contará en la caja.',
        si: 'Cancelar ${entrada ? 'entrada' : 'salida'}', peligro: true)) {
      return;
    }
    if (!mounted || !await autorizar(context, Permiso.cancelar) || !mounted) return;
    await repos.caja.cancelarMovimiento(m.id);
    avisarCambio();
    await _cargar();
    if (mounted) aviso(context, '${entrada ? 'Entrada' : 'Salida'} cancelada.');
  }

  @override
  void dispose() {
    _monto.dispose();
    _concepto.dispose();
    super.dispose();
  }

  void _aceptar() {
    final m = leerPesos(_monto.text);
    if (m == null || m <= 0) return aviso(context, 'Escribe la cantidad.');
    Navigator.pop(context, (m, _concepto.text.trim()));
  }

  Widget _fondos(bool entrada) => Container(
        margin: const EdgeInsets.only(bottom: 14),
        padding: const EdgeInsets.symmetric(horizontal: 14, vertical: 10),
        decoration: BoxDecoration(color: Tono.azul.fondo, borderRadius: BorderRadius.circular(12)),
        child: Row(children: [
          Icon(Icons.account_balance_wallet_outlined, color: Tono.azul.color),
          const SizedBox(width: 10),
          const Expanded(child: Text('Efectivo en caja', style: TextStyle(fontWeight: FontWeight.w600))),
          Text(formatoPesos(_enCaja!), style: ExTexto.mono(18).copyWith(fontWeight: FontWeight.w800, color: Tono.azul.color)),
        ]),
      );

  Widget _quedara(bool entrada) {
    final m = leerPesos(_monto.text) ?? 0;
    final queda = _enCaja! + (entrada ? m : -m);
    final falta = !entrada && queda < 0;
    final color = falta ? ExColor.rojo : ExColor.verde;
    return Padding(
      padding: const EdgeInsets.only(top: 10),
      child: Row(children: [
        Expanded(
          child: Text(falta ? 'No alcanza el efectivo en caja' : (entrada ? 'Habrá en caja' : 'Quedará en caja'),
              style: TextStyle(fontWeight: FontWeight.w700, color: falta ? ExColor.rojo : null)),
        ),
        Text(formatoPesos(queda), style: ExTexto.mono(20).copyWith(fontWeight: FontWeight.w800, color: color)),
      ]),
    );
  }

  @override
  Widget build(BuildContext context) {
    final entrada = widget.tipo == 'entrada';
    return AlertDialog(
      title: Text(entrada ? 'Entrada de efectivo' : 'Salida de efectivo'),
      content: SizedBox(
        width: 440,
        child: Column(mainAxisSize: MainAxisSize.min, crossAxisAlignment: CrossAxisAlignment.stretch, children: [
          if (_enCaja != null) _fondos(entrada),
          CampoNumero(controller: _monto, etiqueta: 'Cantidad (\$)', autofocus: true),
          if (_enCaja != null) _quedara(entrada),
          const SizedBox(height: 14),
          TextField(
            controller: _concepto,
            decoration: InputDecoration(
                labelText: entrada ? 'Comentarios' : 'Razón o proveedor', hintText: entrada ? 'Ej. cambio, morralla' : 'Ej. pago al proveedor de refrescos'),
            onSubmitted: (_) => _aceptar(),
          ),
          const SizedBox(height: 16),
          Text(entrada ? 'Entradas de este turno' : 'Salidas de este turno', style: const TextStyle(fontWeight: FontWeight.w700)),
          Builder(builder: (_) {
            final l = _movs.where((m) => m.tipo == widget.tipo).toList();
            if (l.isEmpty) return const Padding(padding: EdgeInsets.all(8), child: Text('- Ninguna -', style: TextStyle(color: ExColor.texto2)));
            return ConstrainedBox(
              constraints: const BoxConstraints(maxHeight: 220),
              child: ListView(shrinkWrap: true, children: [
                for (final m in l)
                  ListTile(
                    dense: true,
                    title: Text(m.concepto.isEmpty ? '(sin concepto)' : m.concepto,
                        style: m.cancelado ? const TextStyle(decoration: TextDecoration.lineThrough, color: ExColor.texto2) : null),
                    subtitle: Text('${formatoFechaHora(m.fecha)}${m.cancelado ? ' · CANCELADA' : ''}'),
                    trailing: Row(mainAxisSize: MainAxisSize.min, children: [
                      Text(formatoPesos(m.montoCentavos),
                          style: ExTexto.mono(14, color: m.cancelado ? ExColor.texto2 : null)),
                      const SizedBox(width: 6),
                      if (!m.cancelado)
                        IconButton(
                          tooltip: 'Cancelar ${widget.tipo}',
                          icon: const Icon(Icons.cancel_outlined, color: ExColor.rojo),
                          onPressed: () => _cancelar(m),
                        )
                      else
                        const SizedBox(width: 40),
                    ]),
                  ),
              ]),
            );
          }),
        ]),
      ),
      actions: [
        TextButton(onPressed: () => Navigator.pop(context), child: const Text('Cancelar')),
        FilledButton(onPressed: _aceptar, child: const Text('Guardar')),
      ],
    );
  }
}

/// Elige un cliente. Un cliente con id vacío significa "quitar cliente".
Future<Cliente?> elegirCliente(BuildContext context) {
  return showDialog<Cliente>(context: context, builder: (_) => const _ElegirCliente());
}

class _ElegirCliente extends StatefulWidget {
  const _ElegirCliente();

  @override
  State<_ElegirCliente> createState() => _ElegirClienteState();
}

class _ElegirClienteState extends State<_ElegirCliente> {
  final _c = TextEditingController();
  List<Cliente> _lista = [];

  @override
  void initState() {
    super.initState();
    _buscar();
  }

  @override
  void dispose() {
    _c.dispose();
    super.dispose();
  }

  Future<void> _buscar() async {
    final l = await repos.clientes.buscar(_c.text);
    if (mounted) {
      setState(() {
        _lista = l;
        _sel = 0;
      });
    }
  }

  int _sel = 0;
  final _claveSel = GlobalKey();

  void _mover(int d) {
    if (_lista.isEmpty) return;
    setState(() => _sel = (_sel + d).clamp(0, _lista.length - 1));
    verFila(_claveSel, bajando: d > 0);
  }

  @override
  Widget build(BuildContext context) {
    return Dialog(
      clipBehavior: Clip.antiAlias,
      child: SizedBox(
        width: anchoDialogo(context, 640),
        height: altoDialogo(context, 560),
        child: Column(children: [
          Padding(
            padding: const EdgeInsets.all(20),
            child: ExBuscador(
              controller: _c,
              autofocus: true,
              hint: 'Buscar cliente por nombre, teléfono o número',
              onChanged: (_) => _buscar(),
              onFlecha: _mover,
              onSubmitted: (_) {
                if (_lista.isNotEmpty) Navigator.pop(context, _lista[_sel.clamp(0, _lista.length - 1)]);
              },
            ),
          ),
          Expanded(
            child: ListView.separated(
              itemCount: _lista.length,
              separatorBuilder: (_, __) => const Divider(),
              itemBuilder: (_, i) {
                final c = _lista[i];
                return ListTile(
                  key: i == _sel ? _claveSel : null,
                  selected: i == _sel,
                  selectedTileColor: const Color(0xFFF0EEF9),
                  leading: ExAvatar(c.nombre),
                  title: Text(c.nombre),
                  subtitle: Text([
                    'No. ${c.numero}',
                    if (c.telefono.isNotEmpty) c.telefono,
                    if (c.tieneLimite) 'Límite ${formatoPesos(c.limiteCentavos)}',
                  ].join(' · ')),
                  trailing: Text(formatoPesos(c.saldoCentavos),
                      style: ExTexto.mono(14, color: c.saldoCentavos > 0 ? ExColor.rojo : ExColor.texto2)),
                  onTap: () => Navigator.pop(context, c),
                );
              },
            ),
          ),
          Padding(
            padding: const EdgeInsets.all(16),
            child: Row(children: [
              TextButton(
                onPressed: () => Navigator.pop(context, Cliente(id: '', nombre: '')),
                child: const Text('Quitar cliente (público en general)'),
              ),
              const Spacer(),
              TextButton(onPressed: () => Navigator.pop(context), child: const Text('Cerrar')),
            ]),
          ),
        ]),
      ),
    );
  }
}
