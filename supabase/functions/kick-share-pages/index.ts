// kick-share-pages: starts the "Share link pages" GitHub workflow when the
// catalogue changed, so a new item's shared link gets its picture within a few
// minutes (2026-12-13). Called every 2 minutes by pg_cron (job
// kick-share-pages); deployed with JWT verification off. Anyone calling it can
// at most cause one rebuild per change, never more than one every 4 minutes.
// Secret: GITHUB_SHARE_TOKEN, a fine-grained token for the site repository with
// "Actions: Read and write" only.
import { createClient } from "npm:@supabase/supabase-js@2";

const REPO = "maarukeytu/maarukeytu.github.io";
const WORKFLOW = "share-pages.yml";
const MIN_GAP_MS = 4 * 60_000;
const json = (b: unknown, status = 200) =>
  new Response(JSON.stringify(b), { status, headers: { "Content-Type": "application/json" } });

Deno.serve(async () => {
  const db = createClient(Deno.env.get("SUPABASE_URL")!, Deno.env.get("SUPABASE_SERVICE_ROLE_KEY")!);
  const { data: sig, error } = await db.rpc("share_pages_sig");
  if (error || !sig) return json({ error: "sig_failed" }, 500);
  const { data: st } = await db.from("share_pages_state").select("*").eq("id", 1).maybeSingle();
  if (st && st.sig === sig) return json({ changed: false });
  if (st?.kicked_at && Date.now() - Date.parse(st.kicked_at) < MIN_GAP_MS) return json({ changed: true, waiting: true });
  const token = Deno.env.get("GITHUB_SHARE_TOKEN");
  if (!token) return json({ changed: true, error: "no_token" }, 503);
  const r = await fetch(`https://api.github.com/repos/${REPO}/actions/workflows/${WORKFLOW}/dispatches`, {
    method: "POST",
    headers: {
      "Authorization": `Bearer ${token}`, "Accept": "application/vnd.github+json",
      "X-GitHub-Api-Version": "2022-11-28", "User-Agent": "maarukeytu-share-pages", "Content-Type": "application/json",
    },
    body: JSON.stringify({ ref: "main" }),
  });
  const result = r.status === 204 ? "started" : `github_${r.status}`;
  if (r.status !== 204) console.error("dispatch", r.status, (await r.text()).slice(0, 300));
  // Only a started run counts as done for this fingerprint; a failure is retried after the gap.
  await db.from("share_pages_state").upsert({ id: 1, sig: r.status === 204 ? sig : st?.sig ?? null, kicked_at: new Date().toISOString(), last_result: result });
  return json({ changed: true, result });
});
