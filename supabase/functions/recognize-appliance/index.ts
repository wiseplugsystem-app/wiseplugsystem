// POST /functions/v1/recognize-appliance   (called by the ESP32, twice per run)
//
// Rule-based recognition of the load that just started on outlet_1 or
// outlet_2 (the rules are in _shared/matching.ts):
//   Stage 1 (~10 s after the load settles): power, PF, start-up -> provisional
//   Stage 2 (~60 s): + power variation and cycling -> confirms or corrects
// Results: UNKNOWN, AMBIGUOUS, SAME_TYPE_IN_USE, MATCHED_PROVISIONAL, or
// MATCHED_CONFIRMED when Stage 2 agrees with Stage 1.
//
// SAFETY: every status except MATCHED_CONFIRMED gets the conservative default
// cutoff (recognition_config.default_cutoff_minutes); the database refuses
// anything longer (outlet_sessions trigger).
//
// The run is stored in outlet_sessions (one open row per outlet; the app
// follows it live). Outlet exclusivity: an appliance in an open session on
// any other outlet of the user's plugs is not a candidate, and the database
// refuses a second open session for the same appliance.
//
// Both outlets run this same code: the outlet is only where the load is. The
// summary is first put in the reference meter's units with the outlet's
// calibration (_shared/calibration.ts), so samples from A and B compare.
//
// Body: { deviceId, outlet, eventId, startedAt (epoch ms), stage: 1 | 2,
//         features: { avg_power_w, avg_pf?, avg_voltage_v?, startup_peak_ratio?,
//                     settling_time_s?, power_variation?, cycle_period_s?,
//                     standby_power_w?, unstable? },
//         running?: [event IDs the plug is running now] }
// Auth: x-device-key. Idempotent per (eventId, stage).
// Reply: { status, applianceId, applianceName, candidates, suggested, registerAs,
//          promptText, cutoffS, stage, reason, restGapS, restGapMinW, ... }
//          (see sessionReply; restGap*: recognition_config's thermostat rest;
//          maxOverrides: recognition_config.max_overrides, "Keep it on" per run;
//          resumeAfterPowerCut: a confirmed non-heating appliance, turned back
//          on by the plug after a power cut)
import { deviceIdOf, requireDevice } from "../_shared/auth.ts";
import { db } from "../_shared/db.ts";
import { HttpError, json, outletOf, readJson, serve } from "../_shared/http.ts";
import { isCharger, isNonHeating, type Recognition, parseFeatures, recognize, recognizeWithChargers, type Stage } from "../_shared/matching.ts";
import {
  learnFromConfirmed,
  loadAppliance,
  loadAppliances,
  loadConfig,
  ownerOf,
  sessionReply,
} from "../_shared/recognition_db.ts";
import { parseRunning, staleRuns } from "../_shared/stale_runs.ts";
import { calibrate, calibrationFromRow } from "../_shared/calibration.ts";

/** The outlet's sensor calibration (1.0 until tool/calibrate.ts sets it). */
async function loadCalibration(deviceId: string, outlet: string) {
  const { data, error } = await db.from("outlets").select("power_cal, voltage_cal, pf_cal")
    .eq("device_id", deviceId).eq("outlet", outlet).maybeSingle();
  if (error) throw error;
  return calibrationFromRow(data);
}

type Row = Record<string, unknown>;

/** The run's appliance is a charger: its power follows the battery, so the
 * plug does not trip it for a sudden rise (POWER_ANOMALY); overcurrent still
 * applies. */
async function varyingPowerOf(applianceId: unknown): Promise<boolean> {
  if (typeof applianceId !== "string" || !applianceId) return false;
  const { data, error } = await db.from("appliance_instances")
    .select("appliance_types(icon_key)").eq("id", applianceId).maybeSingle();
  if (error || !data) return false;
  // One type per appliance (Supabase may give it as an object or a list).
  const t = data.appliance_types as unknown;
  return isCharger((Array.isArray(t) ? t[0] : t as Row | null)?.icon_key);
}

