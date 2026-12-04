import 'package:flutter/material.dart';

import '../../core/formato.dart';
import '../../core/ids.dart';
import '../../core/tickets.dart';
import '../../data/clientes_repo.dart';
import '../../data/ajustes_repo.dart';
import '../../data/repos.dart';
import '../../models/modelos.dart';
import '../comun/csv.dart';
import '../comun/dialogos.dart';
import '../comun/enter_avanza.dart';
import '../comun/importar_dialogo.dart';
import '../comun/ex_ui.dart';
import '../comun/ex_widgets.dart';
import '../comun/impresion.dart';
import '../sesion.dart';
import '../tema/tema.dart';
import '../ventas/ventas_dia.dart';

/// El buscador universal (F10) pide abrir un cliente aquí.
final clienteParaAbrir = ValueNotifier<String?>(null);

/// F2: clientes y crédito.
class ClientesPage extends StatefulWidget {
  const ClientesPage({super.key});

  @override
  State<ClientesPage> createState() => _ClientesPageState();
}

class _ClientesPageState extends State<ClientesPage> {
  final _buscar = TextEditingController();
  List<Cliente> _lista = [];
  bool _soloAdeudo = false;
  Cliente? _sel;
  final _claveSel = GlobalKey();

  void _mover(int d) {
    if (_lista.isEmpty) return;
    final actual = _sel == null ? -1 : _lista.indexWhere((c) => c.id == _sel!.id);
    final i = actual < 0 ? (d > 0 ? 0 : _lista.length - 1) : (actual + d).clamp(0, _lista.length - 1);
    _elegir(_lista[i]).then((_) => verFila(_claveSel, bajando: d > 0));
  }
  List<MovimientoCuenta> _cuenta = [];
  DateTime? _desde;

  /// Filtro de movimientos: 'liquidacion' (desde la última vez que quedó en
  /// cero), '30' (últimos 30 días) o 'todos'.
  String _filtro = 'liquidacion';

  /// Con un cliente elegido, la lista de clientes se esconde y el estado de
  /// cuenta ocupa toda la pantalla (como en el sistema anterior).
  bool _verLista = true;
  MovimientoCuenta? _mov;
  Venta? _venta;
  List<LineaVendida> _lineas = [];
  int _pendiente = 0;
  int _saldoTotal = 0;

  @override
  void initState() {
    super.initState();
    cambiosDatos.addListener(_cargar);
    clienteParaAbrir.addListener(_abrirPedido);
    _cargar();
    _abrirPedido();
  }

  Future<void> _abrirPedido() async {
    final id = clienteParaAbrir.value;
    if (id == null) return;
    clienteParaAbrir.value = null;
    await _elegir(await repos.clientes.porId(id));
  }

  @override
  void dispose() {
    clienteParaAbrir.removeListener(_abrirPedido);
    cambiosDatos.removeListener(_cargar);
    _buscar.dispose();
    super.dispose();
  }

  Future<void> _cargar() async {
    final l = await repos.clientes.buscar(_buscar.text, soloConSaldo: _soloAdeudo);
    final t = await repos.clientes.saldoTotal();
    if (!mounted) return;
    setState(() {
      _lista = l;
      _saldoTotal = t;
    });
    final s = _sel;
    if (s != null) await _elegir(await repos.clientes.porId(s.id));
  }

  Future<void> _elegir(Cliente? c) async {
    final cuenta = c == null ? <MovimientoCuenta>[] : await repos.clientes.estadoDeCuenta(c.id);
    final desde = c == null ? null : await repos.clientes.deudaMasAntigua(c.id);
    if (!mounted) return;
    final cambio = _sel?.id != c?.id;
    setState(() {
      if (cambio && c != null) _verLista = false;
      _sel = c;
      _cuenta = cuenta.reversed.toList();
      _desde = desde;
      if (cambio) _mov = null;
    });
    // Se refresca el detalle del movimiento elegido (p. ej. tras cancelar).
    final m = _mov;
    if (!cambio && m != null) {
      final igual = _cuenta.where((x) => x.ventaId == m.ventaId && x.abonoId == m.abonoId && x.tipo == m.tipo);
      await _verMovimiento(igual.isEmpty ? null : igual.first);
    }
  }

