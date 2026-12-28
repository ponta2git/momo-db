import {
  bigint,
  boolean,
  check,
  date,
  foreignKey,
  index,
  integer,
  jsonb,
  pgTable,
  primaryKey,
  text,
  timestamp,
  unique,
  uniqueIndex,
  uuid
} from "drizzle-orm/pg-core";
import { sql } from "drizzle-orm";
import { gameTitles } from "../catalog.js";
import { seriesAnalysisArtifactIdentities } from "./artifacts.js";

const instant = (name: string) => timestamp(name, { withTimezone: true });
const amount = (name: string) => bigint(name, { mode: "bigint" });

// A missing policy is disabled. Versioning the complete input, instructions,
// rules and inference settings keeps unrelated successes out of a fill.
export const seriesInsightControls = pgTable("series_insight_controls", {
  gameTitleId: uuid("game_title_id").primaryKey()
    .references(() => gameTitles.id, { onDelete: "cascade" }),
  // Dispatch and the three user-facing paths open independently.
  enabled: boolean("enabled").notNull().default(false),
  ocrEnabled: boolean("ocr_enabled").notNull().default(false),
  manualEnabled: boolean("manual_enabled").notNull().default(false),
  readingEnabled: boolean("reading_enabled").notNull().default(false),
  configKey: text("config_key").notNull(),
  changedBy: uuid("changed_by").notNull(),
  changedAt: instant("changed_at").notNull().defaultNow()
}, t => [
  check("insight_config_check", sql`length(btrim(${t.configKey})) > 0`)
]);

// A batch belongs to one publication and one configuration. IDs recorded in
// the ledger survive cleanup of the originating publication or account.
export const seriesInsightBatches = pgTable("series_insight_batches", {
  id: uuid("id").primaryKey(),
  gameTitleId: uuid("game_title_id").notNull(),
  artifactId: uuid("artifact_id").notNull(),
  configKey: text("config_key").notNull(),
  mode: text("mode").notNull(),
  status: text("status").notNull().default("preparing"),
  targetCount: integer("target_count").notNull(),
  requiredMicros: amount("required_micros").notNull(),
  availableMicros: amount("available_micros"),
  createdAt: instant("created_at").notNull().defaultNow(),
  finishedAt: instant("finished_at")
}, t => [
  unique("insight_batch_source").on(t.id, t.gameTitleId, t.artifactId),
  uniqueIndex("insight_batch_active").on(t.artifactId)
    .where(sql`${t.status} IN ('preparing','running')`),
  uniqueIndex("insight_one_title_batch").on(t.gameTitleId)
    .where(sql`${t.status} IN ('preparing','running')`),
  index("insight_batch_history").on(t.gameTitleId, t.createdAt),
  check("insight_batch_mode", sql`${t.mode} IN ('fill','rebuild') AND length(btrim(${t.configKey})) > 0`),
  check("insight_batch_count", sql`${t.targetCount} >= 0 AND ${t.requiredMicros} >= 0
    AND (${t.targetCount} = 0) = (${t.requiredMicros} = 0)
    AND (${t.targetCount} > 0 OR ${t.status} = 'succeeded')`),
  check("insight_batch_state", sql`${t.status} IN ('preparing','running','succeeded','partial','failed','insufficient','cancelled')
    AND (${t.status} IN ('preparing','running')) = (${t.finishedAt} IS NULL)
    AND (${t.status} = 'insufficient') = (${t.availableMicros} IS NOT NULL)
    AND (${t.availableMicros} IS NULL OR ${t.availableMicros} BETWEEN 0 AND ${t.requiredMicros} - 1)`)
]);

