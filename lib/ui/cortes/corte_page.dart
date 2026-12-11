import 'dart:async';
import 'package:flutter/material.dart';

import '../../core/db.dart';
import '../../core/red/db_remota.dart';
import '../../core/respaldo_nube.dart';
import '../../core/formato.dart';
import '../../core/tickets.dart';
import '../../data/ajustes_repo.dart';
import '../../data/repos.dart';
import '../../models/modelos.dart';
import '../comun/dialogos.dart';
import '../comun/ex_ui.dart';
import '../comun/ex_widgets.dart';
import '../comun/impresion.dart';
import '../sesion.dart';
import '../tema/tema.dart';

/// Corte de caja: turno actual, cierre, corte del día e historial.
class CortePage extends StatefulWidget {
  const CortePage({super.key, required this.alCerrarTurno});
  final VoidCallback alCerrarTurno;

  @override
  State<CortePage> createState() => _CortePageState();
}

enum _Vista { turno, dia, historial }

class _CortePageState extends State<CortePage> {
  _Vista _vista = _Vista.turno;
  Corte? _corte;
  DateTime _dia = DateTime.now();
  List<Turno> _turnos = [];
  List<MovimientoCaja> _movs = [];
  List<Turno> _turnosDia = [];
  ExtrasCorte? _extras;

  @override
  void initState() {
    super.initState();
    cambiosDatos.addListener(_cargar);
    _cargar();
  }

  @override
  void dispose() {
    cambiosDatos.removeListener(_cargar);
    super.dispose();
  }

  Future<void> _cargar() async {
    final t = sesion.turno;
    Corte? c;
    var movs = <MovimientoCaja>[];
    var turnos = <Turno>[];
    var turnosDia = <Turno>[];
    ExtrasCorte? extras;
    switch (_vista) {
      case _Vista.turno:
        if (t != null) {
          c = await repos.caja.corteTurno(t.id);
          movs = await repos.caja.movimientosCaja([t.id]);
          extras = await repos.caja.extrasCorte([t.id]);
        }
      case _Vista.dia:
        c = await repos.caja.corteDia(_dia);
        final inicio = DateTime(_dia.year, _dia.month, _dia.day);
        final ts = await repos.caja.turnos(desde: inicio, hasta: inicio.add(const Duration(days: 1)));
        movs = await repos.caja.movimientosCaja(ts.map((x) => x.id).toList());
        extras = await repos.caja.extrasCorte(ts.map((x) => x.id).toList());
        turnosDia = ts;
      case _Vista.historial:
        turnos = await repos.caja.turnos(desde: DateTime.now().subtract(const Duration(days: 60)));
    }
    if (!mounted) return;
    setState(() {
      _corte = c;
      _movs = movs;
      _turnos = turnos;
      _turnosDia = turnosDia;
      _extras = extras;
    });
  }

  Future<void> _cambiarVista(_Vista v) async {
    if (v != _Vista.turno && !await autorizar(context, Permiso.corteDia)) return;
    setState(() => _vista = v);
    _cargar();
  }

  Future<void> _imprimir({int? contado}) async {
    final c = _corte;
    if (c == null) return;
    final pdf = await ticketCorte(c, contadoCentavos: contado);
    if (mounted) await vistaPrevia(context, pdf, titulo: c.titulo);
  }