  /// Movimientos según el filtro (del más reciente al más antiguo).
  List<MovimientoCuenta> get _visibles {
    switch (_filtro) {
      case '30':
        final d = DateTime.now().subtract(const Duration(days: 30));
        return _cuenta.where((m) => m.fecha.isAfter(d)).toList();
      case 'liquidacion':
        // _cuenta va del más reciente al más antiguo: se corta donde el
        // saldo quedó en cero por última vez.
        final i = _cuenta.indexWhere((m) => m.saldoCentavos <= 0);
        return i < 0 ? _cuenta : _cuenta.sublist(0, i);
      default:
        return _cuenta;
    }
  }

  Future<void> _verMovimiento(MovimientoCuenta? m) async {
    Venta? v;
    var lineas = <LineaVendida>[];
    var pendiente = 0;
    final vid = m?.ventaId;
    if (vid != null) {
      v = await repos.ventas.porId(vid);
      lineas = await repos.ventas.detalle(vid);
      final dev = await repos.ventas.devuelto(vid);
      pendiente = (v?.pago.creditoCentavos ?? 0) - dev.$2;
    }
    if (!mounted) return;
    setState(() {
      _mov = m;
      _venta = v;
      _lineas = lineas;
      _pendiente = pendiente;
    });
  }

  /// Cancela la venta a crédito elegida (regresa mercancía y baja el saldo).
  Future<void> _cancelarVenta() async {
    final v = _venta;
    final turno = sesion.turno;
    final cajero = sesion.cajero;
    if (v == null || turno == null || cajero == null || v.estado == 'cancelada') return;
    if (!await autorizar(context, Permiso.cancelar) || !mounted) return;
    if (!await confirmar(context, 'Cancelar venta', '¿Cancelar la venta folio ${v.folio} por ${formatoPesos(v.totalCentavos)}? '
        'La mercancía regresa al inventario y se descuenta del saldo del cliente.',
        si: 'Cancelar venta', peligro: true)) {
      return;
    }
    if (!mounted) return;
    final ok = await intentar(context,
        () => repos.ventas.cancelar(v.id, turnoId: turno.id, cajeroId: cajero.id, motivo: 'Cancelación de venta a crédito'));
    if (ok) avisarCambio();
  }

  Future<void> _reimprimir() async {
    final m = _mov;
    final c = _sel;
    if (m == null || c == null) return;
    final v = _venta;
    if (v != null) {
      final pdf = await ticketVenta(v, _lineas, copia: true);
      if (mounted) await imprimir(context, pdf, nombre: 'Ticket ${v.folio}');
    } else if (m.tipo == 'abono') {
      final pdf = await ticketAbono(c, m.abonoCentavos, m.saldoCentavos);
      if (mounted) await imprimir(context, pdf, nombre: 'Abono ${c.nombre}');
    }
  }

  Future<void> _imprimirCuenta() async {
    final c = _sel;
    if (c == null) return;
    final movs = _visibles.reversed
        .map((m) => (
              m.fecha,
              m.tipo == 'venta' ? 'Venta ${m.folio}' : m.tipo == 'abono' ? 'Abono' : m.tipo == 'saldo' ? 'Saldo anterior' : m.descripcion,
              m.cargoCentavos > 0 ? m.cargoCentavos : -m.abonoCentavos,
              m.saldoCentavos,
              m.cancelado,
            ))
        .toList();
    final pdf = await ticketEstadoCuenta(c, movs);
    if (mounted) await vistaPrevia(context, pdf, titulo: 'Estado de cuenta de ${c.nombre}');
  }

  Future<void> _editar([Cliente? c]) async {
    if (!await autorizar(context, Permiso.clientes) || !mounted) return;
    final r = await showDialog<(Cliente, int)>(context: context, builder: (_) => _FormCliente(c));
    if (r == null || !mounted) return;
    await intentar(context, () async {
      var g = await repos.clientes.guardar(r.$1);
      if (c == null && r.$2 > 0) {
        await repos.clientes.fijarSaldoAnterior(g.id, r.$2);
        g = (await repos.clientes.porId(g.id))!;
      }
      avisarCambio();
      await _elegir(g);
    });
  }

