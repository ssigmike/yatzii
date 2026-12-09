// Yatzii – "te jössz" értesítés küldése.
// A Supabase Database Webhook hívja meg, amikor a games tábla egy sora frissül.
// Beállítás: README 6. lépés. Szükséges titkok (Edge Functions → Secrets):
//   VAPID_PUBLIC_KEY, VAPID_PRIVATE_KEY, APP_URL (pl. https://ssigmike.github.io/yatzii/),
//   WEBHOOK_SECRET (bármilyen hosszú véletlen szöveg; a webhook az x-yz-secret fejlécben küldi)
// A SUPABASE_URL és SUPABASE_SERVICE_ROLE_KEY automatikusan elérhető.
import webpush from "npm:web-push@3.6.7";
import { createClient } from "npm:@supabase/supabase-js@2";

const supa = createClient(Deno.env.get("SUPABASE_URL")!, Deno.env.get("SUPABASE_SERVICE_ROLE_KEY")!);
webpush.setVapidDetails(
  Deno.env.get("VAPID_SUBJECT") ?? "mailto:yatzii@example.com",
  Deno.env.get("VAPID_PUBLIC_KEY")!,
  Deno.env.get("VAPID_PRIVATE_KEY")!,
);
const APP_URL = Deno.env.get("APP_URL") ?? "./";

type Player = { id: string; name: string; emoji: string };

const SECRET = Deno.env.get("WEBHOOK_SECRET") ?? "";

Deno.serve(async (req) => {
  if (!SECRET || req.headers.get("x-yz-secret") !== SECRET) return new Response("unauthorized", { status: 401 });
  let body: any;
  try { body = await req.json(); } catch { return new Response("bad json", { status: 400 }); }
  const rec = body?.record, old = body?.old_record;
  if (body?.table !== "games" || !rec) return new Response("skip");

  const s = rec.state ?? {}, os = old?.state ?? {};
  const players: Player[] = s.players ?? [];
  let targets: string[] = [], text = "";

  if (rec.status === "playing" && (old?.status !== "playing" || s.cur !== os.cur)) {
    const p = players[s.cur];
    if (p) { targets = [p.id]; text = `Te jössz! · ${Math.min(s.round ?? 1, 13)}/13. kör`; }
  } else if (rec.status === "done" && old?.status !== "done") {
    const fin: { id: string; score: number; won: boolean }[] = s.final ?? [];
    const w = fin.filter((f) => f.won).map((f) => players.find((p) => p.id === f.id)?.name).filter(Boolean);
    targets = rec.player_ids; text = w.length ? `Vége! ${w.join(" és ")} nyert.` : "Vége a játszmának.";
  } else if (rec.status === "lobby" && (rec.player_ids?.length ?? 0) > (old?.player_ids?.length ?? 0)) {
    const p = players[players.length - 1];
    targets = [rec.host]; text = `${p?.emoji ?? ""} ${p?.name ?? "Valaki"} csatlakozott a játékteremhez.`;
  }
  if (!targets.length) return new Response("nothing to send");

  // akinek nyitva van az appja (25 mp-en belül jelzett), annak nem küldünk
  const since = new Date(Date.now() - 40_000).toISOString();
  const { data: active } = await supa.from("profiles").select("id").in("id", targets).gt("seen_at", since);
  const skip = new Set((active ?? []).map((r: any) => r.id));
  if (rec.status === "playing") targets = targets.filter((t) => !skip.has(t));
  if (!targets.length) return new Response("all active");

  const { data: subs } = await supa.from("push_subs").select("endpoint, sub").in("user_id", targets);
  const payload = JSON.stringify({ title: "Yatzii", body: text, url: `${APP_URL}?g=${rec.id}`, tag: `yz-${rec.id}` });
  let sent = 0;
  await Promise.all((subs ?? []).map(async (r: any) => {
    try { await webpush.sendNotification(r.sub, payload, { TTL: 3600, urgency: "high" }); sent++; }
    catch (e: any) {
      if (e?.statusCode === 404 || e?.statusCode === 410) await supa.from("push_subs").delete().eq("endpoint", r.endpoint);
      else console.error("push failed", e?.statusCode, e?.body ?? String(e));
    }
  }));
  return new Response(`sent ${sent}`);
});