  Future<void> _cerrarTurno() async {
    final t = sesion.turno;
    final c = _corte;
    if (t == null || c == null) return;
    final mostrar = repos.ajustes.si(Ajuste.corteMostrarEsperado) || sesion.puede(Permiso.corteDia);
    final contado = await showDialog<int>(
        context: context, builder: (_) => _CierreTurno(esperado: c.esperadoCentavos, mostrarEsperado: mostrar));
    if (contado == null || !mounted) return;
    final sugerido = repos.ajustes.entero(Ajuste.fondoSugerido);
    final fondo = await showDialog<int>(
      context: context,
      builder: (_) => _Entrega(contado: contado, esperado: c.esperadoCentavos, fondoInicial: sugerido > 0 ? sugerido : c.fondoCentavos),
    );
    if (fondo == null || !mounted) return;
    final dif = await repos.caja.cerrarTurno(t.id, contado, fondoSiguienteCentavos: fondo);
    await respaldoAutomatico(repos.db);
    if (!mounted) return;
    // Copia a la nube de exBel; se espera para que nadie apague a la mitad.
    final errorNube = await _subirRespaldoNube();
    if (!mounted) return;
    final corte = await repos.caja.corteTurno(t.id);
    final pdf = await ticketCorte(corte, contadoCentavos: contado, fondoSiguienteCentavos: fondo);
    if (!mounted) return;
    await showDialog<void>(
      context: context,
      builder: (d) => AlertDialog(
        title: const Text('Turno cerrado'),
        content: Text('${dif == 0 ? 'La caja cuadra exacto.' : dif > 0 ? 'Sobran ${formatoPesos(dif)} en la caja.' : 'Faltan ${formatoPesos(-dif)} en la caja.'}\n\n'
            'Retira ${formatoPesos(contado - fondo)} y deja ${formatoPesos(fondo)} de fondo para el siguiente turno.'
            '${errorNube == '' ? '' : '\n\n'}'
            '${errorNube == '' ? '' : errorNube == null ? 'Respaldo guardado en la nube. Ya puedes apagar la computadora.' : 'No se pudo subir el respaldo a la nube ($errorNube). Queda guardado en esta computadora y se volverá a intentar al abrir.'}',
            style: const TextStyle(fontSize: 17)),
        actions: [
          OutlinedButton(
              onPressed: () async {
                await imprimir(context, pdf, nombre: 'Corte turno ${t.numero}');
              },
              child: const Text('Imprimir corte')),
          FilledButton(onPressed: () => Navigator.pop(d), child: const Text('Salir')),
        ],
      ),
    );
    widget.alCerrarTurno();
  }

  /// Sube el respaldo a la nube con un aviso que no deja apagar a la mitad.
  /// Regresa null si llegó, o el motivo si no se pudo.
  Future<String?> _subirRespaldoNube() async {
    if (repos.db is DatabaseRemota) return ''; // las cajas conectadas no respaldan
    final tarea = RespaldoNube.instancia
        .subir(repos.db, forzar: true)
        .timeout(const Duration(minutes: 3), onTimeout: () => 'tardó demasiado');
    unawaited(showDialog<void>(
      context: context,
      barrierDismissible: false,
      builder: (_) => const PopScope(
        canPop: false,
        child: AlertDialog(
          content: Row(children: [
            SizedBox(width: 28, height: 28, child: CircularProgressIndicator(strokeWidth: 3)),
            SizedBox(width: 20),
            Expanded(
                child: Text('Subiendo respaldo a la nube…\nNo apagues la computadora.',
                    style: TextStyle(fontSize: 17, fontWeight: FontWeight.w600))),
          ]),
        ),
      ),
    ));
    final r = await tarea;
    if (mounted) Navigator.of(context, rootNavigator: true).pop();
    return r;
  }

  @override
  Widget build(BuildContext context) {
    final mostrarEsperado = repos.ajustes.si(Ajuste.corteMostrarEsperado) || sesion.puede(Permiso.corteDia);
    return Padding(
      padding: const EdgeInsets.all(20),
      child: Column(crossAxisAlignment: CrossAxisAlignment.stretch, children: [
        Row(children: [
          const TituloSeccion('Corte de caja', icono: Icons.calculate_rounded, tono: Tono.azul),
          const SizedBox(width: 20),
          SegmentedButton<_Vista>(
            segments: const [
              ButtonSegment(value: _Vista.turno, icon: Icon(Icons.person_outline), label: Text('Hacer corte de cajero')),
              ButtonSegment(value: _Vista.dia, icon: Icon(Icons.today_outlined), label: Text('Hacer corte del día')),
              ButtonSegment(value: _Vista.historial, icon: Icon(Icons.history), label: Text('Historial')),
            ],
            selected: {_vista},
            onSelectionChanged: (s) => _cambiarVista(s.first),
          ),
          if (_vista == _Vista.dia) ...[
            const SizedBox(width: 12),
            OutlinedButton.icon(
              icon: const Icon(Icons.calendar_today, size: 16),
              label: Text(formatoFecha(_dia)),
              onPressed: () async {
                final d = await showDatePicker(
                    context: context, initialDate: _dia, firstDate: DateTime(2020), lastDate: DateTime.now());
                if (d != null) {
                  setState(() => _dia = d);
                  _cargar();
                }
              },
            ),
          ],
          const Spacer(),
          if (_vista != _Vista.historial)
            OutlinedButton.icon(onPressed: _imprimir, icon: const Icon(Icons.print_outlined), label: const Text('Imprimir')),
          if (_vista == _Vista.turno) ...[
            const SizedBox(width: 8),
            FilledButton.icon(
              style: FilledButton.styleFrom(backgroundColor: ExColor.acento, foregroundColor: ExColor.tinta),
              onPressed: _cerrarTurno,
              icon: const Icon(Icons.lock_outline),
              label: const Text('Cerrar turno'),
            ),
          ],
        ]),
        const SizedBox(height: 16),
        Expanded(child: _vista == _Vista.historial ? _historial() : _detalle(mostrarEsperado)),
      ]),
    );
  }