  Future<void> _exportarSaldos() async {
    final todos = await repos.clientes.buscar('');
    if (!mounted) return;
    await guardarCsv(context, 'saldos-clientes', [
      ['numero', 'nombre', 'telefono', 'direccion', 'limite', 'saldo'],
      for (final c in todos)
        [
          '${c.numero}', c.nombre, c.telefono, c.direccion,
          (c.limiteCentavos / 100).toStringAsFixed(2), (c.saldoCentavos / 100).toStringAsFixed(2),
        ],
    ]);
  }

  Future<void> _eliminar() async {
    final c = _sel;
    if (c == null) return;
    if (!await autorizar(context, Permiso.clientes) || !mounted) return;
    if (!await confirmar(context, 'Eliminar cliente', '¿Eliminar a ${c.nombre}?', si: 'Eliminar', peligro: true)) return;
    if (!mounted) return;
    final ok = await intentar(context, () => repos.clientes.eliminar(c.id));
    if (ok) {
      _sel = null;
      avisarCambio();
    }
  }

  Future<void> _abonar({bool liquidar = false}) async {
    final c = _sel;
    final turno = sesion.turno;
    if (c == null || turno == null) return;
    if (c.saldoCentavos <= 0) return aviso(context, '${c.nombre} no debe nada.');
    if (!await autorizar(context, Permiso.abonos) || !mounted) return;
    final r = await showDialog<(int, String)>(
        context: context, builder: (_) => _Abono(c, liquidar ? c.saldoCentavos : null));
    if (r == null || !mounted) return;
    final ok = await intentar(
        context, () => repos.clientes.abonar(clienteId: c.id, montoCentavos: r.$1, turnoId: turno.id, formaPago: r.$2));
    if (!ok || !mounted) return;
    avisarCambio();
    final saldo = c.saldoCentavos - r.$1;
    final pdf = await ticketAbono(c, r.$1, saldo);
    if (mounted) await vistaPrevia(context, pdf, titulo: 'Abono de ${c.nombre}');
  }

  Future<void> _cancelarAbono(MovimientoCuenta m) async {
    if (m.abonoId == null || m.cancelado) return;
    if (!await autorizar(context, Permiso.cancelar) || !mounted) return;
    if (!await confirmar(context, 'Devolver abono', '¿Cancelar el abono de ${formatoPesos(m.abonoCentavos)}? El saldo vuelve a subir.',
        si: 'Cancelar abono', peligro: true)) {
      return;
    }
    await repos.clientes.cancelarAbono(m.abonoId!);
    avisarCambio();
  }

