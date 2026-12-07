// POST /functions/v1/log-session   (called by the ESP32 when a run ends)
// Stores one finished session for outlet_1 or outlet_2 and mirrors the
// firmware's learning state (7-use baseline) onto the appliance profile.
// Idempotent: a retried upload of the same run is ignored.
//
// Body: { deviceId, outlet, profileId, applianceName, startedAt, endedAt (epoch ms),
//         durationS, energyWh, peakCurrentA, peakPowerW, endReason,
//         learning: { sessionCount, learned, baselineS, limitS, countsTowardLearning, limitCutoff? },
//         signature?: { power, current, powerFactor }, timeEstimated? }
// Auth: x-device-key.
import { deviceIdOf, requireDevice } from "../_shared/auth.ts";
import { db } from "../_shared/db.ts";
import { HttpError, json, outletOf, readJson, serve } from "../_shared/http.ts";
import { isLimitCutoff, sameRun } from "../_shared/limit_cutoff.ts";
import { recordUse } from "../_shared/matching.ts";
import { loadConfig } from "../_shared/recognition_db.ts";
import { LEARNING_SESSIONS } from "../_shared/safety.ts";
import { boundsFromBaseline, signatureColumns } from "../_shared/signature.ts";
import { calibrationFromRow } from "../_shared/calibration.ts";

const END_REASONS = ["APPLIANCE_OFF", "TURNED_OFF", "LOCKED_OUT", "RESET", "ENDED"];
/** Typical use: the appliance or the user switched it off (a lock-out is not). */
const NORMAL_ENDS = ["APPLIANCE_OFF", "TURNED_OFF"];
// How recognize-appliance closes a run whose end was not reported (yet).
const STALE_ENDS = ["SUPERSEDED", "REBOOT", "NOT_RUNNING"];

function num(v: unknown, name: string, max: number): number {
  if (typeof v !== "number" || !Number.isFinite(v) || v < 0 || v > max) {
    throw new HttpError(400, `${name} must be a number from 0 to ${max}`);
  }
  return v;
}
const time = (v: unknown, name: string) => {
  const ms = num(v, name, 4_102_444_800_000); // year 2100
  if (ms < 1_700_000_000_000) throw new HttpError(400, `${name} is before the plug's clock was set`);
  return new Date(ms).toISOString();
};
const round = (v: number, d: number) => Math.round(v * 10 ** d) / 10 ** d;