  Widget _detalle(bool mostrarEsperado) {
    final c = _corte;
    if (c == null) return const ExVacio('No hay turno abierto');
    final x = _extras;
    final verGanancia = sesion.puede(Permiso.reportes);
    final inicio = _vista == _Vista.turno ? c.turno?.abierto : DateTime(_dia.year, _dia.month, _dia.day);

    Widget fila(String a, int b, {bool negrita = false, Color? color, String signo = ''}) => Padding(
          padding: const EdgeInsets.symmetric(vertical: 4),
          child: Row(children: [
            Expanded(child: Text(a, style: TextStyle(fontWeight: negrita ? FontWeight.w700 : FontWeight.w400))),
            Text('$signo${formatoPesos(b)}', style: ExTexto.mono(15, color: color, peso: negrita ? FontWeight.w700 : FontWeight.w500)),
          ]),
        );
    Widget nada(String t) => Container(
          width: double.infinity,
          padding: const EdgeInsets.symmetric(vertical: 8),
          decoration: BoxDecoration(color: ExColor.concreto, borderRadius: BorderRadius.circular(8)),
          child: Text('- $t -', textAlign: TextAlign.center, style: const TextStyle(color: ExColor.texto2)),
        );
    Widget seccion(IconData i, String titulo, Widget hijo, {int? total}) => Padding(
          padding: const EdgeInsets.only(bottom: 22),
          child: Column(crossAxisAlignment: CrossAxisAlignment.stretch, children: [
            Row(children: [
              Icon(i, color: ExColor.indigo, size: 24),
              const SizedBox(width: 10),
              Expanded(child: Text(titulo, style: ExTexto.titulo(20))),
              if (total != null) Text(formatoPesos(total), style: ExTexto.titulo(20, color: ExColor.indigo)),
            ]),
            const SizedBox(height: 8),
            Padding(padding: const EdgeInsets.only(left: 34), child: hijo),
          ]),
        );
    Widget totalAbajo(int t) => Column(children: [
          const Divider(height: 10),
          Align(alignment: Alignment.centerRight, child: Text(formatoPesos(t), style: ExTexto.mono(15, peso: FontWeight.w700))),
        ]);

    final entradas = _movs.where((m) => m.tipo == 'entrada' && !m.cancelado).toList();
    final salidas = _movs.where((m) => m.tipo == 'salida' && !m.cancelado).toList();
    final contado = c.efectivoCentavos + c.tarjetaCentavos + c.transferenciaCentavos + c.valesCentavos + c.dolaresCentavos;
    final ventasNetas = c.ventasCentavos - c.devolucionesCentavos;

    final izquierda = Column(crossAxisAlignment: CrossAxisAlignment.stretch, children: [
      seccion(Icons.attach_money_rounded, 'Ventas totales', const SizedBox.shrink(), total: c.ventasCentavos),
      seccion(
        Icons.shopping_basket_outlined,
        'Ventas',
        Column(children: [
          fila('En efectivo', c.efectivoCentavos, signo: '+ '),
          fila('Con tarjeta', c.tarjetaCentavos, signo: '+ '),
          if (c.transferenciaCentavos > 0) fila('Con transferencia', c.transferenciaCentavos, signo: '+ '),
          fila('A crédito', c.creditoCentavos, signo: '+ '),
          fila('Con vales de despensa', c.valesCentavos, signo: '+ '),
          if (c.dolaresCentavos > 0) fila('En dólares', c.dolaresCentavos, signo: '+ '),
          fila('Devoluciones de ventas', c.devolucionesCentavos, signo: '- ', color: ExColor.rojo),
          totalAbajo(ventasNetas),
        ]),
      ),
      if (mostrarEsperado)
        seccion(
          Icons.point_of_sale_rounded,
          'Dinero en caja',
          Column(children: [
            fila('Fondo de caja', c.fondoCentavos),
            fila('Ventas en efectivo', c.efectivoCentavos, signo: '+ '),
            fila('Entradas de efectivo', c.entradasCentavos, signo: '+ '),
            fila('Pagos de créditos en efectivo', c.abonosEfectivoCentavos, signo: '+ '),
            fila('Salidas de efectivo', c.salidasCentavos, signo: '- ', color: ExColor.rojo),
            fila('Devoluciones en efectivo', c.devolucionesEfectivoCentavos, signo: '- ', color: ExColor.rojo),
            totalAbajo(c.esperadoCentavos),
          ]),
        ),
      seccion(
        Icons.south_rounded,
        'Entradas de efectivo',
        entradas.isEmpty
            ? nada('No hubo entradas en efectivo')
            : Column(children: [
                for (final m in entradas)
                  fila('${m.concepto.isEmpty ? 'Entrada' : m.concepto} · ${formatoFechaHora(m.fecha)}', m.montoCentavos),
                totalAbajo(c.entradasCentavos),
              ]),
      ),
      seccion(
        Icons.payments_outlined,
        'Ingresos de contado',
        contado == 0
            ? nada('No hubo ingresos de contado')
            : Column(children: [
                if (c.efectivoCentavos > 0) fila('Efectivo', c.efectivoCentavos),
                if (c.tarjetaCentavos > 0) fila('Tarjeta', c.tarjetaCentavos),
                if (c.transferenciaCentavos > 0) fila('Transferencia', c.transferenciaCentavos),
                if (c.valesCentavos > 0) fila('Vales de despensa', c.valesCentavos),
                if (c.dolaresCentavos > 0) fila('Dólares', c.dolaresCentavos),
                totalAbajo(contado),
              ]),
      ),
    ]);

    final derecha = Column(crossAxisAlignment: CrossAxisAlignment.stretch, children: [
      if (verGanancia) seccion(Icons.bar_chart_rounded, 'Ganancia', const SizedBox.shrink(), total: c.gananciaCentavos),
      seccion(
        Icons.category_outlined,
        'Ventas por departamento',
        c.porDepartamento.isEmpty
            ? nada('No se registró ninguna venta')
            : Column(children: [for (final d in c.porDepartamento) fila(d.$1, d.$2)]),
      ),
      if (verGanancia)
        seccion(
          Icons.insights_outlined,
          'Ganancia por departamento',
          c.porDepartamento.where((d) => d.$3 != 0).isEmpty
              ? nada('No se registró ninguna venta')
              : Column(children: [for (final d in c.porDepartamento) if (d.$3 != 0) fila(d.$1, d.$3)]),
        ),
      seccion(
        Icons.north_rounded,
        'Salidas de efectivo',
        salidas.isEmpty
            ? nada('No hubo salidas en efectivo')
            : Column(children: [
                for (final m in salidas)
                  fila('${m.concepto.isEmpty ? 'Salida' : m.concepto} · ${formatoFechaHora(m.fecha)}', m.montoCentavos),
                totalAbajo(c.salidasCentavos),
              ]),
      ),
      seccion(
        Icons.person_pin_outlined,
        'Pagos de créditos',
        (x?.pagos ?? const []).isEmpty
            ? nada('No se recibieron pagos de créditos')
            : Column(children: [
                for (final p in x!.pagos) fila('${p.$1} · ${p.$3 == 'efectivo' ? 'efectivo' : p.$3}', p.$2),
                totalAbajo(c.abonosEfectivoCentavos + c.abonosOtrosCentavos),
              ]),
      ),
      seccion(
        Icons.people_alt_outlined,
        'Clientes con más ventas',
        (x?.masVentas ?? const []).isEmpty
            ? nada('No hubo ventas a clientes')
            : Column(children: [for (final v in x!.masVentas) fila(v.$1, v.$2)]),
      ),
      if (verGanancia)
        seccion(
          Icons.workspace_premium_outlined,
          'Clientes con más ganancia',
          (x?.masGanancia ?? const []).isEmpty
              ? nada('No hubo ventas a clientes')
              : Column(children: [for (final v in x!.masGanancia) fila(v.$1, v.$2)]),
        ),
    ]);

    return SingleChildScrollView(
      child: Column(crossAxisAlignment: CrossAxisAlignment.stretch, children: [
        Row(children: [
          Text(_vista == _Vista.turno ? 'Corte iniciado el ' : 'Corte del día ', style: ExTexto.titulo(20)),
          if (inicio != null)
            Text(_vista == _Vista.turno ? formatoFechaHora(inicio) : formatoFecha(inicio),
                style: ExTexto.titulo(20, color: ExColor.indigo).copyWith(decoration: TextDecoration.underline)),
          const SizedBox(width: 12),
          Expanded(child: Text(c.titulo, style: const TextStyle(color: ExColor.texto2), overflow: TextOverflow.ellipsis)),
        ]),
        const Divider(height: 28),
        Row(crossAxisAlignment: CrossAxisAlignment.start, children: [
          Expanded(child: izquierda),
          const SizedBox(width: 40),
          Expanded(child: derecha),
        ]),
        if (_vista == _Vista.dia && _turnosDia.isNotEmpty) ...[
          const SizedBox(height: 8),
          ExSeccion(
            titulo: 'Turnos del día (por caja y cajero)',
            child: Column(children: [
              for (final t in _turnosDia)
                Padding(
                  padding: const EdgeInsets.symmetric(vertical: 5),
                  child: Row(children: [
                    SizedBox(width: 90, child: Text(t.caja, style: const TextStyle(fontWeight: FontWeight.w600))),
                    Expanded(child: Text('Turno ${t.numero} · ${t.cajeroNombre ?? ''}')),
                    Text(t.cerrado == null ? 'Abierto' : 'Contó ${formatoPesos(t.contadoCentavos ?? 0)}', style: ExTexto.mono(14)),
                    SizedBox(
                      width: 150,
                      child: Text(
                        t.contadoCentavos == null || t.esperadoCentavos == null
                            ? ''
                            : (t.contadoCentavos! - t.esperadoCentavos! == 0
                                ? 'Cuadró'
                                : '${t.contadoCentavos! > t.esperadoCentavos! ? 'Sobró' : 'Faltó'} ${formatoPesos((t.contadoCentavos! - t.esperadoCentavos!).abs())}'),
                        textAlign: TextAlign.right,
                        style: TextStyle(
                            fontWeight: FontWeight.w700,
                            color: (t.contadoCentavos ?? 0) >= (t.esperadoCentavos ?? 0) ? ExColor.verde : ExColor.rojo),
                      ),
                    ),
                  ]),
                ),
            ]),
          ),
        ],
      ]),
    );
  }

