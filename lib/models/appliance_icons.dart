import 'package:flutter/material.dart';

/// Every appliance icon in the app is defined here, and only here.
///
/// The icons are Google's Material Icons as built into Flutter (Apache
/// License 2.0, see CREDITS.md): one consistent set, outline style, no brand
/// logos. Each standard appliance type has a [key], stored per type in the
/// database (appliance_types.icon_key), so all "Electric fan" appliances share
/// the fan icon. Where the set has no exact icon, the closest clear one is
/// used (marked "closest" below).
class ApplianceKind {
  /// Stored in appliance_types.icon_key.
  final String key;

  /// What the user sees and picks ("What are you adding?").
  final String label;
  final IconData icon;

  /// Words in a type or appliance name that point to this kind.
  final List<String> words;
  const ApplianceKind(this.key, this.label, this.icon, this.words);
}

/// The standard types, in the order of the "What are you adding?" grid.
/// Matching (kindForType) tries them in this order, so the more specific
/// words come first ("air fryer" before "air", "hair dryer" before "dryer").
const applianceKinds = <ApplianceKind>[
  ApplianceKind('fan', 'Electric fan', Icons.air, ['fan']), // closest: wind
  ApplianceKind('rice_cooker', 'Rice cooker', Icons.rice_bowl, ['rice']),
  ApplianceKind('flat_iron', 'Flat iron', Icons.iron, ['iron', 'straightener']),
  ApplianceKind('air_fryer', 'Air fryer', Icons.outdoor_grill, [
    'fryer',
  ]), // closest
  ApplianceKind('microwave', 'Microwave', Icons.microwave, ['microwave']),
  ApplianceKind('kettle', 'Electric kettle', Icons.coffee_maker, [
    'kettle',
  ]), // closest
  ApplianceKind('tv', 'TV', Icons.tv, ['tv', 'television']),
  ApplianceKind('refrigerator', 'Refrigerator', Icons.kitchen, [
    'fridge',
    'refrigerator',
  ]),
  ApplianceKind('laptop_charger', 'Laptop charger', Icons.laptop, [
    'laptop',
    'computer',
  ]),
  ApplianceKind('phone_charger', 'Phone charger', Icons.charging_station, [
    'phone',
    'charger',
  ]),
  ApplianceKind('lamp', 'Lamp / LED bulb', Icons.lightbulb_outline, [
    'lamp',
    'bulb',
    'light',
  ]),
  ApplianceKind('water_dispenser', 'Water dispenser', Icons.water_drop, [
    'dispenser',
  ]), // closest
  ApplianceKind('hair_dryer', 'Hair dryer', Icons.dry, [
    'hair',
    'dryer',
  ]), // closest
  ApplianceKind('blender', 'Blender', Icons.blender, ['blender']),
  ApplianceKind('induction_cooker', 'Induction cooker', Icons.countertops, [
    'induction',
    'stove',
  ]), // closest
  ApplianceKind(
    'washing_machine',
    'Washing machine',
    Icons.local_laundry_service,
    ['washing', 'washer', 'laundry'],
  ),
  ApplianceKind('aircon', 'Aircon', Icons.ac_unit, [
    'aircon',
    'air con',
    'air-con',
    'conditioner',
  ]),
];

/// What WisePlug's hardware can carry (socket 10 A 250 V, SSR-40DA on a
/// heatsink): 8 A for a load that stays on, 80 % of 10 A. The plug enforces
/// it (CONTINUOUS_CURRENT_A in the firmware); the app says it in words.
const maxApplianceWatts = 1760;

/// [maxApplianceWatts] as people read it: "1,760 W".
final maxApplianceText = '${wattsText(maxApplianceWatts)} W';

/// The usual power of each type, lowest to highest setting (W), from the
/// owner's appliance breakdown. Unverified estimates, shown as a guide on the
/// "What are you adding?" tiles; the label and WisePlug's own measurement
/// decide. Only types listed here, and within [maxApplianceWatts], can be
/// picked (see [canAdd]): the fan, flat iron, rice cooker and the two
/// chargers; anything else is "Other".
const applianceWatts = <String, (int, int)>{
  'fan': (35, 65), // speed 1 to 3 (a DC-motor fan: from about 5 W)
  'flat_iron': (1000, 1500), // while heating; 0 W while resting
  'rice_cooker': (30, 750), // keep warm 30-50 W, cooking 300-750 W
  'laptop_charger': (10, 140), // trickle 10-15 W, fast up to 140 W
  'phone_charger': (5, 120), // standard 5-10 W, fast up to 120 W
  // Not offered: their range goes above the limit.
  'kettle': (1200, 3000),
  'hair_dryer': (500, 3000),
  'induction_cooker': (300, 3000),
  'washing_machine': (300, 2200), // up to 2,200 W with its water heater
  'aircon': (800, 2000),
};

/// At most this many settings per appliance (register-sample's MAX_LEVELS).
const maxLevels = 6;

/// The settings WisePlug takes a sample of, one each, in order. A fan's
/// levels are chosen by the user ([speeds], 1 to 4: Level 1 the slowest); a
/// rice cooker's two modes. A flat iron heats at the same 1,000–1,500 W on
/// every dial setting (the dial only changes how long it rests at 0 W), so
/// it takes one sample. A charger picks its charging speed by itself: one
/// setting, sampled samples_per_charger times at different battery levels.
/// Anything else takes one sample ("Other" can add more settings).
List<String> levelsFor(ApplianceKind kind, {int speeds = 3}) =>
    switch (kind.key) {
      'fan' => [for (var i = 1; i <= speeds; i++) 'Level $i'],
      'flat_iron' => const ['Heating'],
      'rice_cooker' => const ['Cook', 'Keep warm'],
      'laptop_charger' || 'phone_charger' => const ['Charging'],
      _ => const ['Normal'],
    };

