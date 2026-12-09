// exBel venta: respaldos de la tienda en la nube (espacio privado).
// La caja se identifica con su tienda_id + equipo (deben estar registrados).
// POST {accion:'pedir', tienda_id, equipo, bytes, bytes_original}
//   -> {ruta, url}: dirección firmada para subir el archivo (.db.gz) con PUT.
// POST {accion:'listo', tienda_id, equipo, ruta}
//   -> marca el respaldo como completo y borra los que sobran
//      (se guardan los 7 más nuevos y uno por semana de las últimas 5).
import { createClient } from 'npm:@supabase/supabase-js@2';

const sb = createClient(Deno.env.get('SUPABASE_URL')!, Deno.env.get('SUPABASE_SERVICE_ROLE_KEY')!, {
  auth: { persistSession: false },
});
const BUCKET = 'exbel-respaldos';
const MAXIMO = 45 * 1024 * 1024;
const uuid = /^[0-9a-f]{8}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{12}$/i;
const equipoValido = /^[0-9A-Za-z_-]{3,40}$/;

const json = (o: unknown, status = 200) =>
  new Response(JSON.stringify(o), { status, headers: { 'Content-Type': 'application/json' } });

function sello(d = new Date()): string {
  const p = (n: number) => String(n).padStart(2, '0');
  return `${d.getUTCFullYear()}${p(d.getUTCMonth() + 1)}${p(d.getUTCDate())}-${p(d.getUTCHours())}${p(d.getUTCMinutes())}${p(d.getUTCSeconds())}`;
}

Deno.serve(async (req) => {
  try {
    if (req.method !== 'POST') return json({ error: 'método no permitido' }, 405);
    const b = await req.json().catch(() => null);
    const tienda = String(b?.tienda_id ?? '');
    const equipo = String(b?.equipo ?? '');
    if (!uuid.test(tienda) || !equipoValido.test(equipo)) return json({ error: 'datos inválidos' }, 400);
    const { data: ok } = await sb.rpc('exbel_respaldo_equipo_ok', { p_tienda_id: tienda, p_equipo: equipo });
    if (ok !== true) return json({ error: 'equipo no registrado' }, 403);

    if (b?.accion === 'pedir') {
      const bytes = Number(b?.bytes ?? 0);
      const original = Number(b?.bytes_original ?? 0);
      const ruta = `${tienda}/${equipo}/${sello()}.db.gz`;
      if (!(bytes > 0) || bytes > MAXIMO) {
        await sb.rpc('exbel_respaldo_registrar', {
          p_tienda_id: tienda, p_equipo: equipo, p_ruta: ruta, p_bytes: bytes, p_bytes_original: original, p_estado: 'muy_grande',
        });
        return json({ error: 'respaldo demasiado grande', bytes }, 413);
      }
      const { data, error } = await sb.storage.from(BUCKET).createSignedUploadUrl(ruta);
      if (error || !data) return json({ error: error?.message ?? 'no se pudo preparar' }, 500);
      await sb.rpc('exbel_respaldo_registrar', {
        p_tienda_id: tienda, p_equipo: equipo, p_ruta: ruta, p_bytes: bytes, p_bytes_original: original, p_estado: 'pendiente',
      });
      return json({ ruta, url: data.signedUrl });
    }

    if (b?.accion === 'listo') {
      const ruta = String(b?.ruta ?? '');
      if (!ruta.startsWith(`${tienda}/${equipo}/`)) return json({ error: 'ruta inválida' }, 400);
      const carpeta = `${tienda}/${equipo}`;
      const nombre = ruta.slice(carpeta.length + 1);
      const { data: lista } = await sb.storage.from(BUCKET).list(carpeta, { search: nombre });
      if (!lista?.some((o) => o.name === nombre)) return json({ error: 'el archivo no llegó' }, 409);
      const { data: sobran } = await sb.rpc('exbel_respaldo_listo', { p_tienda_id: tienda, p_equipo: equipo, p_ruta: ruta });
      const rutas = ((sobran ?? []) as unknown[])
        .map((x) => (x !== null && typeof x === 'object' ? String(Object.values(x as Record<string, unknown>)[0]) : String(x)))
        .filter((x) => x.startsWith(`${carpeta}/`));
      if (rutas.length) {
        await sb.storage.from(BUCKET).remove(rutas);
        await sb.rpc('exbel_respaldo_borrar', { p_rutas: rutas });
      }
      return json({ guardado: true, borrados: rutas.length });
    }
    return json({ error: 'acción desconocida' }, 400);
  } catch (err) {
    return json({ error: String((err as Error)?.message ?? err) }, 500);
  }
});