  Widget _historial() {
    return Column(children: [
      const EncabezadoTabla([
        ('Turno', 1, false), ('Caja', 2, false), ('Cajero', 3, false), ('Abierto', 3, false), ('Cerrado', 3, false),
        ('Fondo', 2, true), ('Esperado', 2, true), ('Contado', 2, true), ('Diferencia', 2, true), ('Retiró', 2, true),
        ('Dejó', 2, true),
      ]),
      Expanded(
        child: Container(
          color: ExColor.blanco,
          child: ListView.builder(
            itemCount: _turnos.length,
            itemBuilder: (_, i) {
              final t = _turnos[i];
              final dif = t.contadoCentavos == null || t.esperadoCentavos == null ? null : t.contadoCentavos! - t.esperadoCentavos!;
              return FilaTabla(
                [
                  (celda('${t.numero}', mono: true), 1, false),
                  (celda(t.caja), 2, false),
                  (celda(t.cajeroNombre ?? ''), 3, false),
                  (celda(formatoFechaHora(t.abierto), mono: true), 3, false),
                  (celda(t.cerrado == null ? 'Abierto' : formatoFechaHora(t.cerrado!), mono: true), 3, false),
                  (celda(formatoPesos(t.fondoCentavos), mono: true), 2, true),
                  (celda(t.esperadoCentavos == null ? '—' : formatoPesos(t.esperadoCentavos!), mono: true), 2, true),
                  (celda(t.contadoCentavos == null ? '—' : formatoPesos(t.contadoCentavos!), mono: true), 2, true),
                  (
                    celda(dif == null ? '—' : formatoPesos(dif),
                        mono: true, negrita: true, color: dif == null || dif == 0 ? null : (dif > 0 ? ExColor.verde : ExColor.rojo)),
                    2,
                    true
                  ),
                  (celda(t.retiroCentavos == null ? '—' : formatoPesos(t.retiroCentavos!), mono: true), 2, true),
                  (celda(t.fondoSiguienteCentavos == null ? '—' : formatoPesos(t.fondoSiguienteCentavos!), mono: true), 2, true),
                ],
                par: i.isOdd,
                onDoubleTap: () async {
                  final c = await repos.caja.corteTurno(t.id);
                  final pdf = await ticketCorte(c, contadoCentavos: t.contadoCentavos, fondoSiguienteCentavos: t.fondoSiguienteCentavos);
                  if (mounted) await vistaPrevia(context, pdf, titulo: 'Corte turno ${t.numero}');
                },
              );
            },
          ),
        ),
      ),
      const Padding(
        padding: EdgeInsets.only(top: 8),
        child: Text('Doble clic en un turno para ver e imprimir su corte.', style: TextStyle(color: ExColor.texto2)),
      ),
    ]);
  }
}

