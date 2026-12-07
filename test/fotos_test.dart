import 'package:exbel_venta/core/fotos.dart';
import 'package:flutter_test/flutter_test.dart';

void main() {
  test('clave: solo códigos seguros para nombre de archivo', () {
    expect(Fotos.clave(' 7501055300075 '), '7501055300075');
    expect(Fotos.clave('PAN-1'), 'PAN-1');
    expect(Fotos.clave('a/b'), '');
    expect(Fotos.clave('..'), '');
    expect(Fotos.clave(''), '');
  });

  test('solo los códigos de barras van al catálogo compartido', () {
    expect(Fotos.esCodigoDeBarras('7501055300075'), isTrue);
    expect(Fotos.esCodigoDeBarras('75010553'), isTrue);
    expect(Fotos.esCodigoDeBarras('123'), isFalse);
    expect(Fotos.esCodigoDeBarras('PAN-1'), isFalse);
  });

  test('sin foto guardada no hay archivo', () {
    expect(Fotos.instancia.archivo('7501055300075'), isNull);
    expect(Fotos.instancia.tieneFoto('PAN'), isFalse);
  });
}