  @override
  Widget build(BuildContext context) {
    return Padding(
      padding: const EdgeInsets.all(16),
      child: Row(crossAxisAlignment: CrossAxisAlignment.stretch, children: [
        if (_sel == null || _verLista) SizedBox(
          width: 420,
          child: Container(
            decoration: const BoxDecoration(color: Color(0xFFFCFCFD), border: Border(right: BorderSide(color: Color(0xFFE3E1EE)))),
            child: Column(children: [
              Padding(
                padding: const EdgeInsets.all(14),
                child: Column(children: [
                  Align(
                    alignment: Alignment.centerLeft,
                    child: TituloSeccion('Clientes', icono: Icons.people_alt_rounded, tono: Tono.coral, subtitulo: '${_lista.length} en la lista'),
                  ),
                  const SizedBox(height: 12),
                  ExBuscador(
                    controller: _buscar,
                    hint: 'Buscar cliente',
                    onChanged: (_) => _cargar(),
                    onFlecha: _mover,
                    onSubmitted: (_) {
                      if (_sel == null) _mover(1);
                    },
                  ),
                  const SizedBox(height: 10),
                  Row(children: [
                    FilterChip(
                      label: const Text('Solo con adeudo'),
                      selected: _soloAdeudo,
                      onSelected: (v) {
                        setState(() => _soloAdeudo = v);
                        _cargar();
                      },
                    ),
                    const Spacer(),
                    PopupMenuButton<String>(
                      tooltip: 'Más',
                      onSelected: (v) async {
                        if (v == 'imp') {
                          if (await autorizar(context, Permiso.clientes) && context.mounted) {
                            await importarDesdeArchivo(context, clientes: true);
                          }
                        } else {
                          await _exportarSaldos();
                        }
                      },
                      itemBuilder: (_) => const [
                        PopupMenuItem(value: 'imp', child: Text('Importar clientes desde Excel')),
                        PopupMenuItem(value: 'exp', child: Text('Exportar saldos a Excel')),
                      ],
                      icon: const Icon(Icons.more_vert),
                    ),
                    FilledButton.icon(onPressed: () => _editar(), icon: const Icon(Icons.add), label: const Text('Nuevo cliente')),
                  ]),
                ]),
              ),
              const Divider(),
              Expanded(
                child: _lista.isEmpty
                    ? const ExVacio('Sin clientes')
                    : ListView.builder(
                        itemCount: _lista.length,
                        itemBuilder: (_, i) {
                          final c = _lista[i];
                          return ListTile(
                            key: _sel?.id == c.id ? _claveSel : null,
                            selected: _sel?.id == c.id,
                            selectedTileColor: const Color(0xFFF0EEF9),
                            leading: ExAvatar(c.nombre),
                            title: Text(c.nombre),
                            subtitle: Text('No. ${c.numero}${c.telefono.isEmpty ? '' : ' · ${c.telefono}'}'),
                            trailing: Column(mainAxisAlignment: MainAxisAlignment.center, crossAxisAlignment: CrossAxisAlignment.end, children: [
                              Text(formatoPesos(c.saldoCentavos),
                                  style: ExTexto.mono(14, color: c.saldoCentavos > 0 ? ExColor.rojo : ExColor.texto2)),
                              if (c.alertaCredito(porcentajeAvisoCredito(repos.ajustes)).isNotEmpty)
                                _EtiquetaTope(c.alertaCredito(porcentajeAvisoCredito(repos.ajustes)) == 'alcanzado'),
                            ]),
                            onTap: () => _elegir(c),
                          );
                        },
                      ),
              ),
              Container(
                color: ExColor.banda,
                padding: const EdgeInsets.all(14),
                child: Row(children: [
                  const Text('Saldo total por cobrar', style: TextStyle(color: ExColor.bandaTexto)),
                  const Spacer(),
                  Text(formatoPesos(_saldoTotal), style: ExTexto.titulo(20, color: ExColor.bandaTexto)),
                ]),
              ),
            ]),
          ),
        ),
        if (_sel == null || _verLista) const SizedBox(width: 16),
        Expanded(child: _panel()),
      ]),
    );
  }