/// Cierre de turno: efectivo esperado, cuánto hay (ya escrito con lo
/// esperado, seleccionado para escribir encima), diferencia al momento.
class _CierreTurno extends StatefulWidget {
  const _CierreTurno({required this.esperado, required this.mostrarEsperado});
  final int esperado;
  final bool mostrarEsperado;

  @override
  State<_CierreTurno> createState() => _CierreTurnoState();
}

class _CierreTurnoState extends State<_CierreTurno> {
  late final _hay = TextEditingController(
      text: widget.mostrarEsperado ? (widget.esperado / 100).toStringAsFixed(2) : '');

  @override
  void initState() {
    super.initState();
    _hay.selection = TextSelection(baseOffset: 0, extentOffset: _hay.text.length);
    _hay.addListener(() => setState(() {}));
  }

  @override
  void dispose() {
    _hay.dispose();
    super.dispose();
  }

  void _cerrar() {
    final h = leerPesos(_hay.text);
    if (h == null || h < 0) return aviso(context, 'Escribe cuánto efectivo hay en la caja.');
    Navigator.pop(context, h);
  }

  Future<void> _contar() async {
    final suma = await showDialog<int>(context: context, builder: (_) => const _Conteo());
    if (suma != null && mounted) _hay.text = (suma / 100).toStringAsFixed(2);
  }

