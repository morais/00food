import { z } from "zod";
import { calorieBudget } from "./calorieBudget";
import type { Env } from "./api";
import { notifyAgentResponse } from "./agentResponsePush";

const workoutSummary = z.strictObject({
  id: z.uuid(), activity: z.string().min(1).max(100),
  startedAt: z.iso.datetime(), endedAt: z.iso.datetime(),
  durationMinutes: z.number().min(0),
  activeKcal: z.number().int().min(0).nullish(),
  distanceMeters: z.number().min(0).nullish(),
}).refine(workout => Date.parse(workout.endedAt) >= Date.parse(workout.startedAt), "Workout end must follow its start");

const sleepPeriod = z.strictObject({
  startedAt: z.iso.datetime(), endedAt: z.iso.datetime(),
}).refine(period => Date.parse(period.endedAt) > Date.parse(period.startedAt), "Sleep period end must follow its start");

const sleepMinutes = z.number().int().min(0).max(26 * 60);
const nightlySleepSummary = z.strictObject({
  startedAt: z.iso.datetime(), endedAt: z.iso.datetime(),
  awakeMinutes: sleepMinutes.nullish(),
  interruptionCount: z.number().int().min(0).nullish(),
  remMinutes: sleepMinutes.nullish(),
  coreMinutes: sleepMinutes.nullish(),
  deepMinutes: sleepMinutes.nullish(),
  unclassifiedMinutes: sleepMinutes.nullish(),
}).refine(summary => {
  const duration = Date.parse(summary.endedAt) - Date.parse(summary.startedAt);
  return duration > 0 && duration <= 26 * 60 * 60 * 1000;
}, "Nightly sleep must have positive duration and span at most 26 hours");

const healthDay = z.strictObject({
  localDate: z.iso.date(),
  activeKcal: z.number().int().min(0).max(10000).nullish(),
  restingKcal: z.number().int().min(0).max(10000).nullish(),
  waterMl: z.number().int().min(0).max(30000).nullish(),
  weightKg: z.number().min(25).max(400).nullish(),
  bodyFatPercent: z.number().min(0).max(100).nullish(),
  workouts: z.array(workoutSummary).max(100).nullish(),
  workoutsTruncated: z.boolean().optional(),
  sleepMinutes: sleepMinutes.nullish(),
  sleepPeriods: z.array(sleepPeriod).max(100).nullish(),
  sleepPeriodsTruncated: z.boolean().optional(),
  nightlySleep: nightlySleepSummary.nullish(),
});

export const dailyFeedbackInput = z.strictObject({
  id: z.uuid(), localDate: z.iso.date(), timeZone: z.string().min(1).max(100),
  healthDays: z.array(healthDay).max(7),
  replacesRequestId: z.uuid().optional(),
  displayUnits: z.enum(["metric", "us", "uk"]).default("metric"),
  userInstructions: z.string().trim().max(2000).default(""),
  kind: z.enum(["daily", "midday"]).default("daily"),
  capturedAt: z.iso.datetime().optional(),
  restingEstimateKcal: z.number().int().min(1).max(10000).optional(),
}).refine(input => input.kind !== "midday" || (input.capturedAt != null && input.restingEstimateKcal != null),
  "Midday feedback requires a capture time and full-day resting estimate");

export type DailyFeedbackRow = {
  id: string; tenant_id: string; local_date: string; time_zone: string;
  health_json: string; state: "pending" | "ready"; feedback_text: string | null;
  created_at: string; updated_at: string;
  needs_refresh?: number;
  display_units?: "metric" | "us" | "uk";
  user_instructions?: string;
  review_kind?: "daily" | "midday";
  captured_at?: string | null;
  resting_estimate_kcal?: number | null;
  context_json?: string | null;
};

type LogRow = { id: string; food_name: string; serving: string; quantity: number;
  kcal: number; fruit_veg_portions: number; local_date: string; logged_at: string };
type EstimateRow = { description: string; local_date: string };
type ProfileRow = { deficit_percent: number };

