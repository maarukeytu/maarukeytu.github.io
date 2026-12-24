// SMS codes for sign-up and password reset (2026-12-12), sent with MsgOwl.
// Deploy with --no-verify-jwt (callers aren't signed in yet).
//
//   { action:'status' }                         -> { ready } (secrets set?)
//   { action:'send',   phone, purpose }         -> texts a 6-digit code
//        purpose 'signup': the number must not have an account yet
//        purpose 'reset':  the number must belong to an account
//   { action:'signup', phone, code, name, email, password }
//        -> creates the Firebase account (email marked verified: the phone
//           code is the check) and its user_profiles row; { ok, email }
//   { action:'reset',  phone, code, password }
//        -> sets the account's new password; { ok, email }
//   { action:'send', phone, purpose:'change' }   (signed in: Authorization
//        Bearer <Firebase ID token>) -> texts a code to the NEW number, which
//        must not belong to another account
//   { action:'change', phone, code }              (signed in)
//        -> saves it as the account's mobile number; { ok, phone }
//        (2026-12-13: the app can't change a saved number any other way)
//   { action:'send', phone, purpose:'store', business_id }   (signed in)
//        -> texts a code to a store's NEW contact number (2026-12-24)
//   { action:'store', phone, code, business_id }              (signed in)
//        -> saves it as that store's phone; { ok, phone }. The database
//           refuses any other change of a store's number, except to the
//           owner's own account number or a number on another of their
//           stores (businesses_phone_guard).
//
// Secrets (Supabase -> Edge Functions -> Secrets):
//   MSGOWL_API_KEY            MsgOwl API key
//   MSGOWL_SENDER_ID          optional, an approved sender name
//   FIREBASE_SERVICE_ACCOUNT  the JSON key of a Firebase service account
//                             (Firebase -> Project settings -> Service accounts)
// Without them every action answers { error, code:'sms_not_configured' } and
// the app keeps using the email flow.
import { createClient } from "npm:@supabase/supabase-js@2";

const CORS = {
  "Access-Control-Allow-Origin": "*",
  "Access-Control-Allow-Headers": "authorization, x-client-info, apikey, content-type",
  "Access-Control-Allow-Methods": "POST, OPTIONS",
};
const json = (b: unknown, status = 200) =>
  new Response(JSON.stringify(b), { status, headers: { "Content-Type": "application/json", ...CORS } });
const fail = (error: string, status = 400, code?: string) => json({ error, ...(code ? { code } : {}) }, status);

const CODE_MINUTES = 5;
const RESEND_SECONDS = 60;
const MAX_PER_PHONE_HOUR = 5;
const MAX_PER_IP_HOUR = 15;
const MAX_ALL_HOUR = 300;      // keeps a runaway from emptying the SMS balance
const MAX_TRIES = 5;

const MSGOWL_API_KEY = Deno.env.get("MSGOWL_API_KEY") ?? "";
const MSGOWL_SENDER_ID = Deno.env.get("MSGOWL_SENDER_ID") ?? "";
const SA_RAW = Deno.env.get("FIREBASE_SERVICE_ACCOUNT") ?? "";
const PEPPER = Deno.env.get("SUPABASE_SERVICE_ROLE_KEY") ?? "";
const FIREBASE_API_KEY = Deno.env.get("FIREBASE_API_KEY") ?? "AIzaSyDH1UV0oqOW2ftAd-KqoJF2yuKeR0H6QF8";

// The signed-in person, from their Firebase ID token (checked by Google).
async function signedInUser(req: Request): Promise<{ uid: string; email: string } | null> {
  const t = (req.headers.get("Authorization") ?? "").replace(/^Bearer\s+/i, "").trim();
  if (!t || t.split(".").length !== 3) return null;
  const r = await fetch(`https://identitytoolkit.googleapis.com/v1/accounts:lookup?key=${FIREBASE_API_KEY}`, {
    method: "POST",
    headers: { "Content-Type": "application/json", "Referer": "https://viyafaari.app/" },
    body: JSON.stringify({ idToken: t }),
  }).catch(() => null);
  if (!r || !r.ok) return null;
  const u = (await r.json().catch(() => ({})))?.users?.[0];
  return u?.localId ? { uid: String(u.localId), email: String(u.email ?? "").toLowerCase() } : null;
}

function serviceAccount(): { client_email: string; private_key: string; project_id: string } | null {
  try {
    const sa = JSON.parse(SA_RAW);
    return sa && sa.client_email && sa.private_key ? sa : null;
  } catch { return null; }
}
const ready = () => !!(MSGOWL_API_KEY && serviceAccount());

