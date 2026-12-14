// send-push: sends the waiting push notifications (2026-12-14, the owner's ask:
// "Add push notifications and allow the users see notification count while
// closed"). Database triggers put rows in push_queue and call this function
// right away (pg_net); pg_cron also calls it every minute in case one was
// missed. Deployed with JWT verification off: calling it can only send what is
// already queued. claim_push_queue() hands each row out once and adds one to
// the person's badge number, which goes in the payload so the service worker
// (sw.js) can put it on the app icon while the app is closed.
// Secrets: VAPID_PUBLIC_KEY, VAPID_PRIVATE_KEY (base64url), optional VAPID_SUBJECT.
import { createClient } from "npm:@supabase/supabase-js@2";
import { sendPush, type Vapid } from "./webpush.ts";

const json = (b: unknown, status = 200) =>
  new Response(JSON.stringify(b), { status, headers: { "Content-Type": "application/json" } });

Deno.serve(async () => {
  const v: Vapid = {
    publicKey: Deno.env.get("VAPID_PUBLIC_KEY") ?? "",
    privateKey: Deno.env.get("VAPID_PRIVATE_KEY") ?? "",
    subject: Deno.env.get("VAPID_SUBJECT") ?? "https://maarukeytu.app",
  };
  if (!v.publicKey || !v.privateKey) return json({ error: "push_not_configured" }, 503);
  const db = createClient(Deno.env.get("SUPABASE_URL")!, Deno.env.get("SUPABASE_SERVICE_ROLE_KEY")!);
  let sent = 0, gone = 0, failed = 0;
  for (let round = 0; round < 5; round++) {
    const { data: rows, error } = await db.rpc("claim_push_queue", { p_limit: 100 });
    if (error) { console.error("claim", error); return json({ error: "claim_failed" }, 500); }
    if (!rows?.length) break;
    const users = [...new Set(rows.map((r: any) => r.user_id))];
    const { data: subs } = await db.from("push_subscriptions").select("endpoint,user_id,p256dh,auth").in("user_id", users);
    await Promise.all(rows.map(async (r: any) => {
      const payload = { title: r.title, body: r.body, url: r.url || "/", tag: r.tag || undefined, badge: r.badge };
      for (const s of (subs || []).filter((s: any) => s.user_id === r.user_id)) {
        try {
          const res = await sendPush(s, payload, v);
          if (res.status === 404 || res.status === 410) { gone++; await db.from("push_subscriptions").delete().eq("endpoint", s.endpoint); }
          else if (!res.ok) { failed++; console.error("push", res.status, (await res.text()).slice(0, 200)); }
          else { sent++; await db.from("push_subscriptions").update({ last_ok_at: new Date().toISOString() }).eq("endpoint", s.endpoint); }
        } catch (e) { failed++; console.error("push error", String(e)); }
      }
    }));
  }
  return json({ sent, gone, failed });
});
