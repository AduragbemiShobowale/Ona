// Ọ̀nà order e-mails. The database queues them (email_outbox, migration 0019) and calls this
// function every minute while any are waiting. It sends each one through Gmail and marks it.
//
// Needs two Edge Function secrets, set in the Supabase dashboard (never in code or chat):
//   SMTP_USER  the Gmail address that sends (the same one set up for sign-in e-mails)
//   SMTP_PASS  that account's 16-character app password
// Optional: SMTP_HOST (default smtp.gmail.com), SMTP_PORT (default 465), SMTP_FROM_NAME (default Ọ̀nà).
//
// Deployed with verify_jwt off: the caller proves itself with the x-ona-key header, which only the
// database holds; every database call below checks it again.
import { createClient } from "npm:@supabase/supabase-js@2.45.4";
import nodemailer from "npm:nodemailer@6.9.14";

const json = (body: unknown, status = 200) =>
  new Response(JSON.stringify(body), { status, headers: { "Content-Type": "application/json" } });

const esc = (s: string) => s.replace(/[&<>"]/g, (c) => ({ "&": "&amp;", "<": "&lt;", ">": "&gt;", '"': "&quot;" }[c]!));

// Plain text body → simple branded HTML: paragraphs, links made clickable, a button for the main link.
function html(subject: string, body: string, link: string | null) {
  const paras = body.split(/\n{2,}/).map((p) =>
    `<p style="margin:0 0 14px">${esc(p).replace(/\n/g, "<br>").replace(/(https?:\/\/[^\s<]+)/g, '<a href="$1" style="color:#232c7a">$1</a>')}</p>`
  ).join("");
  const button = link
    ? `<p style="margin:22px 0"><a href="${esc(link)}" style="background:#f2b705;color:#2b2000;text-decoration:none;font-weight:700;padding:12px 20px;border-radius:10px;display:inline-block">Open the order</a></p>`
    : "";
  return `<!doctype html><html><body style="margin:0;background:#f4f5fa;font-family:Arial,Helvetica,sans-serif;color:#12152e">
<table role="presentation" width="100%" cellpadding="0" cellspacing="0"><tr><td align="center" style="padding:24px 12px">
<table role="presentation" width="100%" cellpadding="0" cellspacing="0" style="max-width:560px;background:#fff;border-radius:14px;overflow:hidden">
<tr><td style="background:#12152e;color:#fff;padding:18px 24px;font-size:20px;font-weight:700">Ọ̀nà <span style="color:#f2b705;font-size:13px;font-weight:400;letter-spacing:1px">DELIVERIES</span></td></tr>
<tr><td style="padding:24px;font-size:15px;line-height:1.5"><h1 style="font-size:18px;margin:0 0 16px">${esc(subject)}</h1>${paras}${button}</td></tr>
</table></td></tr></table></body></html>`;
}

Deno.serve(async (req) => {
  if (req.method !== "POST") return json({ error: "Method not allowed" }, 405);
  const key = req.headers.get("x-ona-key") ?? "";
  const db = createClient(Deno.env.get("SUPABASE_URL")!, Deno.env.get("SUPABASE_SERVICE_ROLE_KEY")!, { auth: { persistSession: false } });

  // proves the caller (wrong key → refused by the database)
  const { data: waiting, error: wErr } = await db.rpc("email_waiting", { p_key: key });
  if (wErr) return json({ error: "Not allowed." }, 403);
  if (!waiting) return json({ sent: 0, waiting: 0 });

  const user = Deno.env.get("SMTP_USER"), pass = Deno.env.get("SMTP_PASS");
  if (!user || !pass) return json({ error: "SMTP_USER and SMTP_PASS are not set; e-mails stay queued.", waiting }, 503);

  const port = Number(Deno.env.get("SMTP_PORT") ?? 465);
  const mail = nodemailer.createTransport({
    host: Deno.env.get("SMTP_HOST") ?? "smtp.gmail.com", port, secure: port === 465, auth: { user, pass },
  });
  const from = `"${Deno.env.get("SMTP_FROM_NAME") ?? "Ọ̀nà"}" <${user}>`;

  const { data: batch, error: cErr } = await db.rpc("email_claim", { p_key: key, p_limit: 20 });
  if (cErr) return json({ error: cErr.message }, 500);

  let sent = 0;
  const failed: string[] = [];
  for (const m of batch ?? []) {
    try {
      await mail.sendMail({ from, to: m.to_email, subject: m.subject, text: m.body, html: html(m.subject, m.body, m.link) });
      await db.rpc("email_done", { p_key: key, p_id: m.id, p_error: null });
      sent++;
    } catch (e) {
      const msg = String((e as Error)?.message ?? e).slice(0, 300);
      await db.rpc("email_done", { p_key: key, p_id: m.id, p_error: msg });
      failed.push(msg);
    }
  }
  return json({ sent, failed: failed.length, error: failed[0] ?? null, waiting: Math.max(0, waiting - sent) });
});