// One record per operation. Repeated confirmations may point to the same
// batch. Never infer successful publication from fulfilled alone.
export const seriesInsightRequests = pgTable("series_insight_requests", {
  id: uuid("id").primaryKey(),
  gameTitleId: uuid("game_title_id").notNull(),
  requestedBy: uuid("requested_by").notNull(),
  operation: text("operation").notNull(),
  idempotencyKeyHash: text("idempotency_key_hash").notNull(),
  requestHash: text("request_hash").notNull(),
  analysisRequestId: uuid("analysis_request_id"),
  inputRevision: bigint("input_revision", { mode: "bigint" }).notNull(),
  maxTargets: integer("max_targets"),
  maxMicros: amount("max_micros"),
  status: text("status").notNull().default("waiting"),
  artifactId: uuid("artifact_id"),
  batchId: uuid("batch_id"),
  reasonCode: text("reason_code"),
  createdAt: instant("created_at").notNull().defaultNow(),
  updatedAt: instant("updated_at").notNull().defaultNow()
}, t => [
  uniqueIndex("insight_operation_replay").on(t.requestedBy, t.idempotencyKeyHash),
  uniqueIndex("insight_ocr_intent").on(t.analysisRequestId).where(sql`${t.analysisRequestId} IS NOT NULL`),
  index("insight_requests_pending").on(t.gameTitleId, t.inputRevision, t.createdAt)
    .where(sql`${t.status} IN ('waiting','ready')`),
  index("insight_request_batch").on(t.batchId),
  foreignKey({
    name: "insight_request_publication_fk",
    columns: [t.batchId, t.gameTitleId, t.artifactId],
    foreignColumns: [seriesInsightBatches.id, seriesInsightBatches.gameTitleId, seriesInsightBatches.artifactId]
  }),
  check("insight_request_origin", sql`${t.inputRevision} >= 0 AND ${t.operation} IN ('ocr','fill','rebuild')
    AND (${t.operation} = 'ocr') = (${t.analysisRequestId} IS NOT NULL)
    AND length(btrim(${t.idempotencyKeyHash})) > 0 AND length(btrim(${t.requestHash})) > 0`),
  check("insight_request_estimate", sql`(${t.maxTargets} IS NULL) = (${t.maxMicros} IS NULL)
    AND (${t.maxTargets} IS NULL OR (${t.maxTargets} >= 0 AND ${t.maxMicros} >= 0))
    AND (${t.operation} = 'ocr' OR ${t.maxTargets} IS NOT NULL)`),
  check("insight_request_state", sql`${t.status} IN ('waiting','ready','attached','reconfirm','failed','cancelled')
    AND (${t.status} = 'attached') = (${t.batchId} IS NOT NULL)
    AND (${t.status} <> 'waiting' OR ${t.artifactId} IS NULL)
    AND (${t.status} NOT IN ('ready','attached','reconfirm') OR ${t.artifactId} IS NOT NULL)
    AND (${t.status} IN ('failed','cancelled','reconfirm')) = (${t.reasonCode} IS NOT NULL)`)
]);

// One shared calendar month across all titles and entry points. Integer
// microdollars only; unknown deliveries retain their entire reservation.
export const seriesInsightBudgets = pgTable("series_insight_budgets", {
  month: date("month").primaryKey(),
  limitMicros: amount("limit_micros").notNull().default(sql`20000000`),
  reservedMicros: amount("reserved_micros").notNull().default(sql`0`),
  spentMicros: amount("spent_micros").notNull().default(sql`0`)
}, t => [
  check("insight_month_start", sql`isfinite(${t.month}) AND extract(day FROM ${t.month}) = 1`),
  check("insight_budget_bound", sql`${t.limitMicros} BETWEEN 0 AND 20000000
    AND ${t.reservedMicros} >= 0 AND ${t.spentMicros} >= 0
    AND ${t.reservedMicros} + ${t.spentMicros} <= ${t.limitMicros}`)
]);

// One attempt per target per batch. Retries before send reuse the row with
// a fresh lease. A retry after settlement requires a new explicit operation.
export const seriesInsightAttempts = pgTable("series_insight_attempts", {
  id: uuid("id").primaryKey(),
  batchId: uuid("batch_id").notNull(),
  gameTitleId: uuid("game_title_id").notNull(),
  artifactId: uuid("artifact_id").notNull(),
  scopeKey: text("scope_key").notNull(),
  memberId: uuid("member_id").notNull(),
  binding: text("binding").notNull(),
  month: date("month").notNull().references(() => seriesInsightBudgets.month),
  maxMicros: amount("max_micros").notNull(),
  status: text("status").notNull().default("queued"),
  leaseId: uuid("lease_id"),
  leaseUntil: instant("lease_until"),
  sentAt: instant("sent_at"),
  chargedMicros: amount("charged_micros"),
  failureCode: text("failure_code"),
  failureField: text("failure_field"),
  createdAt: instant("created_at").notNull().defaultNow(),
  finishedAt: instant("finished_at")
}, t => [
  foreignKey({
    name: "insight_attempt_batch_fk",
    columns: [t.batchId, t.gameTitleId, t.artifactId],
    foreignColumns: [seriesInsightBatches.id, seriesInsightBatches.gameTitleId, seriesInsightBatches.artifactId]
  }),
  uniqueIndex("insight_attempt_target").on(t.batchId, t.scopeKey, t.memberId),
  unique("insight_attempt_identity").on(t.id, t.artifactId, t.gameTitleId, t.scopeKey, t.memberId),
  uniqueIndex("insight_pending_target").on(t.artifactId, t.scopeKey, t.memberId)
    .where(sql`${t.status} IN ('queued','leased','sending','unknown')`),
  uniqueIndex("insight_sending_singleton").on(t.status).where(sql`${t.status} = 'sending'`),
  index("insight_attempt_dispatch").on(t.status, t.leaseUntil, t.createdAt)
    .where(sql`${t.status} IN ('queued','leased','sending','unknown')`),
  index("insight_attempt_month").on(t.month),
  check("insight_attempt_input", sql`length(btrim(${t.binding})) > 0 AND length(btrim(${t.scopeKey})) > 0`),
  check("insight_attempt_cost", sql`${t.maxMicros} BETWEEN 1 AND 20000000
    AND (${t.chargedMicros} IS NULL OR ${t.chargedMicros} BETWEEN 0 AND ${t.maxMicros})
    AND (${t.status} IN ('succeeded','failed','settled','cancelled')) = (${t.chargedMicros} IS NOT NULL)
    AND (${t.status} <> 'cancelled' OR ${t.chargedMicros} = 0)`),
  check("insight_attempt_delivery", sql`${t.status} IN ('queued','leased','sending','unknown','succeeded','failed','settled','cancelled')
    AND (${t.status} IN ('leased','sending')) = (${t.leaseId} IS NOT NULL)
    AND (${t.leaseId} IS NULL) = (${t.leaseUntil} IS NULL)
    AND (${t.leaseUntil} IS NULL OR isfinite(${t.leaseUntil}))
    AND (${t.status} NOT IN ('queued','leased','cancelled')) = (${t.sentAt} IS NOT NULL)
    AND (${t.sentAt} IS NULL OR date_trunc('month', ${t.sentAt} AT TIME ZONE 'Asia/Tokyo')::date = ${t.month})
    AND (${t.finishedAt} IS NULL) = (${t.chargedMicros} IS NULL)
    AND (${t.status} IN ('failed','unknown','settled')) = (${t.failureCode} IS NOT NULL)
    AND (${t.failureField} IS NULL OR ${t.failureCode} IS NOT NULL)`)
]);