// 7 local digits; +960 / 960 in front is dropped.
function localPhone(p: unknown): string | null {
  let d = String(p ?? "").replace(/\D/g, "");
  if (d.length === 10 && d.startsWith("960")) d = d.slice(3);
  return /^[79]\d{6}$/.test(d) ? d : null;
}

async function sha256(s: string): Promise<string> {
  const h = await crypto.subtle.digest("SHA-256", new TextEncoder().encode(s));
  return [...new Uint8Array(h)].map((b) => b.toString(16).padStart(2, "0")).join("");
}
const codeHash = (phone: string, purpose: string, code: string) => sha256(`${PEPPER}|${phone}|${purpose}|${code}`);
function newCode(): string {
  const a = new Uint32Array(1);
  crypto.getRandomValues(a);
  return String(a[0] % 1000000).padStart(6, "0");
}

async function sendSms(phone: string, text: string): Promise<boolean> {
  const body: Record<string, string> = { recipients: "960" + phone, body: text };
  if (MSGOWL_SENDER_ID) body.sender_id = MSGOWL_SENDER_ID;
  const r = await fetch("https://rest.msgowl.com/messages", {
    method: "POST",
    headers: { "Authorization": `AccessKey ${MSGOWL_API_KEY}`, "Content-Type": "application/json", "Accept": "application/json" },
    body: JSON.stringify(body),
  });
  if (!r.ok) console.error("msgowl", r.status, (await r.text()).slice(0, 300));
  return r.ok;
}