  Widget _panel() {
    final c = _sel;
    if (c == null) {
      return const ExVacio('Elige un cliente para ver su estado de cuenta, abonar o liquidar');
    }
    final dias = _desde == null ? null : DateTime.now().difference(_desde!).inDays;
    final aviso = c.alertaCredito(porcentajeAvisoCredito(repos.ajustes));
    final lista = _visibles;
    return Container(
      color: ExColor.blanco,
      padding: const EdgeInsets.all(18),
      child: Column(crossAxisAlignment: CrossAxisAlignment.stretch, children: [
        Row(children: [
          Text('ESTADO DE CUENTA', style: ExTexto.titulo(16, color: ExColor.indigo)),
          const Spacer(),
          OutlinedButton.icon(
            onPressed: () => setState(() => _verLista = !_verLista),
            icon: Icon(_verLista ? Icons.fullscreen : Icons.people_alt_outlined),
            label: Text(_verLista ? 'Ver más grande' : 'Cambiar de cliente'),
          ),
        ]),
        const SizedBox(height: 10),
        Row(children: [
          ExAvatar(c.nombre, size: 52),
          const SizedBox(width: 14),
          Expanded(
            child: Column(crossAxisAlignment: CrossAxisAlignment.start, children: [
              Text(c.nombre, style: ExTexto.titulo(26)),
              Text([
                'Cliente No. ${c.numero}',
                if (c.telefono.isNotEmpty) c.telefono,
                if (c.tieneLimite) 'Tope ${formatoPesos(c.limiteCentavos)}',
                if (_desde != null) 'Debe desde ${formatoFecha(_desde!)} (hace $dias días)',
              ].join(' · '), style: TextStyle(color: aviso.isNotEmpty || (dias ?? 0) > 30 ? ExColor.rojo : ExColor.texto2)),
            ]),
          ),
          TextButton(onPressed: () => _editar(c), child: const Text('Modificar')),
          TextButton(onPressed: _eliminar, child: const Text('Eliminar')),
          const SizedBox(width: 16),
          Text(formatoPesos(c.saldoCentavos), style: ExTexto.titulo(40, color: c.saldoCentavos > 0 ? ExColor.indigo : ExColor.verde)),
        ]),
        const SizedBox(height: 14),
        Row(children: [
          FilledButton.icon(onPressed: _abonar, icon: const Icon(Icons.payments_outlined), label: const Text('Abonar a deuda')),
          const SizedBox(width: 8),
          OutlinedButton.icon(
              onPressed: () => _abonar(liquidar: true), icon: const Icon(Icons.task_alt), label: const Text('Liquidar')),
          const SizedBox(width: 8),
          OutlinedButton.icon(
              onPressed: _imprimirCuenta, icon: const Icon(Icons.print_outlined), label: const Text('Imprimir estado de cuenta')),
          const SizedBox(width: 8),
          OutlinedButton.icon(
            onPressed: () => mostrarVentasDelDia(context, clienteId: c.id, clienteNombre: c.nombre),
            icon: const Icon(Icons.receipt_long_outlined),
            label: const Text('Historial de compras'),
          ),
          const Spacer(),
          const Text('Movimientos: '),
          DropdownButton<String>(
            value: _filtro,
            items: const [
              DropdownMenuItem(value: 'liquidacion', child: Text('Desde última liquidación')),
              DropdownMenuItem(value: '30', child: Text('Últimos 30 días')),
              DropdownMenuItem(value: 'todos', child: Text('Todos')),
            ],
            onChanged: (v) => setState(() => _filtro = v ?? 'liquidacion'),
          ),
        ]),
        const SizedBox(height: 10),
        Expanded(
          child: Row(crossAxisAlignment: CrossAxisAlignment.stretch, children: [
            Expanded(
              child: Column(children: [
                const EncabezadoTabla([
                  ('Fecha/Hora', 3, false), ('Folio', 2, false), ('Movimiento', 2, false), ('Descripción', 4, false),
                  ('Monto', 2, true), ('Saldo actual', 2, true), ('Cajero', 3, false),
                ]),
                Expanded(
                  child: lista.isEmpty
                      ? const ExVacio('Sin movimientos')
                      : ListView.builder(
                          itemCount: lista.length,
                          itemBuilder: (_, i) {
                            final m = lista[i];
                            final elegido = _mov != null && m.tipo == _mov!.tipo && m.ventaId == _mov!.ventaId && m.abonoId == _mov!.abonoId;
                            final monto = m.cargoCentavos > 0 ? '+${formatoPesos(m.cargoCentavos)}' : '-${formatoPesos(m.abonoCentavos)}';
                            return FilaTabla(
                              [
                                (celda(formatoFechaHora(m.fecha), mono: true, tamano: 13), 3, false),
                                (celda(m.folio == null ? '' : '${m.folio}', mono: true, tamano: 13), 2, false),
                                (_Etiqueta(m.tipo), 2, false),
                                (celda(m.tipo == 'venta' ? m.descripcion : m.descripcion, tamano: 13), 4, false),
                                (
                                  Text(monto,
                                      textAlign: TextAlign.right,
                                      style: ExTexto.mono(13,
                                              color: m.cancelado
                                                  ? ExColor.texto2
                                                  : (m.cargoCentavos > 0 ? ExColor.verde : ExColor.rojo))
                                          .copyWith(decoration: m.cancelado ? TextDecoration.lineThrough : null)),
                                  2,
                                  true
                                ),
                                (celda(formatoPesos(m.saldoCentavos), mono: true, negrita: true, tamano: 13), 2, true),
                                (celda(m.cajero ?? '', tamano: 13), 3, false),
                              ],
                              par: i.isOdd,
                              seleccionada: elegido,
                              onTap: () => _verMovimiento(m),
                            );
                          },
                        ),
                ),
              ]),
            ),
            const SizedBox(width: 14),
            SizedBox(width: 380, child: _detalleMovimiento(c)),
          ]),
        ),
      ]),
    );
  }