  @override
  Widget build(BuildContext context) {
    final hay = leerPesos(_hay.text);
    final dif = hay == null ? null : hay - widget.esperado;
    Widget renglon(String a, Widget b, {Color? fondo}) => Container(
          color: fondo,
          padding: const EdgeInsets.symmetric(horizontal: 16, vertical: 12),
          child: Row(children: [Expanded(child: Text(a, textAlign: TextAlign.center, style: const TextStyle(fontSize: 16))), b]),
        );
    final (mensaje, color, icono) = dif == null
        ? ('Escribe cuánto efectivo hay', ExColor.texto2, Icons.edit_outlined)
        : dif == 0
            ? ('¡Excelente! Todo en orden', ExColor.verde, Icons.check_circle)
            : dif > 0
                ? ('Sobran ${formatoPesos(dif)}', Tono.ambar.color, Icons.info_outline)
                : ('Faltan ${formatoPesos(-dif)}', ExColor.rojo, Icons.warning_amber_rounded);
    return AlertDialog(
      titlePadding: EdgeInsets.zero,
      title: Container(
        color: ExColor.banda,
        padding: const EdgeInsets.symmetric(horizontal: 22, vertical: 14),
        child: Text('CIERRE DE TURNO', style: ExTexto.titulo(22, color: ExColor.bandaTexto)),
      ),
      contentPadding: const EdgeInsets.fromLTRB(0, 14, 0, 0),
      content: SizedBox(
        width: 520,
        child: Column(mainAxisSize: MainAxisSize.min, crossAxisAlignment: CrossAxisAlignment.stretch, children: [
          const Padding(
            padding: EdgeInsets.symmetric(horizontal: 20),
            child: Text('Por favor cuenta el dinero en caja e ingrésalo para proceder con el cierre de turno.'),
          ),
          const SizedBox(height: 14),
          if (widget.mostrarEsperado)
            renglon('Efectivo esperado en caja', Text(formatoPesos(widget.esperado), style: ExTexto.mono(22, peso: FontWeight.w800)),
                fondo: ExColor.concreto),
          renglon(
            '¿Cuánto efectivo hay en caja?',
            SizedBox(
              width: 190,
              child: CampoNumero(controller: _hay, etiqueta: '', autofocus: true, onSubmitted: (_) => _cerrar()),
            ),
          ),
          if (widget.mostrarEsperado) ...[
            renglon(
                'Diferencia',
                Text(dif == null ? '—' : formatoPesos(dif),
                    style: ExTexto.mono(22, peso: FontWeight.w800, color: dif == null || dif == 0 ? ExColor.verde : color)),
                fondo: ExColor.concreto),
            Container(
              padding: const EdgeInsets.symmetric(vertical: 10),
              child: Row(mainAxisAlignment: MainAxisAlignment.center, children: [
                Icon(icono, color: color),
                const SizedBox(width: 8),
                Text(mensaje, style: TextStyle(fontSize: 17, fontWeight: FontWeight.w700, color: color)),
              ]),
            ),
          ],
          Align(
            alignment: Alignment.centerLeft,
            child: Padding(
              padding: const EdgeInsets.only(left: 12),
              child: TextButton.icon(
                  onPressed: _contar, icon: const Icon(Icons.calculate_outlined), label: const Text('Contar billetes y monedas')),
            ),
          ),
        ]),
      ),
      actions: [
        FilledButton.icon(onPressed: _cerrar, icon: const Icon(Icons.lock_outline), label: const Text('Cerrar turno')),
        OutlinedButton(onPressed: () => Navigator.pop(context), child: const Text('Cancelar')),
      ],
    );
  }
}