/// Heating appliances: the user chooses how many heat settings they have
/// (1 to [maxHeatLevels]). Their settings heat at the same power (the dial
/// only changes when the thermostat clicks off), so a setting matching one
/// already saved is still saved during registration; WisePlug recognizes
/// the appliance, the setting name may not be exact.
const heatKinds = {
  'flat_iron',
  'rice_cooker',
  'air_fryer',
  'microwave',
  'water_dispenser',
};
const maxHeatLevels = 5;
bool isHeatKind(ApplianceKind kind) => heatKinds.contains(kind.key);

/// A heating appliance's settings when the user chose [count]: its usual
/// ones for its usual count (a rice cooker's Cook and Keep warm), else
/// "Level 1" … "Level n".
List<String> heatLevelsFor(ApplianceKind kind, int count) {
  final usual = levelsFor(kind);
  if (count == usual.length) return usual;
  if (count == 1) return [usual.first];
  return [for (var i = 1; i <= count; i++) 'Level $i'];
}

/// A rice cooker's label from the power it uses (2026-12-13): cooking draws
/// hundreds of watts (about 430 W measured), keeping warm only a few tens.
/// Null for any other appliance, or with no reading.
const riceCookerCookingW = 150.0;
String? riceCookerState(ApplianceKind kind, double? watts) {
  if (kind.key != 'rice_cooker' || watts == null || watts < 1) return null;
  return watts >= riceCookerCookingW ? 'Cooking' : 'Keeping warm';
}

/// "30–100 W", "1,200–3,000 W".
String wattsText(int w) =>
    w < 1000 ? '$w' : '${w ~/ 1000},${(w % 1000).toString().padLeft(3, '0')}';
String? wattRangeText(String key) {
  final r = applianceWatts[key];
  return r == null ? null : '${wattsText(r.$1)}–${wattsText(r.$2)} W';
}

/// A standard type the user can pick in "What are you adding?": it has a
/// listed range, within what WisePlug can carry. Anything else goes under
/// "Other" (and is still refused if measured above the limit).
bool canAdd(ApplianceKind kind) {
  final range = applianceWatts[kind.key];
  return range != null && range.$2 <= maxApplianceWatts;
}

/// Kinds WisePlug cannot power: their range goes above [maxApplianceWatts]
/// (aircon, hair dryer, induction cooker, washing machine, electric kettle).
/// They keep their icon (for names like "Aircon") but cannot be added; an
/// appliance measured above the limit is refused too (register-sample).
final unsupportedKinds = {
  for (final MapEntry(:key, value: (_, max)) in applianceWatts.entries)
    if (max > maxApplianceWatts) key,
};

/// Any other appliance: a general electrical icon.
const otherKind = ApplianceKind(
  'other',
  'Other',
  Icons.electrical_services,
  [],
);

/// A load WisePlug has not recognised (yet): a question mark, so it never
/// looks like a known appliance.
const unknownKind = ApplianceKind(
  'unknown',
  'Unknown appliance',
  Icons.question_mark,
  [],
);

/// The kind stored as [key] (appliance_types.icon_key); "Other" if unknown.
ApplianceKind kindOfKey(String? key) {
  if (key == unknownKind.key) return unknownKind;
  for (final k in applianceKinds) {
    if (k.key == key) return k;
  }
  return otherKind;
}

/// Stored as the icon key of a type the user added and said does not heat
/// (supabase/functions/_shared/type_rules.ts).
const nonHeatingKey = 'non_heating';

/// One of the user's own types ("Router"): not one of the standard pictures
/// that are always offered, and not one WisePlug cannot power.
bool isOwnType(String typeName) => !applianceKinds.any(
  (k) =>
      k.label.toLowerCase() == typeName.toLowerCase() &&
      (canAdd(k) || unsupportedKinds.contains(k.key)),
);

/// The kind of an appliance of type [typeName]: its stored [iconKey] if any,
/// else guessed from the words in the type (e.g. "Electric fan" -> fan),
/// else "Other".
ApplianceKind kindForType(String? typeName, {String? iconKey}) {
  // A type the user added as "does not heat" has no picture of its own: it is
  // found from its name ("Blender"), as below.
  if (iconKey == nonHeatingKey) return kindForType(typeName);
  if (iconKey != null && iconKey.isNotEmpty) return kindOfKey(iconKey);
  final text = (typeName ?? '').toLowerCase();
  if (text.isEmpty) return otherKind;
  for (final k in applianceKinds) {
    if (k.label.toLowerCase() == text) return k;
  }
  for (final k in applianceKinds) {
    if (k.words.any(text.contains)) return k;
  }
  return otherKind;
}

/// An appliance icon at [size] (24 in lists, 48 on Home and in the grid),
/// in a soft square of [color]. Screen readers read [label] (the appliance's
/// name or type); the name is always shown as text next to it as well.
class ApplianceIcon extends StatelessWidget {
  final ApplianceKind kind;
  final Color color;
  final double size;
  final String? label;
  const ApplianceIcon(
    this.kind, {
    super.key,
    this.color = iconBlue,
    this.size = 24,
    this.label,
  });

  @override
  Widget build(BuildContext context) => Container(
    padding: EdgeInsets.all(size * .4),
    decoration: BoxDecoration(
      color: color.withValues(alpha: .12),
      borderRadius: BorderRadius.circular(size * .6),
    ),
    child: Icon(
      kind.icon,
      color: color,
      size: size,
      semanticLabel: label ?? kind.label,
    ),
  );
}

/// The icons' default colour: a darker WisePlug blue, about 4.6:1 on white
/// (the brand blue #00A4EF is only about 2.7:1, too faint for an icon).
const iconBlue = Color(0xFF0277BD);