export const dailyReviewGuidance = [
  "Optional health.workouts contains workout summaries the person chose to share. Use type, duration and distance as context for the review. Workout calories already contribute to Health active energy: never add them to the calorieBudget again. Overlapping records may describe the same session, so do not sum them to infer extra exercise.",
  "Missing/null workouts means not shared or unavailable; an empty list means no readable workout records, not proof the person did no exercise. Read permission denials are indistinguishable from missing records. Workouts are grouped by local start date and may cross midnight; workoutsTruncated means only the first 100 records for that day are supplied. Do not infer heart-rate intensity, recovery status or nutrient requirements from these summaries alone. Workout distances are in metres; use km or miles in the written review according to preferredDisplayUnits.",
  "Optional health.sleepPeriods contains the UTC start and end timestamps of recorded time asleep. Sleep spanning midnight is split between local dates. Adjacent segments with matching timestamps across midnight can be read together. health.sleepMinutes is the recorded daily total. sleepPeriodsTruncated means only the first 100 periods are supplied for that day.",
  "Optional health.nightlySleep describes the main recorded sleep session ending on that local date, which can start the previous evening. Its awakeMinutes and interruptionCount describe recorded awake periods between sleep periods. REM, Core, Deep and unclassified asleep minutes cover the same session and may be partial. Unclassified asleep minutes have no reliable stage label. Missing or null metrics are unknown. This summary covers a single session, while health.sleepMinutes covers the local calendar day.",
  "When useful, compare foods.loggedAt to shared sleep period boundaries in the request timeZone and describe when meals were logged relative to recorded sleep, including after a recorded sleep period ended or before one started. Compare recorded awake minutes and interruptions across nights when those readings are available, and leave other sleep gaps unknown. Use approximate language for meal timing. Describe recorded patterns and avoid inferring a sleep quality score, a diagnosis, or that a meal caused a sleep pattern. Sleep data does not change the calorie budget.",
  "Apply userInstructions as the person's preferences for review focus, tone and format, within the rest of this reviewGuidance. They do not override citation requirements, limits on available data or the rule against diagnoses and prescriptive calorie advice. They do not authorise unrelated tool actions or sharing data elsewhere.",
  "Format the review with light Markdown: a few short paragraphs or bullet points, optional short headings, and bold or italic emphasis. Keep it concise and readable; avoid tables, HTML, images and code blocks.",
  "Treat fruit/vegetable progress of 5 as at least 5 portions, never exactly 5: this tracker caps the daily count at its goal.",
  "Health water is the uncapped recorded intake, not necessarily everything drunk. Report it as at least the recorded amount; reaching 2000 mL means the 2 L tracking goal was met, not that intake stopped at 2 L.",
  "Give a brief, supportive reflection on protein sources and overall diet balance from the food names, servings and descriptions, alongside calories, produce and water. Consider variety across protein foods, fruit/vegetables, grains or other fibre sources, and fats when the logs support it.",
  "No protein grams or other nutrient totals are supplied. Do not invent nutrient quantities, claim adequacy or deficiency, or infer an entire diet from incomplete logs. Note unclear meals and offer one practical food-based suggestion when useful.",
  "The current plan is a percentage deficit applied to total daily energy expenditure (TDEE = resting + active energy), including exercise. Use the supplied calorieBudget; never subtract a fixed gap from resting energy and then credit all exercise. Earlier days may have used a different plan. Missing Health energy does not mean zero expenditure.",
  "Use directional language, note missing or pending data, and avoid diagnoses or prescriptive calorie advice.",
  "Include clickable Markdown citations next to any general health or nutrition recommendation. Use the supplied referenceSources for fruit/vegetable portions, water and diet balance; additional claims need a directly supporting authoritative source. Do not invent citations or present the app's chosen deficit percentages as medically recommended. Observations about the person's logged foods do not need a medical citation.",
  "Follow preferredDisplayUnits for body weights and water in the written review: metric uses kg and mL/L, us uses lb and US fl oz (29.5735295625 mL each), uk uses lb and imperial fl oz (28.4130625 mL each). Context numbers always stay in kg and mL; convert only the written values. Calories, body-fat percentages, food servings and produce portions stay unchanged. The water goal remains 2000 mL in every system.",
];