/// Conteo del efectivo por billetes y monedas.
class _Conteo extends StatefulWidget {
  const _Conteo();

  @override
  State<_Conteo> createState() => _ConteoState();
}

const _denominaciones = [100000, 50000, 20000, 10000, 5000, 2000, 1000, 500, 200, 100, 50];

class _ConteoState extends State<_Conteo> {
  final _ctrls = {for (final d in _denominaciones) d: TextEditingController()};
  final _directo = TextEditingController();

  @override
  void dispose() {
    for (final c in _ctrls.values) {
      c.dispose();
    }
    _directo.dispose();
    super.dispose();
  }

  int get _suma => _ctrls.entries.fold(0, (s, e) => s + (int.tryParse(e.value.text) ?? 0) * e.key);

  @override
  Widget build(BuildContext context) {
    return AlertDialog(
      title: const Text('¿Cuánto dinero hay en la caja?'),
      content: SizedBox(
        width: 560,
        child: Column(mainAxisSize: MainAxisSize.min, crossAxisAlignment: CrossAxisAlignment.stretch, children: [
          const Text('Cuenta billetes y monedas, o escribe el total directo.'),
          const SizedBox(height: 14),
          Wrap(spacing: 10, runSpacing: 10, children: [
            for (final d in _denominaciones)
              SizedBox(
                width: 120,
                child: TextField(
                  controller: _ctrls[d],
                  keyboardType: TextInputType.number,
                  decoration: InputDecoration(labelText: d >= 2000 ? 'Billetes \$${d ~/ 100}' : 'Monedas \$${d / 100 < 1 ? '0.50' : d ~/ 100}'),
                  onChanged: (_) => setState(() {}),
                ),
              ),
          ]),
          const SizedBox(height: 14),
          Text('Suma: ${formatoPesos(_suma)}', style: ExTexto.titulo(20)),
          const SizedBox(height: 14),
          CampoNumero(controller: _directo, etiqueta: 'O escribe el total contado (\$)'),
        ]),
      ),
      actions: [
        TextButton(onPressed: () => Navigator.pop(context), child: const Text('Cancelar')),
        FilledButton(
          onPressed: () {
            final directo = leerPesos(_directo.text);
            Navigator.pop(context, directo ?? _suma);
          },
          child: const Text('Continuar'),
        ),
      ],
    );
  }
}

