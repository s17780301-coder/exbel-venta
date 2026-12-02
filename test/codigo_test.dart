import 'package:exbel_venta/core/texto.dart';
import 'package:flutter_test/flutter_test.dart';

void main() {
  test('limpiarCodigo quita caracteres invisibles y espacios de las orillas', () {
    expect(limpiarCodigo(' 7501055300075\r\n'), '7501055300075');
    expect(limpiarCodigo('﻿7501055300075\t'), '7501055300075');
    expect(limpiarCodigo('7501​055300075'), '7501055300075');
    expect(limpiarCodigo(' .1'), '.1');
    expect(limpiarCodigo('COCA 600'), 'COCA 600');
  });
}
