import 'package:sqflite_common_ffi/sqflite_ffi.dart';

import '../core/db.dart';
import '../core/errores.dart';
import '../core/ids.dart';
import '../core/texto.dart';
import '../models/modelos.dart';

class MovimientoInventario {
  MovimientoInventario({required this.fecha, required this.producto, required this.tipo,
      required this.habia, required this.cantidad, required this.hay, required this.descripcion,
      this.cajero, this.costoCentavos = 0});
  final DateTime fecha;
  final String producto;
  final String tipo;
  final double habia;
  final double cantidad;
  final double hay;
  final String descripcion;
  final String? cajero;
  final int costoCentavos;
}

const _selectProducto = '''
  SELECT p.*, d.nombre AS departamento_nombre
  FROM productos p LEFT JOIN departamentos d ON d.id = p.departamento_id''';

class ProductosRepo {
  ProductosRepo(this.db);
  final Database db;

  // ---------------- Departamentos ----------------

  Future<List<Departamento>> departamentos() async =>
      (await db.query('departamentos', orderBy: 'nombre')).map(Departamento.desdeMapa).toList();

  Future<Departamento> guardarDepartamento({String? id, required String nombre}) async {
    nombre = nombre.trim();
    if (nombre.isEmpty) throw const ErrorNegocio('Escribe el nombre del departamento.');
    final rep = await db.query('departamentos',
        where: 'LOWER(nombre) = LOWER(?) AND id <> ?', whereArgs: [nombre, id ?? '']);
    if (rep.isNotEmpty) throw ErrorNegocio('Ya existe el departamento "$nombre".');
    final d = Departamento(id: id ?? nuevoId(), nombre: nombre);
    await guardarFila(db, 'departamentos', {'id': d.id, 'nombre': d.nombre});
    return d;
  }

  Future<void> eliminarDepartamento(String id) async {
    await db.transaction((tx) async {
      await tx.update('productos', {'departamento_id': null, 'actualizado': ahoraUtc(), 'sincronizado': 0},
          where: 'departamento_id = ?', whereArgs: [id]);
      await tx.delete('departamentos', where: 'id = ?', whereArgs: [id]);
    });
  }

  // ---------------- Productos ----------------

  Future<Producto?> porId(String id) async {
    final f = await db.rawQuery('$_selectProducto WHERE p.id = ?', [id]);
    return f.isEmpty ? null : Producto.desdeMapa(f.first);
  }

  /// Busca por código exacto (lector de código de barras).
  Future<Producto?> porCodigo(String codigo) async {
    codigo = limpiarCodigo(codigo);
    if (codigo.isEmpty) return null;
    var f = await db.rawQuery(
        '$_selectProducto WHERE p.activo = 1 AND p.codigo = ? COLLATE NOCASE LIMIT 1', [codigo]);
    if (f.isNotEmpty) return Producto.desdeMapa(f.first);
    // Respaldos por si el código guardado no quedó idéntico al que manda el
    // lector (solo si hay un único producto que coincida):
    // 1) caracteres invisibles o espacios guardados con el código;
    final limpio = codigoLimpioSql.replaceAll('codigo', 'p.codigo');
    f = await db.rawQuery('$_selectProducto WHERE p.activo = 1 AND $limpio = ? COLLATE NOCASE LIMIT 2', [codigo]);
    if (f.length == 1) return Producto.desdeMapa(f.first);
    if (!RegExp(r'^\d{6,}$').hasMatch(codigo)) return null;
    // 2) ceros a la izquierda (UPC de 12 dígitos contra EAN de 13);
    final sinCeros = codigo.replaceFirst(RegExp(r'^0+'), '');
    f = await db.rawQuery(
        "$_selectProducto WHERE p.activo = 1 AND p.codigo GLOB '[0-9]*' AND LTRIM($limpio, '0') = ? LIMIT 2", [sinCeros]);
    if (f.length == 1) return Producto.desdeMapa(f.first);
    // 3) código guardado sin el último dígito (dígito verificador), solo en
    //    códigos de barras de verdad (8 dígitos o más).
    if (codigo.length < 8) return null;
    f = await db.rawQuery(
        '$_selectProducto WHERE p.activo = 1 AND LENGTH($limpio) >= 7 AND $limpio = ? LIMIT 2', [codigo.substring(0, codigo.length - 1)]);
    if (f.length == 1) return Producto.desdeMapa(f.first);
    return null;
  }