  /// Panel derecho: el movimiento elegido, con su sello de CANCELADO.
  Widget _detalleMovimiento(Cliente c) {
    final m = _mov;
    if (m == null) {
      return Container(
        decoration: BoxDecoration(border: Border.all(color: ExColor.borde), borderRadius: BorderRadius.circular(12)),
        alignment: Alignment.center,
        padding: const EdgeInsets.all(20),
        child: const Text('Toca un movimiento para ver su detalle, reimprimirlo o cancelarlo.',
            textAlign: TextAlign.center, style: TextStyle(color: ExColor.texto2)),
      );
    }
    final v = _venta;
    final cancelado = v != null ? v.estado == 'cancelada' : m.cancelado;
    Widget dato(String a, String b) => Padding(
          padding: const EdgeInsets.symmetric(vertical: 2),
          child: Row(crossAxisAlignment: CrossAxisAlignment.start, children: [
            SizedBox(width: 70, child: Text(a, textAlign: TextAlign.right, style: const TextStyle(fontWeight: FontWeight.w700))),
            const SizedBox(width: 8),
            Expanded(child: Text(b)),
          ]),
        );
    final puedeCancelar = !cancelado && (v != null || (m.tipo == 'abono' && m.abonoId != null));
    return Container(
      decoration: BoxDecoration(border: Border.all(color: ExColor.borde), borderRadius: BorderRadius.circular(12)),
      padding: const EdgeInsets.all(14),
      child: Column(crossAxisAlignment: CrossAxisAlignment.stretch, children: [
        if (m.folio != null) dato('Folio:', '${m.folio}'),
        dato('Cajero:', v?.cajeroNombre ?? m.cajero ?? ''),
        dato('Cliente:', c.nombre),
        Padding(
          padding: const EdgeInsets.only(left: 78, top: 2),
          child: Text(_fechaLarga(v?.fecha ?? m.fecha)),
        ),
        const SizedBox(height: 10),
        Expanded(
          child: Stack(children: [
            if (v != null)
              Column(children: [
                const Row(children: [
                  SizedBox(width: 50, child: Text('Cant.', style: TextStyle(fontWeight: FontWeight.w700))),
                  Expanded(child: Text('Descripción', style: TextStyle(fontWeight: FontWeight.w700))),
                  Text('Importe', style: TextStyle(fontWeight: FontWeight.w700)),
                ]),
                const Divider(height: 8),
                Expanded(
                  child: ListView(children: [
                    for (final l in _lineas.where((l) => !l.esRedondeo))
                      Padding(
                        padding: const EdgeInsets.symmetric(vertical: 3),
                        child: Row(children: [
                          SizedBox(width: 50, child: Text(l.granel ? l.cantidad.toStringAsFixed(3) : formatoCantidad(l.cantidad))),
                          Expanded(child: Text(l.descripcion)),
                          Text(formatoPesos(l.importeCentavos), style: ExTexto.mono(13)),
                        ]),
                      ),
                  ]),
                ),
              ])
            else
              Center(
                child: Column(mainAxisSize: MainAxisSize.min, children: [
                  Text(m.tipo == 'abono' ? 'Abono' : m.descripcion, style: ExTexto.titulo(18)),
                  const SizedBox(height: 6),
                  Text(formatoPesos(m.cargoCentavos > 0 ? m.cargoCentavos : m.abonoCentavos), style: ExTexto.titulo(28)),
                  if (m.tipo == 'abono') Text(m.descripcion, style: const TextStyle(color: ExColor.texto2)),
                ]),
              ),
            if (cancelado) const Positioned.fill(child: IgnorePointer(child: Center(child: _SelloCancelado()))),
          ]),
        ),
        const Divider(),
        if (v != null) ...[
          dato('Total:', formatoPesos(v.totalCentavos)),
          dato('Pago con:', v.pago.creditoCentavos >= v.totalCentavos ? 'Crédito' : 'Crédito y contado'),
          dato('Pendiente:', formatoPesos(_pendiente < 0 ? 0 : _pendiente)),
        ],
        const SizedBox(height: 10),
        Row(children: [
          OutlinedButton.icon(onPressed: _reimprimir, icon: const Icon(Icons.print_outlined), label: const Text('Re-imprimir')),
          const Spacer(),
          FilledButton.icon(
            style: FilledButton.styleFrom(backgroundColor: ExColor.rojo),
            onPressed: !puedeCancelar ? null : (v != null ? _cancelarVenta : () => _cancelarAbono(m)),
            icon: const Icon(Icons.block),
            label: Text(v != null ? 'Cancelar venta' : 'Cancelar abono'),
          ),
        ]),
      ]),
    );
  }
}