// Manual resolution and the one permitted correction are append-only.
// Preserve who made the decision and the type of evidence, not raw responses.
export const seriesInsightSettlements = pgTable("series_insight_settlements", {
  attemptId: uuid("attempt_id").notNull(),
  action: text("action").notNull(),
  basis: text("basis").notNull(),
  amountMicros: amount("amount_micros").notNull(),
  decidedBy: uuid("decided_by").notNull(),
  reasonCode: text("reason_code").notNull(),
  decidedAt: instant("decided_at").notNull().defaultNow()
}, t => [
  primaryKey({ columns: [t.attemptId, t.action] }),
  foreignKey({
    name: "insight_settlement_attempt_fk",
    columns: [t.attemptId],
    foreignColumns: [seriesInsightAttempts.id]
  }),
  check("insight_settlement_shape", sql`${t.action} IN ('resolve','correct') AND ${t.amountMicros} >= 0
    AND ${t.basis} IN ('no_delivery','usage','maximum') AND length(btrim(${t.reasonCode})) > 0
    AND (${t.basis} <> 'no_delivery' OR ${t.amountMicros} = 0)
    AND (${t.action} <> 'correct' OR ${t.basis} = 'usage')`)
]);

// Only validated public readings follow the source's lifetime. A replacement
// is published atomically; failing to regenerate must leave the last one intact.
export const seriesInsightReadings = pgTable("series_insight_readings", {
  artifactId: uuid("artifact_id").notNull(),
  gameTitleId: uuid("game_title_id").notNull(),
  scopeKey: text("scope_key").notNull(),
  memberId: uuid("member_id").notNull(),
  attemptId: uuid("attempt_id").notNull(),
  reading: jsonb("reading").notNull(),
  publishedAt: instant("published_at").notNull().defaultNow()
}, t => [
  primaryKey({ columns: [t.artifactId, t.scopeKey, t.memberId] }),
  foreignKey({
    name: "insight_reading_artifact_fk",
    columns: [t.artifactId, t.gameTitleId],
    foreignColumns: [seriesAnalysisArtifactIdentities.id, seriesAnalysisArtifactIdentities.gameTitleId]
  }).onDelete("cascade"),
  foreignKey({
    name: "insight_reading_origin_fk",
    columns: [t.attemptId, t.artifactId, t.gameTitleId, t.scopeKey, t.memberId],
    foreignColumns: [seriesInsightAttempts.id, seriesInsightAttempts.artifactId, seriesInsightAttempts.gameTitleId,
      seriesInsightAttempts.scopeKey, seriesInsightAttempts.memberId]
  }),
  check("insight_reading_public", sql`jsonb_typeof(${t.reading}) = 'object'
    AND ${t.reading} ?& array['answer','citations']
    AND ${t.reading} - 'answer' - 'citations' = '{}'::jsonb
    AND jsonb_typeof(${t.reading}->'answer') = 'object'
    AND jsonb_typeof(${t.reading}->'citations') = 'array'`)
]);

export const seriesInsightEvents = pgTable("series_insight_events", {
  id: uuid("id").primaryKey(),
  gameTitleId: uuid("game_title_id").notNull(),
  actorId: uuid("actor_id"),
  requestId: uuid("request_id").references(() => seriesInsightRequests.id),
  attemptId: uuid("attempt_id").references(() => seriesInsightAttempts.id),
  code: text("code").notNull(),
  occurredAt: instant("occurred_at").notNull().defaultNow()
}, t => [
  check("insight_event_code", sql`${t.code} ~ '^[a-z][a-z0-9_]*$'`),
  index("insight_event_audit").on(t.gameTitleId, t.occurredAt)
]);