// ---- Firebase Admin (Identity Toolkit) with the service account ----
const b64url = (b: ArrayBuffer | Uint8Array | string) => {
  const bytes = typeof b === "string" ? new TextEncoder().encode(b) : new Uint8Array(b as ArrayBuffer);
  let s = ""; for (const x of bytes) s += String.fromCharCode(x);
  return btoa(s).replace(/\+/g, "-").replace(/\//g, "_").replace(/=+$/, "");
};
let _tok: { t: string; exp: number } | null = null;
async function googleToken(): Promise<string> {
  if (_tok && _tok.exp > Date.now() + 60_000) return _tok.t;
  const sa = serviceAccount()!;
  const pem = sa.private_key.replace(/-----[^-]+-----/g, "").replace(/\s+/g, "");
  const der = Uint8Array.from(atob(pem), (c) => c.charCodeAt(0));
  const key = await crypto.subtle.importKey("pkcs8", der, { name: "RSASSA-PKCS1-v1_5", hash: "SHA-256" }, false, ["sign"]);
  const now = Math.floor(Date.now() / 1000);
  const head = b64url(JSON.stringify({ alg: "RS256", typ: "JWT" }));
  const claim = b64url(JSON.stringify({
    iss: sa.client_email, scope: "https://www.googleapis.com/auth/identitytoolkit https://www.googleapis.com/auth/cloud-platform",
    aud: "https://oauth2.googleapis.com/token", iat: now, exp: now + 3600,
  }));
  const sig = b64url(await crypto.subtle.sign("RSASSA-PKCS1-v1_5", key, new TextEncoder().encode(`${head}.${claim}`)));
  const r = await fetch("https://oauth2.googleapis.com/token", {
    method: "POST",
    headers: { "Content-Type": "application/x-www-form-urlencoded" },
    body: new URLSearchParams({ grant_type: "urn:ietf:params:oauth:grant-type:jwt-bearer", assertion: `${head}.${claim}.${sig}` }),
  });
  const d = await r.json();
  if (!r.ok || !d.access_token) throw new Error("google_token " + JSON.stringify(d).slice(0, 200));
  _tok = { t: d.access_token, exp: Date.now() + (d.expires_in ?? 3600) * 1000 };
  return _tok.t;
}
async function fbAdmin(path: string, body: unknown): Promise<{ ok: boolean; data: any }> {
  const sa = serviceAccount()!;
  const r = await fetch(`https://identitytoolkit.googleapis.com/v1/projects/${sa.project_id}/${path}`, {
    method: "POST",
    headers: { "Authorization": `Bearer ${await googleToken()}`, "Content-Type": "application/json" },
    body: JSON.stringify(body),
  });
  return { ok: r.ok, data: await r.json().catch(() => ({})) };
}

Deno.serve(async (req) => {
  if (req.method === "OPTIONS") return new Response(null, { status: 204, headers: CORS });
  if (req.method !== "POST") return fail("Method not allowed", 405);
  let body: Record<string, unknown>;
  try { body = await req.json(); } catch { return fail("Bad request"); }
  const action = String(body.action ?? "");
  if (action === "status") return json({ ready: ready() });
  // Sign-up checks the number even without SMS (2026-12-13): the app then
  // signs up by email, and a number already on an account must stop it there,
  // not after the email link.
  const signupSend = action === "send" && body.purpose !== "reset" && body.purpose !== "change" && body.purpose !== "store";
  if (!ready() && !signupSend) return fail("SMS codes aren't set up yet", 503, "sms_not_configured");

  const phone = localPhone(body.phone);
  if (!phone) return fail("Invalid mobile number");
  const db = createClient(Deno.env.get("SUPABASE_URL")!, Deno.env.get("SUPABASE_SERVICE_ROLE_KEY")!);
  const { data: prof } = await db.from("user_profiles").select("user_id,email").eq("phone", phone).maybeSingle();
  if (!ready()) {
    if (prof) return fail("This number already has an account. Sign in, or use Forgot password", 409, "phone_taken");
    return fail("SMS codes aren't set up yet", 503, "sms_not_configured");
  }

  const needsMe = action === "change" || body.purpose === "change" || action === "store" || body.purpose === "store";
  const me = needsMe ? await signedInUser(req) : null;
  if (needsMe && !me) return fail("Sign in again, then try once more", 401, "signed_out");
  // A store's number (2026-12-24): only its owner, only a live store.
  let biz: { id: string; phone: string | null } | null = null;
  if (action === "store" || body.purpose === "store") {
    const { data: b } = await db.from("businesses").select("id,phone,owner_id,deleted_at").eq("id", String(body.business_id ?? "")).maybeSingle();
    if (!b || b.deleted_at || b.owner_id !== me!.uid) return fail("Only the store's owner can change its number", 403, "not_owner");
    biz = b;
    if (localPhone(b.phone) === phone) return fail("That's already the store's number", 409, "same_phone");
  }

  if (action === "send") {
    const purpose = body.purpose === "reset" ? "reset" : body.purpose === "change" ? "change" : body.purpose === "store" ? "store" : "signup";
    if (purpose === "signup" && prof) return fail("This number already has an account. Sign in, or use Forgot password", 409, "phone_taken");
    if (purpose === "change" && prof && prof.user_id === me!.uid) return fail("That's already your number", 409, "same_phone");
    if (purpose === "change" && prof) return fail("This number belongs to another account", 409, "phone_taken");
    if (purpose === "reset" && !prof) return fail("No account uses this number. Check it, or create an account", 404, "no_account");
    const ip = (req.headers.get("x-forwarded-for") ?? "").split(",")[0].trim() || null;
    const hourAgo = new Date(Date.now() - 3600_000).toISOString();
    const { data: recent } = await db.from("phone_otps").select("created_at").eq("phone", phone).gte("created_at", hourAgo).order("created_at", { ascending: false });
    if (recent && recent[0] && Date.now() - Date.parse(recent[0].created_at) < RESEND_SECONDS * 1000)
      return fail("Wait a minute before asking for another code", 429, "too_soon");
    if ((recent?.length ?? 0) >= MAX_PER_PHONE_HOUR) return fail("Too many codes for this number. Try again in an hour", 429, "too_many");
    if (ip) {
      const { count } = await db.from("phone_otps").select("id", { count: "exact", head: true }).eq("ip", ip).gte("created_at", hourAgo);
      if ((count ?? 0) >= MAX_PER_IP_HOUR) return fail("Too many codes from this connection. Try again in an hour", 429, "too_many");
    }
    const { count: all } = await db.from("phone_otps").select("id", { count: "exact", head: true }).gte("created_at", hourAgo);
    if ((all ?? 0) >= MAX_ALL_HOUR) return fail("Codes are busy right now. Try again in a few minutes", 429, "busy");

    const code = newCode();
    const { error } = await db.from("phone_otps").insert({
      phone, purpose, ip, code_hash: await codeHash(phone, purpose, code),
      expires_at: new Date(Date.now() + CODE_MINUTES * 60_000).toISOString(),
    });
    if (error) { console.error(error); return fail("Could not send the code. Try again", 500); }
    const what = purpose === "reset" ? "reset your password" : purpose === "change" ? "change your mobile number" : purpose === "store" ? "change your store's number" : "create your account";
    const sent = await sendSms(phone, `${code} is your Viyafaari code to ${what}. It expires in ${CODE_MINUTES} minutes. Don't share it with anyone.`);
    if (!sent) return fail("The text message couldn't be sent. Try again in a minute", 502, "sms_failed");
    return json({ ok: true, seconds: RESEND_SECONDS });
  }

  if (action !== "signup" && action !== "reset" && action !== "change" && action !== "store") return fail("Unknown action");
  const password = String(body.password ?? "");
  if (action !== "change" && action !== "store" && password.length < 6) return fail("Use a password with at least 6 characters");

  // Check the code: the newest unused one for this number and purpose.
  const code = String(body.code ?? "").replace(/\D/g, "");
  if (code.length !== 6) return fail("Enter the 6-digit code from the text message");
  const { data: otp } = await db.from("phone_otps").select("*").eq("phone", phone).eq("purpose", action)
    .is("used_at", null).order("created_at", { ascending: false }).limit(1).maybeSingle();
  if (!otp || Date.parse(otp.expires_at) < Date.now()) return fail("This code has expired. Tap Send a new code", 400, "code_expired");
  if (otp.attempts >= MAX_TRIES) return fail("Too many wrong tries. Tap Send a new code", 400, "code_expired");
  if (otp.code_hash !== await codeHash(phone, action, code)) {
    await db.from("phone_otps").update({ attempts: otp.attempts + 1 }).eq("id", otp.id);
    const left = MAX_TRIES - otp.attempts - 1;
    return fail(left > 0 ? `That code isn't right. ${left} ${left === 1 ? "try" : "tries"} left` : "Too many wrong tries. Tap Send a new code", 400, "code_wrong");
  }
  // One use only, claimed before anything is changed.
  const { data: claimed } = await db.from("phone_otps").update({ used_at: new Date().toISOString() })
    .eq("id", otp.id).is("used_at", null).select("id");
  if (!claimed || !claimed.length) return fail("This code was already used. Tap Send a new code", 400, "code_expired");

  if (action === "store") {
    const { error: sErr } = await db.from("businesses").update({ phone }).eq("id", biz!.id).eq("owner_id", me!.uid);
    if (sErr) { console.error("store", sErr); return fail("Could not save the number. Try again", 500); }
    return json({ ok: true, phone });
  }

  if (action === "change") {
    if (prof && prof.user_id !== me!.uid) return fail("This number belongs to another account", 409, "phone_taken");
    const { data: mine } = await db.from("user_profiles").select("user_id").eq("user_id", me!.uid).maybeSingle();
    const { error: cErr } = mine
      ? await db.from("user_profiles").update({ phone }).eq("user_id", me!.uid)
      : await db.from("user_profiles").insert({ user_id: me!.uid, phone, email: me!.email || null });
    if (cErr) {
      console.error("change", cErr);
      if ((cErr as { code?: string }).code === "23505") return fail("This number belongs to another account", 409, "phone_taken");
      return fail("Could not save the number. Try again", 500);
    }
    return json({ ok: true, phone });
  }

  if (action === "reset") {
    if (!prof) return fail("No account uses this number", 404, "no_account");
    const r = await fbAdmin("accounts:update", { localId: prof.user_id, password, emailVerified: true });
    if (!r.ok) {
      console.error("reset", JSON.stringify(r.data).slice(0, 300));
      const m = String(r.data?.error?.message ?? "");
      if (m.startsWith("WEAK_PASSWORD")) return fail("Use a password with at least 6 characters");
      if (m.startsWith("USER_NOT_FOUND")) return fail("No account uses this number", 404, "no_account");
      return fail("Could not change the password. Try again", 500);
    }
    return json({ ok: true, email: prof.email });
  }

  // signup
  if (prof) return fail("This number already has an account. Sign in, or use Forgot password", 409, "phone_taken");
  const name = String(body.name ?? "").trim().slice(0, 80);
  const email = String(body.email ?? "").trim().toLowerCase();
  if (!name) return fail("Enter your full name");
  if (!/^[^\s@]+@[^\s@]+\.[^\s@]+$/.test(email)) return fail("That email address doesn't look right");
  const { data: emailProf } = await db.from("user_profiles").select("user_id").eq("email", email).maybeSingle();
  if (emailProf) return fail("That email already has an account. Sign in instead", 409, "email_taken");
  const c = await fbAdmin("accounts", { email, password, displayName: name, emailVerified: true });
  if (!c.ok || !c.data?.localId) {
    const m = String(c.data?.error?.message ?? "");
    if (m.startsWith("EMAIL_EXISTS") || m.startsWith("DUPLICATE_EMAIL")) return fail("That email already has an account. Sign in instead", 409, "email_taken");
    if (m.startsWith("INVALID_EMAIL")) return fail("That email address doesn't look right");
    if (m.startsWith("WEAK_PASSWORD")) return fail("Use a password with at least 6 characters");
    console.error("signup", JSON.stringify(c.data).slice(0, 300));
    return fail("Could not create the account. Try again", 500);
  }
  const uid = c.data.localId as string;
  const { error: pErr } = await db.from("user_profiles").insert({ user_id: uid, phone, email });
  if (pErr) {
    // Someone took the number a moment ago: undo the Firebase account.
    await fbAdmin("accounts:delete", { localId: uid }).catch(() => {});
    console.error("profile", pErr);
    return fail("This number already has an account. Sign in, or use Forgot password", 409, "phone_taken");
  }
  return json({ ok: true, email });
});
