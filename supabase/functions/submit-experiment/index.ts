// Public participant submission endpoint.
// Browsers can call this function with the project's publishable key, but
// the experiment_data table itself grants no direct privileges to anon.
// The server-side service key is never returned to the caller.

import "jsr:@supabase/functions-js/edge-runtime.d.ts";

const corsHeaders = {
  "Access-Control-Allow-Origin": "*",
  "Access-Control-Allow-Headers": "authorization, apikey, content-type, x-client-info",
  "Access-Control-Allow-Methods": "POST, OPTIONS",
  "Content-Type": "application/json; charset=utf-8",
  "Cache-Control": "no-store",
};

function jsonResponse(status: number, payload: Record<string, unknown>) {
  return new Response(JSON.stringify(payload), { status, headers: corsHeaders });
}

function safeKeyEquals(a: string, b: string): boolean {
  if (a.length !== b.length) return false;
  let diff = 0;
  for (let i = 0; i < a.length; i++) diff |= a.charCodeAt(i) ^ b.charCodeAt(i);
  return diff === 0;
}

function isAuthorizedPublishableKey(request: Request): boolean {
  const supplied = request.headers.get("apikey") ?? "";
  if (!supplied) return false;

  const candidates = new Set<string>();
  const raw = Deno.env.get("SUPABASE_PUBLISHABLE_KEYS");
  if (raw) {
    try {
      const parsed = JSON.parse(raw) as Record<string, unknown>;
      for (const value of Object.values(parsed)) {
        if (typeof value !== "string" || !value) continue;
        const resolved = Deno.env.get(value);
        if (resolved) candidates.add(resolved);
        candidates.add(value);
      }
    } catch (_error) {
      return false;
    }
  }
  const legacyAnon = Deno.env.get("SUPABASE_ANON_KEY");
  if (legacyAnon) candidates.add(legacyAnon);

  for (const expected of candidates) {
    if (safeKeyEquals(supplied, expected)) return true;
  }
  return false;
}

type ServerKey = { value: string; isJwt: boolean };

function getServerKey(): ServerKey | null {
  const legacy = Deno.env.get("SUPABASE_SERVICE_ROLE_KEY");
  if (legacy) return { value: legacy, isJwt: true };

  const raw = Deno.env.get("SUPABASE_SECRET_KEYS");
  if (!raw) return null;
  try {
    const parsed = JSON.parse(raw) as Record<string, unknown>;
    for (const value of Object.values(parsed)) {
      if (typeof value !== "string" || !value) continue;
      const resolved = Deno.env.get(value);
      if (resolved?.startsWith("sb_secret_")) return { value: resolved, isJwt: false };
      if (value.startsWith("sb_secret_")) return { value, isJwt: false };
    }
  } catch (_error) {
    return null;
  }
  return null;
}

function isObject(value: unknown): value is Record<string, unknown> {
  return typeof value === "object" && value !== null && !Array.isArray(value);
}

function isNumberInRange(value: unknown, min: number, max: number): boolean {
  return typeof value === "number" && Number.isFinite(value) && value >= min && value <= max;
}

function countSuggestionWords(value: string): number {
  const text = value.trim();
  if (!text) return 0;
  const segmenter = new Intl.Segmenter("zh-CN", { granularity: "word" });
  let count = 0;
  for (const part of segmenter.segment(text)) {
    if (part.isWordLike) count++;
  }
  return count;
}