  /// Búsqueda inteligente: sin importar acentos ni mayúsculas, todas las
  /// palabras deben aparecer (en cualquier orden). Con [porUso] salen primero
  /// el código exacto, los que empiezan con lo escrito y, entre ellos, los que
  /// más se venden.
  Future<List<Producto>> buscar(String texto,
      {String? departamentoId, bool soloBajos = false, bool soloFavoritos = false, bool porUso = false, int limite = 300}) async {
    final where = <String>['p.activo = 1'];
    final args = <Object?>[];
    final limpio = texto.trim().replaceAll('%', ' ');
    final palabras = sinAcentos(limpio).split(' ').where((x) => x.isNotEmpty).toList();
    for (final w in palabras) {
      where.add('p.busqueda LIKE ?');
      args.add('%$w%');
    }
    if (departamentoId != null) {
      where.add('p.departamento_id = ?');
      args.add(departamentoId);
    }
    if (soloBajos) where.add('p.usa_inventario = 1 AND p.minimo > 0 AND p.existencia <= p.minimo');
    if (soloFavoritos) where.add('p.favorito = 1');
    var orden = 'p.descripcion';
    final ordenArgs = <Object?>[];
    if (porUso) {
      final primera = palabras.isEmpty ? '' : palabras.first;
      orden = 'CASE WHEN p.codigo = ? THEN 0 WHEN p.busqueda LIKE ? THEN 1 WHEN p.busqueda LIKE ? THEN 2 ELSE 3 END, '
          '(p.busquedas + (SELECT COUNT(*) FROM venta_detalle vd WHERE vd.producto_id = p.id)) DESC, p.favorito DESC, p.descripcion';
      ordenArgs
        ..add(limpio)
        ..add('$primera%')
        ..add('% $primera%');
    }
    final f = await db.rawQuery(
        '$_selectProducto WHERE ${where.join(' AND ')} ORDER BY $orden LIMIT $limite', [...args, ...ordenArgs]);
    return f.map(Producto.desdeMapa).toList();
  }

  /// Suma uno a las veces que se eligió en el buscador (los más buscados
  /// salen primero).
  Future<void> registrarBusqueda(String id) =>
      db.rawUpdate('UPDATE productos SET busquedas = busquedas + 1 WHERE id = ?', [id]);

  /// Códigos de barras del catálogo activo (para precargar las fotos).
  /// Primero los más vendidos/buscados.
  Future<List<String>> codigosDeBarras() async {
    final filas = await db.rawQuery(
        "SELECT codigo FROM productos WHERE activo = 1 AND length(codigo) BETWEEN 8 AND 14 ORDER BY busquedas DESC, descripcion");
    return [for (final f in filas) (f['codigo'] as String?) ?? ''].where((c) => RegExp(r'^\d{8,14}$').hasMatch(c)).toList();
  }

  Future<int> contar() async =>
      (await db.rawQuery('SELECT COUNT(*) AS n FROM productos WHERE activo = 1')).first['n'] as int;