String _fechaLarga(DateTime f) {
  const meses = ['enero', 'febrero', 'marzo', 'abril', 'mayo', 'junio', 'julio', 'agosto', 'septiembre', 'octubre', 'noviembre', 'diciembre'];
  final h = f.hour % 12 == 0 ? 12 : f.hour % 12;
  return '${f.day} de ${meses[f.month - 1]} ${f.year} $h:${f.minute.toString().padLeft(2, '0')} ${f.hour < 12 ? 'am' : 'pm'}';
}

/// Etiqueta de color del tipo de movimiento.
class _Etiqueta extends StatelessWidget {
  const _Etiqueta(this.tipo);
  final String tipo;

  @override
  Widget build(BuildContext context) {
    final (texto, tono) = switch (tipo) {
      'venta' => ('VENTA', Tono.verde),
      'abono' => ('ABONO', Tono.azul),
      'devolucion' => ('DEV VENTA', Tono.rosa),
      _ => ('SALDO', Tono.ambar),
    };
    return Align(
      alignment: Alignment.centerLeft,
      child: Container(
        padding: const EdgeInsets.symmetric(horizontal: 8, vertical: 3),
        decoration: BoxDecoration(color: tono.color, borderRadius: BorderRadius.circular(5)),
        child: Text(texto, style: const TextStyle(color: Colors.white, fontSize: 11, fontWeight: FontWeight.w800)),
      ),
    );
  }
}

/// Sello rojo de CANCELADO, inclinado, sobre el detalle.
class _SelloCancelado extends StatelessWidget {
  const _SelloCancelado();

  @override
  Widget build(BuildContext context) {
    return Transform.rotate(
      angle: -0.6,
      child: Opacity(
        opacity: 0.8,
        child: Container(
          padding: const EdgeInsets.symmetric(horizontal: 18, vertical: 8),
          decoration: BoxDecoration(
            border: Border.all(color: const Color(0xFFD9483B), width: 5),
            borderRadius: BorderRadius.circular(10),
          ),
          child: const Text('CANCELADO',
              style: TextStyle(color: Color(0xFFD9483B), fontSize: 38, fontWeight: FontWeight.w900, letterSpacing: 3)),
        ),
      ),
    );
  }
}

class _FormCliente extends StatefulWidget {
  const _FormCliente(this.c);
  final Cliente? c;

  @override
  State<_FormCliente> createState() => _FormClienteState();
}

class _FormClienteState extends State<_FormCliente> {
  late final _nombre = TextEditingController(text: widget.c?.nombre ?? '');
  late final _tel = TextEditingController(text: widget.c?.telefono ?? '');
  late final _dir = TextEditingController(text: widget.c?.direccion ?? '');
  final _anterior = TextEditingController();
  late final _limite = TextEditingController(
      text: (widget.c?.limiteCentavos ?? 0) > 0 ? (widget.c!.limiteCentavos / 100).toStringAsFixed(2) : '');

  @override
  void dispose() {
    for (final c in [_nombre, _tel, _dir, _limite, _anterior]) {
      c.dispose();
    }
    super.dispose();
  }

  @override
  Widget build(BuildContext context) {
    final c = widget.c;
    return EnterGuarda(onGuardar: _ok, child: AlertDialog(
      title: Text(c == null ? 'Nuevo cliente' : 'Modificar cliente'),
      content: SizedBox(
        width: 480,
        child: Column(mainAxisSize: MainAxisSize.min, children: [
          TextField(
              controller: _nombre,
              autofocus: true,
              textCapitalization: TextCapitalization.words,
              decoration: const InputDecoration(labelText: 'Nombre completo')),
          const SizedBox(height: 12),
          TextField(controller: _tel, decoration: const InputDecoration(labelText: 'Teléfono / WhatsApp')),
          const SizedBox(height: 12),
          TextField(controller: _dir, decoration: const InputDecoration(labelText: 'Dirección')),
          const SizedBox(height: 12),
          CampoNumero(controller: _limite, etiqueta: 'Tope de crédito (\$)', ayuda: 'Lo máximo que puede deber. Vacío = sin tope. Se avisa al acercarse.'),
          if (c == null) ...[
            const SizedBox(height: 12),
            CampoNumero(controller: _anterior, etiqueta: 'Saldo anterior (\$)', ayuda: 'Lo que ya debía (de la libreta o de otro sistema)'),
          ],
        ]),
      ),
      actions: [
        TextButton(onPressed: () => Navigator.pop(context), child: const Text('Cancelar')),
        FilledButton(
          onPressed: _ok,
          child: const Text('Guardar'),
        ),
      ],
    ));
  }