/// Entrega de caja: cuánto se deja de fondo para el siguiente turno y
/// cuánto se retira.
class _Entrega extends StatefulWidget {
  const _Entrega({required this.contado, required this.esperado, required this.fondoInicial});
  final int contado;
  final int esperado;
  final int fondoInicial;

  @override
  State<_Entrega> createState() => _EntregaState();
}

class _EntregaState extends State<_Entrega> {
  late final _fondo = TextEditingController(
      text: (widget.fondoInicial.clamp(0, widget.contado < 0 ? 0 : widget.contado) / 100).toStringAsFixed(2));

  int get _f => (leerPesos(_fondo.text) ?? 0).clamp(0, widget.contado < 0 ? 0 : widget.contado);

  @override
  void dispose() {
    _fondo.dispose();
    super.dispose();
  }

  @override
  Widget build(BuildContext context) {
    final dif = widget.contado - widget.esperado;
    Widget fila(String a, int b, {Color? color, double t = 17}) => Padding(
          padding: const EdgeInsets.symmetric(vertical: 4),
          child: Row(children: [
            Expanded(child: Text(a, style: TextStyle(fontSize: t))),
            Text(formatoPesos(b), style: ExTexto.mono(t + 2, color: color)),
          ]),
        );
    return AlertDialog(
      title: const Text('Entrega de caja'),
      content: SizedBox(
        width: 460,
        child: Column(mainAxisSize: MainAxisSize.min, crossAxisAlignment: CrossAxisAlignment.stretch, children: [
          fila('Efectivo contado', widget.contado),
          fila(dif >= 0 ? 'Sobrante' : 'Faltante', dif.abs(), color: dif == 0 ? ExColor.verde : (dif > 0 ? ExColor.verde : ExColor.rojo)),
          const Divider(height: 24),
          CampoNumero(
            controller: _fondo,
            etiqueta: 'Dejar de fondo para el siguiente turno (\$)',
            ayuda: 'Dinero para dar cambio que se queda en la caja',
            autofocus: true,
            onChanged: (_) => setState(() {}),
            onSubmitted: (_) => Navigator.pop(context, _f),
          ),
          const SizedBox(height: 14),
          Container(
            padding: const EdgeInsets.all(14),
            decoration: BoxDecoration(
              color: ExColor.banda,
              borderRadius: BorderRadius.circular(12),
              border: Border.all(color: ExColor.borde, width: 1.4),
            ),
            child: Column(children: [
              fila('Se retira de la caja', widget.contado - _f, t: 19),
              fila('Se queda de fondo', _f, t: 19),
            ]),
          ),
          const SizedBox(height: 10),
          const Text('Al cerrar el turno ya no se pueden registrar ventas en él.', style: TextStyle(color: ExColor.texto2)),
        ]),
      ),
      actions: [
        TextButton(onPressed: () => Navigator.pop(context), child: const Text('Cancelar')),
        FilledButton(onPressed: () => Navigator.pop(context, _f), child: const Text('Cerrar turno')),
      ],
    );
  }
}
