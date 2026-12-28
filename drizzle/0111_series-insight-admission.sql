-- Intake and dispatch are independent. A paused intake never erases an
-- existing request; only an explicit operation may initiate another batch.
CREATE FUNCTION public.insight_intake_guard() RETURNS trigger
LANGUAGE plpgsql SET search_path = pg_catalog, pg_temp AS $$
BEGIN
  IF NOT EXISTS (SELECT 1 FROM public.series_insight_controls c
    WHERE c.game_title_id = NEW.game_title_id
      AND CASE WHEN NEW.operation = 'ocr' THEN c.ocr_enabled ELSE c.manual_enabled END
    FOR SHARE)
  THEN RAISE EXCEPTION 'insight intake unavailable' USING ERRCODE = '23514';
  END IF;
  RETURN NEW;
END $$;
--> statement-breakpoint
CREATE TRIGGER insight_intake_guard BEFORE INSERT ON public.series_insight_requests
FOR EACH ROW EXECUTE FUNCTION public.insight_intake_guard();
--> statement-breakpoint
CREATE TRIGGER insight_request_history BEFORE DELETE ON public.series_insight_requests
FOR EACH ROW EXECUTE FUNCTION public.insight_history_guard();
--> statement-breakpoint
-- A preparatory batch is transaction-local. Link the confirmed request before
-- changing to running, so a job cannot skip the user and cost checks.
CREATE FUNCTION public.insight_batch_admission() RETURNS trigger
LANGUAGE plpgsql SET search_path = pg_catalog, pg_temp AS $$
BEGIN
  IF NOT EXISTS (
    SELECT 1 FROM public.series_insight_requests r
    JOIN public.momo_login_accounts a ON a.id = r.requested_by
    WHERE r.batch_id = NEW.id AND r.status = 'attached' AND a.login_enabled
      AND (r.operation = 'ocr' OR a.role IN ('admin','operator')) FOR SHARE OF a
  ) THEN RAISE EXCEPTION 'missing authorized insight request' USING ERRCODE = '23514';
  END IF;
  RETURN NEW;
END $$;
--> statement-breakpoint
CREATE TRIGGER insight_batch_admission BEFORE UPDATE OF status ON public.series_insight_batches
FOR EACH ROW WHEN (NEW.status = 'running') EXECUTE FUNCTION public.insight_batch_admission();