  void _ok() {
    final c = widget.c;
    Navigator.pop(
      context,
      (Cliente(
        id: c?.id ?? nuevoId(),
        numero: c?.numero ?? 0,
        nombre: _nombre.text,
        telefono: _tel.text.trim(),
        direccion: _dir.text.trim(),
        limiteCentavos: leerPesos(_limite.text) ?? 0,
        saldoCentavos: c?.saldoCentavos ?? 0,
      ), leerPesos(_anterior.text) ?? 0),
    );
  }
}

class _Abono extends StatefulWidget {
  const _Abono(this.c, this.monto);
  final Cliente c;
  final int? monto;

  @override
  State<_Abono> createState() => _AbonoState();
}

class _AbonoState extends State<_Abono> {
  late final _m = TextEditingController(text: widget.monto == null ? '' : (widget.monto! / 100).toStringAsFixed(2));
  String _forma = 'efectivo';

  @override
  void dispose() {
    _m.dispose();
    super.dispose();
  }

  void _aceptar() {
    final v = leerPesos(_m.text);
    if (v == null || v <= 0) return aviso(context, 'Escribe la cantidad del abono.');
    Navigator.pop(context, (v, _forma));
  }

  @override
  Widget build(BuildContext context) {
    return AlertDialog(
      title: Text(widget.monto == null ? 'Abono de ${widget.c.nombre}' : 'Liquidar a ${widget.c.nombre}'),
      content: SizedBox(
        width: 440,
        child: Column(mainAxisSize: MainAxisSize.min, crossAxisAlignment: CrossAxisAlignment.stretch, children: [
          Text('Debe ${formatoPesos(widget.c.saldoCentavos)}', style: ExTexto.titulo(20)),
          const SizedBox(height: 14),
          CampoNumero(controller: _m, etiqueta: 'Cantidad (\$)', autofocus: true, onSubmitted: (_) => _aceptar()),
          const SizedBox(height: 14),
          SegmentedButton<String>(
            segments: const [
              ButtonSegment(value: 'efectivo', label: Text('Efectivo')),
              ButtonSegment(value: 'tarjeta', label: Text('Tarjeta')),
              ButtonSegment(value: 'transferencia', label: Text('Transferencia')),
            ],
            selected: {_forma},
            onSelectionChanged: (s) => setState(() => _forma = s.first),
          ),
        ]),
      ),
      actions: [
        TextButton(onPressed: () => Navigator.pop(context), child: const Text('Cancelar')),
        FilledButton(onPressed: _aceptar, child: const Text('Registrar abono')),
      ],
    );
  }
}

class _EtiquetaTope extends StatelessWidget {
  const _EtiquetaTope(this.alcanzado);
  final bool alcanzado;

  @override
  Widget build(BuildContext context) => Container(
        margin: const EdgeInsets.only(top: 2),
        padding: const EdgeInsets.symmetric(horizontal: 6, vertical: 1),
        decoration: BoxDecoration(
          color: (alcanzado ? ExColor.rojo : ExColor.naranja).withOpacity(0.15),
          borderRadius: BorderRadius.circular(6),
          border: Border.all(color: alcanzado ? ExColor.rojo : ExColor.naranja),
        ),
        child: Text(alcanzado ? 'Tope alcanzado' : 'Cerca del tope',
            style: TextStyle(fontSize: 11, fontWeight: FontWeight.w700, color: alcanzado ? ExColor.rojo : const Color(0xFF8A5A2B))),
      );
}