/** After a power cut the plug turns this run back on by itself (2026-12-13):
 * only a CONFIRMED appliance of a non-heating type (fan, charger, TV, lamp,
 * or a type the user added as "does not heat"). Heating, "Other" and unknown
 * loads stay locked, as before. */
async function resumeAfterPowerCut(s: Row): Promise<boolean> {
  if (s.status !== "MATCHED_CONFIRMED" || typeof s.appliance_id !== "string") return false;
  const { data, error } = await db.from("appliance_instances")
    .select("appliance_types(icon_key)").eq("id", s.appliance_id).maybeSingle();
  if (error || !data) return false;
  const t = data.appliance_types as unknown;
  return isNonHeating((Array.isArray(t) ? t[0] : t as Row | null)?.icon_key);
}

serve(async (req) => {
  requireDevice(req);
  const body = await readJson(req);
  const deviceId = deviceIdOf(body.deviceId);
  const outlet = outletOf(body.outlet);
  const eventId = typeof body.eventId === "string" && /^[A-Za-z0-9_-]{1,88}$/.test(body.eventId) ? body.eventId : null;
  if (!eventId) throw new HttpError(400, "eventId must match [A-Za-z0-9_-]{1,88}");
  const startedAt = Number(body.startedAt);
  if (!Number.isFinite(startedAt) || startedAt < 1_700_000_000_000) {
    throw new HttpError(400, "startedAt must be epoch ms after the plug's clock was set");
  }
  if (body.stage !== 1 && body.stage !== 2) throw new HttpError(400, "stage must be 1 or 2");
  const stage = body.stage as Stage;
  const rawFeatures = parseFeatures(body.features);
  if (typeof rawFeatures === "string") throw new HttpError(400, rawFeatures);

  const [config, owner, calibration] = await Promise.all([loadConfig(), ownerOf(deviceId), loadCalibration(deviceId, outlet)]);
  // In the reference meter's units, so Outlet A and Outlet B samples compare.
  const features = calibrate(rawFeatures, calibration);
  // Every answer also carries the thermostat-rest settings for the plug.
  const reply = async (s: Row) => ({ ...sessionReply(s), restGapS: config.restGapS, restGapMinW: config.restGapMinW,
    maxOverrides: config.maxOverrides, varyingPower: await varyingPowerOf(s.appliance_id),
    resumeAfterPowerCut: await resumeAfterPowerCut(s) });
  const { data: existing, error: existingError } = await db.from("outlet_sessions")
    .select("*").eq("event_id", eventId).maybeSingle();
  if (existingError) throw existingError;
  if (existing && (existing.device_id !== deviceId || existing.outlet !== outlet)) {
    throw new HttpError(409, "eventId belongs to another outlet");
  }
  // A retry, a late Stage 1, or a run that has already ended: answer as before.
  if (existing && (existing.stage >= stage || existing.ended_at)) return json(await reply(existing));

  // The user (or registration) already said what this is: keep their answer.
  // At Stage 2 a user confirmation also teaches the profile (EMA), once.
  if (existing && (existing.confirmed_by === "user" || existing.confirmed_by === "registration")) {
    const update: Row = { stage, features, raw_features: rawFeatures };
    if (stage === 2 && existing.confirmed_by === "user" && !existing.sample_recorded && existing.appliance_id && owner) {
      const learned = await learnFromConfirmed(await loadAppliance(owner, existing.appliance_id), features, eventId, config);
      update.sample_recorded = learned != null;
      if (learned) update.profile_id = learned.profileId;
    }
    const { data, error } = await db.from("outlet_sessions").update(update).eq("id", existing.id).select("*").single();
    if (error) throw error;
    return json(await reply(data));
  }

  // Close the plug's runs that have ended though their end was never reported
  // (an earlier run on this outlet, a run from before a restart, a run the
  // plug no longer lists), so an appliance left "in use" there by a lost
  // report can be recognised on either outlet.
  {
    const { data: open, error } = await db.from("outlet_sessions")
      .select("id, event_id, outlet").eq("device_id", deviceId).is("ended_at", null);
    if (error) throw error;
    const now = new Date().toISOString();
    for (const s of staleRuns(open ?? [], { eventId, outlet, running: parseRunning(body.running) })) {
      const { error } = await db.from("outlet_sessions")
        .update({ ended_at: now, end_reason: s.reason }).eq("id", s.id).is("ended_at", null);
      if (error) throw error;
    }
  }

  const decide = async (): Promise<Recognition> => {
    if (!owner) {
      return {
        status: "UNKNOWN", match: null, candidates: [], suggested: null, registerAs: null,
        promptText: "Link this WisePlug to your account to recognise appliances.",
        cutoffS: config.defaultCutoffS, reason: "The plug has no owner, so it has no registered appliances.",
      };
    }
    // recognize() + a charger reading is never offered as a new appliance.
    return recognizeWithChargers({
      features, stage, here: { deviceId, outlet },
      appliances: await loadAppliances(owner, eventId),
      previousApplianceId: (existing?.appliance_id as string | null) ?? null,
      // Stage 1 asked "A or B?" (not answered yet): Stage 2 keeps asking.
      previousCandidateIds: existing?.status === "AMBIGUOUS"
        ? (((existing.candidates as Row | null)?.candidates as Row[] | undefined) ?? [])
          .map((k) => String(k.applianceId))
        : [],
      config,
    });
  };
  const row = (r: Recognition): Row => ({
    device_id: deviceId,
    outlet,
    event_id: eventId,
    appliance_id: r.match?.appliance.id ?? null,
    profile_id: r.match?.profile.id ?? null,
    status: r.status,
    confirmed_by: r.status === "MATCHED_CONFIRMED" ? "stage2" : null,
    // The automatic decision, kept for evaluation when the user later answers.
    predicted_status: r.status,
    predicted_appliance_id: r.match?.appliance.id ?? null,
    stage,
    started_at: new Date(startedAt).toISOString(),
    last_score: r.match ? Math.round(r.match.score * 1000) / 1000 : null,
    cutoff_s: r.cutoffS,
    candidates: {
      candidates: r.candidates,
      suggested: r.suggested,
      registerAs: r.registerAs,
      applianceName: r.match?.appliance.name ?? null,
      modeName: r.match?.profile.modeName ?? null,
      reason: r.reason,
      // Charger: the app shows only "confirm" / "which charger", no register.
      chargerChoice: r.chargerChoice ?? false,
    },
    prompt_text: r.promptText,
    features,
    raw_features: rawFeatures,
  });
  const write = (r: Recognition) => existing
    ? db.from("outlet_sessions").update(row(r)).eq("id", existing.id).select("*").single()
    : db.from("outlet_sessions").insert(row(r)).select("*").single();

  let result = await decide();
  let { data: saved, error } = await write(result);
  if (error?.code === "23505") {
    // Another outlet claimed the same appliance a moment ago (or this run was
    // inserted by a parallel retry): decide again with the latest sessions.
    const { data: again } = await db.from("outlet_sessions").select("*").eq("event_id", eventId).maybeSingle();
    if (again && !existing) return json(await reply(again));
    result = await decide();
    ({ data: saved, error } = await write(result));
  }
  if (error) throw error;

  if (result.status === "MATCHED_CONFIRMED" && result.match) {
    const { error: lastError } = await db.from("appliance_instances")
      .update({ last_device_id: deviceId, last_outlet: outlet, last_seen_at: new Date().toISOString() })
      .eq("id", result.match.appliance.id);
    if (lastError) throw lastError;
  }
  return json(await reply(saved!), existing ? 200 : 201);
});
