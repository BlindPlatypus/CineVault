// CineVault: Push-Benachrichtigungen für Leihanfragen
// In Supabase: Edge Functions > Deploy a new function > Via Editor, Name "push", diesen Code einfügen.
// Danach in den Einstellungen der Funktion "Verify JWT" ausschalten.
// Secrets: VAPID_PUBLIC und VAPID_PRIVATE.
import { createClient } from "npm:@supabase/supabase-js@2";
import webpush from "npm:web-push@3.6.7";

const url = Deno.env.get("SUPABASE_URL")!;
let key = Deno.env.get("SUPABASE_SERVICE_ROLE_KEY") || "";
try {
  const k = JSON.parse(Deno.env.get("SUPABASE_SECRET_KEYS") || "{}");
  if (k.default) key = k.default;
} catch (_) { /* alte Schlüssel */ }
const db = createClient(url, key, { auth: { persistSession: false } });
webpush.setVapidDetails(
  "https://blindplatypus.github.io/CineVault/",
  Deno.env.get("VAPID_PUBLIC")!,
  Deno.env.get("VAPID_PRIVATE")!,
);

const cors = {
  "Access-Control-Allow-Origin": "*",
  "Access-Control-Allow-Headers": "authorization, x-client-info, apikey, content-type",
};
const json = (b: unknown, status = 200) =>
  new Response(JSON.stringify(b), { status, headers: { ...cors, "Content-Type": "application/json" } });

Deno.serve(async (req) => {
  if (req.method === "OPTIONS") return new Response("ok", { headers: cors });
  try {
    const token = (req.headers.get("Authorization") || "").replace(/^Bearer\s+/i, "");
    const { data: u } = await db.auth.getUser(token);
    const user = u?.user;
    if (!user) return json({ error: "auth" }, 401);
    const { id } = await req.json();
    const { data: r } = await db.from("requests")
      .select("id,film,from_user,to_user,status,reason,pushed").eq("id", id).maybeSingle();
    if (!r) return json({ error: "not found" }, 404);
    if (r.pushed === r.status) return json({ ok: true, skipped: true });
    const isNew = r.status === "open";
    if ((isNew && user.id !== r.from_user) || (!isNew && user.id !== r.to_user)) return json({ error: "forbidden" }, 403);
    await db.from("requests").update({ pushed: r.status }).eq("id", id);

    const { data: f } = await db.from("films").select("data").eq("gid", r.film).maybeSingle();
    const { data: ps } = await db.from("profiles").select("id,name").in("id", [r.from_user, r.to_user]);
    const name = (i: string) => ps?.find((p) => p.id === i)?.name || "Jemand";
    const titel = (f?.data as { titel?: string } | null)?.titel || "einen Film";
    const target = isNew ? r.to_user : r.from_user;
    const msg = isNew
      ? { title: "Neue Leihanfrage", body: `${name(r.from_user)} möchte „${titel}“ ausleihen.` }
      : r.status === "yes"
      ? { title: "Zusage", body: `${name(r.to_user)} leiht dir „${titel}“ aus.` }
      : { title: "Absage", body: `${name(r.to_user)} kann „${titel}“ gerade nicht verleihen${r.reason ? ": " + r.reason : "."}` };

    const { data: subs } = await db.from("push_subs").select("endpoint,sub").eq("user_id", target);
    let sent = 0;
    for (const s of subs || []) {
      try {
        await webpush.sendNotification(s.sub, JSON.stringify({ ...msg, tag: "req-" + r.id, url: "./?tab=3" }), { TTL: 86400 });
        sent++;
      } catch (e) {
        const code = (e as { statusCode?: number }).statusCode;
        if (code === 404 || code === 410) await db.from("push_subs").delete().eq("endpoint", s.endpoint);
      }
    }
    return json({ ok: true, sent });
  } catch (e) {
    return json({ error: String(e) }, 500);
  }
});