  /// Guarda el producto. La existencia inicial (solo al crearlo) entra como
  /// movimiento de inventario.
  Future<Producto> guardar(Producto p, {double existenciaInicial = 0, String? cajeroId}) async {
    if (p.descripcion.trim().isEmpty) throw const ErrorNegocio('Escribe la descripción del producto.');
    if (p.precioCentavos <= 0 && !p.esKit) throw const ErrorNegocio('Escribe el precio de venta.');
    if (limpiarCodigo(p.codigo).isNotEmpty) {
      final rep = await db.query('productos',
          where: '$codigoLimpioSql = ? COLLATE NOCASE AND activo = 1 AND id <> ?', whereArgs: [limpiarCodigo(p.codigo), p.id]);
      if (rep.isNotEmpty) {
        throw ErrorNegocio('El código ${p.codigo} ya es de "${rep.first['descripcion']}".');
      }
    }
    if (p.tieneMayoreo && p.mayoreoCentavos >= p.precioCentavos) {
      throw const ErrorNegocio('El precio de mayoreo debe ser menor al precio normal.');
    }
    final nuevo = (await db.query('productos', where: 'id = ?', whereArgs: [p.id])).isEmpty;
    await db.transaction((tx) async {
      final m = p.aMapa();
      m['codigo'] = limpiarCodigo(p.codigo);
      m['busqueda'] = textoBusqueda(p.descripcion, m['codigo']! as String);
      if (nuevo) m['existencia'] = 0.0;
      await guardarFila(tx, 'productos', m);
      if (nuevo && existenciaInicial != 0) {
        await moverInventario(tx,
            productoId: p.id,
            cantidad: existenciaInicial,
            tipo: 'Inicial',
            descripcion: 'Existencia inicial',
            costoCentavos: p.costoCentavos,
            cajeroId: cajeroId);
      }
    });
    return (await porId(p.id))!;
  }

  /// Otro producto activo con el mismo código (sin importar espacios ni
  /// mayúsculas). [excepto]: el que se está editando.
  Future<Producto?> conCodigo(String codigo, {String? excepto}) async {
    codigo = limpiarCodigo(codigo);
    if (codigo.isEmpty) return null;
    final limpio = codigoLimpioSql.replaceAll('codigo', 'p.codigo');
    final f = await db.rawQuery(
        '$_selectProducto WHERE p.activo = 1 AND $limpio = ? COLLATE NOCASE AND p.id <> ? LIMIT 1', [codigo, excepto ?? '']);
    return f.isEmpty ? null : Producto.desdeMapa(f.first);
  }

  /// Otro producto activo con el mismo nombre (sin acentos, mayúsculas ni
  /// espacios de más).
  Future<Producto?> conNombre(String descripcion, {String? excepto}) async {
    final n = sinAcentos(descripcion);
    if (n.isEmpty) return null;
    final f = await db.rawQuery('$_selectProducto WHERE p.activo = 1 AND p.busqueda LIKE ? AND p.id <> ?', ['$n%', excepto ?? '']);
    for (final m in f) {
      final p = Producto.desdeMapa(m);
      if (sinAcentos(p.descripcion) == n) return p;
    }
    return null;
  }

  /// Productos repetidos que ya están en el catálogo: grupos con el mismo
  /// código o el mismo nombre.
  Future<List<({String motivo, List<Producto> productos})>> duplicados() async {
    final todos = (await db.rawQuery('$_selectProducto WHERE p.activo = 1 ORDER BY p.descripcion'))
        .map(Producto.desdeMapa)
        .toList();
    final porCodigo = <String, List<Producto>>{};
    final porNombre = <String, List<Producto>>{};
    for (final p in todos) {
      final c = p.codigo.trim().toLowerCase();
      if (c.isNotEmpty) porCodigo.putIfAbsent(c, () => []).add(p);
      porNombre.putIfAbsent(sinAcentos(p.descripcion), () => []).add(p);
    }
    final grupos = <({String motivo, List<Producto> productos})>[];
    final vistos = <String>{};
    for (final e in porCodigo.entries) {
      if (e.value.length < 2) continue;
      grupos.add((motivo: 'Mismo código: ${e.value.first.codigo.trim()}', productos: e.value));
      vistos.add(e.value.map((p) => p.id).toList().join(','));
    }
    for (final e in porNombre.entries) {
      if (e.value.length < 2 || e.key.isEmpty) continue;
      if (vistos.contains(e.value.map((p) => p.id).toList().join(','))) continue;
      grupos.add((motivo: 'Mismo nombre: ${e.value.first.descripcion}', productos: e.value));
    }
    return grupos;
  }