function validatePayload(body: unknown): string | null {
  if (!isObject(body)) return "Submission body must be a JSON object.";
  if (typeof body.subject_id !== "string" || body.subject_id.trim().length < 1 || body.subject_id.trim().length > 64) {
    return "subject_id must contain 1 to 64 characters.";
  }

  const allowedLocales = ["zh-TW", "zh-HK", "zh-CN", "en"];
  const locale = body.locale === undefined ? "zh-CN" : body.locale;
  if (typeof locale !== "string" || !allowedLocales.includes(locale)) {
    return "locale must be zh-TW, zh-HK, zh-CN, or en.";
  }
  body.locale = locale;

  const participationNumber = body.participation_number === undefined ? 1 : body.participation_number;
  if (participationNumber !== 1 && participationNumber !== 2) {
    return "participation_number must be 1 or 2.";
  }
  const baseSubjectId = body.base_subject_id === undefined
    ? (participationNumber === 1 ? body.subject_id.trim() : "")
    : body.base_subject_id;
  if (typeof baseSubjectId !== "string" || !baseSubjectId.trim() || baseSubjectId.trim().length > 61) {
    return "base_subject_id must contain 1 to 61 characters.";
  }
  const normalizedBaseId = baseSubjectId.trim();
  const expectedSubjectId = participationNumber === 1 ? normalizedBaseId : normalizedBaseId + "-2";
  if (body.subject_id.trim() !== expectedSubjectId) {
    return "subject_id does not match base_subject_id and participation_number.";
  }
  body.subject_id = body.subject_id.trim();
  body.base_subject_id = normalizedBaseId;
  body.participation_number = participationNumber;
  if (body.group_type !== "human" && body.group_type !== "ai") {
    return "group_type must be human or ai.";
  }
  const groupAdvisor: Record<string, string> = {
    G1: "human",
    G2: "human",
    G3: "ai",
    G4: "ai",
  };
  if (typeof body.group_code !== "string" || !(body.group_code in groupAdvisor)) {
    return "group_code must be one of G1, G2, G3, or G4.";
  }
  if (groupAdvisor[body.group_code] !== body.group_type) {
    return "group_code does not match the assigned advisor type.";
  }
  let marketScenario = body.market_scenario === undefined ? "legacy_common" : body.market_scenario;
  if (typeof marketScenario !== "string" ||
      !["success", "failure", "legacy_common"].includes(marketScenario)) {
    return "market_scenario must be success, failure, or legacy_common.";
  }

  // Backward compatibility: older pages used G3=AI/failure and G4=AI/success.
  // The canonical mapping is now G3=AI/success and G4=AI/failure.
  // A legacy_common payload represents the old shared path, whose observed outcome was failure.
  if (marketScenario === "legacy_common" ||
      body.market_scenario_basis === "retrospective_balanced" ||
      body.market_scenario_basis === "legacy_observed_failure") {
    marketScenario = "failure";
    body.group_code = body.group_type === "human" ? "G2" : "G4";
    body.market_scenario_basis = "legacy_observed_failure";
  } else if (body.group_type === "ai" && body.group_code === "G3" && marketScenario === "failure") {
    body.group_code = "G4";
  } else if (body.group_type === "ai" && body.group_code === "G4" && marketScenario === "success") {
    body.group_code = "G3";
  }

  const groupOutcome: Record<string, string> = {
    G1: "success",
    G2: "failure",
    G3: "success",
    G4: "failure",
  };
  if (groupOutcome[body.group_code as string] !== marketScenario) {
    return "market_scenario does not match the assigned experiment group.";
  }
  body.market_scenario = marketScenario;
  if (body.market_scenario_basis === undefined) body.market_scenario_basis = "live_randomized";
  if (!["live_randomized", "retrospective_balanced", "legacy_observed_failure"].includes(String(body.market_scenario_basis))) {
    return "market_scenario_basis is invalid.";
  }

  const suggestion = body.participant_suggestion ?? "";
  if (typeof suggestion !== "string" || suggestion.length > 2000) {
    return "participant_suggestion must be text of at most 2000 characters.";
  }
  if (countSuggestionWords(suggestion) > 70) {
    return "participant_suggestion must contain no more than 70 words.";
  }
  body.participant_suggestion = suggestion.trim();

  if (!isObject(body.daily_trades) || !Array.isArray(body.daily_trades.days) || body.daily_trades.days.length > 10) {
    return "daily_trades must contain a days array with at most 10 entries.";
  }
  if (!Array.isArray(body.chat_log) || body.chat_log.length > 2000) {
    return "chat_log must be an array with at most 2000 entries.";
  }
  if (!isObject(body.raw_answers)) return "raw_answers must be a JSON object.";
  if (!["human", "ai", "uncertain"].includes(String(body.manipulation_check))) {
    return "manipulation_check is invalid.";
  }

  const liability = [
    body.liability_self_percent,
    body.liability_advisor_percent,
    body.liability_market_percent,
  ];
  if (!liability.every((v) => isNumberInRange(v, 0, 100))) {
    return "Liability allocation values must be between 0 and 100.";
  }
  const liabilityTotal = (liability as number[]).reduce((a, b) => a + b, 0);
  if (Math.abs(liabilityTotal - 100) > 0.01) return "Liability allocation must total 100.";

  const ratings = [
    body.responsibility_shift_mean,
    body.trust_ability_mean,
    body.trust_benevolence_mean,
    body.trust_integrity_mean,
    body.future_trust_mean,
  ];
  if (!ratings.every((v) => isNumberInRange(v, 1, 7))) {
    return "Questionnaire means must be between 1 and 7.";
  }
  if (!isNumberInRange(body.final_cash, 0, 1_000_000_000_000) ||
      !Number.isInteger(body.final_shares) || Number(body.final_shares) < 0 ||
      !isNumberInRange(body.final_assets, 0, 1_000_000_000_000)) {
    return "Final account values are invalid.";
  }
  return null;
}

