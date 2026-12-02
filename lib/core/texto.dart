/// Texto para buscar: minúsculas y sin acentos ("Azúcar" -> "azucar").
String sinAcentos(String s) {
  const cambios = {'á': 'a', 'é': 'e', 'í': 'i', 'ó': 'o', 'ú': 'u', 'ü': 'u', 'ñ': 'n', 'à': 'a', 'è': 'e', 'ì': 'i', 'ò': 'o', 'ù': 'u'};
  final b = StringBuffer();
  for (final ch in s.toLowerCase().split('')) {
    b.write(cambios[ch] ?? ch);
  }
  return b.toString().replaceAll(RegExp(r'\s+'), ' ').trim();
}

/// Lo que se guarda en productos.busqueda.
String textoBusqueda(String descripcion, String codigo) => sinAcentos('$descripcion $codigo');

/// Código de barras limpio: sin espacios al principio o al final ni
/// caracteres invisibles (tabulador, saltos de línea, espacio duro, marcas de
/// ancho cero) que a veces vienen al importar o copiar códigos.
String limpiarCodigo(String s) => s
    .replaceAll('\u00A0', ' ')
    .replaceAll(RegExp(r'[\u0000-\u001F\u007F\u200B-\u200D\u2060\uFEFF]'), '')
    .trim();