  /// Los productos no se borran (tienen ventas); se dan de baja.
  Future<void> eliminar(String id) async {
    await db.update('productos', {'activo': 0, 'actualizado': ahoraUtc(), 'sincronizado': 0},
        where: 'id = ?', whereArgs: [id]);
  }

  /// Cambia cómo se venden varios productos: 'unidad' (pieza) o 'granel'.
  /// Los paquetes (kits) no se cambian.
  Future<int> cambiarTipo(List<String> ids, String tipo) async {
    var n = 0;
    for (final id in ids) {
      n += await db.update('productos', {'tipo': tipo, 'actualizado': ahoraUtc(), 'sincronizado': 0},
          where: "id = ? AND tipo != 'kit'", whereArgs: [id]);
    }
    return n;
  }

  Future<void> marcarFavorito(String id, bool favorito) async {
    await db.update('productos', {'favorito': favorito ? 1 : 0, 'actualizado': ahoraUtc(), 'sincronizado': 0},
        where: 'id = ?', whereArgs: [id]);
  }

  /// Cambia los precios de varios productos a la vez: por porcentaje sobre
  /// el precio actual o recalculando con una ganancia sobre el costo.
  Future<int> cambiarPrecios(List<String> ids, {double? porcentaje, double? gananciaSobreCosto}) async {
    var n = 0;
    await db.transaction((tx) async {
      for (final id in ids) {
        final f = await tx.query('productos', where: 'id = ?', whereArgs: [id]);
        if (f.isEmpty) continue;
        final precio = f.first['precio_centavos'] as int;
        final costo = f.first['costo_centavos'] as int;
        int nuevo;
        if (porcentaje != null) {
          nuevo = (precio * (1 + porcentaje / 100)).round();
        } else if (gananciaSobreCosto != null && costo > 0) {
          nuevo = (costo * (1 + gananciaSobreCosto / 100)).round();
        } else {
          continue;
        }
        await tx.update('productos', {'precio_centavos': nuevo, 'actualizado': ahoraUtc(), 'sincronizado': 0},
            where: 'id = ?', whereArgs: [id]);
        n++;
      }
    });
    return n;
  }

  // ---------------- Kits ----------------

  Future<List<Componente>> componentes(String kitId) async {
    final f = await db.rawQuery('''
      SELECT k.producto_id, k.cantidad, p.descripcion, p.precio_centavos
      FROM kit_componentes k JOIN productos p ON p.id = k.producto_id
      WHERE k.kit_id = ? ORDER BY p.descripcion''', [kitId]);
    return f
        .map((m) => Componente(
              productoId: m['producto_id'] as String,
              descripcion: m['descripcion'] as String,
              cantidad: (m['cantidad'] as num).toDouble(),
              precioCentavos: m['precio_centavos'] as int,
            ))
        .toList();
  }

  Future<void> guardarComponentes(String kitId, List<Componente> lista) async {
    if (lista.any((c) => c.productoId == kitId)) {
      throw const ErrorNegocio('Un paquete no puede contenerse a sí mismo.');
    }
    await db.transaction((tx) async {
      await tx.delete('kit_componentes', where: 'kit_id = ?', whereArgs: [kitId]);
      for (final c in lista) {
        await tx.insert('kit_componentes',
            {'kit_id': kitId, 'producto_id': c.productoId, 'cantidad': c.cantidad});
      }
    });
  }

  // ---------------- Promociones ----------------