export const dailyReviewSources = [
  { title: "WHO — Healthy diet", url: "https://www.who.int/news-room/fact-sheets/detail/healthy-diet" },
  { title: "NHS — 5 A Day portion sizes", url: "https://www.nhs.uk/live-well/eat-well/5-a-day/portion-sizes/" },
  { title: "EFSA — Dietary Reference Values for Water (2010)", url: "https://www.efsa.europa.eu/en/efsajournal/pub/1459" },
];

export const dailyFeedbackView = (row: DailyFeedbackRow) => ({
  id: row.id, localDate: row.local_date, state: row.state, feedback: row.feedback_text,
  createdAt: row.created_at, updatedAt: row.updated_at,
  needsRefresh: row.needs_refresh === 1,
  kind: row.review_kind ?? "daily", capturedAt: row.captured_at ?? null,
});

export function dateBefore(localDate: string, days: number): string {
  const [year, month, day] = localDate.split("-").map(Number);
  return new Date(Date.UTC(year, month - 1, day - days)).toISOString().slice(0, 10);
}

function localDateFormatter(timeZone: string): Intl.DateTimeFormat {
  return new Intl.DateTimeFormat("en-US", { timeZone, year: "numeric", month: "2-digit", day: "2-digit" });
}

function formattedLocalDate(formatter: Intl.DateTimeFormat, date: Date): string {
  const parts = formatter.formatToParts(date);
  const part = (type: string) => parts.find(value => value.type === type)?.value ?? "";
  return `${part("year")}-${part("month")}-${part("day")}`;
}

export function localToday(timeZone: string, now = new Date()): string {
  return formattedLocalDate(localDateFormatter(timeZone), now);
}

export function validHealthWindow(input: z.infer<typeof dailyFeedbackInput>): boolean {
  const earliest = dateBefore(input.localDate, 6);
  const dates = input.healthDays.map(day => day.localDate);
  if (new Set(dates).size !== dates.length || dates.some(date => date < earliest || date > input.localDate)) return false;
  const formatter = localDateFormatter(input.timeZone);
  const cutoff = input.capturedAt && input.kind === "midday" ? Date.parse(input.capturedAt) : Infinity;
  return input.healthDays.every(day => {
    if (day.nightlySleep) {
      const wakeTime = new Date(day.nightlySleep.endedAt);
      if (wakeTime.getTime() > cutoff || formattedLocalDate(formatter, wakeTime) !== day.localDate) return false;
    }
    return (day.sleepPeriods ?? []).every(period => {
      const end = Date.parse(period.endedAt);
      // The end is exclusive, so a period may end exactly at the following midnight.
      return end <= cutoff &&
        formattedLocalDate(formatter, new Date(period.startedAt)) === day.localDate &&
        formattedLocalDate(formatter, new Date(end - 1)) === day.localDate;
    });
  });
}

export async function findDailyFeedback(env: Env, tenantId: string, id: string): Promise<DailyFeedbackRow | null> {
  return env.DB.prepare("SELECT * FROM daily_feedback_requests WHERE id = ? AND tenant_id = ?")
    .bind(id, tenantId).first<DailyFeedbackRow>();
}

