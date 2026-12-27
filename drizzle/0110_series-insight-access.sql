ALTER TABLE "series_insight_controls" ADD COLUMN "ocr_enabled" boolean DEFAULT false NOT NULL;--> statement-breakpoint
ALTER TABLE "series_insight_controls" ADD COLUMN "manual_enabled" boolean DEFAULT false NOT NULL;--> statement-breakpoint
ALTER TABLE "series_insight_controls" ADD COLUMN "reading_enabled" boolean DEFAULT false NOT NULL;--> statement-breakpoint
CREATE UNIQUE INDEX "insight_one_title_batch" ON "series_insight_batches" USING btree ("game_title_id") WHERE "series_insight_batches"."status" IN ('preparing','running');