serve(async (req) => {
  requireDevice(req);
  const body = await readJson(req);
  const deviceId = deviceIdOf(body.deviceId);
  const outlet = outletOf(body.outlet);
  const startedAt = time(body.startedAt, "startedAt");
  const endedAt = time(body.endedAt, "endedAt");
  if (endedAt < startedAt) throw new HttpError(400, "endedAt is before startedAt");
  const endReason = String(body.endReason);
  if (!END_REASONS.includes(endReason)) throw new HttpError(400, `endReason must be one of ${END_REASONS}`);
  const learning = (body.learning ?? {}) as Record<string, unknown>;
  const sessionCount = Math.trunc(num(learning.sessionCount ?? 0, "learning.sessionCount", 1e9));
  const counts = learning.countsTowardLearning === true;
  const profileId = typeof body.profileId === "string" && body.profileId ? body.profileId.slice(0, 63) : null;
  const applianceName = typeof body.applianceName === "string" ? body.applianceName.slice(0, 63) : "Unknown appliance";
  const config = await loadConfig();

  const { data: device, error: deviceError } = await db.from("devices")
    .update({ last_seen_at: new Date().toISOString() }).eq("id", deviceId).select("id").maybeSingle();
  if (deviceError) throw deviceError;
  if (!device) throw new HttpError(404, `Unknown device ${deviceId}; add it to the devices table`);
  // Energy in the reference meter's units, as recognize-appliance stores power.
  const { data: outletRow, error: outletError } = await db.from("outlets")
    .select("power_cal, voltage_cal, pf_cal").eq("device_id", deviceId).eq("outlet", outlet).maybeSingle();
  if (outletError) throw outletError;
  const powerCal = calibrationFromRow(outletRow).power;

  // Keep a Postgres copy of the firmware's profile and learning progress.
  let applianceId: string | null = null;
  if (profileId) {
    const learned = learning.learned === true;
    const baseline = learned ? Math.trunc(num(learning.baselineS ?? 0, "learning.baselineS", 604800)) : null;
    const { data: existing, error } = await db.from("appliances").select("id")
      .eq("device_id", deviceId).eq("profile_id", profileId).maybeSingle();
    if (error) throw error;
    if (existing) {
      applianceId = existing.id;
      const { error: updateError } = await db.from("appliances").update({
        name: applianceName,
        session_count: sessionCount,
        is_learned: learned,
        baseline_runtime_s: baseline,
      }).eq("id", existing.id);
      if (updateError) throw updateError;
    } else {
      const sig = (body.signature ?? {}) as Record<string, unknown>;
      const power = Number(sig.power), current = Number(sig.current), pf = Number(sig.powerFactor);
      if (Number.isFinite(power) && Number.isFinite(current)) {
        // The firmware's learned baseline, with the same bands it matches by.
        const bounds = boundsFromBaseline({
          voltage: null,
          power,
          current,
          powerFactor: Number.isFinite(pf) && pf > 0 ? pf : null,
        });
        const limitS = Number(learning.limitS) || config.defaultCutoffS;
        const { data: created, error: insertError } = await db.from("appliances").insert({
          device_id: deviceId,
          profile_id: profileId,
          name: applianceName,
          ...signatureColumns(bounds),
          max_runtime_mins: Math.min(Math.max(Math.ceil(limitS / 60), 1), 10080),
          is_learned: learned,
          session_count: sessionCount,
          baseline_runtime_s: baseline,
          source: "firmware",
        }).select("id").single();
        if (insertError) throw insertError;
        applianceId = created.id;
      }
    }
  }

  const { data: inserted, error: sessionError } = await db.from("sessions").upsert({
    device_id: deviceId,
    outlet,
    appliance_id: applianceId,
    profile_id: profileId,
    appliance_name: applianceName,
    started_at: startedAt,
    ended_at: endedAt,
    duration_s: Math.trunc(num(body.durationS, "durationS", 604800 * 4)),
    energy_wh: round(num(body.energyWh, "energyWh", 1e7) * powerCal, 3),
    peak_current_a: round(num(body.peakCurrentA ?? 0, "peakCurrentA", 100), 3),
    peak_power_w: round(num(body.peakPowerW ?? 0, "peakPowerW", 25000) * powerCal, 2),
    end_reason: endReason,
    counts_toward_learning: counts,
    learning_use: counts ? Math.min(Math.max(sessionCount, 1), LEARNING_SESSIONS) : null,
    // Saved on the plug before it ever learned the time, then restarted:
    // the times are when it was uploaded, not when it happened.
    time_estimated: body.timeEstimated === true,
  }, { onConflict: "device_id,outlet,started_at", ignoreDuplicates: true }).select("id");
  if (sessionError) throw sessionError;

  // Rule-based recognition: close this run's outlet session (a newer run
  // already reported on this outlet, as uploads can lag, is kept). If the user's
  // appliance was CONFIRMED and the run ended normally (switched off, not a
  // lock-out), it counts as one use for the 7-use learning. While the
  // appliance is still learning, a run that reached its default limit and was
  // switched off by the plug counts too (limitCutoff, limit_cutoff.ts).
  const limitCutoff = isLimitCutoff({
    endReason,
    durationS: Number(body.durationS),
    limitS: Number(learning.limitS) || 0,
    limitCutoff: learning.limitCutoff,
  });
  const { data: open, error: openError } = await db.from("outlet_sessions")
    .select("id, appliance_id, status, confirmed_by, started_at").eq("device_id", deviceId).eq("outlet", outlet)
    .is("ended_at", null).lte("started_at", endedAt).order("started_at", { ascending: false }).limit(1).maybeSingle();
  if (openError) throw openError;
  // recognize-appliance may already have closed this run as stale (its end
  // arrived after the next run's report): it still ends here, and counts.
  let run = open;
  const wasOpen = open != null;
  if (!run) {
    const start = Date.parse(startedAt);
    const { data: closed, error: closedError } = await db.from("outlet_sessions")
      .select("id, appliance_id, status, confirmed_by, started_at").eq("device_id", deviceId).eq("outlet", outlet)
      .in("end_reason", STALE_ENDS)
      .gte("started_at", new Date(start - 5000).toISOString()).lte("started_at", new Date(start + 5000).toISOString())
      .limit(1).maybeSingle();
    if (closedError) throw closedError;
    run = closed;
  }
  if (run) {
    const open = run;
    // Only the request that really closes the run goes on to count it: the
    // same report sent twice at once finds it closed and counts nothing.
    const close = db.from("outlet_sessions").update({ ended_at: endedAt, end_reason: endReason }).eq("id", open.id);
    const { data: closedNow, error } = await (wasOpen ? close.is("ended_at", null) : close.in("end_reason", STALE_ENDS))
      .select("id");
    if (error) throw error;
    // A registration sample is not a use: only normal runs after it count
    // (its ~1-minute runs would make the learned usual time far too short).
    // (A registration run left on until its limit is a full-length use.)
    const normalUse = open.confirmed_by !== "registration" && NORMAL_ENDS.includes(endReason);
    const limitUse = limitCutoff && sameRun(open.started_at, startedAt);
    if (closedNow.length && open.status === "MATCHED_CONFIRMED" && open.appliance_id && (normalUse || limitUse)) {
      const { data: a, error: aError } = await db.from("appliance_instances")
        .select("use_count, recent_runtimes_s, is_learned, baseline_runtime_s").eq("id", open.appliance_id).single();
      if (aError) throw aError;
      // After the learning phase a lock-out is not typical use, as before.
      const l = !normalUse && a.is_learned === true ? null : recordUse({
        useCount: Number(a.use_count),
        recentRuntimesS: (a.recent_runtimes_s as number[]) ?? [],
        isLearned: a.is_learned === true,
        baselineRuntimeS: a.baseline_runtime_s == null ? null : Number(a.baseline_runtime_s),
      }, Number(body.durationS), config);
      if (l) {
        const { error: learnError } = await db.from("appliance_instances").update({
          use_count: l.useCount, recent_runtimes_s: l.recentRuntimesS,
          is_learned: l.isLearned, baseline_runtime_s: l.baselineRuntimeS,
        }).eq("id", open.appliance_id);
        if (learnError) throw learnError;
      }
    }
  }

  return json({ ok: true, sessionId: inserted[0]?.id ?? null, duplicate: inserted.length === 0 });
});