  Future<List<Promocion>> promociones({bool soloActivas = false}) async {
    final f = await db.query('promociones', where: soloActivas ? 'activa = 1' : null, orderBy: 'nombre');
    return f.map(Promocion.desdeMapa).toList();
  }

  Future<Promocion?> promocionDe(String productoId) async {
    final f = await db.query('promociones',
        where: 'producto_id = ? AND activa = 1', whereArgs: [productoId], limit: 1);
    return f.isEmpty ? null : Promocion.desdeMapa(f.first);
  }

  Future<void> guardarPromocion(Promocion p) async {
    if (p.cantidad < 2) throw const ErrorNegocio('La promoción debe ser de 2 piezas o más.');
    if (p.precioCentavos <= 0) throw const ErrorNegocio('Escribe el precio de la promoción.');
    await db.transaction((tx) async {
      if (p.activa) {
        await tx.update('promociones', {'activa': 0, 'actualizado': ahoraUtc(), 'sincronizado': 0},
            where: 'producto_id = ? AND id <> ?', whereArgs: [p.productoId, p.id]);
      }
      await guardarFila(tx, 'promociones', {
        'id': p.id,
        'producto_id': p.productoId,
        'nombre': p.nombre,
        'cantidad': p.cantidad,
        'precio_centavos': p.precioCentavos,
        'activa': p.activa ? 1 : 0,
      });
    });
  }

  Future<void> eliminarPromocion(String id) => db.delete('promociones', where: 'id = ?', whereArgs: [id]);

  // ---------------- Inventario ----------------

  /// Entrada de mercancía. Actualiza el costo (último o promedio) y, si se
  /// indica, el precio de venta.
  Future<void> agregarInventario(String productoId, double cantidad,
      {int? costoCentavos,
      int? nuevoPrecioCentavos,
      int? nuevoMayoreoCentavos,
      double? nuevoMayoreoDesde,
      bool costoPromedio = false,
      String? cajeroId}) async {
    if (cantidad <= 0) throw const ErrorNegocio('La cantidad debe ser mayor a cero.');
    await db.transaction((tx) async {
      final f = await tx.query('productos', where: 'id = ?', whereArgs: [productoId]);
      if (f.isEmpty) throw const ErrorNegocio('No se encontró el producto.');
      if (f.first['usa_inventario'] != 1) {
        throw const ErrorNegocio('Este producto no usa inventario. Actívalo en el producto.');
      }
      final cambios = <String, Object?>{};
      if (costoCentavos != null && costoCentavos > 0) {
        final antes = f.first['costo_centavos'] as int;
        final exist = (f.first['existencia'] as num).toDouble();
        cambios['costo_centavos'] = costoPromedio && exist > 0 && antes > 0
            ? ((antes * exist + costoCentavos * cantidad) / (exist + cantidad)).round()
            : costoCentavos;
      }
      if (nuevoPrecioCentavos != null && nuevoPrecioCentavos > 0) cambios['precio_centavos'] = nuevoPrecioCentavos;
      // Mayoreo: 0 lo quita.
      if (nuevoMayoreoCentavos != null && nuevoMayoreoCentavos >= 0) cambios['mayoreo_centavos'] = nuevoMayoreoCentavos;
      if (nuevoMayoreoDesde != null && nuevoMayoreoDesde >= 0) cambios['mayoreo_desde'] = nuevoMayoreoDesde;
      if (cambios.isNotEmpty) {
        await tx.update('productos', {...cambios, 'actualizado': ahoraUtc(), 'sincronizado': 0},
            where: 'id = ?', whereArgs: [productoId]);
      }
      await moverInventario(tx,
          productoId: productoId,
          cantidad: cantidad,
          tipo: 'Entrada',
          descripcion: 'Entrada de mercancía',
          costoCentavos: costoCentavos ?? (f.first['costo_centavos'] as int),
          cajeroId: cajeroId);
    });
  }

