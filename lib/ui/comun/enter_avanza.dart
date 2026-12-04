import 'package:flutter/material.dart';
import 'package:flutter/services.dart';

/// En todo el sistema: Enter en un campo de texto pasa al siguiente campo.
/// - Si el campo tiene su propia acción con Enter (buscar, agregar, cobrar),
///   se respeta.
/// - Campos de varias líneas: Enter hace renglón nuevo.
/// - En el último campo: si el formulario está dentro de [EnterGuarda], guarda;
///   si está en una ventana, oprime su botón principal (Guardar, Aceptar…).
/// - Flechas arriba/abajo: campo anterior / siguiente.
/// SUPR en un campo de texto borra todo su contenido.
class EnterAvanza extends StatelessWidget {
  const EnterAvanza({super.key, required this.child});
  final Widget child;

  @override
  Widget build(BuildContext context) =>
      Focus(canRequestFocus: false, skipTraversal: true, onKeyEvent: _tecla, child: child);
}

/// Marca un formulario: Enter en su último campo ejecuta [onGuardar].
class EnterGuarda extends InheritedWidget {
  const EnterGuarda({super.key, required this.onGuardar, required super.child});
  final VoidCallback onGuardar;

  @override
  bool updateShouldNotify(EnterGuarda old) => false;
}

EditableText? _editable(FocusNode n) {
  final c = n.context;
  if (c == null) return null;
  if (c.widget is EditableText) return c.widget as EditableText;
  return c.findAncestorWidgetOfExactType<EditableText>();
}

bool _esCampo(FocusNode n) {
  final e = _editable(n);
  return e != null && e.maxLines == 1 && !e.readOnly && n.canRequestFocus && n.context != null;
}

/// Campo que de verdad se ve (no de una sección escondida).
bool _visible(FocusNode n) {
  var ok = true;
  n.context?.visitAncestorElements((a) {
    final w = a.widget;
    if ((w is Offstage && w.offstage) || (w is Visibility && !w.visible)) {
      ok = false;
      return false;
    }
    return true;
  });
  return ok;
}

/// Orden de captura: renglón por renglón de arriba hacia abajo y, en cada
/// renglón, de izquierda a derecha.
List<FocusNode> _ordenar(List<FocusNode> campos) {
  final l = [...campos]..sort((a, b) => a.rect.center.dy.compareTo(b.rect.center.dy));
  final renglones = <List<FocusNode>>[];
  for (final n in l) {
    final r = renglones.isEmpty ? null : renglones.last;
    if (r != null && (n.rect.center.dy - r.first.rect.center.dy).abs() <= 24) {
      r.add(n);
    } else {
      renglones.add([n]);
    }
  }
  return [
    for (final r in renglones) ...(r..sort((a, b) => a.rect.left.compareTo(b.rect.left))),
  ];
}

KeyEventResult _tecla(FocusNode _, KeyEvent e) {
  if (e is! KeyDownEvent) return KeyEventResult.ignored;
  // SUPR borra todo lo escrito en el campo de una vez (no letra por letra).
  // El punto del teclado numérico con Bloq Num apagado también llega como
  // SUPR: ese no se toca.
  if (e.logicalKey == LogicalKeyboardKey.delete && e.physicalKey != PhysicalKeyboardKey.numpadDecimal) {
    final f = FocusManager.instance.primaryFocus;
    final ed = f == null ? null : _editable(f);
    if (f != null && _esCampo(f) && ed != null && ed.controller.text.isNotEmpty) {
      ed.controller.clear();
      ed.onChanged?.call('');
      return KeyEventResult.handled;
    }
    return KeyEventResult.ignored;
  }
  // Flechas arriba/abajo en un campo de una línea: campo anterior / siguiente
  // (las búsquedas con lista usan sus propias flechas antes de llegar aquí).
  if (e.logicalKey == LogicalKeyboardKey.arrowDown || e.logicalKey == LogicalKeyboardKey.arrowUp) {
    final k = HardwareKeyboard.instance;
    if (k.isShiftPressed || k.isControlPressed || k.isAltPressed) return KeyEventResult.ignored;
    final foco = FocusManager.instance.primaryFocus;
    if (foco == null || !_esCampo(foco)) return KeyEventResult.ignored;
    final orden = _camposEnOrden(foco);
    final i = orden.indexOf(foco);
    final j = i + (e.logicalKey == LogicalKeyboardKey.arrowDown ? 1 : -1);
    if (i < 0 || j < 0 || j >= orden.length) return KeyEventResult.ignored;
    _enfocar(orden[j]);
    return KeyEventResult.handled;
  }
  if (e.logicalKey != LogicalKeyboardKey.enter && e.logicalKey != LogicalKeyboardKey.numpadEnter) {
    return KeyEventResult.ignored;
  }
  final k = HardwareKeyboard.instance;
  if (k.isShiftPressed || k.isControlPressed || k.isAltPressed) return KeyEventResult.ignored;
  final foco = FocusManager.instance.primaryFocus;
  if (foco == null || !_esCampo(foco)) return KeyEventResult.ignored;
  final ed = _editable(foco)!;
  // El campo tiene su propia acción con Enter: se respeta.
  if (ed.onSubmitted != null || ed.onEditingComplete != null) return KeyEventResult.ignored;
  final ctx = foco.context!;
  final orden = _camposEnOrden(foco);
  final i = orden.indexOf(foco);
  if (i >= 0 && i < orden.length - 1) {
    _enfocar(orden[i + 1]);
    return KeyEventResult.handled;
  }
  // Último campo: guardar si el formulario lo permite.
  final g = ctx.findAncestorWidgetOfExactType<EnterGuarda>();
  if (g != null) {
    g.onGuardar();
    return KeyEventResult.handled;
  }
  // En una ventana: el botón principal (Guardar, Aceptar, Agregar…).
  final principal = _botonPrincipal(ctx);
  if (principal != null) {
    principal();
    return KeyEventResult.handled;
  }
  return KeyEventResult.ignored;
}

List<FocusNode> _camposEnOrden(FocusNode foco) {
  final ambito = foco.nearestScope;
  if (ambito == null) return [foco];
  final campos = ambito.traversalDescendants.where((n) => _esCampo(n) && _visible(n)).toList();
  if (!campos.contains(foco)) campos.add(foco);
  return _ordenar(campos);
}

void _enfocar(FocusNode n) {
  n.requestFocus();
  // Selecciona lo que tenga para escribir encima.
  final t = _editable(n)?.controller;
  if (t != null) t.selection = TextSelection(baseOffset: 0, extentOffset: t.text.length);
}

/// Botón principal de la ventana donde está [ctx]: el último FilledButton
/// activo de la ventana (las ventanas ponen Cancelar antes que Guardar).
VoidCallback? _botonPrincipal(BuildContext ctx) {
  Element? ventana;
  ctx.visitAncestorElements((a) {
    if (a.widget is Dialog || a.widget is AlertDialog) {
      ventana = a;
      return false;
    }
    if (a.widget is Scaffold) return false;
    return true;
  });
  final v = ventana;
  if (v == null) return null;
  VoidCallback? encontrado;
  void buscar(Element e) {
    final w = e.widget;
    if (w is FilledButton && w.onPressed != null) encontrado = w.onPressed;
    e.visitChildElements(buscar);
  }

  v.visitChildElements(buscar);
  return encontrado;
}