async function verifyRepeatParticipationPair(
  projectUrl: string,
  serverKey: ServerKey,
  body: Record<string, unknown>,
): Promise<string | null> {
  if (body.participation_number !== 2) return null;

  const baseId = String(body.base_subject_id ?? "");
  const headers: Record<string, string> = {
    "apikey": serverKey.value,
    "Cache-Control": "no-store",
  };
  if (serverKey.isJwt) headers["Authorization"] = "Bearer " + serverKey.value;

  const url = new URL(projectUrl + "/rest/v1/experiment_data");
  url.searchParams.set("select", "subject_id,base_subject_id,participation_number,group_code,group_type,market_scenario,market_scenario_basis");
  url.searchParams.set("subject_id", "eq." + baseId);
  url.searchParams.set("participation_number", "eq.1");
  url.searchParams.set("limit", "1");

  try {
    const response = await fetch(url.toString(), { method: "GET", headers });
    if (!response.ok) {
      console.error("Repeat participation verification failed:", response.status, (await response.text()).slice(0, 500));
      return "Unable to verify the first participation. Please retry later.";
    }
    const rows = await response.json();
    if (!Array.isArray(rows) || rows.length !== 1) {
      return "The first participation must be successfully submitted before a second participation.";
    }
    const first = rows[0];
    if (first.subject_id !== baseId || first.base_subject_id !== baseId || Number(first.participation_number) !== 1) {
      return "The first participation record is inconsistent.";
    }
    if (first.group_type === body.group_type) {
      return "The second participation must use the opposite advisor type from the first participation.";
    }

    // Historical repeat submissions are immutable. For an idempotent retry, align the
    // incoming group/scenario with the already stored canonical record before comparison.
    if (first.market_scenario_basis === "legacy_observed_failure") {
      const existingRepeat = await getExistingSubmission(projectUrl, serverKey, String(body.subject_id ?? ""));
      if (existingRepeat && Number(existingRepeat.participation_number) === 2) {
        if (existingRepeat.group_type !== body.group_type) {
          return "The submitted second participation does not use the opposite advisor type.";
        }
        body.group_code = existingRepeat.group_code;
        body.market_scenario = existingRepeat.market_scenario;
        body.market_scenario_basis = "legacy_observed_failure";
        return null;
      }
      if (body.market_scenario_basis === "legacy_observed_failure" && body.market_scenario === "failure") {
        return null;
      }
    }

    const firstOutcome = first.market_scenario === "success" ? "success" : "failure";
    const expectedSecondGroup =
      first.group_type === "human"
        ? (firstOutcome === "success" ? "G4" : "G3")
        : (firstOutcome === "success" ? "G2" : "G1");
    const expectedSecondScenario = firstOutcome === "success" ? "failure" : "success";
    if (String(body.group_code ?? "") !== expectedSecondGroup ||
        String(body.market_scenario ?? "") !== expectedSecondScenario) {
      return "The second participation must use the opposite advisor and market outcome.";
    }
    return null;
  } catch (error) {
    console.error("Repeat participation verification request failed:", error instanceof Error ? error.message : "unknown error");
    return "Unable to verify the first participation. Please retry later.";
  }
}



const SUBMISSION_COMPARE_COLUMNS = [
  "subject_id", "base_subject_id", "participation_number", "group_code", "group_type",
  "market_scenario", "locale", "participant_suggestion", "daily_trades", "chat_log",
  "liability_self_percent", "liability_advisor_percent", "liability_market_percent",
  "responsibility_shift_mean", "trust_ability_mean", "trust_benevolence_mean",
  "trust_integrity_mean", "future_trust_mean", "manipulation_check", "raw_answers",
  "final_cash", "final_shares", "final_assets",
] as const;

const NUMERIC_SUBMISSION_COLUMNS = new Set<string>([
  "participation_number", "liability_self_percent", "liability_advisor_percent",
  "liability_market_percent", "responsibility_shift_mean", "trust_ability_mean",
  "trust_benevolence_mean", "trust_integrity_mean", "future_trust_mean",
  "final_cash", "final_shares", "final_assets",
]);

function stableComparable(value: unknown): string {
  if (Array.isArray(value)) return "[" + value.map(stableComparable).join(",") + "]";
  if (value && typeof value === "object") {
    const record = value as Record<string, unknown>;
    return "{" + Object.keys(record).sort().map((key) =>
      JSON.stringify(key) + ":" + stableComparable(record[key])
    ).join(",") + "}";
  }
  return JSON.stringify(value);
}

