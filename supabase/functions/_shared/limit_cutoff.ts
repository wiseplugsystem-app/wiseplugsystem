// Does a run the plug switched off by itself count as one use ("Times used")?
// Pure logic: runs in the Edge Functions and in `node --test`.
//
// LOCKED_OUT alone does not say why: a power cut during a run and the
// electrical trips (OVERCURRENT, POWER_ANOMALY) end the same way. Only a safe
// time that ran out with the warning unanswered is a full-length use.

/** The plug's warning before it switches off (firmware safety_state.h WARNING_MS). */
export const WARNING_S = 63;

/**
 * The safe time ran out, nobody answered and the plug switched the outlet off.
 * Firmware from the 70th commit says so itself ([limitCutoff]). Older firmware
 * does not: there the run lasted exactly its limit plus the warning (a few
 * seconds of rounding allowed), which a power cut or a trip does not.
 */
export function isLimitCutoff(
  r: { endReason: string; durationS: number; limitS: number; limitCutoff?: unknown },
): boolean {
  if (r.endReason !== "LOCKED_OUT") return false;
  if (typeof r.limitCutoff === "boolean") return r.limitCutoff;
  const past = r.durationS - r.limitS;
  return r.limitS > 0 && past >= WARNING_S - 1 && past <= WARNING_S + 2;
}

/** The report and the recognized run are the same run (both carry its start). */
export const sameRun = (a: string, b: string): boolean => Math.abs(Date.parse(a) - Date.parse(b)) <= 60_000;