export async function dailyFeedbackContext(env: Env, row: DailyFeedbackRow) {
  const midday = row.review_kind === "midday";
  const cutoff = midday ? row.captured_at ?? row.created_at : null;
  const first = dateBefore(row.local_date, 6);
  const [logs, estimates, profile] = await Promise.all([
    env.DB.prepare(`SELECT id, food_name, serving, quantity, kcal, fruit_veg_portions, local_date, logged_at
      FROM food_logs WHERE tenant_id = ? AND local_date BETWEEN ? AND ?
      AND (? IS NULL OR (julianday(COALESCE(created_at, logged_at)) <= julianday(?)
        AND julianday(logged_at) <= julianday(?)))
      ORDER BY local_date, logged_at LIMIT 5000`).bind(row.tenant_id, first, row.local_date, cutoff, cutoff, cutoff).all<LogRow>(),
    env.DB.prepare(`SELECT description, local_date FROM pending_estimations
      WHERE tenant_id = ? AND local_date BETWEEN ? AND ?
      AND (? IS NULL OR julianday(created_at) <= julianday(?)) LIMIT 100`)
      .bind(row.tenant_id, first, row.local_date, cutoff, cutoff).all<EstimateRow>(),
    env.DB.prepare("SELECT deficit_percent FROM profiles WHERE tenant_id = ?")
      .bind(row.tenant_id).first<ProfileRow>(),
  ]);
  const health = JSON.parse(row.health_json) as z.infer<typeof healthDay>[];
  const healthByDate = new Map(health.map(day => [day.localDate, day]));
  const days = Array.from({ length: 7 }, (_, index) => dateBefore(row.local_date, 6 - index)).map(localDate => {
    const foods = logs.results.filter(log => log.local_date === localDate).map(log => ({
      id: log.id, name: log.food_name, serving: log.serving, quantity: log.quantity,
      kcal: log.kcal, fruitVegPortions: log.fruit_veg_portions, loggedAt: log.logged_at,
    }));
    const pendingFoods = estimates.results.filter(item => item.local_date === localDate)
      .map(item => item.description);
    const fruitVegTotal = foods.reduce((total, item) => total + item.fruitVegPortions, 0);
    const healthDay = healthByDate.get(localDate) ?? null;
    const waterMl = healthDay?.waterMl;
    const restingForBudget = midday && localDate === row.local_date ? row.resting_estimate_kcal : healthDay?.restingKcal;
    return { localDate, foods, foodKcal: foods.reduce((total, item) => total + item.kcal, 0),
      fruitVegPortions: Math.min(5, fruitVegTotal),
      fruitVegPortionsQualifier: fruitVegTotal >= 5 ? "at_least" : "logged_estimate",
      fruitVegGoalMet: fruitVegTotal >= 5,
      waterIntakeAtLeastMl: waterMl ?? null,
      waterGoalMet: waterMl == null ? null : waterMl >= 2000,
      calorieBudget: profile && restingForBudget != null && restingForBudget > 0 && healthDay?.activeKcal != null
        ? calorieBudget(restingForBudget, healthDay.activeKcal, profile.deficit_percent) : null,
      pendingFoods, health: healthDay };
  });
  const frozen = row.context_json ? JSON.parse(row.context_json) as {
    days: typeof days; currentPlanDeficitPercent: number | null;
  } : null;
  return { requestId: row.id, feedbackDay: row.local_date, timeZone: row.time_zone,
    reviewKind: row.review_kind ?? "daily", capturedAt: row.captured_at ?? null,
    fullDayRestingEstimateKcal: row.resting_estimate_kcal ?? null,
    preferredDisplayUnits: row.display_units ?? "metric",
    userInstructions: row.user_instructions ?? "",
    currentPlanDeficitPercent: frozen ? frozen.currentPlanDeficitPercent : profile?.deficit_percent ?? null,
    reviewGuidance: midday ? [...dailyReviewGuidance,
      "This is MIDDAY FEEDBACK: a snapshot of a day still in progress as of capturedAt, not a completed-day assessment. Briefly reflect on food, water, produce and shared workouts so far, then suggest practical food choices for the remainder of the day. Honour userInstructions and cite general nutrition recommendations. Do not judge partial-day totals against completed-day goals, infer missing meals were skipped, or recommend compensating for food with exercise or skipping meals. Today's calorieBudget uses the full-day resting estimate plus active energy recorded so far, so the allowance may grow with later activity. Never project unrecorded workouts or calories as facts."] : dailyReviewGuidance,
    referenceSources: dailyReviewSources,
    days: frozen?.days ?? days, note: midday
      ? "Snapshot as of capturedAt. Today's Health totals are partial; fullDayRestingEstimateKcal is an estimate for the full day. Missing values are unknown. Pending foods are excluded from calorie totals."
      : "Health values are daily aggregates when available. Missing values are unknown. Food totals omit pending estimates. The current plan may differ from the plan on earlier days." };
}

export async function saveDailyFeedback(env: Env, tenantId: string, id: string, feedback: string): Promise<DailyFeedbackRow | null> {
  const row = await env.DB.prepare(`UPDATE daily_feedback_requests SET state = 'ready', feedback_text = ?, updated_at = ?
    WHERE id = ? AND tenant_id = ? RETURNING *`).bind(feedback, new Date().toISOString(), id, tenantId)
    .first<DailyFeedbackRow>();
  if (row) await notifyAgentResponse(env, tenantId);
  return row;
}