  /// Ajuste por conteo físico: deja la existencia en `nuevaExistencia`.
  Future<void> ajustarInventario(String productoId, double nuevaExistencia,
      {String motivo = 'Ajuste', String? cajeroId}) async {
    await db.transaction((tx) async {
      final f = await tx.query('productos', where: 'id = ?', whereArgs: [productoId]);
      if (f.isEmpty) throw const ErrorNegocio('No se encontró el producto.');
      final actual = (f.first['existencia'] as num).toDouble();
      await moverInventario(tx,
          productoId: productoId,
          cantidad: nuevaExistencia - actual,
          tipo: 'Ajuste',
          descripcion: motivo,
          costoCentavos: f.first['costo_centavos'] as int,
          cajeroId: cajeroId);
    });
  }

  /// Salida sin venta: merma, caducado, consumo propio.
  Future<void> salidaInventario(String productoId, double cantidad,
      {String motivo = 'Merma', String? cajeroId}) async {
    if (cantidad <= 0) throw const ErrorNegocio('La cantidad debe ser mayor a cero.');
    await db.transaction((tx) async {
      final f = await tx.query('productos', columns: ['costo_centavos'], where: 'id = ?', whereArgs: [productoId]);
      await moverInventario(tx,
          productoId: productoId,
          cantidad: -cantidad,
          tipo: 'Salida',
          descripcion: motivo,
          costoCentavos: f.isEmpty ? 0 : f.first['costo_centavos'] as int,
          cajeroId: cajeroId);
    });
  }

  Future<List<MovimientoInventario>> movimientos(
      {String? productoId, DateTime? desde, DateTime? hasta, String? tipo, int limite = 1000}) async {
    final where = <String>['1 = 1'];
    final args = <Object?>[];
    if (productoId != null) {
      where.add('m.producto_id = ?');
      args.add(productoId);
    }
    if (desde != null) {
      where.add('m.fecha >= ?');
      args.add(desde.toIso8601String());
    }
    if (hasta != null) {
      where.add('m.fecha < ?');
      args.add(hasta.toIso8601String());
    }
    if (tipo != null) {
      where.add('m.tipo = ?');
      args.add(tipo);
    }
    final f = await db.rawQuery('''
      SELECT m.*, p.descripcion AS producto, c.nombre AS cajero
      FROM movimientos_inventario m
      JOIN productos p ON p.id = m.producto_id
      LEFT JOIN cajeros c ON c.id = m.cajero_id
      WHERE ${where.join(' AND ')}
      ORDER BY m.fecha DESC LIMIT $limite''', args);
    return f
        .map((m) => MovimientoInventario(
              fecha: DateTime.parse(m['fecha'] as String),
              producto: m['producto'] as String,
              tipo: m['tipo'] as String,
              habia: (m['habia'] as num).toDouble(),
              cantidad: (m['cantidad'] as num).toDouble(),
              hay: (m['hay'] as num).toDouble(),
              descripcion: m['descripcion'] as String,
              cajero: m['cajero'] as String?,
              costoCentavos: m['costo_centavos'] as int,
            ))
        .toList();
  }

  /// (piezas, costo del inventario, valor a precio de venta)
  Future<(double, int, int)> valorInventario({String? departamentoId}) async {
    final f = await db.rawQuery('''
      SELECT COALESCE(SUM(existencia), 0) AS piezas,
             COALESCE(SUM(existencia * costo_centavos), 0) AS costo,
             COALESCE(SUM(existencia * precio_centavos), 0) AS venta
      FROM productos
      WHERE activo = 1 AND usa_inventario = 1 AND existencia > 0
      ${departamentoId == null ? '' : 'AND departamento_id = ?'}''',
        [if (departamentoId != null) departamentoId]);
    final m = f.first;
    return ((m['piezas'] as num).toDouble(), (m['costo'] as num).round(), (m['venta'] as num).round());
  }
}
