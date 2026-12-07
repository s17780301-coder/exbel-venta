// exBel venta: catálogo compartido de fotos de productos, por código de barras.
// Solo códigos de barras reales (8 a 14 dígitos): los códigos internos de cada
// tienda ("123", "PAN") no se comparten porque en otra tienda son otra cosa.
// GET  ?c=CODIGO  -> la foto (JPEG). Si exBel no la tiene, la busca en
//                   Open Food Facts / Open Products Facts / Open Beauty Facts,
//                   la guarda para todas las tiendas y la regresa. 404 si no hay.
// POST {codigo, equipo, imagen(base64)} -> una tienda aporta la foto de un
//                   producto que el catálogo no tiene.
import { createClient } from 'npm:@supabase/supabase-js@2';

const sb = createClient(Deno.env.get('SUPABASE_URL')!, Deno.env.get('SUPABASE_SERVICE_ROLE_KEY')!, {
  auth: { persistSession: false },
});
const BUCKET = 'exbel-fotos';
const UA = 'exBelVenta/1.0 (punto de venta para tiendas; wa.me/522221119227)';
const FUENTES: [string, string][] = [
  ['openfoodfacts', 'https://world.openfoodfacts.org'],
  ['openproductsfacts', 'https://world.openproductsfacts.org'],
  ['openbeautyfacts', 'https://world.openbeautyfacts.org'],
];
const esBarras = (c: string) => /^\d{8,14}$/.test(c);
const esJpeg = (b: Uint8Array) => b.length > 3 && b[0] === 0xff && b[1] === 0xd8;
const esPng = (b: Uint8Array) => b.length > 8 && b[0] === 0x89 && b[1] === 0x50 && b[2] === 0x4e && b[3] === 0x47;

const foto = (b: Uint8Array) =>
  new Response(b, { headers: { 'Content-Type': 'image/jpeg', 'Cache-Control': 'public, max-age=604800' } });
const json = (o: unknown, status = 200) =>
  new Response(JSON.stringify(o), { status, headers: { 'Content-Type': 'application/json' } });

async function delCatalogo(c: string): Promise<Uint8Array | null> {
  const { data, error } = await sb.storage.from(BUCKET).download(`${c}.jpg`);
  if (error || !data) return null;
  return new Uint8Array(await data.arrayBuffer());
}

/** Deja la foto en JPEG de máximo 400 px, fondo blanco. */
async function achicar(b: Uint8Array): Promise<Uint8Array | null> {
  try {
    const { Image } = await import('https://deno.land/x/imagescript@1.3.0/mod.ts');
    // deno-lint-ignore no-explicit-any
    const im: any = await Image.decode(b);
    const max = 400;
    if (im.width > max || im.height > max) {
      if (im.width >= im.height) im.resize(max, Image.RESIZE_AUTO);
      else im.resize(Image.RESIZE_AUTO, max);
    }
    const fondo = new Image(im.width, im.height).fill(0xffffffff);
    fondo.composite(im, 0, 0);
    return await fondo.encodeJPEG(80);
  } catch (_) {
    return esJpeg(b) && b.length <= 400 * 1024 ? b : null;
  }
}

function variantes(c: string): string[] {
  const v = [c];
  if (c.length === 12) v.push('0' + c);
  if (c.length === 13 && c.startsWith('0')) v.push(c.slice(1));
  return v;
}

async function buscarFuera(c: string): Promise<{ b: Uint8Array; fuente: string } | null> {
  for (const [fuente, base] of FUENTES) {
    for (const v of variantes(c)) {
      try {
        const r = await fetch(`${base}/api/v2/product/${v}.json?fields=image_front_url,image_url`, {
          headers: { 'User-Agent': UA },
          signal: AbortSignal.timeout(7000),
        });
        if (!r.ok) { await r.body?.cancel(); continue; }
        const j = await r.json();
        const url: string | undefined = j?.product?.image_front_url || j?.product?.image_url;
        if (j?.status !== 1 || !url) continue;
        const ri = await fetch(url, { headers: { 'User-Agent': UA }, signal: AbortSignal.timeout(10000) });
        if (!ri.ok) { await ri.body?.cancel(); continue; }
        const crudo = new Uint8Array(await ri.arrayBuffer());
        if (crudo.length > 4 * 1024 * 1024) continue;
        const b = await achicar(crudo);
        if (b) return { b, fuente };
      } catch (_) {
        // siguiente fuente
      }
    }
  }
  return null;
}

async function estado(c: string, equipo: string | null) {
  const { data } = await sb.rpc('exbel_foto_estado', { p_codigo: c, p_equipo: equipo });
  return (data ?? {}) as { hay?: boolean; falta_reciente?: boolean; equipo_ok?: boolean };
}

async function guardar(c: string, b: Uint8Array, fuente: string, equipo: string | null) {
  const { error } = await sb.storage.from(BUCKET).upload(`${c}.jpg`, b, { contentType: 'image/jpeg', upsert: false });
  if (error && !/exist|duplicate/i.test(error.message)) throw error;
  await sb.rpc('exbel_foto_registrar', { p_codigo: c, p_fuente: fuente, p_equipo: equipo, p_bytes: b.length });
}

Deno.serve(async (req) => {
  try {
    if (req.method === 'GET') {
      const c = (new URL(req.url).searchParams.get('c') ?? '').trim();
      if (!esBarras(c)) return json({ error: 'solo códigos de barras' }, 404);
      const ya = await delCatalogo(c);
      if (ya) return foto(ya);
      const e = await estado(c, null);
      if (e.falta_reciente) return json({ error: 'sin foto' }, 404);
      const r = await buscarFuera(c);
      if (!r) {
        await sb.rpc('exbel_foto_falto', { p_codigo: c });
        return json({ error: 'sin foto' }, 404);
      }
      await guardar(c, r.b, r.fuente, null);
      return foto(r.b);
    }
    if (req.method === 'POST') {
      const body = await req.json().catch(() => null);
      const c = String(body?.codigo ?? '').trim();
      const equipo = String(body?.equipo ?? '').trim();
      if (!esBarras(c) || !equipo) return json({ error: 'datos inválidos' }, 400);
      const e = await estado(c, equipo);
      if (!e.equipo_ok) return json({ error: 'equipo no registrado' }, 403);
      if (e.hay) return json({ guardada: false, motivo: 'el catálogo ya tiene foto' });
      let crudo: Uint8Array;
      try {
        crudo = Uint8Array.from(atob(String(body?.imagen ?? '')), (ch) => ch.charCodeAt(0));
      } catch (_) {
        return json({ error: 'imagen inválida' }, 400);
      }
      if (crudo.length > 1024 * 1024 || !(esJpeg(crudo) || esPng(crudo))) return json({ error: 'imagen inválida' }, 400);
      const b = await achicar(crudo);
      if (!b) return json({ error: 'imagen inválida' }, 400);
      await guardar(c, b, 'tienda', equipo);
      return json({ guardada: true });
    }
    return json({ error: 'método no permitido' }, 405);
  } catch (err) {
    return json({ error: String((err as Error)?.message ?? err) }, 500);
  }
});
