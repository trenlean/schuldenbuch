// Supabase Edge Function "push": schickt Push-Benachrichtigungen für neue Chat-Nachrichten und Ereignisse.
// Die App ruft sie nach jeder Aktion auf. Sie verschickt nur Nachrichten des Aufrufers, die noch nicht gepusht wurden.
// Nötige Secrets: VAPID_PUBLIC_KEY, VAPID_PRIVATE_KEY (optional APP_URL).
import webpush from "npm:web-push@3.6.7";
import { createClient } from "npm:@supabase/supabase-js@2.119.2";

const cors = {
  "Access-Control-Allow-Origin": "*",
  "Access-Control-Allow-Headers": "authorization, x-client-info, apikey, content-type",
  "Access-Control-Allow-Methods": "POST, OPTIONS",
};
const json = (b: unknown, status = 200) =>
  new Response(JSON.stringify(b), { status, headers: { ...cors, "Content-Type": "application/json" } });

type Msg = { id: number; sender: string; recipient: string; kind: string; body: string; meta: Record<string, unknown> | null };

function bodyOf(m: Msg, en: boolean): string {
  if (m.kind === "text") return m.body.length > 180 ? m.body.slice(0, 177) + "…" : m.body;
  const x = m.meta ?? {};
  const t = en ? `“${x.title}”` : `„${x.title}“`;
  const a = new Intl.NumberFormat(en ? "en-IE" : "de-DE", { style: "currency", currency: "EUR" }).format(Number(x.amount_cents ?? 0) / 100);
  const de: Record<string, string> = {
    new: `Fordert ${a} für ${t}`, defer: `Hat ${t} um ${x.days} Tage aufgeschoben`, claim: `Hat ${a} für ${t} gesendet`,
    unclaim: `Hat die Zahlungsmeldung für ${t} zurückgezogen`, paid: `Hat ${t} als bezahlt bestätigt`,
    unpaid: `Hat ${t} wieder als offen markiert`, dispute: `Widerspricht ${t}`,
    undispute: `Hat den Widerspruch zu ${t} zurückgezogen`, deleted: `Hat ${t} gelöscht`,
  };
  const eng: Record<string, string> = {
    new: `Requests ${a} for ${t}`, defer: `Deferred ${t} by ${x.days} days`, claim: `Sent ${a} for ${t}`,
    unclaim: `Withdrew the payment report for ${t}`, paid: `Confirmed ${t} as paid`, unpaid: `Marked ${t} as open again`,
    dispute: `Disputed ${t}`, undispute: `Withdrew the dispute on ${t}`, deleted: `Deleted ${t}`,
  };
  return (en ? eng : de)[m.body] ?? m.body;
}

Deno.serve(async (req) => {
  if (req.method === "OPTIONS") return new Response("ok", { headers: cors });
  try {
    const auth = req.headers.get("Authorization") ?? "";
    const url = Deno.env.get("SUPABASE_URL")!;
    const sb = createClient(url, Deno.env.get("SUPABASE_ANON_KEY") ?? "", { global: { headers: { Authorization: auth } } });
    const { data: u } = await sb.auth.getUser(auth.replace(/^Bearer\s+/i, ""));
    if (!u?.user) return json({ error: "Nicht angemeldet" }, 401);
    const pub = Deno.env.get("VAPID_PUBLIC_KEY"), priv = Deno.env.get("VAPID_PRIVATE_KEY");
    if (!pub || !priv) return json({ error: "VAPID-Schlüssel fehlen" }, 500);
    webpush.setVapidDetails("mailto:" + (Deno.env.get("SMTP_USER") ?? "no-reply@example.com"), pub, priv);

    const admin = createClient(url, Deno.env.get("SUPABASE_SERVICE_ROLE_KEY")!);
    const since = new Date(Date.now() - 5 * 60e3).toISOString();
    const { data: ms } = await admin.from("messages").select("id,sender,recipient,kind,body,meta")
      .eq("sender", u.user.id).is("pushed_at", null).gte("created_at", since).order("id").limit(20);
    if (!ms?.length) return json({ ok: true, sent: 0 });
    await admin.from("messages").update({ pushed_at: new Date().toISOString() }).in("id", ms.map((m) => m.id));

    const { data: prof } = await admin.from("profiles").select("display_name").eq("id", u.user.id).maybeSingle();
    const name = prof?.display_name ?? u.user.email ?? "Schuldenbuch";
    const app = Deno.env.get("APP_URL") ?? "https://trenlean.github.io/schuldenbuch/";
    const rcpt = [...new Set(ms.map((m) => m.recipient))];
    const { data: subs } = await admin.from("push_subs").select("*").in("user_id", rcpt);
    let sent = 0;
    for (const s of subs ?? []) {
      const mine = (ms as Msg[]).filter((m) => m.recipient === s.user_id);
      const en = s.lang === "en";
      const body = mine.length > 3
        ? (en ? `${mine.length} new updates` : `${mine.length} neue Nachrichten`)
        : mine.map((m) => bodyOf(m, en)).join("\n");
      const payload = JSON.stringify({ title: name, body, url: `${app}#c-${u.user.id}`, tag: `chat-${u.user.id}` });
      try {
        await webpush.sendNotification({ endpoint: s.endpoint, keys: { p256dh: s.p256dh, auth: s.auth } }, payload, { TTL: 86400 });
        sent++;
      } catch (e) {
        const code = (e as { statusCode?: number }).statusCode;
        console.log("push", code, String((e as Error)?.message ?? e));
        if (code === 404 || code === 410) await admin.from("push_subs").delete().eq("endpoint", s.endpoint);
      }
    }
    return json({ ok: true, sent });
  } catch (e) {
    return json({ error: String((e as Error)?.message ?? e) }, 500);
  }
});