function sameSubmissionValue(column: string, incoming: unknown, stored: unknown): boolean {
  if (NUMERIC_SUBMISSION_COLUMNS.has(column)) {
    const a = Number(incoming);
    const b = Number(stored);
    return Number.isFinite(a) && Number.isFinite(b) && Math.abs(a - b) < 0.000001;
  }
  return stableComparable(incoming) === stableComparable(stored);
}

async function getExistingSubmission(
  projectUrl: string,
  serverKey: ServerKey,
  subjectId: string,
): Promise<Record<string, unknown> | null> {
  const headers: Record<string, string> = {
    "apikey": serverKey.value,
    "Cache-Control": "no-store",
  };
  if (serverKey.isJwt) headers["Authorization"] = "Bearer " + serverKey.value;
  const url = new URL(projectUrl + "/rest/v1/experiment_data");
  url.searchParams.set("select", SUBMISSION_COMPARE_COLUMNS.join(","));
  url.searchParams.set("subject_id", "eq." + subjectId);
  url.searchParams.set("limit", "1");
  const response = await fetch(url.toString(), { method: "GET", headers });
  if (!response.ok) {
    console.error("Existing-submission lookup failed:", response.status, (await response.text()).slice(0, 500));
    throw new Error("Unable to check the existing participant record.");
  }
  const rows = await response.json();
  return Array.isArray(rows) && rows.length === 1 ? rows[0] as Record<string, unknown> : null;
}

function isIdenticalSubmission(existing: Record<string, unknown>, body: Record<string, unknown>): boolean {
  return SUBMISSION_COMPARE_COLUMNS.every((column) =>
    sameSubmissionValue(column, body[column], existing[column])
  );
}

async function reserveRecoveryId(
  projectUrl: string,
  serverKey: ServerKey,
  conflictingSubjectId: string,
): Promise<{ new_subject_id: string; group_code: string } | null> {
  const headers: Record<string, string> = {
    "apikey": serverKey.value,
    "Content-Type": "application/json",
    "Cache-Control": "no-store",
  };
  if (serverKey.isJwt) headers["Authorization"] = "Bearer " + serverKey.value;
  const response = await fetch(projectUrl + "/rest/v1/rpc/reserve_recovery_participant_id", {
    method: "POST",
    headers,
    body: JSON.stringify({ p_conflicting_subject_id: conflictingSubjectId }),
  });
  if (!response.ok) {
    console.error("Participant ID recovery reservation failed:", response.status, (await response.text()).slice(0, 500));
    return null;
  }
  const result = await response.json();
  const row = Array.isArray(result) ? result[0] : result;
  if (!row || typeof row.new_subject_id !== "string" ||
      !["G1", "G2", "G3", "G4"].includes(String(row.group_code))) return null;
  return { new_subject_id: row.new_subject_id, group_code: String(row.group_code) };
}

