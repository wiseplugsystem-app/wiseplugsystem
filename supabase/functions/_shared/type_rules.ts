// What a type added by the user ("Add or remove types") counts as. Its icon
// key decides its safe time (matching.ts, heating_safe_times), so no extra
// column is needed.
import { isNonHeating } from "./matching.ts";

export interface HeatingRow {
  icon_key: string;
  words: string[];
  max_runtime_mins: number;
}

/**
 * The icon key to store for a new type [name]. [iconKey] is the picture the
 * app found for the name; [heats] is the user's answer to "Does it heat?".
 *   - a known heating type, by picture or by a word in its name ("iron"),
 *     stays that heating type whatever the answer;
 *   - "Yes": "heater" (30 min while learning, at most 60 min);
 *   - "No": its own non-heating key ("tv"), or "non_heating" (4 h while learning).
 */
export function addedTypeKey(name: string, iconKey: string | null, heats: boolean, heating: HeatingRow[]): string {
  const lower = name.toLowerCase();
  const known = heating.find((h) => h.icon_key === iconKey) ??
    heating.filter((h) => h.words.some((w) => lower.includes(w)))
      .sort((a, b) => a.max_runtime_mins - b.max_runtime_mins)[0];
  if (known) return known.icon_key;
  if (heats) return "heater";
  return isNonHeating(iconKey) ? iconKey! : "non_heating";
}
