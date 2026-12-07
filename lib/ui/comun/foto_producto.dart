import 'package:file_picker/file_picker.dart';
import 'package:flutter/material.dart';

import '../../core/fotos.dart';
import 'dialogos.dart';
import 'ex_ui.dart';

/// Foto chica del producto. Si no hay, muestra [sustituto] y pide la foto al
/// catálogo en segundo plano: cuando llega, se pone sola.
class FotoProducto extends StatelessWidget {
  const FotoProducto(this.codigo, {super.key, this.tamano = 40, this.sustituto, this.pedir = true});
  final String codigo;
  final double tamano;
  final Widget? sustituto;
  final bool pedir;

  @override
  Widget build(BuildContext context) {
    return ValueListenableBuilder<int>(
      valueListenable: Fotos.instancia.cambios,
      builder: (context, _, __) {
        final f = Fotos.instancia.archivo(codigo);
        if (f == null) {
          if (pedir) Fotos.instancia.pedir(codigo);
          return sustituto ?? SizedBox(width: tamano, height: tamano);
        }
        return Container(
          width: tamano,
          height: tamano,
          decoration: BoxDecoration(
            color: Colors.white,
            borderRadius: BorderRadius.circular(tamano * 0.2),
            border: Border.all(color: ExEstilo.linea),
          ),
          clipBehavior: Clip.antiAlias,
          padding: const EdgeInsets.all(2),
          child: Image.file(
            f,
            fit: BoxFit.contain,
            cacheWidth: (tamano * 2.5).round(),
            gaplessPlayback: true,
            errorBuilder: (_, __, ___) => sustituto ?? const SizedBox(),
          ),
        );
      },
    );
  }
}

/// Foto en la ficha del producto: ver, elegir de la computadora, buscar en
/// internet o quitar. [codigo] da el código que tiene escrito la ficha.
class EditorFoto extends StatefulWidget {
  const EditorFoto({super.key, required this.codigo});
  final String Function() codigo;

  @override
  State<EditorFoto> createState() => _EditorFotoState();
}

class _EditorFotoState extends State<EditorFoto> {
  bool _buscando = false;

  Future<void> _elegir() async {
    final c = widget.codigo();
    if (Fotos.clave(c).isEmpty) return aviso(context, 'Primero escribe el código del producto.');
    final r = await FilePicker.platform.pickFiles(type: FileType.image);
    final ruta = r?.files.single.path;
    if (ruta == null || !mounted) return;
    final error = await Fotos.instancia.ponerPropia(c, ruta);
    if (!mounted) return;
    aviso(context, error ?? 'Foto guardada.');
  }

  Future<void> _buscar() async {
    final c = widget.codigo();
    if (!Fotos.esCodigoDeBarras(Fotos.clave(c))) {
      return aviso(context, 'Solo se buscan en internet los códigos de barras (8 a 14 números). Elige una imagen de la computadora.');
    }
    setState(() => _buscando = true);
    final r = await Fotos.instancia.buscarAhora(c);
    if (!mounted) return;
    setState(() => _buscando = false);
    aviso(
        context,
        switch (r) {
          true => 'Foto encontrada.',
          false => 'No hay foto de este código en internet. Puedes elegir una imagen de la computadora.',
          null => 'No hay conexión a internet. Intenta más tarde.',
        });
  }

  Future<void> _quitar() async {
    await Fotos.instancia.quitar(widget.codigo());
    if (mounted) aviso(context, 'Foto quitada.');
  }

  @override
  Widget build(BuildContext context) {
    return ValueListenableBuilder<int>(
      valueListenable: Fotos.instancia.cambios,
      builder: (context, _, __) {
        final c = widget.codigo();
        final hay = Fotos.instancia.tieneFoto(c);
        return Row(children: [
          Container(
            width: 96,
            height: 96,
            decoration: BoxDecoration(
              color: Colors.white,
              borderRadius: BorderRadius.circular(14),
              border: Border.all(color: ExEstilo.linea),
            ),
            clipBehavior: Clip.antiAlias,
            child: hay
                ? FotoProducto(c, tamano: 96, pedir: false)
                : const Center(
                    child: Text('Sin foto', textAlign: TextAlign.center, style: TextStyle(fontSize: 12, color: ExEstilo.texto2))),
          ),
          const SizedBox(width: 16),
          Expanded(
            child: Wrap(spacing: 8, runSpacing: 8, crossAxisAlignment: WrapCrossAlignment.center, children: [
              OutlinedButton.icon(
                onPressed: _elegir,
                icon: const Icon(Icons.image_outlined),
                label: Text(hay ? 'Cambiar foto' : 'Elegir imagen'),
              ),
              OutlinedButton.icon(
                onPressed: _buscando ? null : _buscar,
                icon: _buscando
                    ? const SizedBox(width: 16, height: 16, child: CircularProgressIndicator(strokeWidth: 2))
                    : const Icon(Icons.travel_explore_rounded),
                label: const Text('Buscar en internet'),
              ),
              if (hay) TextButton(onPressed: _quitar, child: const Text('Quitar foto')),
            ]),
          ),
        ]);
      },
    );
  }
}