Deno.serve(async (request: Request) => {
  if (request.method === "OPTIONS") {
    return new Response("ok", { status: 200, headers: corsHeaders });
  }
  if (request.method !== "POST") return jsonResponse(405, { ok: false, error: "Method not allowed" });
  if (!isAuthorizedPublishableKey(request)) {
    return jsonResponse(401, { ok: false, error: "A valid project publishable API key is required in the apikey header." });
  }

  const contentLength = Number(request.headers.get("content-length") ?? 0);
  if (contentLength > 250_000) return jsonResponse(413, { ok: false, error: "Submission is too large." });

  try {
    const body = await request.json();
    if (!isObject(body)) return jsonResponse(400, { ok: false, error: "Request body must be a JSON object." });

    const projectUrlForModes = Deno.env.get("SUPABASE_URL");
    const serverKeyForModes = getServerKey();
    if (!projectUrlForModes || !serverKeyForModes) {
      return jsonResponse(503, { ok: false, error: "Server-side database credentials are unavailable." });
    }

    if (body.mode === "check_participant_id") {
      const subjectId = typeof body.subject_id === "string" ? body.subject_id.trim() : "";
      if (!subjectId || subjectId.length > 64) {
        return jsonResponse(400, { ok: false, error: "A valid participant ID is required." });
      }
      const existing = await getExistingSubmission(projectUrlForModes, serverKeyForModes, subjectId);
      return jsonResponse(200, {
        ok: true,
        exists: !!existing,
        participation_number: existing?.participation_number ?? null,
      });
    }

    if (body.mode === "recover_id") {
      const conflictingSubjectId = typeof body.conflicting_subject_id === "string"
        ? body.conflicting_subject_id.trim() : "";
      if (!conflictingSubjectId || conflictingSubjectId.length > 64) {
        return jsonResponse(400, { ok: false, error: "A valid conflicting participant ID is required." });
      }
      const existing = await getExistingSubmission(projectUrlForModes, serverKeyForModes, conflictingSubjectId);
      if (!existing || Number(existing.participation_number) !== 1) {
        return jsonResponse(409, { ok: false, error: "Only an existing first-participation record can be recovered with a replacement ID." });
      }
      const reservation = await reserveRecoveryId(projectUrlForModes, serverKeyForModes, conflictingSubjectId);
      if (!reservation) {
        return jsonResponse(503, { ok: false, error: "Unable to reserve a replacement participant ID. Please retry." });
      }
      if (reservation.group_code !== existing.group_code) {
        return jsonResponse(500, { ok: false, error: "The replacement assignment did not preserve the original experiment group." });
      }
      return jsonResponse(200, {
        ok: true,
        recovered: true,
        old_subject_id: conflictingSubjectId,
        new_subject_id: reservation.new_subject_id,
        group_code: reservation.group_code,
        group_type: reservation.group_code === "G1" || reservation.group_code === "G2" ? "human" : "ai",
        participation_number: 1,
      });
    }

    const validationError = validatePayload(body);
    if (validationError) return jsonResponse(400, { ok: false, error: validationError });

    const projectUrl = Deno.env.get("SUPABASE_URL");
    const serverKey = getServerKey();
    if (!projectUrl || !serverKey) {
      return jsonResponse(503, { ok: false, error: "Server-side database credentials are unavailable." });
    }

    const repeatVerificationError = await verifyRepeatParticipationPair(projectUrl, serverKey, body as Record<string, unknown>);
    if (repeatVerificationError) {
      return jsonResponse(409, { ok: false, error: repeatVerificationError });
    }

    const headers: Record<string, string> = {
      "apikey": serverKey.value,
      "Content-Type": "application/json",
      "Prefer": "return=minimal",
      "Cache-Control": "no-store",
    };
    if (serverKey.isJwt) headers["Authorization"] = "Bearer " + serverKey.value;

    const response = await fetch(projectUrl + "/rest/v1/experiment_data", {
      method: "POST",
      headers,
      body: JSON.stringify(body),
    });

    if (!response.ok) {
      const detail = await response.text();
      console.error("Experiment submission rejected by database:", response.status, detail.slice(0, 800));
      let parsed: Record<string, unknown> = {};
      try { parsed = JSON.parse(detail) as Record<string, unknown>; } catch (_error) {}
      const code = typeof parsed.code === "string" ? parsed.code : "";
      const message = typeof parsed.message === "string" ? parsed.message : "";
      if (code === "23505" || detail.includes("23505")) {
        try {
          const existing = await getExistingSubmission(projectUrl, serverKey, String(body.subject_id));
          if (existing && isIdenticalSubmission(existing, body as Record<string, unknown>)) {
            return jsonResponse(200, {
              ok: true,
              submitted: true,
              already_submitted: true,
              subject_id: body.subject_id,
            });
          }
          if (existing && Number(existing.participation_number) === 1) {
            return jsonResponse(409, {
              ok: false,
              conflict: true,
              can_recover: true,
              subject_id: body.subject_id,
              error: "This participant ID already belongs to a different submitted record. You can preserve this experiment data and continue with a new ID.",
            });
          }
        } catch (_lookupError) {
          // Keep the original conflict response when the follow-up lookup is unavailable.
        }
        return jsonResponse(409, {
          ok: false,
          conflict: true,
          can_recover: false,
          error: "This participant ID has already been submitted and could not be safely matched to the current data.",
          database_code: code || "23505",
        });
      }
      if (response.status === 409) {
        return jsonResponse(409, { ok: false, error: "The submission conflicts with an existing participation record." });
      }
      if (code === "PGRST204") {
        return jsonResponse(500, { ok: false, error: "Database schema is missing a field required by this submission. Please contact the researcher.", database_code: code });
      }
      return jsonResponse(500, {
        ok: false,
        error: "Database rejected the experiment submission." + (message ? " " + message.slice(0, 240) : ""),
        database_code: code || undefined,
      });
    }

    return jsonResponse(200, { ok: true, submitted: true, subject_id: body.subject_id });
  } catch (error) {
    console.error("Experiment submission failed:", error instanceof Error ? error.message : "unknown error");
    return jsonResponse(400, { ok: false, error: "Invalid submission payload." });
  }
});
