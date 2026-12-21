// CineVault: Barcode (EAN) in einen Filmtitel übersetzen.
// In Supabase: Edge Functions > Deploy a new function > Via Editor, Name "lookup", diesen Code einfügen,
// danach in den Einstellungen der Funktion "Verify JWT" ausschalten.
// Optional als Secrets: OPENGTINDB_ID (opengtindb.org) oder EANSEARCH_TOKEN (ean-search.org) für mehr Treffer.
const cors = {
  "Access-Control-Allow-Origin": "*",
  "Access-Control-Allow-Headers": "authorization, x-client-info, apikey, content-type",
};
const json = (b: unknown, status = 200) =>
  new Response(JSON.stringify(b), { status, headers: { ...cors, "Content-Type": "application/json" } });
const get = (u: string, h: Record<string, string> = {}) =>
  fetch(u, { headers: { "User-Agent": "CineVault/1.0", Accept: "application/json", ...h }, signal: AbortSignal.timeout(6000) });

Deno.serve(async (req) => {
  if (req.method === "OPTIONS") return new Response("ok", { headers: cors });
  try {
    const { ean } = await req.json();
    const code = String(ean || "").replace(/\D/g, "");
    if (code.length < 8 || code.length > 14) return json({ error: "ean" }, 400);
    const hits: { src: string; title: string }[] = [];

    try {
      const r = await get(`https://api.upcitemdb.com/prod/trial/lookup?upc=${code}`);
      if (r.ok) {
        const j = await r.json();
        for (const it of j.items || []) if (it.title) hits.push({ src: "upcitemdb", title: it.title });
      }
    } catch (_) { /* weiter */ }

    const og = Deno.env.get("OPENGTINDB_ID");
    if (!hits.length && og) {
      try {
        const r = await get(`http://opengtindb.org/?ean=${code}&cmd=query&queryid=${og}`, { Accept: "text/plain" });
        const t = new TextDecoder("iso-8859-1").decode(await r.arrayBuffer());
        const name = /^name=(.*)$/m.exec(t)?.[1]?.trim(), det = /^detailname=(.*)$/m.exec(t)?.[1]?.trim();
        if (name || det) hits.push({ src: "opengtindb", title: [name, det].filter(Boolean).join(" ") });
      } catch (_) { /* weiter */ }
    }

    const es = Deno.env.get("EANSEARCH_TOKEN");
    if (!hits.length && es) {
      try {
        const r = await get(`https://api.ean-search.org/api?token=${es}&op=barcode-lookup&format=json&ean=${code}`);
        const j = await r.json();
        for (const it of Array.isArray(j) ? j : []) if (it.name) hits.push({ src: "ean-search", title: it.name });
      } catch (_) { /* weiter */ }
    }

    return json({ ean: code, title: hits[0]?.title || "", hits });
  } catch (e) {
    return json({ error: String(e) }, 500);
  }
});
