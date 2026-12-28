CREATE TABLE "series_insight_attempts" (
	"id" uuid PRIMARY KEY NOT NULL,
	"batch_id" uuid NOT NULL,
	"game_title_id" uuid NOT NULL,
	"artifact_id" uuid NOT NULL,
	"scope_key" text NOT NULL,
	"member_id" uuid NOT NULL,
	"binding" text NOT NULL,
	"month" date NOT NULL,
	"max_micros" bigint NOT NULL,
	"status" text DEFAULT 'queued' NOT NULL,
	"lease_id" uuid,
	"lease_until" timestamp with time zone,
	"sent_at" timestamp with time zone,
	"charged_micros" bigint,
	"failure_code" text,
	"failure_field" text,
	"created_at" timestamp with time zone DEFAULT now() NOT NULL,
	"finished_at" timestamp with time zone,
	CONSTRAINT "insight_attempt_identity" UNIQUE("id","artifact_id","game_title_id","scope_key","member_id"),
	CONSTRAINT "insight_attempt_input" CHECK (length(btrim("series_insight_attempts"."binding")) > 0 AND length(btrim("series_insight_attempts"."scope_key")) > 0),
	CONSTRAINT "insight_attempt_cost" CHECK ("series_insight_attempts"."max_micros" BETWEEN 1 AND 20000000
    AND ("series_insight_attempts"."charged_micros" IS NULL OR "series_insight_attempts"."charged_micros" BETWEEN 0 AND "series_insight_attempts"."max_micros")
    AND ("series_insight_attempts"."status" IN ('succeeded','failed','settled','cancelled')) = ("series_insight_attempts"."charged_micros" IS NOT NULL)
    AND ("series_insight_attempts"."status" <> 'cancelled' OR "series_insight_attempts"."charged_micros" = 0)),
	CONSTRAINT "insight_attempt_delivery" CHECK ("series_insight_attempts"."status" IN ('queued','leased','sending','unknown','succeeded','failed','settled','cancelled')
    AND ("series_insight_attempts"."status" IN ('leased','sending')) = ("series_insight_attempts"."lease_id" IS NOT NULL)
    AND ("series_insight_attempts"."lease_id" IS NULL) = ("series_insight_attempts"."lease_until" IS NULL)
    AND ("series_insight_attempts"."lease_until" IS NULL OR isfinite("series_insight_attempts"."lease_until"))
    AND ("series_insight_attempts"."status" NOT IN ('queued','leased','cancelled')) = ("series_insight_attempts"."sent_at" IS NOT NULL)
    AND ("series_insight_attempts"."sent_at" IS NULL OR date_trunc('month', "series_insight_attempts"."sent_at" AT TIME ZONE 'Asia/Tokyo')::date = "series_insight_attempts"."month")
    AND ("series_insight_attempts"."finished_at" IS NULL) = ("series_insight_attempts"."charged_micros" IS NULL)
    AND ("series_insight_attempts"."status" IN ('failed','unknown','settled')) = ("series_insight_attempts"."failure_code" IS NOT NULL)
    AND ("series_insight_attempts"."failure_field" IS NULL OR "series_insight_attempts"."failure_code" IS NOT NULL))
);
--> statement-breakpoint
CREATE TABLE "series_insight_batches" (
	"id" uuid PRIMARY KEY NOT NULL,
	"game_title_id" uuid NOT NULL,
	"artifact_id" uuid NOT NULL,
	"config_key" text NOT NULL,
	"mode" text NOT NULL,
	"status" text DEFAULT 'preparing' NOT NULL,
	"target_count" integer NOT NULL,
	"required_micros" bigint NOT NULL,
	"available_micros" bigint,
	"created_at" timestamp with time zone DEFAULT now() NOT NULL,
	"finished_at" timestamp with time zone,
	CONSTRAINT "insight_batch_source" UNIQUE("id","game_title_id","artifact_id"),
	CONSTRAINT "insight_batch_mode" CHECK ("series_insight_batches"."mode" IN ('fill','rebuild') AND length(btrim("series_insight_batches"."config_key")) > 0),
	CONSTRAINT "insight_batch_count" CHECK ("series_insight_batches"."target_count" >= 0 AND "series_insight_batches"."required_micros" >= 0
    AND ("series_insight_batches"."target_count" = 0) = ("series_insight_batches"."required_micros" = 0)
    AND ("series_insight_batches"."target_count" > 0 OR "series_insight_batches"."status" = 'succeeded')),
	CONSTRAINT "insight_batch_state" CHECK ("series_insight_batches"."status" IN ('preparing','running','succeeded','partial','failed','insufficient','cancelled')
    AND ("series_insight_batches"."status" IN ('preparing','running')) = ("series_insight_batches"."finished_at" IS NULL)
    AND ("series_insight_batches"."status" = 'insufficient') = ("series_insight_batches"."available_micros" IS NOT NULL)
    AND ("series_insight_batches"."available_micros" IS NULL OR "series_insight_batches"."available_micros" BETWEEN 0 AND "series_insight_batches"."required_micros" - 1))
);
--> statement-breakpoint
CREATE TABLE "series_insight_budgets" (
	"month" date PRIMARY KEY NOT NULL,
	"limit_micros" bigint DEFAULT 20000000 NOT NULL,
	"reserved_micros" bigint DEFAULT 0 NOT NULL,
	"spent_micros" bigint DEFAULT 0 NOT NULL,
	CONSTRAINT "insight_month_start" CHECK (isfinite("series_insight_budgets"."month") AND extract(day FROM "series_insight_budgets"."month") = 1),
	CONSTRAINT "insight_budget_bound" CHECK ("series_insight_budgets"."limit_micros" BETWEEN 0 AND 20000000
    AND "series_insight_budgets"."reserved_micros" >= 0 AND "series_insight_budgets"."spent_micros" >= 0
    AND "series_insight_budgets"."reserved_micros" + "series_insight_budgets"."spent_micros" <= "series_insight_budgets"."limit_micros")
);
--> statement-breakpoint
CREATE TABLE "series_insight_controls" (
	"game_title_id" uuid PRIMARY KEY NOT NULL,
	"enabled" boolean DEFAULT false NOT NULL,
	"config_key" text NOT NULL,
	"changed_by" uuid NOT NULL,
	"changed_at" timestamp with time zone DEFAULT now() NOT NULL,
	CONSTRAINT "insight_config_check" CHECK (length(btrim("series_insight_controls"."config_key")) > 0)
);
--> statement-breakpoint
CREATE TABLE "series_insight_events" (
	"id" uuid PRIMARY KEY NOT NULL,
	"game_title_id" uuid NOT NULL,
	"actor_id" uuid,
	"request_id" uuid,
	"attempt_id" uuid,
	"code" text NOT NULL,
	"occurred_at" timestamp with time zone DEFAULT now() NOT NULL,
	CONSTRAINT "insight_event_code" CHECK ("series_insight_events"."code" ~ '^[a-z][a-z0-9_]*$')
);
--> statement-breakpoint
CREATE TABLE "series_insight_readings" (
	"artifact_id" uuid NOT NULL,
	"game_title_id" uuid NOT NULL,
	"scope_key" text NOT NULL,
	"member_id" uuid NOT NULL,
	"attempt_id" uuid NOT NULL,
	"reading" jsonb NOT NULL,
	"published_at" timestamp with time zone DEFAULT now() NOT NULL,
	CONSTRAINT "series_insight_readings_artifact_id_scope_key_member_id_pk" PRIMARY KEY("artifact_id","scope_key","member_id"),
	CONSTRAINT "insight_reading_public" CHECK (jsonb_typeof("series_insight_readings"."reading") = 'object'
    AND "series_insight_readings"."reading" ?& array['answer','citations']
    AND "series_insight_readings"."reading" - 'answer' - 'citations' = '{}'::jsonb
    AND jsonb_typeof("series_insight_readings"."reading"->'answer') = 'object'
    AND jsonb_typeof("series_insight_readings"."reading"->'citations') = 'array')
);
--> statement-breakpoint
CREATE TABLE "series_insight_requests" (
	"id" uuid PRIMARY KEY NOT NULL,
	"game_title_id" uuid NOT NULL,
	"requested_by" uuid NOT NULL,
	"operation" text NOT NULL,
	"idempotency_key_hash" text NOT NULL,
	"request_hash" text NOT NULL,
	"analysis_request_id" uuid,
	"input_revision" bigint NOT NULL,
	"max_targets" integer,
	"max_micros" bigint,
	"status" text DEFAULT 'waiting' NOT NULL,
	"artifact_id" uuid,
	"batch_id" uuid,
	"reason_code" text,
	"created_at" timestamp with time zone DEFAULT now() NOT NULL,
	"updated_at" timestamp with time zone DEFAULT now() NOT NULL,
	CONSTRAINT "insight_request_origin" CHECK ("series_insight_requests"."input_revision" >= 0 AND "series_insight_requests"."operation" IN ('ocr','fill','rebuild')
    AND ("series_insight_requests"."operation" = 'ocr') = ("series_insight_requests"."analysis_request_id" IS NOT NULL)
    AND length(btrim("series_insight_requests"."idempotency_key_hash")) > 0 AND length(btrim("series_insight_requests"."request_hash")) > 0),
	CONSTRAINT "insight_request_estimate" CHECK (("series_insight_requests"."max_targets" IS NULL) = ("series_insight_requests"."max_micros" IS NULL)
    AND ("series_insight_requests"."max_targets" IS NULL OR ("series_insight_requests"."max_targets" >= 0 AND "series_insight_requests"."max_micros" >= 0))
    AND ("series_insight_requests"."operation" = 'ocr' OR "series_insight_requests"."max_targets" IS NOT NULL)),
	CONSTRAINT "insight_request_state" CHECK ("series_insight_requests"."status" IN ('waiting','ready','attached','reconfirm','failed','cancelled')
    AND ("series_insight_requests"."status" = 'attached') = ("series_insight_requests"."batch_id" IS NOT NULL)
    AND ("series_insight_requests"."status" <> 'waiting' OR "series_insight_requests"."artifact_id" IS NULL)
    AND ("series_insight_requests"."status" NOT IN ('ready','attached','reconfirm') OR "series_insight_requests"."artifact_id" IS NOT NULL)
    AND ("series_insight_requests"."status" IN ('failed','cancelled','reconfirm')) = ("series_insight_requests"."reason_code" IS NOT NULL))
);
--> statement-breakpoint
CREATE TABLE "series_insight_settlements" (
	"attempt_id" uuid NOT NULL,
	"action" text NOT NULL,
	"basis" text NOT NULL,
	"amount_micros" bigint NOT NULL,
	"decided_by" uuid NOT NULL,
	"reason_code" text NOT NULL,
	"decided_at" timestamp with time zone DEFAULT now() NOT NULL,
	CONSTRAINT "series_insight_settlements_attempt_id_action_pk" PRIMARY KEY("attempt_id","action"),
	CONSTRAINT "insight_settlement_shape" CHECK ("series_insight_settlements"."action" IN ('resolve','correct') AND "series_insight_settlements"."amount_micros" >= 0
    AND "series_insight_settlements"."basis" IN ('no_delivery','usage','maximum') AND length(btrim("series_insight_settlements"."reason_code")) > 0
    AND ("series_insight_settlements"."basis" <> 'no_delivery' OR "series_insight_settlements"."amount_micros" = 0)
    AND ("series_insight_settlements"."action" <> 'correct' OR "series_insight_settlements"."basis" = 'usage'))
);
--> statement-breakpoint
ALTER TABLE "series_insight_attempts" ADD CONSTRAINT "series_insight_attempts_month_series_insight_budgets_month_fk" FOREIGN KEY ("month") REFERENCES "public"."series_insight_budgets"("month") ON DELETE no action ON UPDATE no action;--> statement-breakpoint
ALTER TABLE "series_insight_attempts" ADD CONSTRAINT "insight_attempt_batch_fk" FOREIGN KEY ("batch_id","game_title_id","artifact_id") REFERENCES "public"."series_insight_batches"("id","game_title_id","artifact_id") ON DELETE no action ON UPDATE no action;--> statement-breakpoint
ALTER TABLE "series_insight_controls" ADD CONSTRAINT "series_insight_controls_game_title_id_game_titles_id_fk" FOREIGN KEY ("game_title_id") REFERENCES "public"."game_titles"("id") ON DELETE cascade ON UPDATE no action;--> statement-breakpoint
ALTER TABLE "series_insight_events" ADD CONSTRAINT "series_insight_events_request_id_series_insight_requests_id_fk" FOREIGN KEY ("request_id") REFERENCES "public"."series_insight_requests"("id") ON DELETE no action ON UPDATE no action;--> statement-breakpoint
ALTER TABLE "series_insight_events" ADD CONSTRAINT "series_insight_events_attempt_id_series_insight_attempts_id_fk" FOREIGN KEY ("attempt_id") REFERENCES "public"."series_insight_attempts"("id") ON DELETE no action ON UPDATE no action;--> statement-breakpoint
ALTER TABLE "series_insight_readings" ADD CONSTRAINT "insight_reading_artifact_fk" FOREIGN KEY ("artifact_id","game_title_id") REFERENCES "public"."series_analysis_artifact_identities"("id","game_title_id") ON DELETE cascade ON UPDATE no action;--> statement-breakpoint
ALTER TABLE "series_insight_readings" ADD CONSTRAINT "insight_reading_origin_fk" FOREIGN KEY ("attempt_id","artifact_id","game_title_id","scope_key","member_id") REFERENCES "public"."series_insight_attempts"("id","artifact_id","game_title_id","scope_key","member_id") ON DELETE no action ON UPDATE no action;--> statement-breakpoint
ALTER TABLE "series_insight_requests" ADD CONSTRAINT "insight_request_publication_fk" FOREIGN KEY ("batch_id","game_title_id","artifact_id") REFERENCES "public"."series_insight_batches"("id","game_title_id","artifact_id") ON DELETE no action ON UPDATE no action;--> statement-breakpoint
ALTER TABLE "series_insight_settlements" ADD CONSTRAINT "insight_settlement_attempt_fk" FOREIGN KEY ("attempt_id") REFERENCES "public"."series_insight_attempts"("id") ON DELETE no action ON UPDATE no action;--> statement-breakpoint
CREATE UNIQUE INDEX "insight_attempt_target" ON "series_insight_attempts" USING btree ("batch_id","scope_key","member_id");--> statement-breakpoint
CREATE UNIQUE INDEX "insight_pending_target" ON "series_insight_attempts" USING btree ("artifact_id","scope_key","member_id") WHERE "series_insight_attempts"."status" IN ('queued','leased','sending','unknown');--> statement-breakpoint
CREATE UNIQUE INDEX "insight_sending_singleton" ON "series_insight_attempts" USING btree ("status") WHERE "series_insight_attempts"."status" = 'sending';--> statement-breakpoint
CREATE INDEX "insight_attempt_dispatch" ON "series_insight_attempts" USING btree ("status","lease_until","created_at") WHERE "series_insight_attempts"."status" IN ('queued','leased','sending','unknown');--> statement-breakpoint
CREATE INDEX "insight_attempt_month" ON "series_insight_attempts" USING btree ("month");--> statement-breakpoint
CREATE UNIQUE INDEX "insight_batch_active" ON "series_insight_batches" USING btree ("artifact_id") WHERE "series_insight_batches"."status" IN ('preparing','running');--> statement-breakpoint
CREATE INDEX "insight_batch_history" ON "series_insight_batches" USING btree ("game_title_id","created_at");--> statement-breakpoint
CREATE INDEX "insight_event_audit" ON "series_insight_events" USING btree ("game_title_id","occurred_at");--> statement-breakpoint
CREATE UNIQUE INDEX "insight_operation_replay" ON "series_insight_requests" USING btree ("requested_by","idempotency_key_hash");--> statement-breakpoint
CREATE UNIQUE INDEX "insight_ocr_intent" ON "series_insight_requests" USING btree ("analysis_request_id") WHERE "series_insight_requests"."analysis_request_id" IS NOT NULL;--> statement-breakpoint
CREATE INDEX "insight_requests_pending" ON "series_insight_requests" USING btree ("game_title_id","input_revision","created_at") WHERE "series_insight_requests"."status" IN ('waiting','ready');--> statement-breakpoint
CREATE INDEX "insight_request_batch" ON "series_insight_requests" USING btree ("batch_id");