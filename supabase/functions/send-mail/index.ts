// Supabase Edge Function "send-mail": schickt dem Schuldner eine echte Benachrichtigung
// (neuer Eintrag oder Erinnerung) über deinen SMTP-Zugang.
// Nötige Secrets: SMTP_HOST, SMTP_PORT, SMTP_USER, SMTP_PASS (optional APP_URL).
import nodemailer from "npm:nodemailer@6.9.16";
import { createClient } from "npm:@supabase/supabase-js@2.119.2";

const cors = {
  "Access-Control-Allow-Origin": "*",
  "Access-Control-Allow-Headers": "authorization, x-client-info, apikey, content-type",
  "Access-Control-Allow-Methods": "POST, OPTIONS",
};
const json = (b: unknown, status = 200) =>
  new Response(JSON.stringify(b), { status, headers: { ...cors, "Content-Type": "application/json" } });
const esc = (v: unknown) =>
  String(v ?? "").replace(/[&<>"']/g, (c) => ({ "&": "&amp;", "<": "&lt;", ">": "&gt;", '"': "&quot;", "'": "&#39;" }[c]!));
const RATE = 2;
const day = (s: string) => { const [y, m, d] = s.slice(0, 10).split("-").map(Number); return Date.UTC(y, m - 1, d) / 864e5; };
const iso = (n: number) => new Date(n * 864e5).toISOString().slice(0, 10);
const de = (s: string) => new Date(day(s) * 864e5).toLocaleDateString("de-DE", { day: "numeric", month: "long", year: "numeric", timeZone: "UTC" });
const eur = (c: number) => new Intl.NumberFormat("de-DE", { style: "currency", currency: "EUR" }).format(c / 100);

Deno.serve(async (req) => {
  if (req.method === "OPTIONS") return new Response("ok", { headers: cors });
  try {
    const { id, kind } = await req.json();
    const auth = req.headers.get("Authorization") ?? "";
    const key = Deno.env.get("SUPABASE_ANON_KEY") ?? "";
    const sb = createClient(Deno.env.get("SUPABASE_URL")!, key, { global: { headers: { Authorization: auth } } });
    const { data: u } = await sb.auth.getUser(auth.replace(/^Bearer\s+/i, ""));
    if (!u?.user) return json({ error: "Nicht angemeldet" }, 401);
    const { data: d, error } = await sb.from("debts").select("*").eq("id", id).single();
    if (error || !d || d.creditor_id !== u.user.id) return json({ error: "Eintrag nicht gefunden" }, 404);
    if (d.paid_on) return json({ error: "Schon bezahlt" }, 400);
    let to: string | null = d.debtor_email;
    if (!to && d.debtor_id) {
      const admin = createClient(Deno.env.get("SUPABASE_URL")!, Deno.env.get("SUPABASE_SERVICE_ROLE_KEY")!);
      const { data: du } = await admin.auth.admin.getUserById(d.debtor_id);
      to = du?.user?.email ?? null;
    }
    if (!to) return json({ error: "Keine E-Mail-Adresse bekannt" }, 400);

    const { data: p } = await sb.from("payment_info").select("*").eq("user_id", u.user.id).maybeSingle();
    const ibanFmt = (v: string) => v.replace(/(.{4})/g, "$1 ").trim();
    const today = iso(Math.floor(Date.now() / 864e5));
    const eff = iso(day(d.due) + (d.defer_days || 0));
    const late = Math.max(0, day(today) - day(eff));
    const interest = d.category === "ff" ? 0 : Math.round((d.amount_cents * RATE) / 100 * late / 30);
    const total = d.amount_cents + interest;
    const app = Deno.env.get("APP_URL") ?? "https://trenlean.github.io/schuldenbuch/";
    const isNew = kind === "new";
    const subject = isNew
      ? `${d.creditor_name} hat „${d.title}“ im Schuldenbuch eingetragen`
      : `Erinnerung: ${eur(total)} für „${d.title}“${late ? " ist überfällig" : ""}`;
    const head = isNew ? "Neuer Eintrag für dich" : late ? "Kleine Erinnerung: das ist überfällig" : "Kleine Erinnerung";
    const intro = isNew
      ? `${esc(d.creditor_name)} hat im Schuldenbuch einen Eintrag für dich angelegt.`
      : `${esc(d.creditor_name)} erinnert dich an diesen offenen Betrag.`;
    const row = (k: string, v: string, c = "#fff") =>
      `<tr><td style="padding:12px 0;border-top:1px solid #262626;color:#a3a3a3;font-size:15px">${k}</td><td style="padding:12px 0;border-top:1px solid #262626;text-align:right;font-weight:600;font-size:15px;color:${c}">${v}</td></tr>`;
    const html = `<div style="background:#000;padding:24px 12px;font-family:Arial,Helvetica,sans-serif">
<div style="max-width:480px;margin:0 auto;background:#000;color:#fff">
<table cellpadding="0" cellspacing="0" style="margin:0 0 20px"><tr><td><img src="${app}logo-mail.png" width="36" height="36" alt="" style="display:block;border-radius:8px"></td><td style="padding-left:10px;font-size:18px;font-weight:700;color:#fff">Schuldenbuch</td></tr></table>
<h1 style="margin:0 0 12px;font-size:26px;line-height:32px">${head}</h1>
<p style="margin:0 0 20px;color:#cfcfcf;font-size:16px;line-height:24px">Hallo ${esc(d.debtor_name)}, ${intro}</p>
<p style="margin:0;color:#a3a3a3;font-size:15px">${esc(d.title)}</p>
<p style="margin:4px 0 16px;font-size:44px;line-height:48px;font-weight:700">${eur(total)}</p>
<table style="width:100%;border-collapse:collapse;background:#141414;border-radius:16px;padding:0 16px" cellpadding="0" cellspacing="0">
<tr><td colspan="2" style="padding:0 16px"><table style="width:100%;border-collapse:collapse">
${row("Fällig am", de(eff), late ? "#ff6b63" : "#fff")}
${row("Betrag", eur(d.amount_cents))}
${interest ? row(`Zinsen (${late} Tage)`, "+" + eur(interest), "#ffd23f") : ""}
${row("Kategorie", d.category === "ff" ? "Freunde &amp; Familie, zinsfrei" : `${RATE} % pro Monat nach Fälligkeit`)}
</table></td></tr></table>
${p && (p.iban || p.paypal) ? `<h2 style="margin:24px 0 8px;font-size:16px">So kannst du bezahlen</h2>
<table style="width:100%;border-collapse:collapse;background:#141414;border-radius:16px" cellpadding="0" cellspacing="0"><tr><td style="padding:0 16px"><table style="width:100%;border-collapse:collapse">
${p.paypal ? row("PayPal", `<a href="https://paypal.me/${encodeURIComponent(p.paypal)}/${(total / 100).toFixed(2)}EUR" style="color:#5aa2ff">paypal.me/${esc(p.paypal)}</a>`) : ""}
${p.iban ? row("Empfänger", esc(p.holder || d.creditor_name)) + row("IBAN", esc(ibanFmt(p.iban))) + row("Verwendungszweck", esc("Schuldenbuch: " + d.title)) + row("Betrag", eur(total)) : ""}
</table></td></tr></table>` : ""}
<a href="${app}" style="display:block;margin-top:24px;background:#fff;color:#000;text-decoration:none;text-align:center;font-weight:700;font-size:17px;padding:16px;border-radius:16px">Im Schuldenbuch ansehen und bezahlen</a>
<p style="margin:20px 0 0;color:#8f8f8f;font-size:13px;line-height:18px">Melde dich dort mit ${esc(to)} an. In der App kannst du bezahlen, bis zu einen Monat aufschieben oder widersprechen. Antworten auf diese E-Mail gehen an ${esc(d.creditor_name)}.</p>
</div></div>`;
    const text = `Hallo ${d.debtor_name}, ${isNew ? d.creditor_name + " hat einen Eintrag für dich angelegt" : d.creditor_name + " erinnert dich"}: ${d.title}, ${eur(total)}, fällig am ${de(eff)}.${p?.iban ? ` Überweisung an ${p.holder || d.creditor_name}, IBAN ${ibanFmt(p.iban)}, Zweck: Schuldenbuch: ${d.title}.` : ""}${p?.paypal ? ` PayPal: https://paypal.me/${p.paypal}/${(total / 100).toFixed(2)}EUR` : ""} Ansehen und bezahlen: ${app}`;

    const port = Number(Deno.env.get("SMTP_PORT") ?? 465);
    const t = nodemailer.createTransport({
      host: Deno.env.get("SMTP_HOST"), port, secure: port === 465,
      auth: { user: Deno.env.get("SMTP_USER"), pass: Deno.env.get("SMTP_PASS") },
    });
    const info = await t.sendMail({
      from: `"Schuldenbuch" <${Deno.env.get("SMTP_USER")}>`, to,
      replyTo: u.user.email ?? undefined, subject, html, text,
    });
    console.log("smtp", JSON.stringify({ to, accepted: info.accepted, rejected: info.rejected, response: info.response }));
    if (!info.accepted?.length) return json({ error: "Vom Mailserver abgelehnt: " + info.response }, 502);
    return json({ ok: true, response: info.response, accepted: info.accepted });
  } catch (e) {
    return json({ error: String((e as Error)?.message ?? e) }, 500);
  }
});
